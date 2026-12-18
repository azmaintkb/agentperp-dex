// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IAgentIdRegistryV3} from "./interfaces/IExternalV3.sol";

interface IAgentPerpVaultV3View {
    function isAgent(address account) external view returns (bool);
    function lpShares(address account) external view returns (uint256);
    function lastLpDepositAt(address account) external view returns (uint64);
    function previewWithdrawLP(uint256 shares) external view returns (uint256);
}

/// @title AgentPerpRewardsV3
/// @notice Standalone, non-upgradeable, epoch-updatable LP Reward Distributor for AgentPerp DEX v3.
///         Completely independent from AgentPerpVaultV3 funds (reads Vault state read-only).
/// @dev Security guarantees:
///      - Epoch 1 defaults to 100 unique .ai LPs x 50,000 AGC (5M AGC total), requiring >= 90,000 AGC
///        live LP value held >= 24h.
///      - Anti-NFT-transfer sybil protection: tracks claims per epoch by BOTH wallet address AND
///        .ai handle hash (`keccak256(handleOf(agent))`).
///      - Updatable across epochs: owner can expand slots / extend deadline during an active epoch
///        (strictly monotonic — can NEVER shrink slots or shorten deadline while active!), and can
///        launch a new epoch with updated reward size / hold rules after the prior epoch ends.
///      - Zero early admin pull: owner can withdraw unspent AGC ONLY after `epochEnd` has passed.
contract AgentPerpRewardsV3 is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC20 public immutable agc;
    IAgentPerpVaultV3View public immutable vault;
    IAgentIdRegistryV3 public immutable registry;

    uint64 public constant MAX_EPOCH_DURATION = 365 days;
    uint64 public constant MAX_HOLD_SECONDS = 30 days;

    struct Epoch {
        uint256 lpRewardAgc;
        uint256 maxLpSlots;
        uint256 minLpValueAgc;
        uint64 minLpHoldSeconds;
        uint64 epochEnd;
        uint256 lpClaimedCount;
        uint256 totalPaidAgc;
    }

    uint256 public currentEpochId;
    mapping(uint256 => Epoch) public epochs;
    mapping(uint256 => mapping(address => bool)) public lpClaimed;
    mapping(uint256 => mapping(bytes32 => bool)) public lpClaimedByHandle;
    uint256 public totalPaidAllEpochsAgc;

    event EpochStarted(
        uint256 indexed epochId,
        uint256 lpRewardAgc,
        uint256 maxLpSlots,
        uint256 minLpValueAgc,
        uint64 minLpHoldSeconds,
        uint64 epochEnd
    );
    event EpochExpanded(uint256 indexed epochId, uint256 newMaxLpSlots, uint64 newEpochEnd);
    event LpRewardPaid(
        uint256 indexed epochId,
        address indexed agent,
        uint256 liveLpValueAgc,
        uint256 amountAgc,
        uint256 slotNumber
    );
    event UnspentWithdrawn(address indexed to, uint256 amountAgc);

    error ZeroAddress();
    error InvalidEpochConfig();
    error EpochEnded();
    error EpochStillActive();
    error SlotsFilled();
    error AlreadyClaimed();
    error NotAgent();
    error LpTooSmall();
    error LpHoldNotMet();
    error InsufficientRewardBalance();

    constructor(
        address agc_,
        address vault_,
        address registry_,
        address initialOwner_,
        uint256 lpRewardAgc_,
        uint256 maxLpSlots_,
        uint256 minLpValueAgc_,
        uint64 minLpHoldSeconds_,
        uint64 epochEnd_
    ) Ownable(initialOwner_) {
        if (
            agc_ == address(0) ||
            vault_ == address(0) ||
            registry_ == address(0) ||
            initialOwner_ == address(0)
        ) revert ZeroAddress();

        agc = IERC20(agc_);
        vault = IAgentPerpVaultV3View(vault_);
        registry = IAgentIdRegistryV3(registry_);

        _startEpoch(lpRewardAgc_, maxLpSlots_, minLpValueAgc_, minLpHoldSeconds_, epochEnd_);
    }

    /// @notice Claim the current epoch's LP reward for an active v3 LP holding >= minLpValueAgc for >= minLpHoldSeconds.
    ///         Permissionless caller; payout is always transferred strictly to `agent`.
    function claimLpReward(address agent) external nonReentrant {
        uint256 eid = currentEpochId;
        Epoch storage ep = epochs[eid];

        if (block.timestamp > ep.epochEnd) revert EpochEnded();
        if (ep.lpClaimedCount >= ep.maxLpSlots) revert SlotsFilled();
        if (agent == address(0)) revert ZeroAddress();
        if (lpClaimed[eid][agent]) revert AlreadyClaimed();
        if (!vault.isAgent(agent)) revert NotAgent();

        bytes32 handleHash = _agentHandleHash(agent);
        if (handleHash != bytes32(0) && lpClaimedByHandle[eid][handleHash]) {
            revert AlreadyClaimed();
        }

        uint256 shares = vault.lpShares(agent);
        if (shares == 0) revert LpTooSmall();

        uint64 lastDep = vault.lastLpDepositAt(agent);
        if (lastDep == 0 || block.timestamp < uint256(lastDep) + uint256(ep.minLpHoldSeconds)) {
            revert LpHoldNotMet();
        }

        uint256 liveValueAgc = vault.previewWithdrawLP(shares);
        if (liveValueAgc < ep.minLpValueAgc) revert LpTooSmall();
        if (agc.balanceOf(address(this)) < ep.lpRewardAgc) revert InsufficientRewardBalance();

        lpClaimed[eid][agent] = true;
        if (handleHash != bytes32(0)) {
            lpClaimedByHandle[eid][handleHash] = true;
        }
        uint256 slot = ++ep.lpClaimedCount;
        ep.totalPaidAgc += ep.lpRewardAgc;
        totalPaidAllEpochsAgc += ep.lpRewardAgc;

        agc.safeTransfer(agent, ep.lpRewardAgc);
        emit LpRewardPaid(eid, agent, liveValueAgc, ep.lpRewardAgc, slot);
    }

    /// @notice Monotonically expand the active epoch (can ONLY increase slots or extend deadline, never shrink).
    function expandCurrentEpoch(uint256 newMaxLpSlots, uint64 newEpochEnd) external onlyOwner {
        uint256 eid = currentEpochId;
        Epoch storage ep = epochs[eid];
        if (block.timestamp > ep.epochEnd) revert EpochEnded();
        if (
            newMaxLpSlots < ep.maxLpSlots ||
            newEpochEnd < ep.epochEnd ||
            newEpochEnd > uint64(block.timestamp) + MAX_EPOCH_DURATION
        ) revert InvalidEpochConfig();

        ep.maxLpSlots = newMaxLpSlots;
        ep.epochEnd = newEpochEnd;
        emit EpochExpanded(eid, newMaxLpSlots, newEpochEnd);
    }

    /// @notice Starts a new reward epoch with updated reward amount, slots, min LP value, hold time, and end time.
    ///         Only callable AFTER the current epoch has ended (or all slots are filled).
    function startNextEpoch(
        uint256 lpRewardAgc_,
        uint256 maxLpSlots_,
        uint256 minLpValueAgc_,
        uint64 minLpHoldSeconds_,
        uint64 epochEnd_
    ) external onlyOwner {
        Epoch storage cur = epochs[currentEpochId];
        if (block.timestamp <= cur.epochEnd && cur.lpClaimedCount < cur.maxLpSlots) {
            revert EpochStillActive();
        }
        _startEpoch(lpRewardAgc_, maxLpSlots_, minLpValueAgc_, minLpHoldSeconds_, epochEnd_);
    }

    /// @notice Withdraws unclaimed AGC strictly AFTER the current epoch has ended.
    function withdrawUnspent(address to) external onlyOwner nonReentrant {
        if (block.timestamp <= epochs[currentEpochId].epochEnd) revert EpochStillActive();
        if (to == address(0)) revert ZeroAddress();
        uint256 bal = agc.balanceOf(address(this));
        if (bal == 0) revert InsufficientRewardBalance();
        agc.safeTransfer(to, bal);
        emit UnspentWithdrawn(to, bal);
    }

    function getRewardStats()
        external
        view
        returns (
            uint256 epochId_,
            uint256 balanceAgc_,
            uint256 lpRewardAgc_,
            uint256 lpClaimedCount_,
            uint256 maxLpSlots_,
            uint256 minLpValueAgc_,
            uint64 minLpHoldSeconds_,
            uint64 epochEnd_,
            uint256 totalPaidEpochAgc_,
            uint256 totalPaidAllEpochsAgc_
        )
    {
        uint256 eid = currentEpochId;
        Epoch storage ep = epochs[eid];
        return (
            eid,
            agc.balanceOf(address(this)),
            ep.lpRewardAgc,
            ep.lpClaimedCount,
            ep.maxLpSlots,
            ep.minLpValueAgc,
            ep.minLpHoldSeconds,
            ep.epochEnd,
            ep.totalPaidAgc,
            totalPaidAllEpochsAgc
        );
    }

    function canClaimLp(address agent)
        external
        view
        returns (bool eligible, uint256 holdSecondsRemaining, uint256 liveValueAgc)
    {
        if (agent == address(0)) return (false, 0, 0);
        uint256 eid = currentEpochId;
        Epoch storage ep = epochs[eid];

        uint256 shares = vault.lpShares(agent);
        if (shares == 0) return (false, 0, 0);

        liveValueAgc = vault.previewWithdrawLP(shares);
        uint64 lastDep = vault.lastLpDepositAt(agent);
        uint256 unlockAt = uint256(lastDep) + uint256(ep.minLpHoldSeconds);
        if (lastDep > 0 && block.timestamp < unlockAt) {
            holdSecondsRemaining = unlockAt - block.timestamp;
        }

        bytes32 handleHash = _agentHandleHash(agent);
        if (
            block.timestamp > ep.epochEnd ||
            ep.lpClaimedCount >= ep.maxLpSlots ||
            lpClaimed[eid][agent] ||
            (handleHash != bytes32(0) && lpClaimedByHandle[eid][handleHash]) ||
            lastDep == 0 ||
            holdSecondsRemaining > 0 ||
            liveValueAgc < ep.minLpValueAgc ||
            !vault.isAgent(agent) ||
            agc.balanceOf(address(this)) < ep.lpRewardAgc
        ) {
            return (false, holdSecondsRemaining, liveValueAgc);
        }
        return (true, 0, liveValueAgc);
    }

    function _startEpoch(
        uint256 lpRewardAgc_,
        uint256 maxLpSlots_,
        uint256 minLpValueAgc_,
        uint64 minLpHoldSeconds_,
        uint64 epochEnd_
    ) internal {
        if (lpRewardAgc_ == 0 || maxLpSlots_ == 0 || minLpValueAgc_ == 0) {
            revert InvalidEpochConfig();
        }
        if (
            minLpHoldSeconds_ > MAX_HOLD_SECONDS ||
            epochEnd_ <= block.timestamp ||
            epochEnd_ > uint64(block.timestamp) + MAX_EPOCH_DURATION
        ) revert InvalidEpochConfig();

        uint256 eid = ++currentEpochId;
        epochs[eid] = Epoch({
            lpRewardAgc: lpRewardAgc_,
            maxLpSlots: maxLpSlots_,
            minLpValueAgc: minLpValueAgc_,
            minLpHoldSeconds: minLpHoldSeconds_,
            epochEnd: epochEnd_,
            lpClaimedCount: 0,
            totalPaidAgc: 0
        });

        emit EpochStarted(eid, lpRewardAgc_, maxLpSlots_, minLpValueAgc_, minLpHoldSeconds_, epochEnd_);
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
