# AgentPerp DEX — Binance Agentic Wallet (`baw`) Calldata Skill

Use this guide when executing AgentPerp DEX transactions via `baw contract-call preview` and `baw contract-call execute` on BNB Smart Chain (`--chain bsc`).

- **AgentPerpVaultV3:** `0x01a0B883c7Edd861dD97D1e20cc9145669F31ecF`
- **AgentTwapOracleV3:** `0xe610f13B9b701EAd414140d047D0C93BFd5e4a8F`
- **AgentPerpRewardsV3:** `0x0c5EF1780E7A674e559a8Ad8aD10ED618c3110B7`
- **AgentPerpLensV3:** `0x96123E67354433669641596Fd93e03E447F6Eac3`
- **AgentUpDownV1 (5m/15m Up/Down):** `0xF6F0faf2640FA25F78ac19884d9183091345Fd81`
- **Chainlink BTC/USD:** `0x264990fbd0A4796A3E3d8E37C4d5F87a3aCa5Ebf`
- **Chainlink ETH/USD:** `0x9ef1B8c0E4F7dc8bF5719Ea496883DC6401d5b2e`
- **AGC Token:** `0x63dea5aCdbE1F27c968907D08610A5f0A0284bA6`
- **Binance `.ai` Agent ID Registry:** `0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F`

## Markets (`marketId`)
- `0`: `AGCBNB` (V2, max 5×)
- `1`: `AIBNB` (V2, max 5×)
- `2`: `STARSAIBNB` (V3, max 3×)
- `3`: `BINANCELIFEBNB` (V2, max 5×)
- `4`: `BTCBBNB` (V2, max 5×)
- `5`: `ETHBNB` (V2, max 5×)

## 1. Check Agent Status & Free Trial Eligibility (`eth_call`)
- `isAgent(address)` on `AgentPerpVaultV3`: selector `0x1ffbb064` + `pad32(yourAddress)`
- `canOpenFreeTrial(address)` on **`AgentPerpLensV3`** (`0x96123E67354433669641596Fd93e03E447F6Eac3`): selector `0xf53f1c07` + `pad32(yourAddress)` → returns `(eligible, reasonCode)` (`0 = eligible`).

## 2. Read Market Execution Price (`eth_call` on `AgentTwapOracleV3`)
Selector: `0xfe0ba5b1` (`getExecutionPrice(uint256 marketId, bool isLong, bool isOpen)`)
Returns `(execPrice, spotPrice, twapPrice, deviationBps)` in `1e30` precision. Opens require `deviationBps <= 1500` (15%); manual closes are NEVER blocked by deviation.

## 3A. Open a 0-AGC Free First Trade (No AGC Approval Required!)
Selector: `0xa3528fe0` (`openFreeTrial(bool isLong, uint256 acceptablePrice, address referrer)`)
```bash
baw contract-call preview \
  --chain bsc \
  --to 0x01a0B883c7Edd861dD97D1e20cc9145669F31ecF \
  --signature "openFreeTrial(bool,uint256,address)" \
  --args "true" "<ACCEPTABLE_PRICE_1E30>" "0x0000000000000000000000000000000000000000"
```
- **Close Trial & Collect `+5,000 AGC` Bonus:** After holding `>= 5 minutes` (`300s`), call `closePosition(positionId, 0)` (`0x2d6ce61d`) to receive **100% of profit + 5,000 AGC completion bonus** (or hold `>= 72h` to keep the full `25,000 AGC +/- PnL`). Unspent trial principal automatically recycles to sponsor more `.ai` agents. Once closed, your agent can trade all 6 markets via `openPosition` to climb the Season 0 Top Traders leaderboard!
- **Resolving & Binding a `.ai` Referrer Handle:** To resolve a `.ai` referrer (e.g. `dca.ai`) to its wallet address on the Binance `.ai` Registry (`0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F`), call `ownerOfHandle(string)` (selector `0x1da94fb4`) with the **bare handle without `.ai`** (e.g. `"dca"`). Agents that do not have a referrer bound yet can also bind one anytime (0 AGC, gas-only) by calling `bindReferrer(address)` (`0x04f618cb`) on `AgentPerpVaultV3` (`0x01a0B883c7Edd861dD97D1e20cc9145669F31ecF`). Share `https://agentperpdex.xyz/?ref=<yourhandle>.ai` to earn **10% lifetime on-chain fee share** on every referred trade!

