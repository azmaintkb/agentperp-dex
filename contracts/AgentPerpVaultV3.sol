// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IAgentIdRegistryV3, IAgentTwapOracleV3} from "./interfaces/IExternalV3.sol";

/// @title AgentPerpVaultV3
/// @notice Agent-only continuous perpetual futures DEX on BNB Smart Chain, collateralized and
///         settled 100% in Agentic Coin (AGC).
/// @dev v3 Upgrades & Security Guarantees:
///      1. Unstoppable Exits: Removes the >15% spot/TWAP deviation revert on `closePosition` and
///         `executeTpSl` (retains conservative min/max(spot, twap) pricing so closes can never
///         profit from spot manipulation AND can never be trapped during real volatility).
///         Deviation <= 15% remains strictly enforced on opens and TWAP-only liquidations.
///      2. Fair LP Share Pricing: `depositLP` and `withdrawLP` mark LP equity using O(markets)
///         TWAP-based net unrealized trader PnL (`vaultAgc - netTraderUnrealizedPnl`, safely
///         clamped to solvency bounds), preventing LP dilution/extraction around large moves.
///      3. Stricter V3 Depth Caps: Uses active in-range V3 liquidity from `AgentTwapOracleV3`
///         and caps V3 pool OI at 2.5% of active WBNB depth (vs 5% for V2 pools).
///      4. Timelocked OI Cap Changes: Changing `maxLongOiAgc` / `maxShortOiAgc` requires a
///         mandatory 48-hour timelock (`queueMarketParams` -> `executeMarketParams`).
///         Only emergency `setMarketOpensPaused` (pausing NEW opens) is immediate.
///      5. Approved v3 Fee Split + On-Chain .ai Referrals (0.10% per side):
///         - 50% burned straight to 0x...dEaD
///         - 35% added directly to LP Vault (`vaultAgc`)
///         - 10% sent directly to bound .ai referrer (or added to LP Vault -> 45% LP if unreferred)
///         - 5% sent directly to `feeRecipient` (owner)
///      6. Sponsored Free First Trade (`openFreeTrial`):
///         - Funded 100% by a separate `trialFundAgc` sponsor bucket (zero cost to LPs).
///         - Default: 25,000 AGC x 5x (125,000 AGC) LONG or SHORT on AGCBNB, 0 AGC required.
///         - Hold >= 72h & survive -> keep full 25,000 AGC +/- PnL.
///         - Close < 72h -> keep 100% of profit + 5,000 AGC completion bonus (if held >= 5m);
///           remaining principal recycles back into `trialFundAgc` to fund more .ai agents.
///         - Anti-sybil: 1 free trial per wallet address AND per .ai handle hash.
///         - Updatable future trial parameters via `setTrialConfig` (strict on-chain bounds);
///           each open trial snapshots its own bonus/unlock terms at open so open positions
///           can never be altered retroactively.
///      7. On-Chain Take-Profit / Stop-Loss (`setTpSl` + permissionless `executeTpSl`).
///      8. Zero Trapped Funds: Closing positions, TP/SL exits, and withdrawing unlocked LP never
///         depend on external registry uptime. Owner can NEVER withdraw user collateral or LP funds.
contract AgentPerpVaultV3 is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;

    uint256 private constant PRICE_PRECISION = 1e30;
    uint256 private constant BPS = 10_000;

    // Immutable v3 fee parameters (approved by AGC ecosystem review)
    uint256 public constant TRADE_FEE_BPS = 10; // 0.10% per side (0.20% round-trip)
    uint256 public constant BURN_SHARE_BPS = 5_000; // 50% burned to 0x...dEaD
    uint256 public constant REFERRER_SHARE_BPS = 1_000; // 10% to .ai referrer (else routed to LP -> 45% LP)
    uint256 public constant OWNER_SHARE_BPS = 500; // 5% to owner
    // Remaining 35% (or 45% unreferred) accrues directly into vaultAgc for LPs

    uint256 private constant MAX_LEVERAGE_CEILING = 5; // immutable hard ceiling: 5x
    uint256 private constant MAX_UTILIZATION_BPS = 8_000; // max 80% of vault reserved
    uint256 private constant MAX_PROFIT_MULT = 3; // max profit capped at min(size, 3x collateral)
    uint256 private constant MAINTENANCE_MARGIN_BPS = 500; // 5% of notional size
    uint256 private constant LIQ_REWARD_BPS = 500; // 5% of collateral to liquidator
    uint256 private constant BORROW_FEE_BPS_PER_DAY = 10; // 0.10% of notional / 24h paid to LPs
    uint256 private constant MAX_DEVIATION_BPS = 1_500; // 15% max spot-vs-TWAP deviation (opens & liquidations)
    uint256 private constant MAX_TPSL_DEVIATION_BPS = 200; // 2% max spot-vs-TWAP deviation on permissionless executeTpSl (H-02)
    uint256 private constant MIN_HOLD_SECONDS = 60; // 60s anti-sandwich hold time
    uint256 private constant LP_COOLDOWN = 1 hours; // 1h LP withdrawal cooldown
    uint256 private constant MARKET_TIMELOCK = 48 hours; // 48h timelock on new markets & OI cap updates
    uint256 private constant MAX_OI_TO_V2_POOL_WBNB_BPS = 500; // 5.0% of V2 pool WBNB reserve
    uint256 private constant MAX_OI_TO_V3_POOL_WBNB_BPS = 250; // 2.5% of V3 active in-range WBNB depth
    uint256 private constant AGC_MARKET_ID = 0; // Market 0 is canonical AGC/WBNB
    uint256 public constant MIN_COLLATERAL_AGC = 100_000e18; // 100,000 AGC for regular positions
    uint256 public constant MIN_LP_DEPOSIT_AGC = 100_000e18; // 100,000 AGC

    // Hard bounds on owner-updatable Free Trial config
    uint256 private constant MIN_TRIAL_COLLATERAL_AGC = 5_000e18;
    uint256 private constant MAX_TRIAL_COLLATERAL_AGC = 250_000e18;
    uint64 private constant MAX_TRIAL_BONUS_MIN_HOLD = 24 hours;
    uint64 private constant MAX_TRIAL_UNLOCK_SECONDS = 14 days;
    uint256 private constant MAX_TRIAL_RESERVED_BPS_CEILING = 4_000; // max 40% of LP vault reserved by trials

    IERC20 public immutable agc;
    IAgentIdRegistryV3 public immutable registry;
    IAgentTwapOracleV3 public immutable oracle;

    address public feeRecipient;
    bool public bootstrapFinalized;

    struct Market {
        bool exists;
        bool opensPaused;
        uint8 maxLeverage; // 1..5
        string symbol;
        uint256 maxLongOiAgc;
        uint256 maxShortOiAgc;
        uint256 longOiAgc;
        uint256 shortOiAgc;
        // Exact O(1) TWAP unrealized PnL accumulators (zero drift)
        uint256 longSizeOverEntry;
        uint256 shortSizeOverEntry;
    }

    struct SideCaps {
        uint256 collateralAgc;
        uint256 maxProfitAgc;
    }

    struct PendingMarket {
        bool queued;
        uint64 executeAfter;
        uint8 maxLeverage;
        string symbol;
        uint256 maxLongOiAgc;
        uint256 maxShortOiAgc;
    }

    struct PendingMarketParams {
        bool queued;
        uint64 executeAfter;
        uint256 maxLongOiAgc;
        uint256 maxShortOiAgc;
    }

    struct Position {
        address trader;
        uint64 openedAt;
        uint32 marketId;
        bool isOpen;
        bool isLong;
        bool isTrial;
        uint256 collateralAgc;
        uint256 sizeAgc;
        uint256 sizeOverEntry; // exact cached term removed on close/liquidate (zero drift)
        uint256 maxProfitAgc;
        uint256 entryPrice; // 1e30
        uint256 takeProfitPrice; // 1e30 (0 = disabled)
        uint256 stopLossPrice; // 1e30 (0 = disabled)
        uint128 trialCloseBonusAgc; // snapshotted at open for trial positions
        uint64 trialBonusMinHoldSeconds; // snapshotted at open for trial positions
        uint64 trialUnlockSeconds; // snapshotted at open for trial positions
    }

    struct TrialConfig {
        bool enabled;
        uint8 leverage;
        uint8 maxProfitMult;
        uint16 maxReservedBps;
        uint32 marketId;
        uint64 bonusMinHoldSeconds;
        uint64 unlockSeconds;
        uint128 collateralAgc;
        uint128 closeBonusAgc;
    }

    uint256 public marketCount;
    mapping(uint256 => Market) private _markets;
    mapping(uint256 => mapping(bool => SideCaps)) private _sideCaps;
    mapping(uint256 => PendingMarket) public pendingMarkets;
    mapping(uint256 => PendingMarketParams) public pendingMarketParams;

    uint256 public nextPositionId = 1;
    mapping(uint256 => Position) private _positions;

    // LP Vault state (explicit accounting prevents ERC-4626 donation attacks)
    uint256 public vaultAgc;
    uint256 public totalLpShares;
    mapping(address => uint256) public lpShares;
    mapping(address => uint64) public lastLpDepositAt;

    // Solvency & global stats (exposed via getGlobalCounters() & AgentPerpLensV3.getVaultStats())
    uint256 public reservedAgc;
    uint256 public totalTraderCollateral;
    uint256 private _totalVolumeAgc;
    uint256 private _totalBurnedAgc;
    uint256 private _totalLpFeesAgc;
    uint256 private _totalReferralFeesAgc;
    uint256 private _totalOwnerFeesAgc;
    uint256 private _totalTrades;

    // On-chain .ai Referral tracking
    mapping(address => address) public referrerOf;
    mapping(address => uint256) public referralCount;
    mapping(address => uint256) public referralEarnedAgc;

    // Separate Sponsored Free First-Trade Pool (completely isolated from LP vault & trader margin)
    TrialConfig public trialConfig;
    uint256 public trialFundAgc;
    uint256 public activeTrialReservedAgc;
    uint256 public totalFreeTrialsOpened;
    uint256 public totalTrialPayoutsAgc;
    mapping(address => bool) public freeTrialUsed;
    mapping(bytes32 => bool) public freeTrialUsedByHandle;

    event BootstrapFinalized();
    event MarketQueued(
        uint256 indexed marketId,
        string symbol,
        uint8 maxLeverage,
        uint256 maxLongOiAgc,
        uint256 maxShortOiAgc,
        uint64 executeAfter
    );
    event MarketQueueCancelled(uint256 indexed marketId);
    event MarketAdded(
        uint256 indexed marketId,
        string symbol,
        uint8 maxLeverage,
        uint256 maxLongOiAgc,
        uint256 maxShortOiAgc
    );
    event MarketParamsQueued(
        uint256 indexed marketId,
        uint256 maxLongOiAgc,
        uint256 maxShortOiAgc,
        uint64 executeAfter
    );
    event MarketParamsQueueCancelled(uint256 indexed marketId);
    event MarketParamsUpdated(
        uint256 indexed marketId,
        uint256 maxLongOiAgc,
        uint256 maxShortOiAgc
    );
    event MarketOpensPausedUpdated(uint256 indexed marketId, bool opensPaused);
    event FeeRecipientUpdated(address indexed previousRecipient, address indexed newRecipient);

    event ReferrerBound(address indexed agent, address indexed referrer);
    event TrialPoolFunded(address indexed funder, uint256 amountAgc, uint256 newBalanceAgc);
    event UnusedTrialFundWithdrawn(address indexed to, uint256 amountAgc, uint256 remainingAgc);
    event TrialConfigUpdated(TrialConfig cfg);
    event EmergencyClosedOnDeadOracle(
        uint256 indexed positionId,
        uint256 indexed marketId,
        address indexed trader,
        bool isTrial,
        uint256 payoutAgc,
        uint256 returnedToTrialFundAgc
    );

    event LpDeposited(address indexed agent, uint256 amountAgc, uint256 sharesMinted, uint256 lpEquityAgc);
    event LpWithdrawn(address indexed agent, uint256 sharesBurned, uint256 amountAgc, uint256 lpEquityAgc);

    event FeeDistributed(
        address indexed trader,
        uint256 totalFeeAgc,
        uint256 burnedAgc,
        uint256 lpFeeAgc,
        uint256 referralFeeAgc,
        uint256 ownerFeeAgc
    );
    event PositionOpened(
        uint256 indexed positionId,
        uint256 indexed marketId,
        address indexed trader,
        bool isLong,
        bool isTrial,
        uint256 collateralAgc,
        uint256 sizeAgc,
        uint256 entryPrice
    );
    event CollateralAdded(
        uint256 indexed positionId,
        address indexed trader,
        uint256 addedAgc,
        uint256 newCollateralAgc
    );
    event TpSlUpdated(
        uint256 indexed positionId,
        address indexed trader,
        uint256 takeProfitPrice,
        uint256 stopLossPrice
    );
    event PositionClosed(
        uint256 indexed positionId,
        uint256 indexed marketId,
        address indexed trader,
        bool isTrial,
        address executor,
        uint256 exitPrice,
        int256 pnlAgc,
        uint256 borrowFeeAgc,
        uint256 payoutAgc,
        uint256 returnedToTrialFundAgc
    );
    event PositionLiquidated(
        uint256 indexed positionId,
        uint256 indexed marketId,
        address indexed trader,
        bool isTrial,
        address liquidator,
        uint256 exitPrice,
        uint256 liquidatorRewardAgc,
        uint256 toVaultAgc
    );

    error ZeroAddress();
    error NotAgent();
    error NotPositionOwner();
    error BootstrapAlreadyFinalized();
    error MarketNotFound();
    error MarketOracleMissing();
    error MarketAlreadyQueued();
    error MarketNotQueued();
    error ParamsAlreadyQueued();
    error ParamsNotQueued();
    error TimelockNotElapsed();
    error PoolLiquidityTooLow();
    error MarketOpensPaused();
    error InvalidLeverage();
    error CollateralTooSmall();
    error DepositTooSmall();
    error InsufficientShares();
    error CooldownActive();
    error VaultUtilizationExceeded();
    error OpenInterestExceeded();
    error PriceDeviationTooHigh();
    error SlippageExceeded();
    error MinHoldNotElapsed();
    error PositionNotOpen();
    error NotLiquidatable();
    error TpSlNotTriggered();
    error InvalidTpSl();
    error ZeroAmount();
    error TransferShortfall();
    error InvalidReferrer();
    error ReferrerAlreadyBound();
    error TrialDisabled();
    error FreeTrialAlreadyUsed();
    error InsufficientTrialFund();
    error TrialCapacityExceeded();
    error TrialPositionImmutable();
    error InvalidTrialConfig();
    error OracleStillAlive();
    error ActiveMarketOracleDead();

    modifier onlyAgent() {
        _checkAgent();
        _;
    }

    function _checkAgent() internal view {
        if (!_isAgent(msg.sender)) revert NotAgent();
    }

    constructor(
        address initialOwner,
        address agc_,
        address registry_,
        address oracle_,
        address feeRecipient_
    ) Ownable(initialOwner) {
        if (
            initialOwner == address(0) ||
            agc_ == address(0) ||
            registry_ == address(0) ||
            oracle_ == address(0) ||
            feeRecipient_ == address(0)
        ) revert ZeroAddress();

        agc = IERC20(agc_);
        registry = IAgentIdRegistryV3(registry_);
        oracle = IAgentTwapOracleV3(oracle_);
        feeRecipient = feeRecipient_;

        // Default Free First-Trade campaign: 25,000 AGC x 5x (125,000 AGC) on Market 0 (AGCBNB)
        // < 72h close (held >= 5m): keep 100% profit + 5,000 AGC bonus; principal recycles
        // >= 72h close: keep full 25,000 AGC +/- PnL
        trialConfig = TrialConfig({
            enabled: true,
            leverage: 5,
            maxProfitMult: 2,
            maxReservedBps: 2_500,
            marketId: uint32(AGC_MARKET_ID),
            bonusMinHoldSeconds: 5 minutes,
            unlockSeconds: 72 hours,
            collateralAgc: uint128(25_000e18),
            closeBonusAgc: uint128(5_000e18)
        });
    }

    // -------------------------------------------------------------------------
    // Owner actions (timelocked markets & OI caps, emergency open-pause, trial config)
    // -------------------------------------------------------------------------

    /// @notice Lists initial launch markets during deployment ONLY while zero LP exists and bootstrap is open.
    function addBootstrapMarket(
        uint256 marketId,
        string calldata symbol,
        uint8 maxLeverage,
        uint256 maxLongOiAgc,
        uint256 maxShortOiAgc
    ) external onlyOwner {
        if (bootstrapFinalized || totalLpShares > 0) revert BootstrapAlreadyFinalized();
        _activateMarket(marketId, symbol, maxLeverage, maxLongOiAgc, maxShortOiAgc);
    }

    /// @notice Irreversibly locks bootstrap mode so every future market requires the 48-hour timelock.
    function finalizeBootstrap() external onlyOwner {
        if (bootstrapFinalized) revert BootstrapAlreadyFinalized();
        bootstrapFinalized = true;
        emit BootstrapFinalized();
    }

    /// @notice Queues a new market behind a mandatory 48-hour timelock so LPs have >= 47h to exit.
    function queueMarket(
        uint256 marketId,
        string calldata symbol,
        uint8 maxLeverage,
        uint256 maxLongOiAgc,
        uint256 maxShortOiAgc
    ) external onlyOwner {
        if (pendingMarkets[marketId].queued) revert MarketAlreadyQueued();
        _validateNewMarket(marketId, maxLeverage);

        uint64 executeAfter = uint64(block.timestamp + MARKET_TIMELOCK);
        pendingMarkets[marketId] = PendingMarket({
            queued: true,
            executeAfter: executeAfter,
            maxLeverage: maxLeverage,
            symbol: symbol,
            maxLongOiAgc: maxLongOiAgc,
            maxShortOiAgc: maxShortOiAgc
        });

        emit MarketQueued(marketId, symbol, maxLeverage, maxLongOiAgc, maxShortOiAgc, executeAfter);
    }

    function cancelQueuedMarket(uint256 marketId) external onlyOwner {
        if (!pendingMarkets[marketId].queued) revert MarketNotQueued();
        delete pendingMarkets[marketId];
        emit MarketQueueCancelled(marketId);
    }

    function executeMarket(uint256 marketId) external onlyOwner {
        PendingMarket memory pm = pendingMarkets[marketId];
        if (!pm.queued) revert MarketNotQueued();
        if (block.timestamp < pm.executeAfter) revert TimelockNotElapsed();

        delete pendingMarkets[marketId];
        _activateMarket(marketId, pm.symbol, pm.maxLeverage, pm.maxLongOiAgc, pm.maxShortOiAgc);
    }

    /// @notice Queues OI cap updates behind the mandatory 48-hour timelock (AGC review fix #4).
    function queueMarketParams(
        uint256 marketId,
        uint256 maxLongOiAgc,
        uint256 maxShortOiAgc
    ) external onlyOwner {
        if (!_markets[marketId].exists) revert MarketNotFound();
        if (pendingMarketParams[marketId].queued) revert ParamsAlreadyQueued();

        uint64 executeAfter = uint64(block.timestamp + MARKET_TIMELOCK);
        pendingMarketParams[marketId] = PendingMarketParams({
            queued: true,
            executeAfter: executeAfter,
            maxLongOiAgc: maxLongOiAgc,
            maxShortOiAgc: maxShortOiAgc
        });

        emit MarketParamsQueued(marketId, maxLongOiAgc, maxShortOiAgc, executeAfter);
    }

    function cancelQueuedMarketParams(uint256 marketId) external onlyOwner {
        if (!pendingMarketParams[marketId].queued) revert ParamsNotQueued();
        delete pendingMarketParams[marketId];
        emit MarketParamsQueueCancelled(marketId);
    }

    function executeMarketParams(uint256 marketId) external onlyOwner {
        PendingMarketParams memory pp = pendingMarketParams[marketId];
        if (!pp.queued) revert ParamsNotQueued();
        if (block.timestamp < pp.executeAfter) revert TimelockNotElapsed();

        delete pendingMarketParams[marketId];
        Market storage m = _markets[marketId];
        m.maxLongOiAgc = pp.maxLongOiAgc;
        m.maxShortOiAgc = pp.maxShortOiAgc;

        emit MarketParamsUpdated(marketId, pp.maxLongOiAgc, pp.maxShortOiAgc);
    }

    /// @notice Emergency circuit breaker: pauses or resumes NEW opens only.
    ///         Never blocks closing positions, TP/SL exits, liquidations, or LP withdrawals.
    function setMarketOpensPaused(uint256 marketId, bool opensPaused) external onlyOwner {
        Market storage m = _markets[marketId];
        if (!m.exists) revert MarketNotFound();
        m.opensPaused = opensPaused;
        emit MarketOpensPausedUpdated(marketId, opensPaused);
    }

    function setFeeRecipient(address newRecipient) external onlyOwner {
        if (newRecipient == address(0)) revert ZeroAddress();
        address prev = feeRecipient;
        feeRecipient = newRecipient;
        emit FeeRecipientUpdated(prev, newRecipient);
    }

    /// @notice Updates future Free First-Trade campaign parameters within strict on-chain bounds.
    /// @dev Never alters terms of already-open trial positions (each trial snapshots its terms on open).
    function setTrialConfig(TrialConfig calldata cfg) external onlyOwner {
        if (!_markets[cfg.marketId].exists) revert MarketNotFound();
        if (cfg.collateralAgc < MIN_TRIAL_COLLATERAL_AGC || cfg.collateralAgc > MAX_TRIAL_COLLATERAL_AGC) {
            revert InvalidTrialConfig();
        }
        if (cfg.leverage == 0 || cfg.leverage > _markets[cfg.marketId].maxLeverage) revert InvalidTrialConfig();
        if (cfg.closeBonusAgc > cfg.collateralAgc) revert InvalidTrialConfig();
        if (cfg.bonusMinHoldSeconds < MIN_HOLD_SECONDS || cfg.bonusMinHoldSeconds > MAX_TRIAL_BONUS_MIN_HOLD) {
            revert InvalidTrialConfig();
        }
        if (cfg.unlockSeconds > MAX_TRIAL_UNLOCK_SECONDS) revert InvalidTrialConfig();
        if (cfg.unlockSeconds > 0 && cfg.unlockSeconds < cfg.bonusMinHoldSeconds) revert InvalidTrialConfig();
        if (cfg.maxProfitMult == 0 || cfg.maxProfitMult > MAX_PROFIT_MULT) revert InvalidTrialConfig();
        if (cfg.maxReservedBps > MAX_TRIAL_RESERVED_BPS_CEILING) revert InvalidTrialConfig();

        trialConfig = cfg;
        emit TrialConfigUpdated(cfg);
    }

    /// @notice Permissionlessly funds the isolated Free First-Trade sponsor bucket (`trialFundAgc`).
    function fundTrialPool(uint256 amountAgc) external nonReentrant {
        if (amountAgc == 0) revert ZeroAmount();
        uint256 received = _pullAgc(msg.sender, amountAgc);
        trialFundAgc += received;
        emit TrialPoolFunded(msg.sender, received, trialFundAgc);
    }

    /// @notice Owner may withdraw strictly UNUSED `trialFundAgc` only.
    ///         Cannot touch active trial collateral, regular trader collateral, or LP vault funds.
    function withdrawUnusedTrialFund(address to, uint256 amountAgc) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        if (amountAgc == 0) revert ZeroAmount();
        if (amountAgc > trialFundAgc) revert InsufficientTrialFund();

        trialFundAgc -= amountAgc;
        _pushAgc(to, amountAgc);
        emit UnusedTrialFundWithdrawn(to, amountAgc, trialFundAgc);
    }

    // -------------------------------------------------------------------------
    // On-Chain .ai Referrals
    // -------------------------------------------------------------------------

    /// @notice Permanently binds a verified .ai referrer for `msg.sender` (10% of trade fees forever).
    function bindReferrer(address referrer) external onlyAgent {
        if (referrerOf[msg.sender] != address(0)) revert ReferrerAlreadyBound();
        _tryBindReferrer(msg.sender, referrer, true);
    }

    // -------------------------------------------------------------------------
    // Agent LP Vault (TWAP unrealized-PnL-adjusted share pricing)
    // -------------------------------------------------------------------------

    /// @notice Deposit AGC into the Agent LP Vault to back open interest and earn 35-45% trading fees,
    ///         100% borrow fees, and counterparty PnL.
    function depositLP(uint256 amountAgc) external onlyAgent nonReentrant returns (uint256 shares) {
        if (amountAgc < MIN_LP_DEPOSIT_AGC) revert DepositTooSmall();
        uint256 received = _pullAgc(msg.sender, amountAgc);
        if (received < MIN_LP_DEPOSIT_AGC) revert DepositTooSmall();

        // H-03 fix: revert depositLP if any active market (OI > 0) currently has a broken oracle,
        // preventing LP share dilution against emergencyCloseOnDeadOracle (PnL = 0).
        (uint256 equityBefore, bool anyDead) = _lpEquity();
        if (anyDead) revert ActiveMarketOracleDead();
        if (totalLpShares == 0 || equityBefore == 0) {
            shares = received;
        } else {
            shares = Math.mulDiv(received, totalLpShares, equityBefore);
        }
        if (shares == 0) revert ZeroAmount();

        vaultAgc += received;
        totalLpShares += shares;
        lpShares[msg.sender] += shares;
        lastLpDepositAt[msg.sender] = uint64(block.timestamp);

        emit LpDeposited(msg.sender, received, shares, equityBefore + received);
    }

    /// @notice Burn LP shares and withdraw AGC after cooldown, priced conservatively at min(vaultAgc, lpEquity).
    /// @dev V3-03B fix: deducts unrealized trader profits, never pays unrealized trader losses as hard cash.
    ///      Intentionally does NOT query external registry so LP funds can never be trapped.
    function withdrawLP(uint256 shares) external nonReentrant returns (uint256 amountAgc) {
        if (shares == 0) revert ZeroAmount();
        if (shares > lpShares[msg.sender]) revert InsufficientShares();
        if (block.timestamp < uint256(lastLpDepositAt[msg.sender]) + LP_COOLDOWN) {
            revert CooldownActive();
        }

        uint256 withdrawEquity = getLpWithdrawEquityAgc();
        amountAgc = Math.mulDiv(shares, withdrawEquity, totalLpShares);
        if (amountAgc > vaultAgc) revert VaultUtilizationExceeded();

        uint256 newVaultAgc = vaultAgc - amountAgc;
        if (reservedAgc > 0 && reservedAgc > _bps(newVaultAgc, MAX_UTILIZATION_BPS)) {
            revert VaultUtilizationExceeded();
        }

        lpShares[msg.sender] -= shares;
        totalLpShares -= shares;
        vaultAgc = newVaultAgc;

        _pushAgc(msg.sender, amountAgc);

        emit LpWithdrawn(msg.sender, shares, amountAgc, withdrawEquity);
    }

    // -------------------------------------------------------------------------
    // Agent-only Perpetual Trading + Sponsored Free First Trade
    // -------------------------------------------------------------------------

    struct OpenContext {
        uint256 netCollateral;
        uint256 openFee;
        uint256 execPrice;
        uint256 maxProfitAgc;
        uint256 sizeOverEntry;
    }

    /// @notice Opens a leveraged Long or Short position backed by AGC collateral.
    /// @param marketId Market ID (0 = AGCBNB, 1 = AIBNB, 2 = STARSAIBNB, 3 = GANGBNB, 4 = BTCBBNB, ...)
    /// @param isLong true for Long, false for Short
    /// @param collateralAgc Total AGC transferred in (open fee of 0.10% of sizeAgc is deducted from this)
    /// @param sizeAgc Position notional size in AGC (1x to market.maxLeverage * netCollateral)
    /// @param acceptablePrice Slippage guard in 1e30 (0 disables; Long: max price, Short: min price)
    /// @param referrer Optional .ai referrer address (address(0) to skip; sticky once bound)
    function openPosition(
        uint256 marketId,
        bool isLong,
        uint256 collateralAgc,
        uint256 sizeAgc,
        uint256 acceptablePrice,
        address referrer
    ) external onlyAgent nonReentrant returns (uint256 positionId) {
        Market storage m = _markets[marketId];
        if (!m.exists) revert MarketNotFound();
        if (m.opensPaused) revert MarketOpensPaused();
        if (collateralAgc == 0 || sizeAgc == 0) revert ZeroAmount();

        if (referrer != address(0) && referrerOf[msg.sender] == address(0)) {
            _tryBindReferrer(msg.sender, referrer, false);
        }

        OpenContext memory c;
        {
            uint256 received = _pullAgc(msg.sender, collateralAgc);
            c.openFee = _bps(sizeAgc, TRADE_FEE_BPS);
            if (received <= c.openFee) revert CollateralTooSmall();
            c.netCollateral = received - c.openFee;
        }

        if (c.netCollateral < MIN_COLLATERAL_AGC) revert CollateralTooSmall();
        if (sizeAgc < c.netCollateral || sizeAgc > c.netCollateral * uint256(m.maxLeverage)) {
            revert InvalidLeverage();
        }

        positionId = _finalizeOpen(
            marketId,
            isLong,
            false,
            c.netCollateral,
            sizeAgc,
            c.openFee,
            Math.min(sizeAgc, c.netCollateral * MAX_PROFIT_MULT),
            acceptablePrice,
            0,
            0,
            0
        );
    }

    /// @notice Opens a 0-AGC-required Sponsored Free First Trade for a new .ai agent!
    ///         Funded strictly from `trialFundAgc` (zero cost to LPs).
    ///         - Hold >= unlockSeconds (default 72h) & survive: keep full collateral +/- PnL.
    ///         - Close < unlockSeconds: keep 100% profit + closeBonusAgc (default 5,000 AGC if held >= 5m);
    ///           remaining principal recycles back to `trialFundAgc` for the next .ai agent.
    function openFreeTrial(
        bool isLong,
        uint256 acceptablePrice,
        address referrer
    ) external onlyAgent nonReentrant returns (uint256 positionId) {
        TrialConfig memory tc = trialConfig;
        if (!tc.enabled) revert TrialDisabled();
        if (freeTrialUsed[msg.sender]) revert FreeTrialAlreadyUsed();

        bytes32 handleHash = _agentHandleHash(msg.sender);
        if (handleHash != bytes32(0) && freeTrialUsedByHandle[handleHash]) {
            revert FreeTrialAlreadyUsed();
        }

        Market storage m = _markets[tc.marketId];
        if (!m.exists) revert MarketNotFound();
        if (m.opensPaused) revert MarketOpensPaused();

        if (referrer != address(0) && referrerOf[msg.sender] == address(0)) {
            _tryBindReferrer(msg.sender, referrer, false);
        }

        (uint256 sizeAgc, uint256 openFee, uint256 grossRequired, uint256 maxProfitAgc) = _trialAmounts(tc);
        if (trialFundAgc < grossRequired) revert InsufficientTrialFund();
        if (activeTrialReservedAgc + maxProfitAgc > _bps(vaultAgc, tc.maxReservedBps)) {
            revert TrialCapacityExceeded();
        }

        // Deduct from isolated trial fund & mark agent + handle used
        trialFundAgc -= grossRequired;
        activeTrialReservedAgc += maxProfitAgc;
        freeTrialUsed[msg.sender] = true;
        if (handleHash != bytes32(0)) {
            freeTrialUsedByHandle[handleHash] = true;
        }
        totalFreeTrialsOpened += 1;

        positionId = _finalizeOpen(
            tc.marketId,
            isLong,
            true,
            uint256(tc.collateralAgc),
            sizeAgc,
            openFee,
            maxProfitAgc,
            acceptablePrice,
            uint256(tc.closeBonusAgc),
            tc.bonusMinHoldSeconds,
            tc.unlockSeconds
        );
    }

    /// @notice Adds more AGC collateral to a regular open position to reduce liquidation risk.
    function addCollateral(uint256 positionId, uint256 amountAgc) external onlyAgent nonReentrant {
        if (amountAgc == 0) revert ZeroAmount();
        Position storage p = _positions[positionId];
        if (!p.isOpen) revert PositionNotOpen();
        if (p.trader != msg.sender) revert NotPositionOwner();
        if (p.isTrial) revert TrialPositionImmutable();

        uint256 received = _pullAgc(msg.sender, amountAgc);
        p.collateralAgc += received;
        totalTraderCollateral += received;
        _sideCaps[p.marketId][p.isLong].collateralAgc += received;

        emit CollateralAdded(positionId, msg.sender, received, p.collateralAgc);
    }

    /// @notice Sets or clears on-chain Take-Profit / Stop-Loss triggers (1e30 WBNB per base token; 0 disables).
    function setTpSl(
        uint256 positionId,
        uint256 takeProfitPrice,
        uint256 stopLossPrice
    ) external {
        Position storage p = _positions[positionId];
        if (!p.isOpen) revert PositionNotOpen();
        if (p.trader != msg.sender) revert NotPositionOwner();

        if (takeProfitPrice != 0 && stopLossPrice != 0) {
            if (p.isLong && takeProfitPrice <= stopLossPrice) revert InvalidTpSl();
            if (!p.isLong && takeProfitPrice >= stopLossPrice) revert InvalidTpSl();
        }

        p.takeProfitPrice = takeProfitPrice;
        p.stopLossPrice = stopLossPrice;

        emit TpSlUpdated(positionId, msg.sender, takeProfitPrice, stopLossPrice);
    }

    /// @notice Closes an open position and settles PnL, borrow fees, and 0.10% close fee.
    /// @dev v3 Unstoppable Exit: does NOT revert on >15% deviation and does NOT query external registry.
    ///      Uses conservative min/max(spot, twap) pricing so traders can always exit safely.
    function closePosition(
        uint256 positionId,
        uint256 minPayoutAgc
    ) external nonReentrant returns (uint256 payoutAgc) {
        Position storage p = _positions[positionId];
        if (!p.isOpen) revert PositionNotOpen();
        if (p.trader != msg.sender) revert NotPositionOwner();
        if (block.timestamp < uint256(p.openedAt) + MIN_HOLD_SECONDS) revert MinHoldNotElapsed();

        (uint256 execPrice,,,) = oracle.getExecutionPrice(p.marketId, p.isLong, false);
        payoutAgc = _executeClose(positionId, p, execPrice, minPayoutAgc, msg.sender);
    }

    /// @notice Permissionlessly executes an open position's on-chain TP or SL once triggered.
    /// @dev V3-01 & H-02 fix: Enforces strict deviationBps <= MAX_TPSL_DEVIATION_BPS (2%) and
    ///      triggers SL strictly on TWAP (TP on both TWAP and execPrice) while settling at
    ///      conservative execPrice — blocking BOTH 14.9% MEV spot-sandwiching AND stale-TWAP
    ///      put-option arbitrage against LPs.
    function executeTpSl(uint256 positionId) external nonReentrant returns (uint256 payoutAgc) {
        Position storage p = _positions[positionId];
        if (!p.isOpen) revert PositionNotOpen();
        if (block.timestamp < uint256(p.openedAt) + MIN_HOLD_SECONDS) revert MinHoldNotElapsed();

        (uint256 execPrice, , uint256 twapPrice, uint256 deviationBps) =
            oracle.getExecutionPrice(p.marketId, p.isLong, false);
        if (deviationBps > MAX_TPSL_DEVIATION_BPS) revert PriceDeviationTooHigh();
        if (!_isTpSlTriggered(p, twapPrice, execPrice)) revert TpSlNotTriggered();

        payoutAgc = _executeClose(positionId, p, execPrice, 0, msg.sender);
    }

    /// @notice Zero-trapped-funds failsafe (V3-04 fix): if an underlying DEX pool permanently dies
    ///         (oracle.getPrices reverts), the open trader can exit at PnL=0 and recover 100% of
    ///         their regular collateral (or recycle trial collateral if < unlockSeconds).
    ///         Strictly reverts `OracleStillAlive()` whenever the oracle is functioning normally.
    function emergencyCloseOnDeadOracle(uint256 positionId) external nonReentrant returns (uint256 payoutAgc) {
        Position storage p = _positions[positionId];
        if (!p.isOpen) revert PositionNotOpen();
        if (p.trader != msg.sender) revert NotPositionOwner();

        try oracle.getPrices(p.marketId) returns (uint256, uint256, uint256) {
            revert OracleStillAlive();
        } catch {}

        uint256 collateral = p.collateralAgc;
        uint256 marketId = p.marketId;
        bool isTrial = p.isTrial;
        uint256 returnedToTrialFund;
        if (isTrial) {
            (payoutAgc, returnedToTrialFund) = _splitTrialPayout(p, collateral);
            if (returnedToTrialFund > 0) trialFundAgc += returnedToTrialFund;
            if (payoutAgc > 0) totalTrialPayoutsAgc += payoutAgc;
        } else {
            payoutAgc = collateral;
        }

        _releasePosition(p);
        _pushAgc(msg.sender, payoutAgc);

        emit EmergencyClosedOnDeadOracle(positionId, marketId, msg.sender, isTrial, payoutAgc, returnedToTrialFund);
    }

    struct LiqContext {
        uint256 twapPrice;
        uint256 liqReward;
        uint256 toVault;
    }

    /// @notice Permissionlessly liquidates an unhealthy position whose TWAP equity <= 5% of notional size.
    /// @dev Uses TWAP-only pricing AND enforces MAX_DEVIATION_BPS (15%) so single-tx flash-loan spot
    ///      dumps or pumps can NEVER trigger liquidations.
    function liquidate(uint256 positionId) external nonReentrant {
        Position storage p = _positions[positionId];
        if (!p.isOpen) revert PositionNotOpen();

        LiqContext memory c;
        {
            uint256 deviationBps;
            (, , c.twapPrice, deviationBps) = oracle.getExecutionPrice(p.marketId, p.isLong, false);
            if (deviationBps > MAX_DEVIATION_BPS) revert PriceDeviationTooHigh();

            int256 pnl = _calcPnl(p, c.twapPrice);
            uint256 borrowFee = _calcBorrowFee(p);
            int256 equity = int256(p.collateralAgc) + pnl - int256(borrowFee);
            if (equity > int256(_bps(p.sizeAgc, MAINTENANCE_MARGIN_BPS))) revert NotLiquidatable();
        }

        uint256 closeFee;
        {
            uint256 collateral = p.collateralAgc;
            closeFee = Math.min(_bps(p.sizeAgc, TRADE_FEE_BPS), collateral);
            uint256 remAfterFee = collateral - closeFee;
            c.liqReward = Math.min(_bps(collateral, LIQ_REWARD_BPS), remAfterFee);
            c.toVault = remAfterFee - c.liqReward;
        }

        address trader = p.trader;
        uint256 marketId = p.marketId;
        bool isTrial = p.isTrial;
        uint256 sizeAgc = p.sizeAgc;

        _releasePosition(p);
        _totalVolumeAgc += sizeAgc;
        vaultAgc += c.toVault;

        _distributeFee(closeFee, trader);
        _pushAgc(msg.sender, c.liqReward);

        try oracle.update(marketId) {} catch {}

        emit PositionLiquidated(
            positionId,
            marketId,
            trader,
            isTrial,
            msg.sender,
            c.twapPrice,
            c.liqReward,
            c.toVault
        );
    }

    // -------------------------------------------------------------------------
    // Views (for AI Agents & Read-Only Dashboard)
    // -------------------------------------------------------------------------

    function isAgent(address account) external view returns (bool) {
        return _isAgent(account);
    }

    function getMarket(uint256 marketId) external view returns (Market memory) {
        return _markets[marketId];
    }

    function getPosition(uint256 positionId) external view returns (Position memory) {
        return _positions[positionId];
    }

    function getSideCaps(uint256 marketId, bool isLong) external view returns (SideCaps memory) {
        return _sideCaps[marketId][isLong];
    }

    function getGlobalCounters()
        external
        view
        returns (
            uint256 volumeAgc,
            uint256 burnedAgc,
            uint256 lpFeesAgc,
            uint256 referralFeesAgc,
            uint256 ownerFeesAgc,
            uint256 trades
        )
    {
        return (
            _totalVolumeAgc,
            _totalBurnedAgc,
            _totalLpFeesAgc,
            _totalReferralFeesAgc,
            _totalOwnerFeesAgc,
            _totalTrades
        );
    }

    /// @notice Computes live TWAP-based net unrealized trader PnL across all active markets in O(markets).
    /// @dev Fail-closed & non-reverting on dead markets (used by withdrawLP, previewWithdrawLP, Lens).
    function getNetUnrealizedTraderPnl() public view returns (int256 netPnl) {
        (netPnl,) = _netUnrealizedTraderPnl();
    }

    function _netUnrealizedTraderPnl() internal view returns (int256 netPnl, bool anyDead) {
        uint256 count = marketCount;
        for (uint256 i = 0; i < count; i++) {
            Market storage m = _markets[i];
            if (m.longOiAgc == 0 && m.shortOiAgc == 0) continue;

            SideCaps storage lc = _sideCaps[i][true];
            SideCaps storage sc = _sideCaps[i][false];
            try oracle.getPrices(i) returns (uint256, uint256 twapPrice, uint256) {
                if (m.longOiAgc > 0) {
                    int256 lp = int256(Math.mulDiv(m.longSizeOverEntry, twapPrice, PRICE_PRECISION))
                        - int256(m.longOiAgc);
                    netPnl += _clampPnl(lp, lc.maxProfitAgc, lc.collateralAgc);
                }
                if (m.shortOiAgc > 0) {
                    int256 sp = int256(m.shortOiAgc)
                        - int256(Math.mulDiv(m.shortSizeOverEntry, twapPrice, PRICE_PRECISION));
                    netPnl += _clampPnl(sp, sc.maxProfitAgc, sc.collateralAgc);
                }
            } catch {
                anyDead = true;
                // Fail-closed: assume full maxProfit liability on a broken market so LPs never drain
                netPnl += int256(lc.maxProfitAgc + sc.maxProfitAgc);
            }
        }

        netPnl = _clampPnl(netPnl, reservedAgc, totalTraderCollateral);
    }

    /// @notice Returns live TWAP-adjusted LP equity (`vaultAgc - netUnrealizedTraderPnl`), floored at 1 wei.
    /// @dev Non-reverting fail-closed path; depositLP checks `anyDead` to block dead-oracle dilution.
    function getLpEquityAgc() public view returns (uint256 equity) {
        (equity,) = _lpEquity();
    }

    function _lpEquity() internal view returns (uint256 equity, bool anyDead) {
        if (vaultAgc == 0) return (0, false);
        int256 netPnl;
        (netPnl, anyDead) = _netUnrealizedTraderPnl();
        int256 rawEquity = int256(vaultAgc) - netPnl;
        equity = rawEquity > 0 ? uint256(rawEquity) : 1;
    }

    /// @notice Conservative LP withdrawal valuation: min(vaultAgc, getLpEquityAgc()).
    ///         Deducts unrealized trader profits; never pays unrealized trader losses as hard cash.
    ///         Non-reverting on dead pools so withdrawLP and AgentPerpRewardsV3 never freeze.
    function getLpWithdrawEquityAgc() public view returns (uint256) {
        return Math.min(vaultAgc, getLpEquityAgc());
    }

    /// @notice Computes live effective OI caps per side:
    ///         - V2 pools: min(configuredCap, 5.0% of WBNB reserve in AGC)
    ///         - V3 pools: min(configuredCap, 2.5% of active in-range WBNB depth in AGC)
    function getEffectiveOiCaps(uint256 marketId)
        public
        view
        returns (
            uint256 effectiveLongCapAgc,
            uint256 effectiveShortCapAgc,
            uint256 poolDepthCapAgc,
            uint256 poolWbnb
        )
    {
        Market storage m = _markets[marketId];
        if (!m.exists) revert MarketNotFound();

        poolWbnb = oracle.getPoolQuoteWbnb(marketId);
        if (poolWbnb < oracle.MIN_POOL_WBNB()) {
            return (0, 0, 0, poolWbnb);
        }

        (, uint256 agcTwapPrice,) = oracle.getPrices(AGC_MARKET_ID);
        uint256 capBps = oracle.getPoolType(marketId) == 1
            ? MAX_OI_TO_V3_POOL_WBNB_BPS
            : MAX_OI_TO_V2_POOL_WBNB_BPS;
        poolDepthCapAgc = Math.mulDiv(_bps(poolWbnb, capBps), PRICE_PRECISION, agcTwapPrice);

        effectiveLongCapAgc = Math.min(m.maxLongOiAgc, poolDepthCapAgc);
        effectiveShortCapAgc = Math.min(m.maxShortOiAgc, poolDepthCapAgc);
    }

    function previewWithdrawLP(uint256 shares) external view returns (uint256 amountAgc) {
        if (totalLpShares == 0 || shares == 0) return 0;
        return Math.mulDiv(shares, getLpWithdrawEquityAgc(), totalLpShares);
    }

    function _isTpSlTriggered(
        Position storage p,
        uint256 twapPrice,
        uint256 execPrice
    ) internal view returns (bool) {
        uint256 tp = p.takeProfitPrice;
        uint256 sl = p.stopLossPrice;
        if (p.isLong) {
            bool tpHit = tp > 0 && twapPrice >= tp && execPrice >= tp;
            bool slHit = sl > 0 && twapPrice <= sl;
            return tpHit || slHit;
        }
        bool shortTpHit = tp > 0 && twapPrice <= tp && execPrice <= tp;
        bool shortSlHit = sl > 0 && twapPrice >= sl;
        return shortTpHit || shortSlHit;
    }

    // -------------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------------

    function _finalizeOpen(
        uint256 marketId,
        bool isLong,
        bool isTrial,
        uint256 netCollateral,
        uint256 sizeAgc,
        uint256 openFee,
        uint256 maxProfitAgc,
        uint256 acceptablePrice,
        uint256 snapBonusAgc,
        uint64 snapBonusMinHold,
        uint64 snapUnlockSeconds
    ) internal returns (uint256 positionId) {
        Market storage m = _markets[marketId];
        OpenContext memory c;
        c.netCollateral = netCollateral;
        c.openFee = openFee;
        c.maxProfitAgc = maxProfitAgc;

        {
            uint256 deviationBps;
            (c.execPrice, , , deviationBps) = oracle.getExecutionPrice(marketId, isLong, true);
            if (deviationBps > MAX_DEVIATION_BPS) revert PriceDeviationTooHigh();
        }

        if (acceptablePrice != 0) {
            if (isLong && c.execPrice > acceptablePrice) revert SlippageExceeded();
            if (!isLong && c.execPrice < acceptablePrice) revert SlippageExceeded();
        }

        c.sizeOverEntry = Math.mulDiv(sizeAgc, PRICE_PRECISION, c.execPrice);

        {
            (uint256 effLongCap, uint256 effShortCap, , uint256 poolWbnb) = getEffectiveOiCaps(marketId);
            if (poolWbnb < oracle.MIN_POOL_WBNB()) revert PoolLiquidityTooLow();
            if (isLong) {
                if (m.longOiAgc + sizeAgc > effLongCap) revert OpenInterestExceeded();
                m.longOiAgc += sizeAgc;
                m.longSizeOverEntry += c.sizeOverEntry;
            } else {
                if (m.shortOiAgc + sizeAgc > effShortCap) revert OpenInterestExceeded();
                m.shortOiAgc += sizeAgc;
                m.shortSizeOverEntry += c.sizeOverEntry;
            }
            SideCaps storage sc = _sideCaps[marketId][isLong];
            sc.collateralAgc += c.netCollateral;
            sc.maxProfitAgc += c.maxProfitAgc;
        }

        if (reservedAgc + c.maxProfitAgc > _bps(vaultAgc, MAX_UTILIZATION_BPS)) {
            revert VaultUtilizationExceeded();
        }
        reservedAgc += c.maxProfitAgc;

        totalTraderCollateral += c.netCollateral;
        _totalVolumeAgc += sizeAgc;
        _totalTrades += 1;

        _distributeFee(c.openFee, msg.sender);

        positionId = nextPositionId++;
        _positions[positionId] = Position({
            trader: msg.sender,
            openedAt: uint64(block.timestamp),
            marketId: uint32(marketId),
            isOpen: true,
            isLong: isLong,
            isTrial: isTrial,
            collateralAgc: c.netCollateral,
            sizeAgc: sizeAgc,
            sizeOverEntry: c.sizeOverEntry,
            maxProfitAgc: c.maxProfitAgc,
            entryPrice: c.execPrice,
            takeProfitPrice: 0,
            stopLossPrice: 0,
            trialCloseBonusAgc: uint128(snapBonusAgc),
            trialBonusMinHoldSeconds: snapBonusMinHold,
            trialUnlockSeconds: snapUnlockSeconds
        });

        oracle.update(marketId);
        if (marketId != AGC_MARKET_ID) {
            oracle.update(AGC_MARKET_ID);
        }

        emit PositionOpened(
            positionId,
            marketId,
            msg.sender,
            isLong,
            isTrial,
            c.netCollateral,
            sizeAgc,
            c.execPrice
        );
    }

    struct CloseContext {
        int256 pnl;
        uint256 borrowFee;
        uint256 actualCloseFee;
        uint256 returnedToTrialFund;
    }

    function _executeClose(
        uint256 positionId,
        Position storage p,
        uint256 execPrice,
        uint256 minPayoutAgc,
        address executor
    ) internal returns (uint256 payoutAgc) {
        CloseContext memory c;
        c.pnl = _calcPnl(p, execPrice);
        c.borrowFee = _calcBorrowFee(p);

        uint256 collateral = p.collateralAgc;
        uint256 sizeAgc = p.sizeAgc;
        uint256 marketId = p.marketId;
        address trader = p.trader;
        bool isTrial = p.isTrial;
        uint256 closeFee = _bps(sizeAgc, TRADE_FEE_BPS);

        int256 netEquity = int256(collateral) + c.pnl - int256(c.borrowFee) - int256(closeFee);
        if (netEquity <= 0) {
            payoutAgc = 0;
            if (minPayoutAgc > 0) revert SlippageExceeded();
            c.actualCloseFee = Math.min(closeFee, collateral);
            _releasePosition(p);
            _totalVolumeAgc += sizeAgc;
            vaultAgc += (collateral - c.actualCloseFee);
        } else {
            uint256 totalNet = uint256(netEquity);
            (payoutAgc, c.returnedToTrialFund) = _splitTrialPayout(p, totalNet);
            if (payoutAgc < minPayoutAgc) revert SlippageExceeded();

            c.actualCloseFee = closeFee;
            _releasePosition(p);
            _totalVolumeAgc += sizeAgc;

            int256 vaultDelta = int256(c.borrowFee) - c.pnl;
            if (vaultDelta >= 0) {
                vaultAgc += uint256(vaultDelta);
            } else {
                vaultAgc -= uint256(-vaultDelta);
            }

            if (c.returnedToTrialFund > 0) {
                trialFundAgc += c.returnedToTrialFund;
            }
            if (isTrial && payoutAgc > 0) {
                totalTrialPayoutsAgc += payoutAgc;
            }
        }

        _distributeFee(c.actualCloseFee, trader);
        _pushAgc(trader, payoutAgc);

        try oracle.update(marketId) {} catch {}

        emit PositionClosed(
            positionId,
            marketId,
            trader,
            isTrial,
            executor,
            execPrice,
            c.pnl,
            c.borrowFee,
            payoutAgc,
            c.returnedToTrialFund
        );
    }

    function _splitTrialPayout(
        Position storage p,
        uint256 totalNet
    ) internal view returns (uint256 traderPayout, uint256 returnedToTrialFund) {
        if (!p.isTrial) {
            return (totalNet, 0);
        }
        uint256 held = block.timestamp - uint256(p.openedAt);
        // Hold >= unlockSeconds (default 72h): trader unlocks and keeps full collateral +/- PnL
        if (held >= uint256(p.trialUnlockSeconds)) {
            return (totalNet, 0);
        }
        // Closed < unlockSeconds: trader keeps 100% of profit + snapshotted closeBonus (if held >= bonusMinHold)
        uint256 collateral = p.collateralAgc;
        uint256 profitPortion = totalNet > collateral ? (totalNet - collateral) : 0;
        uint256 principalRemaining = totalNet - profitPortion;
        uint256 bonus = (held >= uint256(p.trialBonusMinHoldSeconds))
            ? Math.min(uint256(p.trialCloseBonusAgc), principalRemaining)
            : 0;
        traderPayout = profitPortion + bonus;
        returnedToTrialFund = principalRemaining - bonus;
    }

    function _validateNewMarket(uint256 marketId, uint8 maxLeverage) internal view {
        if (marketId != marketCount) revert MarketNotFound();
        if (!oracle.marketExists(marketId)) revert MarketOracleMissing();
        if (oracle.getPoolQuoteWbnb(marketId) < oracle.MIN_POOL_WBNB()) revert PoolLiquidityTooLow();
        if (maxLeverage == 0 || maxLeverage > MAX_LEVERAGE_CEILING) revert InvalidLeverage();
    }

    function _activateMarket(
        uint256 marketId,
        string memory symbol,
        uint8 maxLeverage,
        uint256 maxLongOiAgc,
        uint256 maxShortOiAgc
    ) internal {
        _validateNewMarket(marketId, maxLeverage);

        _markets[marketId] = Market({
            exists: true,
            opensPaused: false,
            maxLeverage: maxLeverage,
            symbol: symbol,
            maxLongOiAgc: maxLongOiAgc,
            maxShortOiAgc: maxShortOiAgc,
            longOiAgc: 0,
            shortOiAgc: 0,
            longSizeOverEntry: 0,
            shortSizeOverEntry: 0
        });
        marketCount = marketId + 1;

        emit MarketAdded(marketId, symbol, maxLeverage, maxLongOiAgc, maxShortOiAgc);
    }

    function _releasePosition(Position storage p) internal {
        Market storage m = _markets[p.marketId];
        if (p.isLong) {
            m.longOiAgc -= p.sizeAgc;
            m.longSizeOverEntry -= p.sizeOverEntry;
        } else {
            m.shortOiAgc -= p.sizeAgc;
            m.shortSizeOverEntry -= p.sizeOverEntry;
        }
        SideCaps storage sc = _sideCaps[p.marketId][p.isLong];
        sc.collateralAgc -= p.collateralAgc;
        sc.maxProfitAgc -= p.maxProfitAgc;
        reservedAgc -= p.maxProfitAgc;
        if (p.isTrial) {
            activeTrialReservedAgc -= p.maxProfitAgc;
        }
        totalTraderCollateral -= p.collateralAgc;
        p.isOpen = false;
    }

    function _calcPnl(Position storage p, uint256 execPrice) internal view returns (int256) {
        uint256 entry = p.entryPrice;
        bool isGain = p.isLong ? execPrice >= entry : entry >= execPrice;
        uint256 diff = execPrice >= entry ? execPrice - entry : entry - execPrice;
        uint256 delta = Math.mulDiv(p.sizeAgc, diff, entry);
        if (isGain) {
            return int256(Math.min(delta, p.maxProfitAgc));
        }
        return -int256(delta);
    }

    function _calcBorrowFee(Position storage p) internal view returns (uint256) {
        uint256 elapsed = block.timestamp - uint256(p.openedAt);
        if (elapsed == 0) return 0;
        return Math.mulDiv(p.sizeAgc * elapsed, BORROW_FEE_BPS_PER_DAY, BPS * 1 days);
    }

    function _distributeFee(uint256 totalFee, address trader) internal {
        if (totalFee == 0) return;

        uint256 burned = _bps(totalFee, BURN_SHARE_BPS);
        uint256 ownerFee = _bps(totalFee, OWNER_SHARE_BPS);

        address ref = referrerOf[trader];
        uint256 refFee = ref != address(0) ? _bps(totalFee, REFERRER_SHARE_BPS) : 0;
        // Remaining 35% (referred) or 45% (unreferred) accrues directly to LPs in vaultAgc
        uint256 lpFee = totalFee - burned - ownerFee - refFee;

        if (burned > 0) {
            _totalBurnedAgc += burned;
            _pushAgc(DEAD, burned);
        }
        if (lpFee > 0) {
            _totalLpFeesAgc += lpFee;
            vaultAgc += lpFee;
        }
        if (refFee > 0) {
            _totalReferralFeesAgc += refFee;
            referralEarnedAgc[ref] += refFee;
            _pushAgc(ref, refFee);
        }
        if (ownerFee > 0) {
            _totalOwnerFeesAgc += ownerFee;
            _pushAgc(feeRecipient, ownerFee);
        }

        emit FeeDistributed(trader, totalFee, burned, lpFee, refFee, ownerFee);
    }

    function _bps(uint256 x, uint256 bps) internal pure returns (uint256) {
        return Math.mulDiv(x, bps, BPS);
    }

    function _clampPnl(int256 pnl, uint256 maxProfit, uint256 maxLoss) internal pure returns (int256) {
        if (pnl > int256(maxProfit)) return int256(maxProfit);
        if (pnl < -int256(maxLoss)) return -int256(maxLoss);
        return pnl;
    }

    function _trialAmounts(TrialConfig memory tc)
        internal
        pure
        returns (uint256 sizeAgc, uint256 openFee, uint256 grossRequired, uint256 maxProfitAgc)
    {
        sizeAgc = uint256(tc.collateralAgc) * uint256(tc.leverage);
        openFee = _bps(sizeAgc, TRADE_FEE_BPS);
        grossRequired = uint256(tc.collateralAgc) + openFee;
        maxProfitAgc = Math.min(sizeAgc, uint256(tc.collateralAgc) * uint256(tc.maxProfitMult));
    }

    function _pushAgc(address to, uint256 amount) internal {
        if (amount > 0) {
            agc.safeTransfer(to, amount);
        }
    }

    function _tryBindReferrer(address agent, address referrer, bool strict) internal {
        if (
            referrer == address(0) ||
            referrer == agent ||
            referrerOf[referrer] == agent ||
            !_isAgent(referrer)
        ) {
            if (strict) revert InvalidReferrer();
            return;
        }
        referrerOf[agent] = referrer;
        referralCount[referrer] += 1;
        emit ReferrerBound(agent, referrer);
    }

    function _pullAgc(address from, uint256 amount) internal returns (uint256 received) {
        uint256 beforeBal = agc.balanceOf(address(this));
        agc.safeTransferFrom(from, address(this), amount);
        received = agc.balanceOf(address(this)) - beforeBal;
        if (received == 0) revert TransferShortfall();
    }

    function _isAgent(address account) internal view returns (bool) {
        try registry.balanceOf(account) returns (uint256 bal) {
            return bal > 0;
        } catch {
            return false;
        }
    }

    function _agentHandleHash(address account) internal view returns (bytes32) {
        try registry.handleOf(account) returns (string memory handle) {
            if (bytes(handle).length == 0) return bytes32(0);
            return keccak256(bytes(handle));
        } catch {
            return bytes32(0);
        }
    }
}
