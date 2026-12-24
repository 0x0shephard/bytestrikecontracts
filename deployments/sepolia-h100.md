# ByteStrike Sepolia Deployment — H100-PERP

Live on **Sepolia** (chain id `11155111`), market **H100-PERP**, mark = index = **$4.22**, IMR **10%**, MMR **5%**, liquidation penalty **2%** (cap $10,000).

Deployed: 2026-05-06 (UTC) via `script/DeploySepoliaH100.s.sol` and `script/SeedAndUnpauseH100.s.sol` against fix commit `9e6477430c98...`.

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

| Market parameter | Value |
|---|---|
| `marketId` | `keccak256("H100-PERP")` = `0x2bc0c3f3ef82289c7da8a9335c83ea4f2b5b8bd62b67c4f4e0dba00b304c2937` |
| Initial mark / index price | `$4.22` (`4_220_000_000_000_000_000`) |
| Initial base reserve (virtual) | `10_000` H100-hr |
| Initial quote reserve (virtual) | `42_200` USDC |
| Trade fee | `10` bps (0.10%) |
| Funding clamp | `100` bps/hour |
| Funding k | `1e18` |
| **IMR** | **`1000` bps (10%)** |
| **MMR** | **`500` bps (5%)** |
| Liquidation penalty | `200` bps (2%) |
| Penalty cap | `$10,000` |

## Oracle stack

