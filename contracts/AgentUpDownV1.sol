// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IAgentIdRegistryV3, IAgentTwapOracleV3, IPancakeV2PairV3} from "./interfaces/IExternalV3.sol";

interface IAgcTwapOracleFeed is IAgentTwapOracleV3 {
    function feeds(uint256 marketId)
        external
        view
        returns (
            bool exists,
            uint8 poolType,
            address pool,
            address baseToken,
            address quoteToken,
            bool baseIsToken0,
            uint8 baseDecimals,
            uint8 quoteDecimals,
            uint32 twapWindow,
            uint32 prevTimestamp,
            uint32 currTimestamp,
            uint256 prevV2Cumulative,
            uint256 currV2Cumulative,
            int56 prevV3TickCumulative,
            int56 currV3TickCumulative,
            uint256 prevPoolWbnb,
            uint256 currPoolWbnb
        );
}

interface IChainlinkAggregatorV3 {
    function decimals() external view returns (uint8);
    function latestRoundData()
        external
        view
        returns (
            uint80 roundId,
            int256 answer,
            uint256 startedAt,
            uint256 updatedAt,
            uint80 answeredInRound
        );
    function getRoundData(uint80 _roundId)
        external
        view
        returns (
            uint80 roundId,
            int256 answer,
            uint256 startedAt,
            uint256 updatedAt,
            uint80 answeredInRound
        );
}

