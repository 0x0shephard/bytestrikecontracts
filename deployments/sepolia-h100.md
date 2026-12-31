# ByteStrike Sepolia Deployment — H100-PERP

> **Historical deployment snapshot vs. current `cyfrin/audit-fixes-minimal` scripts:** The contract addresses, initial state, and legacy parameter values below record the historical **2026-05-06 (UTC)** Sepolia deployment. Commit `9e6477430c98` is listed only as a historical reference revision (not an exact reproducible build revision — it lacks `ClearingHouseLogic`, `ClearingHouseFunding`, `script/DeploySepoliaH100.s.sol`, and `script/SeedAndUnpauseH100.s.sol`); the exact original deployment revision is unverified. Fresh deployments and parameter values use the current `cyfrin/audit-fixes-minimal` scripts noted alongside each table below.

Live on **Sepolia** (chain id `11155111`), market **H100-PERP**, mark = index = **$4.22**, IMR **10%**, MMR **5%**, liquidation penalty **2%** (cap $10,000).

---

## Core protocol addresses

| Contract | Address |
|---|---|
| **ClearingHouse** (UUPS proxy) | [`0xDf4DDD4019097B335dD507f916984A1A53E40a0d`](https://sepolia.etherscan.io/address/0xDf4DDD4019097B335dD507f916984A1A53E40a0d) |
| ClearingHouse implementation | [`0x914F7C5E7f870E3E77ce4d7AC6ba5cDf82f81873`](https://sepolia.etherscan.io/address/0x914F7C5E7f870E3E77ce4d7AC6ba5cDf82f81873) |
| ClearingHouseLogic (delegatecall target) | [`0x8a7FD495fECBc46e427A309d0f3cC5FC9355860d`](https://sepolia.etherscan.io/address/0x8a7FD495fECBc46e427A309d0f3cC5FC9355860d) |
| **CollateralVault** | [`0x44345dFCD97973329A88aaE8c1432ea90525Ed13`](https://sepolia.etherscan.io/address/0x44345dFCD97973329A88aaE8c1432ea90525Ed13) |
| **MarketRegistry** | [`0x236b75D39203506ee3180Ef2E1c7460a188C43c6`](https://sepolia.etherscan.io/address/0x236b75D39203506ee3180Ef2E1c7460a188C43c6) |
| **InsuranceFund** | [`0x132Ba3d3073FDa7440fb0594210C47eC19087eaD`](https://sepolia.etherscan.io/address/0x132Ba3d3073FDa7440fb0594210C47eC19087eaD) |
| **FeeRouter** | [`0xBCEA366b30eb1dcAC6968AECcc215E8797553a5e`](https://sepolia.etherscan.io/address/0xBCEA366b30eb1dcAC6968AECcc215E8797553a5e) |

## H100-PERP market

| Component | Address |
|---|---|
| **vAMM** (UUPS proxy, market-specific) | [`0x3e9Fb18d7C19Dfc25bC2d102be9453ee992D1993`](https://sepolia.etherscan.io/address/0x3e9Fb18d7C19Dfc25bC2d102be9453ee992D1993) |
| vAMM implementation (shared) | [`0xC943C963DAFc8043E349a9191D4c567f2CB693AA`](https://sepolia.etherscan.io/address/0xC943C963DAFc8043E349a9191D4c567f2CB693AA) |
| H100 base asset (placeholder mock) | [`0xd1F8374cFA52a2b6d7803dCCEf2615b269e59Ca3`](https://sepolia.etherscan.io/address/0xd1F8374cFA52a2b6d7803dCCEf2615b269e59Ca3) |

| Market parameter | Historical 2026-05-06 value | Current script value (`DeploySepoliaH100` / `SeedAndUnpauseH100`) |
|---|---|---|
| `marketId` | `keccak256("H100-PERP")` = `0x2bc0c3f3ef82289c7da8a9335c83ea4f2b5b8bd62b67c4f4e0dba00b304c2937` | same |
| Initial mark / index price | `$4.22` (`4_220_000_000_000_000_000`) | same |
| Initial base reserve (virtual) | `10_000` H100-hr | same |
| Initial quote reserve (virtual) | `42_200` USDC | same |
| Trade fee | `10` bps (0.10%) | **`20` bps (0.20%)** (incl. former 10 bps vAMM fee; vAMM `feeBps = 0`) |
| Funding clamp | `100` bps/hour | same |
| Funding k | `1e18` | same |
| **IMR** | **`1000` bps (10%)** | same |
| **MMR** | **`500` bps (5%)** | same |
| Liquidation penalty | `200` bps (2%) | same |
| Penalty cap | `$10,000` | same |
| Safe OI caps (`SafeOiCaps`) | unset on 2026-05-06 snapshot | **`125830975128527095610` (`~125.83e18`) net (`C`) / `251661950257054191220` (`~251.66e18`) gross (`G = 2C`)** (`M = 188746462692790643415` [`~188.75e18`], per-side ceiling `B = floor((G + C) / 2) = 188746462692790643415`, non-toward per-side bound `T = max(floor(G / 2), C) = C`; active new-open mark-tracking band starting from zero net OI with unoccupied gross headroom is **`[-2.47%, +2.56%]`** at `±C`; remaining per-side custody headroom is path-dependent: `R_L = max(0, B - L)` on the long side and `R_S = max(0, B - S)` on the short side — upper bounds on custody headroom, NOT unconditional executable trade size, because actual opens also obey net cap `C`, toward-index direction once `gross > G` or `(side > C and 2 * side > G)`, no-crossing, and execution constraints; `B - C = floor(C / 2) ≈ 62.92e18` is available initially starting from `(C, C)`, and returning to a centered mark does NOT replenish consumed capacity; worst-case `±M` curve envelope `[-3.67%, +3.88%]`) |
| vAMM reserve floors | `0` (not called on 2026-05-06 snapshot) | **`25%` of initial reserves** (`baseRes / 4`, `quoteRes / 4`) |

## Oracle stack

| Contract | Address | Notes (historical vs. current scripts) |
|---|---|---|
| Oracle (Chainlink, collateral valuation) | [`0x27F4970bd037c09440823755657c5fcF107532ae`](https://sepolia.etherscan.io/address/0x27F4970bd037c09440823755657c5fcF107532ae) | USDC/USD via `0xA2F78ab2355fe2f984D808B5CeE7FD0A93D5270E`; historical stale period `24h` (`86_400s`), current `DeploySepoliaH100.s.sol` sets `25h` (`90_000s`) on Sepolia (Arbitrum One has no hardcoded value in `DeployConfig.sol` — operators must supply `ETH_STALE_PERIOD`, `USDC_STALE_PERIOD`, and `BTC_STALE_PERIOD` via env vars, e.g. heartbeat plus margin such as `600s` for USDC/USD) |
| **CuOracle** (commit-reveal H100 index) | [`0x97f557594bA32e51c0eA215B1886111F24E957af`](https://sepolia.etherscan.io/address/0x97f557594bA32e51c0eA215B1886111F24E957af) | Owner = deployer; H100 asset registered (`minTimeInterval = 1s` testnet script value; raise in production) |
| CuOracleAdapter (IOracle wrapper) | [`0xbb296DB60A9BE18CB12ec05e098f8DcfEe4049AD`](https://sepolia.etherscan.io/address/0xbb296DB60A9BE18CB12ec05e098f8DcfEe4049AD) | `assetId = keccak256("H100")`; historical `maxAge = 1h` (`3_600s`), current scripts deploy `maxAge = 12h` (`43_200s`) |

## Tokens

| Token | Address | Decimals | Notes |
|---|---|---|---|
| **USDC** (mock, quote/collateral) | [`0x947Cc17D8CbC0Fc1E64de138eE4947d3AF9C26EE`](https://sepolia.etherscan.io/address/0x947Cc17D8CbC0Fc1E64de138eE4947d3AF9C26EE) | 6 | `mint(address,uint256)` is open — anyone can mint test USDC |
| H100 (mock, placeholder base) | [`0xd1F8374cFA52a2b6d7803dCCEf2615b269e59Ca3`](https://sepolia.etherscan.io/address/0xd1F8374cFA52a2b6d7803dCCEf2615b269e59Ca3) | 18 | Synthetic; never transferred during trades |

## Roles & accounts

| Role | Address |
|---|---|
| Deployer (DEFAULT_ADMIN on registry / vault, vAMM / IF / FeeRouter / CuOracle owner) | `0xCc624fFA5df1F3F4b30aa8abd30186a86254F406` |
| Treasury admin (FeeRouter) | `0xCc624fFA5df1F3F4b30aa8abd30186a86254F406` |
| Seed long wallet | `0x5618343fce114678a99Cf1Bb214b3E7271D48818` |
| Seed short wallet | `0xc29D6094F96E7Fd30F18AF95C6A550c40fe85C27` |

> Seed wallet private keys + the H100 oracle nonce are stored in `.env` (gitignored). `H100_NONCE` is single-use for the initial `DeploySepoliaH100` commit + matching `SeedAndUnpauseH100` reveal pair and **must not be reused** for any future commit on this CuOracle instance — generate a fresh `openssl rand -hex 32` each cycle (audit I-12). Likewise, whenever running Sepolia refresh scripts such as `CommitH100Refresh` / `CommitAllSepoliaPrices` (`script/CompleteSepoliaMarkets.s.sol`), always generate and pass a **fresh** `NONCE_BASE` (`openssl rand -hex 32`) on every refresh cycle so derived nonces are never reused. **Never commit `deployments/*.json` files containing unrevealed commit nonces to git before the reveal transaction is mined.**

## Initial state (verified post-deployment)

- vAMM mark price: `$4.22008…` (drift from $4.22 caused by seed long + short executing in the same block)
- Total long OI: `100` H100-hr
- Total short OI: `100` H100-hr (audit M-12 satisfied — funding has counterparties)
- Market active (unpaused): `true`
- Insurance fund balance: `100,000.42` USDC (100k seed donate + ~$0.42 trade fees from seed trades)

## Parameters configured (historical snapshot vs. current scripts)

- USDC collateral registered: 1% haircut, 5% liq incentive, 10M global cap, 1M per-account cap.
- Oracle stale period: historically 24h (`86,400` s); current `DeploySepoliaH100.s.sol` sets 25h (`90,000` s) on Sepolia (`DeployConfig.sol` has no default stale period for Arbitrum One — operators must set `ETH_STALE_PERIOD`, `USDC_STALE_PERIOD`, and `BTC_STALE_PERIOD` via env vars, e.g. heartbeat plus margin such as `600` s for USDC/USD).
- vAMM funding parameters: non-zero (audit L-18 mitigation).
- vAMM `setMinReserves`: not called on the 2026-05-06 snapshot (defaults to 0); current `SeedAndUnpauseH100.s.sol` configures 25% reserve floors (`baseRes / 4`, `quoteRes / 4`).

## Operational reminders (post-audit caveats)

| Caveat | Action required |
|---|---|
| **M-16 / H-1 / M-1 / L-1 / L-4** USD/USDC unit mixing (`SW-04b` / `L-32`), exact cross-book OI caps & zero-OI re-centring | Every market's index **must** be published in its quote token (margin is valued at par less the haircut, so a USD-denominated index under a quote depeg would lock out liquidations through the mark band and accrue phantom funding, and nothing on-chain catches the mismatch). Quote denomination must be chosen when a market is listed, and a live market's index must **NEVER** be re-denominated (re-denominating reprices every open position by the depeg ratio and can liquidate one side). Every market must enforce the global cross-book bound `maxGrossOI + maxNetOI <= 2 * M` where `M = floor(X0 * (r - 1) / (r + 1))` and `r = sqrt((10_000 + imrBps) / (10_000 + liqPenaltyBps))`, configured via `script/SafeOiCaps.sol` as `C = maxNetOI = floor(2 * M / 3)` and `G = maxGrossOI = 2 * C`. On-chain, `ClearingHouseViews.checkOpenInterestCaps` computes `side` directly as the **actually growing side** (`longOIAfter > longOIBefore ? longOIAfter : (shortOIAfter > shortOIBefore ? shortOIAfter : 0)` when `maxNetOI != 0`, else `0`) and requires `_towardIndex` whenever `gross > G` OR `(side > C && 2 * side > G)`, capping non-toward opens at `T = max(floor(G / 2), C)` (`T = C` under default caps) while preserving toward-index arbitrage up to `B = floor((G + C) / 2) <= M` and enforcing `2 * side <= G + C` directly on the growing side (blocking smaller-side growth past `B` on pre-cap legacy markets too, `L-1`), plus short-side `removeMargin` `imrPrice = max(mark, index, entryPriceX18)`. Remaining per-side custody headroom is path-dependent: `R_L = max(0, B - L)` on the long side and `R_S = max(0, B - S)` on the short side — **upper bounds on custody headroom**, NOT unconditional executable trade size (actual opens also obey net cap `C`, toward-index direction once `gross > G` or `(side > C and 2 * side > G)`, no-crossing, and execution constraints). `B - C` (`= floor(C / 2)`) is available initially starting from `(C, C)`, and returning to a centered mark does **not** replenish consumed capacity (`max(0, B - C - abs(n))` held only for a single one-way move from `(C, C)`). **Accepted V1 single-curve vAMM design boundary (`M-1`):** repeated alternating small index moves (e.g., `0.05%` x 26 round trips, `0.1%` x 13 round trips, or `0.5%` x 3 round trips (two index updates each) on default 10% IMR / 2% penalty / `X0 = 1000` parameters) while existing holders remain open can fill both sides to `(B, B)`, preventing new opens (including toward-index arbitrage) until positions close or are liquidated while funding accrues on the mark-index gap (custom `(M, M)` and depeg `(safeNet, safeNet)` profiles also have `T = C = B` with zero extra arb reserve above `T`). The one-side OI bound `B <= M` holds, which keeps custody solvent while open positions retain initial margin (`imrBps`) — note that sustained funding in a saturated market can still erode margins below IMR — and closes/reductions/liquidations remain unconditionally exempt from OI caps. **Saturation monitoring & response runbook (`M-1`):** monitor `L / B` and `S / B` with alerts when either side exceeds `C` and at `90%` of `B`; if a market saturates toward `(B, B)`, reduce `kFunding` / `frMax` via `vAMM.setParams`, optionally enforce the trader allowlist (`setAllowlistEnforced(true)`), or list a replacement market; **NEVER** raise OI caps past `G + C <= 2 * M`. Distinguish the active new-open **mark-tracking band** at `±C` starting from zero net OI with unoccupied gross headroom (on a balanced market at `(C, C)`, only `B - C` of initial per-side headroom remains, not the full `±C` band) from the worst-case **`±M` curve envelope** (reachable via closes/liquidations or custom `(M, M)` caps): for H100's `10,000` base @ 10% IMR / 2% penalty, exact **`125830975128527095610` (`~125.83e18`) net / `251661950257054191220` (`~251.66e18`) gross** (`M = 188746462692790643415` [`~188.75e18`], `B - C ≈ 62.92e18`, zero-OI tracking band **`[-2.47%, +2.56%]`**, `±M` curve envelope `[-3.67%, +3.88%]`); for Sepolia batch markets (`10,000` base @ 10% IMR / 2.5% penalty), exact **`117683719152877317568` (`~117.68e18`) net / `235367438305754635136` (`~235.37e18`) gross** (`M = 176525578729315976352` [`~176.53e18`], `B - C ≈ 58.84e18`, zero-OI tracking band **`[-2.31%, +2.40%]`**, `±M` curve envelope `[-3.44%, +3.63%]`). Discrete vAMM quote-reserve truncation introduces at most `~1e-19` sub-wei relative rounding at the endpoint (absorbed by integer cap truncation / fees). `max(L, S) <= M` is **not** retroactively enforced on pre-existing OI before caps are tightened (`L-1`): reconcile legacy caps immediately after upgrading `ClearingHouseViews`, require strictly **zero open interest** (`totalLongOI == 0 && totalShortOI == 0`) before raising `imrBps` with recalculated caps or loosening caps (and before reducing `x0`), and heed `UpgradeClearingHouse` readiness warnings. Operators who want tighter caps covering funding erosion down to MMR may substitute `mmrBps` for `imrBps` at the cost of a narrower mark-tracking band (note this does **not** leave zero residual gap, as holding fees or an owed penalty share drawn from a sibling's margin can still reduce a profitable position's margin further). **Never call `resetReserves` or lower `imrBps` while old positions are open:** to re-centre when the index leaves the mark-tracking band (or lower `imrBps`), follow the zero-OI runbook (`L-4`): (1) While unpaused, call `setAllowlistEnforced(true)` (blocking non-allowlisted opens across all markets while closes stay possible; additionally restricting `setRiskParams` to `minPositionSize = 0, maxPositionSize = 1` alone still permits 1-wei opens and is not a hard zero-open freeze), require voluntary exits from healthy holders (liquidations alone cannot close healthy positions) while liquidating any underwater positions, and verify exact zero OI (`totalLongOI == 0 && totalShortOI == 0`) — `resetReserves` requires exact zero OI for depth changes (and exact balanced OI for price-only resets) and cannot clear residual dust OI, so if residual dust prevents reaching exact zero OI, list a replacement market instead; (2) `pauseMarket(marketId, true)` to freeze OI at zero; (3) before a large downward `resetReserves` or depth reduction, lower `vAMM` reserve floors (`setMinReserves`) so new reserves stay `>= 2x` floors; (4) call `vAMM.resetReserves` (max price step `max(floor(currentPrice / 10), 1 wei)` per call, 1-hour cooldown; repeat if needed) and/or change `imrBps`; (5) restore reserve floors and normal `minPositionSize` / `maxPositionSize`, and recalculate/update `SafeOiCaps` (`maxNetOI` / `maxGrossOI`); (6) `pauseMarket(marketId, false)` (and restore allowlist setting). During a sustained USDC depeg, tighten to `setOpenInterestCaps(marketId, safeNet, safeNet)` — do **not** set `maxGrossOI = 0` (disables gross cap) and do **not** set `maxNetOI = 0` (re-opens skew-migration drain). Margin is valued at par less the collateral haircut (`_parValueX18`, Issue #7 SW-04b), the same 1:1 quote-token par at which fees, penalties, funding, and PnL settle, so a quote depeg does not mark margin down. |
| **L-10** `isLiquidatable` view & keeper duties | `isLiquidatable` is **not** stale — it replays pending funding, holding fees, and pot/share math directly on-chain (while the quote oracle is down, health views can report a position as liquidatable that could pay, though no liquidation executes during a quote-oracle outage). Keepers should still call `settleFunding(closedMarketId, account)` for any closed market holding a payable claim before `liquidate`, watch for Chainlink phase upgrades, and call permissionless `Oracle.recordPriceResume(symbol)` (and `Oracle.recordSequencerResume()` on L2). |
| **L-25 / I-33 / I-34** instant risk & collateral param activation | Announce `setRiskParams` and `CollateralVault.setCollateralParams` changes ≥ 24h in advance — raising `haircutBps` also takes effect immediately with no warning window and can make accounts liquidatable in the same block (`I-33`). Re-read live on-chain `CollateralConfig` before executing queued `setCollateralParams` updates, as it overwrites all fields except `depositPaused` and `withdrawPaused` (`I-34`). Move admin behind multi-sig + timelock for mainnet. |
| **I-12** predictable nonce | Operators must generate `H100_NONCE` using a CSPRNG. The deployment script requires a nonzero environment-supplied nonce. Never commit `deployments/*.json` containing unrevealed commit nonces before reveal. |
| **I-21 / M-2 / I-17** per-account active market cap | Enforced on-chain at **`12`** active markets per account when **adding a new market** (`ClearingHouseLogic.MAX_ACTIVE_MARKETS = 12`; pre-upgrade accounts that already hold `> 12` active markets keep them until reduced — check accounts before upgrading). Measured local Anvil gas at 12 markets on a **solvent account using a few-round mock Chainlink feed**: `liquidate` 9.02M, `closePosition` 13.68M, `closePosition` with 1 sibling down 16.69M (within 0.5% of Sepolia's 16.78M tx cap; benchmark with a realistic multi-round feed before mainnet). Batch Sepolia seeding scripts (`SeedMoreMarkets`, `CompleteSepoliaMarketsSeed`) require four distinct seed wallets (`SEED_LONG_PK`, `SEED_SHORT_PK`, `SEED_LONG_PK_2`, `SEED_SHORT_PK_2`): fresh seeds use the deterministic 9/10-market partition (`SafeOiCaps.useSecondSeedPair`), existing positions retain their wallet, and capacity preflight rejects planned new opens exceeding 12 active markets per wallet. |
| **I-4 / I-5 / I-6 / I-17 / I-18** Sepolia seed & batch script caveats | Sepolia seed scripts default to **100 units per side** (consuming ~79%–85% of the gross cap when paired, or all remaining room beside existing OI). Phase A batch scripts (`CompleteSepoliaMarkets`, `DeployB200ProviderMarkets`) commit fixed launch prices as the oracle owner (including for shared assets that original markets may still read), and the subsequent owner reveal in Phase B (`CompleteSepoliaMarketsSeed`, `SeedB200ProviderMarkets`) publishes them via `updatePrices` — bypassing publisher step limits and shifting the anchor (`ownerAnchorPrices`) on reruns — while Phase B reveal-and-seed runs (`CompleteSepoliaMarketsSeed`, `SeedB200ProviderMarkets`), as well as `SeedMoreMarkets` and `SeedAndUnpauseH100`, revert on reruns if any listed market lacks cap headroom for its missing leg or (on applicable reveal runs) has diverged from its launch price without a matching pending commitment (aborting the entire batch for batch scripts). Additionally, `shouldReveal` treats expired commitments as revealable, causing Phase B to revert for the entire batch while Phase A pauses persist and new markets stay unlisted; `DeployMoreMarkets` is single-run (cannot be run twice); in Phase B seeding (`SeedMoreMarkets`, `CompleteSepoliaMarketsSeed`, `SeedB200ProviderMarkets`), any already-listed market missing risk parameters (`liveMmr == 0`) aborts the entire batch; always pass a non-zero `NONCE_BASE` and/or secret `SEED_WALLET_SALT` to `SeedSepoliaMarketFreshByIndex` (a zero `NONCE_BASE` without `SEED_WALLET_SALT` yields predictable wallet keys); and `DeploySepoliaH100` / `DeployMoreMarkets` write deployment JSON during simulation too (back up existing deployment JSON before dry runs; `DeploySepoliaH100` JSON omits views and liquidation module addresses). If `SeedAndUnpauseH100` aborts after step 0 (enabling the trader allowlist), the allowlist remains enforced across all markets and requires a manual `ClearingHouse.setAllowlistEnforced(false)` call once ready. Set `DEADLINE_SECONDS` above the 5-minute default when broadcasting large batches. |

## Reproducing this deployment

Scripts:

- `script/DeploySepoliaH100.s.sol` — Phases 1–4 (tokens, oracles, core, vAMM proxy, commit).
- `script/SeedAndUnpauseH100.s.sol` — Phase 5 (reveal + `addMarket` [starts unpaused] + `setRiskParams` + seed long/short).

Required env vars (sign deployer broadcasts with `--account <keystore>` / `--ledger` rather than storing a raw deployer private key in `.env`; Phase 5 still reads the two non-privileged seed-wallet keys `SEED_LONG_PK` and `SEED_SHORT_PK`, and **both seed wallets must hold Sepolia ETH** to pay gas for their own transactions; multi-market batch seeding scripts `SeedMoreMarkets` / `CompleteSepoliaMarketsSeed` additionally require `SEED_LONG_PK_2` and `SEED_SHORT_PK_2`, all 4 distinct and funded with Sepolia ETH — fresh seeds use the deterministic 9/10-market partition (`SafeOiCaps.useSecondSeedPair`), existing positions retain their wallet, and capacity preflight rejects planned new opens exceeding 12 active markets per wallet):

```
SEPOLIA_RPC_URL=<provider RPC>
ETHERSCAN_API_KEY=<for verification>
DEPLOYER_KEYSTORE=<foundry keystore name for --account>
DEPLOYER_ADDR=<deployer signer address for --sender>
TREASURY_ADDR=<fee treasury>
SEED_LONG_ADDR=<seed long address>
SEED_SHORT_ADDR=<seed short address>
SEED_LONG_PK=<non-privileged seed long private key, Phase 5 only>
SEED_SHORT_PK=<non-privileged seed short private key, Phase 5 only>
H100_NONCE=<one-time openssl rand -hex 32, prefixed 0x; never reuse for later commits>
LIQUIDATOR_ADDR=<whitelisted keeper address, must differ from deployer/owner>
```

Run:

```bash
forge script script/DeploySepoliaH100.s.sol \
  --rpc-url $SEPOLIA_RPC_URL --account $DEPLOYER_KEYSTORE --sender $DEPLOYER_ADDR --broadcast --slow

# wait >= 1 block (Sepolia: ~12-15 s) for CuOracle minCommitRevealDelay,
# and run Phase 5 at the latest within maxCommitAge (1 hour) of the Phase 4 commitment (else the commit expires)

# Whitelist a liquidator keeper and verify whitelistedLiquidatorCount() > 0 before public Phase 5
# (or pass KEEP_ALLOWLIST_ENFORCED=true to seed privately, then whitelist a keeper before opening trading)
CH=$(jq -r '.clearingHouse' deployments/sepolia.json)
cast send --rpc-url $SEPOLIA_RPC_URL --account $DEPLOYER_KEYSTORE \
  $CH "setWhitelistedLiquidator(address,bool)" $LIQUIDATOR_ADDR true
cast call --rpc-url $SEPOLIA_RPC_URL $CH "whitelistedLiquidatorCount()(uint256)"  # must be >= 1

# Phase 5 reveals the initial commit using the SAME one-time H100_NONCE from Phase 4
# (must land within maxCommitAge = 1 hour of Phase 4 commit; both seed wallets need Sepolia ETH for gas;
# for any later oracle refresh cycle, always generate a fresh nonce / NONCE_BASE)
forge script script/SeedAndUnpauseH100.s.sol \
  --rpc-url $SEPOLIA_RPC_URL --account $DEPLOYER_KEYSTORE --sender $DEPLOYER_ADDR --broadcast --slow
```

## Smoke trade for any user (HEAD ClearingHouse ABI)

> Note: On the historical 2026-05-06 deployment recorded above (historical reference revision `9e6477430c98`; exact original deployment revision unverified), `openPosition` took 4 arguments (no `deadline`) and allowed `addMargin` before opening. Against a fresh deployment of current `HEAD` (reading addresses from `deployments/sepolia.json`), `openPosition` requires a `deadline` (5 arguments) and `addMargin` requires an already-open position (`openPosition` first, optional `addMargin` after). If Phase 5 was run with `KEEP_ALLOWLIST_ENFORCED=true`, the smoke trade works **only for allowlisted wallets** until `setAllowlistEnforced(false)` is called:

```bash
USDC=$(jq -r '.usdc' deployments/sepolia.json)
VAULT=$(jq -r '.vault' deployments/sepolia.json)
CH=$(jq -r '.clearingHouse' deployments/sepolia.json)
H100_PERP=0x2bc0c3f3ef82289c7da8a9335c83ea4f2b5b8bd62b67c4f4e0dba00b304c2937

cast send --rpc-url $SEPOLIA_RPC_URL --account $YOUR_KEYSTORE \
  $USDC "mint(address,uint256)" $YOUR_ADDR 1000000000   # 1000 USDC

cast send --rpc-url $SEPOLIA_RPC_URL --account $YOUR_KEYSTORE \
  $USDC "approve(address,uint256)" $VAULT 1000000000

cast send --rpc-url $SEPOLIA_RPC_URL --account $YOUR_KEYSTORE \
  $CH "deposit(address,uint256)" $USDC 1000000000

cast send --rpc-url $SEPOLIA_RPC_URL --account $YOUR_KEYSTORE \
  $CH "openPosition(bytes32,bool,uint128,uint256,uint256)" \
  $H100_PERP true 10000000000000000000 50000000000000000000 $(($(date +%s) + 300))   # 10 H100-hr long, max $50 spend, 5m deadline

# Optional: add extra margin once position is open
cast send --rpc-url $SEPOLIA_RPC_URL --account $YOUR_KEYSTORE \
  $CH "addMargin(bytes32,uint256)" $H100_PERP 100000000000000000000   # $100 in WAD
```
