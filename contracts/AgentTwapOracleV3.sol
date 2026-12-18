// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {
    IERC20DecimalsV3,
    IPancakeV2FactoryV3,
    IPancakeV3FactoryV3,
    IPancakeV2PairV3,
    IPancakeV3PoolV3,
    IAgentTwapOracleV3
} from "./interfaces/IExternalV3.sol";
import {TickMath} from "./libraries/TickMath.sol";

/// @title AgentTwapOracleV3
/// @notice Unified PancakeSwap V2 + V3 sliding-window TWAP oracle for WBNB-quoted pairs on BSC.
/// @dev v3 Security Upgrades:
///      - In-range V3 active liquidity depth check: for V3 pools, effective quote WBNB depth is
///        min(wbnb.balanceOf(pool), activeVirtualWbnb(L, sqrtPriceX96)), neutralizing both
///        out-of-range WBNB padding and 1-tick concentrated L spoofing.
///      - Exposes `getPoolType(marketId)` so AgentPerpVaultV3 applies tighter OI depth caps on V3 pools.
///      - Retains canonical PancakeSwap V2/V3 factory verification, WBNB quote enforcement,
///        >= 50 WBNB liquidity floor, 15m-60m TWAP window, 48h post-bootstrap feed timelock,
///        and Ownable2Step ownership.
contract AgentTwapOracleV3 is Ownable2Step, IAgentTwapOracleV3 {
    uint256 public constant PRICE_PRECISION = 1e30;
    uint256 private constant Q96 = uint256(1) << 96;
    uint256 private constant Q112 = uint256(1) << 112;
    uint256 private constant Q128 = uint256(1) << 128;
    uint256 public constant BPS = 10_000;

    uint32 public constant MIN_TWAP_WINDOW = 15 minutes;
    uint32 public constant MAX_TWAP_WINDOW = 60 minutes;
    uint256 public constant override MIN_POOL_WBNB = 50 ether; // 50 WBNB active quote depth (~100 WBNB total)
    uint256 public constant FEED_TIMELOCK = 48 hours;
    uint256 public constant MAX_DEPTH_GROWTH_BPS = 11_000; // max +10% upward depth step per TWAP window (H-01)

    enum PoolType {
        V2,
        V3
    }

    struct MarketFeed {
        bool exists;
        PoolType poolType;
        address pool;
        address baseToken;
        address quoteToken;
        bool baseIsToken0;
        uint8 baseDecimals;
        uint8 quoteDecimals;
        uint32 twapWindow;
        // 2-slot sliding observation window
        uint32 prevTimestamp;
        uint32 currTimestamp;
        uint256 prevV2Cumulative;
        uint256 currV2Cumulative;
        int56 prevV3TickCumulative;
        int56 currV3TickCumulative;
        // Flash-liquidity-resistant depth snapshots (H-01 fix)
        uint256 prevPoolWbnb;
        uint256 currPoolWbnb;
    }

    struct PendingFeed {
        bool queued;
        PoolType poolType;
        address pool;
        address baseToken;
        uint32 twapWindow;
        uint64 executeAfter;
    }

    address public immutable wbnb;
    IPancakeV2FactoryV3 public immutable v2Factory;
    IPancakeV3FactoryV3 public immutable v3Factory;

    bool public bootstrapFinalized;

    mapping(uint256 => MarketFeed) public feeds;
    mapping(uint256 => PendingFeed) private _pendingFeeds;

    event BootstrapFinalized();
    event MarketFeedQueued(
        uint256 indexed marketId,
        PoolType poolType,
        address indexed pool,
        address baseToken,
        uint32 twapWindow,
        uint64 executeAfter
    );
    event MarketFeedQueueCancelled(uint256 indexed marketId);
    event MarketFeedRegistered(
        uint256 indexed marketId,
        PoolType poolType,
        address indexed pool,
        address baseToken,
        address quoteToken,
        uint32 twapWindow,
        uint256 initialPoolWbnb
    );
    event OracleUpdated(uint256 indexed marketId, uint32 timestamp, uint256 spotPrice, uint256 twapPrice);

    error ZeroAddress();
    error BootstrapAlreadyFinalized();
    error BootstrapNotFinalized();
    error MarketAlreadyExists();
    error MarketNotFound();
    error FeedNotQueued();
    error FeedAlreadyQueued();
    error TimelockNotElapsed();
    error InvalidPoolToken();
    error InvalidFactoryPool();
    error InvalidWindow();
    error InsufficientPoolLiquidity();
    error InvalidReserves();
    error TwapNotReady();
    error UnsupportedDecimals();

    constructor(
        address initialOwner,
        address wbnb_,
        address v2Factory_,
        address v3Factory_
    ) Ownable(initialOwner) {
        if (
            initialOwner == address(0) ||
            wbnb_ == address(0) ||
            v2Factory_ == address(0) ||
            v3Factory_ == address(0)
        ) revert ZeroAddress();
        wbnb = wbnb_;
        v2Factory = IPancakeV2FactoryV3(v2Factory_);
        v3Factory = IPancakeV3FactoryV3(v3Factory_);
    }

    /// @notice Registers initial launch markets during deployment before `finalizeBootstrap()`.
    function registerBootstrapMarket(
        uint256 marketId,
        PoolType poolType,
        address pool,
        address baseToken,
        uint32 twapWindow
    ) external onlyOwner {
        if (bootstrapFinalized) revert BootstrapAlreadyFinalized();
        _registerFeed(marketId, poolType, pool, baseToken, twapWindow);
    }

    /// @notice Irreversibly locks bootstrap mode so all future feeds require the 48-hour timelock.
    function finalizeBootstrap() external onlyOwner {
        if (bootstrapFinalized) revert BootstrapAlreadyFinalized();
        bootstrapFinalized = true;
        emit BootstrapFinalized();
    }

    /// @notice Queues a new WBNB-quoted PancakeSwap V2/V3 pool behind a mandatory 48-hour timelock.
    function queueMarketFeed(
        uint256 marketId,
        PoolType poolType,
        address pool,
        address baseToken,
        uint32 twapWindow
    ) external onlyOwner {
        if (!bootstrapFinalized) revert BootstrapNotFinalized();
        if (feeds[marketId].exists) revert MarketAlreadyExists();
        if (_pendingFeeds[marketId].queued) revert FeedAlreadyQueued();

        _validatePool(poolType, pool, baseToken, twapWindow);

        uint64 executeAfter = uint64(block.timestamp + FEED_TIMELOCK);
        _pendingFeeds[marketId] = PendingFeed({
            queued: true,
            poolType: poolType,
            pool: pool,
            baseToken: baseToken,
            twapWindow: twapWindow,
            executeAfter: executeAfter
        });

        emit MarketFeedQueued(marketId, poolType, pool, baseToken, twapWindow, executeAfter);
    }

    /// @notice Cancels a queued market feed prior to execution.
    function cancelQueuedFeed(uint256 marketId) external onlyOwner {
        if (!_pendingFeeds[marketId].queued) revert FeedNotQueued();
        delete _pendingFeeds[marketId];
        emit MarketFeedQueueCancelled(marketId);
    }

    /// @notice Activates a queued market feed once the 48-hour timelock has elapsed.
    function executeMarketFeed(uint256 marketId) external onlyOwner {
        PendingFeed memory pf = _pendingFeeds[marketId];
        if (!pf.queued) revert FeedNotQueued();
        if (block.timestamp < pf.executeAfter) revert TimelockNotElapsed();

        delete _pendingFeeds[marketId];
        _registerFeed(marketId, pf.poolType, pf.pool, pf.baseToken, pf.twapWindow);
    }

    function getPendingFeed(uint256 marketId) external view returns (PendingFeed memory) {
        return _pendingFeeds[marketId];
    }

    /// @notice Permissionless observation refresh. Slides the 2-slot window whenever at least
    ///         `twapWindow` seconds have passed since `currTimestamp`.
    function update(uint256 marketId) external override {
        MarketFeed storage f = feeds[marketId];
        if (!f.exists) revert MarketNotFound();

        uint32 nowTs = uint32(block.timestamp);
        uint32 elapsed;
        unchecked {
            elapsed = nowTs - f.currTimestamp;
        }
        if (elapsed < f.twapWindow) return;

        if (f.poolType == PoolType.V2) {
            uint256 cum = _currentV2Cumulative(f.pool, f.baseIsToken0);
            f.prevTimestamp = f.currTimestamp;
            f.prevV2Cumulative = f.currV2Cumulative;
            f.currTimestamp = nowTs;
            f.currV2Cumulative = cum;
        } else {
            int56 tickCum = _currentV3TickCumulative(f.pool);
            f.prevTimestamp = f.currTimestamp;
            f.prevV3TickCumulative = f.currV3TickCumulative;
            f.currTimestamp = nowTs;
            f.currV3TickCumulative = tickCum;
        }

        // H-01 & M-03 fix: Slide pool WBNB depth snapshots on TWAP window boundary.
        // Downward drops apply immediately; upward growth is rate-capped at max(+10%/window, MIN_POOL_WBNB)
        // to defeat flash-liquidity OI cap bypasses while preventing permanent 0-latch on V3 out-of-range ticks.
        uint256 liveWbnb = _poolQuoteWbnb(f.poolType, f.pool, f.baseIsToken0);
        uint256 maxUpWbnb = Math.max(
            Math.mulDiv(f.currPoolWbnb, MAX_DEPTH_GROWTH_BPS, BPS),
            MIN_POOL_WBNB
        );
        f.prevPoolWbnb = f.currPoolWbnb;
        f.currPoolWbnb = Math.min(liveWbnb, maxUpWbnb);

        (uint256 spot, uint256 twap,) = _getPrices(f);
        emit OracleUpdated(marketId, nowTs, spot, twap);
    }

    function marketExists(uint256 marketId) external view override returns (bool) {
        return feeds[marketId].exists;
    }

    function getPoolType(uint256 marketId) external view override returns (uint8) {
        MarketFeed storage f = feeds[marketId];
        if (!f.exists) revert MarketNotFound();
        return uint8(f.poolType);
    }

    /// @notice Returns conservative, flash-liquidity-resistant WBNB quote depth backing the pool:
    ///         min(liveWbnb, prevPoolWbnb, currPoolWbnb), where liveWbnb is synced WBNB reserve (V2)
    ///         or min(WBNB balance, active in-range virtual WBNB) (V3).
    function getPoolQuoteWbnb(uint256 marketId) external view override returns (uint256 quoteWbnb) {
        MarketFeed storage f = feeds[marketId];
        if (!f.exists) revert MarketNotFound();
        uint256 liveWbnb = _poolQuoteWbnb(f.poolType, f.pool, f.baseIsToken0);
        return Math.min(liveWbnb, Math.min(f.prevPoolWbnb, f.currPoolWbnb));
    }

    /// @notice Returns live spot price, sliding TWAP price (both in 1e30), and last observation time.
    function getPrices(uint256 marketId)
        external
        view
        override
        returns (uint256 spotPrice, uint256 twapPrice, uint256 lastUpdatedAt)
    {
        MarketFeed storage f = feeds[marketId];
        if (!f.exists) revert MarketNotFound();
        return _getPrices(f);
    }

    /// @notice Conservative execution price using min/max(spot, twap) + spot-vs-TWAP deviation in bps:
    ///         - Open Long  / Close Short => max(spot, twap)
    ///         - Open Short / Close Long  => min(spot, twap)
    function getExecutionPrice(
        uint256 marketId,
        bool isLong,
        bool isOpen
    )
        external
        view
        override
        returns (
            uint256 execPrice,
            uint256 spotPrice,
            uint256 twapPrice,
            uint256 deviationBps
        )
    {
        MarketFeed storage f = feeds[marketId];
        if (!f.exists) revert MarketNotFound();

        (spotPrice, twapPrice,) = _getPrices(f);

        bool takeHigher = (isLong && isOpen) || (!isLong && !isOpen);
        if (takeHigher) {
            execPrice = spotPrice >= twapPrice ? spotPrice : twapPrice;
        } else {
            execPrice = spotPrice <= twapPrice ? spotPrice : twapPrice;
        }

        uint256 diff = spotPrice >= twapPrice ? (spotPrice - twapPrice) : (twapPrice - spotPrice);
        deviationBps = Math.mulDiv(diff, BPS, twapPrice);
    }

    // -------------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------------

    function _validatePool(
        PoolType poolType,
        address pool,
        address baseToken,
        uint32 twapWindow
    ) internal view returns (bool baseIsToken0, uint8 baseDec, uint8 quoteDec, uint256 quoteWbnb) {
        if (pool == address(0) || baseToken == address(0)) revert ZeroAddress();
        if (baseToken == wbnb) revert InvalidPoolToken();
        if (twapWindow < MIN_TWAP_WINDOW || twapWindow > MAX_TWAP_WINDOW) revert InvalidWindow();

        address t0;
        address t1;
        if (poolType == PoolType.V2) {
            if (v2Factory.getPair(baseToken, wbnb) != pool) revert InvalidFactoryPool();
            t0 = IPancakeV2PairV3(pool).token0();
            t1 = IPancakeV2PairV3(pool).token1();
        } else {
            uint24 fee = IPancakeV3PoolV3(pool).fee();
            if (v3Factory.getPool(baseToken, wbnb, fee) != pool) revert InvalidFactoryPool();
            t0 = IPancakeV3PoolV3(pool).token0();
            t1 = IPancakeV3PoolV3(pool).token1();
        }

        if (baseToken == t0 && wbnb == t1) {
            baseIsToken0 = true;
        } else if (baseToken == t1 && wbnb == t0) {
            baseIsToken0 = false;
        } else {
            revert InvalidPoolToken();
        }

        baseDec = IERC20DecimalsV3(baseToken).decimals();
        quoteDec = IERC20DecimalsV3(wbnb).decimals();
        if (baseDec > 18 || quoteDec > 18) revert UnsupportedDecimals();

        quoteWbnb = _poolQuoteWbnb(poolType, pool, baseIsToken0);
        if (quoteWbnb < MIN_POOL_WBNB) revert InsufficientPoolLiquidity();
    }

    function _registerFeed(
        uint256 marketId,
        PoolType poolType,
        address pool,
        address baseToken,
        uint32 twapWindow
    ) internal {
        if (feeds[marketId].exists) revert MarketAlreadyExists();
        (bool baseIsToken0, uint8 baseDec, uint8 quoteDec, uint256 quoteWbnb) = _validatePool(
            poolType,
            pool,
            baseToken,
            twapWindow
        );

        uint32 nowTs = uint32(block.timestamp);
        MarketFeed storage f = feeds[marketId];
        f.exists = true;
        f.poolType = poolType;
        f.pool = pool;
        f.baseToken = baseToken;
        f.quoteToken = wbnb;
        f.baseIsToken0 = baseIsToken0;
        f.baseDecimals = baseDec;
        f.quoteDecimals = quoteDec;
        f.twapWindow = twapWindow;
        f.prevTimestamp = nowTs;
        f.currTimestamp = nowTs;
        f.prevPoolWbnb = quoteWbnb;
        f.currPoolWbnb = quoteWbnb;

        if (poolType == PoolType.V2) {
            uint256 cum = _currentV2Cumulative(pool, baseIsToken0);
            f.prevV2Cumulative = cum;
            f.currV2Cumulative = cum;
        } else {
            int56 tickCum = _currentV3TickCumulative(pool);
            f.prevV3TickCumulative = tickCum;
            f.currV3TickCumulative = tickCum;
        }

        emit MarketFeedRegistered(marketId, poolType, pool, baseToken, wbnb, twapWindow, quoteWbnb);
    }

    function _poolQuoteWbnb(
        PoolType poolType,
        address pool,
        bool baseIsToken0
    ) internal view returns (uint256) {
        if (poolType == PoolType.V2) {
            (uint112 r0, uint112 r1,) = IPancakeV2PairV3(pool).getReserves();
            return baseIsToken0 ? uint256(r1) : uint256(r0);
        } else {
            uint128 activeLiq = IPancakeV3PoolV3(pool).liquidity();
            if (activeLiq == 0) return 0;
            (uint160 sqrtPriceX96,,,,,,) = IPancakeV3PoolV3(pool).slot0();
            if (sqrtPriceX96 == 0) return 0;

            // Active in-range virtual WBNB depth at current tick:
            // token1 = WBNB (baseIsToken0): y = L * sqrtPriceX96 / 2^96
            // token0 = WBNB (!baseIsToken0): x = L * 2^96 / sqrtPriceX96
            uint256 virtualWbnb = baseIsToken0
                ? Math.mulDiv(uint256(activeLiq), uint256(sqrtPriceX96), Q96)
                : Math.mulDiv(uint256(activeLiq), Q96, uint256(sqrtPriceX96));
            uint256 actualWbnb = IERC20DecimalsV3(wbnb).balanceOf(pool);
            return Math.min(actualWbnb, virtualWbnb);
        }
    }

    function _getPrices(MarketFeed storage f)
        internal
        view
        returns (uint256 spotPrice, uint256 twapPrice, uint256 lastUpdatedAt)
    {
        uint32 nowTs = uint32(block.timestamp);
        uint32 dtCurr;
        uint32 dtPrev;
        unchecked {
            dtCurr = nowTs - f.currTimestamp;
            dtPrev = nowTs - f.prevTimestamp;
        }

        bool useCurr;
        uint32 dt;
        if (dtCurr >= f.twapWindow) {
            useCurr = true;
            dt = dtCurr;
        } else if (dtPrev >= f.twapWindow) {
            useCurr = false;
            dt = dtPrev;
        } else {
            revert TwapNotReady();
        }

        if (f.poolType == PoolType.V2) {
            spotPrice = _v2SpotPrice(f);
            uint256 cumNow = _currentV2Cumulative(f.pool, f.baseIsToken0);
            uint256 cumAnchor = useCurr ? f.currV2Cumulative : f.prevV2Cumulative;
            uint256 cumDelta;
            unchecked {
                cumDelta = cumNow - cumAnchor;
            }
            uint256 avgPriceX112 = cumDelta / uint256(dt);
            twapPrice = _scaleX112To1e30(avgPriceX112, f.baseDecimals, f.quoteDecimals);
        } else {
            (uint160 spotSqrtX96,,,,,,) = IPancakeV3PoolV3(f.pool).slot0();
            spotPrice = _sqrtPriceX96To1e30(spotSqrtX96, f.baseIsToken0, f.baseDecimals, f.quoteDecimals);

            // V3-05 fix: Prefer native V3 ring-buffer observe([twapWindow, 0]) for an always-fresh
            // exact twapWindow TWAP even if keeper updates lag; fall back to 2-slot sliding anchor
            // if pool observation cardinality does not yet span twapWindow.
            int24 avgTick;
            uint32[] memory twoPoint = new uint32[](2);
            twoPoint[0] = f.twapWindow;
            twoPoint[1] = 0;
            try IPancakeV3PoolV3(f.pool).observe(twoPoint) returns (
                int56[] memory tickCumulatives,
                uint160[] memory
            ) {
                int56 tickDelta = tickCumulatives[1] - tickCumulatives[0];
                int56 dtSigned = int56(uint56(f.twapWindow));
                avgTick = int24(tickDelta / dtSigned);
                if (tickDelta < 0 && (tickDelta % dtSigned != 0)) {
                    avgTick--;
                }
            } catch {
                int56 tickCumNow = _currentV3TickCumulative(f.pool);
                int56 tickAnchor = useCurr ? f.currV3TickCumulative : f.prevV3TickCumulative;
                int56 tickDelta = tickCumNow - tickAnchor;
                int56 dtSigned = int56(uint56(dt));
                avgTick = int24(tickDelta / dtSigned);
                if (tickDelta < 0 && (tickDelta % dtSigned != 0)) {
                    avgTick--;
                }
            }
            uint160 twapSqrtX96 = TickMath.getSqrtRatioAtTick(avgTick);
            twapPrice = _sqrtPriceX96To1e30(twapSqrtX96, f.baseIsToken0, f.baseDecimals, f.quoteDecimals);
        }

        if (spotPrice == 0 || twapPrice == 0) revert InvalidReserves();
        lastUpdatedAt = f.currTimestamp;
    }

    function _v2SpotPrice(MarketFeed storage f) internal view returns (uint256) {
        (uint112 r0, uint112 r1,) = IPancakeV2PairV3(f.pool).getReserves();
        if (r0 == 0 || r1 == 0) revert InvalidReserves();
        (uint256 rBase, uint256 rQuote) = f.baseIsToken0
            ? (uint256(r0), uint256(r1))
            : (uint256(r1), uint256(r0));
        return _scaleRatioTo1e30(rQuote, rBase, f.baseDecimals, f.quoteDecimals);
    }

    function _currentV2Cumulative(address pool, bool baseIsToken0) internal view returns (uint256 cum) {
        IPancakeV2PairV3 pair = IPancakeV2PairV3(pool);
        (uint112 r0, uint112 r1, uint32 blockTimestampLast) = pair.getReserves();
        if (r0 == 0 || r1 == 0) revert InvalidReserves();

        cum = baseIsToken0 ? pair.price0CumulativeLast() : pair.price1CumulativeLast();
        uint32 blockTimestamp = uint32(block.timestamp % 2 ** 32);
        if (blockTimestamp != blockTimestampLast) {
            unchecked {
                uint32 timeElapsed = blockTimestamp - blockTimestampLast;
                uint256 priceX112 = baseIsToken0
                    ? (uint256(r1) << 112) / uint256(r0)
                    : (uint256(r0) << 112) / uint256(r1);
                cum += priceX112 * uint256(timeElapsed);
            }
        }
    }

    function _currentV3TickCumulative(address pool) internal view returns (int56) {
        uint32[] memory secondsAgos = new uint32[](1);
        secondsAgos[0] = 0;
        (int56[] memory tickCumulatives,) = IPancakeV3PoolV3(pool).observe(secondsAgos);
        return tickCumulatives[0];
    }

    function _scaleRatioTo1e30(
        uint256 num,
        uint256 den,
        uint8 baseDec,
        uint8 quoteDec
    ) internal pure returns (uint256) {
        if (baseDec >= quoteDec) {
            uint256 scale = PRICE_PRECISION * (10 ** (baseDec - quoteDec));
            return Math.mulDiv(num, scale, den);
        } else {
            uint256 scale = 10 ** (quoteDec - baseDec);
            return Math.mulDiv(num, PRICE_PRECISION, den * scale);
        }
    }

    function _scaleX112To1e30(
        uint256 priceX112,
        uint8 baseDec,
        uint8 quoteDec
    ) internal pure returns (uint256) {
        if (baseDec >= quoteDec) {
            uint256 scale = PRICE_PRECISION * (10 ** (baseDec - quoteDec));
            return Math.mulDiv(priceX112, scale, Q112);
        } else {
            uint256 denom = Q112 * (10 ** (quoteDec - baseDec));
            return Math.mulDiv(priceX112, PRICE_PRECISION, denom);
        }
    }

    function _sqrtPriceX96To1e30(
        uint160 sqrtPriceX96,
        bool baseIsToken0,
        uint8 baseDec,
        uint8 quoteDec
    ) internal pure returns (uint256) {
        if (sqrtPriceX96 == 0) revert InvalidReserves();
        uint256 ratioX128 = Math.mulDiv(uint256(sqrtPriceX96), uint256(sqrtPriceX96), uint256(1) << 64);
        if (ratioX128 == 0) revert InvalidReserves();

        if (baseIsToken0) {
            return _scaleRatioTo1e30(ratioX128, Q128, baseDec, quoteDec);
        } else {
            return _scaleRatioTo1e30(Q128, ratioX128, baseDec, quoteDec);
        }
    }
}
