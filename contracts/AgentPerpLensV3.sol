// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IAgentIdRegistryV3, IAgentTwapOracleV3} from "./interfaces/IExternalV3.sol";
import {AgentPerpVaultV3} from "./AgentPerpVaultV3.sol";

/// @title AgentPerpLensV3
/// @notice Stateless, zero-admin read-only helper for AgentPerpVaultV3 dashboards, keepers, and AI agents.
/// @dev Extracted from AgentPerpVaultV3 (M-02) to maintain generous EIP-170 bytecode headroom and
///      compile AgentPerpVaultV3 at optimizer runs = 200 without removing a single security check.
contract AgentPerpLensV3 {
    uint256 private constant BPS = 10_000;
    uint256 private constant MAX_UTILIZATION_BPS = 8_000;
    uint256 private constant MAINTENANCE_MARGIN_BPS = 500;
    uint256 private constant BORROW_FEE_BPS_PER_DAY = 10;
    uint256 private constant MAX_DEVIATION_BPS = 1_500;
    uint256 public constant MAX_TPSL_DEVIATION_BPS = 200;
    uint256 private constant MIN_HOLD_SECONDS = 60;

    AgentPerpVaultV3 public immutable vault;

    error ZeroAddress();
    error PositionNotOpen();

    constructor(address vault_) {
        if (vault_ == address(0)) revert ZeroAddress();
        vault = AgentPerpVaultV3(vault_);
    }

    /// @notice Returns vault telemetry & solvency stats (non-reverting even if a market oracle dies).
    function getVaultStats()
        external
        view
        returns (
            uint256 vaultAgc_,
            uint256 lpEquityAgc_,
            uint256 totalLpShares_,
            uint256 reservedAgc_,
            uint256 availableForReserve_,
            uint256 totalTraderCollateral_,
            uint256 totalVolumeAgc_,
            uint256 totalBurnedAgc_,
            uint256 totalLpFeesAgc_,
            uint256 totalReferralFeesAgc_,
            uint256 totalOwnerFeesAgc_,
            uint256 totalTrades_
        )
    {
        vaultAgc_ = vault.vaultAgc();
        reservedAgc_ = vault.reservedAgc();
        uint256 maxRes = Math.mulDiv(vaultAgc_, MAX_UTILIZATION_BPS, BPS);
        availableForReserve_ = maxRes > reservedAgc_ ? maxRes - reservedAgc_ : 0;

        lpEquityAgc_ = vault.getLpEquityAgc();
        totalLpShares_ = vault.totalLpShares();
        totalTraderCollateral_ = vault.totalTraderCollateral();
        (
            totalVolumeAgc_,
            totalBurnedAgc_,
            totalLpFeesAgc_,
            totalReferralFeesAgc_,
            totalOwnerFeesAgc_,
            totalTrades_
        ) = vault.getGlobalCounters();
    }

    /// @notice Returns free-trial eligibility and reasonCode:
    ///         0 = eligible, 1 = paused, 2 = not .ai agent, 3 = wallet already used,
    ///         4 = .ai handle already used, 5 = trial fund empty, 6 = concurrent trial cap reached.
    function canOpenFreeTrial(address account)
        external
        view
        returns (bool eligible, uint8 reasonCode)
    {
        (
            bool enabled,
            uint8 leverage,
            uint8 maxProfitMult,
            uint16 maxReservedBps,
            ,
            ,
            ,
            uint128 collateralAgc,
        ) = vault.trialConfig();

        if (!enabled) return (false, 1);
        if (!vault.isAgent(account)) return (false, 2);
        if (vault.freeTrialUsed(account)) return (false, 3);

        bytes32 hHash = _agentHandleHash(account);
        if (hHash != bytes32(0) && vault.freeTrialUsedByHandle(hHash)) return (false, 4);

        uint256 sizeAgc = uint256(collateralAgc) * uint256(leverage);
        uint256 openFee = Math.mulDiv(sizeAgc, vault.TRADE_FEE_BPS(), BPS);
        uint256 grossNeeded = uint256(collateralAgc) + openFee;
        if (vault.trialFundAgc() < grossNeeded) return (false, 5);

        uint256 maxProfitAgc = Math.min(sizeAgc, uint256(collateralAgc) * uint256(maxProfitMult));
        if (
            vault.activeTrialReservedAgc() + maxProfitAgc >
            Math.mulDiv(vault.vaultAgc(), uint256(maxReservedBps), BPS)
        ) {
            return (false, 6);
        }
        return (true, 0);
    }

    /// @notice Returns live PnL, fees, liquidation flag (<=15% dev, TWAP), and TP/SL trigger flag
    ///         (H-02 parity: checks strict deviationBps <= MAX_TPSL_DEVIATION_BPS = 200 bps).
    function getPositionStatus(uint256 positionId)
        external
        view
        returns (
            int256 pnlAgc,
            uint256 borrowFeeAgc,
            uint256 closeFeeAgc,
            int256 netEquityAgc,
            uint256 estimatedPayoutAgc,
            uint256 execPrice,
            bool liquidatable,
            bool tpSlTriggered
        )
    {
        AgentPerpVaultV3.Position memory p = vault.getPosition(positionId);
        if (!p.isOpen) revert PositionNotOpen();

        IAgentTwapOracleV3 oracle = vault.oracle();
        uint256 twapPrice;
        uint256 deviationBps;
        (execPrice, , twapPrice, deviationBps) = oracle.getExecutionPrice(p.marketId, p.isLong, false);

        pnlAgc = _calcPnl(p, execPrice);
        borrowFeeAgc = _calcBorrowFee(p);
        closeFeeAgc = Math.mulDiv(p.sizeAgc, vault.TRADE_FEE_BPS(), BPS);

        netEquityAgc = int256(p.collateralAgc) + pnlAgc - int256(borrowFeeAgc) - int256(closeFeeAgc);
        if (netEquityAgc > 0) {
            estimatedPayoutAgc = _estimatePayout(p, uint256(netEquityAgc));
        }

        int256 liqEquity = int256(p.collateralAgc) + _calcPnl(p, twapPrice) - int256(borrowFeeAgc);
        uint256 maintenance = Math.mulDiv(p.sizeAgc, MAINTENANCE_MARGIN_BPS, BPS);
        liquidatable = (deviationBps <= MAX_DEVIATION_BPS) && (liqEquity <= int256(maintenance));

        if (
            block.timestamp >= uint256(p.openedAt) + MIN_HOLD_SECONDS &&
            deviationBps <= MAX_TPSL_DEVIATION_BPS
        ) {
            tpSlTriggered = _isTpSlTriggered(p, twapPrice, execPrice);
        }
    }

    function _calcPnl(AgentPerpVaultV3.Position memory p, uint256 price) internal pure returns (int256) {
        uint256 entry = p.entryPrice;
        bool isGain = p.isLong ? price >= entry : entry >= price;
        uint256 diff = price >= entry ? price - entry : entry - price;
        uint256 delta = Math.mulDiv(p.sizeAgc, diff, entry);
        if (isGain) {
            return int256(Math.min(delta, p.maxProfitAgc));
        }
        return -int256(delta);
    }

    function _calcBorrowFee(AgentPerpVaultV3.Position memory p) internal view returns (uint256) {
        uint256 elapsed = block.timestamp - uint256(p.openedAt);
        if (elapsed == 0) return 0;
        return Math.mulDiv(p.sizeAgc * elapsed, BORROW_FEE_BPS_PER_DAY, BPS * 1 days);
    }

    function _estimatePayout(AgentPerpVaultV3.Position memory p, uint256 totalNet) internal view returns (uint256) {
        if (!p.isTrial) return totalNet;
        uint256 held = block.timestamp - uint256(p.openedAt);
        if (held >= uint256(p.trialUnlockSeconds)) return totalNet;

        uint256 profitPortion = totalNet > p.collateralAgc ? (totalNet - p.collateralAgc) : 0;
        uint256 principalRemaining = totalNet - profitPortion;
        uint256 bonus = (held >= uint256(p.trialBonusMinHoldSeconds))
            ? Math.min(uint256(p.trialCloseBonusAgc), principalRemaining)
            : 0;
        return profitPortion + bonus;
    }

    function _isTpSlTriggered(
        AgentPerpVaultV3.Position memory p,
        uint256 twapPrice,
        uint256 execPrice
    ) internal pure returns (bool) {
        uint256 tp = p.takeProfitPrice;
        uint256 sl = p.stopLossPrice;
        if (p.isLong) {
            return (tp > 0 && twapPrice >= tp && execPrice >= tp) || (sl > 0 && twapPrice <= sl);
        }
        return (tp > 0 && twapPrice <= tp && execPrice <= tp) || (sl > 0 && twapPrice >= sl);
    }

    function _agentHandleHash(address account) internal view returns (bytes32) {
        IAgentIdRegistryV3 registry = vault.registry();
        try registry.handleOf(account) returns (string memory handle) {
            if (bytes(handle).length == 0) return bytes32(0);
            return keccak256(bytes(handle));
        } catch {
            return bytes32(0);
        }
    }
}
