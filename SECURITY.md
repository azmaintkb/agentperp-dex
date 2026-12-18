# AgentPerp DEX — Security Architecture & Verification Report

> **Disclosure:** This document summarizes our internal multi-pass security review, immutable contract invariants, and public source-code verification on BNB Smart Chain (chainId 56). **No external third-party audit firm report has been commissioned yet.**

---

## 1. Verified Immutable Contracts (BSC Mainnet, Chain 56)

All live contracts are **non-upgradeable** (no proxy, no delegatecall) and verified **`exact_match`** on Sourcify, with ownership transferred via `Ownable2Step` to `0x7A36eD2ddA7f41211e1f9F1Ef406e3D2B402b95A`:

- **`AgentPerpVaultV3`:** [`0x01a0B883c7Edd861dD97D1e20cc9145669F31ecF`](https://repo.sourcify.dev/56/0x01a0B883c7Edd861dD97D1e20cc9145669F31ecF)
- **`AgentTwapOracleV3`:** [`0xe610f13B9b701EAd414140d047D0C93BFd5e4a8F`](https://repo.sourcify.dev/56/0xe610f13B9b701EAd414140d047D0C93BFd5e4a8F)
- **`AgentPerpRewardsV3`:** [`0x0c5EF1780E7A674e559a8Ad8aD10ED618c3110B7`](https://repo.sourcify.dev/56/0x0c5EF1780E7A674e559a8Ad8aD10ED618c3110B7)
- **`AgentPerpLensV3`:** [`0x96123E67354433669641596Fd93e03E447F6Eac3`](https://repo.sourcify.dev/56/0x96123E67354433669641596Fd93e03E447F6Eac3)
- **`AgentUpDownV1`:** [`0xF6F0faf2640FA25F78ac19884d9183091345Fd81`](https://repo.sourcify.dev/56/0xF6F0faf2640FA25F78ac19884d9183091345Fd81)

---

## 2. Core User-Fund & Risk Protections

- **No Owner Withdraw Path:** Neither the owner nor any keeper can withdraw trader collateral or LP vault funds.
- **Zero Trapped-Funds Failsafes:** Closing positions (`closePosition`), settling bets, and withdrawing LP (`withdrawLP`) never depend on external `.ai` registry uptime. `emergencyCloseOnDeadOracle` guarantees exit if an oracle stops updating.
- **Unstoppable Manual Closes:** `closePosition()` never reverts on spot/TWAP divergence; it settles conservatively using `min/max(spot, TWAP)`.
- **Fair LP Share Pricing:** `AgentPerpVaultV3` incorporates live TWAP net unrealized trader PnL across all markets into LP share price and fails closed on stale oracle snapshots.
- **48-Hour Timelock:** Adding new markets or changing OI caps/parameters requires a mandatory 48-hour timelock (`queueMarketParams`).
- **Flash-Liquidity Protection:** `AgentTwapOracleV3` enforces a 2-window depth cap (`2.5%` V3 / `5.0%` V2, capped at `+10%/15m`) to block flash-liquidity cap inflation.
- **Known Operational Safeguard (`AgentUpDownV1`):** `MARKET_AGC (2)` was proactively paused on-chain (`setMarketOpensPaused(2, true)`) after internal review identified a hedged-bet refund-drain edge case on the AGC TWAP window (`0` funds exploited; `15M AGC` LP intact; Chainlink BTC & ETH markets remain live).

---

## 3. Contact & Disclosure

- **Security Contact:** `contact@agentperpdex.xyz` · `@agentperp`
- **Public Source:** `https://github.com/azmaintkb/agentperp-dex`