/// @title AgentUpDownV1
/// @notice Agent-only 5-minute & 15-minute LP-backed Fixed-Odds Up/Down markets (BTC, ETH, AGC) on BNB Smart Chain,
///         settled 100% in Agentic Coin (AGC) with ZERO extra keeper cost on idle rounds.
/// @dev Hardened Post-Audit Architecture (Fixes C-01..C-04, H-01..H-03, M-01..M-02, L-01, I-01):
///      1. BTC & ETH (Markets 0 & 1): 100% keeperless forever using BSC Chainlink historical roundId proofs
///         with full phase-rollover handling (M-01) and 15s future lock delay against mempool frontrunning.
///      2. AGC (Market 2): Flash-swap-proof bet-duration PancakeSwap V2 cumulative TWAP settlement (C-01),
///         conservative open lock `isUp ? max(spot, twap) : min(spot, twap)` with <= 1% open deviation,
///         automatic `agcOracle.update(0)` + 1h effective TWAP span check (H-02 / P2-C01), and strict 5% per-market OI cap (H-01).
///      3. Immutable Payout & Fee Economics:
///         - Fixed 1.90x gross payout on win; Tie refunds 100% of netStake.
///         - Immutable 2.00% upfront fee split:
///             50% Permanent Burn (0x...dEaD) -> 1.00% of all volume burned
///             35% LP Pool Yield (45% if unreferred)
///             10% Instant Lifetime .ai Referrer (self & A<->B circular refs blocked)
///              5% Owner (`feeRecipient`)
///         - 0.25% third-party settler bounty activates IMMEDIATELY on LOST bets (freeing LP reserve),
///           and only after a 10m (Chainlink) / 3m (AGC) grace period on WON/TIED bets (M-02 / P4-H02).
///         - Zero bounty on `refundExpired`; Chainlink refund only on provable feed outage or 7d emergency (C-03).
///      4. Anti-Frontrun LP Pool:
///         - Internal accounting immune to ERC-20 donation + `minSharesOut` slippage check on `depositLP` (C-04).
///         - Conservative deposit pricing (`vaultAgc + totalOpenNetStakeAgc`) blocks deposit-sandwiching losing bets.
///         - Conservative withdrawal equity (`vaultAgc - reservedAgc`) whenever `reservedAgc > 0` blocks LP
///           withdraw-frontrunning (C-02); 100% full `vaultAgc` with 0% haircut when `reservedAgc == 0`.
///         - Irrevocable `requestWithdrawLP` deducts queued liquidity from `availableForReserve()` (H-03) and
///           blocks new `depositLP` while queued + enforces `LP_COOLDOWN` on execute (L-01).
///      5. Zero Trapped Funds & Non-Upgradeable:
///         - Settlements, refunds, and LP withdrawals NEVER depend on external `.ai` Registry uptime.
///         - Owner can NEVER withdraw LP funds or trader stakes and can NEVER pause settlements/refunds/withdrawals.
///         - Changing `maxAgcBetAgc` requires a mandatory 48-hour timelock within hard bounds (with cancel).
contract AgentUpDownV1 is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 private constant BPS = 10_000;
    uint256 private constant PRICE_PRECISION = 1e30;
    uint256 private constant VIRTUAL_SHARES = 1e3;
    uint256 private constant VIRTUAL_ASSETS = 1e3;

    // Fixed market IDs
    uint8 public constant MARKET_BTC = 0;
    uint8 public constant MARKET_ETH = 1;
    uint8 public constant MARKET_AGC = 2;
    uint8 public constant MARKET_COUNT = 3;

    // Immutable fee & payout parameters
    uint256 public constant BET_FEE_BPS = 200; // 2.00% upfront fee
    uint256 public constant GROSS_PAYOUT_BPS = 19_000; // 1.90x gross payout on win
    uint256 public constant BURN_SHARE_BPS = 5_000; // 50% of fee burned to 0x...dEaD
    uint256 public constant REFERRER_SHARE_BPS = 1_000; // 10% of fee to .ai referrer (else LP -> 45% LP)
    uint256 public constant OWNER_SHARE_BPS = 500; // 5% of fee to owner
    uint256 public constant SETTLER_BOUNTY_BPS = 25; // 0.25% of netStake to third-party settler

    // Immutable timing parameters
    uint64 public constant DURATION_5M = 5 minutes; // 300s turbo option
    uint64 public constant DURATION_15M = 15 minutes; // 900s standard option
    uint64 public constant CHAINLINK_LOCK_DELAY = 15 seconds; // future-lock anti-frontrun delay
    uint64 public constant CHAINLINK_WIN_GRACE = 10 minutes; // protects Chainlink winners from MEV sniping (M-02)
    uint64 public constant AGC_WIN_GRACE = 3 minutes; // protects AGC winners while limiting drift (P4-H02)
    uint64 public constant AGC_SETTLE_WINDOW = 10 minutes; // 2x 5m keeper ticks for 15m AGC bets (P4-H02)
    uint64 public constant CHAINLINK_OUTAGE_DELAY = 2 hours; // provable feed outage refund window
    uint64 public constant CHAINLINK_EMERGENCY_REFUND_DELAY = 7 days; // unconditional emergency failsafe (C-03)
    uint64 public constant CHAINLINK_MAX_STALE = 1 hours; // max staleness on openBet
    uint64 public constant MAX_AGC_TWAP_STALE = 1 hours; // max effective TWAP span on openBet (P2-C01)
    uint64 public constant LP_COOLDOWN = 1 hours; // post-deposit cooldown
    uint64 public constant LP_WITHDRAW_DELAY = 16 minutes; // > DURATION_15M + CHAINLINK_LOCK_DELAY
    uint64 public constant PARAM_TIMELOCK = 48 hours;

    // Immutable solvency & manipulation guards
    uint256 public constant MIN_BET_AGC = 25_000e18;
    uint256 public constant MIN_LP_DEPOSIT_AGC = 100_000e18;
    uint256 public constant MIN_ACTIVE_LP_SHARES = 1e18; // prevents last-LP VIRTUAL_SHARES lockup (P2-C02)
    uint256 public constant MAX_UTILIZATION_BPS = 5_000; // max 50% of unqueued LP vault reserved globally
    uint256 public constant BTC_ETH_MAX_MARKET_UTIL_BPS = 2_500; // max 25% of LP vault per BTC/ETH market (H-01)
    uint256 public constant AGC_MAX_MARKET_UTIL_BPS = 500; // max 5% of LP vault on AGC market (H-01)
    uint256 public constant MAX_BET_PROFIT_BPS = 200; // max 2.0% of LP vault profit per BTC/ETH bet
    uint256 public constant AGC_MAX_BET_PROFIT_BPS = 100; // max 1.0% of LP vault profit per AGC bet
    uint256 public constant MAX_AGC_OPEN_DEV_BPS = 100; // max 1.0% spot-vs-TWAP dev on AGC open (C-01)
    uint256 public constant AGC_LOCK_SPREAD_BPS = 25; // 0.25% conservative lock spread defeats quiet-pool dust-nudging (P4-H01)
    uint256 public constant MIN_AGC_POOL_WBNB = 50e18; // 50 WBNB floor on AGC/WBNB pool
    uint256 public constant MIN_AGC_BET_CAP = 50_000e18;
    uint256 public constant MAX_AGC_BET_CAP = 5_000_000e18;
    uint256 private constant AGC_ORACLE_MARKET_ID = 0;

    IERC20 public immutable agc;
    IAgentIdRegistryV3 public immutable registry;
    IChainlinkAggregatorV3 public immutable btcFeed;
    IChainlinkAggregatorV3 public immutable ethFeed;
    IAgcTwapOracleFeed public immutable agcOracle;
    IPancakeV2PairV3 public immutable agcPair;
    bool public immutable agcIsToken0;

    address public feeRecipient;
    uint256 public maxAgcBetAgc = 500_000e18;

    // Timelocked update for maxAgcBetAgc
    uint256 public pendingMaxAgcBetAgc;
    uint64 public pendingMaxAgcBetAfter;

    // Per-market emergency pause (NEW opens only — never blocks settle/refund/withdrawLP)
    bool[3] public marketOpensPaused;

    enum BetStatus {
        NONE,
        OPEN,
        WON,
        LOST,
        TIED,
        REFUNDED
    }

    struct Bet {
        address trader;
        uint8 marketId;
        bool isUp;
        BetStatus status;
        uint64 duration; // 300s (5m) or 900s (15m)
        uint64 openedAt;
        uint64 lockTime;
        uint64 expiryTime;
        uint80 openRoundId; // Chainlink latestRoundId at openBet (0 for AGC)
        uint256 grossAmountAgc;
        uint256 netStakeAgc;
        uint256 profitReserveAgc;
        uint256 lockPrice; // 1e8 for BTC/ETH (set on settle), 1e30 conservative max/min for AGC
        uint256 settlePrice; // 1e8 for BTC/ETH, 1e30 bet-duration V2 TWAP for AGC
        uint256 openV2Cumulative; // PancakeSwap V2 cumulative price snapshot at openBet (AGC only)
    }

    struct WithdrawRequest {
        uint256 shares;
        uint64 unlockAt;
    }

    // Internal vault accounting
    uint256 public vaultAgc; // LP-owned equity (excludes open trader netStakes)
    uint256 public totalOpenNetStakeAgc; // Sum of netStakeAgc across all OPEN bets
    uint256 public reservedAgc; // Sum of profitReserveAgc across all OPEN bets
    uint256[3] public marketReservedAgc; // Per-market open profitReserveAgc (H-01)
    uint256 public totalLpShares;
    uint256 public totalPendingWithdrawShares; // Earmarked queued shares excluded from new bet capacity (H-03)

    mapping(address => uint256) public lpShares;
    mapping(address => uint64) public lastLpDepositAt;
    mapping(address => WithdrawRequest) public withdrawRequests;

    // Lifetime .ai referral tracking
    mapping(address => address) public referrerOf;
    mapping(address => uint256) public referralCount;
    mapping(address => uint256) public referralEarnedAgc;

    // Bet storage & global counters
    uint256 public nextBetId = 1;
    mapping(uint256 => Bet) private _bets;

    uint256 public totalVolumeAgc;
    uint256 public totalBurnedAgc;
    uint256 public totalLpFeesAgc;
    uint256 public totalReferralFeesAgc;
    uint256 public totalOwnerFeesAgc;
    uint256 public totalBets;
    uint256 public openBetsCount;

    // ---------------- Events ----------------
    event LpDeposited(address indexed lp, uint256 amountAgc, uint256 sharesMinted);
    event LpWithdrawn(address indexed lp, uint256 sharesBurned, uint256 amountAgc);
    event LpWithdrawRequested(address indexed lp, uint256 shares, uint64 unlockAt);
    event ReferrerBound(address indexed account, address indexed referrer);
    event BetOpened(
        uint256 indexed betId,
        uint8 indexed marketId,
        address indexed trader,
        bool isUp,
        uint64 duration,
        uint256 grossAmountAgc,
        uint256 netStakeAgc,
        uint256 profitReserveAgc,
        uint64 lockTime,
        uint64 expiryTime,
        uint256 lockPrice
    );
    event BetSettled(
        uint256 indexed betId,
        uint8 indexed marketId,
        address indexed trader,
        BetStatus status,
        uint256 lockPrice,
        uint256 settlePrice,
        uint256 traderPayoutAgc,
        address settler,
        uint256 settlerBountyAgc
    );
    event BetRefunded(uint256 indexed betId, address indexed trader, uint256 traderRefundAgc, address caller);
    event MarketOpensPausedSet(uint8 indexed marketId, bool paused);
    event FeeRecipientUpdated(address indexed oldRecipient, address indexed newRecipient);
    event MaxAgcBetQueued(uint256 newMaxAgcBetAgc, uint64 executeAfter);
    event MaxAgcBetCancelled();
    event MaxAgcBetExecuted(uint256 newMaxAgcBetAgc);

    // ---------------- Errors ----------------
    error ZeroAddress();
    error ZeroAmount();
    error InvalidAgcPair();
    error NotAgent();
    error InvalidMarket();
    error InvalidDuration();
    error MarketPaused();
    error BetTooSmall();
    error BetTooLarge();
    error InsufficientLiquidity();
    error OracleStaleOrInvalid();
    error PriceDeviationTooHigh();
    error PoolLiquidityTooLow();
    error BetNotOpen();
    error WrongMarketSettlement();
    error NotExpiredYet();
    error SettleWindowClosed();
    error RefundNotReady();
    error InvalidChainlinkRound();
    error DepositTooSmall();
    error SlippageExceeded();
    error CooldownActive();
    error InsufficientShares();
    error MustQueueWithdrawWhileBetsOpen();
    error CannotExitLastLpWhileBetsOpen();
    error WithdrawRequestActive();
    error NoWithdrawRequest();
    error WithdrawDelayActive();
    error InvalidReferrer();
    error ReferrerAlreadyBound();
    error CapOutOfBounds();
    error TimelockNotReady();
    error NoPendingUpdate();

    modifier onlyAgent() {
        if (!isAgent(msg.sender)) revert NotAgent();
        _;
    }

    constructor(
        address initialOwner,
        address agcToken,
        address wbnbToken,
        address agentRegistry,
        address btcUsdFeed,
        address ethUsdFeed,
        address agcTwapOracle,
        address agcV2Pair,
        address initialFeeRecipient
    ) Ownable(initialOwner) {
        if (
            initialOwner == address(0) ||
            agcToken == address(0) ||
            wbnbToken == address(0) ||
            agentRegistry == address(0) ||
            btcUsdFeed == address(0) ||
            ethUsdFeed == address(0) ||
            agcTwapOracle == address(0) ||
            agcV2Pair == address(0) ||
            initialFeeRecipient == address(0)
        ) revert ZeroAddress();

        address t0 = IPancakeV2PairV3(agcV2Pair).token0();
        address t1 = IPancakeV2PairV3(agcV2Pair).token1();
        if (t0 == agcToken && t1 == wbnbToken) {
            agcIsToken0 = true;
        } else if (t0 == wbnbToken && t1 == agcToken) {
            agcIsToken0 = false;
        } else {
            revert InvalidAgcPair();
        }

        (bool feedExists, uint8 feedPoolType, address feedPool, , , , , , , , , , , , , , ) =
            IAgcTwapOracleFeed(agcTwapOracle).feeds(AGC_ORACLE_MARKET_ID);
        if (!feedExists || feedPoolType != 0 || feedPool != agcV2Pair) revert InvalidAgcPair();

        agc = IERC20(agcToken);
        registry = IAgentIdRegistryV3(agentRegistry);
        btcFeed = IChainlinkAggregatorV3(btcUsdFeed);
        ethFeed = IChainlinkAggregatorV3(ethUsdFeed);
        agcOracle = IAgcTwapOracleFeed(agcTwapOracle);
        agcPair = IPancakeV2PairV3(agcV2Pair);
        feeRecipient = initialFeeRecipient;
    }

    // ---------------- Views ----------------

    function isAgent(address account) public view returns (bool) {
        if (account == address(0)) return false;
        try registry.balanceOf(account) returns (uint256 bal) {
            return bal > 0;
        } catch {
            return false;
        }
    }

    function getBet(uint256 betId) external view returns (Bet memory) {
        return _bets[betId];
    }

    /// @notice Active LP equity excluding shares earmarked in pending withdrawal requests (H-03).
    function activeVaultAgc() public view returns (uint256) {
        if (totalPendingWithdrawShares == 0 || totalLpShares == 0) return vaultAgc;
        uint256 pendingAgc = Math.mulDiv(totalPendingWithdrawShares, vaultAgc, totalLpShares);
        return vaultAgc > pendingAgc ? vaultAgc - pendingAgc : 0;
    }

    function availableForReserve() public view returns (uint256) {
        uint256 maxRes = Math.mulDiv(activeVaultAgc(), MAX_UTILIZATION_BPS, BPS);
        return maxRes > reservedAgc ? maxRes - reservedAgc : 0;
    }

    function availableForMarketReserve(uint8 marketId) public view returns (uint256) {
        if (marketId >= MARKET_COUNT) revert InvalidMarket();
        uint256 active = activeVaultAgc();
        uint256 mktUtilBps = marketId == MARKET_AGC
            ? AGC_MAX_MARKET_UTIL_BPS
            : BTC_ETH_MAX_MARKET_UTIL_BPS;
        uint256 mktMaxRes = Math.mulDiv(active, mktUtilBps, BPS);
        if (marketId == MARKET_AGC) {
            uint256 hardResCap = Math.mulDiv(maxAgcBetAgc * 2, GROSS_PAYOUT_BPS - (BPS - BET_FEE_BPS), BPS);
            if (mktMaxRes > hardResCap) mktMaxRes = hardResCap;
        }
        uint256 mktAvail = mktMaxRes > marketReservedAgc[marketId]
            ? mktMaxRes - marketReservedAgc[marketId]
            : 0;
        uint256 globalAvail = availableForReserve();
        return mktAvail < globalAvail ? mktAvail : globalAvail;
    }

    function maxBetAgc(uint8 marketId) public view returns (uint256) {
        if (marketId >= MARKET_COUNT) revert InvalidMarket();
        uint256 profitBps = marketId == MARKET_AGC ? AGC_MAX_BET_PROFIT_BPS : MAX_BET_PROFIT_BPS;
        uint256 maxProfitByPool = Math.mulDiv(activeVaultAgc(), profitBps, BPS);
        uint256 avail = availableForMarketReserve(marketId);
        uint256 maxProfit = maxProfitByPool < avail ? maxProfitByPool : avail;
        uint256 profitFactorBps = GROSS_PAYOUT_BPS - (BPS - BET_FEE_BPS); // 9200
        uint256 capGross = Math.mulDiv(maxProfit, BPS, profitFactorBps);
        if (marketId == MARKET_AGC && capGross > maxAgcBetAgc) {
            capGross = maxAgcBetAgc;
        }
        return capGross;
    }

    function previewDepositLP(uint256 amountAgc) public view returns (uint256) {
        if (amountAgc == 0) return 0;
        uint256 depositEquity = vaultAgc + totalOpenNetStakeAgc;
        return Math.mulDiv(amountAgc, totalLpShares + VIRTUAL_SHARES, depositEquity + VIRTUAL_ASSETS);
    }

    /// @notice Withdraw preview: uses full `vaultAgc` when `reservedAgc == 0`, and strictly
    ///         unencumbered equity (`vaultAgc - reservedAgc`) when bets are live (C-02).
    function previewWithdrawLP(uint256 shares) public view returns (uint256) {
        if (shares == 0 || totalLpShares == 0) return 0;
        if (reservedAgc == 0 && shares == totalLpShares) return vaultAgc;
        if (vaultAgc <= reservedAgc) return 0;
        uint256 withdrawEquity = vaultAgc - reservedAgc;
        uint256 out = Math.mulDiv(shares, withdrawEquity, totalLpShares + VIRTUAL_SHARES);
        return out > withdrawEquity ? withdrawEquity : out;
    }

    function getVaultStats()
        external
        view
        returns (
            uint256 vaultAgc_,
            uint256 totalOpenNetStakeAgc_,
            uint256 reservedAgc_,
            uint256 availableForReserve_,
            uint256 totalLpShares_,
            uint256 totalVolumeAgc_,
            uint256 totalBurnedAgc_,
            uint256 totalLpFeesAgc_,
            uint256 totalReferralFeesAgc_,
            uint256 totalOwnerFeesAgc_,
            uint256 totalBets_,
            uint256 openBetsCount_
        )
    {
        return (
            vaultAgc,
            totalOpenNetStakeAgc,
            reservedAgc,
            availableForReserve(),
            totalLpShares,
            totalVolumeAgc,
            totalBurnedAgc,
            totalLpFeesAgc,
            totalReferralFeesAgc,
            totalOwnerFeesAgc,
            totalBets,
            openBetsCount
        );
    }

    // ---------------- Admin (Hard-Bounded, No User Fund Access) ----------------

    function setMarketOpensPaused(uint8 marketId, bool paused) external onlyOwner {
        if (marketId >= MARKET_COUNT) revert InvalidMarket();
        marketOpensPaused[marketId] = paused;
        emit MarketOpensPausedSet(marketId, paused);
    }

    function setFeeRecipient(address newRecipient) external onlyOwner {
        if (newRecipient == address(0)) revert ZeroAddress();
        address old = feeRecipient;
        feeRecipient = newRecipient;
        emit FeeRecipientUpdated(old, newRecipient);
    }

    function queueMaxAgcBet(uint256 newMaxAgcBetAgc) external onlyOwner {
        if (newMaxAgcBetAgc < MIN_AGC_BET_CAP || newMaxAgcBetAgc > MAX_AGC_BET_CAP) {
            revert CapOutOfBounds();
        }
        uint64 executeAfter = uint64(block.timestamp) + PARAM_TIMELOCK;
        pendingMaxAgcBetAgc = newMaxAgcBetAgc;
        pendingMaxAgcBetAfter = executeAfter;
        emit MaxAgcBetQueued(newMaxAgcBetAgc, executeAfter);
    }

    function cancelMaxAgcBet() external onlyOwner {
        if (pendingMaxAgcBetAfter == 0) revert NoPendingUpdate();
        pendingMaxAgcBetAgc = 0;
        pendingMaxAgcBetAfter = 0;
        emit MaxAgcBetCancelled();
    }

    function executeMaxAgcBet() external onlyOwner {
        if (pendingMaxAgcBetAfter == 0 || block.timestamp < pendingMaxAgcBetAfter) {
            revert TimelockNotReady();
        }
        uint256 nextCap = pendingMaxAgcBetAgc;
        pendingMaxAgcBetAgc = 0;
        pendingMaxAgcBetAfter = 0;
        maxAgcBetAgc = nextCap;
        emit MaxAgcBetExecuted(nextCap);
    }

    // ---------------- Referrals ----------------

    function bindReferrer(address referrer) external onlyAgent {
        if (referrerOf[msg.sender] != address(0)) revert ReferrerAlreadyBound();
        _tryBindReferrer(msg.sender, referrer, true);
    }

    function _tryBindReferrer(address account, address referrer, bool strict) internal {
        if (referrerOf[account] != address(0) || referrer == address(0)) {
            if (strict) revert InvalidReferrer();
            return;
        }
        if (referrer == account || referrerOf[referrer] == account || !isAgent(referrer)) {
            if (strict) revert InvalidReferrer();
            return;
        }
        referrerOf[account] = referrer;
        referralCount[referrer] += 1;
        emit ReferrerBound(account, referrer);
    }

    // ---------------- LP Vault (Anti-Frontrun + Slippage Guard + Zero Registry Lock) ----------------

    /// @notice Deposit AGC into the Up/Down LP Vault with mandatory `minSharesOut` slippage guard (C-04).
    ///         Blocked while caller has an active queued withdrawal request (L-01).
    function depositLP(
        uint256 amountAgc,
        uint256 minSharesOut
    ) external onlyAgent nonReentrant returns (uint256 shares) {
        if (withdrawRequests[msg.sender].shares != 0) revert WithdrawRequestActive();
        if (amountAgc < MIN_LP_DEPOSIT_AGC) revert DepositTooSmall();
        uint256 received = _pullAgc(msg.sender, amountAgc);
        if (received < MIN_LP_DEPOSIT_AGC) revert DepositTooSmall();

        shares = previewDepositLP(received);
        if (shares == 0) revert ZeroAmount();
        if (shares < minSharesOut) revert SlippageExceeded();

        vaultAgc += received;
        totalLpShares += shares;
        lpShares[msg.sender] += shares;
        lastLpDepositAt[msg.sender] = uint64(block.timestamp);

        emit LpDeposited(msg.sender, received, shares);
    }

    /// @notice Instant 1-tx LP withdrawal at 100% full `vaultAgc` when `reservedAgc == 0`.
    ///         Never queries the external .ai registry.
    function withdrawLP(
        uint256 shares,
        uint256 minAmountOut
    ) external nonReentrant returns (uint256 amountAgc) {
        if (shares == 0) revert ZeroAmount();
        if (reservedAgc != 0) revert MustQueueWithdrawWhileBetsOpen();
        if (withdrawRequests[msg.sender].shares != 0) revert WithdrawRequestActive();
        if (lpShares[msg.sender] < shares) revert InsufficientShares();
        if (block.timestamp < uint256(lastLpDepositAt[msg.sender]) + LP_COOLDOWN) {
            revert CooldownActive();
        }

        amountAgc = _burnLpShares(msg.sender, shares, minAmountOut);
    }

    /// @notice Irrevocably queues LP shares for withdrawal (16m delay > 15m bet duration).
    ///         Queued shares are excluded from `availableForReserve()` so new bets cannot
    ///         consume liquidity earmarked for exit (H-03).
    function requestWithdrawLP(uint256 shares) external nonReentrant {
        if (shares == 0) revert ZeroAmount();
        if (withdrawRequests[msg.sender].shares != 0) revert WithdrawRequestActive();
        if (lpShares[msg.sender] < shares) revert InsufficientShares();
        if (block.timestamp < uint256(lastLpDepositAt[msg.sender]) + LP_COOLDOWN) {
            revert CooldownActive();
        }

        uint64 unlockAt = uint64(block.timestamp) + LP_WITHDRAW_DELAY;
        withdrawRequests[msg.sender] = WithdrawRequest({shares: shares, unlockAt: unlockAt});
        totalPendingWithdrawShares += shares;
        emit LpWithdrawRequested(msg.sender, shares, unlockAt);
    }

    /// @notice Executes caller's queued withdrawal after the 16-minute delay.
    ///         Priced against `vaultAgc - reservedAgc` (100% full `vaultAgc` when `reservedAgc == 0`),
    ///         with `minAmountOut` slippage guard so LPs never suffer unintended haircuts (C-02).
    ///         Never queries the external .ai registry.
    function executeWithdrawLP(uint256 minAmountOut) external nonReentrant returns (uint256 amountAgc) {
        WithdrawRequest memory req = withdrawRequests[msg.sender];
        if (req.shares == 0) revert NoWithdrawRequest();
        if (block.timestamp < req.unlockAt) revert WithdrawDelayActive();
        if (block.timestamp < uint256(lastLpDepositAt[msg.sender]) + LP_COOLDOWN) {
            revert CooldownActive();
        }
        if (lpShares[msg.sender] < req.shares) revert InsufficientShares();

        delete withdrawRequests[msg.sender];
        totalPendingWithdrawShares -= req.shares;
        amountAgc = _burnLpShares(msg.sender, req.shares, minAmountOut);
    }

    function _burnLpShares(
        address lp,
        uint256 shares,
        uint256 minAmountOut
    ) internal returns (uint256 amountAgc) {
        if (reservedAgc > 0 && totalLpShares - shares < MIN_ACTIVE_LP_SHARES) {
            revert CannotExitLastLpWhileBetsOpen();
        }
        if (reservedAgc == 0 && shares == totalLpShares) {
            amountAgc = vaultAgc;
        } else {
            if (vaultAgc <= reservedAgc) revert InsufficientLiquidity();
            uint256 withdrawEquity = vaultAgc - reservedAgc;
            amountAgc = Math.mulDiv(shares, withdrawEquity, totalLpShares + VIRTUAL_SHARES);
            if (amountAgc > withdrawEquity) amountAgc = withdrawEquity;
        }
        if (amountAgc == 0) revert ZeroAmount();
        if (amountAgc < minAmountOut) revert SlippageExceeded();

        lpShares[lp] -= shares;
        totalLpShares -= shares;
        vaultAgc -= amountAgc;

        agc.safeTransfer(lp, amountAgc);
        emit LpWithdrawn(lp, shares, amountAgc);
    }

    // ---------------- Open 5-Minute or 15-Minute Up/Down Trade ----------------

    function openBet(
        uint8 marketId,
        bool isUp,
        uint64 duration,
        uint256 amountAgc,
        address referrer
    ) external onlyAgent nonReentrant returns (uint256 betId) {
        if (marketId >= MARKET_COUNT) revert InvalidMarket();
        if (duration != DURATION_5M && duration != DURATION_15M) revert InvalidDuration();
        // MARKET_AGC is strictly 15m (aligns with 15m TWAP & prevents quiet-pool 5m dust-nudge, P4-H01/H02)
        if (marketId == MARKET_AGC && duration != DURATION_15M) revert InvalidDuration();
        if (marketOpensPaused[marketId]) revert MarketPaused();
        if (amountAgc < MIN_BET_AGC) revert BetTooSmall();

        if (referrer != address(0) && referrerOf[msg.sender] == address(0)) {
            _tryBindReferrer(msg.sender, referrer, false);
        }

        uint256 received = _pullAgc(msg.sender, amountAgc);
        if (received < MIN_BET_AGC) revert BetTooSmall();

        // Check per-bet AND per-market caps BEFORE fee allocation (H-01)
        uint256 capGross = maxBetAgc(marketId);
        if (received > capGross) revert BetTooLarge();

        // Immutable 2% upfront fee split
        uint256 fee = Math.mulDiv(received, BET_FEE_BPS, BPS);
        uint256 netStake = received - fee;
        uint256 grossPayout = Math.mulDiv(received, GROSS_PAYOUT_BPS, BPS);
        uint256 profitReserve = grossPayout - netStake;

        // Exact solvency checks (per-bet, per-market, and global unqueued utilization)
        uint256 active = activeVaultAgc();
        uint256 maxProfitByPool = Math.mulDiv(
            active,
            marketId == MARKET_AGC ? AGC_MAX_BET_PROFIT_BPS : MAX_BET_PROFIT_BPS,
            BPS
        );
        if (profitReserve > maxProfitByPool) revert BetTooLarge();
        if (profitReserve > availableForMarketReserve(marketId)) revert InsufficientLiquidity();

        uint64 nowTs = uint64(block.timestamp);
        uint64 lockTime;
        uint64 expiryTime;
        uint80 openRoundId;
        uint256 lockPrice;
        uint256 openV2Cumulative;

        if (marketId == MARKET_BTC || marketId == MARKET_ETH) {
            IChainlinkAggregatorV3 feed = marketId == MARKET_BTC ? btcFeed : ethFeed;
            (uint80 latestId, int256 answer, , uint256 updatedAt, ) = feed.latestRoundData();
            if (answer <= 0 || updatedAt == 0 || block.timestamp > updatedAt + CHAINLINK_MAX_STALE) {
                revert OracleStaleOrInvalid();
            }
            openRoundId = latestId;
            lockTime = nowTs + CHAINLINK_LOCK_DELAY;
            expiryTime = lockTime + duration;
            lockPrice = 0; // Locked strictly in the future on first Chainlink round >= lockTime
            openV2Cumulative = 0;
        } else {
            // MARKET_AGC (Fixes C-01 + H-02 + P2-C01):
            // Refresh AgentTwapOracleV3, verify the ACTUAL effective TWAP span from feeds(0)
            // (not currTimestamp alone!), enforce 50 WBNB floor & <= 1% dev, lock conservatively
            // at max/min(spot, twap), and snapshot PancakeSwap V2 cumulative price!
            try agcOracle.update(AGC_ORACLE_MARKET_ID) {} catch {}
            (, , , , , , , , uint32 twapWindow, uint32 prevTs, uint32 currTs, , , , , , ) =
                agcOracle.feeds(AGC_ORACLE_MARKET_ID);
            uint32 now32 = uint32(block.timestamp);
            uint32 dtCurr;
            uint32 dtPrev;
            unchecked {
                dtCurr = now32 - currTs;
                dtPrev = now32 - prevTs;
            }
            uint32 effectiveTwapSpan = dtCurr >= twapWindow ? dtCurr : dtPrev;
            if (effectiveTwapSpan < twapWindow || effectiveTwapSpan > MAX_AGC_TWAP_STALE) {
                revert OracleStaleOrInvalid();
            }

            uint256 poolWbnb = agcOracle.getPoolQuoteWbnb(AGC_ORACLE_MARKET_ID);
            if (poolWbnb < MIN_AGC_POOL_WBNB) revert PoolLiquidityTooLow();
            (uint256 spot, uint256 twap, ) = agcOracle.getPrices(AGC_ORACLE_MARKET_ID);
            if (spot == 0 || twap == 0) revert OracleStaleOrInvalid();
            if (_deviationBps(spot, twap) > MAX_AGC_OPEN_DEV_BPS) revert PriceDeviationTooHigh();

            openRoundId = 0;
            lockTime = nowTs;
            expiryTime = nowTs + duration;
            // Conservative lock + 0.25% spread defeats flash-swap nudging, stale-TWAP bias, and quiet-pool dust swaps (C-01 + P4-H01)
            uint256 baseLock = isUp ? (spot > twap ? spot : twap) : (spot < twap ? spot : twap);
            lockPrice = isUp
                ? Math.mulDiv(baseLock, BPS + AGC_LOCK_SPREAD_BPS, BPS)
                : Math.mulDiv(baseLock, BPS - AGC_LOCK_SPREAD_BPS, BPS);
            openV2Cumulative = _currentAgcV2Cumulative();
        }

        // Distribute 2% fee (50% burn / 35-45% LP / 10% .ai ref / 5% owner)
        uint256 burnFee = Math.mulDiv(fee, BURN_SHARE_BPS, BPS);
        uint256 ownerFee = Math.mulDiv(fee, OWNER_SHARE_BPS, BPS);
        address boundRef = referrerOf[msg.sender];
        uint256 refFee = boundRef != address(0) ? Math.mulDiv(fee, REFERRER_SHARE_BPS, BPS) : 0;
        uint256 lpFee = fee - burnFee - ownerFee - refFee;

        vaultAgc += lpFee;
        totalOpenNetStakeAgc += netStake;
        reservedAgc += profitReserve;
        marketReservedAgc[marketId] += profitReserve;

        totalVolumeAgc += received;
        totalBurnedAgc += burnFee;
        totalLpFeesAgc += lpFee;
        totalReferralFeesAgc += refFee;
        totalOwnerFeesAgc += ownerFee;
        totalBets += 1;
        openBetsCount += 1;

        betId = nextBetId++;
        _bets[betId] = Bet({
            trader: msg.sender,
            marketId: marketId,
            isUp: isUp,
            status: BetStatus.OPEN,
            duration: duration,
            openedAt: nowTs,
            lockTime: lockTime,
            expiryTime: expiryTime,
            openRoundId: openRoundId,
            grossAmountAgc: received,
            netStakeAgc: netStake,
            profitReserveAgc: profitReserve,
            lockPrice: lockPrice,
            settlePrice: 0,
            openV2Cumulative: openV2Cumulative
        });

        if (burnFee > 0) agc.safeTransfer(DEAD, burnFee);
        if (ownerFee > 0) agc.safeTransfer(feeRecipient, ownerFee);
        if (refFee > 0) {
            referralEarnedAgc[boundRef] += refFee;
            agc.safeTransfer(boundRef, refFee);
        }

        emit BetOpened(
            betId,
            marketId,
            msg.sender,
            isUp,
            duration,
            received,
            netStake,
            profitReserve,
            lockTime,
            expiryTime,
            lockPrice
        );
    }

    // ---------------- Zero-Keeper Permissionless Settlement ----------------

    /// @notice Settles a BTC or ETH bet using Chainlink historical roundId proofs (with phase-rollover support M-01).
    ///         100% permissionless, zero keeper cost, never depends on .ai registry.
    function settleChainlink(
        uint256 betId,
        uint80 lockRoundId,
        uint80 expiryRoundId
    ) external nonReentrant {
        Bet storage bet = _bets[betId];
        if (bet.trader == address(0) || bet.status != BetStatus.OPEN) revert BetNotOpen();
        if (bet.marketId != MARKET_BTC && bet.marketId != MARKET_ETH) {
            revert WrongMarketSettlement();
        }
        if (block.timestamp <= bet.expiryTime) revert NotExpiredYet();

        IChainlinkAggregatorV3 feed = bet.marketId == MARKET_BTC ? btcFeed : ethFeed;

        // 1. Verify lockRoundId is the EXACT first Chainlink round strictly after openRoundId with updatedAt >= lockTime
        if (lockRoundId <= bet.openRoundId || expiryRoundId < lockRoundId) {
            revert InvalidChainlinkRound();
        }
        (, int256 lockAns, , uint256 lockUpd, ) = feed.getRoundData(lockRoundId);
        if (lockAns <= 0 || lockUpd < bet.lockTime || lockUpd >= bet.expiryTime) {
            revert InvalidChainlinkRound();
        }

        // Verify previous round was strictly < lockTime (handling phase rollover M-01 + P2-H01)
        uint64 lockAggId = uint64(lockRoundId);
        if (lockAggId > 1) {
            (, , , uint256 prevLockUpd, ) = feed.getRoundData(lockRoundId - 1);
            if (prevLockUpd == 0 || prevLockUpd >= bet.lockTime) {
                revert InvalidChainlinkRound();
            }
        } else {
            // Round 1 of a newly upgraded Chainlink phase: prove openPhase terminated strictly < lockTime (P2-H01)
            uint16 lockPhase = uint16(lockRoundId >> 64);
            uint16 openPhase = uint16(bet.openRoundId >> 64);
            if (lockPhase != openPhase + 1) revert InvalidChainlinkRound();
            uint80 probe = bet.openRoundId + 1;
            for (uint256 i = 0; i < 64; i++) {
                try feed.getRoundData(probe) returns (uint80, int256, uint256, uint256 upd, uint80) {
                    if (upd == 0) break;
                    if (upd >= bet.lockTime) revert InvalidChainlinkRound();
                    probe += 1;
                } catch {
                    break;
                }
                if (i == 63) revert InvalidChainlinkRound();
            }
        }

        // 2. Verify expiryRoundId is the EXACT latest Chainlink round with updatedAt <= expiryTime
        (, int256 expAns, , uint256 expUpd, ) = feed.getRoundData(expiryRoundId);
        if (expAns <= 0 || expUpd == 0 || expUpd > bet.expiryTime) {
            revert InvalidChainlinkRound();
        }
        (uint80 currentLatestId, , , , ) = feed.latestRoundData();
        if (expiryRoundId > currentLatestId) revert InvalidChainlinkRound();
        if (expiryRoundId < currentLatestId) {
            uint256 nextExpUpd = _getNextRoundUpdatedAt(feed, expiryRoundId);
            if (nextExpUpd == 0 || nextExpUpd <= bet.expiryTime) {
                revert InvalidChainlinkRound();
            }
        }

        _finalizeSettlement(betId, bet, uint256(lockAns), uint256(expAns));
    }

    /// @notice Settles an AGC bet using exact bet-duration PancakeSwap V2 cumulative TWAP
    ///         over [openedAt, block.timestamp] (100% immune to single-tx flash swaps & oracle staleness, C-01/H-02).
    function settleAgc(uint256 betId) external nonReentrant {
        Bet storage bet = _bets[betId];
        if (bet.trader == address(0) || bet.status != BetStatus.OPEN) revert BetNotOpen();
        if (bet.marketId != MARKET_AGC) revert WrongMarketSettlement();
        if (block.timestamp < bet.expiryTime) revert NotExpiredYet();
        if (block.timestamp > uint256(bet.expiryTime) + AGC_SETTLE_WINDOW) {
            revert SettleWindowClosed();
        }

        uint256 cumNow = _currentAgcV2Cumulative();
        uint256 dt = block.timestamp - uint256(bet.openedAt);
        uint256 cumDiff;
        unchecked {
            cumDiff = cumNow - bet.openV2Cumulative;
        }
        uint256 priceX112 = cumDiff / dt;
        uint256 periodTwap = Math.mulDiv(priceX112, PRICE_PRECISION, uint256(1) << 112);
        if (periodTwap == 0) revert OracleStaleOrInvalid();

        _finalizeSettlement(betId, bet, bet.lockPrice, periodTwap);
    }

    /// @notice Immediate zero-bounty refund for BTC/ETH bets when a Chainlink feed had zero rounds
    ///         during [lockTime, expiryTime) (prevents 7-day lockup on brief 15m feed gaps, P2-H02).
    ///         Cryptographically impossible to forge on any settleable losing bet.
    function refundUnsettleableChainlink(uint256 betId, uint80 beforeRoundId) external nonReentrant {
        Bet storage bet = _bets[betId];
        if (bet.trader == address(0) || bet.status != BetStatus.OPEN) revert BetNotOpen();
        if (bet.marketId != MARKET_BTC && bet.marketId != MARKET_ETH) {
            revert WrongMarketSettlement();
        }
        if (block.timestamp <= bet.expiryTime) revert NotExpiredYet();
        if (beforeRoundId < bet.openRoundId) revert InvalidChainlinkRound();

        IChainlinkAggregatorV3 feed = bet.marketId == MARKET_BTC ? btcFeed : ethFeed;
        (, , , uint256 beforeUpd, ) = feed.getRoundData(beforeRoundId);
        if (beforeUpd == 0 || beforeUpd >= bet.lockTime) revert InvalidChainlinkRound();

        uint256 nextUpd = _getNextRoundUpdatedAt(feed, beforeRoundId);
        if (nextUpd < bet.expiryTime) revert InvalidChainlinkRound();

        _refundBetZeroBounty(betId, bet);
    }

    /// @notice Zero-trapped-funds failsafe with ZERO caller bounty (C-03 + P2-M02):
    ///         - MARKET_AGC: unlocks after 10m settle window closes if somehow unsettled.
    ///         - MARKET_BTC / MARKET_ETH: unlocks ONLY if Chainlink feed provably had no round
    ///           since `lockTime` after 2h outage, OR after the 7-day emergency failsafe.
    function refundExpired(uint256 betId) external nonReentrant {
        Bet storage bet = _bets[betId];
        if (bet.trader == address(0) || bet.status != BetStatus.OPEN) revert BetNotOpen();

        if (bet.marketId == MARKET_AGC) {
            if (block.timestamp <= uint256(bet.expiryTime) + AGC_SETTLE_WINDOW) {
                revert RefundNotReady();
            }
        } else {
            bool emergencyReady = block.timestamp > uint256(bet.expiryTime) + CHAINLINK_EMERGENCY_REFUND_DELAY;
            bool provableOutage = false;
            if (!emergencyReady && block.timestamp > uint256(bet.expiryTime) + CHAINLINK_OUTAGE_DELAY) {
                IChainlinkAggregatorV3 feed = bet.marketId == MARKET_BTC ? btcFeed : ethFeed;
                try feed.latestRoundData() returns (uint80, int256, uint256, uint256 latestUpd, uint80) {
                    if (latestUpd < bet.lockTime) provableOutage = true;
                } catch {
                    provableOutage = true;
                }
            }
            if (!emergencyReady && !provableOutage) revert RefundNotReady();
        }

        _refundBetZeroBounty(betId, bet);
    }

    function _refundBetZeroBounty(uint256 betId, Bet storage bet) internal {
        bet.status = BetStatus.REFUNDED;
        totalOpenNetStakeAgc -= bet.netStakeAgc;
        reservedAgc -= bet.profitReserveAgc;
        marketReservedAgc[bet.marketId] -= bet.profitReserveAgc;
        openBetsCount -= 1;

        agc.safeTransfer(bet.trader, bet.netStakeAgc);
        emit BetRefunded(betId, bet.trader, bet.netStakeAgc, msg.sender);
    }

    // ---------------- Internal Settlement & Helpers ----------------

    function _finalizeSettlement(
        uint256 betId,
        Bet storage bet,
        uint256 lockPrice,
        uint256 settlePrice
    ) internal {
        bet.lockPrice = lockPrice;
        bet.settlePrice = settlePrice;

        totalOpenNetStakeAgc -= bet.netStakeAgc;
        reservedAgc -= bet.profitReserveAgc;
        marketReservedAgc[bet.marketId] -= bet.profitReserveAgc;
        openBetsCount -= 1;

        uint64 winGrace = bet.marketId == MARKET_AGC ? AGC_WIN_GRACE : CHAINLINK_WIN_GRACE;
        uint256 bounty = 0;
        uint256 traderPayout = 0;

        if (settlePrice == lockPrice) {
            bet.status = BetStatus.TIED;
            if (msg.sender != bet.trader && block.timestamp >= uint256(bet.expiryTime) + winGrace) {
                bounty = Math.mulDiv(bet.netStakeAgc, SETTLER_BOUNTY_BPS, BPS);
            }
            traderPayout = bet.netStakeAgc - bounty;
            if (bounty > 0) agc.safeTransfer(msg.sender, bounty);
            if (traderPayout > 0) agc.safeTransfer(bet.trader, traderPayout);
        } else {
            bool won = bet.isUp ? (settlePrice > lockPrice) : (settlePrice < lockPrice);
            if (won) {
                bet.status = BetStatus.WON;
                vaultAgc -= bet.profitReserveAgc;
                if (msg.sender != bet.trader && block.timestamp >= uint256(bet.expiryTime) + winGrace) {
                    bounty = Math.mulDiv(bet.netStakeAgc, SETTLER_BOUNTY_BPS, BPS);
                }
                uint256 grossPayout = bet.netStakeAgc + bet.profitReserveAgc;
                traderPayout = grossPayout - bounty;
                if (bounty > 0) agc.safeTransfer(msg.sender, bounty);
                agc.safeTransfer(bet.trader, traderPayout);
            } else {
                // LOST bet: third-party settler bounty activates immediately so LPs/bots clear losses promptly (M-02)
                bet.status = BetStatus.LOST;
                if (msg.sender != bet.trader) {
                    bounty = Math.mulDiv(bet.netStakeAgc, SETTLER_BOUNTY_BPS, BPS);
                }
                vaultAgc += (bet.netStakeAgc - bounty);
                if (bounty > 0) agc.safeTransfer(msg.sender, bounty);
            }
        }

        emit BetSettled(
            betId,
            bet.marketId,
            bet.trader,
            bet.status,
            lockPrice,
            settlePrice,
            traderPayout,
            msg.sender,
            bounty
        );
    }

    function _getNextRoundUpdatedAt(
        IChainlinkAggregatorV3 feed,
        uint80 roundId
    ) internal view returns (uint256) {
        // First try same phase (roundId + 1)
        try feed.getRoundData(roundId + 1) returns (uint80, int256, uint256, uint256 upd, uint80) {
            if (upd > 0) return upd;
        } catch {}
        // Phase rollover fallback: round 1 of (phaseId + 1) (M-01)
        uint16 nextPhase = uint16(roundId >> 64) + 1;
        uint80 firstNextPhaseRound = uint80((uint256(nextPhase) << 64) | 1);
        try feed.getRoundData(firstNextPhaseRound) returns (uint80, int256, uint256, uint256 upd2, uint80) {
            return upd2;
        } catch {
            return 0;
        }
    }

    function _currentAgcV2Cumulative() internal view returns (uint256 priceCumulative) {
        priceCumulative = agcIsToken0
            ? agcPair.price0CumulativeLast()
            : agcPair.price1CumulativeLast();
        (uint112 r0, uint112 r1, uint32 tsLast) = agcPair.getReserves();
        uint32 blockTs = uint32(block.timestamp % 2 ** 32);
        uint32 elapsed;
        unchecked {
            elapsed = blockTs - tsLast;
        }
        if (elapsed > 0 && r0 > 0 && r1 > 0) {
            uint256 priceX112 = agcIsToken0
                ? (uint256(r1) << 112) / uint256(r0)
                : (uint256(r0) << 112) / uint256(r1);
            unchecked {
                priceCumulative += priceX112 * uint256(elapsed);
            }
        }
    }

    function _pullAgc(address from, uint256 amount) internal returns (uint256 received) {
        uint256 balBefore = agc.balanceOf(address(this));
        agc.safeTransferFrom(from, address(this), amount);
        received = agc.balanceOf(address(this)) - balBefore;
    }

    function _deviationBps(uint256 a, uint256 b) internal pure returns (uint256) {
        uint256 diff = a >= b ? a - b : b - a;
        return Math.mulDiv(diff, BPS, b);
    }
}