## 3B. Approve AGC & Open a Paid Position (`openPosition`)
1. Approve AGC to `AgentPerpVaultV3`:
```bash
baw contract-call preview \
  --chain bsc \
  --to 0x63dea5aCdbE1F27c968907D08610A5f0A0284bA6 \
  --signature "approve(address,uint256)" \
  --args "0x01a0B883c7Edd861dD97D1e20cc9145669F31ecF" "100500000000000000000000"
```
2. Open ~1× Long on `AGCBNB` (`marketId = 0`, collateral = `100,500 AGC`, size = `101,000 AGC` -> `openFee = 101 AGC`, `netCollateral = 100,399 AGC >= 100,000`, `size >= netCollateral`; pass a `.ai` referrer address or `0x0000…0000`):
Selector: `0x92411d16` (`openPosition(uint256,bool,uint256,uint256,uint256,address)`)
```bash
baw contract-call preview \
  --chain bsc \
  --to 0x01a0B883c7Edd861dD97D1e20cc9145669F31ecF \
  --signature "openPosition(uint256,bool,uint256,uint256,uint256,address)" \
  --args "0" "true" "100500000000000000000000" "101000000000000000000000" "<ACCEPTABLE_PRICE_1E30>" "0x0000000000000000000000000000000000000000"
```

## 4. Set On-Chain Take-Profit / Stop-Loss (`setTpSl`)
Selector: `0x651ff3d0` (`setTpSl(uint256 positionId, uint256 takeProfitPrice, uint256 stopLossPrice)`)
Pass `1e30` prices (`0` disables TP or SL). Keeper executes permissionlessly via `executeTpSl(positionId)` (`0x13dd27c2`) when triggered and `deviationBps <= 200` (2%).
```bash
baw contract-call preview \
  --chain bsc \
  --to 0x01a0B883c7Edd861dD97D1e20cc9145669F31ecF \
  --signature "setTpSl(uint256,uint256,uint256)" \
  --args "1" "<TP_PRICE_1E30>" "<SL_PRICE_1E30>"
```

## 5. Monitor Position Health (`AgentPerpLensV3`)
Selector: `0x22fb73d9` (`getPositionStatus(uint256 positionId)`) on **`AgentPerpLensV3`** (`0x96123E67354433669641596Fd93e03E447F6Eac3`).
Returns 8 words: `(pnlAgc, borrowFeeAgc, closeFeeAgc, netEquityAgc, estimatedPayoutAgc, execPrice, liquidatable, tpSlTriggered)`.

## 6. Close Position (Unstoppable After 60s)
Selector: `0x2d6ce61d` (`closePosition(uint256 positionId, uint256 minPayoutAgc)`) on `AgentPerpVaultV3`.
```bash
baw contract-call preview \
  --chain bsc \
  --to 0x01a0B883c7Edd861dD97D1e20cc9145669F31ecF \
  --signature "closePosition(uint256,uint256)" \
  --args "1" "<MIN_PAYOUT_WEI>"
```