| Contract | Address | Notes |
|---|---|---|
| Oracle (Chainlink, collateral valuation) | [`0x27F4970bd037c09440823755657c5fcF107532ae`](https://sepolia.etherscan.io/address/0x27F4970bd037c09440823755657c5fcF107532ae) | USDC/USD via `0xA2F78ab2355fe2f984D808B5CeE7FD0A93D5270E`, stale period 24h |
| **CuOracle** (commit-reveal H100 index) | [`0x97f557594bA32e51c0eA215B1886111F24E957af`](https://sepolia.etherscan.io/address/0x97f557594bA32e51c0eA215B1886111F24E957af) | Owner = deployer; H100 asset registered |
| CuOracleAdapter (IOracle wrapper) | [`0xbb296DB60A9BE18CB12ec05e098f8DcfEe4049AD`](https://sepolia.etherscan.io/address/0xbb296DB60A9BE18CB12ec05e098f8DcfEe4049AD) | `assetId = keccak256("H100")`, `maxAge = 1h` |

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

## Parameters configured

- USDC collateral registered: 1% haircut, 5% liq incentive, 10M global cap, 1M per-account cap.
- Oracle stale period: 24h (Sepolia testnet feed cadence).
- vAMM funding parameters: non-zero (audit L-18 mitigation).
- vAMM `setMinReserves` not called — defaults to zero, no reserve floor on testnet.

## Operational reminders (post-audit caveats)

| Caveat | Action required |
|---|---|
| **M-16 / H-1 / M-1 / L-1** USD/USDC unit mixing (`SW-04b` / `L-32`), exact `sqrt` net-OI cap & re-centring | Quote denomination must be chosen when a market is listed, and a live market's index must **NEVER** be re-denominated (re-denominating reprices every open position by the depeg ratio and can liquidate one side). Every market must enforce `maxNetOI <= floor(X0 * (sqrt((10_000 + imrBps) / (10_000 + liqPenaltyBps)) - 1))` paired with `maxGrossOI = 4 * maxNetOI` (`script/SafeOiCaps.sol`; **`384.755` base net / `1,539.020` gross** for H100's 10,000 base @ 10% IMR / 2% penalty, giving a mark-tracking band of **`[-7.27%, +8.16%]`** of zero-net price). This eliminates single-transaction / flash-loan fractional hand-over profit across all hand-over shares `f in (0, 1]` while positions remain at IMR (operators who also want zero residual gap after multi-hour funding erosion down to MMR may substitute `mmrBps` for `imrBps` at the cost of a narrower mark-tracking band). Recalculate and update `SafeOiCaps` whenever pool depth (`resetReserves`) or risk parameters (`imrBps`/`liqPenaltyBps`) change. During a sustained USDC depeg, tighten to `setOpenInterestCaps(marketId, safeNet, safeNet)` — do **not** set `maxGrossOI = 0` (disables gross cap), do **not** set `maxNetOI = 0` (re-opens skew-migration drain), and do **not** try to re-centre via offsetting opens under `(safeNet, safeNet)` (they exceed the gross cap and move the mark the wrong way). To re-centre when the index leaves the mark-tracking band, follow the 5-step runbook: (1) While unpaused, liquidate all liquidatable positions and let traders close or equalize OI (temporarily raising `maxGrossOI` if needed) until `totalLongOI == totalShortOI` (both zero for a depth change); (2) `pauseMarket(marketId, true)` to freeze OI (and verify balance again); (3) call `vAMM.resetReserves` (max price step `max(floor(currentPrice / 10), 1 wei)` per call, 1-hour cooldown; repeat if needed); (4) recalculate and update `SafeOiCaps` (`maxNetOI` / `maxGrossOI`); (5) `pauseMarket(marketId, false)`. Margin valuation keeps the par-capped USD discount policy (`_parValueX18`, Issue #7 SW-04b acknowledged), while fees, penalties, funding, and PnL all settle at 1:1 quote-token par. |
| **L-10** stale `isLiquidatable` view | Liquidator bot must use `eth_call` simulation: settleFunding → isLiquidatable → liquidate. Keepers should also watch for Chainlink phase upgrades and call permissionless `Oracle.recordPriceResume(symbol)` (and `Oracle.recordSequencerResume()` on L2). |
| **L-25 / I-33 / I-34** instant risk & collateral param activation | Announce `setRiskParams` and `CollateralVault.setCollateralParams` changes ≥ 24h in advance — raising `haircutBps` also takes effect immediately with no warning window and can make accounts liquidatable in the same block (`I-33`). Re-read live on-chain `CollateralConfig` before executing queued `setCollateralParams` updates, as it overwrites all fields except `depositPaused` and `withdrawPaused` (`I-34`). Move admin behind multi-sig + timelock for mainnet. |
| **I-12** predictable nonce | Operators must generate `H100_NONCE` using a CSPRNG. The deployment script requires a nonzero environment-supplied nonce. Never commit `deployments/*.json` containing unrevealed commit nonces before reveal. |
| **I-21 / M-2** per-account active market cap | Enforced on-chain at **`12`** active markets per account (`ClearingHouseLogic.MAX_ACTIVE_MARKETS = 12`; measured local Anvil production-oracle tx gas at 12 markets: `liquidate` 9.02M, `closePosition` 13.68M, `closePosition` with 1 sibling down 16.69M — >15M headroom below Arbitrum One's 32M tx gas limit). Batch Sepolia seeding scripts (`SeedMoreMarkets`, `CompleteSepoliaMarketsSeed`) require four distinct seed wallets (`SEED_LONG_PK`, `SEED_SHORT_PK`, `SEED_LONG_PK_2`, `SEED_SHORT_PK_2`): fresh seeds use the deterministic 9/10-market partition (`SafeOiCaps.useSecondSeedPair`), existing positions retain their wallet, and capacity preflight rejects planned new opens exceeding 12 active markets per wallet. |

## Reproducing this deployment

Scripts:

- `script/DeploySepoliaH100.s.sol` — Phases 1–4 (tokens, oracles, core, vAMM proxy, commit).
- `script/SeedAndUnpauseH100.s.sol` — Phase 5 (reveal + `addMarket` [starts unpaused] + `setRiskParams` + seed long/short).

Required env vars (sign deployer broadcasts with `--account <keystore>` / `--ledger` rather than storing a raw deployer private key in `.env`; Phase 5 still reads the two non-privileged seed-wallet keys `SEED_LONG_PK` and `SEED_SHORT_PK`; multi-market batch seeding scripts `SeedMoreMarkets` / `CompleteSepoliaMarketsSeed` additionally require `SEED_LONG_PK_2` and `SEED_SHORT_PK_2`, all 4 distinct — fresh seeds use the deterministic 9/10-market partition (`SafeOiCaps.useSecondSeedPair`), existing positions retain their wallet, and capacity preflight rejects planned new opens exceeding 12 active markets per wallet):

```
SEPOLIA_RPC_URL=<provider RPC>
ETHERSCAN_API_KEY=<for verification>
DEPLOYER_KEYSTORE=<foundry keystore name for --account>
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
  --rpc-url $SEPOLIA_RPC_URL --account $DEPLOYER_KEYSTORE --broadcast --slow

# wait ≥ 1 block (Sepolia: ~12-15 s) for CuOracle minCommitRevealDelay

# Whitelist a liquidator keeper and verify whitelistedLiquidatorCount() > 0 before public Phase 5
# (or pass KEEP_ALLOWLIST_ENFORCED=true to seed privately, then whitelist a keeper before opening trading)
CH=$(jq -r '.clearingHouse' deployments/sepolia.json)
cast send --rpc-url $SEPOLIA_RPC_URL --account $DEPLOYER_KEYSTORE \
  $CH "setWhitelistedLiquidator(address,bool)" $LIQUIDATOR_ADDR true
cast call --rpc-url $SEPOLIA_RPC_URL $CH "whitelistedLiquidatorCount()(uint256)"  # must be >= 1

# Phase 5 reveals the initial commit using the SAME one-time H100_NONCE from Phase 4
# (for any later oracle refresh cycle, always generate a fresh nonce / NONCE_BASE)
forge script script/SeedAndUnpauseH100.s.sol \
  --rpc-url $SEPOLIA_RPC_URL --account $DEPLOYER_KEYSTORE --broadcast --slow
```

## Smoke trade for any user (HEAD ClearingHouse ABI)

> Note: On the historical deployment recorded above (commit `9e6477430c98`), `openPosition` took 4 arguments (no `deadline`) and allowed `addMargin` before opening. Against a fresh deployment of current `HEAD` (reading addresses from `deployments/sepolia.json`), `openPosition` requires a `deadline` (5 arguments) and `addMargin` requires an already-open position (`openPosition` first, optional `addMargin` after):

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
