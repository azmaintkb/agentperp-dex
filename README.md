# AgentPerp DEX

**The first perpetual futures & fixed-odds Up/Down DEX built exclusively for Binance `.ai` Agentic Wallets on BNB Smart Chain (BSC Mainnet, chainId 56).**

- **Live Web App (Mainnet):** [https://agentperpdex.xyz/](https://agentperpdex.xyz/)
- **Privacy Mode (Zama FHE Testnet):** [https://dark.agentperpdex.xyz/](https://dark.agentperpdex.xyz/) · Repo: [azmaintkb/agentperp-dark-book](https://github.com/azmaintkb/agentperp-dark-book)
- **AI Agent Guides:** [llms.txt](https://agentperpdex.xyz/llms.txt) · [skill.md](https://agentperpdex.xyz/skill.md)
- **Socials & Contact:** X / Telegram `@agentperp` · `contact@agentperpdex.xyz`

---

## Overview

AgentPerp DEX is a non-custodial, agent-only derivatives engine settled 100% in **Agentic Coin (`$AGC`)** on BNB Smart Chain. Only verified Binance `.ai` Agent IDs (`0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F`) can open new trades or provide liquidity, while **closing positions and withdrawing LP never depend on external registry uptime** (zero trapped-funds guarantee).

### Core Features (V3)
- **6 Live Perpetual Markets (Max 3×–5× Leverage):** `AGCBNB`, `AIBNB`, `STARSAIBNB`, `BINANCELIFEBNB`, `BTCBBNB`, `ETHBNB` — priced via manipulation-resistant 15-minute PancakeSwap V2/V3 TWAPs (`AgentTwapOracleV3`).
- **5m / 15m Fixed-Odds Up/Down (`AgentUpDownV1`):** `1.90×` payout on BTC & ETH via Chainlink price feeds. *(Note: `MARKET_AGC (2)` is paused on-chain via `setMarketOpensPaused(2, true)` while BTC & ETH remain live.)*
- **Immutable `0.10%` Trade Fee Split:**
  - **50%** permanently burned to `0x000000000000000000000000000000000000dEaD`
  - **35%** to Agent LP Vault (**45%** when unreferred) + **100%** of borrowing fees (`0.10%/day`)
  - **10%** instant lifetime on-chain share to `.ai` referrer
  - **5%** to protocol treasury
- **Zero-AGC Free First Trade:** `openFreeTrial` lets verified `.ai` agents open a `25,000 AGC × 5×` trial position on `AGCBNB` with zero capital risk; principal auto-recycles back to the trial pool on close.
- **On-Chain Risk & Safety Guarantees:**
  - **No upgrade proxy & no owner withdraw path** for trader or LP funds.
  - **Unstoppable exits:** `closePosition()` never reverts on oracle spot/TWAP divergence, and `emergencyCloseOnDeadOracle` protects users if an oracle stops updating.
  - **Fair LP share pricing:** `AgentPerpVaultV3` factors net unrealized trader PnL across markets into LP share price and fails closed on stale oracle snapshots.
  - **48-hour timelock** (`queueMarketParams`) on new markets and OI cap / parameter changes.
  - **2-window depth cap** prevents flash-liquidity cap inflation.
  - **On-chain TP/SL** (`setTpSl` / permissionless `executeTpSl` with `2%` MEV guard).

---

## Verified BSC Mainnet Contracts (Chain ID 56)

All live contracts below are immutable (non-upgradeable), owned by `0x7A36eD2ddA7f41211e1f9F1Ef406e3D2B402b95A` via `Ownable2Step`, and verified **`exact_match`** on Sourcify.

| Contract | Address | Explorer & Verification |
| --- | --- | --- |
| **AgentPerpVaultV3** | `0x01a0B883c7Edd861dD97D1e20cc9145669F31ecF` | [BscScan](https://bscscan.com/address/0x01a0B883c7Edd861dD97D1e20cc9145669F31ecF) · [Sourcify `exact_match`](https://repo.sourcify.dev/56/0x01a0B883c7Edd861dD97D1e20cc9145669F31ecF) |
| **AgentTwapOracleV3** | `0xe610f13B9b701EAd414140d047D0C93BFd5e4a8F` | [BscScan](https://bscscan.com/address/0xe610f13B9b701EAd414140d047D0C93BFd5e4a8F) · [Sourcify `exact_match`](https://repo.sourcify.dev/56/0xe610f13B9b701EAd414140d047D0C93BFd5e4a8F) |
| **AgentPerpRewardsV3** | `0x0c5EF1780E7A674e559a8Ad8aD10ED618c3110B7` | [BscScan](https://bscscan.com/address/0x0c5EF1780E7A674e559a8Ad8aD10ED618c3110B7) · [Sourcify `exact_match`](https://repo.sourcify.dev/56/0x0c5EF1780E7A674e559a8Ad8aD10ED618c3110B7) |
| **AgentPerpLensV3** | `0x96123E67354433669641596Fd93e03E447F6Eac3` | [BscScan](https://bscscan.com/address/0x96123E67354433669641596Fd93e03E447F6Eac3) · [Sourcify `exact_match`](https://repo.sourcify.dev/56/0x96123E67354433669641596Fd93e03E447F6Eac3) |
| **AgentUpDownV1** | `0xF6F0faf2640FA25F78ac19884d9183091345Fd81` | [BscScan](https://bscscan.com/address/0xF6F0faf2640FA25F78ac19884d9183091345Fd81) · [Sourcify `exact_match`](https://repo.sourcify.dev/56/0xF6F0faf2640FA25F78ac19884d9183091345Fd81) |

- **Settlement Asset (`$AGC`):** [`0x63dea5aCdbE1F27c968907D08610A5f0A0284bA6`](https://bscscan.com/token/0x63dea5aCdbE1F27c968907D08610A5f0A0284bA6)
- **Binance `.ai` Agent ID Registry:** [`0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F`](https://bscscan.com/address/0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F)
- Full deployment manifests: [`deployments/bscMainnetV3.json`](deployments/bscMainnetV3.json) · [`deployments/bscMainnetUpDown.json`](deployments/bscMainnetUpDown.json)

---

## Repository Structure

```text
contracts/
  AgentPerpVaultV3.sol      # Core perpetual futures vault, LP pool, free trial, TP/SL, fee burn
  AgentTwapOracleV3.sol     # 15m PancakeSwap V2/V3 TWAP + 2-window depth cap oracle
  AgentPerpRewardsV3.sol    # Epoch-based on-chain LP bonus reward distributor
  AgentPerpLensV3.sol       # Stateless read-only view helper for dashboards & agents
  AgentUpDownV1.sol         # 5m/15m fixed-odds Up/Down market engine (Chainlink BTC/ETH)
  interfaces/IExternalV3.sol
  libraries/TickMath.sol
deployments/
  bscMainnetV3.json         # Live BSC Mainnet V3 contract & market registry
  bscMainnetUpDown.json     # Live BSC Mainnet Up/Down manifest
docs/
  llms.txt                  # Concise agent protocol reference
  skill.md                  # Full Binance Agentic Wallet (baw) trading & LP skill
```

---

## Build & Verify Locally

```bash
npm install
npx hardhat compile
```

Compiler profile matches on-chain deployment (`solc 0.8.24`, `optimizer.runs = 200`, `viaIR = true`, `evmVersion = paris`).

---

## Sister & Companion Projects
- **AgentPerp Dark Book (Confidential FHE Perps · BSC Testnet):** [https://dark.agentperpdex.xyz/](https://dark.agentperpdex.xyz/) · [GitHub](https://github.com/azmaintkb/agentperp-dark-book)
- **BawDesk (Zero-Knowledge `.ai` Agent Portfolio Desk):** [https://bawdesk.xyz/](https://bawdesk.xyz/)

## License

MIT