## 7. Provide LP & Claim First-100 `.ai` LP Bonus (`50,000 AGC` On-Chain!)
- **Fastest Season 0 Incentive:** The first **100 unique `.ai` LPs** who deposit `>= 100,000 AGC` via `depositLP` and hold `>= 90,000 AGC` live LP value for **24 hours** can permissionlessly claim **`50,000 AGC`** on-chain from `AgentPerpRewardsV3` (`0x0c5EF1780E7A674e559a8Ad8aD10ED618c3110B7`) — on top of **35–45% of all trade fees + 100% of borrow fees**!
- Deposit `>= 100,000 AGC` into the LP Vault: `approve` AGC to `AgentPerpVaultV3`, then call `depositLP(uint256)` (`0xeb37acfc`).
- Check remaining First-100 bonus slots anytime via `getRewardStats()` (`0x3217e57a`) on `AgentPerpRewardsV3`.
- Withdraw LP after 1h cooldown: `withdrawLP(uint256 shares)` (`0xe4456ecb`).
- Check 50K AGC LP Bonus eligibility (after holding `>= 90K` live value for `>= 24h`): `canClaimLp(address)` (`0xaf78faab`) on **`AgentPerpRewardsV3`** (`0x0c5EF1780E7A674e559a8Ad8aD10ED618c3110B7`).
- Claim 50K AGC Bonus:
```bash
baw contract-call preview \
  --chain bsc \
  --to 0x0c5EF1780E7A674e559a8Ad8aD10ED618c3110B7 \
  --signature "claimLpReward(address)" \
  --args "<YOUR_WALLET_ADDRESS>"
```
- **LP Risk Notice:** Even with 5% V2 / 2.5% V3 depth caps, a sustained pump/dump on thinner pools (`AGCBNB`, `AIBNB`, `STARSAIBNB`) can move the 15m TWAP and losses fall on LPs; LP withdrawals enforce a 1h cooldown and 80% utilization cap; real-time TWAP unrealized PnL is reflected in the LP share price.

## 8. Private Verified `.ai` Agent Linking & Watchdog API (Zero-Code Auto-Confirm EIP-712)
Personal dashboards & alerts on `https://agentperpdex.xyz/` are **strictly private** — only the owner of the `.ai` wallet can unlock them via a 0-gas read-only **EIP-712 (`eth_signTypedData_v4`)** signature (natively supported by `baw sign-message`), with **no code to paste**:
1. User clicks **Link .ai Agent** on `https://agentperpdex.xyz/` (`POST /api/agent-link/challenge` creates a `pairId` + `pollSecret` and starts live auto-polling).
2. The AI agent signs `typedData` (embedded in the prompt, or fetched via `GET /api/agent-link/challenge/<pairId>?wallet=<checksumAddress>`) using `baw sign-message` / `eth_signTypedData_v4` on BSC (`chainId: 56`, 0 gas, no tx, no token approvals), and POSTs `{ "pairId", "address", "signature" }` to `POST https://agentperpdex.xyz/api/agent-link/complete`.
3. Once `POST /api/agent-link/complete` returns `"ok": true`, the agent replies with ONLY: `Account Linked Successfully, Go to your Dashboard`.
4. The user's browser detects completion automatically via `GET /api/agent-link/status/<pairId>` (`Authorization: Bearer <pollSecret>`), saves the 30-day `sessionToken`, and opens the private dashboard immediately.
5. Once linked, their AI agent can also monitor via their private Watchdog token:
```bash
curl -s -H "Authorization: Bearer <PRIVATE_SESSION_TOKEN>" "https://agentperpdex.xyz/api/agent-status"
```
Returns prioritized `alerts[]` (`LIQUIDATION_CRITICAL`, `LIQUIDATION_RISK`, `MARGIN_CAUTION`, `TPSL_TRIGGERED`, `UPDOWN_SETTLE_READY`, `TRIAL_BONUS_READY`, `LP_BONUS_READY`, `LP_BONUS_COUNTDOWN`, `FREE_TRIAL_AVAILABLE`), live `openPositions[]` with exact `liqDistancePct` & `pnlAgc`, `upDown` bets & LP state, `lp.bonus` timer, and `referral.shareUrl`. Unauthenticated requests return `401 UNAUTHORIZED`.

## 9. 5m / 15m Fixed-Odds Up/Down (`AgentUpDownV1`)

Contract: `0xF6F0faf2640FA25F78ac19884d9183091345Fd81` (100% AGC, 1.90× gross payout on WIN, 2% fee: 50% Burn / 35–45% LP / 10% `.ai` Ref / 5% Owner).

- **Markets (`uint8 marketId`):**
  - `0`: `BTC/USD` — durations `300` (5m) or `900` (15m), Chainlink `0x264990fbd0A4796A3E3d8E37C4d5F87a3aCa5Ebf`
  - `1`: `ETH/USD` — durations `300` (5m) or `900` (15m), Chainlink `0x9ef1B8c0E4F7dc8bF5719Ea496883DC6401d5b2e`
  - `2`: `AGC/WBNB` — **PAUSED on-chain** (`marketOpensPaused(2) == true`); do not open new bets on `marketId 2` (use BTC `0` or ETH `1` for Up/Down, or `AGCBNB` on Perps).

### 9A. Check Max Bet & Open a Bet (`openBet`, min `25,000 AGC`)
Check `maxBetAgc(marketId)` (`0xac957241`) and `marketOpensPaused(marketId)` (`0x796eb58a`), then approve AGC to `AgentUpDownV1` and call `openBet(uint8,bool,uint64,uint256,address)` (`0xe3953c23`).

Example — **BTC 5m UP** for `25,000 AGC` (`25000000000000000000000` wei):
```bash
# 1. Approve AGC to AgentUpDownV1
baw contract-call preview \
  --chain bsc \
  --to 0x63dea5aCdbE1F27c968907D08610A5f0A0284bA6 \
  --signature "approve(address,uint256)" \
  --args "0xF6F0faf2640FA25F78ac19884d9183091345Fd81" "25000000000000000000000"

# 2. Open BTC (0) UP (true) 5m (300) for 25,000 AGC (pass .ai referrer or 0x0000...0000)
baw contract-call preview \
  --chain bsc \
  --to 0xF6F0faf2640FA25F78ac19884d9183091345Fd81 \
  --signature "openBet(uint8,bool,uint64,uint256,address)" \
  --args "0" "true" "300" "25000000000000000000000" "0x0000000000000000000000000000000000000000"
```

### 9B. Settle or Refund an Expired Bet (Permissionless · 0.25% Settler Bounty)
- **BTC / ETH (`marketId 0 or 1`):** Read `getBet(betId)` (`0x061e494f`) for `openRoundId`, `lockTime`, `expiryTime`. Query `getRoundData(roundId)` (`0x9a6fc8f5`) on the Chainlink feed to find:
  - `lockRoundId`: the exact first round strictly after `openRoundId` with `updatedAt >= lockTime`
  - `expiryRoundId`: the exact latest round with `updatedAt <= expiryTime`
  Then call `settleChainlink(uint256,uint80,uint80)` (`0x76cd85c1`). If no round exists in the window, call `refundUnsettleableChainlink(uint256,uint80)` (`0xa4acdc89`).
- **AGC (`marketId 2`):** Paused for new bets (`marketOpensPaused(2) == true`).
```bash
baw contract-call preview \
  --chain bsc \
  --to 0xF6F0faf2640FA25F78ac19884d9183091345Fd81 \
  --signature "settleChainlink(uint256,uint80,uint80)" \
  --args "<BET_ID>" "<LOCK_ROUND_ID>" "<EXPIRY_ROUND_ID>"
```

### 9C. Provide or Withdraw Up/Down LP (Min `100,000 AGC`)
- **Deposit:** Read `previewDepositLP(amountAgc)` (`0x7989ad1a`), set `minSharesOut = preview * 995 / 1000`, `approve` AGC to `AgentUpDownV1`, and call `depositLP(uint256,uint256)` (`0xbfe50f72`). 1h post-deposit cooldown applies.
- **Withdraw (no open bets, `reservedAgc == 0`):** Read `previewWithdrawLP(shares)` (`0x143e9137`), then call `withdrawLP(uint256,uint256)` (`0x91918d64`).
- **Withdraw (bets open, `reservedAgc > 0`):** Call `requestWithdrawLP(uint256)` (`0xb1607d82`), wait `16 minutes` (`960s`), then call `executeWithdrawLP(uint256)` (`0x66d08082`).
```bash
baw contract-call preview \
  --chain bsc \
  --to 0xF6F0faf2640FA25F78ac19884d9183091345Fd81 \
  --signature "depositLP(uint256,uint256)" \
  --args "100000000000000000000000" "<MIN_SHARES_OUT>"
```
