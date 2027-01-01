# audit-2026-11-bytestrike-part-2

## Getting Started
Clone the repository:

```bash
git clone --recurse-submodules [repository-url]
```
The source code for all audit target repositories has been merged into this repository using git subtree, ensuring that all code and history is preserved even if the original repositories are moved or deleted.

## Findings
Each finding is a GitHub issue with a `Severity:` label, one `Cyfrin:` label and, once the protocol team has responded, one `Protocol:` label. Adding a `Cyfrin:` or `Protocol:` label automatically removes the previous one.

- `Cyfrin:` labels are set by Cyfrin: `Draft` → `Peer Reviewed` → `Resolved` / `Partially Resolved` / `Acknowledged`
- `Protocol:` labels are set by the protocol team: `Will Fix`, `Proposed Fix`, `Acknowledged`, `Proposed Invalid`. `Needs Response` is added automatically to peer-reviewed findings without a response, and replaced by the response

- [Findings to review](https://github.com/Cyfrin/audit-2026-11-bytestrike-part-2/issues?q=is%3Aissue+is%3Aopen+label%3A%22Protocol%3A+Needs+Response%22+sort%3Acreated-asc) - peer-reviewed findings awaiting a protocol team response
- [All peer-reviewed findings](https://github.com/Cyfrin/audit-2026-11-bytestrike-part-2/issues?q=is%3Aissue+is%3Aopen+-label%3A%22Cyfrin%3A+Draft%22+sort%3Acreated-asc) - every finding except drafts
- [Fixes awaiting verification](https://github.com/Cyfrin/audit-2026-11-bytestrike-part-2/issues?q=is%3Aissue+is%3Aopen+label%3A%22Cyfrin%3A+Peer+Reviewed%22+label%3A%22Protocol%3A+Proposed+Fix%22+sort%3Acreated-asc) - proposed fixes Cyfrin hasn't verified yet
- [Disputed findings](https://github.com/Cyfrin/audit-2026-11-bytestrike-part-2/issues?q=is%3Aissue+is%3Aopen+label%3A%22Cyfrin%3A+Peer+Reviewed%22+label%3A%22Protocol%3A+Proposed+Invalid%22+sort%3Acreated-asc) - findings the protocol team proposed as invalid
- [Drafts awaiting peer review](https://github.com/Cyfrin/audit-2026-11-bytestrike-part-2/issues?q=is%3Aissue+is%3Aopen+label%3A%22Cyfrin%3A+Draft%22+sort%3Acreated-asc) - unreviewed findings, which may turn out to be invalid

---

# ByteStrike Protocol - Audit Documentation

A perpetual futures DEX for trading GPU compute pricing. Traders can hedge or speculate on hourly rental rates for GPUs (H100, H200) across cloud providers.

## Table of Contents
1. [Architecture Overview](#architecture-overview)
2. [Contract Descriptions](#contract-descriptions)
3. [Core Mechanisms](#core-mechanisms)
4. [User Flows](#user-flows)
5. [Risk Parameters](#risk-parameters)
6. [Oracle System](#oracle-system)
7. [Fee Structure](#fee-structure)
8. [Security Considerations](#security-considerations)
9. [Key Invariants](#key-invariants)
10. [Known Limitations](#known-limitations)
11. [Build and Test](#build-and-test)

---

## Architecture Overview

```
                    +------------------+
                    |   ClearingHouse  |  <-- Main entry point for all trading
                    |    (Proxy)       |
                    +--------+---------+
                             |
         +-------------------+-------------------+
         |                   |                   |
+--------v--------+  +-------v-------+  +-------v-------+
| CollateralVault |  | MarketRegistry|  |     vAMM      |
|  (deposits)     |  |  (markets)    |  | (price/swap)  |
+-----------------+  +---------------+  +-------+-------+
                                                |
                     +----------------+---------+
                     |                |
              +------v------+  +------v------+
              |  FeeRouter  |  | InsuranceFund|
              | (fee split) |  | (shortfalls) |
              +-------------+  +-------------+
```

### Contract Deployment Pattern
- **ClearingHouse**: UUPS Upgradeable Proxy
- **vAMM**: UUPS Upgradeable Proxy (one per market)
- **All others**: Non-upgradeable

---

## Contract Descriptions

### ClearingHouse.sol
**Location**: `src/ClearingHouse.sol`

**Purpose**: Central orchestrator for all trading operations.

**Responsibilities**:
- Deposit/withdraw collateral routing
- Position opening/closing
- Margin management (add/remove)
- Liquidation execution
- Funding rate settlement
- Risk parameter enforcement

**Key State**:
```solidity
mapping(address user => mapping(bytes32 marketId => PositionView)) internal positions; // read with getPosition(user, marketId)
mapping(bytes32 marketId => MarketRiskParams) public marketRiskParams;
mapping(address user => bytes32[] marketIds) private _userActiveMarkets;
mapping(address user => mapping(bytes32 marketId => bool)) private _isMarketActive;
```

**Position Structure**:
```solidity
struct PositionView {                // IClearingHouse.PositionView (abridged)
    int256 size;                      // Positive = long, negative = short
    uint256 margin;                   // Collateral backing this position
    uint256 entryPriceX18;            // Weighted average entry price (18 decimals)
    uint256 lastFundingPayIndex;      // Pay index of the position's side at last settlement
    uint256 lastFundingReceiveIndex;  // Receive index of the position's side at last settlement
    int256 realizedPnL;               // Accumulated realized profit/loss
    uint256 fundingDebt;              // Funding the account could not pay yet (see "Funding debt")
    // ... plus lastFundingSurplusIndex, fundingDebtSurplus, lastHoldingFeeIndexX18,
    //     liquidationPenaltyCharged, deprecatedLiquidationPenaltyOwed, liquidationSizeRef,
    //     fundingRoundCreditX18, holdingFeeRoundCreditX18 (see IClearingHouse.PositionView)
}
```

**Risk Parameters Structure**:
```solidity
struct MarketRiskParams {
    uint256 imrBps;                  // Initial Margin Requirement in basis points
    uint256 mmrBps;                  // Maintenance Margin Requirement in basis points
    uint256 liquidationPenaltyBps;   // Penalty charged on liquidation
    uint256 penaltyCap;              // Maximum penalty amount
    uint256 maxPositionSize;         // Maximum position per user (0 = unlimited)
    uint256 minPositionSize;         // Minimum position size
}
```

**Access Control**:
- `owner` (two-step, `HandoverOwnableUpgradeable`; `renounceOwnership` is disabled): Can set risk
  parameters, open-interest caps, liquidation price bands and holding fees, whitelist liquidators
  (`setWhitelistedLiquidator`), set the allowlist manager and enforcement, reroute pending fees
  (`reroutePendingFees`), and upgrade the proxy. These levers, the upgrade included, are frozen while
  an ownership transfer is pending. Markets are paused through `MarketRegistry`, not the ClearingHouse
- `allowlistManager`, or the owner while its levers are live (its path is frozen while an ownership
  transfer is pending; the allowlist manager's is not): `setAllowedTraders`
- Whitelisted liquidators (`whitelistedLiquidators`, set by the owner): Can call `liquidate`
- Anyone: Can deposit, trade, withdraw. While the allowlist is enforced (`allowlistEnforced`),
  opening a position needs an allowlisted wallet, and `deposit` refuses a wallet that is neither
  allowlisted nor holding an open position in a market quoted in that token (so a holder removed
  from the allowlist can still deposit only the quote token of an open position to top up)

---

### CollateralVault.sol
**Location**: `src/CollateralVault.sol`

**Purpose**: Custody and accounting of user collateral.

**Responsibilities**:
- Hold deposited tokens
- Track per-user, per-token balances
- Apply configured haircuts to collateral (e.g., `DeployConfig` and `DeploySepoliaH100` configure a 1% [`100 bps`] haircut for USDC)
- Provide collateral value in USD

**Key State**:
```solidity
mapping(address user => mapping(address token => uint256 shares)) internal _shares; // balances are shares of totalBalances
mapping(address token => CollateralConfig) internal collateralConfigs; // read externally via getConfig(token)
address public clearinghouse;  // Only caller of deposits, withdrawals, seize, settlePnL and socializeLoss (set once; anyone may call permissionless burnDust to sync/clear zero-balance dust shares)
address public oracle;         // For collateral price lookup
```

**Collateral Configuration**:
```solidity
struct CollateralConfig {
    address token;
    uint256 baseUnit;        // Token decimals (1e6 for USDC, 1e18 for ETH)
    uint16 haircutBps;       // Collateral valuation discount in bps (not always 0 for stables; DeployConfig & DeploySepoliaH100 set 100 bps = 1% for USDC)
    uint16 liqIncentiveBps;  // Stored and range-checked only; no liquidation path reads it
    uint256 cap;             // Max total deposits (credited liability, totalBalances; tokens sent outside deposit do not count)
    uint256 accountCap;      // Max per-account deposits
    bool enabled;
    bool depositPaused;      // setPause on a registered token; a wipe-out (socializeLoss) also sets it
    bool withdrawPaused;     // Only setPause changes it on a registered token
    string oracleSymbol;     // For price lookup
}
```

> **Configuration updates (`setCollateralParams`):** `setCollateralParams` overwrites every field in `CollateralConfig` except `depositPaused` and `withdrawPaused` (which only `setPause` changes on an already-registered token; a wipe-out also sets `depositPaused`). Always re-read the live on-chain config via `getConfig(token)` before executing queued parameter updates so stale values are not restored. Raising `haircutBps` takes effect immediately with no warning window and can make accounts liquidatable in the same block.

**Fee-on-Transfer Support**: deposits credit the vault's balance increase (reverting `"CV: dust deposit"` if sub-RAY share rounding mints zero balance); `withdrawFor` reports what the
destination received and debits any extra amount the token took from the vault (a sender-side surcharge)
from the withdrawing account. Protocol-level transfers (`withdrawWithin`, `InsuranceFund.payout`,
`FeeRouter`) support only plain ERC20s or monotone sender-surcharge tokens reporting shortages via
OpenZeppelin 5 `ERC20InsufficientBalance` (see "Supported quote tokens"; transit-burning fee sweeps
require `activeOwner`):
```solidity
function withdrawFor(...) external returns (uint256 received) {
    // Strict CEI: debit `amount` from user's pre-transfer shares before external transfer, then
    // update cumulatively from original shares in one pass if a sender-side surcharge increases loss.
    _writeDebit(user, token, sh0, amount, idx);
    uint256 balanceBefore = IERC20(token).balanceOf(to);
    uint256 vaultBefore = IERC20(token).balanceOf(address(this));
    IERC20(token).safeTransfer(to, amount);
    received = IERC20(token).balanceOf(to) - balanceBefore;
    // vault lost more than `amount`: the account pays the surcharge too in one pass (reverts if it cannot)
}
```

---

### MarketRegistry.sol
**Location**: `src/MarketRegistry.sol`

**Purpose**: Registry of all perpetual markets and their configurations.

**Key State**:
```solidity
struct Market {
    address vamm;
    uint16 feeBps;
    bool paused;
    address oracle;
    address feeRouter;
    address insuranceFund;
    address baseAsset;
    address quoteToken;
    uint256 baseUnit;
}
mapping(bytes32 => Market) public markets;
bytes32[] public marketIds;   // every registered id, in registration order (marketCount())
```

**Access Control** (`AccessControlDefaultAdminRules` + `AccessControlEnumerable`):
- `addMarket`, `setOracle`, unpausing: `MARKET_ADMIN_ROLE` or `DEFAULT_ADMIN_ROLE`
- `setMarketParams`: `PARAM_ADMIN_ROLE` for `feeBps` updates; changing `feeRouter` or `insuranceFund` requires `DEFAULT_ADMIN_ROLE`. Because `setMarketParams` sets `feeBps`, `feeRouter`, and `insuranceFund` together in one call, operators queuing a `feeRouter` or `insuranceFund` update must read the live on-chain `feeBps` first so a stale trade fee is not restored (`I-10`)
- pausing: `PAUSE_GUARDIAN_ROLE` or `DEFAULT_ADMIN_ROLE`
- `setClearingHouse` (once) and role administration: `DEFAULT_ADMIN_ROLE` (single holder, delayed two-step transfer)

---

### vAMM.sol
**Location**: `src/vAMM.sol`

**Purpose**: Virtual AMM providing price discovery and trade execution.

**AMM Model**: Constant product (x * y = k) similar to Uniswap V2.

**Key State**:
```solidity
uint256 private reserveBase;    // Virtual base tokens (GPU hours), read with getReserves()
uint256 private reserveQuote;   // Virtual quote tokens (USD)

// Funding: separate pay and receive indices per side, plus a surplus index per side
uint256 private _cumulativeLongPayPerUnitX18;      // cumulativeLongPayPerUnitX18()
uint256 private _cumulativeLongReceivePerUnitX18;  // cumulativeLongReceivePerUnitX18()
uint256 private _cumulativeShortPayPerUnitX18;     // cumulativeShortPayPerUnitX18()
uint256 private _cumulativeShortReceivePerUnitX18; // cumulativeShortReceivePerUnitX18()
uint256 private _cumulativeLongSurplusPerUnitX18;  // payers' excess over receivers' credit
uint256 private _cumulativeShortSurplusPerUnitX18;
uint64 public lastFundingTimestamp;                // Last funding accrual

// Parameters
uint16 public feeBps;             // Swap fee, fixed at 0 (the trading fee is the market fee)
uint256 public frMaxBpsPerHour;   // Max funding rate per hour
uint256 public kFundingX18;       // Funding rate sensitivity
```

**Price Calculation**:
```solidity
markPrice = quoteReserve * 1e18 / baseReserve
```

**Swap Execution (Long/Buy Base)**:
```solidity
// For buying `baseOut` units of base:
quoteIn = (baseOut * quoteReserve) / (baseReserve - baseOut)
// vAMM feeBps is fixed at 0, so swaps stay on the x*y=k curve

// Reserve updates:
baseReserve -= baseOut
quoteReserve += quoteIn
```

**Swap Execution (Short/Sell Base)**:
```solidity
// For selling `baseIn` units of base:
quoteOut = (baseIn * quoteReserve) / (baseReserve + baseIn)
// vAMM feeBps is fixed at 0, so swaps stay on the x*y=k curve

// Reserve updates:
baseReserve += baseIn
quoteReserve -= quoteOut
```

**Funding Rate Mechanism** (`vAMM._fundingRateX18`, `_bookFunding`): see "Funding Rate" below. On funding flushes and paused-to-unpaused transitions (`pauseSwaps(false)`), `vAMM` reads its index oracle through a bounded zero-allocation low-level `_indexPrice()` probe (preserving `_cachedIndexPriceX18` if the oracle reverts or returns fewer than 32 bytes, while still reverting via `_probeGas` if the caller starves gas). On oracle swaps (`setOracle`), `vAMM` first flushes funding while unpaused using the old oracle (via `_indexPrice()`), then directly reads the new oracle via `IOracle(newOracle).getPrice()` and requires a nonzero price before replacing `oracle` and `_cachedIndexPriceX18`.

---

### FeeRouter.sol
**Location**: `src/FeeRouter.sol`

**Purpose**: Routes trading fees between insurance fund and treasury.

**Key State**:
```solidity
address public immutable quoteToken;
address public insuranceFund;
address public treasuryAdmin;   // may withdraw the treasury share (as may the owner while its levers are live)
address public clearinghouse;   // the only caller of onTradeFee / onLiquidationPenalty
uint16 public tradeToFundBps;    // % of trade fees to insurance (e.g., 5000 = 50%)
uint16 public liqToFundBps;      // % of liquidation penalties to insurance
uint256 public tradeFundOwed;    // deferred trade-fee share owed to insuranceFund (budget-exhausted routes)
uint256 public liqFundOwed;      // deferred liquidation-penalty share owed to insuranceFund
uint256 public tradePool;        // gross deferred trade-fee pool (owed + paired deferred treasury budget)
uint256 public liqPool;          // gross deferred liq-penalty pool (owed + paired deferred treasury budget)
```

**Fee Distribution Flow**:
1. ClearingHouse collects fee from trader
2. ClearingHouse transfers fee to FeeRouter
3. FeeRouter splits: `tradeToFundBps` to InsuranceFund, remainder to Treasury. Splits apply when fees are routed (not when booked in ClearingHouse); to apply old splits to already-booked fees before calling `setSplits`, call `ClearingHouse.sweepFees` first in the same transaction.
4. Deferred fund shares & gross pools: on sender-surcharge quote tokens where a route's budget cannot pay the full `target` (this route's fund share plus prior owed debt, `shortfall = target - toFund`) — or where a deferred-pool catch-up transfer (`sendCatchUp`) is judged uneconomic (`UneconomicCatchUp`, because the net surcharge drawn from the reserved pool, `surcharge - actualAmount`, strictly exceeds `toFund` delivered to the insurance fund, in which case raw top-ups alone do not resolve the deferral; larger or accumulated smaller receipts can resolve an uneconomic catch-up once `toFund >= max(surcharge - actualAmount, 0)`, and separately, the active owner can use `settleOwed()` whenever the router can deliver `totalOwed()` in full, including transfer costs) — deferred debt is set to `min(shortfall, remaining)` (tracked in `tradeFundOwed` / `liqFundOwed`), where `remaining` is the unspent portion of the route's budget (`budget - loss`); any excess shortfall beyond `remaining` (when the remaining budget cannot cover it, with no minimum-delivery threshold) is written off and emits `FundShareWrittenOff`. The unspent balance (both the owed fund share and its paired treasury catch-up budget) is reserved in `tradePool` / `liqPool`. `withdrawTreasury` by `treasuryAdmin` alone reverts with `"FR: owed to fund"` if withdrawing would drop the router's balance below `tradePool + liqPool`; the active owner may withdraw down to `totalOwed()`, deterministically trimming `tradePool` then `liqPool` and emitting `DeferredTreasuryReleased(released)` where `released = (tradePool + liqPool) - postBal` (inclusive of any transfer surcharge absorbed from the pool). `setInsuranceFund` reverts with `"FR: owed to fund"` while `totalOwed() > 0`, and zeroing a split in `setSplits` checks that ledger's own owed balance (`tradeFundOwed == 0` when zeroing `tradeToFundBps`, `liqFundOwed == 0` when zeroing `liqToFundBps`). The active owner can clear all deferred debt atomically with `settleOwed()` (top up the router first if treasury funds were already withdrawn and cannot cover the sender surcharge); it emits `FundOwedSettled(sent, loss)` (covering the fund payment and its transfer surcharge) and, if any pooled surplus remains, emits `DeferredTreasuryReleased(released)` where `released = max(pooled - loss, 0)` (net of / excluding the fund payment and its transfer surcharge).
5. Dust: a fee the token delivers to the router as nothing (a fee taken from the recipient) skips
   the router hook, and a fund share the token would deliver to the fund as nothing stays with the
   treasury (emitting `FundShareWrittenOff`), so neither reverts a push or a `sweepFees` of the
   router's other ledger — except that (a) an eager push with any transit burn is rejected and the
   fee stays booked (`pushFeeEager` / `_pushOrBook`); (b) an ordinary `sweepFees` with any
   vault-to-router transit burn reverts the entire sweep with `SweepBurnsRevenue()` unless called by
   `activeOwner()` (no one during a handover); and (c) the post-socialization `(1, 1)` dust branch
   requires a clean 2-unit vault-to-router delivery (`rec == 2 && deb == 2`, zero balance left) and
   reverts both ledgers if either callback reverts (a fund share delivered as nothing inside the
   callback is still written off without reverting).

**Fee-on-Transfer Support**: the hooks take no per-call balance delta; they split `min(amount, actualBalance - tradePool - liqPool)` (at most the router's unreserved
token balance, so when a transfer delivered less than `amount`, any already-held unreserved treasury balance can still cover up to `amount`; see "Supported quote tokens" for sender-surcharge limits):
```solidity
function onTradeFee(uint256 amount) external onlyCH {
    uint256 actualBalance = IERC20(quoteToken).balanceOf(address(this));
    uint256 unreserved = actualBalance > tradePool + liqPool ? actualBalance - tradePool - liqPool : 0;
    uint256 actualAmount = unreserved < amount ? unreserved : amount;
    // Split actualAmount, reserving deferred fund share + paired treasury budget in tradePool/liqPool
}
```

---

### InsuranceFund.sol
**Location**: `src/InsuranceFund.sol`

**Purpose**: First loss tier for liquidation shortfalls of its markets.

**Key State**:
```solidity
function quoteToken() external view returns (address);
function clearinghouse() external view returns (address);   // fixed at construction, authorized for payouts
function isRouter(address router) external view returns (bool);
function isAuthorized(address caller) external view returns (bool);
function authorizedCount() external view returns (uint256); // payout grantees, enumerable
function authorizedAt(uint256 index) external view returns (address);
```

**Responsibilities**:
- Receive fees from FeeRouter (`onFeeReceived`) and donations (`donate`); fund it with `donate`, not a plain transfer (owner `sync()` books plain transfers)
- Receive each market's funding surplus: `ClearingHouse.sweepFundingSurplus` pays it from the vault straight into the fund and books it with `onSurplusReceived`
- Cover liquidation shortfalls: when a liquidation realizes a loss (or settles funding debt) beyond the account's whole vault balance in the quote token, ClearingHouse pays the uncovered part from the market's fund into the CollateralVault (only what the vault receives counts). It is the only payout the fund makes for losses: there are no funding advances, no liquidation debt and the fund never pays a liquidator
- Track `totalReceived` / `totalPaid`; payouts are limited to the modular tracked balance `unchecked { totalReceived - totalPaid }`. `totalPaid` counts what the fund lost (a payout plus any surcharge the token takes from the sender), and `payout` returns the amount it sent, which is less than asked when the surcharge has to fit the balance too

**Graceful Degradation**: ClearingHouse sizes every payout by the fund's tracked balance, so an underfunded fund pays what it can rather than reverting. What it cannot pay goes down the shortfall waterfall (see "Liquidation shortfalls"): the unswept funding surplus of the quote token's markets (plus cancelled whole-unit `fundingSurplusCarryX18` on `toPot` shortfalls), then prior wipe-out profit-haircut credit (`hole < 0`, capped by pre-draw unowned excess on `toPot` shortfalls), then a pro-rata cut of every vault balance in the token, then its funding pots (excluding the target market's own pot on `toPot` shortfalls) once every balance is gone, and only what exceeds all of them is recorded as uncovered. A payout pays less than asked (possibly nothing) only on proof that the payout and its surcharge do not fit what the fund may spend, its tracked balance capped at what it holds (see "Sender-surcharge collateral" for the proofs); tokens sent to the fund directly (a plain transfer, without `donate`, `onFeeReceived` or `onSurplusReceived`) do not raise `_tracked()` until the owner books them with `sync()` (or `onSurplusReceived` books up to its `amount`), though when `held < tracked` a plain transfer can still restore spendable balance up to `_tracked()`. A payout whose token transfer fails for any other reason reverts the liquidation rather than socializing what the fund holds, whatever order the token checks things in: the quote token paused, the fund or the vault deny-listed, the vault missing from a permissioned token's allowlist, a minimum transfer, a cooldown or rate limit (transfers or outflow per block), or a per-transfer limit. A limit is crossed in up to three transfers when they can deliver the payout (or, once the payout is shown not to fit, everything that fits); otherwise it reverts, so it never silently cuts what the fund pays. The fund keeps no record of how the token failed before and reads no failure as a shortage except OpenZeppelin 5's `ERC20InsufficientBalance` naming the fund, so no earlier inflow, payout, pause, freeze, cap or zero-transfer behaviour can make a later payout pay less: a plain token pays the whole (or, when the fund holds less than it tracks, everything it holds) or the payout reverts. A balance too small to send anything out of under a sender surcharge (dust: e.g. 1 unit under a flat surcharge of 2, however it arose) pays 0 when the token names the fund short with `ERC20InsufficientBalance` (or when a transfer that goes through, such as a zero move charged a flat surcharge, shows that nothing fits), and the liquidation goes on down the waterfall; otherwise, under any other surcharge token or below a minimum transfer, such a balance reverts the liquidation until anyone donates what it lacks, which is safe and never socializes what the fund holds (see "Sender-surcharge collateral" and "Supported quote tokens"). `totalBadDebt` is a statistic of socialized plus uncovered amounts. Outside a quote-token wipe-out, a voluntary trade whose realized loss exceeds the vault debit cap (the position's backed margin plus free collateral, at most the trader's vault balance) reverts instead of creating a shortfall; during an active wipe-out (`wipedOut[token] == true`), **for positions that pass maintenance health checks (`equity >= MMR`)**, a pure reduction (via `closePosition` or `openPosition`) whose realized loss exceeds the vault debit cap — and a full `closePosition` whose unpaid funding debt exceeds that cap (whereas `openPosition` reverts with `HasLiquidatablePosition()` if any same-quote position is liquidatable after settlement, so unpaid funding debt can only be exited via a full `closePosition`) — pulls the remaining deficit directly from the trader's wallet (requiring ERC-20 approval to **ClearingHouse** as spender) instead of reverting or creating a shortfall. Any position with `equity < MMR` (including a losing position whose wipe-out balance is 0) reverts with `PositionLiquidatable` on `closePosition` (or `HasLiquidatablePosition` on `openPosition`) before reaching the wallet-pull path and can only be liquidated (or closed once the index moves in its favor or `addMargin` restores equity after the account regains vault balance).

---

## Core Mechanisms

### Position Lifecycle

#### 1. Opening a Position
```
User calls: clearingHouse.openPosition(marketId, isLong, size, amountLimit, deadline)

The trade reverts with DeadlineExpired when it executes after `deadline`: amountLimit bounds the
fill, but the index the trade's margin and fill loss are measured at is read at execution, so a
transaction included late (sequencer downtime, the delayed inbox) must not execute against an index
the trader never saw. There is no form without a deadline: every open and close carries one.

Flow:
1. Settle any pending funding for user
2. Check the user has no liquidatable position in the target market's quote token
3. After the fill, the resulting |position size| must be >= minPositionSize (unless it is 0) and
   <= maxPositionSize (unless maxPositionSize is 0 or the trade only reduced the position)
4. Get market config from MarketRegistry
5. Execute swap on vAMM:
   - Long: Buy base (size), pay quote
   - Short: Sell base (size), receive quote
6. Apply the slippage check against amountLimit, all in: a long's quote plus the trade fee may not
   exceed it, a short's quote less the trade fee may not fall below it (0 = no limit). The fee is
   the one step 7 charges, at the market's rate read in the same transaction, so a fee raised
   while the trade is in flight refuses the trade instead of charging past the limit. During an
   active quote-token wipe-out (`wipedOut[token] == true`), `amountLimit` also includes any
   `ProfitHaircut` (for both pure reductions and flips)
7. Calculate fees: (quote exchanged * feeBps / 10000, rounded up); no trade fee is charged on a
   pure reduction during an active quote-token wipe-out. During a wipe-out, for a position passing
   step 2's health checks (`equity >= MMR` and no liquidatable same-quote position), a pure
   reduction via `openPosition` whose realized loss exceeds the vault debit cap pulls the remaining
   realized-loss deficit directly from the trader's wallet (requiring ERC-20 approval to
   **ClearingHouse**), matching `closePosition`; unpaid funding debt, however, can only be exited
   via a full `closePosition` (because step 2 of `openPosition` rejects accounts with any
   liquidatable same-quote position after settlement, reverting with `HasLiquidatablePosition()`).
   Positions with `equity < MMR` cannot reach this wallet-pull path (see Closing a Position step 2)
8. Update position state:
   - size += deltaSize (positive for long, negative for short)
   - Update entry price (weighted average for same-direction increase; on a flip/reversal, stored
     `position.entryPriceX18` is the exact opening-leg price, whereas emitted
     `PositionOpened.entryPrice` and `TradeExecuted.executionPrice` report the blended execution
     price across both the closing and opening legs, `I-16`)
   - Record funding index
9. Calculate required initial margin: (notionalValue * imrBps / 10000), where notionalValue uses
   max(markPrice, indexPrice). On `openPosition` (opening or increasing a position), the collateral
   reserved and taken from free balance (`ClearingHouseLogic`) also includes any immediate fill loss
   of the trade execution price against the index price (`_sliceLoss`, plus `ceil(abs(newSize) / 1e18)`
   value-wei for entry-price averaging rounding on increases)
10. Verify open-position margin checks (accounting for collateral underbacking by scaling
    position.margin by vaultValX18 / reserved when vaultValX18 < reserved, unrealized loss at the
    index, and fundingDebt; see `ClearingHouseLogic._applyTrade`):
    - IMR (for opens, increases, flips, and reductions whose loss exceeds slice margin, except
      wallet-paid wipe-out pure reductions `pureReduction && walletPaid` which skip IMR):
      backedMargin + min(unrealizedPnL, 0) - fundingDebt >= requiredMargin
    - MMR (for all non-zero resulting positions):
      backedMargin + unrealizedPnL - fundingDebt >= maintenanceMargin
11. Route fees to FeeRouter
12. Track user in _userActiveMarkets if new position
```

#### 2. Closing a Position
```
User calls: clearingHouse.closePosition(marketId, size, amountLimit, deadline)
(DeadlineExpired after `deadline`)

Flow:
1. Settle pending funding
2. Revert if this position, or any other position of the account on the same quote token,
   is liquidatable (cure it with addMargin first). Exceptions:
   - Another position whose index cannot be read, or a liquidatable one on a paused market, does not
     block the close (no keeper can liquidate it either), but while one is skipped `checkCloseFill`
     enforces the liquidation price band on the **adverse** side of the index (with a 1-unit quote
     adjustment; favorable fills beyond the opposite bound remain permitted).
   - **Voluntary full close on debt-only liquidation (`L-2`):** Both outside and during an active
     quote-token wipe-out, a **full close** (`size == |position.size|`) is allowed when this
     position is liquidatable solely due to unpaid `fundingDebt` while equity remains `>= MMR`,
     settling the debt out of margin + realized profit (**outside a wipe-out**, reverting
     `InsufficientQuoteCollateral` if realized profit + margin + free balance cannot cover both
     unpaid `fundingDebt` and any owed protocol penalty share — note also `I-14`: with an owed
     penalty share, a reduction whose loss is covered or a profitable close of a position without
     reserved margin can still be refused, and previously used margin weight `_unowedSpend` stays
     stored after a deposit restores balance;
     **during a wipe-out**, any unpaid deficit is pulled from the trader's wallet via
     `transferFrom`, as described in the wipe-out close bullet below; partial closes, clamped
     partial fills, and positions with `equity < MMR` still revert `PositionLiquidatable`). Remaining
     edge cases: (i) a whitelisted keeper can still liquidate first while the debt is unpaid;
     (ii) outside a wipe-out, two debt-only positions on the same quote token still block each
     other (`HasLiquidatablePosition()`, because `sibMode == 2` outside a wipe-out; during an
     active wipe-out, `sibMode == 4` also admits debt-only siblings on a full close); and
     (iii) positions with `equity < MMR` (including during a wipe-out, even with unrealized profit
     below MMR) remain blocked from self-closing.
   - During an active quote-token wipe-out (`wipedOut[token] == true`), a **full close** also
     admits same-quote siblings that are liquidatable solely due to `fundingDebt` (while equity
     remains `>= MMR`), so traders can exit while deposits are paused. Note three conditions on
     wipe-out exits:
     (a) beside a debt-only sibling, the fill skips `checkCloseFill` only when the account's quote
         vault balance is `0` and no other skipped sibling (e.g. paused or unreadable-index)
         independently requires the band check (bit `2`); whenever any vault balance remains
         (`balance > 0`, e.g. after closing a winning position first) or another skipped sibling
         sets bit `2`, `checkCloseFill` enforces the **adverse**-side liquidation price band (with
         a 1-unit quote adjustment; favorable fills beyond the opposite bound remain permitted —
         close debt-only positions before winning positions when the mark is out of band on the
         adverse side);
     (b) if the full close hits a vAMM reserve floor while pushing the mark outside the band, the
         clamped partial fill cannot complete the required full close and reverts until reserve
         headroom returns or a liquidation runs;
     (c) any position below maintenance margin (`equity < MMR`) after a wipe-out reverts on
         `closePosition` with `PositionLiquidatable` (`ClearingHouse._closePosition`) and cannot use
         `depositMargin` while `wipedOut[token]` is set. This has two concrete harms:
         (i) **a losing trader who can pay from their wallet is refused too** — because a wipe-out
             reduces vault balance to 0, every losing position has `equity < MMR` and reverts with
             `PositionLiquidatable` even with sufficient ERC-20 wallet balance and approval to
             `ClearingHouse`; the position can only be liquidated, sending its loss to the
             insurance fund or the wipe-out hole;
         (ii) **healthy positions of the same account on the same quote token are trapped** — any
             single non-paused sibling position with a readable index and `equity < MMR` causes
             `ClearingHouseViews.hasLiquidatable` to flag the sibling so `ClearingHouse._closePosition`
             reverts with `HasLiquidatablePosition()` (on closes, paused siblings and siblings whose
             index oracle is unreadable are skipped; `openPosition` checks mode 0, which checks
             paused siblings and can revert on unreadable indices); while waiting
             for liquidation (which also reverts while the mark is out of band), other closing
             winners can drain remaining custody and permanently increase this account's profit
             haircuts.
         Two ways out do exist without waiting for liquidation: (1) `closePosition` succeeds again
         once the index moves in the position's favor enough to bring `equity >= MMR`, and (2)
         `addMargin` works once the account has enough unreserved free collateral in the vault to
         cover the added margin (`ClearingHouse.addMargin`).
   - During an active wipe-out, **only for positions passing the maintenance health checks above
     (`equity >= MMR`)** — such as a position whose unrealized profit at the index satisfies `MMR`
     but whose vAMM fill realizes a loss above the vault debit cap, or a debt-only full
     `closePosition` with `equity >= MMR` — if a pure reduction's realized loss (submitted via
     `closePosition` or a pure-reduction `openPosition`) or a full `closePosition`'s unpaid funding
     debt exceeds the vault debit cap (the position's backed margin plus free collateral, even if
     vault balance still backs other positions), the excess is pulled directly from the trader's
     wallet into the vault (minting 0 vault shares); this requires ERC-20 approval with
     **ClearingHouse** as spender (separate from the CollateralVault approval used by `deposit`).
     A position with `equity < MMR` does **not** draw from the wallet on `closePosition` (it reverts
     with `PositionLiquidatable` in step 2). Unpaid funding debt can only be exited via a full
     `closePosition` (`openPosition` reverts with `HasLiquidatablePosition()` if any same-quote
     position is liquidatable after settlement).
3. Verify size <= |position.size|, and that the requested remainder is 0 or at least
   minPositionSize. A position that still owes a protocol penalty share
   (`liquidationPenaltyOwedUnits`) is exempt from the minimum: it may be reduced to any size down
   to 1 base unit, keeping the share, so a full close that must pay the share (step 4 of the
   Liquidation Flow) never traps it at the minimum size
4. Execute reverse swap on vAMM:
   - Long closing: Sell base, receive quote
   - Short closing: Buy base, pay quote
5. Apply the slippage check against amountLimit with the trade fee (and, during a wipe-out, any
   `ProfitHaircut`), as for an open (closing a long: quote less fee/haircut at least amountLimit;
   closing a short: quote plus fee/haircut at most amountLimit)
6. Calculate realized PnL (with a conservative per-reduction rounding deduction of
   `2 * ceil(reduceAmt / 1e18) + 1` in 1e18 quote value, `ClearingHouseLogic._applyTrade`, so
   entry/exit price truncation can never book liabilities without tokens):
   - Long: `(exitPrice - entryPrice) * closedSize / 1e18 - (2 * ceil(closedSize / 1e18) + 1)`
   - Short: `(entryPrice - exitPrice) * closedSize / 1e18 - (2 * ceil(closedSize / 1e18) + 1)`
7. Apply fees (0 on pure reductions during an active quote-token wipe-out). On a healthy partial
   close/reduction, the trade fee is paid from free collateral (including any margin released by
   the closed slice and realized profit, not from remaining locked `position.margin`, per
   `ClearingHouseLogic._chargeAndCheckTradeFee`), so a partial close can revert (`InsufficientQuoteCollateral`)
   if free collateral is insufficient even when excess margin remains on the position. While
   deposits are open, `deposit` (or `removeMargin` if removable margin above any `marginLocks`
   top-up lock covers the fee) resolves it; when deposits are paused and margin above the top-up
   lock does not cover the fee, neither `removeMargin` nor `deposit` can free collateral (a full
   close, profitable exit, or waiting for deposits to reopen is required)
8. Update position:
   - size -= closedSize (or += for shorts)
   - margin adjusted by slice release and realized PnL (trade fee is seized from vault balance /
     free collateral)
   - realizedPnL accumulated
9. If fully closed:
   - Return remaining margin to collateral
   - Remove from _userActiveMarkets
10. If partially closed:
   - The closed slice's loss is netted against that slice's margin share; only the excess reaches the remaining margin
   - Verify the remaining position stays above maintenance margin. IMR also applies to a partial close whose `lossMargin` (the vault-debited / backing-valued loss) exceeds `sliceMargin` (the closed slice's margin share), except a pure reduction during a wipe-out that settles the remainder from the trader's wallet (which still must pass the maintenance check)
```

### Margin System

**Margin Types**:
- **Initial Margin Requirement (IMR)**: Required to open/increase position
- **Maintenance Margin Requirement (MMR)**: Required to keep position open

**Calculations**:
```solidity
// Maintenance and liquidation use the oracle (index) price
notionalValue = |position.size| * indexPrice / 1e18  // rounded up

requiredInitialMargin = notional * imrBps / 10000     // notional at max(markPrice, indexPrice); openPosition also reserves any immediate fill loss of execution price against indexPrice from free balance (ClearingHouseLogic)
requiredMaintenanceMargin = notionalValue * mmrBps / 10000

// Equity = margin + pending funding + unrealizedPnL at the index
unrealizedPnL = (indexPrice - entryPrice) * size / 1e18  // for longs
unrealizedPnL = (entryPrice - indexPrice) * |size| / 1e18  // for shorts

// getMarginRatio (1e18 = 100%): below mmrBps * 1e14 exactly when equity < requiredMaintenanceMargin
marginRatio = equity * 1e18 / notionalValue
```

**Add/Remove Margin**:
```solidity
// Add margin from collateral to position
clearingHouse.addMargin(marketId, amount)
// Transfers from vault balance to position.margin
// Requires an open position; allowed while the market is paused
// Reads the market's index oracle via a bounded 32-byte low-level staticcall (matching vAMM).
// While a position on the same quote token is liquidatable, only liquidatable positions take margin
// — including when that liquidatable sibling's market is paused and nobody can liquidate it
// (a position whose index cannot be read counts as not liquidatable for this check)

// Deposit quote tokens straight into a position's margin (top-up)
clearingHouse.depositMargin(marketId, tokenAmount)
// Works while vault deposits are paused, the caps are full or the quote token is disabled
// (being retired); reverts while `wipedOut[token]` is set until reopened, and reverts with
// `QuoteOracleUnavailable()` during any quote-oracle outage (including combined with an index
// outage). Carried funding debt is paid first
// from the newly deposited tokens (`payTopUpDebt`, bounded solely by the newly deposited balance
// growth `bal - balanceBefore` without subtracting owed penalty units, so a `depositMargin` top-up
// can pay carried `fundingDebt` even when `balance <= owed` without touching pre-top-up balance
// units; see `ClearingHouseFunding.payTopUpDebt`) ONLY when the market's index oracle is readable
// (during an index outage, carried debt stays stored and the deposit is added to margin); any
// remaining growth is added to margin and reverts if the position's equity after it (margin +
// min(unrealizedPnL at the index, 0) - funding debt) exceeds IMR * size * index (unless the top-up
// solely cured carried funding debt, within at most 1 unit of sub-RAY rounding slack).
// Note: because carried debt stays stored during an index outage, if the account also owes a
// liquidation penalty share and its un-owed balance does not cover reserved margin, depositing
// only the exact funding/margin debt can still leave the position liquidatable once the index
// returns (deposit more than the debt when a penalty share is owed).
// The index alone bounds it: a mark pushed up for one block cannot enlarge the top-up.
// While the position's own index cannot be read (and while the quote price is readable), the
// top-up stays open (the position cannot be liquidated until the index is back): the bound is
// then the full notional (100% rate) at `vAMM.cachedIndexPrice()`, which reads the newest non-zero
// price among the last 8 entries of the oracle history (`IOracleHistory`) first and falls back to
// the vAMM's cached index price (`_cachedIndexPriceX18`), so the position can be fully
// collateralized before the index returns.
// The amount is locked in the position (marginLocks): removeMargin does not count it towards
// the initial margin it must leave, so it is released only as the position is reduced or closed.
// Each reduction scales the lock down with the size that stays open (growing back does not raise
// it again), and a close or a flip ends it. Margin the position loses without a size change
// (funding, holding fees, funding debt, a liquidation penalty, a surplus draw for a sibling, a
// realized loss beyond the closed slice's margin) spends the locked top-up first. A socialized
// loss cut (`CollateralVault.socializeLoss`) itself does not immediately rewrite `marginLocks`
// (so restoring backing via ordinary `deposit()` keeps the full nominal lock, which can hold back
// later fresh collateral from `removeMargin`, earlier `I-9`); **however**, if an underbacked
// account (whose pre-deposit balance, valued at par after haircut `_parAtOne`, is below its
// reserved margin) calls `depositMargin`, `ClearingHouseLiquidation._rebaseMargins`
// permanently scales down both the existing `position.margin` and the stored `marginLocks` top-up
// locks of all of that account's positions in the quote token before adding the new margin. Note
// that the vault balance added by a locked top-up
// enlarges funding-payment capacity shared across all of the account's positions in the same quote
// token (a sibling position's funding settlement can draw from that shared capacity).

// Remove margin from position to collateral
clearingHouse.removeMargin(marketId, amount)
// Funding is settled first; any remaining `position.fundingDebt != 0` reverts (`WouldBeLiquidatable`)
// rather than being deducted from remaining margin.
// Checked (unrealizedPnL at the index; `imrPrice = max(mark, index)` for longs, and
// `imrPrice = max(mark, index, entryPriceX18)` for shorts so uncapped closes pushing the mark down
// cannot relax a high-IMR short's initial margin, `M-1`):
//          remaining margin + min(unrealizedPnL, 0) - locked depositMargin amount
//              >= IMR * size * imrPrice
//          remaining margin + unrealizedPnL >= MMR, and remaining margin >= liquidation penalty
// Transfers from position.margin back to vault balance
```

### Liquidation Flow

```
Liquidator calls: clearingHouse.liquidate(user, marketId, size, amountLimit)
(amountLimit: minimum quote closing a long, maximum quote closing a short; 0 = no limit)
(No deadline: the keeper pays nothing and takes no position, and whether the position is
liquidatable, the fill band and the penalty are all measured when the call executes)

Flow:
1. Settle user's pending funding (settles funding into vault balance, position margin, fundingDebt,
   and claims; does not alter unrealizedPnL). Liquidation stays closed for 30 minutes
   after the quote oracle's post-restart sequencer grace period ends (Oracle.sequencerGraceEndsAt),
   for 30 minutes after a quote price round lands that ends a stale period
   (Oracle.priceResumedAt), and for 30 minutes after a vault quote-oracle restoration
   (CollateralVault.quoteOracleRestoredAt), so traders can top up first. Note that this 30-minute
   reaction window follows the **quote token's** oracle only, not the market's index oracle: when
   a market's index recovers from an outage, liquidation opens immediately (top-ups stay open
   during the outage)
2. Check isLiquidatable(user, marketId):
   - equity < requiredMaintenanceMargin (getMarginRatio < mmrBps * 1e14), or settling funding
     would leave the position with funding debt
3. Close up to `size` of the position at market price via vAMM. The pre-trade mark must not be
   beyond the adverse side of the liquidation price band around the index (below
   `index * (1 - band)` for a long or above `index * (1 + band)` for a short; favorable marks
   past the opposite bound remain allowed), and the fill is capped at the size whose
   average price stays within d = (mmrBps - liquidationPenaltyBps) / 10000 of the index (at or above
   index * (1 - d) closing a long, at or below index * (1 + d) closing a short). The rest
   stays open for later calls once arbitrage restores the mark.
   Liquidation progress therefore depends on arbitrage: a capped call from a mark at the index
   leaves the mark at about index * (1 - d)^2 (index * (1 + d)^2 for a short), outside the band,
   so further liquidations on that side revert until someone trades the mark back toward the
   index (or the index moves to it). Because a band-capped partial liquidation must not revert
   (otherwise large positions could never be liquidated), it skips the post-liquidation
   margin-ratio check on the remaining position; when the pre-liquidation margin ratio is below
   `mmrBps - liquidationPenaltyBps`, the slice's extra fill loss can leave the remaining position
   thinner (or bankrupt) than before — any resulting shortfall when the remainder is liquidated is
   paid by the market's insurance fund, and after it by all quote-token depositors pro rata (via
   the shortfall waterfall). In a fast move, liquidations of large positions (and of
   other positions on the same side) can lag behind the index for as long as the mark is not
   restored, and that delay can add bad debt. Operators should run a mark-restoring arbitrage
   bot next to the liquidation keepers, with collateral to trade the mark back after each
   capped call. Post-liquidation locks on a market are decoupled into two layers:
   (1) a **tx-scoped EIP-1153 transient lock** blocking `openPosition`, `closePosition`, and any
   **opposite-side** liquidation on the same market within the same transaction
   (`SameBlockPostLiquidationTrade`, preventing atomic single-tx sandwiches; independent
   transactions liquidating the opposite side in the same block succeed, unless that side's own
   liquidation volume in the block has reached the lock threshold below and any swap in its
   direction (a trade or another liquidation, by anyone, whatever flowed the other way) preceded
   one of its liquidations, which could make the opposite liquidation the fee-free back-run of a
   sandwich; that opposite liquidation then waits one block. Volume is kept per side, so a dust
   liquidation on one side never blocks liquidations, or further partial slices, on the other); and
   (2) a **block-scoped volume lock** (per L2 block via `ArbSys.arbBlockNumber()` on Arbitrum One
   `42161`, Arbitrum Sepolia `421614`, and Arbitrum Nova `42170`, falling back to `block.number`
   elsewhere): once cumulative normalized liquidation volume on the market in that block reaches
   `1e15` (long and short liquidations summed), `openPosition` and `closePosition` on that market
   are blocked until the next block. Each
   fill is measured as `filled / X`, where `X` is the smaller of the pre-trade base reserve and the
   lowest base reserve any swap of the block started from (`vAMM.blockStartState`, so a same-block
   front-run cannot dilute it, even after an earlier buy shrank the reserve), scaled by `20 / feeBps` on a market whose fee is below 20 bps. The
   lock therefore trips at `0.1%` of `X` at 20 bps and above, and at half the fee's share
   (`feeBps / 20_000`, `0.05%` at 10 bps) below. On a zero-fee market, and while the quote token is
   wiped out (pure reductions then trade fee-free), any liquidation fill locks the block. Smaller
   liquidations do not lock trading for the block. Note that a whitelisted
   liquidator can still renew the block lock across consecutive blocks with threshold-sized
   slices while liquidatable size remains: **healthy traders cannot close positions on that market
   during the lock and can become liquidatable if the price moves against them**; mitigate by
   running an independent keeper that liquidates the full remainder on-chain (and removing any
   misbehaving liquidator). Mark-restoring arbitrage bots should submit on the following block once
   the block lock activates.
4. Calculate liquidation penalty:
   compute the percentage penalty with upward rounding (`mulDivRoundingUp(notional, liquidationPenaltyBps, 10000)`,
   where `notional = mulDivRoundingUp(filled, riskPrice, 1e18)`); if `penaltyCap > 0`, additionally
   limit it to the incremental pro-rata cap allocated to the filled size
   (`floor(penaltyCap * (sizeRef - absSizeAfter) / sizeRef) - floor(penaltyCap * (sizeRef - absSizeBefore) / sizeRef)`),
   while `penaltyCap == 0` disables the absolute penalty cap.
   Here `sizeRef` (`PositionView.liquidationSizeRef`) is the absolute size the position had at its
   first liquidation since its owner last traded it (`openPosition` or `closePosition`). When
   `penaltyCap > 0`, the cumulative WAD cap is shared out over that size in proportion to what each
   call fills, so while `penaltyCap` is unchanged the cumulative WAD penalty across calls sharing
   `sizeRef` never exceeds `penaltyCap` — **however (`I-3`)**, because converting WAD penalties to
   raw quote-token units rounds up cumulatively within an episode when each liquidation is charged,
   and each episode end while the position is healthy (e.g., settling a recovered position) resets
   `liquidationPenaltyCharged` and restarts that count, repeated partial liquidations separated by
   settled healthy recoveries can pay up to **1 additional raw quote unit per settled recovery**
   above the raw-unit equivalent of the cumulative WAD `penaltyCap` (e.g., `100,000,002` instead of
   `100,000,000` raw units). A position that recovers and becomes liquidatable again pays the share
   of the cumulative WAD `penaltyCap` left for the size it still has (plus up to that 1-raw-unit
   rounding overhead per settled recovery). Only
   the owner's next trade starts a new sizeRef. Each call uses the penaltyCap in
   force when it runs, and setRiskParams does not re-base the shares earlier calls paid, so if the
   owner lowers or sets the cap between two calls, the total for that episode can exceed the new
   cap (the calls before the change paid their share of the old cap, or no cap). The episode's running total
   (PositionView.liquidationPenaltyCharged) is kept for reference and resets once the position is
   no longer liquidatable, at the first of: a liquidation that leaves it healthy or closed, a
   top-up (addMargin, depositMargin) that cures it, `removeMargin` (via its initial funding
   settlement), the settlement before the account opens or
   changes a position with openPosition or withdraws (every one of its positions), or a
   settlement of that position's own market (closePosition or settleFunding on it).
   closePosition, settleFunding and liquidate on another market leave the position's episode
   open. A top-up that leaves it liquidatable keeps the episode open.
   Normally, a call that leaves size open collects only the keeper's half of its penalty while the
   protocol's half stays owed on the position until the episode ends, so the account's collateral
   first covers the loss of the later calls and the insurance fund never pays for loss that half
   would have covered; during an active quote-token wipe-out, however, a partial liquidation waives
   the new protocol share (`routeUnits = 0` in `ClearingHouseLiquidation._chargeLiquidationPenalty`) after computing
   the keeper share (with the keeper share still subject to the collection limits of step 6). At the end of the episode the owed half is collected up to what the loss room of
   step 6 allows. While the position stays open (the episode ends with a top-up that cures it, a
   settlement of its market, the owner's next trade or withdrawal, or a liquidation that leaves it
   healthy), its share is collected from free collateral only, net of the other shares owed on
   the quote token: no margin is released for it, neither from the position itself nor from the
   account's other positions, so a curing top-up (addMargin, depositMargin) keeps all the margin
   it added. In ordinary episode handling, nothing of it is ever forgiven while the position stays
   open: what free collateral, the room or the collection leaves stays owed on the position for its
   next episode end (only a quote-token wipe-out advancing the token's wipe-out epoch invalidates
   prior-epoch owed penalty claims even while the position stays open; see below). The
   room counts the open positions' losses at their fill bound, which may never be realized, so
   forgiving what it cannot pay at one moment would let whoever picks that moment (the owner's
   top-up, anyone's `settleFunding`) decide what the protocol receives. A public
   `settleFunding(marketId, account)` also collects only once no position on the quote token
   carries funding debt; the rest waits. A share left owed longer this way is collected when the
   position closes, and can then be forgiven in the cases below.
   Margin is released from the account's open positions on the quote token (their surplus above
   maintenance and their penalty floor; the margin released stays in the balance as free
   collateral) only in these cases:
     - when a position closes (a voluntary close of the whole position or a liquidation that
       closes it), its share is collected from free collateral, then from the other open
       positions' surplus margin;
     - when a liquidation charges its penalty, what free collateral (net of the owed units) does
       not cover is released from the other positions' surplus margin, then taken from the
       liquidated position's margin only as far as the remaining position keeps its pre-liquidation
       margin ratio (any uncollectable keeper remainder is forgiven); while size stays open the
       release also covers what an underbacked balance (worth less than the reserved margin) is
       short of it;
     - when a liquidation pays its keeper, what free collateral above the owed units does not
       cover is released from the surplus margin of the account's other open positions on the quote
       token (the liquidated position itself is skipped), sized so the owed units stay free
       collateral afterwards.
   On an underbacked account the last two, and the collection at a close, can release more
   margin than they pay out, also when nothing is paid. Outside a wipe-out epoch invalidation
   (which ends prior-epoch owed penalty claims even while the position stays open), a share can be
   forgiven in exactly two cases, both when its position closes:
     - a voluntary close of the account's last open position on the quote token (provided any
       realized loss and fee fit inside the balance above the owed units; see below). Its share is
       settled after the trade has realized the position's PnL and released its margin, so no
       margin is reserved on the balance and no other share is owed in it: every unit of the
       balance counts at its face (no quote price, haircut or sibling enters the amount), the
       share is collected from the whole balance, and only what the balance does not hold is
       forgiven;
     - a liquidation that closes the position: its share is paid what the room above the other
       positions' losses allows (nothing during a same-quote sibling's index outage, step 6) and
       the rest is forgiven. The moment is controlled by a whitelisted liquidator (note that a
       whitelisted liquidator holding positions itself could self-liquidate while another
       same-quote sibling's index is down and have the protocol share forgiven).
   A voluntary close of the whole position while the account holds any other open position on
   the quote token never forgives: it must collect the share in full (the units actually
   collected, free collateral then the other positions' surplus margin, above the room — accepting
   at most 1 raw unit less after a socialized loss where `lossIndex < 1e27` for share-rounding
   tolerance) or it reverts with `PenaltyShareNotCovered`, also during that sibling's index outage.
   So no state the owner can pick (a sibling deep under water, a paused or stale sibling, a quote
   depeg, a haircut raise, a socialized cut) makes a voluntary close pay less than the
   share (beyond at most 1 raw unit of share-rounding tolerance when `lossIndex < 1e27`). Provided the trade's realized loss and fee fit in the balance above the owed units, the
   owner can reduce the position without this check down to 1 base unit (a position owing a share
   is exempt from minPositionSize on closePosition, and keeps the share on the remainder), top up
   any position, deposit, or close the other positions first; a liquidation is never blocked by it.
   On an underbacked account (the balance worth less than the reserved margin, e.g. after a haircut
   raise or a socialized cut) the margin such a close releases first goes to back the other positions, and since an
   open position's share is collected from free collateral only (so a top-up keeps its margin), this
   close can revert although the balance holds the share's units. Reducing to 1 base unit does not
   avoid it, because the last close is the same close; depositing enough to back the other positions
   again, or closing them first, does.
   The owed units stay in the balance meanwhile, counted as units: no voluntary trade's realized
   loss or fee, no withdrawal and no ordinary funding or holding-fee debit ever moves more than the
   units of the balance beyond them (`_debitCapUnits`, `_spendableUnits`, the withdrawal's unit
   check), also when the balance without them is worth less than the reserved margin (a haircut
   raise, a socialized cut) — the sole non-liquidation exception is a `depositMargin`
   top-up (`ClearingHouseFunding.payTopUpDebt`), which may pay carried `fundingDebt` strictly from
   the newly deposited balance growth (`bal - balanceBefore`) even when the account's total balance
   does not exceed its owed penalty units (never reducing the balance below its pre-top-up level).
   When the balance holds nothing beyond the owed units (`balance <= owed`),
   outside an active quote-token wipe-out (where a pure reduction charges 0 trade fee and pulls any
   remaining loss from the wallet; partial liquidations during an active wipe-out also waive new
   protocol penalty shares, `routeUnits = 0` in `ClearingHouseLiquidation._chargeLiquidationPenalty`, after computing
   the keeper share — with the keeper share still subject to collection limits — which removes the
   new owed-share obstacle to subsequent closes, which remain subject to ordinary health, sibling,
   fill, and collateral checks), any reduction or close that realizes a loss or incurs a trade fee
   not covered by realized profit — and any voluntary full `closePosition` (with `equity >= MMR`)
   whose unpaid `fundingDebt` is not covered by realized profit — reverts with
   `InsufficientQuoteCollateral` or `InsufficientQuoteForFee` even for 1 base unit (note: a partial
   reduction of a position carrying unpaid `fundingDebt` fails the preceding liquidation/health
   checks — `PositionLiquidatable` for the target position itself in `ClearingHouse._closePosition`
   (before sibling checks), or `HasLiquidatablePosition` raised by `ClearingHouse.openPosition` (or
   for a liquidatable sibling in `_closePosition`) based on the bitmask returned by
   `ClearingHouseViews.hasLiquidatable` — before collateral/fee
   checks; reducing in smaller steps does not bypass these checks, and `depositMargin` reverts with
   `ExceedsMarginTopUp` if equity is already above IMR **except** when solely curing carried
   `fundingDebt` via `ClearingHouseLiquidation.lockMarginTopUp`, within at most 1 raw unit of
   sub-RAY rounding slack; note also `I-14`: with an owed penalty share, a reduction whose loss is
   covered or a profitable close of a position without reserved margin can still be refused, and
   previously used margin weight `_unowedSpend` stays stored after a deposit restores balance).
   While deposits are open, recover by calling `deposit` for at least
   `owed - balance + lossUnits + feeUnits + netFundingDebtUnits` in quote-token units (where
   `netFundingDebtUnits` converts unpaid `fundingDebt` net of `fundingRoundCreditX18` to quote-token
   units rounded up, alongside `owed` penalty units, `balance`, realized `lossUnits`, and
   `feeUnits`; higher when multiple same-quote positions share the debit cap, plus a sub-RAY
   rounding buffer) — or exit at a realized profit in quote-token units exceeding
   `owed - balance + feeUnits + netFundingDebtUnits`; funding
   the bound leaves unpaid becomes funding debt.
   So every close, at any mark a second account can push it to, finds the share in the balance, and
   the last close pays it in full whenever the balance held it before the close. Only losses senior
   to the share (a liquidation's settlement, a socialized cut of every balance) can take those units
   first, and a wipe-out (advancing the token's wipe-out epoch) also ends the owed penalty claim so
   a later deposit or profit does not pay a pre-wipe-out share.
   A forgiven share is protocol income, never a loss to anyone else, and is not recorded as bad
   debt.
   The owed protocol share is **not** the only penalty state that outlives a liquidation call: the
   penalty size reference (`PositionView.liquidationSizeRef`) and the episode's running penalty
   total (`PositionView.liquidationPenaltyCharged`) also persist across calls until the owner
   trades/closes or the episode resets, respectively (as described above in step 4). The owed
   protocol share itself is held as token units only (`liquidationPenaltyOwedUnits(account, marketId)`), on an open position
   only: no value is stored with it, it never moves to another market, and it is collected when
   the position's episode ends (as far as the room allows, and from free collateral only while
   the position stays open), at the latest when the position closes. The keeper's share is never owed: it is paid in the liquidation call or not at all (step 6),
   and only from the balance above the room and every share owed from earlier calls (and any share
   owed on other same-quote markets; on a partial liquidation, the keeper is paid before the
   protocol share booked in the same call): neither the
   free collateral nor the siblings' surplus margin drawn for it may take an owed unit, and
   surplus margin drawn while the owed units are not all free goes to them first (they become free
   collateral) before anything is paid. A liquidation that closes a position whose earlier calls
   booked a share ends the episode before the keeper is paid: the booked share, then the call's
   own protocol share, are collected in one collection, and the keeper is paid from what is left,
   so the keeper never uses surplus margin the booked share needed. The penalty is
   converted to units once and split, and each share is paid at most its units, so the two shares
   never take more than the units the penalty was converted to, whatever the quote price does in
   between.
   Every check that keeps owed shares out of free collateral values the balance without the owed
   units, exactly as it values the balance (at par, less the haircut): it
   reserves what those units take from the balance's value, no more and no
   less, and paying an owed unit leaves that value unchanged. On `withdraw` (mode 3) without
   reserved margin, the units are compared as raw units so the balance is not valued and no quote
   price is needed (trading, funding, and `addMargin` still require a live quote price).
   While a share is owed it stays out of the free collateral the account can
   spend: a later penalty (the keeper's share of a later call included), addMargin, a voluntary trade's realized loss, fee or margin
   reservation, a withdrawal, and an ordinary funding or holding-fee debit (including the funding debt a
   voluntary close settles, though excluding a `depositMargin` top-up's `payTopUpDebt`, which can
   pay carried `fundingDebt` strictly from newly deposited tokens above `balanceBefore`) on any position on the same quote token use only the balance without
   the owed units: when the un-owed balance value is below reserved margin, per-position un-owed
   caps are allocated from stored consumed weights in `_unowedSpend`, bounded by the gross
   cross-margin cap and by the un-owed balance units, so owed penalty units never become spendable. A liquidation's own funding settlement and the debt a partial liquidation retries
   are held to the same debit cap, and any unpaid debt stays on the position. On an uncapped
   partial liquidation, **unpaid `fundingDebt` alone can trigger `MustLiquidateMore`** (because
   `_settledMargin` deducts unpaid `fundingDebt` from `marginAfter`, which lowers
   `effectiveMarginAfter` in the margin-ratio preservation check and zero-balance underwater check,
   `ClearingHouseLiquidation.liquidate`); band-capped partial fills are exempt from
   `MustLiquidateMore` and leave the remainder and any unpaid debt for later calls once the mark
   returns into band. Only a liquidation that closes the position's
   side may use the account's whole quote balance (including owed penalty units) to pay funding
   debt, so counterparties are paid before the protocol's owed share. The health check replays pending funding under
   the same cap, so a position whose settlement would leave funding debt that only its owed shares
   could pay stays liquidatable and its episode stays open (running total and owed share kept).
5. Realize the fill's PnL against the account's WHOLE vault balance in the quote token (free
   collateral and every position's margin), and settle the position's funding debt (a partial
   liquidation retries funding debt within the applicable debit cap and retains any unpaid debt on
   the remaining position; a liquidation closing the side may use the whole quote balance for
   funding debt). **Unrealized
   profit in the same account's other open markets is NOT seized** before tapping the insurance
   fund and socializing losses to depositors (by design per issue #1); the account can later close
   its profitable market and withdraw that profit (including via a voluntary full close when a
   pending funding/holding fee creates debt-only liquidation while `equity >= MMR`, though a
   whitelisted keeper can act first, two debt-only positions on the same quote token block each
   other outside a wipe-out, and partial closes or `equity < MMR` positions remain blocked; `L-2`).
   Similarly, by design (`I-18`), a partial depositor cut (`CollateralVault.socializeLoss`) cuts
   vault balances only and does **not** touch other traders' open unrealized profits, and quote
   tokens are isolated so an account bankrupt in one quote token can still withdraw collateral held
   in another quote token. What the vault balance cannot pay is the
   shortfall, covered in the same call by the single waterfall
   (`ClearingHouseViews.coverShortfall`, reached only from a liquidation):
     1. the market's `InsuranceFund` pays into the vault (capped at its tracked balance; only what
        the vault receives counts);
     2. the unswept `fundingSurplus` across the quote token's markets (protocol income, junior to
        users), plus on `toPot` funding shortfalls cancelling whole-unit unbooked
        `fundingSurplusCarryX18[marketId]` before touching user balances;
     2.5. prior wipe-out profit-haircut credit (`_wipeoutState[quoteToken].hole < 0`), emitting
        `HaircutCreditUsed(marketId, used)` and folded into `ShortfallCovered.socialized` (and
        `shortfallStats.socialized` / `totalBadDebt`), capped by pre-draw unowned vault excess
        `_excess(quoteToken)` on `toPot` shortfalls so real vault custody backs any pot credit;
     3. a pro-rata cut of every vault balance in the token (`CollateralVault.socializeLoss`);
     4. once every balance is gone (wipe-out), the `fundingPot`s of the token's markets, in turn
        (excluding the target market's own `fundingPot` on `toPot` funding shortfalls, where Step 4
        drains sibling pots only);
     5. only what exceeds all of them is recorded as uncovered (`shortfallStats.uncovered` +
        positive `wipeoutHole` for trade losses, or `unfundedFunding` for an unpaid funding debit,
        which never entered a pot).
   One `ShortfallCovered` event reports each tier for the effective shortfall remaining after
   Step 2's carry cancellation, aggregating Step 2.5 haircut credit, Step 3 depositor cuts, and
   Step 4 pot cuts into `ShortfallCovered.socialized`; when Step 2.5 credit is consumed,
   `HaircutCreditUsed` records the credit used and folds it into `ShortfallCovered.socialized`,
   `shortfallStats(quoteToken).socialized`, and `totalBadDebt`.
6. The keeper's share and the protocol's share of the penalty are collected only from what the
   account has left after step 5: when nothing is left neither is paid in that call, and the
   insurance fund never pays the keeper. An uncollected keeper share is forgiven. An ordinary
   uncollected protocol share remains owed while the position stays open, subject to wipe-out
   epoch invalidation. Partial liquidations during an active wipe-out waive the new protocol
   share. Both shares are also capped at
   the balance left above what the account's open positions on the quote token would lose at
   their liquidation fill bound (the index moved against each position by mmrBps -
   liquidationPenaltyBps, the worst average fill a later liquidation call may get) plus their
   funding debt (the protocol's share when its episode ends, by a liquidation, a margin top-up or
   a funding settlement), so splitting a bankrupt position into capped calls, or liquidating one
   position beside a bankrupt sibling, pays neither the keeper nor the protocol out of collateral
   those losses need. The keeper's share the cap drops is forgiven: the keeper is paid in the
   liquidation call or never, and nothing is booked for a keeper to collect later. The protocol's
   share the cap holds back stays owed while the position is open (step 4); aside from a wipe-out
   advancing the token's wipe-out epoch (which invalidates prior-epoch owed penalty claims even
   while the position stays open), only the two closes step 4 names can forgive it.
   A same-quote position whose index cannot be read (a reverting or zero index) has a loss that
   cannot be measured, and nothing a readable price could be bounds it (a short's loss has no
   bound, and a long's pending funding and holding fee are priced from the index), so it counts as
   needing the whole balance: while it lasts the room is zero.
     - the keeper's share of a liquidation during such an outage is not paid, and forgiven;
     - an open position keeps its owed protocol share until an episode end that can read every
       index (it stays out of free collateral meanwhile);
     - a liquidation that closes the position during the outage ends its episode with the close:
       its protocol share is paid what the room allows, which is nothing during the outage, and
       the rest is forgiven. Nothing is kept for a later settlement;
     - a voluntary full close during the outage reverts (`PenaltyShareNotCovered`) while it owes a
       share, since nothing can be collected past the unmeasurable loss; it never forgives for
       the outage. Reductions (closePosition down to 1 base unit, below minPositionSize,
       with the share kept on the remainder), top-ups and deposits stay open, and the close pays
       in full (within the 1-raw-unit share-rounding tolerance when `lossIndex < 1e27`) once the
       sibling's index is back (or once the sibling is closed). A voluntary close or a liquidation
       reverts while the quote price is unreadable, so a share is never forgiven for that reason.
   So a liquidation during a sibling's outage pays the keeper and the protocol nothing beyond what
   is provably payable at that moment (nothing), never more than the same liquidation pays with
   every price readable, and a later deposit never pays a penalty share of a closed position. The
   trade-off is that keepers and the protocol forgo the penalty share of liquidations that close a
   position during a same-quote sibling's index outage. Liquidation itself stays open and never
   reverts for the outage; like a bankrupt account's, it is then unpaid work for the protocol's
   whitelisted keepers.
   Liquidating a bankrupt account is therefore unpaid work for the protocol's whitelisted keepers.
7. Liquidation creates no separate liquidation-debt ledger: there is no liquidation debt, no debtor
   state, no backstop and no index settlement. The account trades under the ordinary rules and
   retains any unrealized profit in its other open markets (which it can later close and withdraw,
   subject to `L-2` above: a voluntary full close is allowed even when pending funding/holding-fee
   debt makes that position debt-only liquidatable with `equity >= MMR`, though a keeper can act
   first and two same-quote debt-only positions still block each other outside a wipe-out).
   A partial fill leaves the remaining position active (and can retain unpaid funding debt), while
   a full fill (`s1 == 0`) clears the position (`size = 0`, `margin = 0`) and removes the market
   from `_userActiveMarkets`.
```

### Funding Rate

**Purpose**: Keep perpetual price aligned with oracle (spot) price.

**Calculation** (on each accrual, for each stretch of it with one index, over the stretch's `elapsed` readable seconds at that stretch's `indexPrice`; see "Oracle outages and setting changes"):
```solidity
// Funding per unit of base, in quote (1e18): the absolute premium over a one-day base, scaled by k,
// clamped per hour at frMaxBpsPerHour of the index
premiumAbs = |markPrice - indexPrice|
maxRate    = indexPrice * frMaxBpsPerHour * elapsed / (1 hours * 10_000)
rate       = min(premiumAbs * kFundingX18 * elapsed / (1 days * 1e18), maxRate)

liveIndexSeconds += indexPrice * elapsed   // every readable second (unpaused & not wiped out), one-sided or not

// Funding is booked only while both sides hold open interest (totalLongOI > 0 && totalShortOI > 0).
// mark > index: longs pay, shorts receive (and the reverse when mark < index)
if (longOI > 0 && shortOI > 0) {
    longPayIndex      += rate
    shortReceiveIndex += longOI > shortOI ? rate : rate * longOI / shortOI
    longSurplusIndex  += longOI > shortOI ? rate * (longOI - shortOI) / longOI : 0   // not credited to receivers
}
lastFundingTimestamp = block.timestamp
```
Only seconds in which both the index and the quote-token price were readable (and while the market is
unpaused (`vAMM._pendingFunding` / `_pokeFundingInternal`) and the quote token is not wiped out (`vAMM._fundingSegments` / `_quoteLiveSeconds`) — noting that at a wipe-out reopen via `CollateralVault.setPause` / `ClearingHouse.pokeQuoteMarkets`, the funding clock of markets without open interest is NOT updated, so their next funding update can count up to one hour of the wipe-out, though no position pays for it) accrue (see "Oracle
outages and setting changes"). Readable time while only one side holds open interest (for example
before the first trade on the other side) books nothing to the pay, receive or surplus indices, but
it still advances `liveIndexSeconds` and the funding clock, so that time is never charged later. Each stretch is booked with its own premium, direction and hourly
clamp, so an index that crosses the mark within one accrual books both directions. Rounding and the
clamp do not depend on how accruals split the time either: the vAMM remembers the funding run the last
accrual ended in (the index, mark, open interest, `kFundingX18` and `frMaxBpsPerHour`, which fix the
rate per second) and how many seconds of it are booked, and a stretch that continues that run books the
formula above over the run's whole length less what was booked before. Any sequence of pokes,
settlements and publishes therefore books exactly the same funding and `liveIndexSeconds` as one
accrual over the same time (up to the one-hour accrual cap and the `vAMM.MAX_INDEX_UPDATES_PER_ACCRUAL` = 8
entry history budget below — 1 initial covering entry plus at most 7 subsequent **distinct timestamp
seconds with an update** across **all** active publishers and anchor reveals **per accrual since the
last successful clock advance** in `vAMM._accrueFunding` / `_accrueTo`, because `MultiAssetOracle`,
`UpdatableETHOracle`, and `CuOracle` history retains only the last price within each timestamp
second, with same-second updates overwriting the current-second entry;
note `I-8`: same-price refreshes are exempt from `CuOracle`'s per-publisher `minTimeInterval`
reveal clock, and scripts use a 1 s commit interval, so a single publisher can exceed 8 entries
within seconds if `onIndexPublish` cannot finish — e.g. when an `onIndexPublish` poke exhausts its
32-read quote-oracle budget during a Chainlink phase upgrade, defers without advancing
`lastFundingTimestamp`, and emits `FundingPublishDeferred(accruedUntil, timestamp)` — dropping up
to 1 hour of earlier funding unless keepers settle promptly; a 30-minute keeper cadence alone does
not guarantee complete accrual if `> 7` distinct-second index updates land since the last successful clock advance).

**Accrual cap, funding keeper, and fee-sweep keeper (`L-3`):** one accrual covers at most `MAX_FUNDING_ELAPSED` (1 hour) — scanning newest-first so the **newest** hour of readable time is charged and older time beyond that hour is dropped as the funding clock moves to the current time. The cap is kept because it bounds what the first settlement after an oracle outage that no settlement observed can charge. A keeper must therefore call `ClearingHouse.settleFunding(marketId, address(0))` on every market at least every 30 minutes (`script/FundingKeeper.s.sol` `run()`, with `CLEARING_HOUSE` and a comma-separated `MARKET_IDS`; note that 30-minute cadence alone does not prevent truncation under the 8-entry `vAMM.MAX_INDEX_UPDATES_PER_ACCRUAL` per-accrual budget if `> 7` distinct-second index updates occur since the last successful clock advance). `FundingKeeper.run()` deduplicates `marketIds`, uses pre-broadcast snapshot trials (`planSettle`) before `vm.startBroadcast()` to filter out unknown or simulation-reverting markets and resume calls, reverts pre-broadcast (via `requireActionablePlan`) if all markets are skipped and no oracle resumes are planned, and then broadcasts the planned transactions directly (so a market failing at simulation time does not abort healthy markets under `--broadcast`, though mid-broadcast on-chain state changes can still cause a broadcast call to revert; operators can run the non-broadcasting environment-driven `FundingKeeper.check()` entry point or `checkMarkets(address,bytes32[])` for monitoring alerts on any non-zero skipped markets, while the direct `settleAll` helper preserves exact resume/settle call ordering for non-broadcast callers while isolating per-market reverts). That call only moves the market's indices; it settles no account, so it neither records a payer's funding debt nor moves anything into the market's funding pot (see "Funding pots and claims"). The script has no account list: the accounts that matter are the ones whose pending funding exceeds what they can pay, which `isLiquidatable` already reports, so the liquidation keepers, which watch that view, settle them (`liquidate` settles first; a keeper that cannot liquidate yet, e.g. inside the reaction window, should call `settleFunding(marketId, account)` on them). Receivers are paid only once payers are settled, so operators should also run a per-account funding keeper: `settleFunding(marketId, account)` for every account with an open position (payers first) at the same cadence, from their indexer. **Fee-sweep keeper (`FundingKeeper.sweep()`, `L-3` / `I-11`):** because holding fees (and any deferred trade/penalty fees) stay booked in `ClearingHouse` until `sweepFees` pushes them to `FeeRouter` -> `InsuranceFund` / treasury — and `coverShortfall` does not auto-sweep booked fees before cutting depositors — keepers must also run the separate `FundingKeeper.sweep()` entry point regularly after `run()` and before bankrupt liquidations (`planSweep` runs pre-broadcast snapshot trials only — deduplicating `(feeRouter, quoteToken)` pairs across `MARKET_IDS` and optional comma-separated `EXTRA_FEE_ROUTERS` for retired/off-list routers, counting skipped unreadable/unknown markets in `skippedMarkets`, probing `pendingTradeFees` and `pendingLiqPenalties` independently, trialing `sweepFees` in snapshots, and logging skipped reverting trials; `sweep()` then broadcasts the planned `sweepFees` calls and logs partial-sweep warnings for any pairs with remaining pending balances, while direct callers can use `sweepFeesAll`, which trials as `address(this)` and executes directly). **Residual (`L-3`):** a broken/reverting fee router, a paused/frozen quote token, or a sender-surcharge token requiring `activeOwner` (`SweepBurnsRevenue`) will skip its pair during keeper sweeps until resolved by the owner, and fees accrued between sweeps are not yet in `InsuranceFund`. Keepers should also monitor the collateral `Oracle` and call permissionless `Oracle.recordPriceResume(symbol)` (on price-feed phase upgrades) and `Oracle.recordSequencerResume()` (on L2 sequencer uptime-feed phase upgrades) promptly: until the phase upgrade is acknowledged — via permissionless `Oracle.recordPriceResume(symbol)` or an owner `setPriceFeed` / `setPriceStalePeriodForToken` call (`Oracle.keepsPriceRecovery`, on feed replacement or while the price is readable after the change) — not only do reaction windows stay pinned open, but only seconds where **both** the old and new phase were readable count — once the old aggregator has been silent longer than the stale period, funding and holding-fee accrual **stops completely** (0 live seconds) for all markets using that quote token even though `getPrice` still works, and settlements advance the clock so that lost time never comes back. `script/FundingKeeper.s.sol` inspects the vault oracle via read-only view probes first and broadcasts `recordSequencerResume()` / `recordPriceResume(quoteSymbol)` only when an unacknowledged phase mismatch is detected and the feed is readable (skipping mock/legacy oracles without those getters). While the quote-token oracle or the index is down (for a normal stale/silent feed), settlement accrues funding for the time before the outage and skips only the outage itself; an outage that ended before any settlement saw it is skipped the same way (see "Oracle outages and setting changes" for the edge cases where a reverting Chainlink feed call or an index stopping while history still reports it live can drop up to 1 hour of pre-outage funding or charge outage time without opening a reaction window, earlier `I-15` / `I-1`).

**Settlement for User**:
```solidity
// A long pays (longPayIndex - lastFundingPayIndex) * size and is credited
// (longReceiveIndex - lastFundingReceiveIndex) * size; a short uses the short indices.
// Receivers are paid from the market's funding pot; what the pot cannot pay yet is kept as a claim.
// What a payer cannot pay is kept as fundingDebt (see below).
position.lastFundingPayIndex = payIndex
position.lastFundingReceiveIndex = receiveIndex
```

**Funding debt**: a funding debit larger than what the paying position can pay (its backed margin plus the account's free collateral, net of any owed protocol penalty shares via `balance - owed` and `_unowedSpend`) is kept on the position as `fundingDebt` (with its surplus share in `fundingDebtSurplus`), netted against later funding, retried at every settlement, and subtracted from equity in every margin check. However, a funding epoch roll (triggered when `fundingPot == 0` during a wipe-out or at reopen) cancels **both** unpaid receiver claims **and** payer funding debt owed to receivers (including payers who could pay); across an epoch roll, `fundingDebtSurplus` does **not** unconditionally survive in full — voided pre-roll receive funding and claim credit are netted against pre-roll debt first, and surviving `fundingDebtSurplus` is capped at the remaining net `due` (0 if pre-roll credit covers or exceeds pre-roll debt; `ClearingHouseLogicBase._effectivePosition`). A position carrying funding debt, or whose pending funding would leave it with debt, is liquidatable. Outside a wipe-out, a voluntary **full** `closePosition` with `equity >= MMR` is allowed and settles the debt from margin + realized profit (reverting `InsufficientQuoteCollateral` if profit + margin + free balance cannot cover both unpaid `fundingDebt` and any owed protocol penalty share; partial closes, positions with `equity < MMR`, and a second debt-only sibling on the same quote token still revert, `L-2`; see also `I-14` under Closing a Position step 2); during an active wipe-out, **for positions whose equity remains `>= MMR`**, unpaid funding debt can only be exited via a full `closePosition` (since `openPosition` reverts with `HasLiquidatablePosition()` when any same-quote position is liquidatable after settlement, whereas both `closePosition` and pure-reduction `openPosition` pull remaining realized losses from the trader's wallet when health checks pass), which pulls any remaining deficit from the trader's wallet (positions with `equity < MMR` revert with `PositionLiquidatable` on `closePosition` or `HasLiquidatablePosition` on `openPosition` instead). A partial liquidation retries funding debt within the applicable debit cap and retains any unpaid debt on the remaining position; a liquidation closing the side collects funding debt from the account's whole quote balance, drops any unpaid `fundingDebtSurplus` (the protocol's surplus share) before invoking the waterfall (`ClearingHouseLogic._settleFundingDebt`), and passes only the remaining receiver-side deficit to the funding shortfall waterfall, which pays the market's pot.

**Paying at par from a balance valued below par.** Funding, the holding fee, funding debt and realized losses are paid in tokens at par, while the balance backs margin at par less the collateral haircut, (1 - haircut) per whole token, whatever the quote token's USD price (Issue #7). Every value cap on such a debit (the paying position's backed margin plus free collateral, further bounded by un-owed balance units `balance - owed` and per-position `_unowedSpend` caps whenever protocol penalty shares are owed on the quote token) is converted to tokens at that rate, and the margin a debit uses is the nominal margin of the tokens it took: their value at that rate while the balance covers the reserved margin, or tokens * reserved / balance while it does not (so the other positions keep their backing ratio). A capped funding debit consumes the whole paying margin only when `owed == 0`; otherwise `_marginUsed` determines the reduction. Under a haircut a debit therefore lowers the paying margin by less than its par amount, exactly as much as it lowers the balance's value, and a healthy position is not pushed below maintenance by its own funding. The health views replay the same rule.

**Funding pots and claims.** Routine funding moves through a per-market pot (`fundingPot(marketId)`, in quote token units) rather than drawing the insurance fund directly (no funding advances); however, a bankrupt payer's unpaid receiver-side funding-debt **liquidation shortfall** does draw the insurance fund (and the rest of the shortfall waterfall) to cover the market's pot (`toPot`):
- A payer's settled debit goes into the pot (its surplus share, protocol income, to `fundingSurplus`). A debit rounded up to whole token units credits what it took beyond the debit to the position (`fundingRoundCreditX18`, held in the pot and tracked in aggregate `roundCreditTotalX18`), and the position's next debit, a close or flip paying its funding debt included, is reduced by that credit first. The surplus share is booked in whole units only from unprotected pot capacity above aggregate rounding credits (`_bookPot`); any unbooked remainder stays carried in `fundingSurplusCarryX18` (any socialized protected pot units present cancel the whole-unit part of unbooked carry via `left % unitX18`, retaining the sub-unit remainder while the cancelled protocol-share units remain in `fundingPot` without an owner; see Known Design Trade-Offs).
- A receiver is paid only from the pot, rounded down to token units; what the pot cannot pay stays the receiver's claim (`fundingClaims(account, marketId)`, quote value 1e18) and is paid at its next settlement (any settlement of the position, a close, or `settleFunding` after the position closed), unless an epoch roll (on an empty pot during a wipe-out or at reopen) voids both unpaid pre-roll receiver claims and payer funding debt owed to receivers (preserving only `fundingDebtSurplus` capped at the remaining net `due` after netting voided pre-roll receive/claim credit against pre-roll debt first). Payment from a short pot is first come, first served.
- A position that both owes and is owed (a reversal, or a claim next to new debt) is netted first; only the net amount moves, and netting never credits anyone without tokens.
- The health views (`isLiquidatable`, `getMarginRatio`) replay the settlement, the pot included, so a pending credit counts only as far as the pot can pay it. The balance is replayed as the vault holds it, in shares at the token's loss index: after a socialized loss every debit burns shares rounded up and every credit mints them rounded down, and the balance is read rounded down, so while the quote-token price is readable the views agree with `liquidate` to the unit. **Exception during a quote-oracle outage:** while the quote-token price is unavailable, the health views can report a position as liquidatable even when it could pay (no liquidation can execute while the quote oracle is down).
- Under ordinary operation, the solvency ledger `E(q) = T - L - P - S - U + X` (tokens minus balances, pots, unswept surplus, the curve's unrealized PnL, plus uncovered) stays non-negative and a shortfall writes pots down only once every vault balance in the token is gone. **However, because `-U` counts unrealized curve-unwind loss as backing while position health is checked at the index price and realized profits are paid at the vAMM fill price, an uncapped net open-interest imbalance — or a sweep across existing opposite-side open interest — lets realized profits exceed posted margins and drain vault custody below `L + P + S` (`H-1` / `M-1`).** To enforce the global cross-book curve-unwind bound across both sides of the book (blocking single-block sweeps, opposite-OI sweeps, 1-block gross-cap ratchets, and multi-block zero-arb swing sweeps while positions remain at initial margin `imrBps`) while also blocking centered 1-block `(B, B)` saturation (`M-1`) and pre-cap smaller-side overflow (`L-1`), `ClearingHouseViews.checkOpenInterestCaps` computes `side` directly as the **actually growing side** (`longOIAfter > longOIBefore ? longOIAfter : (shortOIAfter > shortOIBefore ? shortOIAfter : 0)` when `maxNetOI != 0`, else `0`) and requires `_towardIndex` whenever `gross > maxGrossOI` **OR** `(side > maxNetOI && 2 * side > maxGrossOI)`, capping non-toward opens at `T = max(floor(G / 2), C)` while preserving toward-index arbitrage up to `B = floor((G + C) / 2) <= M` and enforcing `2 * side <= G + C` on the growing side directly (so on any pre-cap legacy market with `L > M`, growing the smaller side past `B` also reverts `ExceedsMaxGrossOI()`). Every market **must** configure `G + C <= 2 * M` where `M = floor(X0 * (r - 1) / (r + 1))`, `r = sqrt((10_000 + imrBps) / (10_000 + liqPenaltyBps))`, and `X0 = reserveBase + totalLongOI - totalShortOI` — by default `C = maxNetOI = floor(2 * M / 3)` paired with `G = maxGrossOI = 2 * C` (`T = C`) via `script/SafeOiCaps.sol`. Under default caps starting from `(C, C)`, `B - C` (`= floor(C / 2)`) is available initially on each side (on the 10%/2% `X0 = 1000` fixture: `M = 18.874646269279064341`, `C = 12.583097512852709560`, `G = 25.166195025705419120`, `B = 18.874646269279064340`, `B - C = 6.291548756426354780`), and remaining per-side custody headroom is path-dependent: `R_L = max(0, B - L)` on the long side and `R_S = max(0, B - S)` on the short side. `R_L` and `R_S` are **upper bounds on custody headroom** (NOT unconditional executable trade size — actual opens are also subject to net cap `C`, toward-index direction once `gross > G` or `(side > C and 2 * side > G)`, no-crossing, and execution constraints); returning to a centered mark does **not** replenish consumed capacity (`max(0, B - C - abs(n))` held only for a single one-way move from `(C, C)`). Distinguish the active new-open **mark-tracking band** at `±C` starting from zero net OI with unoccupied gross headroom — on a balanced market at `(C, C)`, only `B - C` (`= floor(C / 2)`) of initial per-side headroom remains, NOT the full `±C` band — from the worst-case **`±M` curve envelope** reachable via closes/liquidations or custom `(M, M)` caps: e.g., Sepolia H100 `10,000` base @ 10% IMR / 2% penalty: exact `M = 188746462692790643415` (`~188.75e18`), `C = 125830975128527095610` (`~125.83e18`), `G = 251661950257054191220` (`~251.66e18`), `B - C ≈ 62.92e18`, zero-OI tracking band `[-2.47%, +2.56%]` / `±M` curve envelope `[-3.67%, +3.88%]`; Sepolia batch `10,000` base @ 10% IMR / 2.5% penalty: exact `M = 176525578729315976352` (`~176.53e18`), `C = 117683719152877317568` (`~117.68e18`), `G = 235367438305754635136` (`~235.37e18`), `B - C ≈ 58.84e18`, zero-OI tracking band `[-2.31%, +2.40%]` / `±M` curve envelope `[-3.44%, +3.63%]`; `ClearingHouseViews.removeMargin` also floors short-side `imrPrice` at `max(mark, index, entryPriceX18)`. **Accepted V1 single-curve design boundary (`M-1`, see Known Design Trade-Offs item 8):** (i) remaining per-side custody headroom is `R_L = max(0, B - L)` and `R_S = max(0, B - S)` (path-dependent upper bounds, never replenished simply by returning the mark to center); (ii) repeated alternating small index moves (e.g., `0.05%` x 26 round trips, `0.1%` x 13 round trips, or `0.5%` x 3 round trips (two index updates each) on default 10% IMR / 2% penalty / `X0 = 1000` parameters) while existing holders remain open can fill both sides to `(B, B)`, blocking all new opens (including toward-index arbitrage) until positions close or are liquidated while funding accrues on the mark-index gap (the one-side OI bound `B <= M` holds, which keeps custody solvent while open positions retain initial margin (`imrBps`) — note that sustained funding in a saturated market can still erode margins below IMR — and closes/reductions/liquidations remain unconditionally exempt from OI caps); (iii) custom `(M, M)` and depeg `(safeNet, safeNet)` cap profiles have `T = C = B` (zero extra arb reserve above `T`); and (iv) holding fees (`MAX_HOLDING_FEE_BPS_PER_YEAR = 10_000` = 100% APR) do **not** economically outweigh a persistent 2% index gap (~268% APR break-even on attacker gross OI). **Saturation monitoring & response runbook (`M-1`):** monitor `L / B` and `S / B` with alerts when either side exceeds `C` and at `90%` of `B`; if a market saturates toward `(B, B)`, reduce `kFunding` / `frMax` via `vAMM.setParams`, optionally enforce the trader allowlist (`setAllowlistEnforced(true)`), or list a replacement market; **NEVER** raise OI caps past `G + C <= 2 * M`. Discrete vAMM quote-reserve `ceil`/`floor` truncation introduces at most `~1e-19` relative sub-wei rounding at the endpoint (absorbed by integer cap truncation / fees). Operators who want tighter caps covering funding erosion down to maintenance margin (`mmrBps`) can substitute `mmrBps` in place of `imrBps` at the cost of a narrower mark-tracking band — note this does **not** leave zero residual gap, because holding fees or an owed penalty share taken from a sibling's margin can still reduce a profitable position's margin further. **Pre-existing OI & upgrades (`L-1`):** `max(L, S) <= M` is **not** retroactively enforced on pre-existing open interest before caps are tightened; existing live markets upgraded from legacy `4x` gross caps must reconcile caps immediately (`SafeOiCaps.reconcileSafeOiCaps`), operators must require strictly **zero open interest** (`totalLongOI == 0 && totalShortOI == 0`) before raising `imrBps` with recalculated caps or loosening caps (and before reducing `x0`), and `UpgradeClearingHouse` emits non-reverting readiness warnings when live OI exceeds `M` or CH/vAMM OI mismatches exist (readiness warnings do not abort an executed upgrade and do not pause the market; a market whose safe caps cannot be computed is skipped with a warning, and after an executed upgrade caps are not adjusted if current caps cannot be read; in the `!chDone` branch — when the broadcaster does not own `ClearingHouse` or every listed market's `vAMM` — the script may already have upgraded any `vAMM`s owned by the broadcaster and prints calldata for unowned vAMMs and for the `ClearingHouse` (even if the broadcaster owns `ClearingHouse`), leaving the `ClearingHouse` upgrade pending; the operator must keep any warned market restricted until live OI `<= M` and `SafeOiCaps.requireSafeOiCaps` passes). Note that voluntary closes and liquidations are uncapped and can temporarily leave `|netOI| > maxNetOI`, and IMR is checked at opens/margin-removals rather than continuously maintained. Note also that after a funding shortfall with an open loser whose winner was already paid (see the wipe-out reopen runbook / `R5-L-4`), the funding pot can temporarily exceed held vault tokens (`T < L + P + S`) until the open loser is liquidated or the custody deficit is covered via `coverWipeoutHole` (which works **only before reopen**, while `wipedOut[token] == true`; `reclaimVaultExcess` works **only after reopen** once open interest is zero across every market of that quote token).

Residual: a receiver liquidated while it still holds an unpaid claim — **an already-payable funding claim sitting in a closed market** (`R6-L-2`), or **already-accrued payable funding earned in an open same-quote sibling market whose index oracle is currently unreadable** (`L-3`) — keeps the claim/credit although the insurance fund (and funding surplus / depositors via pro-rata vault socialization once the insurance fund is empty) covered its shortfall. For closed markets, `ClearingHouseFunding.settleAccountFunding` visits only `_userActiveMarkets[account]` plus the liquidated market (and a full close removes a market from `_userActiveMarkets`), so a liquidation skips a payable claim sitting in a closed market and lets the bankrupt account collect and withdraw it via `settleFunding(closedMarketId, account)` afterwards (unless voided by a later epoch roll). For an **open** same-quote sibling market whose index oracle is currently unreadable (`L-3`), `ClearingHouseFunding._settleFundingInternal` returns early for that unreadable-index market before crediting already-accrued payable funding earned before the outage (while `settleAccountFunding` continues settling other active markets), so a liquidation on another same-quote market does not credit that earned funding first — the insurance fund (and surplus/depositors once empty) covers up to `min(shortfall, payableFunding)`, and the account can collect that credit once the second index recovers (unless a wipe-out epoch roll clears it first). In all three cases the double coverage is bounded by `min(shortfall, claim/payableFunding)` and requires a real bankruptcy at a bounded fill. **Liquidation keepers should call `settleFunding(closedMarketId, account)` for any closed market holding a payable claim before calling `liquidate`; unlike closed-market claims, keepers cannot pre-settle an open market while its index is down.**

A payer that nobody has settled has no recorded debt yet: its debit is still inside its own balance, which it cannot withdraw or open new exposure against without the settlement that charges it (closing another same-quote market during that sibling market's index outage remains subject to `checkCloseFill` and ordinary close checks, because `ClearingHouseFunding._settleFundingInternal` returns early for any open market whose index cannot be read while `settleAccountFunding` continues settling other active markets — skipping both payers' pending debits and receivers' already-accrued payable funding credits on the unreadable-index market, `L-3`; a full close with an outstanding protocol share can still revert with `PenaltyShareNotCovered` while the sibling's loss cannot be measured). `settleFunding(marketId, account)` is permissionless, so a receiver waiting for its claim, a liquidation keeper or the funding keeper can settle a payer; a liquidation does it as its first step.

**Oracle outages and setting changes**: funding and the holding fee accrue only over time in which the market is unpaused (`vAMM._pendingFunding` / `_pokeFundingInternal`), the quote token is not wiped out (`vAMM._fundingSegments` / `_quoteLiveSeconds` — noting that at a wipe-out reopen via `CollateralVault.setPause` / `ClearingHouse.pokeQuoteMarkets`, the funding clock of markets without open interest is NOT updated, so their next funding update can count up to one hour of the wipe-out, though no position pays for it), and both the quote token's price and the market's index were readable — subject to two known edge cases: (1) if a Chainlink feed call itself reverts (rather than simply going silent), or an index oracle stops answering while its history still reports the current entry as readable, up to 1 hour (`MAX_FUNDING_ELAPSED`) of pre-outage funding can be dropped and/or outage time can be charged without opening a liquidation reaction window (and when `priceStalePeriods[symbol] != 0` and a nonzero `feedPhase` was recorded while the price feed call reverts, `Oracle._resumeTime` returns `block.timestamp`, so `recordPriceResume` starts the 30-minute window at the **call timestamp** rather than at recovery time — calling it more than 30 minutes before recovery expires before recovery and has no effect; for a reverting sequencer uptime feed, no public call opens a window, only an owner feed replacement during the outage does; `I-1` / earlier `I-15`); and (2) the Chainlink pre-round-1 phase-bridging condition below. At each accrual the vAMM counts those seconds since its last accrual, accrues them (one hour at most) and moves its clock past the rest, so for normal silent/stale feeds it does not matter where in the interval an outage lay, how many there were, or whether the last one is over: a settlement during an outage accrues the readable time before it, and the first settlement after a recovery accrues only the time since the price came back. The vAMM's `current*` views count the same seconds.

- *Quote price.* `Oracle.priceLiveSeconds(symbol, from, to, cap)` (and strictly descending, non-overlapping batch `priceLiveSecondsBatch`) reads the history from the feeds in a **single-pass descending streaming engine** across all stretches: it walks the price feed's rounds back from the latest (a round is readable from its `updatedAt` for the stale period at most, until the next round lands, unless its answer is non-positive, incomplete or at that phase's aggregator bounds) and the sequencer uptime feed's status rounds (down, or up for less than the grace period, blocks the price). Each moment is classified under the settings in force at that moment: every change of a symbol's feed or stale period (zero included) and of the uptime feed is recorded with its time (`Oracle.feedEpochs`, `Oracle.uptimeEpochs`), so a change never reclassifies the time before it and no settlement is needed in the transaction that makes it. `Oracle.priceUnavailableSince` reports the start of the current unreadable period from the same history (which can be earlier than the actual outage when a Chainlink phase upgrade has not yet been acknowledged). Across Chainlink aggregator phase upgrades (including Arbitrum One aggregators that restrict direct reads), the oracle locates historical phase ends strictly through the proxy's `getRoundData` (bounded exponential + binary search, assuming sequential round IDs with monotonic `updatedAt`) and enforces per-phase answer bounds via `Oracle._answerBoundsForPhase` / `phaseAggregators(phase)` (proxies without `phaseAggregators` fall back to the live aggregator's `minAnswer`/`maxAnswer` limits; standard Chainlink proxies expose `phaseAggregators`, and `Oracle._readAggBounds` uses bounded 32-byte low-level `staticcall`s via `_readAggBoundWord`, cleanly rejecting codeless aggregators, non-32-byte returns, and non-`int192` bounds as unreadable `broken = true` with zero credit, `I-14`). For an adjacent upgrade (`phase == prev + 1`), the pre-acknowledgement ambiguity window credits only seconds readable on **both** phases (with the newer phase vouching for pre-round-1 seconds only if round 1 was actually read — this pre-round-1 phase bridging assumes a Chainlink proxy never switches to a new aggregator that has zero historical rounds yet; if it did, the gap before round 1 could be charged up to 1 hour, whereas real Arbitrum One upgrades pushed round 1 39–364 hours before switching). **Until the phase upgrade is acknowledged (via `Oracle.recordPriceResume` or an owner `setPriceFeed` / `setPriceStalePeriodForToken` call via `Oracle.keepsPriceRecovery` on feed replacement or while the price is readable after the change), once the old aggregator has been silent longer than the stale period, funding and holding-fee accrual stops completely (0 live seconds) for all markets using that quote token even though `getPrice` still works, and settlements advance the clock so that lost time never comes back.** Skipped intermediate unacknowledged phases (`phase > prev + 1`) credit 0 across the uncertain interval and resume normal traversal at the prior observed phase; if the history search cannot locate a middle phase end (`_findPhaseEnd` fails or hits a broken phase), the search stops at that middle phase and can drop up to 1 hour of funding (`R5-I-12`). The sequencer uptime history walk stops conservatively at round 1 of the current phase without fabricating earlier "up" time (Arbitrum One's uptime feed is currently phase 1, while the reaction window tracks sequencer phase upgrades). On the earliest/unphased feed where no prior phase exists, time before the oldest round seen counts as readable when that round is readable and as unreadable otherwise; time beyond the call-wide read budget (`SETTLE_MAX_PRICE_READS` = 256 price reads and `SETTLE_MAX_UPTIME_READS` = 256 uptime reads on settlement, or `PUBLISH_MAX_PRICE_READS` = 32 / `PUBLISH_MAX_UPTIME_READS` = 8 on `onIndexPublish` pokes, which defer cleanly and emit `FundingPublishDeferred` if exhausted; `RESUME_LOOKBACK_ROUNDS` = 256 is used by `priceResumedAt` and `priceLiveSeconds`) counts as unreadable. Because a cross-phase search can spend ~26–42 price reads (exceeding the 32-read `onIndexPublish` budget) and because funding/holding-fee accrual stops once the old phase goes stale, operators should acknowledge phase upgrades promptly (`recordPriceResume`, automated via view-gated pre-checks in `script/FundingKeeper.s.sol` alongside `recordSequencerResume`) and settle often. Time before a symbol was first given a feed and a stale period counts as unreadable. **Arbitrum One USDC `1.05` `maxAnswer` (`L-4`):** Chainlink's current Arbitrum One USDC/USD phase-3 OCR2 aggregator enforces `maxAnswer = 1.05` USD — the aggregator rejects reports above `1.05` (so the feed ages out as stale) and `Oracle.sol` rejects answers at the bound, halting closes and liquidations until price falls below `1.05` or the owner switches feeds (both triggering the 30-minute liquidation reaction window). Operators should pre-vet a fallback USDC feed without the `1.05` cap.
- *Index.* Every live index publish (a non-superseded `CuOracle` reveal, a `MultiAssetOracle` update, or an `UpdatableETHOracle` update) first calls `MarketRegistry.onIndexPublish`, which pokes each listed market reading that publisher and asset (`vAMM.onIndexPublish`), and only then makes the new price visible (a superseded `CuOracle` cross-slot reveal does not publish a new price and does not trigger the publish hook). Each vAMM therefore accrues up to the publish at the price being replaced, so an accrual interval normally holds one index value. The interval's stretches come from the oracle's price list (`IOracleHistory.priceUpdateAt`: each update's arrival, for a `CuOracle` its reveal, its price, and `readableUntil`, the stamp plus the adapter's staleness bound): an update is current from its arrival to the next one's and counts only up to `readableUntil`, so a price that went stale, or arrived stale, counts nothing past that point. Within each stretch only the seconds in which the quote token's price was readable count (computed across all stretches in one batch call, `priceLiveSecondsBatch`, with a shared call-wide read budget as described above), so for normal silent/stale feeds neither oracle's outage is charged (subject to the reverting-feed, stale-vs-history `I-15`, and Chainlink pre-round-1 phase-bridging exceptions above). A failed poke is recovered by the next accrual, which reads at most `MAX_INDEX_UPDATES_PER_ACCRUAL` (8) history entries newest first — 1 initial covering entry plus at most 7 subsequent **distinct timestamp seconds with an update** across **all** active publishers and anchor reveals **per accrual since the last successful clock advance** (`vAMM._accrueFunding` / `_accrueTo`; `MultiAssetOracle`, `UpdatableETHOracle`, and `CuOracle` history retains only the last price within each timestamp second, with same-second updates overwriting the current-second entry, so the limit of 8 caps distinct timestamp seconds with an update rather than raw update calls) — and leaves anything older uncharged, so the cost of an accrual does not grow with the number of publishes (note `I-8`: same-price refreshes are exempt from `CuOracle`'s per-publisher `minTimeInterval` reveal clock and scripts use a 1 s commit interval, so a single publisher can push past 8 distinct-second entries within seconds if `onIndexPublish` cannot finish — e.g. during a Chainlink phase upgrade — dropping earlier funding within the interval since the last successful clock advance, up to 1 hour if that gap spans an hour, even under a 30-minute keeper schedule). Each poke runs with `INDEX_POKE_GAS` (500,000) and a failing vAMM only emits `IndexPokeFailed`; a publish given too little gas for every listed market reverts ("Index poke gas") instead of skipping them. `MarketRegistry.addMarket` and `setOracle` only accept an index oracle that names its publisher and asset (`IIndexSource.indexSource`), lists its prices, and whose publisher names the registry (`marketRegistry()`, set with the publisher's `setMarketRegistry`); at most `MAX_INDEX_LISTENERS` (8) markets may read one publisher and asset. There is no per-bound tracking to configure, subject to the cadence and reveal-window bounds enforced at listing (`max(minTimeInterval, minCommitRevealDelay) + minCommitRevealDelay <= maxAge` and `2 * minCommitRevealDelay < min(handoverPriceBound(), maxAge / 2)` for `CuOracleAdapter` with non-zero `maxAge`; the `0 < maxAge <= 30 days` limit for `UpdatableETHOracle` is enforced by `UpdatableETHOracle.setMaxAge` itself, not at listing in `MarketRegistry`, and deployment/cutover scripts enforce the stricter `SafeOiCaps.requireSafeOracleCadence` hold margin below). Before listing, `IndexWiring.requireListable` (`script/IndexWiring.sol`) checks index-source identity, nonempty history, publisher-registry wiring, and listener capacity, while `MarketRegistry` enforces the applicable `CuOracle` cadence bounds on-chain (`marketRegistry()` is probed on the publisher, and `addMarket` calls `getPrice()` on the index oracle and checks live price + mark deviation).
- *Removing an index asset.* `CuOracle.removeAsset` and `MultiAssetOracle.removeAsset` revert while a market of the registry the oracle names reads the asset (`MarketRegistry.isOracleAssetRead`), and while the oracle names no registry; neither oracle can swap its registry while one of its markets reads it, and `CuOracle.setMarketRegistry` probes read-only `isOracleAssetRead(address(this), bytes32(0))` before storing the new registry address (`I-13`; it does not probe state-changing `onIndexPublish`). `MarketRegistry.addMarket` and `setOracle` only list an adapter whose oracle names the registry. To retire an asset, first move every market that reads it to another index with `MarketRegistry.setOracle`.
- *Replacing the vault's oracle.* `CollateralVault.setOracle` points the vault at another oracle contract, and a change of the quote token's oracle symbol points it at another symbol; neither history includes what the old one showed. Settle every market (`settleFunding(marketId, address(0))`) **before** (in the same transaction, ahead of) replacing the vault's oracle or changing a quote token's `oracleSymbol` — settling *after* instead of *before* reads only the new oracle/symbol and can charge up to 1 hour (`MAX_FUNDING_ELAPSED`) of a past outage.

An oracle read on trading, settlement, or view paths that fails while consuming more than half of the remaining gas (`gasleft() < gasBefore / 2`) is not taken for an outage: the call reverts (`OracleProbeOutOfGas()` in `ClearingHouse`, `Oracle_ProbeOutOfGas()` in `Oracle`, and `"probe out of gas"` in `vAMM`, including `vAMM.pauseSwaps(true)` and `vAMM.setOracle` when flushing funding while unpaused, plus `vAMM.pauseSwaps(false)` on a paused-to-unpaused transition, which probes the index directly via `_indexPrice()`). Both `vAMM` (`_indexPrice()`) and `ClearingHouse` (`ClearingHouseLogicBase._tryPrice`, `_drawSurplusMargin`, `ClearingHouseFunding._indexOracleLive`, and `ClearingHouse.addMargin`) use zero-allocation bounded 32-byte low-level `staticcall` probes (`0x98d5fdca`) on optional index-oracle reads so an index oracle returning fewer than 32 bytes (0 bytes or short returndata) is treated cleanly as an outage rather than reverting healthy sibling markets, while for successful returns of 32 bytes or more (including oversized returndata), only the first 32-byte word is copied and used (`I-5`; mandatory risk-price reads in `_getRiskPrice` remain strict; `vAMM.pauseSwaps(true)` and `vAMM.setOracle` flush funding while unpaused, `vAMM.pauseSwaps(false)` probes the index directly only on a paused-to-unpaused transition, and an already-paused `vAMM` skips the old-oracle funding flush — so on an already-paused `vAMM`, `MarketRegistry.setOracle` installs a working replacement oracle without flushing funding and `MarketRegistry.pauseMarket(marketId, false)` can then unpause (invoked through `MarketRegistry`, since only `MarketRegistry` can call `vAMM.setOracle` and `vAMM.pauseSwaps`), whereas an unpaused `vAMM` with a gas-burning custom index oracle blocks both `MarketRegistry.pauseMarket(marketId, true)` (`vAMM.pauseSwaps(true)`) and `MarketRegistry.setOracle` (`vAMM.setOracle`) and requires a `vAMM` upgrade — repository oracles cannot fail this way, `I-12`). Exceptions: a failed probe that consumes less than half of remaining gas is treated as an outage, `ClearingHouse.addMargin`'s own-index readability check uses that bounded low-level `staticcall` without `_probeGas`, and the admin oracle-swap readability check in `CollateralVault.setOracle` / `setCollateralParams` (`CollateralVault._preserveRecovery`, calling `_tryPrice` / `_staticUint` with `checkGas = false`) uses a silent staticcall, so admin oracle updates should be executed with ample gas (and verified on-chain) to avoid missing the 30-minute reaction window (`R6-I-6`).

---

## User Flows

### Complete Trading Flow
```solidity
// `deadline` is a unix timestamp the trader computes off-chain when signing (e.g. now + 5 minutes)
// and passes in as a constant. Never derive it on-chain from block.timestamp (in a router, vault or
// other wrapper): block.timestamp is read at execution, so such a deadline always lies in the future
// and gives no protection against late inclusion.

// 1. Approve collateral (CollateralVault is spender for deposit). During an active quote-token
//    wipe-out, for positions passing maintenance health checks (equity >= MMR), a pure reduction
//    whose realized loss exceeds the vault debit cap (via closePosition or openPosition) or a full
//    closePosition with unpaid funding debt exceeding the vault debit cap pulls the remainder
//    directly from the trader's wallet (positions with equity < MMR revert with PositionLiquidatable
//    on closePosition or HasLiquidatablePosition on openPosition instead; unpaid funding debt can
//    only be exited via a full closePosition, as openPosition reverts with HasLiquidatablePosition()),
//    requiring approval to ClearingHouse as spender:
//    IERC20(usdc).approve(address(clearingHouse), amount);
IERC20(usdc).approve(address(vault), amount);

// 2. Deposit collateral (goes to vault balance). While the trader allowlist is enforced, a
//    first-time depositor must be allowlisted (setAllowedTraders) to deposit and open a position
//    (an unlisted wallet may only deposit a quote token in which it already holds an active open
//    position; see ClearingHouse.deposit)
clearingHouse.deposit(usdc, amount);

// 3. Open position (long 10 units, spending at most 50 quote, trade fee included, and only if
//    executed by `deadline`); IMR is reserved from free collateral
clearingHouse.openPosition(marketId, true, 10e18, 50e18, deadline);

// 4. Optionally add margin to the open position
clearingHouse.addMargin(marketId, marginAmount);

// ... time passes, funding accrues ...

// 5. Optionally remove margin from the still-open position back to the vault balance (only what
//    the position does not need for its IMR; reverts otherwise)
clearingHouse.removeMargin(marketId, excessMargin);

// 6. Close position (receiving at least 40 quote, net of the trade fee, by its own off-chain
//    `closeDeadline`); a full close returns the position's margin and realized PnL to the vault
//    balance, so no removeMargin is needed (or possible) afterwards
clearingHouse.closePosition(marketId, 10e18, 40e18, closeDeadline);

// 7. Withdraw from vault (leaves reserved margin and owed penalty units backed and verifies no
//    same-quote position is liquidatable). Note:
//    - While ANY open market's index oracle is unreadable/stale for an account, `ClearingHouse.withdraw`
//      reverts for ALL withdrawals of that market's quote token — even 1 wei of free collateral above
//      margin — and that position cannot be closed until the index recovers (other quote tokens are
//      unaffected; `I-2`).
//    - Conversely, unlike `removeMargin` (which is blocked), `withdraw` remains open during the
//      30-minute post-outage liquidation reaction window (once indices are readable) and during
//      market pauses, allowing a trader whose positions stay above maintenance margin to withdraw
//      free collateral above reserved margin; if price subsequently moves further adversely before
//      liquidations resume, the insurance fund (and then depositors) bears any resulting shortfall
//      (see `R6-L-1`).
clearingHouse.withdraw(usdc, totalAmount);
```

### Liquidation Flow
```solidity
// Liquidator (must be whitelisted) monitors positions
bool canLiquidate = clearingHouse.isLiquidatable(user, marketId);

if (canLiquidate) {
    // Execute liquidation
    clearingHouse.liquidate(user, marketId, size, amountLimit);
    // Keeper share: half of the penalty's token units, paid in this call only from the balance left
    // after the position's loss and what the account's other positions on the quote token need.
    // What that cannot pay is forgiven; if a same-quote sibling's index cannot be read, nothing is
    // paid. Nothing is ever owed to the keeper later.
}
```

---

## Risk Parameters

| Parameter | Description | Typical Value | Max Leverage |
|-----------|-------------|---------------|--------------|
| `imrBps` | Initial Margin Requirement | 1000 (10%) | 10x |
| `mmrBps` | Maintenance Margin Requirement | 500 (5%) | Liquidation at 5% |
| `liquidationPenaltyBps` | Penalty on liquidation | 250 (2.5%) | - |
| `penaltyCap` | Maximum penalty in quote token value (1e18 WAD, not USD) for all liquidations of a position between two trades of its owner while the cap is unchanged — plus up to 1 raw quote unit per settled recovery across repeated partial liquidations, because WAD-to-unit conversion rounds up cumulatively within an episode when each liquidation is charged and each episode end while the position is healthy restarts that count (`I-3`; `0` disables the absolute penalty cap; when `> 0`, limits the upward-rounded percentage penalty to the incremental pro-rata cap allocated to the filled size, using the cap in force when each call runs, see liquidation step 4) | 1000e18 (1000 quote units) | - |
| `maxPositionSize` | Maximum position per user | 0 (unlimited) | - |
| `minPositionSize` | Minimum position size | 1e18 (1 unit) | Prevents dust |

---

## Fee Structure

### Trading Fees
- Charged on every voluntary position open/close, **except** liquidations (which pay no trade fee, paying only the liquidation penalty) and pure reductions (partial or full closes, or reducing `openPosition` calls without a flip) during an active quote-token wipe-out (`ClearingHouseLogic.sol`)
- Calculated: `|quote exchanged in the fill| * feeBps / 10000`, rounded up, using the market's feeBps
- Typical: 20 bps (0.2%)
- The vAMM swap fee is fixed at 0: a fee kept in the virtual reserves would drift the mark
  and leave USDC in the vault that no account owns
- Precision: Uses `mulDivRoundingUp` for low-decimal tokens

### Holding Fee
- Optional per market, set by the owner with `setHoldingFeeRate(marketId, rateBpsPerYear)` (0 = off,
  at most 10,000 = 100% a year); a change applies from the moment it is set
- Every open position pays `|size| * rate * (integral of indexPrice over time)` at each funding settlement, so a
  delta-neutral pair parked on the gross OI cap pays for the capacity it blocks
- Charged after funding, up to the position's margin plus free collateral, and booked to the market's
  fee router like a trade fee (pushed by `sweepFees`); without a router it goes to the funding
  surplus. What the balance cannot pay is carried as funding debt (the position becomes liquidatable)
  and, when later settled, can be booked as `fundingSurplus` within `_bookPot` limits (it does not
  go straight to the `InsuranceFund`)
- The fee runs on the vAMM's funding clock, weighted by the index (`vAMM.liveIndexSeconds`): each live
  second is priced at the index current in it, the same stretches and prices funding uses, so the fee
  per unit of base tracks the rate times the index integrated over time. Settlement frequency can
  still slightly affect WAD accrual due to integer floor truncation per index update
  (`ClearingHouseLogicBase._holdingFeeGrowth`) and upward per-position rounding
  (`ClearingHouseLogicBase._holdingFeeAccrued`, negligible dust; see Known Design Trade-Offs item 5),
  and **after a socialized loss cut (`lossIndex < 1e27`), what the account actually pays can also
  vary with settlement frequency** by up to 1 raw unit per charge due to vault share rounding.
  It is charged for exactly the seconds funding accrues. Time in which funding is skipped (market paused, quote token wiped out, or a normal silent/stale quote or index oracle outage)
  is not charged, the live time before a pause, wipe-out, or normal outage still is (subject to the same reverting-feed, stale-vs-history `I-15`, and Chainlink pre-round-1 phase-bridging exceptions as funding; see "Oracle outages and setting changes"), and a gap no settlement
  observes counts at most one hour (`MAX_FUNDING_ELAPSED`) and at most 8 history entries per accrual
  since the last successful clock advance (`vAMM.MAX_INDEX_UPDATES_PER_ACCRUAL` in
  `vAMM._accrueFunding` / `_accrueTo`: 1 initial covering entry plus at most 7 subsequent
  distinct timestamp seconds with an update, since oracle history retains only the last price
  within each timestamp second),
  so the funding keeper's 30-minute cadence keeps gaps within the 1-hour cap but does **not** alone
  guarantee complete accrual if `> 7` distinct-second index updates occur since the last successful clock advance. A rate change first brings the market's funding
  clock up to now, so for normal outages it charges no paused or outage time at the old rate
- The pending fee counts in `isLiquidatable` and `getMarginRatio` like pending funding

### Fee Distribution
```
Trade Fee (100%)
    |
    +-- Insurance Fund (tradeToFundBps, e.g., 50%)
    |
    +-- Treasury (remainder, e.g., 50%)
```

### Liquidation Fees
```
Liquidation Penalty
    |
    +-- Liquidator (50%, subject to collection limits)
    |
    +-- Remaining (50%; booked as owed on ordinary partial liquidations, waived
         |           with routeUnits = 0 on partial liquidations during an active
         |           quote-token wipe-out after computing the liquidator share)
         |
         +-- Insurance Fund (liqToFundBps portion)
         |
         +-- Treasury (remainder)
```

---

## Oracle System

### CuOracle.sol
**Purpose**: Commit-reveal oracle for GPU prices (hides the price during the commit phase and stamps freshness at commit time; note that commit-reveal does **not** prevent reveal-transaction front-running because the revealed price is passed as a plain argument to `updatePrices` and takes effect in that same transaction).

**Flow**:
1. The owner (while its levers are live), the accepted `anchorPublisher` (no `grantRole` needed), or a
   publisher granted with `grantRole` commits:
   `commitPrice(bytes32 assetId, bytes32 commitHash, uint256 deadline)` where
   `commitHash = keccak256(abi.encodePacked(price, nonce))` (nonce a non-zero bytes32) and
   `deadline` is the latest `block.timestamp` at which the commitment may be mined (reverts with
   `DeadlineExpired` if exceeded, preventing stale mempool commits from being stamped fresh). In a
   handover window the anchor publisher commits to a slot of its own (below).
2. Wait minimum delay
3. The commit's maker, or an anchor setter (the owner while its levers are live, and the
   `anchorPublisher` — unless it is an unconfirmed inherited anchor — which outside a handover window
   may also reveal another party's commitment)
   reveals: `updatePrices(assetId, price, nonce)`. In a handover window only the maker reveals a
   publisher's commitment, and the anchor publisher reveals only its own slot.
   > **Operational requirement for signed owner/anchor reveals (`L-2`):** The commitment hash binds
   > only `(price, nonce)` (not maker, asset, or timestamp), `updatePrices` has no deadline, and
   > outside a handover window the owner or confirmed anchor publisher may reveal a commitment
   > submitted by any maker without price-band checks. Therefore, if a signed owner/anchor reveal
   > transaction (e.g., a pre-signed Safe transaction) remains executable after its commitment expires
   > or is replaced, an ordinary publisher can re-commit the old commitment hash as fresh (even
   > without knowing the price) and execution of that stale signed reveal would publish an
   > out-of-band price and move `ownerAnchorPrices` (not possible during a handover window, where
   > only the maker can reveal). **Never leave stale signed `updatePrices` multisig transactions
   > executable** — invalidate/consume the multisig nonce immediately whenever a commitment expires
   > or is superseded; a fresh commit/reveal only corrects the price afterwards and does not
   > invalidate the stale signed transaction unless it consumes the same nonce.

**Publisher bounds**: a publisher reveal (by anyone other than an anchor setter) must be within `maxPriceMoveBps` (default 190 = 1.9%, within the 194 bps short-side zero-shortfall bound at 5% MMR / 2% penalty)
of both the asset's last price and the anchor (`ownerAnchorPrices`), so chained publisher reveals
cannot compound. Only an anchor setter can set the first price or move beyond the band, and its reveal
re-centres the anchor: the owner while its levers are live, and the `anchorPublisher` (while not an
unconfirmed inherited anchor after a handover, below). After cutting
`maxPriceMoveBps` (to at or below the safe lower bound strictly above half of its previous value —
`b_new >= b_old / (2 - b_old)` on the downward edge, e.g. `> 101 bps` when cutting from `200 bps` —
under normal operation, or **even a small reduction** after a superseded handover anchor step has
moved the anchor without moving the live index), the owner (or anchor publisher) should reveal
a price to re-centre the anchor and last price, otherwise an existing gap between them can leave no
price that passes both band checks for publishers. Note that a single anchor publication can move
the live index by more than one band in five handover cases (`I-1`): (1) after `suspendPublisher`, the
suspended publisher's last price no longer bounds the anchor, so one anchor publication can move
the index by up to two bands (~387 bps at default 190 bps `maxPriceMoveBps`; ~396 bps at 194 bps);
(2) when the last price was written by a publisher whose role was **revoked before the handover
window** (lacking `allowedRoles`, so `_boundsAnchorStep` is false — up to ~2 bands, ~387 bps);
(3) when a price was revealed by a **suspended publisher during the current handover window**
after lockout lapsed (`_boundsAnchorStep` is false in that window; `_latestRevealer` bounds the
anchor again in any *subsequent* handover window once that publisher is no longer suspended,
closing the prior-window case without allowing a suspended writer to erase an honest publisher's
`_referencePrices`); (4) after a superseded anchor step moves
the anchor without moving `latestPrices`, the live index can sit up to two bands from the anchor
(allowing a single subsequent anchor publication to move the index by up to ~3 bands, e.g. 5.56%
downward or 5.85% upward at a 1.9% band), in which diverged state even a small cut of `maxPriceMoveBps` temporarily leaves no
dual-band overlap until the owner or anchor publisher re-centres the anchor; and (5) when the last
price was written by the current `anchorPublisher` acting as an ordinary publisher (whether before
accepting the anchor role or while already installed/inherited as `anchorPublisher` and holding
`allowedRoles`, up to ~2 bands, ~387 bps at default 190 bps `maxPriceMoveBps`, because
`_boundsAnchorStep` ignores `anchorPublisher`). Every supported asset must also be priced at least
once before starting an ownership handover, because a never-priced asset cannot receive a first price
during a handover window. The anchor
publisher takes two steps: the owner nominates it (`setAnchorPublisher`) and the nominee calls
`acceptAnchorPublisher()`, so a mistyped or unusable address never holds the role; the owner can
`removeAnchorPublisher()` at once (which also clears any pending nomination in
`pendingAnchorPublisher` and clears `anchorInherited`). A nomination is withdrawn when an ownership transfer starts or is
taken back, and naming, accepting, confirming and removing are frozen while a transfer is pending or cooling down.
After `acceptOwnership()` — and also when cancelling a pending ownership transfer (`I-2`, which sets
`anchorInherited = true` and `_anchorFromCancel = true`, permitting the outgoing owner to cancel and
restart during the 7-day cooldown while keeping the anchor bounded during cooldown) — any distinct
`anchorPublisher` (`anchorPublisher != address(0) && anchorPublisher != owner`)
is marked `anchorInherited = true` (`CuOracle.sol`): it remains bounded during any remaining handover
cooldown, and once the handover window / `handoverCooldownUntil` ends its unrestricted anchor rights stay inactive (reverting
`OnlyAllowedRole`, unless it independently holds `allowedRoles` as a banded publisher) and any
subsequent post-cooldown `transferOwnership` reverts (`AnchorPublisherRequired`) until the owner explicitly calls
`confirmAnchorPublisher(expected)` (once levers are live) or replaces it via `setAnchorPublisher` +
`acceptAnchorPublisher` (calling `removeAnchorPublisher()` clears `anchorInherited` and deactivates
the old anchor, while `transferOwnership` keeps reverting `AnchorPublisherRequired` until a new
anchor publisher other than the owner accepts). If the new owner accepts while a prior post-cancel
cooldown is still running (and is not the single cancelled pending owner whose acceptance ends that
cooldown), owner levers remain frozen until `handoverCooldownUntil` (up to 7 days), so the new owner
waits for cooldown expiry before confirming/removing the inherited anchor or starting another transfer.
**Simultaneous cooldown-expiry timing (`I-3`):** during a cancelled handover's 7-day cooldown the
inherited anchor publisher holds bounded handover rights; at cooldown expiry — provided no restarted
ownership transfer remains pending (`pendingOwner() == address(0)`) — those bounded rights
end (while its unrestricted anchor rights remain inactive pending `confirmAnchorPublisher`) in the
**exact same second** that any publisher it suspended (which may already have regained per-asset
commit/reveal access once per-asset lockout elapsed) regains full unsuspended status and the
owner's setters unfreeze — operators must therefore be ready to act promptly at cooldown expiry
(to confirm/replace the anchor or revoke a hostile publisher).

**Handover window**: the owner's own price rights freeze while a transfer is pending or cooling down,
but the anchor publisher's do not, so the index does not go stale in a handover as long as a publisher
keeps revealing or the anchor publisher refreshes it at least once per `maxAge - minCommitRevealDelay`
of the shortest adapter (below). In that window the anchor publisher is bounded:
- it commits and reveals in a slot of its own (`anchorCommitOf`), and only there: neither slot can
  overwrite the other's pending commitment, though if both slots commit overlapping prices and the
  older commit (`commitTime < latestPrices[assetId].lastUpdatedAt`) is revealed second, the stale
  reveal is superseded — it clears its slot and emits `PriceRevealSuperseded` without updating
  `latestPrices` or calling the publish hook — **except** three superseded-reveal cases that revert
  with `CommitExpired` instead: (1) during a handover window, a commit made before the window
  started (`commitTime < _handoverWindowStartedAt && commitTime < prevTime`), (2) an overlapping
  cross-slot reveal older than `handoverPriceBound()` (`block.timestamp > commitTime +
  handoverPriceBound()`), and (3) any commit expired under its snapshotted expiry (`commitExpiresAt` / `AnchorCommit.expiresAt`), live `maxCommitAge` (`block.timestamp > commitTime + maxCommitAge`), monotonic `_commitExpiredBefore` cutoff (updated inside `updateMaxCommitAge` so raising `maxCommitAge` after a prior decrease/expiry can never resurrect an expired commit, `I-16`), or rewinding its own slot (`commitTime < minCommitTime`). On the anchor
  slot a superseded reveal still attempts the handover anchor step non-revertingly if within bounds
  (so a timely publisher commit cannot suppress an eligible anchor move), **except** that
  `_tryHandoverAnchorStep` rejects the superseded step if moving `ownerAnchorPrices[assetId]` to
  `_price` would leave no price simultaneously within `maxPriceMoveBps` of both
  `latestPrices[assetId].price` and the new anchor (`hi - lo > mulDiv(lo, band, 10000) + mulDiv(hi,
  band, 10000)`): a superseded anchor step can narrow the dual-band overlap window (in the worst
  case down to a single valid price, e.g. `99.9639` between `98.1` and `101.9` at 1.9%), but can never make
  it empty; honest publishers clamping submissions to the dual-band overlap during a handover can
  refresh the index before `maxAge` provided the cadence settings leave both a healthy reveal margin
  `hold - minCommitRevealDelay` (comfortably above block/tx latency, e.g., `>= 60 s`) and `maxAge`
  well above `2 * max(minTimeInterval, minCommitRevealDelay) + hold + minCommitRevealDelay` plus
  tx-latency headroom (default `minCommitRevealDelay = 1 s`, `maxCommitAge = 3600 s`, `maxAge = 12 h`
  satisfy both: `hold - d = 61 s` meets the `>= 60 s` guidance, and `maxAge` exceeds its `65 s`
  cadence sum by orders of magnitude; see `L-1` below). Note that
  `SafeOiCaps.requireSafeOracleCadence` and `MultisigKeyCutover._requireCuOracleMaxAge` check
  `2 * max(minTimeInterval, minCommitRevealDelay) + hold + minCommitRevealDelay <= minAge` using the
  conservative `hold = min(2 * minCommitRevealDelay + 60s, handoverPriceBound() - minCommitRevealDelay)`
  without the on-chain `ceil(maxCommitAge / 2)` cap and without checking `hold - minCommitRevealDelay`
  against a reveal-latency margin, plus the handover lockout margins
  `minAge >= 2 * (HANDOVER_ANCHOR_STEP_INTERVAL + minCommitRevealDelay)` and
  `minAge >= 2 * (HANDOVER_ANCHOR_STEP_INTERVAL + hold)` — so passing those checks or the on-chain
  `max(interval, delay) + delay <= maxAge` check does **not** guarantee refresh under extreme
  non-default settings (`L-1`; `CuOracle` also enforces per-publisher commit/reveal clocks while
  `maxAge` is asset-wide, affecting late price-moving reveals, an evicted publisher's surviving
  commit clock, self-renewal without renewed eviction protection, and commitment abandonment near
  expiry; `minTimeInterval` is passed to the constructor with no built-in default, and testnet
  scripts set it to `1 s`). A superseded publisher reveal does not refresh `_lastPublisherPrices` (the
  half-band reference) or `_referencePrices`; consequently, a publisher whose reveals are always
  superseded during a handover stops imposing the half-band constraint after
  `HANDOVER_PUBLISHER_PRICE_TTL` (1 hour); the stored `_referencePrices` entry continues imposing
  the full-band constraint while its writer remains authorized and unsuspended (once overwritten by
  an anchor reveal, anchor drift up to `maxHandoverDriftBps` can proceed without a
  `PublisherSuspended` event; publishers should reveal as early as allowed after committing to avoid
  systematic supersession).
  The anchor slot is exempt from `minTimeInterval` (its reveals are limited by the step interval and
  the drift cap below, and its commitments reach no one else); the commit-reveal delay and expiry
  still apply;
- each of its reveals must be within `maxPriceMoveBps` of the current anchor, within
  `maxPriceMoveBps` of `_referencePrices[assetId]` when its revealer satisfies `_boundsAnchorStep`
  (`p != anchorPublisher && allowedRoles[p] && !_suspendedInWindow(p)` — excluding `anchorPublisher`
  itself even if it also holds `allowedRoles`, `I-2`), and within `maxPriceMoveBps` of
  `latestPrices[assetId].price` when `_latestRevealer[assetId]` satisfies `_boundsAnchorStep`
  (closing the prior-window suspended-writer `I-1` case once that publisher is no longer suspended);
  and, while an active non-suspended non-anchor publisher revealed (non-superseded) within
  `HANDOVER_PUBLISHER_PRICE_TTL` (1 hour), within half of `maxPriceMoveBps` of the latest
  non-suspended publisher price;
- the anchor moves at most once per `HANDOVER_ANCHOR_STEP_INTERVAL` (10 minutes, `anchorMovedAt`). A
  reveal at exactly the current anchor (a refresh) does not move it, so it is not a step: it is exempt
  from the interval and does not restart it (only reveals that change the anchor count), so it never
  lets a move come sooner. Refreshes keep the index fresh between steps whatever the markets' `maxAge`
  (with a 5-minute `maxAge` and a silent publisher, a refresh every few minutes); each is still subject
  to the commit-reveal delay, the `handoverPriceBound()` commitment age, the band and the half-band rule
  (a publisher that last revealed more than half a band from the anchor and then fell silent is
  suspended first, below, after which nothing it revealed bounds a refresh);
- the anchor stays within `maxHandoverDriftBps` (default 5000 = 50%, set by the active owner, frozen in
  a window and recorded in the cutover snapshot) of the anchor at the window's start
  (`handoverWindowAnchor`).

**Hostile or stuck publisher**: `revokeRole` is frozen in the window, so without a remedy a publisher
that keeps re-revealing a stale price within `HANDOVER_PUBLISHER_PRICE_TTL` would, through the half-band
rule, constrain every subsequent eligible anchor reveal to land within half a band of that price for the whole window (a 40% real fall never
followed, underwater positions never liquidatable). In a window the accepted anchor publisher may
therefore call `suspendPublisher(publisher)` (suspend only; nothing can be granted this way, and no one,
the suspended publisher included, can lift it). The suspension lasts until the window ends
(`suspendedInWindow`; a later window starts with none, and outside a window the owner manages the
publisher set as usual). A suspended publisher keeps its role and stays in `publisherCount`, its price
bounds the anchor publisher in no way (it is neither the last price an anchor publisher reveal is
checked against nor the half-band reference, and it does not replace an earlier non-suspended
publisher price there), and it cannot commit or reveal an asset (not even a commitment
made before the suspension) whenever the anchor publisher has revealed in the current handover window
(`_lastAnchorRevealWindow[_assetId] == handoverWindow`, whether that anchor reveal was published or
superseded) until `_lastAnchorCommitTime[_assetId] + handoverPriceBound()` (`publisherSuspended`).
That bound is `HANDOVER_PUBLISHER_PRICE_TTL` (1 hour) or
half of the smallest `maxAge` among the registry's markets reading the oracle (`minActiveMaxAge`, rounded down),
whichever is shorter, and in a window the anchor publisher cannot reveal a commitment older than it
(`CommitExpired`), so it cannot land pre-aged prices to hold the lockout while the index goes stale.
Because `_lastAnchorCommitTime[_assetId] <= latestPrices[_assetId].lastUpdatedAt`, the lockout never
outlives the freshness clock the adapters read: as soon as `block.timestamp >= _lastAnchorCommitTime[_assetId] + handoverPriceBound()` (or before any anchor reveal in the current window), the suspended publisher
may commit and reveal within the band again (its price still does not bound the anchor publisher, as
above).
The oracle and MarketRegistry keep `2 * minCommitRevealDelay < handoverPriceBound()` (see "CuOracle
cadence"), so the anchor publisher always has a reveal window longer than the delay, and, since the bound
is at most half of every such `maxAge`, the suspended publisher can land a fresh price within
`handoverPriceBound() + minCommitRevealDelay <= maxAge` of the last stamp, provided the publishers' slot is free for it by then (`L-3` & `I-16`):
- **Per-publisher commit & reveal clocks:** non-anchor commit spacing (`minTimeInterval`) is tracked
  **per asset generation and per publisher** (`_lastCommitByPublisher[assetId][gen][msg.sender]`),
  recorded on every non-anchor commit (including suspended live self-renewals), so a suspended
  publisher's commitment (whether a non-renewal commit or a live self-renewal) can never advance
  another publisher's `minTimeInterval` clock or skip its own `minTimeInterval` (its live slot shield
  against other non-anchor publishers is bounded by `_suspendedCommitHold()` and — on bounded adapters
  where `cachedMinAge != 0` — can be cleared against other publishers by the Round 11
  freshness-conditional Row 6 recommit guard in `CuOracle.commitPrice` when it is `_latestRevealer`
  recommitting within `hold` of its reveal and the evicted maker can still retake and reveal within
  `cachedMinAge`, below).
  Likewise, price-moving publisher reveals
  (`_price != latestPrices[assetId].price`) enforce `minTimeInterval` **per asset generation and
  per publisher** (`_lastRevealByPublisher[assetId][gen][msg.sender]`), closing the held-commit
  immediate-second-move bypass while exempting same-price freshness refreshes, active anchor-setter
  reveals (`_setsAnchor`; an unconfirmed inherited `anchorPublisher` publishing via ordinary
  `allowedRoles` outside a handover window does not satisfy `_setsAnchor` and is treated as an
  ordinary publisher), and superseded reveals (note that one oracle step is up to `190 bps` and two
  consecutive price-moving steps — whether by two distinct publishers under the per-publisher clock
  or by a single publisher when `minTimeInterval = 1 s` as in `DeploySepoliaH100` — are up to
  `384 bps` up or `373 bps` down).
- **Bounded-adapter slot shield, `ageCap`-bounded hold, freshness-conditional Row 6 recommit guard, extreme-cadence & unbounded-adapter limits (`L-1` / `I-1` / `I-16`):** dead commitments
  (`commitTimestamps < latestPrices.lastUpdatedAt`) and expired commitments (checked against
  snapshotted `slotExpiresAt` / `commitExpiresAt`, live `maxCommitAge`, and monotonic
  `_commitExpiredBefore`, so raising `maxCommitAge` can never resurrect an expired commitment,
  `I-16`) are immediately replaceable once unlocked. A re-admitted suspended publisher's live commit
  eviction shield is capped at `_suspendedCommitHold() = min(2 * minCommitRevealDelay + 60s, handoverPriceBound() - minCommitRevealDelay, ceil(maxCommitAge / 2))`
  (where `ageCap = (maxCommitAge + 1) / 2`) **unconditionally** (even when `minActiveMaxAge == 0`),
  whereas a non-suspended ordinary (non-anchor-setter) publisher's live commit eviction shield is
  capped at `_suspendedCommitHold()` only when `minActiveMaxAge != 0` (wired to a registry with
  bounded adapters). **Unbounded adapters (`maxAge == 0`, `I-1`):** when no listed market reads the
  oracle through a bounded (`maxAge != 0`) adapter, an ordinary publisher's commitment stays
  shielded until `slotExpiresAt` (`maxCommitAge`), so a publisher that reveals and immediately
  recommits each cycle can monopolize the commit slot indefinitely unless `maxAge != 0` is
  configured (all production markets must use bounded adapters). **Safe reveal margin (`hold - d`,
  `L-1`):** an honest maker can reveal after `d` (`minCommitRevealDelay`) and peers can evict after
  `hold`, leaving at most `hold - d` seconds safely shielded for reveal (potentially zero when Row 6
  clears the shield). Because
  `hold = min(2 * d + 60s, bound - d, ceil(maxCommitAge / 2))`, extreme non-default settings
  accepted by on-chain setters (e.g., `d = 1200 s, maxCommitAge = 2401 s` -> `hold - d = 1 s`, or
  `d = 1799 s, maxCommitAge = 7200 s` -> `hold - d = 2 s`) leave only 1–2 s to reveal (and even at
  `d = 1200 s, maxCommitAge = 3600 s`, `ageCap = 1800 s` reduces `hold - d` to `600 s`); current
  deployment script settings (`d = 1 s, maxCommitAge = 3600 s, maxAge = 12 h`) are unaffected
  (`hold = 62 s`, `hold - d = 61 s`). In both cases `_suspendedCommitHold()` bounds eviction
  protection only (how long a commitment can be revealed follows `commitExpiresAt` / `maxCommitAge`
  and continued publisher authorization, not `slotExpiresAt`), is never extended by ordinary
  self-renewal while live, and is revoked immediately if a fresh anchor reveal re-engages lockout
  (with the sole one-time post-lockout exception that a suspended publisher recommitting over its
  own pre-lockout leftover live commit anchors its hold once at
  `lockoutEnd = _lastAnchorCommitTime + handoverPriceBound()`). **Freshness-conditional Row 6
  recommit guard (`CuOracle.commitPrice`, `L-1`):** on bounded adapters (`cachedMinAge != 0`), an
  immediate recommit by the latest revealer (`maker == _latestRevealer[_assetId]` with
  `n > _priceUpdatesFrom[_assetId]` and `slotTs < revealedAt + hold`) clears `shielded = false`
  against other publishers across **both** `makerSuspendedInWindow` and `!_setsAnchor(maker)`
  branches **only when** the evicted maker could still retake after
  `next = max(block.timestamp + hold, _lastCommitByPublisher[_assetId][gen][maker] + minTimeInterval)`
  and reveal within `cachedMinAge` (`next + minCommitRevealDelay - latestPrices[_assetId].lastUpdatedAt <= cachedMinAge`),
  while preserving single-live-publisher liveness (when peers are offline), active anchor-setter
  (`_setsAnchor`) shield (an unconfirmed inherited `anchorPublisher` committing via ordinary
  `allowedRoles` outside a handover window does not satisfy `_setsAnchor` and is treated as an
  ordinary publisher), and unbounded-adapter (`cachedMinAge == 0`) behavior. **Known Row 6 &
  cadence limits (`L-1`):** Row 6 does **not** prevent every slot monopoly or every late
  replacement, and `SafeOiCaps.requireSafeOracleCadence` does **not** guarantee refresh under
  extreme settings:
  (a) the freshness check permits replacement down to the exact final second of `cachedMinAge` with
  no extra tx-latency reserve, so with tight cadences and non-zero tx delay a late replacement can
  still cause brief staleness;
  (b) if a malicious/failing publisher reveals in the final second of `maxAge` and immediately
  recommits, recovery cannot fit within `cachedMinAge`, so Row 6 keeps the shield until `hold`
  elapses;
  (c) `SafeOiCaps.requireSafeOracleCadence` checks the conservative `min(2 * d + 60, bound - d)`
  without the `ceil(maxCommitAge / 2)` cap and does not check `hold - d` against a reveal-latency
  margin; and
  (d) additionally, an abandoned commitment can still make a bounded adapter go stale if `maxAge`
  lacks headroom or if an active anchor setter (`_setsAnchor`, i.e. the active owner or a confirmed
  `anchorPublisher`) abandons a commitment outside a handover (it retains the full `maxCommitAge`
  shield); two colluding publishers alternating can still take turns starting new
  `_suspendedCommitHold()` holds; an intervening published owner/anchor reveal resets
  `_latestRevealer`; after a superseded anchor reveal, `postLockoutReset` can advance `slotTs` to
  `lockoutEnd = _lastAnchorCommitTime + cachedBound`, re-shielding a suspended maker's commit once
  `lockoutEnd >= lastRevAt + hold`; and publishers **cannot be revoked during a handover window**
  (outside a handover the owner can revoke them; inside a handover the anchor publisher can suspend
  them).
  **Operational cadence guidance (`L-1`):** always keep
  `min(2 * d + 60, bound - d, ceil(maxCommitAge / 2)) - d` comfortably above block/tx latency
  (e.g., `>= 60 s`) and keep `maxAge` well above `2 * max(minTimeInterval, d) + hold + d` plus
  tx-latency headroom (default `d = 1 s`, `maxCommitAge = 3600 s`, `maxAge = 12 h` satisfy both:
  `hold - d = 61 s` meets the `>= 60 s` guidance, and `maxAge` exceeds its `65 s` cadence sum by
  orders of magnitude).
  Outside a handover window, an active anchor-setter (`_setsAnchor`) pending commit — i.e., the active
  owner or a confirmed `anchorPublisher`, whereas an unconfirmed inherited `anchorPublisher`
  committing via ordinary `allowedRoles` outside a handover window does not satisfy `_setsAnchor` and
  is treated as an ordinary publisher — retains its full `maxCommitAge` /
  `slotExpiresAt` shield (inside a handover window, the anchor publisher uses its own separate
  `anchorCommitOf` slot, and any shared-slot commit left by a maker lacking `allowedRoles` is not
  live).

So the anchor publisher cannot keep a market's index stale by suspending
and stalling (nor by a superseded anchor reveal, because `_tryHandoverAnchorStep` rejects any move
that would empty the dual-band overlap window with `latestPrices[assetId].price`; publishers should
clamp to the dual-band overlap when the window narrows during handover, and operators must keep
both `hold - d` comfortably above tx latency [e.g. `>= 60 s`] and `maxAge` well above
`2 * max(minTimeInterval, d) + hold + d` plus tx-latency headroom — see `L-1` above; the default
script settings `minTimeInterval = 1 s`, `d = 1 s`, `maxCommitAge = 3600 s`, `maxAge = 12 h`
satisfy both: `hold - d = 61 s` meets the `>= 60 s` guidance, and `maxAge` exceeds its `65 s`
cadence sum by orders of magnitude), and a silent or
stalling publisher cannot either while the anchor publisher refreshes at least once per `maxAge -
minCommitRevealDelay` (above). `handoverPriceBound()` is read live, so a registry
`MARKET_ADMIN_ROLE` holder (not frozen by the oracle's handover) pointing a market with a shorter
`maxAge` at the oracle shortens `handoverPriceBound()` mid-window for **all** assets on that
`CuOracle`: that lets a suspended publisher back in sooner, **and can also slow or expire the anchor
publisher** because each anchor reveal must land within `handoverPriceBound()` of its commit. **Adapter `maxAge` requirements for handover lockout and cadence (`MultisigKeyCutover._requireCuOracleMaxAge`):** bounded adapters (`minAge = minActiveMaxAge != 0`) reading a `CuOracle` must satisfy all three margins enforced by `MultisigKeyCutover._requireCuOracleMaxAge`:
`minAge >= 2 * (HANDOVER_ANCHOR_STEP_INTERVAL + minCommitRevealDelay)`,
`minAge >= 2 * (HANDOVER_ANCHOR_STEP_INTERVAL + hold)` (late-reveal handover margin), and
`2 * max(minTimeInterval, minCommitRevealDelay) + hold + minCommitRevealDelay <= minAge`
(eviction-hold cadence margin; 12 hours in the deployment scripts). Because `publisherSuspended` uses
strict `<` and suspended-publisher lockout expires relative to **commit time**
(`_lastAnchorCommitTime + handoverPriceBound()`), exact equality on `minAge == 2 * (step + delay)`
leaves zero margin at the next step timestamp (lockout ends right when the next step becomes
eligible) and a late anchor reveal shortens remaining lockout further (`minAge >= 2 * (HANDOVER_ANCHOR_STEP_INTERVAL + hold)`
buffers reveals delayed up to `hold`, whereas a longer delay requires an earlier refresh
before `_lastAnchorCommitTime + handoverPriceBound()`). If a shorter `maxAge` is ever used (for
example `<= 20 minutes`), `handoverPriceBound() = min(1 hour, minActiveMaxAge / 2)` shortens the
lockout for every asset on that `CuOracle` so the lockout can expire before the next step, allowing
a suspended publisher to re-enter and overwrite the index within its band; in that configuration, the
anchor publisher **must refresh before `_lastAnchorCommitTime + handoverPriceBound()`** (counted from
commit time) to keep a suspended publisher locked out.
With all three `MultisigKeyCutover._requireCuOracleMaxAge` margins satisfied and timely reveals (or
refreshes before `_lastAnchorCommitTime + handoverPriceBound()`), the anchor publisher's reveals stay the index (`latestPrices`, read by
the adapters) and stay bounded by one band per interval and the drift cap: an honest anchor
publisher steps a full band every `HANDOVER_ANCHOR_STEP_INTERVAL` (its slot ignores
`minTimeInterval`, `_boundsAnchorStep` excludes `anchorPublisher` even if it also holds
`allowedRoles` (`I-2`), and a suspended publisher that re-enters at the opposite band edge between
two steps does not shrink the next one), following a real move within the catch-up time below (a 40%
fall in 27 steps, 4 h 20 min after the first) irrespective of `minTimeInterval`, and keeps the index
fresh between steps by refreshing at the anchor (a refresh is not a step). A hostile anchor
publisher gains nothing new: suspending a publisher only puts it where it already was with a silent or
colluding publisher, whose worst case is the documented one band per interval and
`maxHandoverDriftBps` from the window-start anchor.

**How long a window lasts**: from the transfer's start until the acceptance, plus any cooldown after a
cancel (7 days from the cancellation). An outgoing owner in a cooldown after a cancel can start and
cancel another transfer, which extends the cooldown; the window continues with the same index, so the
same drift base (`handoverWindowAnchor`) and the same suspensions (an incoming owner whose acceptance
leaves a cooldown active cannot start another transfer until the cooldown ends and it confirms or
replaces the anchor publisher). This is deliberate: an extension only keeps that
owner's own levers frozen longer and never widens the anchor publisher's range (the cap still counts
from the original window start), and refusing transfers in a cooldown would change the handover rules
every `HandoverOwnable` contract shares for no gain. A real move beyond the cap is then followed only up
to it until the window finally ends.

What this guarantees: against a publisher that keeps landing non-superseded reveals of the real
price within `HANDOVER_PUBLISHER_PRICE_TTL` (1 hour) — note that a single publisher **cannot** keep
this 1-hour honest-price band if `minTimeInterval > 1 hour` (`L-2`) — (revealing as early as allowed after committing; if a publisher's reveals are always
superseded, `_lastPublisherPrices` is not refreshed and stops imposing the half-band constraint
after `HANDOVER_PUBLISHER_PRICE_TTL` = 1 hour, while the stored `_referencePrices` entry continues
imposing the full-band constraint while its writer remains authorized and unsuspended), each subsequent eligible anchor reveal must land within half a band of the publisher's latest price (an ordinary publisher reveal can itself immediately open up to a full band of separation until the anchor's next step) and the index within about one band of it (the half-band rule removes the (1 - b)(1 + b) = 1 - b^2 drift each step could otherwise compound). A
hostile anchor publisher that does not follow a real move beyond the band holds the honest publisher at
the band edge of the anchor (the publisher cannot reveal beyond it); outside a window the owner removes
such an anchor publisher at once; within one, ordinary non-superseded publications keep the index
within one band of an anchor that is itself within `maxHandoverDriftBps` of the window-start anchor
(a superseded anchor step without a live-index update can temporarily leave the live index up to two
bands from the anchor until the next publication, as noted above). With no publisher revealing for
over an hour (or a publisher that colludes, or one it suspended) the anchor publisher can move the anchor by at most one band per interval and
at most `maxHandoverDriftBps` in the whole window; 50% is far beyond a realistic move of GPU rental
rates over a 7-day window. The cost, inherent to any step bound: a real move beyond the band is
reflected in the index only in steps, one band per interval as long as the publisher reveals at the
band edge at least once per interval (the anchor publisher then confirms the publisher's price), or
after the anchor publisher suspended it (one step per interval whatever `minTimeInterval` is). A move of X takes n = ceil(ln(1 - X) / ln(1 - b)) steps down
(ln(1 + X) / ln(1 + b) up) and the index reaches it n - 1 intervals after the first step: with the 1.9%
default band a 40% fall takes 27 steps (`0.981^27 = 0.596`), reached 4 h 20 min after the first step, and a 40%
rise 18 steps (`1.019^18 = 1.403`), 2 h 50 min. Until then the index (the ClearingHouse risk price) lags
the real price, so a position underwater only at the real price becomes liquidatable up to that much
later; a real move beyond `maxHandoverDriftBps` within one window is followed only up to the cap, and
the index keeps lagging by the rest until the window ends. The pause guardian (unaffected by the
handover) can pause the markets, and the insurance fund covers bad debt from the delay. Trades,
closes, and liquidations fill on the vAMM curve (not at the index price), while margin/liquidation
health checks, liquidation price bands, and funding use the lagging index price throughout (not the
real price).

The owner can never hold the publisher role: `grantRole` refuses it, and a transfer cannot start while
the owner holds it (`OwnerIsPublisher`), nor to or by a publisher (`transferOwnership` and
`acceptOwnership` refuse one), so the outgoing owner keeps no price right in the window and the incoming
owner never holds the publisher role. The incoming owner can hand the oracle on once an anchor
publisher other than itself has accepted and, if inherited, been confirmed (`confirmAnchorPublisher`):
neither check refuses an anchor publisher that does not also
hold the publisher role as the new owner, but such an owner's own transfer reverts (`AnchorPublisherRequired`) until it nominates
another anchor publisher (`setAnchorPublisher`) and the nominee calls `acceptAnchorPublisher`. Outside
a window a confirmed (non-`anchorInherited`) anchor publisher keeps the owner-equivalent unbounded right (to set first prices and follow
a jump in one reveal); that is no more than the owner's own right, and the active owner can remove it at
once. Cancelling a pending ownership transfer also marks a distinct `anchorPublisher` as `anchorInherited` (`_anchorFromCancel = true`, `I-2`), permitting the outgoing owner to cancel and restart during the 7-day cooldown while deactivating the anchor's unrestricted rights at `handoverCooldownUntil` expiry until `confirmAnchorPublisher(expected)`, replacement (`setAnchorPublisher` + `acceptAnchorPublisher`), or `removeAnchorPublisher()`. A CuOracle refuses to start a transfer without a publisher other than the anchor publisher and an
accepted anchor publisher other than its owner; that anchor must also be non-`anchorInherited`,
except when the outgoing owner restarts during a cancellation cooldown (`_anchorFromCancel`).

**State**:
```solidity
mapping(bytes32 => bool) public supportedAssets;
mapping(bytes32 => bytes32) public priceCommits;          // pending commit per asset
mapping(bytes32 => uint256) public commitTimestamps;
mapping(bytes32 => uint256) public commitExpiresAt;       // snapshotted commit expiry (I-16)
mapping(bytes32 => uint256) public lastCommitTimestamp;
mapping(bytes32 => PriceData) public latestPrices;        // {price, lastUpdatedAt}, read with getLatestPrice
mapping(address => bool) public allowedRoles;             // publishers (grantRole / revokeRole)
mapping(bytes32 => address) public commitOwners;
mapping(bytes32 => uint256) public ownerAnchorPrices;
mapping(bytes32 => uint256) public slotTimestamps;
mapping(bytes32 => uint256) public slotExpiresAt;         // snapshotted slot expiry (I-16)
```

### CuOracleAdapter.sol
**Purpose**: Wraps CuOracle to IOracle interface for vAMM compatibility.

```solidity
function getPrice() external view returns (uint256) {
    CuOracle.PriceData memory data = cuOracle.getLatestPrice(assetId);
    if (data.price == 0) revert CuOracleAdapter_PriceZero();
    // maxAge == 0 disables the staleness bound
    if (maxAge != 0 && block.timestamp - data.lastUpdatedAt > maxAge) revert CuOracleAdapter_PriceStale();
    return data.price;
}
```

## Build and Test

```bash
# Install dependencies
forge install

# Build
forge build

# Run all tests
forge test

# Run tests with verbosity
forge test -vvv

# Run specific test file
forge test --match-path test/PositionTest.t.sol

# Run specific test
forge test --match-test test_Liquidation_PriceMovesAgainstLong -vvv

# Gas report
forge test --gas-report

# Coverage
forge coverage
```

### Running Scripts (Signing)

Broadcasting scripts never read a privileged deployer/admin private key (`PRIVATE_KEY`) from the
environment (all legacy `.bak` scripts were removed, and `test/AuditFixesPart2Scripts.t.sol` scans
both `.s.sol` and `.bak` scripts specifically for `PRIVATE_KEY`). For privileged deployer/admin
signing, each script calls a bare `vm.startBroadcast()` and signs with the wallet passed on the
command line:

```bash
# One-time: import the deployer/admin key into an encrypted keystore
cast wallet import <keystore-name> --interactive

# Run a script with the keystore (or use --ledger for a hardware wallet)
forge script script/<Script>.s.sol:<Contract> \
  --rpc-url <rpc> \
  --account <keystore-name> \
  --sender <signer-address> \
  --broadcast
```

> **Multisig execution (`AcceptMultisigOwnership`):** A multisig (e.g., Safe) cannot directly
> broadcast `AcceptMultisigOwnership` via `forge script --broadcast`. Propose and execute the
> encoded acceptance calls through the multisig (as `script/AcceptMultisigOwnership.s.sol`'s header
> specifies), and run `VerifyProtocolKeyState` afterwards to verify the post-cutover state.

Inside scripts, the privileged deployer/admin signer address is `msg.sender`. By contrast, seed-trade
scripts read non-privileged seed-wallet keys from the environment and call `vm.startBroadcast(pk)`
for those wallets: single-market `SeedMarket` and `SeedAndUnpauseH100` read `SEED_LONG_PK` and
`SEED_SHORT_PK`, while multi-market Sepolia batch seeding scripts (`SeedMoreMarkets` and
`CompleteSepoliaMarketsSeed`, Phase B of `CompleteSepoliaMarkets.s.sol`) require four distinct seed
wallets (`SEED_LONG_PK`, `SEED_SHORT_PK`, `SEED_LONG_PK_2`, `SEED_SHORT_PK_2`): fresh seeds use the deterministic 9/10-market partition
(`SafeOiCaps.useSecondSeedPair`), existing positions retain their wallet, and capacity preflight
rejects planned new opens exceeding `ClearingHouseLogic.MAX_ACTIVE_MARKETS = 12` active markets
per wallet (`M-2`). Separately, `SeedB200ProviderMarkets` (`script/DeployB200ProviderMarkets.s.sol`)
and `SeedSepoliaMarketFreshByIndex` (`script/CompleteSepoliaMarkets.s.sol`) read an optional
`SEED_WALLET_SALT` and fall back to deriving their seed wallet private keys from `NONCE_BASE` if
`SEED_WALLET_SALT` is unset — so **`SEED_WALLET_SALT` and `NONCE_BASE` must both remain secret**
(and set a stable `SEED_WALLET_SALT` so reruns reuse the same seed wallets across nonce rotations).
Note also that batch listing/seeding scripts (`SeedMoreMarkets`, `SeedB200ProviderMarkets`,
`CompleteSepoliaMarketsSeed`) pause newly listed markets right after `addMarket` before unpausing
them to execute seed trades, and all seed scripts size paired fresh opens via `SafeOiCaps.pairedSeedSize` and enforce exact
leg-size parity against an existing opposite leg via `SafeOiCaps.matchExistingLegSeedSize` (with
`SafeOiCaps.singleLegSeedSize` used directly only for unmatched fresh-wallet seeding in
`SeedSepoliaMarketFreshByIndex`), while `SeedMarket.s.sol` computes conservative post-fill opening
collateral and extra margin dynamically and adds a 3% (`300 bps`, `DEPOSIT_BUFFER_BPS`) deposit-only
buffer on conservative notional before haircut/price conversion for **new-position opens only** —
top-ups of existing legs still use the 2-raw-unit buffer and do not inspect pending funding or owed
penalty shares (`I-3` / `I-5` / `I-14`).

> **Deployment JSON simulation writes, verification & Sepolia testnet script caveats (`I-4`, `I-5`, `I-6`, `I-17`, `I-18`, `I-19`) & excluded BattleChain scripts (`I-15`):**
> - **Deployment JSON & verification (`I-18`, `I-19`):** `DeployBytestrike`, `DeploySepoliaH100`, and `DeployMoreMarkets` write deployment JSON during **simulation** too — back up existing production/testnet deployment JSON before dry runs. Their JSON files also omit some implementation/module addresses (`DeployBytestrike` omits the `ClearingHouse` implementation and its four delegatecall modules; `DeploySepoliaH100` omits the views and liquidation modules). `script/VerifyTenderlySepolia.sh` is an outdated testnet verification script (uses an older `ClearingHouse` constructor and omits the funding, liquidation, and views modules).
> - **Sepolia seed/batch scripts (`I-4`, `I-5`, `I-6`, `I-17`):** Sepolia seed scripts default to **100 units per side** (consuming ~79%–85% of the gross cap when paired, or all remaining cap headroom beside existing positions). Phase A batch scripts (`CompleteSepoliaMarkets`, `DeployB200ProviderMarkets`) commit fixed launch prices as the oracle owner (including for shared assets that original markets may still read), and the subsequent owner reveal in Phase B (`CompleteSepoliaMarketsSeed`, `SeedB200ProviderMarkets`) publishes them via `updatePrices` — bypassing publisher step limits and shifting `ownerAnchorPrices` on reruns — while Phase B reveal-and-seed runs (`CompleteSepoliaMarketsSeed`, `SeedB200ProviderMarkets`), as well as `SeedMoreMarkets` and `SeedAndUnpauseH100`, revert on reruns if any listed market lacks cap headroom for its missing leg or (on applicable reveal runs) has diverged from its launch price without a matching pending commitment (aborting the entire batch for batch scripts). Additionally, `shouldReveal` treats expired commitments as revealable, causing Phase B to revert for all markets in the batch while Phase A pauses persist and new markets stay unlisted; `DeployMoreMarkets` is single-run (cannot be run twice); in Phase B seeding (`SeedMoreMarkets`, `CompleteSepoliaMarketsSeed`, `SeedB200ProviderMarkets`), any already-listed market missing risk parameters (`liveMmr == 0`) aborts the entire batch; and `SeedSepoliaMarketFreshByIndex` accepts `NONCE_BASE=0` (which produces predictable wallet keys if `SEED_WALLET_SALT` is unset — always pass a non-zero `NONCE_BASE` and/or secret `SEED_WALLET_SALT`). If `SeedAndUnpauseH100` aborts after step 0 (enabling the trader allowlist), the allowlist remains enforced across all markets and requires a manual `ClearingHouse.setAllowlistEnforced(false)` call once ready. Set `DEADLINE_SECONDS` above the 5-minute default when broadcasting large batches. BattleChain testnet scripts (`PromoteToProduction`, `CancelPromotion`, `DeployBytestrike_BattleChain`, `FixSafeHarborAndAttackMode`) are explicitly excluded/out-of-scope (BattleChain never launched).

> **Commit-reveal secret hygiene:** Never commit `deployments/*.json` files (or `.env` files) containing unrevealed `CuOracle` commit nonces, `NONCE_BASE`, or `SEED_WALLET_SALT` to git before the corresponding `updatePrices` reveal transaction is mined (and keep `NONCE_BASE` / `SEED_WALLET_SALT` private permanently whenever used to derive seed wallet keys).

### Deployment and Operations Notes

- **Sequencer uptime feed (L2).** On an L2 the collateral `Oracle` must read the chain's Chainlink
  sequencer uptime feed (`Oracle.setSequencerUptimeFeed`): without it prices are served while the
  sequencer is down, there is no post-restart grace period and liquidation opens without the
  reaction window. `DeployConfig.getConfigForChain` selects the configuration by chain id (Sepolia,
  Arbitrum One with uptime feed `0xFdB631F5EE196F0ed6FAa767959853A9F217697D`; any other chain
  reverts) and refuses an L2 whose uptime feed is zero; `DeployBytestrike` sets the feed and reverts
  unless the Oracle reads it. Note that L2 sequencer recovery timing (`Oracle.sequencerGraceEndsAt`) is
  anchored to the uptime feed's `startedAt` timestamp (assuming `startedAt` propagates to L2 promptly
  relative to the 1-hour grace + 30-minute reaction window; historical Arbitrum One propagation delays
  have been up to ~1,120 s, `I-4`). On Arbitrum One set `ETH_STALE_PERIOD`, `USDC_STALE_PERIOD` and
  `BTC_STALE_PERIOD` to each feed's heartbeat **plus a margin** (e.g. `600` s for Arbitrum One USDC/USD,
  whose 255 s heartbeat regularly shows 270–330 s round gaps; `I-1`). `DeploySepoliaH100` runs only on Sepolia, and the
  scripts that price collateral with a `MockOracle` (`DeployWithMocks`, `SetupH100Live`,
  `DeployBytestrike_BattleChain`) only on test networks (`script/ChainGuard.sol`).
- **Registry binding, `DeployBytestrike`, and `PostDeploymentSetup` (`I-7`, `I-10`, `I-12`, `I-13`, `I-18`).** After
  deploying the ClearingHouse proxy, the registry's default admin calls
  `MarketRegistry.setClearingHouse(proxy)` once, before the first `addMarket`. The proxy must already
  read that registry, the value cannot be changed afterwards, and every market's vAMM must be
  initialized with the same proxy. `DeployBytestrike` enforces 18-decimal WAD `BASE_RESERVE` bounds
  (`>= 1e18`, `<= type(uint128).max / 2`, and derived default `safeNet >= minPositionSize` = `1e15`),
  defaults unset admin roles to the actual broadcast `deployer` (`oracle.owner()`), warns when
  `QUOTE_TOKEN` differs from canonical USDC or `INDEX_ORACLE` diverges `> 5%` from the collateral ETH
  feed (`I-10`), and writes its deployment JSON during simulation too (back up existing production
  JSON before dry runs; the JSON omits the `ClearingHouse` implementation and its four modules, `I-18`).
  `PostDeploymentSetup` verifies `CollateralVault.clearinghouse()` and
  `MarketRegistry.clearingHouse()` bindings pre-broadcast when `CLEARING_HOUSE != address(0)`
  (either unbound or equal to `CLEARING_HOUSE`) and runs final `SafeOiCaps.requireSafeOiCaps`
  verification when `_setupMarket` executes (requiring both `CLEARING_HOUSE` and `vAMM` addresses) (`I-7`).
  **Launch-readiness & `PostDeploymentSetup` caveats (`I-12`, `I-13`):** `SafeOiCaps.requireLaunchReady`
  does **not** compare the `vAMM` mark price against the live index price — always verify mark-vs-index
  parity before first unpause (especially if a market sat paused after deployment). Additionally,
  `PostDeploymentSetup` leaves a newly added market **unpaused** immediately if a liquidator and
  `vAMM` reserve floors were already pre-configured, and skips index step/cadence checks on an
  already-listed market that is missing risk parameters (`imrBps == 0`, `I-13`).
- **Insurance fund and fee router (shared-fund policy).** **Operational policy: all markets sharing
  a quote token MUST share a single `InsuranceFund`** (as the deployment scripts already do).
  Running separate insurance funds on the same quote token introduces three cross-market issues:
  (a) when an open loser whose loss was already borne via a closing winner's profit haircut
  (`hole < 0`) is later liquidated, Step 1 draws that market's fund while the resulting unowned
  vault excess is later booked to the first listed market's fund (`ids[0]`, via zero-OI reopen or
  `reclaimVaultExcess`, which requires `wipedOut == false` and zero open interest across every
  market of that quote token), transferring tokens across separate funds (`R5-L-2`); (b) liquidating
  an account that is bankrupt across two markets spends the account's full quote balance on
  whichever market is liquidated first, so liquidation order decides whether a funded insurance
  fund or quote-token depositors pay (`R5-L-3`); and (c) for ordinary tokens, anyone can call
  `sweepFundingSurplus` and move shared `fundingSurplus` cover into a single market's insurance
  fund. If an operator ever intentionally ran separate
  funds on one quote token, keepers should liquidate the market with the emptiest fund first.
  Construct each `InsuranceFund` with the ClearingHouse proxy
  (this records it and authorizes it for payouts), and call `fund.setFeeRouter(router, true)` before
  `addMarket` or `setMarketParams` names the pair; the router permission is required whenever the
  router sends a share of trade fees or liquidation penalties to the fund. The router's
  `insuranceFund` must be the market's fund, and the router must be bound to the same ClearingHouse
  as the market's vAMM.
- **Rotating a fund or router.** The fund's ClearingHouse authorization cannot be revoked while a
  registered market (paused ones included) uses the fund, and a router's permission cannot be revoked
  while a market pairs it with the fund and it sends the fund a share, while the ClearingHouse
  still holds fees booked for it, or while the router still has deferred fund debt (`totalOwed() > 0`).
  To rotate: deploy a new fund and a new router that names it, wire them, and **ensure the
  replacement `InsuranceFund` holds a tracked, spendable reserve before switching/resuming** (`I-7`,
  so no liquidation sees an empty replacement fund while reserves still sit in the retiring fund):
  1. Pre-fund the replacement fund via `donate(amount)` (with prior approval) — OR pause **all**
     markets using the retiring fund before switching;
  2. Switch **ALL** markets currently pointing to the retiring fund (not just one market!) — for
     each such market, read its live on-chain `feeBps` from `MarketRegistry.getMarket(marketId)`
     first (`I-10`, since `setMarketParams` sets `feeBps`, `feeRouter`, and `insuranceFund` together
     in one call) and call `setMarketParams(marketId, liveFeeBps, newRouter, newFund)` so every
     market's fees and shortfalls route to the replacement pair **before** transferring any reserve
     out of the retiring fund (otherwise remaining markets on the retiring fund lose their insurance
     reserve and revoking the old fund's authorization reverts with `IF: fund in use`);
  3. **BEFORE transferring reserves out of the retiring fund** (`I-7`), drain the old router's
     pending fees with `ClearingHouse.sweepFees` (if booked fees are smaller than a flat sender
     surcharge and cannot be swept, move them to the new router with
     `ClearingHouse.reroutePendingFees`) and settle any deferred debt on the old router with
     `FeeRouter.settleOwed()` (topping up the router first if treasury was already withdrawn) —
     doing these after the reserve transfer would pay the retired fund again;
  4. Migrate the retiring fund's full remaining reserve (including what step 3 just delivered) via
     an authorized `payout()` to the replacement fund + `newFund.sync()` (`rescueToken` forbids
     rescuing `quoteToken`), verify the replacement fund's tracked, spendable reserve, unpause if
     paused, and then revoke old permissions (confirming no registered market still references the
     retiring fund).
  `FeeRouter.setInsuranceFund` is refused while any registered market uses the router, while pending
  fees remain booked in `ClearingHouse` (`sweepFees` first), or while `totalOwed() > 0`.
  When updating splits with `FeeRouter.setSplits`, call `ClearingHouse.sweepFees` first in the same
  transaction so already-booked fees route under the old splits.
- **Collateral parameter updates.** `CollateralVault.setCollateralParams` overwrites all fields of
  `CollateralConfig` except `depositPaused` and `withdrawPaused` — always re-read the live on-chain
  config before executing queued updates so stale values are not restored. Raising `haircutBps` takes
  effect immediately with no warning window and can make accounts liquidatable in the same block.
- **Liquidation shortfalls (issue 1 redesign).** A loss or funding debt a liquidated account
  cannot pay from its whole balance is covered in the liquidation's own call: (1) the market's
  `InsuranceFund`, (2) the quote token's unswept `fundingSurplus` across its markets (plus, on
  `toPot` funding shortfalls, cancelling whole-unit unbooked `fundingSurplusCarryX18[marketId]`),
  (2.5) prior wipe-out profit-haircut credit (`hole < 0`, emitting `HaircutCreditUsed` and folded
  into `ShortfallCovered.socialized`, capped by pre-draw unowned vault excess `_excess(quoteToken)`
  on `toPot` shortfalls), (3) a pro-rata cut of every vault balance in the token, (4) the token's
  `fundingPot`s once every balance is gone (excluding the target market's own `fundingPot` on
  `toPot` funding shortfalls, which drain sibling pots only), and (5) any remainder recorded as
  uncovered
  (`ShortfallCovered`, `shortfallStats(quoteToken)`, positive `wipeoutHole` for trade losses). A wipe-out pauses the token's
  deposits, `depositMargin` included (`CollateralVault.wipedOut`), and only a shortfall reaching
  the vault (`CollateralVault.socializeLoss`) causes one: (1) a shortfall that finds no balance left
  (`total == 0`), (2) one that removes every balance (`left == 0`), (3) one whose share index rounds
  down to zero (`floor(lossIndex * left / total) == 0` in `CollateralVault.socializeLoss`), or (4) one
  that leaves the token's vault total below `max(baseUnit / 1e4, min(baseUnit, 1e6))` raw units
  while any market quoted in the token has open interest (`ClearingHouse.hasOpenInterest`), which
  voids what is left, since every open position is then unbacked and a new deposit would bear
  losses that already exist. The vault total (`totalBalances`) is
  `floor((totalShares[token] + _stale[token].value) * lossIndex / RAY)`, including the aggregate
  converted value of unsynced stale shares carried across deep-cut epochs (individual holder
  conversions can introduce additional rounding differences), and a debit that empties a holder
  burns all of its shares. An
  ordinary debit (a withdrawal, a loss or funding debit, a fee sweep) never wipes the ledger out or
  pauses deposits, however little it leaves, so no position, healthy or not, can be used to pause
  deposits. Residual: if ordinary withdrawals empty the ledger while a bankrupt position is open, a
  deposit made before that position's liquidation shares its shortfall pro rata like any other
  depositor; the pause starts when the shortfall reaches the vault. Deposits stay refused until the admin calls `CollateralVault.setPause`; **strongly prefer
  reopening at zero open interest** across every market of that quote token (which clears any
  leftover `hole < 0` credit and books unowned excess cleanly). An early reopen while open interest
  remains is possible when unavoidable (for example, when a capped liquidation fill has left the
  mark at the edge of the fill band and an arbitrageur must deposit to trade it back) — however,
  reopening while open interest is open reverts with `WipeoutHoleUnfunded` until
  `wipeoutHole(quoteToken) == 0` (either because closing winners absorbed the hole via profit
  haircuts or via `ClearingHouse.coverWipeoutHole`, which works **only before reopen** while
  `wipedOut[token] == true`; note that a dust-wipeout remainder can cause `coverWipeoutHole` to ask
  for up to one dust threshold above the strictly uncovered loss) and recognized vault custody
  covers all balances, funding pots, and surplus (new money then shares the book's later losses,
  and a later shortfall that empties the ledger again pauses deposits again; `reclaimVaultExcess`
  works **only after reopen** once open interest is zero across every market of that quote token).
  **Wipe-out reopen runbook (`coverWipeoutHole`, negative credit `hole < 0`, & `setPause`, `R5-L-4` / `L-1` / `I-2` / `I-10`):**
  (1) Before calling `coverWipeoutHole` or reopening deposits, liquidate every currently
  liquidatable position on the wiped-out quote token (as far as the fill band allows; when a capped
  fill leaves the mark out of band and forces an early reopen, follow step 3 below) so old
  liquidatable losers consume any negative wipe-out credit (`hole < 0`) first and route unpaid
  deficits through the Step-4 funding pot waterfall (`coverWipeoutHole` only records the portion
  above `custodyDeficit` as hole reduction while open interest remains:
  `holeDrop = anyOI ? min(hole, max(received - deficit, 0)) : 0`,
  `ClearingHouseLiquidation.coverWipeoutHole`). **Important (`I-2`):** `coverWipeoutHole` also asks for
  tokens covering losses of losers that are still open, and those losses are charged **again** when
  those losers are later liquidated (causing double-funding until any resulting ownerless tokens
  are booked via `reclaimVaultExcess` at zero OI) — always liquidate/close old losers first
  wherever possible. **Important (`L-1`):** Step 1 does **NOT** clear
  `hole < 0` when an old loser recovered and is healthy — that negative credit stays stored and
  will be applied in Step 2.5 to any post-reopen bankruptcy, hiding the vault deficit behind
  untouched depositor balances until OI reaches zero;
  (2) Because `wipeoutHole(quoteToken)` clamps negative values to `0`, operators checking for
  leftover negative credit before an early reopen must inspect the upper 128 bits of
  `_wipeoutState[quoteToken]` (storage slot `32` mapping in `ClearingHouse`) as `int128`;
  (3) **Reopen at zero OI whenever possible.** If an early reopen with `hole < 0` and open OI is
  unavoidable (e.g. after a capped liquidation fill), pre-funding `InsuranceFund` with only
  `|hole|` is **NOT** sufficient (a larger new bankruptcy still consumes Step 2.5 credit after the
  fund empties), and depositing operator collateral via `CollateralVault.deposit` does **not** cure
  a custody deficit because `deposit` creates matching vault liabilities; instead, operators must
  **pre-fund `InsuranceFund` for the maximum credible post-reopen shortfall** (and, separately,
  cover any existing custody deficit via `coverWipeoutHole` while `wipedOut[token] == true` before
  reopening; `coverWipeoutHole` neither clears `hole < 0` nor substitutes for pre-funding
  `InsuranceFund` against future shortfalls); and
  (4) **Preserve emergency withdrawal pauses (`I-10`):** before reopening deposits, always read the
  live `withdrawPaused` flag from `CollateralVault.getConfig(token)` and call
  `setPause(token, false, liveWithdrawPaused)` — never blindly pass `false` for `withdrawPaused`,
  which would accidentally lift an active emergency withdrawal pause.
  Keep each
  index step (`maxPriceMoveBps`) within the exact short-side zero-shortfall bound
  `maxPriceMoveBps <= floor(liquidationPenaltyBps * 10_000 / (10_000 + mmrBps - liquidationPenaltyBps))`
  (194 bps at 5% MMR / 2% penalty; 185 bps at 10% MMR / 2% penalty; `CuOracle` defaults to 190 bps,
  and existing live 200-bps `CuOracle` instances must call `updateMaxPriceMoveBps` to stay within the
  strictest applicable market bound — e.g. `<= 194` bps / `190` bps at 5%/2%, or `<= 185` bps at 10%/2%
  — before rerunning listing scripts; enforced by `SafeOiCaps.requireSafePriceStep`), or a prompt
  liquidation of a short can still leave a shortfall (`L-4`). Note that during a `CuOracle` handover
  window, a single anchor publication can move the live index up to two bands (~387 bps at default
  190 bps `maxPriceMoveBps`; ~396 bps at 194 bps) after `suspendPublisher`, when the last price was
  written by a publisher revoked before the window, when a suspended publisher revealed in the
  current window (`_latestRevealer` bounds the anchor again in any subsequent window), or when the
  last price was written by the current `anchorPublisher` acting as an ordinary publisher (whether
  before accepting the anchor role or while already installed/inherited as `anchorPublisher` and
  holding `allowedRoles`, because `_boundsAnchorStep` ignores `anchorPublisher`), and up to ~3 bands after a superseded
  anchor step (five handover cases, `I-1`). Keep the funds funded: once a fund is empty, depositors
  bear the shortfall pro rata (and a cut can make positions close to maintenance liquidatable), and a depositor that withdraws before a
  loss is recognized keeps full value (first mover). Run liquidation keepers and the mark-restoring
  arbitrage promptly; the per-token withdrawal pause (`CollateralVault.setPause`) is the emergency
  tool. Fees parked on a router's vault balance are cut like any balance, and each cut falls only
  on the pending trade-fee and penalty ledgers present when it happened, pro rata: direct
  `_bookPending` bookings (such as holding fees in `ClearingHouseFunding._chargeHoldingFee` and
  deferred-push fallbacks) scale both ledgers to the router's pre-credit balance **only when the
  other ledger is non-empty** (when the other ledger is empty, `pendingTradeFees` or
  `pendingLiqPenalties` can remain nominally over-stated after a cut until `sweepFees` or
  `reroutePendingFees` scales it to the live balance; no extra value moves), whereas
  `ClearingHouseLogicBase._pushOrBook` (used for trade fees and liquidation penalties)
  synchronizes pending ledgers on any positive balance growth independently of the other ledger. So a
  fee booked after a cut is never charged part of it, and the router's different splits move no
  value between the insurance fund and the treasury.
- **Funding keeper per account & fee-sweep keeper (`L-3` / `I-11`).** Receivers are paid from the pot only
  after payers are settled. Besides the market keeper (`FundingKeeper.run()`, which deduplicates
  `marketIds`, calls `settleFunding(marketId, address(0))` via pre-broadcast `planSettle` trials, and
  reverts pre-broadcast via `requireActionablePlan` if all markets are skipped and no oracle resumes
  are planned; monitor non-zero skips via the non-broadcasting environment-driven
  `FundingKeeper.check()` entry point or `checkMarkets(address,bytes32[])`), settle every account
  with an open position (`settleFunding(marketId, account)`) at the same cadence, payers first, and
  liquidate payers whose funding debt makes them liquidatable. Before calling `liquidate` on an
  account, liquidation keepers should also call `settleFunding(closedMarketId, account)` for any
  closed market holding a payable funding claim for that account (see `R6-L-2`), and run
  `FundingKeeper.sweep()` (`planSweep` pre-broadcast trials supporting optional comma-separated
  `EXTRA_FEE_ROUTERS` for retired/off-list routers and counting skipped unreadable/unknown markets in
  `skippedMarkets`, with `sweep()` broadcasting planned
  calls and logging partial-sweep warnings; direct callers can invoke `sweepFeesAll`, which trials
  as `address(this)` and executes directly) regularly after `run()` and before
  bankrupt liquidations so booked holding fees / pending fees reach `InsuranceFund` before
  shortfalls cut depositors (residual `L-3`: a broken/reverting fee router, paused/frozen quote
  token, or surcharge-token non-owner sweep can still skip its pair until resolved by the owner).
- **Upgrade notes (issue 1 redesign).** The protocol has no production deployment, so the ClearingHouse storage
  was compacted: slots 20-23 are now `marginLocks`, `fundingPot`, `_fundingClaimsRaw` (`fundingClaims`
  is a view getter that returns `0` for an old epoch) and
  `shortfallStats` (liquidation debt, recovered advances, the backstop account and funding advances
  are gone, and with them `ClearingHouseSettlement`). ClearingHouseLogicBase mirrors the layout;
  `script/check-storage-layout.sh` checks **intra-commit** slot-for-slot alignment of the four
  `ClearingHouse` delegatecall modules (`ClearingHouseLogic`, `ClearingHouseViews`,
  `ClearingHouseFunding`, `ClearingHouseLiquidation`) against `ClearingHouse` — it has **no saved
  historical baseline** and does **not** cover `vAMM`. For live proxies, operators must also compare
  the `ClearingHouse` and `vAMM` storage layouts against the currently deployed implementations
  before upgrading (as noted in `script/UpgradeClearingHouse.s.sol`). Deploy ClearingHouseLogic (its
  constructor deploys ClearingHouseViews) and ClearingHouseFunding, then the ClearingHouse
  implementation with both addresses (`new ClearingHouse(logic, funding)`; its constructor deploys
  ClearingHouseLiquidation); they go together. **Module version check (`R5-L-5`):** while
  `ClearingHouse`'s constructor checks a version marker on `ClearingHouseFunding`
  (`fundingModuleV4()`), it checks `ClearingHouseLogic` via `viewsModule()` alone (preserving
  `ClearingHouse`'s 307 B EIP-3860 initcode headroom with 64 B constructor args; 371 B bare), so operators **must** always deploy a fresh
  `ClearingHouseLogic` alongside `ClearingHouseFunding` via `script/UpgradeClearingHouse.s.sol` or
  `script/DeployBytestrike.s.sol` rather than manually passing an older `ClearingHouseLogic` address
  (which would silently pass and reintroduce the pre-Round-4 waterfall order). Removed entry points:
  `settleDebtFromPosition`, `recoupLiquidationDebt`, `setBackstopAccount`, `syncFundingAdvance`,
  `sweepRecoveredAdvances`, `rerouteRecoveredAdvances`. Indexers read `ShortfallCovered` and
  `FundingPotMoved` instead of `BadDebtRecorded`, `LiquidationDebtRecorded` and the advance events.
- **Holding fee upgrade (issue 26).** The holding fee index changed units: it was rate times live
  seconds (a fraction of notional, the price applied at settlement) and is now rate times the
  index integrated over live seconds (quote value per unit of base, `vAMM.liveIndexSeconds`), with
  its clock in a new slot (`holdingFeeIndexSecondsAt`, slot 24; slot 19 is no longer read). Every
  active ClearingHouse upgrade script (excluding deprecated `MigrateToNewVault`, which bypasses this
  procedure — i.e. `UpgradeClearingHouse`, and `UpgradeClearingHouseV2`, `V3` and `RiskControls`,
  which run the same procedure) therefore preflights each market's raw `holdingFees`
  (slot 18), legacy `holdingFeeLiveSecondsAt` (slot 19), and v2 `holdingFeeIndexSecondsAt` (slot 24),
  refusing legacy v1 holding-fee state (`slot 24 == 0` with `cumulativeX18 != 0`, or
  `rateBpsPerYear != 0 && slot 19 != 0`) since positions' fee snapshots in the old units would be
  charged against the new index. Note that a v2 market with an active `rateBpsPerYear != 0` whose
  slot 24 checkpoint is still 0 because no live seconds ever accrued triggers the same zero-slot-24
  check if slot 19 is non-zero; call `settleFunding(marketId, address(0))` once before upgrading to
  populate slot 24 — except on a paused market where no live time accrues (`settleFunding` will not
  populate slot 24 while paused; setting the holding fee rate to `0` first works). The script also
  verifies `MarketRegistry.clearingHouse() == proxy` (`I-9`), that every vAMM has `feeBps == 0`, and
  that any unsigned wipeout hole fits `int128`. It
  reads markets from `MarketRegistry.marketIds` (`MARKET_IDS` is an optional cross-check that, if
  set, must match `MarketRegistry.marketCount` and list every market without duplicates), upgrades
  every market's vAMM before the ClearingHouse, upgrades the ClearingHouse with fresh modules,
  checkpoints each market (`settleFunding(marketId, address(0))` — note this does **not** set the
  holding-fee clock `holdingFeeIndexSecondsAt` of a market whose `rateBpsPerYear == 0`, because
  `_accrueHoldingFee` returns early when rate is 0), and reconciles OI caps + checks legacy OI
  (`_reconcileAndCheckCaps`, `L-1` / `I-8` / `I-9`: calls `SafeOiCaps.reconcileSafeOiCaps` when
  broadcasting or prints exact `setOpenInterestCaps` calldata when `!chDone` via non-reverting
  `tryComputeSafeCaps` — both capping default gross to `2 * safeNet` when `targetNet == safeNet` —
  skips with a warning any market whose safe caps cannot be computed, leaves caps unadjusted with a
  warning after an executed upgrade if current caps cannot be read,
  and emits non-reverting readiness `WARNING`s tailored to whether the ClearingHouse upgrade executed
  whenever live OI exceeds `M` or CH/vAMM OI mismatches exist without pausing the market —
  readiness warnings do not abort an executed upgrade, while in the `!chDone` branch [when the
  broadcaster does not own `ClearingHouse` or every listed market's `vAMM`], the script may already
  have upgraded any `vAMM`s owned by the broadcaster and prints calldata for unowned vAMMs and for
  the `ClearingHouse` (even if the broadcaster owns `ClearingHouse`), leaving the `ClearingHouse`
  upgrade pending;
  the operator must keep any warned market restricted until live OI winds down to `<= M` and
  `SafeOiCaps.requireSafeOiCaps` passes). Without
  ownership of a proxy it prints the vAMM and `ClearingHouse` `upgradeToAndCall` calldata for the
  owner in that order, followed by textual instructions to call `settleFunding(marketId, address(0))`
  for each market (it does not encode individual checkpoint calldata) and any required
  `setOpenInterestCaps` calldata. The ClearingHouse also
  tolerates a vAMM that has no `liveIndexSeconds` yet: it accrues no holding fee for that market
  and leaves the clock unmoved, so settlements and trades do not revert. The recorded deployments
  (`deployments/sepolia.json`, `deployments/battlechain-testnet-deployment.json`, last changed in
  `3b778a5`) predate the holding fee (`7593572`, which descends from `3b778a5`), so no recorded
  ClearingHouse holds holding fee state and the refusal does not trigger on them.
- **Legacy index markets (issue 45).** A market listed before index price histories existed reads a
  `getPrice`-only index through a registry without `onIndexPublish`. An in-place upgraded vAMM finds
  no stretch to price there and would book no funding and no holding fee. The upgrade scripts
  (`UpgradeClearingHouse` and the scripts running its procedure, `UpgradeVAMMWithReserveProtection`)
  enforce full wiring in their pre-broadcast script preflight (`IndexWiring.requireWired`: checking
  that the index lists its history, its publisher names the registry, and the registry supports
  `onIndexPublish` and pokes this vAMM on publish); separately, each vAMM's on-chain
  `upgradeToAndCall` invokes `vAMM.requireIndexHistory()`, which checks only `priceUpdateCount()`
  on-chain — so the upgrade transaction itself (including the calldata printed for a multisig)
  reverts on a `getPrice`-only index, whereas `onIndexPublish` and publisher/registry wiring are
  enforced only by the script's pre-broadcast `IndexWiring` preflight. If the market's existing
  `MarketRegistry` already supports `onIndexPublish`, update the market to a listable index via
  `MarketRegistry.setOracle` first; if the deployment runs a legacy `MarketRegistry` or
  `CollateralVault`, a full redeployment and cutover is required (a live `ClearingHouse` proxy
  cannot change its `MarketRegistry` or `CollateralVault` in place). If a vAMM nevertheless reads an index without a
  price list, each accrual that finds nothing emits `IndexHistoryMissing(oracle, timestamp)`; it
  charges nothing rather than pricing the whole interval at the index read at settlement, and
  settlements, trades and liquidations go on.
- **CuOracle cadence (`L-1` / `I-1` / `I-13`).** Before a `CuOracleAdapter` with a non-zero `maxAge` is listed
  (`addMarket` or `setOracle`), the oracle owner calls `CuOracle.setMarketRegistry(registry)` (which
  probes read-only `isOracleAssetRead(address(this), bytes32(0))` before storing the address; it does
  not probe state-changing `onIndexPublish`, `I-13`). **All production markets must use bounded
  (`maxAge != 0`) adapters (`I-1`)**: when no listed market reads a `CuOracle` through a bounded
  adapter (`minActiveMaxAge == 0`), an ordinary publisher's commitment stays shielded until
  `slotExpiresAt` (`maxCommitAge`), so a publisher that reveals and immediately recommits each cycle
  can monopolize the commit slot indefinitely.
  On-chain, `MarketRegistry` and `CuOracle._checkCadence` check
  `max(minTimeInterval, minCommitRevealDelay) + minCommitRevealDelay <= maxAge` and
  `2 * minCommitRevealDelay < min(handoverPriceBound(), maxAge / 2)`. Listing, deployment, and
  cutover scripts additionally enforce `SafeOiCaps.requireSafeOracleCadence` and
  `MultisigKeyCutover._requireCuOracleMaxAge`:
  `2 * max(minTimeInterval, minCommitRevealDelay) + hold + minCommitRevealDelay <= minAge` (using
  the conservative `hold = min(2 * minCommitRevealDelay + 60s, handoverPriceBound() - minCommitRevealDelay)`
  without the on-chain `ceil(maxCommitAge / 2)` cap and without checking `hold - minCommitRevealDelay`
  against a reveal-latency margin; `handoverPriceBound() = min(3600s, minAge / 2)`), plus handover
  lockout margins `minAge >= 2 * (HANDOVER_ANCHOR_STEP_INTERVAL + minCommitRevealDelay)` and
  `minAge >= 2 * (HANDOVER_ANCHOR_STEP_INTERVAL + hold)` in `MultisigKeyCutover`. **Extreme cadence
  & Row 6 limits (`L-1`):** on-chain `_suspendedCommitHoldFrom` caps `hold` at
  `min(2 * d + 60s, bound - d, ceil(maxCommitAge / 2))`, leaving at most `hold - d` seconds safely
  shielded for an honest maker to reveal (potentially zero when Row 6 clears the shield;
  `d = minCommitRevealDelay`). Extreme non-default settings
  accepted by on-chain setters (e.g. `d = 1200 s, maxCommitAge = 2401 s` -> `hold - d = 1 s`, or
  `d = 1799 s, maxCommitAge = 7200 s` -> `hold - d = 2 s`) leave only 1–2 s to reveal; furthermore,
  the Row 6 freshness check allows replacement down to the exact final second of `cachedMinAge` with
  no tx-latency reserve, keeps the shield until `hold` elapses if a failing/malicious publisher
  reveals in the final second of `maxAge` and immediately recommits, and `requireSafeOracleCadence`
  does not guarantee refresh under extreme settings. **Operational guidance:** always keep
  `min(2 * d + 60, bound - d, ceil(maxCommitAge / 2)) - d` comfortably above block/tx latency (e.g.,
  `>= 60 s`) and keep `maxAge` well above `2 * max(minTimeInterval, d) + hold + d` plus tx-latency
  headroom (current deployment script settings `minTimeInterval = 1 s`, `d = 1 s`,
  `maxCommitAge = 3600 s`, `maxAge = 12 h` satisfy both: `hold - d = 61 s` meets the `>= 60 s`
  guidance, and `maxAge` exceeds its `65 s` cadence sum by orders of magnitude; `minTimeInterval`
  is a constructor argument with no contract default). Within the
  publishers' slot, a CuOracle holds one pending commitment per asset, so sequential successful
  publications from that slot commit the next price after revealing the current one (in a handover
  window the anchor publisher uses a separate slot, commit and price-moving reveal spacing are
  tracked per asset generation and per publisher, expiry is snapshotted at commit time with a
  monotonic `_commitExpiredBefore` cutoff on `updateMaxCommitAge`, and a commitment may also be
  replaced by its maker, an anchor setter outside handover, or another publisher once dead
  (`commitTimestamps < latestPrices.lastUpdatedAt`), expired, locked out by a fresh anchor reveal,
  past the bounded `_suspendedCommitHold()` window for a re-admitted suspended publisher or an
  ordinary non-anchor-setter publisher on a bounded-adapter registry (`minActiveMaxAge != 0`), or
  immediately on a bounded adapter (`cachedMinAge != 0`) when the latest revealer commits back-to-back
  within `hold` of its reveal **and** the evicted maker can still retake after
  `max(block.timestamp + hold, _lastCommitByPublisher[assetId][gen][maker] + minTimeInterval)` and
  reveal within `cachedMinAge` (`CuOracle.commitPrice`, freshness-conditional Row 6), while
  preserving single-live-publisher
  liveness, the full `maxCommitAge` shield for active anchor-setter (`_setsAnchor`) commits (an
  unconfirmed inherited `anchorPublisher` committing via ordinary `allowedRoles` outside a handover
  window does not satisfy `_setsAnchor` and is treated as an ordinary publisher), unbounded-adapter behavior (`I-1`),
  and the one-time `lockoutEnd` hold anchor when a suspended publisher recommits over its own
  pre-lockout leftover commit, `L-1` / `L-3` / `I-16`; operational limits: Row 6 has no tx-latency
  reserve and retains the shield on a final-second reveal + recommit, two alternating colluding
  publishers can still take turns starting new holds, an intervening owner/anchor reveal resets
  `_latestRevealer`, `postLockoutReset` after a superseded anchor reveal can advance `slotTs` to
  `lockoutEnd`, publishers cannot be revoked during a handover, and a single publisher cannot keep
  the 1-hour honest-price band if `minTimeInterval > 1 hour`): with a reveal delay longer than the interval, the delay counts twice. In a handover window the anchor publisher's reveal must
  also land within `handoverPriceBound()` (1 hour, or half of the smallest such `maxAge`, rounded
  down) of its commit, so `2 * minCommitRevealDelay` must stay strictly below that bound, and below
  `maxCommitAge`: every reveal window is then longer than the delay. `updateCommitRevealDelay` and
  `setMarketRegistry` check it against the bound as it stands (`RevealWindowTooShort`), the registry
  against the bound as it will be once the adapter is listed (`Oracle reveal window too short`), and
  a transfer of the oracle's ownership cannot start without it. The bound shrinks only when the
  registry lists an adapter (checked there) or the oracle names another registry (`setMarketRegistry`,
  checked by the oracle), and `minActiveMaxAge` reads the CuOracle and `maxAge` the registry validated
  at listing, never the adapter again, so neither a market with a shorter `maxAge` nor an adapter
  whose reported `maxAge` later changes can break it. With the 1-hour
  cap the delay is therefore below 30 minutes on any CuOracle, and below a quarter of the shortest
  `maxAge`.
- **Quote oracle changes & Chainlink phase upgrades.** Changing a symbol's stale period or feed, or the sequencer uptime feed,
  on `Oracle` needs no settlement: the oracle keeps the time of each change and classifies earlier
  time under the earlier settings. If a Chainlink aggregator proxy upgrades to a new phase
  (`latestRoundData().roundId >> 64` changes), `Oracle.priceResumedAt` (for price feeds) and
  `Oracle.sequencerGraceEndsAt` (for L2 sequencer uptime feeds) keep the liquidation
  reaction window active — also blocking `removeMargin` and opening/increasing positions — until
  the phase upgrade is acknowledged via permissionless `Oracle.recordPriceResume(symbol)` (which
  updates `feedPhase` only once the price is readable and the sequencer is up; note `I-1`: when
  `priceStalePeriods[symbol] != 0` and a nonzero `feedPhase` was recorded while the price feed call
  reverts, `Oracle._resumeTime` returns `block.timestamp`, so `recordPriceResume` starts the
  30-minute window at the **call timestamp** rather than recovery time) or an owner setter
  (`setPriceFeed` / `setPriceStalePeriodForToken`, via `Oracle.keepsPriceRecovery`, which acknowledges
  `feedPhase` on feed replacement or while the price is readable after the change), or via
  `Oracle.recordSequencerResume()` (or owner
  `setSequencerUptimeFeed` for `sequencerFeedPhase`; `Oracle.recordSequencerResume` has no effect
  while the sequencer is down or still in its grace period, and persists `sequencerRestoredAt` —
  which can therefore also hold a grace-end timestamp that the current uptime feed still reports)
  to record the new phase and anchor the 30-minute reaction window; operators should monitor each
  quote feed's and sequencer feed's phase (or `LiquidationReactionWindow()`), acknowledge phase
  upgrades promptly, and settle often: until the phase upgrade is acknowledged (via
  `Oracle.recordPriceResume(symbol)` or an owner `setPriceFeed` / `setPriceStalePeriodForToken`
  call via `Oracle.keepsPriceRecovery` on feed replacement or while the price is readable after the
  change), only seconds where **both** the old and new phase were
  readable count — once the old aggregator has been
  silent longer than the stale period, funding and holding-fee accrual **stops completely** (0 live
  seconds) for all markets using that quote token even though `getPrice` still works, and
  settlements advance the clock so that lost time never comes back (in addition, a cross-phase
  search can exceed the 32-read `onIndexPublish` budget and emit `FundingPublishDeferred`).
  `script/FundingKeeper.s.sol` checks phase state via read-only view probes first and broadcasts
  `recordSequencerResume()` / `recordPriceResume(quoteSymbol)` only when an unacknowledged phase
  mismatch is detected and the feed is readable (skipping mock/legacy oracles without those getters). Replacing the vault's oracle contract
  (`CollateralVault.setOracle`) or the quote token's oracle symbol does: settle every market
  **before** (in the same transaction, ahead of) making the change (see "Oracle outages and setting
  changes"; settling after instead of before can charge up to 1 hour of a past outage), and verify asset & decimal scale
  parity against the prior price (neither `CollateralVault.setOracle` / `oracleSymbol` updates nor
  `MarketRegistry.setOracle` compare the new price against the old price or mark; a wrong asset or
  scale makes healthy accounts liquidatable in the same block). The funding clock reads
  `Oracle.priceLiveSeconds` / `priceLiveSecondsBatch` and the index oracles' price lists, and the
  index oracles poke the registry on every publish; because a live `ClearingHouse` proxy's
  `CollateralVault` and `MarketRegistry` cannot be replaced in place, migrating from older vault or
  registry versions requires a full redeployment (not an in-place proxy upgrade); the registry refuses
  an index oracle that cannot be listed this way.
- **Key cutover.** `MultisigKeyCutover` revokes `OLD_ORACLE_PUBLISHER` (default `OLD_ADMIN`) and every
  address in `OLD_ORACLE_PUBLISHERS` (comma-separated). List every retiring publisher there: on a
  CuOracle that reports `publisherCount`, the run reverts unless the new publisher is the only one
  left. `MultisigKeyCutover`, `AcceptMultisigOwnership` and `VerifyProtocolKeyState` read every
  market from `MarketRegistry.marketIds` (`MARKET_IDS`, if set, must match it exactly) and hand
  over, accept and check, for each market, its vAMM, fee router and insurance fund (main multisig;
  every router's `treasuryAdmin` becomes `TREASURY_MULTISIG`) and every owned contract that controls
  its index (oracle multisig; `CutoverBase.indexControllers`). **Standby/unlisted contracts (`I-20`):**
  because `CutoverBase` discovers contracts through listed markets, any standby/unlisted `CuOracle`,
  index oracle, or `vAMM` owned by `OLD_ADMIN` is **not** discovered or handed over automatically
  and must be transferred separately before listing a market on it. **Multisig acceptance execution:**
  a multisig cannot directly broadcast `AcceptMultisigOwnership` via `forge script --broadcast`;
  propose and execute the encoded acceptance calls through the multisig (as
  `script/AcceptMultisigOwnership.s.sol`'s header notes), followed by running
  `VerifyProtocolKeyState`. Whenever any `FeeRouter` or
  `InsuranceFund` has been rotated/retired (or deployed on standby bound to `CLEARING_HOUSE`), pass
  them via `EXTRA_FEE_ROUTERS` and `EXTRA_INSURANCE_FUNDS` (comma-separated) so the cutover hands
  over, accepts, and verifies them too (the scripts emit a warning if either variable is empty,
  because a retired fund or router left with the old owner would otherwise not be covered). For the registry's oracle and the
  vAMM's funding oracle, the adapter chain is walked and every contract in it that answers `owner()`
  is collected (a `CuOracleAdapter` / `MultiAssetOracleAdapter` is followed to the oracle it reads,
  also past an owned wrapper); separately, the publisher the registry binds the market to is read
  from the index's `indexSource()`, the registry must list the market's vAMM under it
  (`indexListeners`), and the publisher and its own chain are collected too. Every CuOracle found
  gets the publisher handover above, and every other contract with a `publisher()` gets
  `ORACLE_PUBLISHER` before its transfer starts. An index whose publisher cannot be resolved, or is
  not the one the registry binds, stops the run, as does a contract with neither an owner nor a known
  underlying oracle, or a publisher without an owner, unless it is listed in `OWNERLESS_ORACLES`.
  `FeeRouter`, `InsuranceFund`, the collateral `Oracle`, `CuOracle`, `MultiAssetOracle` and
  `UpdatableETHOracle` freeze their owner levers while an ownership transfer is pending
  (`HandoverOwnable`; `ClearingHouse` and `vAMM` likewise through `HandoverOwnableUpgradeable`, their
  upgrades included): the outgoing owner can no longer set splits, the fund or the treasury admin,
  withdraw treasury fees, change a fund's grantees or routers, set a collateral feed, change a CuOracle parameter, grant
  or revoke publishers, commit or reveal as owner, publish a `MultiAssetOracle` / `UpdatableETHOracle`
  price as owner, or register or remove an asset, and direct redirects to another address are
  refused (cancel first). It can take a transfer back at once (to zero or
  to itself), but the levers then stay frozen for `HANDOVER_CANCEL_DELAY` (7 days) from the
  cancellation, unless **only a single address's transfer was cancelled** and that same address finally
  accepts: that acceptance ends the cooldown, so a cancel and a restart to the same multisig leaves the
  multisig nothing frozen, whereas cancelling transfers to two different addresses during the same
  cooldown sets `handoverCancelledTo` to `HandoverOwnable.HANDOVER_CANCELLED_MIXED` (`address(1)`),
  so no acceptance clears the cooldown early, and a restart to
  any other address (one the retiring key controls, or
  the right address after a typo) stays frozen until the cooldown ends. `MarketRegistry` /
  `CollateralVault` (`AdminHandoverRules`) apply the same rule to `cancelDefaultAdminTransfer`.
  After broadcasting `MultisigKeyCutover`, run `MultisigKeyCutover --sig "recordHandoverPins()"`
  against mined chain state to record the exact `handoverNonce` and `schedule` pins into
  `CUTOVER_HANDOVER_PINS` before running `AcceptMultisigOwnership` (which calls
  `acceptOwnership(expectedNonce)` and `acceptDefaultAdminTransfer(expectedSchedule)` on-chain).
  The acceptance and the
  verifier require every accepted contract and the registry/vault default admin to have no transfer
  pending and no cooldown left. Granted publishers (CuOracle publishers, and the `ORACLE_PUBLISHER`
  the cutover names on every `MultiAssetOracle` / `UpdatableETHOracle`) keep publishing through the
  window. A `MultiAssetOracle` / `UpdatableETHOracle` refuses to start a transfer while its publisher
  is zero (`NotPublisher`) or is its owner (`PublisherIsOwner`, the deployer default), as a
  `CuOracle` refuses to transfer from an owner holding the publisher role, and its publisher cannot
  be changed while the transfer is pending or cooling down, so the outgoing owner cannot keep
  publishing as the publisher either. Unlike a `CuOracle`, it lets its publisher accept ownership;
  that owner then names another publisher before it can hand the oracle on. For **manual** handovers
  of `MultiAssetOracle` or `UpdatableETHOracle` outside `MultisigKeyCutover`, operators must first
  rotate `publisher` to a neutral or incoming publisher before calling `transferOwnership` (as
  `MultisigKeyCutover` already does), because a cancelled-and-restarted handover keeps the old
  owner's `publisher` active during the 7-day cooldown to avoid a 7-day price-liveness freeze (`I-5`). All three scripts stop
  unless `ORACLE_PUBLISHER` differs from `ORACLE_ADMIN_MULTISIG` (`requireFreshKeys`), with or
  without CuOracles. Each CuOracle's anchor publisher is `ORACLE_ANCHOR_PUBLISHER`, its own required variable: all three
  scripts stop at once unless it is set and differs from `ORACLE_ADMIN_MULTISIG` (a CuOracle cannot
  start a transfer while its owner is the anchor publisher, so the new owner could not hand the
  oracle on until another anchor publisher accepts) and from `ORACLE_PUBLISHER` (nor while the anchor publisher is its only publisher), and
  `ORACLE_PUBLISHER` must differ from `ORACLE_ADMIN_MULTISIG` (a CuOracle never lets a publisher become
  its owner: `transferOwnership` and `acceptOwnership` revert with `OwnerIsPublisher`). It
  must have accepted the role before the cutover: run
  `MultisigKeyCutover --sig "nominate()"` with the retiring key (requiring `ORACLE_ADMIN_MULTISIG`;
  `nominate()` skips `CuOracle`s already owned/pending by `ORACLE_ADMIN_MULTISIG`, with an ownership
  transfer already pending to any other address, or currently in
  handover cooldown, confirms an inherited expected anchor if already installed, and clears any
  stale competing `pendingAnchorPublisher` when the expected anchor is already installed, `I-12`),
  have the nominee call `acceptAnchorPublisher()` on every nominated CuOracle, then run the cutover. The cutover stops before sending
  anything unless every CuOracle's accepted anchor publisher is that address with no nomination
  pending (a mistyped address can never accept, so no transfer starts), the acceptance and the
  verifier require the same, and the snapshot records it. Through the window (pending, or a cooldown
  after a cancelled transfer that outlasts the multisig's acceptance) the anchor publisher keeps
  moving the anchor, bounded as the CuOracle section describes: its own commit slot, one step of at
  most `maxPriceMoveBps` per `HANDOVER_ANCHOR_STEP_INTERVAL`, within half a band of the publisher's
  latest price, and within `maxHandoverDriftBps` of the window-start anchor. A real 40% fall is
  reflected in the index after 27 steps (4 h 20 min after the first at 1.9%; liquidations of positions
  underwater only at the real price wait that long, the pause guardian and the insurance fund cover
  it). That bound holds for any anchor publisher: a compromised retiring key that named a second key
  of its own before the handover can, through that key, hold the index at most about one band from
  the price the honest `ORACLE_PUBLISHER` publishes (non-superseded reveals within
  `HANDOVER_PUBLISHER_PRICE_TTL` = 1 hour — note that a single publisher **cannot** keep this
  1-hour band if `minTimeInterval > 1 hour`, `L-2`), and with no publisher landing non-superseded reveals within the
  TTL (or after suspending it, see below) move the anchor at most `maxHandoverDriftBps` (default
  50%) from where the window started; once the cooldown ends, `anchorInherited = true` keeps that
  inherited anchor publisher inactive (`OnlyAllowedRole`) until the new owner explicitly calls
  `confirmAnchorPublisher(expected)`, replaces it, or removes it (`L-3`; `AcceptMultisigOwnership`
  auto-confirms the expected anchor publisher when levers are live, and `VerifyProtocolKeyState`
  rejects unconfirmed `anchorInherited`). The reverse case is covered too: the cutover leaves `ORACLE_PUBLISHER` as
  the only publisher and nobody can revoke it in the window, so if it turns hostile or gets stuck
  re-revealing an old price (which would otherwise constrain every subsequent eligible anchor reveal
  to land within half a band of that price for the whole cooldown), `ORACLE_ANCHOR_PUBLISHER` calls `suspendPublisher(ORACLE_PUBLISHER)` on that
  CuOracle. The suspension lasts until the window ends; the anchor publisher then publishes the index
  itself (a suspended publisher is locked out whenever the anchor publisher has revealed in the
  current handover window — whether published or superseded — with a commit timestamp younger than
  `handoverPriceBound()`, and each anchor reveal must be at most `handoverPriceBound()` old when it
  lands; `_tryHandoverAnchorStep` also rejects any superseded anchor reveal that would empty the
  dual-band overlap window with `latestPrices[assetId].price` — publishers clamping to the dual-band
  overlap can refresh the index before any adapter's `maxAge` runs out provided operators keep both
  `min(2 * d + 60, bound - d, ceil(maxCommitAge / 2)) - d` comfortably above block/tx latency (e.g.,
  `>= 60 s`) and `maxAge` well above `2 * max(minTimeInterval, d) + hold + d` plus tx-latency
  headroom (`L-1`; note that `SafeOiCaps.requireSafeOracleCadence` checks only the conservative
  `min(2 * d + 60, bound - d)` without the `ceil(maxCommitAge / 2)` cap and does not check
  `hold - d` against a reveal-latency margin, so it does not guarantee refresh under extreme
  non-default settings; default `minTimeInterval = 1 s`, `d = 1 s`, `maxCommitAge = 3600 s`,
  `maxAge = 12 h` satisfy both: `hold - d = 61 s` meets the `>= 60 s` guidance, and `maxAge`
  exceeds its `65 s` cadence sum by orders of magnitude). For handover lockout and eviction-hold cadence,
  bounded adapters reading a `CuOracle` (`minAge = minActiveMaxAge != 0`) must satisfy all three
  margins enforced by `MultisigKeyCutover._requireCuOracleMaxAge`:
  `minAge >= 2 * (HANDOVER_ANCHOR_STEP_INTERVAL + minCommitRevealDelay)`,
  `minAge >= 2 * (HANDOVER_ANCHOR_STEP_INTERVAL + hold)` (late-reveal handover margin), and
  `2 * max(minTimeInterval, minCommitRevealDelay) + hold + minCommitRevealDelay <= minAge`
  (eviction-hold cadence margin; 12 hours in deployment scripts). Note that `publisherSuspended` uses
  strict `<` and suspended-publisher lockout always expires relative to **commit time**
  (`_lastAnchorCommitTime + handoverPriceBound()`), so exact equality on `minAge == 2 * (step + delay)`
  leaves zero margin right at the next step timestamp and a late anchor reveal shortens remaining
  lockout further (`minAge >= 2 * (HANDOVER_ANCHOR_STEP_INTERVAL + hold)`
  buffers reveals delayed up to `hold`, whereas an anchor reveal delayed further — or a shorter
  `maxAge` — requires the anchor publisher to refresh before `_lastAnchorCommitTime + handoverPriceBound()`). It then follows a real move in the same steps (a 40% fall in 27 steps, 4 h 20 min
  after the first at 1.9%). Suspension grants nothing, so a hostile anchor publisher gets no more than with a
  silent publisher (the drift cap), and the role and `publisherCount` are unchanged, so the acceptance
  and the verifier see the publisher roster as recorded. An outgoing owner in a cooldown after a cancel
  can start and cancel another transfer, which extends the window (same drift base, same suspensions;
  see the CuOracle section; any incoming owner whose acceptance leaves a cooldown active waits for
  cooldown expiry and confirms or replaces the anchor first). The incoming owner cannot rename the anchor publisher during a cooldown
  (the address that accepted may be one the retiring key restarted the transfer to), and needs not:
  the anchor publisher it accepted before the cutover re-centres in steps while the transfer is
  pending and through the cooldown alike. What stays
  frozen is configuration the snapshot records: CuOracle parameters, the publisher set and the anchor
  publisher, router and fund settings, collateral feeds, vAMM and ClearingHouse parameters, the
  liquidator roster (the cutover leaves only the single `NEW_LIQUIDATOR` address whitelisted before
  freezing setters) and upgrades. **Operational
  risk of frozen setters during a handover / 7-day cancel cooldown (`I-4`, `I-11`):** because these owner
  setters stay frozen while a transfer is pending or during a 7-day post-cancel cooldown, a lost or
  compromised sole whitelisted liquidator (`ClearingHouse.setWhitelistedLiquidator`), a hostile
  push-oracle publisher (`MultiAssetOracle` / `UpdatableETHOracle`), a compromised `FeeRouter`
  treasury admin, or an unauthorized `InsuranceFund` payout caller **cannot** be removed until the
  window/cooldown ends (so liquidations halt if the sole keeper key is lost!). Because
  `MultisigKeyCutover` leaves only a single `NEW_LIQUIDATOR` address whitelisted before freezing
  setters, to maintain redundant liquidator keepers during the handover window use a multi-keeper
  forwarder/executor contract as `NEW_LIQUIDATOR`; add any separate backup liquidators only
  **after** `VerifyProtocolKeyState` succeeds (adding them before verification fails
  `VerifyProtocolKeyState`, `I-11`), alongside pre-rotated push-oracle publishers, multisig treasury
  admins, and cleaned-up fund grantees before starting any handover. Routine already-configured duties —
  liquidations (by existing keepers), funding settlement, lossless-token fee sweeps, donations, index
  publishing (`ORACLE_PUBLISHER`), treasury withdrawals (`TREASURY_MULTISIG`), allowlist management
  (`ALLOWLIST_MANAGER`) and the registry/vault pause guardian, market, parameter and vault admin roles
  — remain callable on-chain; however, **market pause and vault deposit/withdrawal pause flags are
  explicitly excluded from the cutover snapshot and remain usable during handover, whereas changes
  to snapshot-recorded market parameters, oracle bindings, or collateral configurations cause
  `AcceptMultisigOwnership`'s `requireSnapshotUnchanged` check to revert before broadcast**
  (`I-19`; keep routine configuration changes until after acceptance — generating a fresh cutover
  snapshot requires a full run of `MultisigKeyCutover`, which reverts while any listed market's
  index oracle is unreadable). Exceptions and preflight checks before starting a handover:
  (a) on sender-surcharge / fee-burning quote tokens, `sweepFees` and `sweepFundingSurplus` require `activeOwner`, so
  surcharge-token fees and funding surplus cannot be swept during an ownership handover;
  (b) ensure at least one whitelisted liquidator is registered on `ClearingHouse` (and an
  `allowlistManager` is set if `allowlistEnforced` is true) before starting a `ClearingHouse` handover;
  (c) ensure every supported `CuOracle` asset has been priced at least once before starting a
  `CuOracle` handover, and that every `CuOracle` with nonzero `minActiveMaxAge` (`minAge`)
  satisfies all three `MultisigKeyCutover._requireCuOracleMaxAge` margins:
  `minAge >= 2 * (HANDOVER_ANCHOR_STEP_INTERVAL + minCommitRevealDelay)`,
  `minAge >= 2 * (HANDOVER_ANCHOR_STEP_INTERVAL + hold)` (late-reveal handover margin), and
  `2 * max(minTimeInterval, minCommitRevealDelay) + hold + minCommitRevealDelay <= minAge`
  (eviction-hold cadence margin);
  (d) on `MarketRegistry` and `CollateralVault`, starting a default-admin handover requires the
  outgoing default admin to hold no operational role and requires active emergency-role holders
  (`MarketRegistry` requires both a `PAUSE_GUARDIAN_ROLE` holder and a `MARKET_ADMIN_ROLE` holder;
  `CollateralVault` requires a `VAULT_ADMIN_ROLE` holder; `HandoverNotCancellable` /
  `AdminHandoverPending` does not name which specific precondition failed). Because `renounceRole`
  is blocked for the last holder of `VAULT_ADMIN_ROLE`, `MARKET_ADMIN_ROLE`, or
  `PAUSE_GUARDIAN_ROLE` during a pending transfer or 7-day post-cancel cooldown (while
  `grantRole`/`revokeRole` are frozen): note that `MultisigKeyCutover` deliberately sweeps each
  emergency role down to a single multisig holder (so compromised signers during the scripted
  cutover must be rotated inside that multisig), whereas for any subsequent manual default-admin
  handover where operators want the ability to `renounceRole` an entire role-holder address
  mid-handover, add a second emergency-role holder (e.g. a backup multisig) before calling
  `beginDefaultAdminTransfer`;
  (e) `MarketRegistry` and `CollateralVault` allow nominating a new default admin who is the sole
  holder of an operational role (which `MultisigKeyCutover` does by design). Although the outgoing
  admin (holding no operational role) can still cancel a mistyped transfer and restart a new
  nomination during the 7-day post-cancel cooldown, if that restarted transfer is accepted during
  the cooldown (via unpinned `acceptDefaultAdminTransfer()`) by a **different** new admin who is
  the sole holder of an operational role, **that new admin** inherits the remaining 7-day
  cooldown while still holding that role — so that new admin can neither grant/revoke roles
  (frozen by cooldown) nor start another handover (`_holdsOperationalRole(msg.sender)`), and if the
  sole role is an emergency role (`MARKET_ADMIN_ROLE`, `PAUSE_GUARDIAN_ROLE`, or `VAULT_ADMIN_ROLE`)
  cannot `renounceRole` it either until the cooldown ends (`PARAM_ADMIN_ROLE` can still be
  renounced). Verify all recipient addresses carefully before broadcast (`MultisigKeyCutover` and
  `VerifyProtocolKeyState` verify on-chain bytecode exists, `code.length > 0`, on all five incoming
  multisig addresses via `_requireMultisigCode`, while `AcceptMultisigOwnership` scopes these checks
  by branch: main/risk/pause/treasury multisig code checks run when `ACCEPT_MAIN=true`, and the
  oracle multisig code check runs when `ACCEPT_ORACLES=true`, `I-2`; note `I-9`: `code.length > 0`
  prevents empty EOAs on the wrong chain, but would still accept an EIP-7702 delegated EOA or a
  non-Safe contract — operators must independently verify Safe owners and signing threshold on the
  target chain before cutover).
  `MultisigKeyCutover` updates each contract before starting that contract's transfer (and starts the
  `MarketRegistry` and `CollateralVault` default-admin transfers last), **but starts the
  `ClearingHouse` transfer before updating routers and oracles** — so after an interrupted run, a
  started `ClearingHouse` transfer does **not** mean all router and oracle changes are finished
  (rerun and verify end-state before accepting). Both `MultisigKeyCutover` and
  `AcceptMultisigOwnership` refuse a router or oracle without the freeze. Both acceptance and
  `VerifyProtocolKeyState` print every router's splits and every CuOracle's parameters, and with
  `EXPECT_PARAMS=true` require `EXPECT_TRADE_TO_FUND_BPS`, `EXPECT_LIQ_TO_FUND_BPS`,
  `EXPECT_CU_MAX_PRICE_MOVE_BPS`, `EXPECT_CU_MIN_TIME_INTERVAL`, `EXPECT_CU_MIN_COMMIT_REVEAL_DELAY`
  and `EXPECT_CU_MAX_COMMIT_AGE` (and `EXPECT_CU_MAX_HANDOVER_DRIFT_BPS` when set).
  The scripts also revoke what the retiring key granted to other addresses, read from each
  contract's own enumeration: payout authorizations on every insurance fund
  (`InsuranceFund.authorizedCount` / `authorizedAt`; the ClearingHouse keeps its own), whitelisted
  liquidators (`ClearingHouse.whitelistedLiquidatorCount` / `whitelistedLiquidatorAt`; only the
  required `NEW_LIQUIDATOR` stays), the allowlist manager (set to `ALLOWLIST_MANAGER`, default
  none), and `MarketRegistry` / `CollateralVault` role holders (`AccessControlEnumerable`; only the
  multisigs stay). The cutover sweeps before the handover, the acceptance sweeps again once the
  multisig holds the authority (except the allowlist manager, which acceptance only verifies against
  `ALLOWLIST_MANAGER` and never overwrites), and the verifier fails on any grantee left. A ClearingHouse proxy
  upgraded in place only lists liquidators whitelisted after the upgrade, so list every retiring
  liquidator the retiring key ever whitelisted **excluding `NEW_LIQUIDATOR`** in `OLD_LIQUIDATORS`
  (from the `LiquidatorWhitelistUpdated(liquidator, true)` events; `CutoverBase.requireFreshKeys`
  refuses `OLD_LIQUIDATORS` containing `NEW_LIQUIDATOR` in all three scripts whether or not it is
  already whitelisted): those, `OLD_LIQUIDATOR` and `OLD_ADMIN` are removed and checked by mapping in all three scripts.
  Between the cutover and the acceptance, owner levers on every router, fund, vAMM, ClearingHouse,
  and oracle are frozen while pending, and `AcceptMultisigOwnership` runs `requireSnapshotUnchanged`
  plus branch-scoped checks: when `ACCEPT_MAIN=true`, it verifies main/risk/pause/treasury multisig
  code and runs pre-broadcast checks requiring `PAUSE_GUARDIAN_MULTISIG`, `TREASURY_MULTISIG`, and
  `ClearingHouse.allowlistManager() == ALLOWLIST_MANAGER` (`I-1`) to match what the cutover
  installed (aborting pre-broadcast rather than silently overwriting router `treasuryAdmin`,
  overwriting `allowlistManager`, or leaving no pause guardian on env mismatch, `I-1` / `I-4` /
  `I-19`), and after main acceptance, as defense in depth, re-verifies `_requireRouterTreasuries`
  and `allowlistManager` and repeats the liquidator, payout, and role sweeps; when
  `ACCEPT_ORACLES=true`, it verifies oracle multisig code and after oracle acceptance revokes the
  publisher roster again on every CuOracle and requires `ORACLE_PUBLISHER` to be its only
  publisher (enforcing exclusivity when `publisherCount()` succeeds; otherwise `_requirePublishers`
  verifies `ORACLE_PUBLISHER` and the retiring roster without enforcing exclusivity). `VerifyProtocolKeyState` checks all of these
  enumerated/known-set bindings, **except** that (matching the snapshot scope below) it does **not**
  check traders allowlisted by the old key (not enumerable) or arbitrary extra routers outside the
  named/market routers that a known fund accepts (and `CutoverBase.stateSnapshot` pins the immutable
  `transferCollateralOracle` intent flag and `collateralOracle` address rather than live ownership
  state — **note `I-10`**: setting `TRANSFER_COLLATERAL_ORACLE=false` skips collateral-oracle
  ownership checks in both cutover and verification, so only use it when the collateral oracle
  genuinely cannot be transferred and independently verify `OLD_ADMIN` does not still own it — while `OLD_ADMIN` is validated against `ClearingHouse.owner()` at cutover initiation and in
  `AcceptMultisigOwnership`'s main acceptance path while `ClearingHouse.owner() != MAIN_ADMIN_MULTISIG`
  — it is **not** compared with the owner in the oracle-only acceptance path (`ACCEPT_MAIN=false`),
  or after `ClearingHouse` has already been accepted, `I-6`).
  No incoming key (`MAIN_ADMIN_MULTISIG`, `ORACLE_ADMIN_MULTISIG`, `ORACLE_ANCHOR_PUBLISHER`, `RISK_PARAM_MULTISIG`,
  `PAUSE_GUARDIAN_MULTISIG`, `TREASURY_MULTISIG`, `ORACLE_PUBLISHER`, `NEW_LIQUIDATOR`,
  `ALLOWLIST_MANAGER`) may be `OLD_ADMIN`, `OLD_ORACLE_PUBLISHER`, an `OLD_ORACLE_PUBLISHERS` address,
  `OLD_LIQUIDATOR` or an `OLD_LIQUIDATORS` address: all three scripts refuse it
  (`CutoverBase.requireFreshKeys`).
  The cutover records a snapshot of the owner/admin-settable configuration (`CUTOVER_SNAPSHOT`,
  listed in `CutoverBase.stateSnapshot`) that the acceptance and the verifier require unchanged; that
  only proves nothing it records moved after the cutover. Sets a contract cannot enumerate are
  recorded over what the scripts know. For each CuOracle it records, next to the publisher count,
  whether ORACLE_PUBLISHER is a publisher; the cutover leaves it the only one, so a count of one pins
  the publisher set. For each fund it records which of the market routers and of the accounts the
  scripts name (the keys and core contracts, `CutoverBase.knownAccounts`) it accepts as fee routers.
  For the assets a market's index or funding oracle reads it records which each CuOracle supports and
  each MultiAssetOracle registers. The vAMM reserves move with every trade, so only the time of the
  owner's last `resetReserves` is recorded. Not recorded: the allowlisted trader set (not enumerable,
  and managed in the window by `ALLOWLIST_MANAGER`, while the owner's path is frozen), a router
  outside those named that a fund accepts, and assets no market reads. It records configuration only,
  so trades, funding settlements, price publishes, liquidations and fee sweeps during the window do
  not invalidate it: reserves, open interest, funding indices and clocks, prices, balances and
  pending fee ledgers are left out. A vAMM's quote token, which the
  first funding settlement of its market binds, is recorded as the registry market's quote token
  while unbound, and all three scripts require a bound one to equal it.
  What runs must also be the audited build, and all three scripts refuse to run without these pins,
  each an address plus the keccak256 of its runtime code: `EXPECT_CH_IMPL` /
  `EXPECT_CH_IMPL_CODEHASH` (the ClearingHouse proxy's implementation), `EXPECT_CH_LOGIC`,
  `EXPECT_CH_FUNDING`, `EXPECT_CH_LIQUIDATION`, `EXPECT_CH_VIEWS` and their `_CODEHASH` (the modules,
  read from `ClearingHouse.modules()` and `ClearingHouseLogic.viewsModule()`), and `EXPECT_VAMM_IMPL`
  / `EXPECT_VAMM_IMPL_CODEHASH` (comma-separated, pairwise: every implementation a vAMM proxy may
  run). **Pin scope:** these `EXPECT_*` pins cover **only** the `ClearingHouse` implementation/modules
  and `vAMM` implementation(s) — they do **not** pin `CollateralVault`, `MarketRegistry`,
  `FeeRouter`, `InsuranceFund`, oracles/adapters, or the proxy contracts themselves (matching
  `script/MultisigKeyCutover.s.sol`; verify those non-proxy contracts and proxy shells separately).
  The multisig signers obtain these values independently of the retiring key:
  1. Check out the audited commit and build it with the repository's `foundry.toml` (same compiler
     version and settings): `forge build`.
  2. Take each address from the deployment transaction the multisig reviewed (the implementation
     deployment and `upgradeToAndCall`), not from the proxy, and read its runtime code:
     `cast code <address> --rpc-url <rpc>`.
  3. Compare that code with the compiled runtime code
     (`forge inspect <Contract> deployedBytecode`), ignoring only the immutable positions listed by
     `forge inspect <Contract> immutableReferences` (`ClearingHouse`: its logic, funding and
     liquidation addresses and the UUPS self address; `ClearingHouseLogic`: the views address;
     `ClearingHouseLiquidation`: the logic and funding addresses; `vAMM`: the UUPS self address), and
     check that those immutables hold the expected module addresses. The CBOR metadata at the end
     matches when the sources and settings match.
  4. Pin the address and `cast keccak $(cast code <address> --rpc-url <rpc>)` of each.
  None of these scripts has a fallback address: `CLEARING_HOUSE`, `MARKET_REGISTRY`,
  `COLLATERAL_VAULT`, `FEE_ROUTER`, `INSURANCE_FUND`, `CU_ORACLE` (zero when no market reads a
  CuOracle), `COLLATERAL_ORACLE` and, for the acceptance and verification, `OLD_ADMIN` must be set.
  Before acting, each script requires every address to hold code and the set to agree with itself
  (`CutoverBase.requireConsistent`): the registry, ClearingHouse and vault name each other, the vault
  prices through `COLLATERAL_ORACLE`, every market's router, fund and vAMM belong together and to this
  ClearingHouse, and the env router, fund and CuOracle are ones the markets use. The ClearingHouse
  upgrade scripts likewise require `CLEARING_HOUSE_PROXY`. Testnet scripts acting on hard-coded
  addresses guard chain id via `ChainGuard.requireChain` (Sepolia or BattleChain testnet) or
  `ChainGuard.requireTestnet` (`DeployWithMocks`) at entry (with most multi-broadcast scripts
  re-checking before each broadcast; `DeployBytestrike_BattleChain`, `FixIndexPrice`,
  `SeedCuOracle`, and `DeploySepoliaH100` guard entry/selected broadcasts, and
  `FixSafeHarborAndAttackMode` checks `block.chainid == 627` directly via `_assertBattleChainEndpoints`).
- **Sender-surcharge collateral.** For a collateral token that takes an extra amount from the sender
  on transfer, a withdrawal also debits that surcharge from the withdrawing account's vault balance,
  and reverts when the remaining balance cannot cover it. The protocol's own transfers of such a
  token stay within what they hold for it: fee pushes, `sweepFees` and `sweepFundingSurplus` withdraw
  through `CollateralVault.withdrawWithin`, which sends less so that the vault's whole debit fits the
  booked amount (what was not debited stays booked and backed, and goes out with a later sweep);
  `InsuranceFund.payout` books what the fund actually lost and pays what fits its balance; and the
  fee router sends the fund's share within the router's balance when the treasury's share cannot absorb
  the surcharge (deferring the fund share both when the route budget is exhausted and when a
  deferred-pool catch-up transfer is judged uneconomic — `UneconomicCatchUp`, where the net surcharge
  drawn from the reserved pool strictly exceeds `toFund` delivered to the fund, in which case raw
  top-ups alone do not resolve it; larger or accumulated smaller receipts can resolve an uneconomic
  catch-up once `toFund >= max(surcharge - actualAmount, 0)`, and separately, the active owner can
  use `settleOwed()` whenever the router can deliver `totalOwed()` in full, including transfer
  costs).
  These budgeted transfers (`BudgetedTransfer.sendWithin`) follow one rule: less than the whole is
  sent only on proof that the whole does not fit what the holder may spend (the target: the smaller
  of its budget and its balance). It assumes the holder's balance falls by the amount sent plus a
  surcharge that does not shrink as the amount grows (flat, proportional, both, rounded either way,
  or capped), so a transfer never costs less than its amount and costs more for more. The
  whole is tried first; if it goes through within the budget it is sent. Otherwise the proofs are:
  - the whole went through but cost more than the budget (it is undone);
  - the whole is more than the target;
  - a probe (a smaller transfer to the same recipient, zero included, always undone) went through
    at a surcharge that puts the whole plus that surcharge above the target;
  - the token reverted the whole with OpenZeppelin 5's `ERC20InsufficientBalance` naming the holder
    with a balance below what was needed. No other message counts, and no message counts about
    another account.
  Every other failure of the whole is bubbled, so a pause, a deny list on either side, an allowlist
  that does not include the recipient, a minimum transfer, a cooldown or rate limit, a per-transfer limit, a refusing recipient
  or a token returning false reverts, in whatever order the token checks them.
  The same facts size what is sent: a probe of `y` that went through at a surcharge `s` shows every
  amount up to the smaller of `y` and the target less `s` to fit, and every amount from the larger of
  `y` and the target less `s` plus one not to fit (as does an amount the token named the holder short
  for). Probes narrow the two bounds: first the whole less one unit (or the target); while nothing
  has gone through, half of that, then zero, then one, then the widest gap between two failed
  amounts whose failures differ in kind (a minimum transfer below, a shortage above) is bisected;
  once something has gone through, amounts interpolated between the costs measured, bisecting once
  two fail. At most 10 probes size a part (26 while nothing has gone through); then, while
  amounts right above the largest one shown to fit were never probed, the gap up to the smallest
  failure or amount shown not to fit above it is bisected (at most 16 more). The largest amount shown
  to fit is sent. Parts go out one after the other, each sized against what is left, at most three;
  the surcharge of the smallest amount that went through at a positive surcharge also bounds the
  next part, since no larger amount costs less surcharge (a free move, zero say, bounds nothing; nor
  does a zero that goes through count as a move that went through for the 26-probe budget). A probe
  between the two bounds that failed other than by the token naming the holder short is a refusal,
  which may hide what the holder could pay (a limit, a cap), the one amount right above a part
  included. Nothing is kept between transfers, and the only failure read as a shortage is
  `ERC20InsufficientBalance` naming the holder (the kind of other failures only steers where the
  next probe goes).
  - While the whole is not shown not to fit, the parts must deliver all of it, or the whole's failure
    is bubbled (a per-transfer limit refusing a whole that fits the target is crossed in up to three
    parts, else reverts).
  - Once it is, a part is final when the rest is shown not to fit what is left with no refusal between
    the bounds, and no earlier part stopped short of a refusal with amounts between them never
    probed. After a final part, what is left is sent best effort (a failure, such as a per-block
    limit, ends the transfer and keeps what was sent); before one, a failed part, or three parts
    without a final one, bubble the whole's failure. So a refusal is crossed in parts or reverts, and
    never silently cuts what fits.
  - Nothing at all is therefore sent only when, besides the proof, no amount is shown to fit and no
    probe below the smallest amount shown not to fit was refused (zero and one are among the first
    probes), or when the fund refused a pull of the whole for delivering it nothing (dust under a
    recipient-side fee). After parts a limit forced, a rest the fund refuses for the same reason is
    kept the same way.
  Without a refusal, a part stops short of the largest amount that fits only if the probes run out
  with amounts between it and the smallest amount shown not to fit never probed.
  The fee router sends the fund's share the same way, and every move, probes included, is the fund's
  real pull (`InsuranceFund.onFeeReceived`), so the fund's own checks run each time; a share the fund
  refuses because it delivered nothing stays with the treasury, and a zero push routes nothing.
  `ClearingHouse.sweepFees` pushes each of a router's two ledgers in its own self-call: a ledger whose
  push fails stays booked in full and is reported (`FeeSweepFailed`, with the revert data), and the
  other ledger is still swept, so a dust ledger whose share the router cannot prove too small (below)
  does not hold back the other — **with one post-socialization exception (`ClearingHouseFunding.sweepFees`)**:
  after a socialized loss cut, when each ledger holds 1 raw unit, the router's balance is 2 raw
  units, and 1 unit cannot be withdrawn alone (`_fitDebit(..., 1, 1) == 0`), `sweepFees` does **not**
  isolate the two ledgers and instead withdraws 2 units in one transfer and invokes both callbacks
  directly (requiring clean 2-unit delivery `rec == 2 && deb == 2` and zero remaining balance, so a
  rejection by either callback reverts the whole sweep). During trade and liquidation execution, eager fee pushes
  (`ClearingHouseFunding.pushFeeEager`) reject **any** single-hop transit burn (`burned != 0`,
  catching both sender-surcharge and recipient-fee tokens on the vault-to-router transfer) and leave
  the fee booked for explicit `sweepFees` (which requires `activeOwner` whenever burn occurs; note
  that a second-hop router-to-fund burn is not measured by `ClearingHouse` on the eager push). When no ledger moved anything and a push failed, the sweep reverts
  with the first failure and keeps both booked, so a pause, a deny list or a fund refusing the router
  still revert it when both ledgers send the fund a share (both pushes fail). Outside the combined
  `(1, 1)` post-socialization dust branch above, when one ledger's fund
  target is 0 (either `tradeToFundBps` / `liqToFundBps` is 0, or `oldOwed == 0` and
  `actualAmount * bps + carry < 10_000` so `share == 0` and `target == 0`), that
  ledger's push does not touch the fund and goes through, so the sweep succeeds for it, and the
  ledger whose push the fund refused stays booked and backed, reported by `FeeSweepFailed` with the
  token's revert data: nothing is lost, and a later sweep sends it once the fund accepts again
  (in the `(1, 1)` post-socialization dust branch, however, both callbacks run directly in one
  call without isolation, so either callback reverting reverts both ledgers).
  What the rule makes revert, since no transfer can tell these from a refusal:
  - A holder that can move no positive amount under a token that does not name it short, when no
    move that goes through shows a surcharge ruling out the whole: a flat surcharge `s` reported with
    the token's own message (or by returning false) and a balance below `s` (a zero transfer costs `s`
    and fails too); a minimum transfer `m` and a balance below what sending `m` costs; a proportional
    surcharge rounded up, its own message, and a balance of one unit (zero moves free and shows
    nothing, one unit costs two). Where a zero move is refused outright, as the fund refuses a zero
    pull from the fee router, the flat-surcharge window is a balance of at most `s`: such a fee
    ledger stays booked and is swept on its own (above).
    An insurance payout of such a balance reverts the same way until the fund is topped up (anyone
    can donate what it lacks); the liquidation drawing on it reverts with it, so what the fund holds
    is never socialized. The fund keeps no record of earlier transfers or failures and runs no probe
    of its own, so a pause, a freeze, a deny list, a per-block cap or a cooldown, whatever the token
    does with zero transfers and whatever the fund's history, makes a payout revert, never pay less.
    Under a token that names the holder short with OpenZeppelin 5's error the fund pays 0 instead
    whenever that error is what the token reports (the token's own account that the fund lacks the
    tokens), and the liquidation goes on down the shortfall waterfall. A token that checks its pause
    or deny list before the balance reports the pause or block instead, so the payout reverts.
  - Under a surcharge rounded up and reported with the token's own message, the rounding a measured
    probe does not rule out: e.g. a payout of 101 from a fund of 106 under 5% rounded up (the probe of
    100 at 105 leaves 101 possible; 101 costs 107 and fails). The failure right above the part is a
    refusal for all the transfer can tell (a cap refusing exactly there fails alike), so it reverts.
    A token that names the holder short pays 100 here.
  - A surcharge that is zero up to some amount `X` and then jumps past the target: no probe shows it,
    so the parts must deliver the whole, which needs it to be at most three times `X`. A donation can
    push a draining payout's tracked balance above that, as it can push a fund above a per-transfer
    limit.
  - A refusal between the bounds that three parts do not get past: a per-transfer limit below about a
    third of what fits or that the probes do not pin down to the unit, or a shortage the token does
    not name under a surcharge that grows by more than one unit per unit sent (a step, or a rate
    above 100%), until the rest is shown not to fit. Only the token's design brings these about.
  - A part shown to fit that the token refuses (below a minimum transfer, say) before a final part.
  A budgeted transfer of a token without a surcharge goes through whole and runs no probe **when the
  initial whole transfer succeeds**, so `test_LiquidationGas` (no insurance draw) is unchanged; if a
  non-surcharge token rejects the initial whole transfer (for example due to a pause, deny-list, or
  per-transfer cap), `BudgetedTransfer` still executes its binary-search probes before paying in parts
  or reverting, increasing gas on that call (`I-3`). An insurance payout is one budgeted
  transfer and nothing else: a token without a surcharge, or a surcharge that fits, goes through
  whole on the first try with no probe **when that initial whole transfer succeeds**, and the fund's own bookkeeping of donations, fees and surplus
  runs no probe at all. The transfers that bring a fee share or a funding surplus to the fund are
  budgeted transfers like any other: under a sender-surcharge token, a market's funding surplus swept
  out of the vault (`sweepFundingSurplus`, through `CollateralVault::withdrawWithin`) and a fee share
  that does not fit the router's balance (`FeeRouter`) are sized by probes when their whole does not
  fit. Under a
  sender-surcharge token whose whole does not fit, the payout is sized by probes like any budgeted
  transfer: roughly 5,000 to 35,000 gas more per probe, depending on the token, with at most 26
  probes per part and three parts. No probe is ever sent above the holder's balance on purpose. In the draining-liquidation gas test (a surcharge token throughout), a
  draw that fits whole costs 272,108 gas, one whose surcharge the token reports with OpenZeppelin 5's
  error 434,225, and one whose surcharge probes show 413,856.
- **Supported quote tokens.** A market's quote token must be one of: a plain ERC20 that moves exactly
  the amount asked (USDC, WETH and the like), or one that also takes a sender surcharge that does not
  shrink as the amount grows (flat, proportional, both, rounded either way) and reports a shortage
  with OpenZeppelin 5's `ERC20InsufficientBalance` naming the sender, and only for a real shortage of
  the sender's balance: a token that also reports a freeze, a partly frozen or locked balance, or any
  other restriction with that error is not supported, because the protocol reads that error as the
  balance being short and would pay less instead of reverting. Sender-surcharge dust
  auto-zeroing (a payout of a balance too small to send anything out of pays 0) and paying what fits
  where a surcharge's rounding leaves the last units in doubt rely on that error. Other surcharge
  tokens (a shortage reported with the token's own message, by returning false, or with no data) are
  not supported: under them a payout of such dust, or one whose rounding no probe rules out, reverts
  until the fund is topped up (it pays less only where a transfer that goes through proves it), which is safe and never socializes what the fund holds. A token's
  shortage must also revert without consuming all the gas it is given (not an invalid opcode or
  `assert`, as in some legacy tokens); such a token makes a refused transfer run out of gas and
  revert. Pausable and deny-listing tokens are supported: a pause or a block reverts the operation
  that hits it, whatever it does with zero transfers, including every insurance payout, with one
  exception that moves nothing: under a surcharge token that reports `ERC20InsufficientBalance`
  before checking its pause or deny list, a balance too small to send anything out of (an insurance
  fund's dust, or a vault balance below one transfer's surcharge) pays 0 as it would unpaused,
  because the token's first answer is that nothing fits. Not supported, and to be refused at market listing (the
  registry owner's review of the token): minimum transfers, per-transfer or per-block limits,
  cooldowns and rate limits, rebasing or balance-shrinking tokens, tokens with **stepped**
  surcharges (or surcharges that jump by more than 1 unit per unit sent), and tokens that **catch
  an out-of-gas failure and revert with custom error data** (or other non-standard gas-sensitive
  reverts, which could let a caller pick a gas limit that causes `BudgetedTransfer` to read the
  revert as a shortage/refusal and shorten an insurance payout). Safety (never sending more than
  its budget or booking an unproven loss) and liveness for the edge cases listed above are
  guaranteed only for **supported** quote tokens (unlike the excluded rebasing, stepped-surcharge,
  or gas-sensitive custom-error tokens above; on standard pausable or deny-listing tokens, a
  restriction makes an insurance payout revert rather than pay less or 0 while the fund holds what
  it tracks).
- **Quote-token valuation and stablecoin depeg policy (`_parValueX18`, Issue #7 SW-04b).** Realized PnL,
  funding, trade fees, and liquidation penalties settle at 1:1 quote-token par (`_pnlToQuoteUnits`), so
  non-USD quote tokens (such as WETH) retain full fee and penalty precision when markets publish
  quote-denominated indices (`Base/Quote`). Margin collateral is valued in the same unit, at par less
  the haircut (`amount * (1 - haircutBps / 10000)` in quote units): every market's index is published in
  its quote token, so a quote depeg moves the index and the vAMM mark together and does not mark margin
  down a second time. The quote oracle price is still read, so a token that cannot be priced still
  values at 0 (or reverts where valuation is strict). **Every market's index must be published in its
  quote token, quote denomination is chosen when a market is listed, and a live market's index must
  NEVER be re-denominated** (re-denominating a live index reprices every open position by the
  depeg ratio and can liquidate one side). During a sustained stablecoin depeg, limit new exposure with
  `setOpenInterestCaps(marketId, safeNet, safeNet)` where
  `M = floor(X0 * (r - 1) / (r + 1))`, `r = sqrt((10_000 + imrBps) / (10_000 + liqPenaltyBps))`,
  and `C = safeNet = floor(2 * M / 3)` (`script/SafeOiCaps.sol`; default normal gross cap
  `G = maxGrossOI = 2 * C` so `G + C <= 2 * M`). On-chain, `ClearingHouseViews.checkOpenInterestCaps`
  computes `side` directly as the **actually growing side**
  (`longOIAfter > longOIBefore ? longOIAfter : (shortOIAfter > shortOIBefore ? shortOIAfter : 0)`
  when `maxNetOI != 0`, else `0`) and requires `_towardIndex` whenever `gross > G` **OR**
  `(side > C && 2 * side > G)`, capping non-toward opens at `T = max(floor(G / 2), C)` while
  preserving toward-index arbitrage up to `B = floor((G + C) / 2) <= M` and enforcing
  `2 * side <= G + C` directly on the growing side (so on any pre-cap legacy market with `L > M`,
  growing the smaller side past `B` also reverts `ExceedsMaxGrossOI()`, `L-1`); combined with
  short-side `removeMargin` `imrPrice = max(mark, index, entryPriceX18)`, this global cross-book
  bound keeps base reserve in `[X0 - M, X0 + M]`, blocks single-block sweeps, opposite-OI sweeps,
  1-block gross-cap ratchets, multi-block zero-arb swing sweeps, and centered 1-block `(B, B)`
  saturation while positions remain at initial margin (`imrBps`, `M-1`). Under default `G = 2C`
  (`T = C`), `B - C` (`= floor(C / 2)`) is available initially starting from `(C, C)` (on the 10%/2%
  `X0 = 1000` fixture: `M = 18.874646269279064341`, `C = 12.583097512852709560`,
  `G = 25.166195025705419120`, `B = 18.874646269279064340`, `B - C = 6.291548756426354780`), and
  remaining per-side custody headroom is path-dependent: `R_L = max(0, B - L)` on the long side and
  `R_S = max(0, B - S)` on the short side — **upper bounds on custody headroom**, NOT unconditional
  executable trade size (actual opens are also subject to net cap `C`, toward-index direction once
  `gross > G` or `(side > C and 2 * side > G)`, no-crossing, and execution constraints), and returning to a centered
  mark does **not** replenish consumed capacity (`max(0, B - C - abs(n))` held only for a single
  one-way move from `(C, C)`). **Accepted V1 single-curve design boundary (`M-1`, see Known Design
  Trade-Offs item 8):** (i) `R_L = max(0, B - L)` and `R_S = max(0, B - S)` are path-dependent upper
  bounds on per-side custody headroom; (ii) repeated alternating small index moves (e.g., `0.05%` x 26 round trips,
  `0.1%` x 13 round trips, or `0.5%` x 3 round trips (two index updates each) on default 10% IMR / 2% penalty / `X0 = 1000` parameters) while existing
  holders remain open can fill both sides to `(B, B)`, preventing new opens (including toward-index
  arbitrage) until positions close or are liquidated while funding accrues on the mark-index gap
  (the one-side OI bound `B <= M` holds, which keeps custody solvent while open positions retain
  initial margin (`imrBps`) — note that sustained funding in a saturated market can still erode
  margins below IMR — and closes/reductions/liquidations remain unconditionally exempt from OI caps); (iii) custom `(M, M)` and depeg `(safeNet, safeNet)` cap
  profiles have `T = C = B` (zero extra arb reserve above `T`); and (iv) holding fees
  (`MAX_HOLDING_FEE_BPS_PER_YEAR = 10_000` = 100% APR) do **not** economically outweigh a persistent
  2% index gap (~268% APR break-even on attacker gross OI). **Saturation monitoring & response
  runbook (`M-1`):** monitor `L / B` and `S / B` with alerts when either side exceeds `C` and at
  `90%` of `B`; if a market saturates toward `(B, B)`, reduce `kFunding` / `frMax` via
  `vAMM.setParams`, optionally enforce the trader allowlist (`setAllowlistEnforced(true)`), or list
  a replacement market; **NEVER** raise OI caps past `G + C <= 2 * M`. Discrete vAMM
  quote-reserve `ceil`/`floor` truncation introduces at most `~1e-19` sub-wei relative rounding at
  the endpoint (absorbed by integer cap truncation / fees). Operators who want tighter caps covering
  multi-hour funding erosion down to maintenance margin (`mmrBps`) can substitute `mmrBps` in place
  of `imrBps` at the cost of a narrower mark-tracking band — note this does **not** leave zero
  residual gap, because holding fees or an owed penalty share taken from a sibling's margin can
  still reduce a profitable position's margin further. Exact cross-book caps, active new-open
  **mark-tracking bands** starting from zero net OI with unoccupied gross headroom (at `±C`,
  whereas on a balanced market at `(C, C)`, only `B - C = floor(C / 2)` of initial per-side headroom
  remains, NOT the full `±C` band), and worst-case **`±M` curve
  envelopes** (reachable via closes/liquidations or custom `(M, M)` caps):
  Sepolia H100 (`10,000` base @ 10% IMR / 2% penalty): exact `M = 188746462692790643415`
  (`~188.75e18`), `C = 125830975128527095610` (`~125.83e18`),
  `G = 251661950257054191220` (`~251.66e18`), `B - C ≈ 62.92e18`, zero-OI tracking band
  **`[-2.47%, +2.56%]`** (`±M` curve envelope `[-3.67%, +3.88%]`); Sepolia batch (`10,000` base @
  10% IMR / 2.5% penalty): exact `M = 176525578729315976352` (`~176.53e18`),
  `C = 117683719152877317568` (`~117.68e18`), `G = 235367438305754635136` (`~235.37e18`),
  `B - C ≈ 58.84e18`, zero-OI tracking band **`[-2.31%, +2.40%]`** (`±M` curve envelope
  `[-3.44%, +3.63%]`); 5% IMR / 1.5% penalty (`1,000` base): exact `M = 8475184989496662623`
  (`~8.48e18`), `C = 5650123326331108415` (`~5.65e18`), `G = 11300246652662216830` (`~11.30e18`),
  `B - C ≈ 2.83e18`, zero-OI tracking band **`[-1.12%, +1.14%]`** (`±M` curve envelope
  `[-1.67%, +1.72%]`). **Post-upgrade cap reconciliation & pre-existing OI (`L-1`):** `max(L, S) <= M`
  is **not** retroactively enforced on pre-existing open interest before caps are tightened;
  existing live markets still configured with legacy `4x` gross caps **must** reconcile OI caps to
  `G + C <= 2 * M` (`SafeOiCaps.reconcileSafeOiCaps`, automated by `UpgradeClearingHouse`) right
  after upgrading `ClearingHouseViews`, operators must require strictly **zero open interest**
  (`totalLongOI == 0 && totalShortOI == 0`) before raising `imrBps` with recalculated caps or
  loosening caps (and before reducing `x0`), and `UpgradeClearingHouse` emits non-reverting readiness
  warnings when live OI exceeds `M` or CH/vAMM OI mismatches exist without pausing the market —
  readiness warnings do not abort an executed upgrade; a market whose safe caps cannot be computed
  is skipped with a warning, and after an executed upgrade caps are not adjusted if current caps
  cannot be read; in the `!chDone` branch (when the broadcaster does not own `ClearingHouse` or
  every listed market's `vAMM`), the script may already have upgraded any `vAMM`s owned by the
  broadcaster and prints calldata for unowned vAMMs and for the `ClearingHouse` (even if the
  broadcaster owns `ClearingHouse`), leaving the `ClearingHouse` upgrade pending;
  the operator must keep any warned market restricted until live OI `<= M` and
  `SafeOiCaps.requireSafeOiCaps` passes. Do **not**
  set `maxGrossOI` to `0` (which disables the gross cap), do **not** set `maxNetOI` to `0` (a gross-only
  cap exempts toward-index opens and re-opens the `H-1` / `M-1` skew-migration drain), and do **not**
  attempt offsetting trades under `(safeNet, safeNet)` (they exceed the gross cap and move the mark
  the wrong way). Keep the market **unpaused** during ordinary depeg operation so closes and
  liquidations continue to work. **NEVER call `resetReserves` or lower `imrBps` while old positions
  are open (`M-1` / `L-4` / `I-11`):** when the index drifts outside the mark-tracking band and requires
  re-centring (or when lowering `imrBps`), execute the **zero-OI** re-centring runbook:
  (1) While unpaused, call `setAllowlistEnforced(true)` (stopping non-allowlisted opens across all
  markets while closes stay possible; restricting `setRiskParams` to `minPositionSize = 0,
  maxPositionSize = 1` alone still permits 1-wei opens and is not a hard zero-open freeze), require
  voluntary exits from healthy holders (liquidations alone cannot close healthy positions) while
  liquidating any underwater positions, and verify exact zero OI (`totalLongOI == 0 && totalShortOI == 0`)
  before resetting — `resetReserves` requires exact zero OI for depth changes (and exact balanced OI
  for price-only resets) and cannot clear residual dust OI, so if a residual dust position prevents
  reaching exact zero OI, list a replacement market instead (`L-4`);
  (2) `pauseMarket(marketId, true)` to freeze OI at zero;
  (3) Before a large downward `resetReserves` (or depth reduction), lower `vAMM` reserve floors
  (`setMinReserves`) so new reserves remain `>= 2x` the floors (`MAX_FLOOR_BPS = 50%`);
  (4) Call `vAMM.resetReserves` (max price step `max(floor(currentPrice / 10), 1 wei)` per call,
  1-hour cooldown; repeat if needed) and/or update `imrBps`;
  (5) Restore `vAMM` reserve floors (`setMinReserves`) and normal `minPositionSize` /
  `maxPositionSize`, and recalculate/update `SafeOiCaps` (`maxNetOI` / `maxGrossOI`, `I-4`; note
  `UpgradeVAMMWithReserveProtection.s.sol` targets one hardcoded Sepolia proxy address
  `0x3f9b634b9f09e7F8e84348122c86d3C2324841b5` not listed in deployment files, and only runs
  `resetReserves` / `setMinReserves` / cap reconciliation when OI is zero AND the listed market is
  paused — skipping with a warning otherwise);
  (6) `pauseMarket(marketId, false)` (and restore allowlist setting).
- **Versions that go together.** The ClearingHouse calls `CollateralVault.withdrawWithin`,
  `CollateralVault.accounted`, `CollateralVault.recordIn`, `CollateralVault.quoteOracleRestoredAt`,
  `InsuranceFund.onSurplusReceived` (the funding surplus is paid from the vault straight into the
  fund) and measures the actual `CollateralVault` balance delta (`_drawInsurance`, rather than
  reading the return value of `InsuranceFund.payout`). Run a ClearingHouse implementation of
  this revision only against a vault and insurance funds of this revision (`UpgradeClearingHouse.s.sol`
  preflights vault compatibility): against older ones fee pushes stay booked, wipeout/reopen custody
  checks revert, and surplus sweeps revert. The CollateralVault of this revision (share
  index, `totalBalances`, `socializeLoss`, `accounted`, `quoteOracleRestoredAt`) is a fresh deployment:
  its storage differs from the previous vault's, and `vault` / `marketRegistry` cannot be replaced on a
  live `ClearingHouse` proxy (full redeployment required). Each fund
  must authorize the ClearingHouse (constructing the fund with the proxy does it).

### Known Design Trade-Offs & Acknowledged Behaviors

The following edge-case trade-offs and operational behaviors were explicitly analyzed during security review and accepted/documented by design:

1. **Post-wipeout FIFO profit haircut ordering & funding-epoch rollovers (`CL-03`, `I-5`, `L-1`, `L-2`, `R4-I-1`, `R5-D03` — `ClearingHouseLogic` / `ClearingHouseViews` / `ClearingHouseFunding`):** During an active quote-token wipeout (`wipedOut[token] == true`), closing winners' realized profits are capped strictly to available recognized vault custody above all liabilities, funding pots, and surplus (`ClearingHouseLogic._settleTradePnL`), preventing winner payouts from worsening vault solvency (note that after a funding shortfall with an open loser whose winner was already paid — see `R5-L-4` and the wipe-out reopen runbook — `fundingPot` can temporarily exceed held vault tokens until the open loser is liquidated or the deficit is covered via `coverWipeoutHole`). Winners who close earlier receive available liquidity first-come, first-served (FIFO) until custody is exhausted or recapitalized via `coverWipeoutHole`. **Written-off profit (`ProfitHaircut`) is permanently absorbed and never owed again.** Similarly, when a Step-4 pot cut only partially reduces a market's funding pot, the surviving pot balance remains in `fundingPot` (never confiscated into `fundingSurplus`) and existing claims settle FIFO alongside subsequent funding inflows; however, a later epoch roll (triggered when `fundingPot == 0` during a wipe-out or at reopen) cancels **both** unpaid receiver claims **and** payer funding debt owed to receivers (including solvent payers who could pay; across an epoch roll, voided pre-roll receive funding / claim credit is netted against pre-roll debt first and surviving `fundingDebtSurplus` is capped at the remaining net `due`, rather than unconditionally surviving in full) — including in a market whose pot was drained by ordinary payouts while its payer is still solvent (`L-1`, `R4-I-1`). Conversely, a nonzero `fundingPot` skips the epoch roll, allowing an unfunded pre-wipe-out claim to draw from new funding after reopen (`L-2`).
2. **Pre-liquidation vAMM out-of-band spot push & keeper mark restoration (`DR-L033`, `I-7` — `ClearingHouseLiquidation`):** Because `liquidate()` enforces `_checkLiquidationMark` (preventing liquidations at a manipulated off-band mark), a counterparty can temporarily delay a liquidation by pushing the vAMM mark outside the band at market cost, and a keeper/arbitrageur must trade the mark back toward the index before liquidations resume. Restoring the mark into the band requires margin/collateral, vAMM reserve room (or mark-restoring trades through breached floors), and an allowlisted account when `allowlistEnforced` is active. Operators should run funded, allowlisted mark-restoring arbitrage bots alongside whitelisted liquidation keepers.
3. **Operational governance bound on `CuOracle.updateMaxPriceMoveBps` (`DR-L026`, `L-4`, `I-25` — operational invariant, not contract-size deferred):** `CuOracle` is intentionally decoupled from per-market risk parameters so multiple markets can share one asset feed. Operators **must** ensure `CuOracle.maxPriceMoveBps` satisfies the exact short-side zero-shortfall bound `maxPriceMoveBps * (10_000 + mmrBps - liqPenaltyBps) <= liqPenaltyBps * 10_000` (194 bps at 5% MMR / 2% penalty; 185 bps at 10% MMR / 2% penalty; `CuOracle` defaults to `190` bps and `SafeOiCaps.requireSafePriceStep` enforces this in active listing scripts; existing live 200-bps `CuOracle` instances must call `updateMaxPriceMoveBps` within the strictest applicable market bound — e.g. `<= 194` bps / `190` bps at 5%/2%, or `<= 185` bps at 10%/2% — before rerunning listing scripts).
4. **Chainlink aggregator phase upgrade operational workflow (`DR-L028`, `L-23`, `I-1`, `R4-I-12`, `R5-L-9`, `R5-D18`, `R5-D19`, `R6-L-1` — operational behavior, not contract-size deferred):** When a Chainlink proxy upgrades its underlying aggregator phase, `Oracle.priceResumedAt` (price feeds) and `Oracle.sequencerGraceEndsAt` (L2 sequencer uptime feeds) hold the 30-minute liquidation reaction window open until the phase upgrade is acknowledged via permissionless `Oracle.recordPriceResume(symbol)` (which updates `feedPhase` only once the price is readable and the sequencer is up; note `I-1`: when `priceStalePeriods[symbol] != 0` and a nonzero `feedPhase` was recorded while the price feed call reverts, `Oracle._resumeTime` returns `block.timestamp`, so `recordPriceResume` starts the window at the **call timestamp** rather than recovery time) or owner setters `setPriceFeed` / `setPriceStalePeriodForToken` (via `Oracle.keepsPriceRecovery`, which acknowledge `feedPhase` on feed replacement or while the price is readable after the change), or via `Oracle.recordSequencerResume()` (or owner `setSequencerUptimeFeed` for `sequencerFeedPhase`; `Oracle.recordSequencerResume` has no effect while the sequencer is down or in its grace period, and persists `sequencerRestoredAt`, which can therefore also hold a grace-end timestamp that the current uptime feed still reports). Until that acknowledgement runs (and through the resulting 30-minute reaction window), **`removeMargin` and non-pure-reduction `openPosition` calls (new opens, increases, and flips) are also blocked** (via `checkLiquidationWindow` reverting `LiquidationReactionWindow()`) in addition to liquidations, while pure reductions, voluntary closes (**still subject to the same-quote sibling health checks** in `ClearingHouse.closePosition` / `ClearingHouseViews.hasLiquidatable` and Closing a Position step 2: an active, readable-index liquidatable same-quote sibling blocks closing a healthy sibling — and because `removeMargin` is blocked during the window, margin held by the healthy sibling cannot be moved to the weak one, though free collateral can still be added via `addMargin` / `deposit` / `depositMargin` — **except** that paused or unreadable-index siblings are skipped with an adverse-side band check, and during an active quote-token wipe-out a full close also admits a same-quote sibling liquidatable solely due to `fundingDebt` with `equity >= MMR`), margin top-ups, and **`withdraw`** (which also remains open during market pauses, allowing a trader whose positions stay above maintenance margin to withdraw free collateral above reserved margin — if price moves further adversely before liquidations resume, the insurance fund and then depositors bear any resulting shortfall; see `R6-L-1` below) remain open. **Furthermore, until the phase upgrade is acknowledged (via `Oracle.recordPriceResume` or an owner `setPriceFeed` / `setPriceStalePeriodForToken` call via `Oracle.keepsPriceRecovery` on feed replacement or while the price is readable after the change), only seconds where both the old and new phase were readable count; once the old aggregator has been silent longer than the stale period, funding and holding-fee accrual stops completely (0 live seconds) for all markets using that quote token even though `getPrice` still works, and settlements advance the clock so that lost time never comes back (`R5-L-9`).** Monitoring/keepers should watch for `LiquidationReactionWindow()`, acknowledge phase upgrades promptly via `recordPriceResume(symbol)` / `recordSequencerResume()` (`script/FundingKeeper.s.sol` inspects phase state via view probes first and broadcasts both only when an unacknowledged phase mismatch is detected on a readable feed), and settle often (cross-phase searches can exceed the 32-read `onIndexPublish` budget and emit `FundingPublishDeferred`). On-chain support covers proxy-only cross-phase price history & single-pass batch live seconds (`Oracle.sol`, compatible with Arbitrum One's ACL-restricted aggregators, per-phase bounds via `phaseAggregators` with fallback to the live aggregator's `minAnswer`/`maxAnswer` on proxies without `phaseAggregators` (`R5-D18`), and dual-phase pre-acknowledgement intersection whose pre-round-1 bridging assumes a Chainlink proxy never switches to a new aggregator with zero historical rounds yet — if it did, up to 1 hour before round 1 could be charged, whereas Arbitrum One upgrades pushed round 1 39–364 hours before switching (`R5-D19`)), sequencer phase tracking for the reaction window (note `R4-I-12`: the sequencer uptime history walk stops conservatively at round 1 of the current phase — Arbitrum One's uptime feed is phase 1), superseded cross-slot anchor reveals (`L-20` / `R4-L-18` / `R5-L-8`: `_tryHandoverAnchorStep` rejects any superseded anchor step that would empty the dual-band overlap window with `latestPrices[assetId].price`; publishers should clamp to the dual-band overlap during a handover), and `commitPrice` deadlines (`L-24`).
5. **Sub-unit holding-fee precision discard (`CL-27`, `D23` — `ClearingHouseLogicBase`):** `ClearingHouseLogicBase._holdingFeeGrowth` uses integer floor division over `(rateBpsPerYear * 1e14) * (live - at) / (365 days * 1e18)`. At 1 update/second, lost precision is bounded at `~3.15e-11` quote units per base unit per year and is accepted as negligible dust.
6. **Loss-bearing isolation rules & debt-only full closes (`R5-I-1`, `L-2`, `I-18` — issue #1 design choices):** When a losing position is liquidated, its shortfall draws from the account's quote vault balance (free collateral + reserved margin) and then taps the insurance fund and socializes losses to depositors **without** seizing unrealized profit in the same account's other open markets; the account can later close its profitable market and withdraw that profit — including via Round 9's voluntary **full close** when pending funding/holding-fee debt creates debt-only liquidation with `equity >= MMR` (remaining `L-2` edge cases: a whitelisted keeper can act first, two debt-only positions on the same quote token still block each other outside a wipe-out, and partial closes or `equity < MMR` positions remain blocked). In addition, two related loss-bearing rules apply by design (`I-18`): (a) a partial depositor cut (`CollateralVault.socializeLoss`) cuts vault balances only and does **not** touch other traders' open unrealized profits, and (b) quote tokens are strictly isolated, so an account bankrupt in one quote token can still withdraw collateral held in another quote token.
7. **Arbitrum One USDC Chainlink `1.05` `maxAnswer` limit (`L-4`):** Chainlink's current Arbitrum One USDC/USD phase-3 OCR2 aggregator enforces `maxAnswer = 1.05` USD. The aggregator rejects reports above `1.05` (so the feed ages out as stale), and `Oracle.sol` also rejects answers at the `1.05` bound — halting `closePosition` and `liquidate` while the market index continues moving. When price returns below `1.05` (or when the owner switches to another feed), closes resume immediately while liquidations remain closed for the 30-minute reaction window. Operators should pre-vet a fallback USDC/USD feed without the `1.05` upper cap.
8. **Per-side toward-index OI cap & accepted V1 single-curve `M-1` design boundary (`ClearingHouseViews.checkOpenInterestCaps`):** To enforce cross-book custody safety (`2 * side <= G + C <= 2 * M`) directly on the **actually growing side** (`side = longOIAfter > longOIBefore ? longOIAfter : (shortOIAfter > shortOIBefore ? shortOIAfter : 0)` when `maxNetOI != 0`, else `0`; blocking smaller-side growth past `B` on pre-cap legacy markets too, `L-1`) while blocking centered 1-block `(B, B)` saturation, `ClearingHouseViews.checkOpenInterestCaps` requires `_towardIndex` whenever `gross > maxGrossOI` OR `(side > maxNetOI && 2 * side > maxGrossOI)`, capping non-toward opens at `T = max(floor(G / 2), C)` while preserving toward-index arbitrage up to `B = floor((G + C) / 2) <= M`. Under default `SafeOiCaps` (`C = floor(2 * M / 3)`, `G = 2 * C`, `T = C`), `B - C` (`= floor(C / 2)`) is available initially starting from `(C, C)` (on the 10%/2% `X0 = 1000` fixture: `M = 18.874646269279064341`, `C = 12.583097512852709560`, `G = 25.166195025705419120`, `B = 18.874646269279064340`, `B - C = 6.291548756426354780`). The following V1 single-curve boundaries are explicitly accepted:
   - **(i) Path-dependent custody headroom (`R_L`, `R_S`):** Remaining per-side custody headroom is `R_L = max(0, B - L)` on the long side and `R_S = max(0, B - S)` on the short side. `R_L` and `R_S` are **upper bounds on custody headroom** (NOT unconditional executable trade size — actual opens are also subject to net cap `C`, toward-index direction once `gross > G` or `(side > C and 2 * side > G)`, no-crossing, and execution constraints). Returning to a centered mark does **not** replenish consumed capacity (`max(0, B - C - abs(n))` held only for a single one-way move from `(C, C)`).
   - **(ii) Alternating small index moves & `(B, B)` saturation:** Repeated alternating small index moves (e.g., `0.05%` x 26 round trips, `0.1%` x 13 round trips, or `0.5%` x 3 round trips (two index updates each) on default 10% IMR / 2% penalty / `X0 = 1000` parameters) while existing holders remain open can fill both sides to `(B, B)`, preventing all new opens (including toward-index arbitrage) until positions close or are liquidated while funding accrues on the mark-index gap. The one-side OI bound `B <= M` holds, which keeps custody solvent while open positions retain initial margin (`imrBps`) — note that sustained funding in a saturated market can still erode margins below IMR — and closes/reductions/liquidations remain unconditionally exempt from OI caps.
   - **(iii) Custom `(M, M)` and depeg `(safeNet, safeNet)` cap profiles:** Both satisfy `T = C = B`, leaving zero extra arbitrage reserve above `T`.
   - **(iv) Holding-fee economics:** `MAX_HOLDING_FEE_BPS_PER_YEAR = 10_000` (100% APR) does **not** economically outweigh a persistent 2% index gap (~268% APR break-even on attacker gross OI), so holding fees are **not** claimed to neutralize `M-1`.
   - **Operational runbook:** Monitor `L / B` and `S / B` with alerts when either side exceeds `C` and at `90%` of `B`. If a market saturates toward `(B, B)`, reduce `kFunding` / `frMax` via `vAMM.setParams`, optionally enforce the trader allowlist (`setAllowlistEnforced(true)`), or list a replacement market. **NEVER** raise OI caps past `G + C <= 2 * M`.

#### Additional Operational & Accepted Design Notes

- **H-1 / M-1 / L-1 / L-4 Exact cross-book OI caps, short `removeMargin` entry floor & zero-OI re-centring (`H-1`, `M-1`, `L-1`, `L-4`, `I-11`, `SW-04b` / `#7b` / `L-32`):** Because realized profits settle on the vAMM curve while margin health is checked at the index price, `ClearingHouseViews.checkOpenInterestCaps` computes `side` directly as the **actually growing side** (`longOIAfter > longOIBefore ? longOIAfter : (shortOIAfter > shortOIBefore ? shortOIAfter : 0)` when `maxNetOI != 0`, else `0`) and requires `_towardIndex` whenever `gross > maxGrossOI` OR `(side > maxNetOI && 2 * side > maxGrossOI)`, capping non-toward opens at `T = max(floor(G / 2), C)` while preserving toward-index arbitrage up to `B = floor((G + C) / 2) <= M` and enforcing `2 * side <= G + C` directly on the growing side (`L-1`); `ClearingHouseViews.removeMargin` floors short-side `imrPrice` at `max(mark, index, entryPriceX18)`, and every market **must** enforce `G + C <= 2 * M` where `M = floor(X0 * (r - 1) / (r + 1))` and `r = sqrt((10_000 + imrBps) / (10_000 + liqPenaltyBps))` — configured via `script/SafeOiCaps.sol` as `C = maxNetOI = floor(2 * M / 3)` paired with `G = maxGrossOI = 2 * C` (`T = C`). Remaining per-side custody headroom is path-dependent: `R_L = max(0, B - L)` and `R_S = max(0, B - S)` (upper bounds on custody headroom, NOT unconditional executable trade size; `B - C` is available initially from `(C, C)` and returning to a centered mark does NOT replenish consumed capacity; see Known Design Trade-Offs item 8 for the accepted V1 single-curve `M-1` boundary, where repeated alternating small index moves such as `0.05%` x 26 round trips, `0.1%` x 13 round trips, or `0.5%` x 3 round trips (two index updates each) can fill both sides to `(B, B)`, plus the monitoring/response runbook: alert when either side exceeds `C` and at `90%` of `B`, reduce `kFunding`/`frMax` via `vAMM.setParams`, optionally enforce allowlist, or list a replacement market — NEVER raise caps past `G + C <= 2 * M`). Distinguish the active new-open **mark-tracking band** at `±C` starting from zero net OI with unoccupied gross headroom (on a balanced market at `(C, C)`, only `B - C` of initial per-side headroom remains, NOT the full `±C` band) from the worst-case **`±M` curve envelope** reachable via closes/liquidations or custom `(M, M)` caps: Sepolia H100 `10,000` base @ 10% IMR / 2% penalty: exact `M = 188746462692790643415` (`~188.75e18`), `C = 125830975128527095610` (`~125.83e18`), `G = 251661950257054191220` (`~251.66e18`), `B - C ≈ 62.92e18`, zero-OI tracking band **`[-2.47%, +2.56%]`** / `±M` curve envelope `[-3.67%, +3.88%]`; Sepolia batch `10,000` base @ 10% IMR / 2.5% penalty: exact `M = 176525578729315976352` (`~176.53e18`), `C = 117683719152877317568` (`~117.68e18`), `G = 235367438305754635136` (`~235.37e18`), `B - C ≈ 58.84e18`, zero-OI tracking band **`[-2.31%, +2.40%]`** / `±M` curve envelope `[-3.44%, +3.63%]`; 5% IMR / 1.5% penalty `1,000` base: exact `M = 8475184989496662623` (`~8.48e18`), `C = 5650123326331108415` (`~5.65e18`), `G = 11300246652662216830` (`~11.30e18`), `B - C ≈ 2.83e18`, zero-OI tracking band **`[-1.12%, +1.14%]`** / `±M` curve envelope `[-1.67%, +1.72%]`. This blocks single-block sweeps, opposite-OI sweeps, 1-block gross-cap ratchets, and multi-block zero-arb swing sweeps while positions remain at IMR (discrete vAMM quote-reserve `ceil`/`floor` truncation introduces at most `~1e-19` sub-wei relative rounding at the endpoint, absorbed by integer cap truncation / fees; substituting `mmrBps` for `imrBps` covers multi-hour funding erosion down to MMR at a narrower band, but does **not** leave zero residual gap because holding fees or an owed penalty share taken from a sibling's margin can still reduce a profitable position's margin further). **`L-1` pre-existing OI & upgrades:** `max(L, S) <= M` is **not** retroactively enforced on pre-existing open interest before caps are tightened — reconcile legacy `4x` gross caps immediately after upgrading `ClearingHouseViews`, require strictly **zero open interest** (`totalLongOI == 0 && totalShortOI == 0`) before raising `imrBps` with recalculated caps or loosening caps (and before reducing `x0`), and heed `UpgradeClearingHouse` non-reverting readiness warnings when live OI exceeds `M` or CH/vAMM OI mismatches exist (`UpgradeClearingHouse` does not pause the market; the operator must keep any warned market restricted until live OI `<= M` and `SafeOiCaps.requireSafeOiCaps` passes). Note that voluntary closes and liquidations are uncapped (so `|netOI|` can temporarily exceed `maxNetOI`), IMR is checked at opens/margin-removals rather than continuously maintained, and protocol-level curve-unwind margining is deferred to V2 due to core EIP-170/3860 headroom. Publish every market's index in its quote token (margin is valued at par less the haircut, `_parValueX18`, Issue #7), choose quote denomination at listing and never re-denominate a live index; during a sustained stablecoin depeg tighten to `setOpenInterestCaps(marketId, safeNet, safeNet)` (never `maxNetOI = 0`, and never use offsetting trades under `(safeNet, safeNet)`). **Never call `resetReserves` or lower `imrBps` with old positions open:** follow the zero-OI re-centring runbook (`L-4`): (1) While unpaused, call `setAllowlistEnforced(true)` (blocking non-allowlisted opens across all markets while closes stay possible; restricting `setRiskParams` to `minPositionSize = 0, maxPositionSize = 1` alone still permits 1-wei opens and is not a hard zero-open freeze), require voluntary exits from healthy holders (liquidations alone cannot close healthy positions) while liquidating any underwater positions, and verify exact zero OI (`totalLongOI == 0 && totalShortOI == 0`) — `resetReserves` requires exact zero OI for depth changes (and exact balanced OI for price-only resets) and cannot clear residual dust OI, so list a replacement market if residual dust prevents reaching exact zero OI; (2) `pauseMarket(marketId, true)` to freeze OI at zero; (3) before a large downward `resetReserves` or depth reduction, lower `vAMM` reserve floors (`setMinReserves`) so new reserves remain `>= 2x` floors; (4) call `vAMM.resetReserves` (max price step `max(floor(currentPrice / 10), 1 wei)` per call, 1-hour cooldown; repeat if needed) and/or change `imrBps`; (5) restore reserve floors and normal `minPositionSize` / `maxPositionSize`, and recalculate/update `SafeOiCaps` (`maxNetOI` / `maxGrossOI`); (6) `pauseMarket(marketId, false)` (and restore allowlist setting).
- **Pre-liquidation mark push + next-block unwind (`M-6`):** The tx-scoped EIP-1153 guard blocks atomic same-transaction liquidation sandwiches, and the block-scoped lock blocks further trades in the same block once cumulative normalized liquidation volume in the market reaches the threshold (`0.1%` of the lowest base reserve any swap of the block started from at 20 bps and above, half the fee's share below, any fill on a zero-fee or wiped-out market; see step 3 above), but a trader or liquidator can still move the mark within the band before a liquidation and unwind in the next block (in the same block only after a liquidation below that threshold, whose own price impact cannot pay the sandwich's two fees; extra fill loss falls on the liquidated trader, the insurance fund, and — once the insurance fund is empty — depositors pro rata). Tightening `setLiquidationPriceBand(marketId, 100)` (where `mmrBps - liquidationPenaltyBps > 100`) limits single-fill extraction but carries real trade-offs: liquidations are refused sooner when the mark drifts and can be delayed more cheaply by pushing the mark out of band. Rely on non-colluding whitelisted liquidators (per `M-5`) and funded mark-restoring arbitrage bots.
- **Block-lock renewal & Arbitrum block numbers (`R4-L-5`, `R4-I-22`, `R5-D05`):** The block-scoped liquidation volume lock can still be renewed across consecutive blocks by a whitelisted liquidator taking threshold-sized slices; **while the lock is renewed, healthy traders cannot close positions on that market and can become liquidatable if the price moves against them** (`R5-D05`). Mitigate by running an independent keeper that liquidates the full remainder on-chain (and removing any misbehaving liquidator). `_currentBlock` reads `ArbSys.arbBlockNumber()` on Arbitrum One (`42161`), Arbitrum Sepolia (`421614`), and Arbitrum Nova (`42170`), falling back to `block.number` elsewhere (no other Arbitrum/Orbit deployment is planned).
- **Band-capped partial liquidation thinning (`R4-L-6`, `R5-D04`):** A band-capped partial liquidation skips the post-liquidation margin-ratio check on the remainder so large positions remain liquidatable, which can leave the remaining position thinner (or bankrupt) than before when its margin ratio was below `mmrBps - liquidationPenaltyBps`; when the remainder is liquidated bankrupt, the shortfall is paid by the market's insurance fund, and after it by all quote-token depositors (`R5-D04`).
- **Wipe-out exit edge cases (`R4-L-3`, `R4-L-7`, `R4-L-20`, `R5-L-1`):** During a wipe-out, (a) a full close beside a debt-only sibling skips `checkCloseFill` only when quote vault `balance == 0` and no other skipped sibling independently requires the band check (bit `2`); whenever any leftover balance remains or bit `2` is set, `checkCloseFill` enforces the **adverse**-side liquidation price band (with a 1-unit quote adjustment; favorable fills beyond the opposite bound remain permitted — close debt-only positions before winning positions when out of band on the adverse side); (b) a debt-only full close reverts if it hits a vAMM reserve floor while pushing the mark out of band; and (c) any position below maintenance margin (`equity < MMR`) reverts on `closePosition` with `PositionLiquidatable` (`ClearingHouse._closePosition`) and cannot use `depositMargin` while `wipedOut[token]` is set — with two harms (`R5-L-1`): (i) a losing trader willing and able to pay from their wallet is refused too (balance is 0 -> `equity < MMR` -> `PositionLiquidatable`, even with sufficient wallet approval; the position can only be liquidated, routing its loss to the insurance fund or wipe-out hole; wallet pulls during a wipe-out only apply to positions passing health checks), and (ii) healthy positions of the same account on the same quote token are trapped because any single non-paused sibling position with a readable index and `equity < MMR` blocks closing all other same-quote positions (`ClearingHouseViews.hasLiquidatable`; paused siblings and unreadable-index siblings are skipped), letting other winners drain remaining custody and permanently increase haircuts while liquidation waits (or reverts while mark is out of band). Two ways out do exist: (1) `closePosition` succeeds again once the index moves in the position's favor (bringing `equity >= MMR`), and (2) `addMargin` works once the account has sufficient unreserved free collateral in the vault (`ClearingHouse.addMargin`).
- **Index-outage top-up & owed-penalty exit recovery (`R4-L-22`, `R4-L-23`, `R4-I-13`, `I-14`):** (a) The 30-minute post-outage liquidation reaction window follows the quote token's oracle only, not the market index oracle (`R4-I-13`); (b) because `depositMargin` leaves carried funding debt stored during an index outage, an account that also owes a liquidation penalty share should deposit more than the exact debt during an index outage so the next settlement does not leave unpaid debt (`R4-L-22`); and (c) outside an active quote-token wipe-out, when `balance <= owed` penalty units, any reduction/close that realizes a loss or incurs a trade fee not covered by realized profit — and any voluntary full `closePosition` (with `equity >= MMR`) whose unpaid `fundingDebt` is not covered by realized profit — reverts with `InsufficientQuoteCollateral` or `InsufficientQuoteForFee` (a partial reduction of a position with unpaid `fundingDebt` fails the preceding liquidation/health checks — `PositionLiquidatable` for the target position itself in `ClearingHouse._closePosition` before sibling checks, or `HasLiquidatablePosition` raised by `ClearingHouse.openPosition` (or for a liquidatable sibling in `_closePosition`) based on the bitmask returned by `ClearingHouseViews.hasLiquidatable` — before collateral/fee checks; note also that `ClearingHouseLiquidation.lockMarginTopUp` allows `depositMargin` to cure carried `fundingDebt` even when equity is above IMR, within at most 1 raw unit of sub-RAY rounding slack). Recover while deposits are open via `deposit` for at least `owed - balance + lossUnits + feeUnits + netFundingDebtUnits` in quote-token units (where `netFundingDebtUnits` converts unpaid `fundingDebt` net of `fundingRoundCreditX18` to quote-token units rounded up, alongside `owed` penalty units, `balance`, realized `lossUnits`, and `feeUnits`; higher when multiple same-quote positions share the debit cap, plus a sub-RAY rounding buffer) or exit at a realized profit in quote-token units exceeding `owed - balance + feeUnits + netFundingDebtUnits` (`R4-L-23`; note also `I-14`: with an owed penalty share, a reduction whose loss is covered or a profitable close of a position without reserved margin can still be refused, and previously used margin weight `_unowedSpend` stays stored after a deposit restores balance).
- **Quote-wide excess allocation & shared `InsuranceFund` policy (`L-3`, `R5-L-2`, `R5-L-3`):** **Operational policy: all markets sharing a quote token MUST share a single `InsuranceFund`** (as the deployment scripts do). Unowned recognized custody excess booked at zero-OI reopen or via `reclaimVaultExcess` (which requires `wipedOut == false` and zero open interest across every market of that quote token; `coverWipeoutHole` works only before reopen while `wipedOut == true`) is credited to `fundingSurplus[ids[0]]` (the first listed market's insurance fund for that quote token). With separate funds per quote token: (a) liquidating an open loser whose loss was already borne by a winner haircut (`hole < 0`) draws that market's fund in Step 1 while later booking the resulting unowned excess to `ids[0]`'s fund, transferring tokens across separate funds (`R5-L-2`); (b) liquidating an account bankrupt across two markets spends the account's full quote balance on whichever market is liquidated first, so liquidation order determines whether a funded fund or depositors pay (`R5-L-3`); and (c) for ordinary tokens, anyone can call `sweepFundingSurplus` and move shared `fundingSurplus` cover into a single market's insurance fund. If an operator ever intentionally ran separate funds on one quote token, keepers should liquidate the market with the emptiest fund first.
- **Protected pot & unsettled surplus socialization (`L-4`, `L-5`):** Any protected socialized pot units present cancel the whole-unit part of unbooked `fundingSurplusCarryX18` (`left % unitX18` sub-unit remainder stays) rather than only the socialized units (`L-4`), leaving those cancelled protocol-share units in `fundingPot` without an owner. On a `toPot` funding shortfall, a bankrupt payer's own unpaid `fundingDebtSurplus` is dropped before invoking `coverShortfall` (`ClearingHouseLogic._settleFundingDebt`), and Step 2b cancels `min(wholeUnitCarry, remainingShortfall)` from the target market's unbooked `fundingSurplusCarryX18[marketId]` (`ClearingHouseViews.coverShortfall`) before applying Step 2.5 haircut credit or Step 3 depositor socialization; however, any protocol surplus not yet booked into `fundingSurplus` or `fundingSurplusCarryX18[marketId]` (e.g. still sitting in unsettled accounts or sibling markets' carry) is not deducted before Step 3, so depositors can still be socialized for more than receivers ultimately claim once the insurance fund, already-booked `fundingSurplus`, `marketId`'s whole-unit carry, and eligible haircut credit are exhausted, with any subsequently cancelled protocol-share units staying in `fundingPot` without an owner (`L-5`). Keepers should settle accounts before liquidating one that is bankrupt from funding.
- **vAMM `resetReserves` limits, zero-OI re-centring order & `SafeOiCaps` recalculation (`L-1`, `L-4`, `L-11`, `L-12`, `M-1`, `I-3`, `I-4`, `I-11`, `R4-I-15`):** On-chain, depth changes require zero open interest (`totalLongOI == 0 && totalShortOI == 0`) while price-only resets accept balanced open interest (`totalLongOI == totalShortOI`); **however, operationally you must NEVER call `resetReserves` or lower `imrBps` while old positions are open**, because moving the curve under old entries breaks the `M-1` cross-book custody bound (and `resetReserves` shifts exit value between sides). Zero-OI re-centring runbook (`L-4`): (1) While unpaused, call `setAllowlistEnforced(true)` (blocking non-allowlisted opens across all markets while closes stay possible; restricting `setRiskParams` to `minPositionSize = 0, maxPositionSize = 1` alone still permits 1-wei opens and is not a hard zero-open freeze), require voluntary exits from healthy holders (liquidations alone cannot close healthy positions) while liquidating any underwater positions, and verify exact zero OI (`totalLongOI == 0 && totalShortOI == 0`) before resetting — `resetReserves` cannot clear residual dust OI, so if a residual dust holder prevents reaching exact zero OI, list a replacement market instead; (2) `pauseMarket(marketId, true)` to freeze OI at zero; (3) before a large downward `resetReserves` or depth reduction, lower `vAMM` reserve floors (`setMinReserves`) so new reserves remain `>= 2x` floors (`MAX_FLOOR_BPS = 50%`); (4) call `vAMM.resetReserves` (max price step `max(floor(currentPrice / 10), 1 wei)` per call, 1-hour cooldown; repeat if needed) and/or change `imrBps`; (5) **mandatory (`I-4`)**: restore reserve floors and normal `minPositionSize` / `maxPositionSize`, and recalculate/update `SafeOiCaps` (`maxNetOI` / `maxGrossOI`); note `UpgradeVAMMWithReserveProtection.s.sol` targets one hardcoded Sepolia proxy address (`0x3f9b634b9f09e7F8e84348122c86d3C2324841b5`, not listed in deployment files), only resets reserves / sets floors / reconciles caps when OI is zero AND the listed market is paused (skipping with a warning otherwise), preserves stricter custom caps (calling `configureSafeOiCaps` only when caps were unset or matched the old default — including `curGross` within `[oldDefaultGross, oldDefaultGross + 2]` from legacy rounding, `I-8` — else `reconcileSafeOiCaps`, which caps default gross at `2 * safeNet` and logs explicitly when existing caps are left unchanged), logs both live and post-reset target caps when owners differ, and warns to keep paused and re-run after the 1h cooldown if the 10% step limit clamped the post-reset mark >1 bps from index (`I-3`); (6) `pauseMarket(marketId, false)` (and restore allowlist setting).
- **Listing, oracle-swap & risk-parameter operator checklist (`I-4`, `I-10`, `I-19`, `R4-I-11`, `R4-I-17`, `R4-I-19`, `R4-I-20`, `R6-L-3`):** (a) `addMarket` allows up to a 5% initial mark-vs-index gap (wider than typical 1.5%–3% liquidation bands, ~0.06% quote-reserve first-trader gain) — initialize vAMM mark price directly at the live index price (`R4-I-11`); (b) neither `MarketRegistry.setOracle` (`R4-I-17`) nor `CollateralVault.setOracle` / `oracleSymbol` changes (`R4-I-20`) compare the new price/scale against the old price or mark — pause first and verify asset and decimal-scale parity in scripts before swapping; (c) `setRiskParams` accepts a zero `liquidationPenaltyBps` or a tiny unscaled `penaltyCap` (e.g. `1000` instead of `1000e18`, leaving keepers unpaid) — verify 18-decimal scaling and nonzero keeper incentives before calling (`R4-I-19`), require strictly **zero open interest** (`totalLongOI == 0 && totalShortOI == 0`) before raising `imrBps` with recalculated caps or loosening OI caps (`L-1`; never lower `imrBps` while old positions are open), and **recalculate and update `SafeOiCaps` (`maxNetOI` / `maxGrossOI`) whenever `imrBps` or `liqPenaltyBps` change** (`I-4`); (d) `MarketRegistry.setMarketParams` sets `feeBps`, `feeRouter`, and `insuranceFund` together in one call — read the live `feeBps` first when queuing a router/fund change so a stale fee is never restored (`I-10`); (e) `SafeOiCaps.requireSafeIndexOracleStep` fails closed on push oracles lacking `maxPriceMoveBps()` (`I-19`); and (f) `MarketRegistry.addMarket` performs listing-time static probes on `vAMM` (`registry()`, `clearinghouse()`, `getMarkPrice()`, `oracle()`, six cumulative funding-index views, `totalLongOI()`, `totalShortOI()`) and validates the index oracle (`indexSource()`, `priceUpdateCount()`, `priceUpdateAt()`, live `getPrice()` + mark-deviation check, applicable `CuOracle` cadence bounds, and `marketRegistry()` probed on the publisher — while `IndexWiring.requireListable` preflights index-source identity, nonempty history, publisher-registry wiring, and listener capacity), which catch accidental stubs/legacy vAMMs at listing time but cannot prevent a non-audited or upgradeable custom contract from reverting later (e.g. during `ClearingHouseViews.coverShortfall` / `_rollFundingEpoch` on wipe-outs/reopens and `ClearingHouse.pokeQuoteMarkets`); because listed markets cannot be removed, `MARKET_ADMIN_ROLE` must only list audited `vAMM` proxies (never stateful or reverting custom contracts) (`R6-L-3`).
- **`withdraw` open during reaction window & market pauses, blocked during stale index (`R6-L-1`, `I-2`):** While ANY open market's index oracle is unreadable/stale for an account, `ClearingHouse.withdraw` reverts for ALL withdrawals of that market's quote token (even 1 wei of free collateral above margin, and the position cannot be closed until the index recovers; other quote tokens are unaffected, `I-2`). Conversely, once indices are readable, unlike `removeMargin` (which is blocked), `ClearingHouse.withdraw` remains open during the 30-minute post-outage liquidation reaction window and during market pauses, allowing a trader whose positions stay above maintenance margin to withdraw free collateral above reserved margin (and owed penalty units). If price subsequently moves further adversely before liquidations resume, the insurance fund (and then depositors via pro-rata vault socialization) bears the resulting shortfall. Free collateral is likewise withdrawable at any time prior to an outage or pause, and `ClearingHouse` retains `307 B` of EIP-3860 initcode headroom with 64 B constructor args (`371 B` bare).
- **Closed-market & unreadable-index open-market payable funding claims skipped on liquidation (`R6-L-2`, `L-3`):** Because `ClearingHouseFunding.settleAccountFunding` visits only `_userActiveMarkets[account]` plus the liquidated market (and a full close removes a market from `_userActiveMarkets`), a liquidation ignores an already-payable funding claim sitting in a closed market, letting the insurance fund (and depositors once the fund is empty) cover the shortfall while the bankrupt account can still call `settleFunding(closedMarketId, account)` and withdraw that claim afterwards (bounded by `min(shortfall, claim)`). Similarly (`L-3`), `ClearingHouseFunding._settleFundingInternal` returns early for any **open** same-quote sibling market whose index oracle is currently unreadable (while `settleAccountFunding` continues settling other active markets), skipping already-accrued payable funding earned before the outage: if an account is bankrupt while holding an open position with earned funding in another same-quote market whose index is down, liquidation does not credit that earned funding first — so the insurance fund (and surplus/depositors once empty) covers up to `min(shortfall, payableFunding)`, and the account can collect that credit once the second index recovers (unless a wipe-out epoch roll clears it first). Liquidation keepers should call `settleFunding(closedMarketId, account)` for any closed market holding a payable claim before calling `liquidate`; unlike closed-market claims, keepers cannot pre-settle an open market while its index is down. `ClearingHouseFunding` retains `162 B` of EIP-170 runtime headroom.
- **CuOracle extreme cadence settings, Row 6 limits, unbounded adapters & stale signed reveals (`L-1`, `L-2`, `I-1`):**
  - **Extreme cadence & Row 6 limits (`L-1`, `I-1`):** An honest maker can reveal after `d` (`minCommitRevealDelay`) and peers can evict after `hold = min(2 * d + 60, bound - d, ceil(maxCommitAge / 2))`, leaving at most `hold - d` seconds safely shielded for reveal (potentially zero when Row 6 clears the shield). Extreme non-default settings accepted by on-chain setters (e.g. `d = 1200 s, maxCommitAge = 2401 s` -> `hold - d = 1 s`, or `d = 1799 s, maxCommitAge = 7200 s` -> `hold - d = 2 s`) leave only 1–2 s to reveal (current deployment script settings `d = 1 s, maxCommitAge = 3600 s, maxAge = 12 h` are unaffected with `hold - d = 61 s`). Furthermore, Row 6's freshness check leaves no extra tx-latency reserve below `cachedMinAge`, keeps the shield until `hold` elapses if a failing/malicious publisher reveals in the final second of `maxAge` and immediately recommits, and `SafeOiCaps.requireSafeOracleCadence` checks conservative `min(2 * d + 60, bound - d)` without the `ceil(maxCommitAge / 2)` cap or a `hold - d` margin. Always keep `min(2 * d + 60, bound - d, ceil(maxCommitAge / 2)) - d` comfortably above tx latency (e.g. `>= 60 s`), keep `maxAge` well above `2 * max(minTimeInterval, d) + hold + d` plus tx-latency headroom, and configure bounded (`maxAge != 0`) adapters on all production markets (when `minActiveMaxAge == 0` — no listed market reads the `CuOracle` through a bounded `maxAge != 0` adapter — an ordinary publisher, excluding publishers suspended in the current handover window, can monopolize the slot indefinitely by revealing and immediately recommitting each cycle, `I-1`).
  - **Stale signed owner/anchor reveals (`L-2`):** `CuOracle`'s commit hash binds only `(price, nonce)` (not maker, asset, or timestamp), `updatePrices` has no deadline, and outside a handover window the owner or confirmed anchor publisher may reveal a commitment submitted by any maker without price-band checks. If a signed owner/anchor reveal transaction (e.g., a pre-signed Safe tx) remains executable after its commitment expires or is replaced, an ordinary publisher can re-commit the old commitment hash as fresh (even without knowing the price) and executing that stale signed reveal would publish an out-of-band price and move `ownerAnchorPrices` (not possible during a handover window, where only the maker can reveal). **Never leave stale signed `updatePrices` multisig transactions executable** — invalidate/consume the multisig nonce immediately whenever a commitment expires or is superseded; a fresh commit/reveal only corrects the price afterwards and does not invalidate the stale signed transaction unless it consumes the same nonce.
- **Active-market & epoch gas operating limit (`I-1`, `M-2`, `I-17`):** Settlement and liquidation gas scales with active markets per account (enforced on-chain at `ClearingHouseLogic.MAX_ACTIVE_MARKETS = 12` **when adding a new market** — pre-upgrade accounts that already hold `> 12` active markets keep them until reduced, so inspect accounts before upgrading), missed funding rollover epochs (an account left unsettled across many consecutive wipe-out epoch rolls loops over each missed epoch), and listed markets per quote token. Measured local Anvil gas at 12 markets on a **solvent account using a few-round mock Chainlink feed**: `liquidate` 9.02M, `closePosition` 13.68M, `closePosition` with 1 sibling down 16.69M (within 0.5% of Sepolia's 16.78M tx gas cap; benchmark cold gas with a realistic multi-round feed and bankrupt-account paths before mainnet; Sepolia batch seed scripts require two distinct seed pairs via `SEED_LONG_PK`, `SEED_SHORT_PK`, `SEED_LONG_PK_2`, `SEED_SHORT_PK_2` — fresh seeds use the 9/10-market partition (`SafeOiCaps.useSecondSeedPair`), existing positions retain their wallet, and capacity preflight rejects planned new opens exceeding 12).
- **`coverWipeoutHole` reopen order, negative credit (`hole < 0`), `setPause` & dust threshold (`I-2`, `R5-L-4`, `L-1`, `I-10`):** **Reopen runbook requirements (`R5-L-4`, `L-1`, `I-2`, `I-10`):** (1) **strongly prefer reopening at zero OI** across all markets of that quote token; before calling `coverWipeoutHole` (which works only while `wipedOut == true`) or reopening deposits, liquidate every liquidatable position so old liquidatable losers consume any negative wipe-out credit (`hole < 0`) first (`coverWipeoutHole` only records the portion above `custodyDeficit` as hole reduction while open interest remains: `holeDrop = anyOI ? min(hole, max(received - deficit, 0)) : 0`), noting both that `coverWipeoutHole` also charges for losses of still-open losers that are then charged **again** upon liquidation (`I-2`, so close/liquidate old losers first whenever possible; ownerless excess can be booked via `reclaimVaultExcess` at zero OI) and that Step 1 does **not** clear `hole < 0` when an old loser recovered and is healthy; (2) because `wipeoutHole(quoteToken)` clamps negative values to `0`, operators checking for leftover negative credit before an early reopen must inspect the upper 128 bits of `_wipeoutState[quoteToken]` (slot `32` mapping) as `int128`; (3) if an early reopen with `hole < 0` and open OI is unavoidable (e.g. after a capped fill), pre-funding `InsuranceFund` with `|hole|` is **not** sufficient and depositing operator collateral via `CollateralVault.deposit` creates matching vault liabilities (so it does not cure a custody deficit) — pre-fund `InsuranceFund` for the maximum credible post-reopen shortfall (and, separately, cover any existing custody deficit via `coverWipeoutHole` while `wipedOut[token] == true` before reopening; `coverWipeoutHole` neither clears `hole < 0` nor substitutes for pre-funding `InsuranceFund` against future shortfalls); and (4) read live `withdrawPaused` via `CollateralVault.getConfig(token)` and call `setPause(token, false, liveWithdrawPaused)` so an active emergency withdrawal pause is never accidentally cleared. A dust-wipeout remainder can also cause `coverWipeoutHole` to ask for up to one dust threshold above strictly uncovered loss; funding it clears the stored hole so deposits can reopen (`I-2`).
- **`ClearingHouse` logic-module pairing (`R5-L-5`):** `ClearingHouse`'s constructor checks a version marker on `ClearingHouseFunding` (`fundingModuleV4()`), while validating `ClearingHouseLogic` via `viewsModule()` alone (preserving `ClearingHouse`'s `307 B` EIP-3860 initcode headroom with 64 B args; `371 B` bare). Always deploy a fresh `ClearingHouseLogic` alongside `ClearingHouseFunding` via `script/UpgradeClearingHouse.s.sol` / `script/DeployBytestrike.s.sol` rather than manually reusing an older `ClearingHouseLogic` address.
- **Surcharge-token deferred-share write-off & uneconomic catch-up (`I-16`, `I-17`, `R5-D13`):** On sender-surcharge quote tokens, a fund share is deferred when the route budget is exhausted or when a deferred-pool catch-up transfer is judged uneconomic (`UneconomicCatchUp`: net surcharge drawn from the reserved pool strictly exceeds `toFund` delivered; raw top-ups alone do not resolve it — larger or accumulated smaller receipts can resolve an uneconomic catch-up once `toFund >= max(surcharge - actualAmount, 0)`, and separately, the active owner can use `settleOwed()` whenever the router can deliver `totalOwed()` in full, including transfer costs). Deferred debt is capped at `min(shortfall, remaining)` where `remaining` is the unspent route budget (`budget - loss`); any shortfall exceeding `remaining` (when the remaining budget cannot cover it, with no minimum-delivery threshold) is written off and emits `FundShareWrittenOff`.
- **Position-flip event price & gas-burning custom index oracle (`I-16`, `I-12`):** (a) When an `openPosition` call reverses/flips an existing position (`ClearingHouse.openPosition` / `ClearingHouseLogic`), emitted `PositionOpened.entryPrice` and `TradeExecuted.executionPrice` report the blended execution price across both the closing and opening legs, while stored `position.entryPriceX18` is the exact opening-leg price (`I-16`); (b) `vAMM.pauseSwaps(true)` and `vAMM.setOracle` flush funding via `_indexPrice()` while unpaused, `vAMM.pauseSwaps(false)` probes the index directly only on a paused-to-unpaused transition, and an already-paused `vAMM` skips the old-oracle funding flush — so an already-paused `vAMM` can recover without an upgrade by calling `MarketRegistry.setOracle` to install a working oracle and then `MarketRegistry.pauseMarket(marketId, false)` (invoked through `MarketRegistry`, since only `MarketRegistry` can call `vAMM.setOracle` / `vAMM.pauseSwaps`), whereas an unpaused `vAMM` with a custom index oracle that burns all forwarded gas blocks both `MarketRegistry.pauseMarket(marketId, true)` (`vAMM.pauseSwaps(true)`) and `MarketRegistry.setOracle` (`vAMM.setOracle`) and requires a `vAMM` upgrade — repository oracles cannot fail this way (`I-12`).
- **Ownership handover preflight (`I-3`, `I-4`, `I-5`, `I-11`, `I-29`, `R4-I-21`, `R5-L-6`, `R5-L-7`, `R5-I-10`, `R5-D24`, `R5-D25`):** **Frozen setters during handover / 7-day cancel cooldown (`I-4`, `I-11`):** because `ClearingHouse.setWhitelistedLiquidator`, `MultiAssetOracle` / `UpdatableETHOracle` publisher setters, `FeeRouter.setTreasuryAdmin`, and `InsuranceFund.setAuthorized` are frozen while a transfer is pending or during a 7-day post-cancel cooldown, a lost/compromised sole liquidator, hostile push-oracle publisher, compromised treasury key, or unauthorized fund payout caller cannot be removed until the window/cooldown ends — for `MultisigKeyCutover` (which leaves only the single `NEW_LIQUIDATOR` address whitelisted), use a multi-keeper forwarder/executor contract as `NEW_LIQUIDATOR` to maintain redundant liquidator keepers during the handover window and add separate backup liquidators only **after** `VerifyProtocolKeyState` succeeds (adding them before verification fails `VerifyProtocolKeyState`), alongside pre-rotated push-oracle publishers, verified multisig treasury admins, and cleaned-up fund payout grantees BEFORE starting any handover (for manual handovers outside `MultisigKeyCutover`, pre-whitelist redundant verified liquidators beforehand). Before initiating a `ClearingHouse` ownership handover, ensure at least one whitelisted liquidator is registered (and an `allowlistManager` is set if `allowlistEnforced` is on), and **move any side role (`whitelistedLiquidators`, `allowlistManager`) off the intended new owner first** — otherwise, especially after a mistyped and cancelled nomination, `ClearingHouse` refuses the incoming owner while setters stay frozen for up to 7 days (`R4-I-21`; the same separation applies to `FeeRouter.treasuryAdmin` and `InsuranceFund` authorized/router roles). For **manual** handovers of `MultiAssetOracle` and `UpdatableETHOracle` outside `MultisigKeyCutover`, replace/rotate `publisher` to a neutral or incoming publisher before starting ownership handover (as `MultisigKeyCutover` already does), since a cancelled-and-restarted handover keeps the old owner's publisher active during the 7-day cooldown to avoid a 7-day price-liveness freeze (`I-5`). On `CuOracle`, bounded adapters (`minAge = minActiveMaxAge != 0`) must satisfy all three `MultisigKeyCutover._requireCuOracleMaxAge` margins — `minAge >= 2 * (HANDOVER_ANCHOR_STEP_INTERVAL + minCommitRevealDelay)`, `minAge >= 2 * (HANDOVER_ANCHOR_STEP_INTERVAL + hold)` (late-reveal handover margin), and `2 * max(minTimeInterval, minCommitRevealDelay) + hold + minCommitRevealDelay <= minAge` (eviction-hold cadence margin; 12 hours in deployment scripts) — noting that suspended-publisher lockout expires relative to commit time (`_lastAnchorCommitTime + handoverPriceBound()`), so a late anchor reveal leaves a shorter remaining lockout (and if a shorter `maxAge` is ever used, `handoverPriceBound() = min(1 hour, minActiveMaxAge / 2)` shortens the lockout for all assets on that `CuOracle` and the anchor publisher must refresh before `_lastAnchorCommitTime + handoverPriceBound()`, `R5-L-7`). Also note `I-3`: during a cancelled `CuOracle` handover's 7-day cooldown the inherited anchor holds bounded handover rights; at cooldown expiry — provided no restarted ownership transfer remains pending (`pendingOwner() == address(0)`) — those bounded rights end (while unrestricted rights remain inactive pending `confirmAnchorPublisher`) in the **exact same second** that any suspended publisher (which may already have regained per-asset commit/reveal access once per-asset lockout elapsed) regains full unsuspended status and the owner's setters unfreeze, so the owner must act promptly at cooldown expiry. On `MarketRegistry` / `CollateralVault`: (a) starting a default-admin handover requires the outgoing default admin to hold no operational role plus active emergency-role holders (`MarketRegistry` requires both a `PAUSE_GUARDIAN_ROLE` holder and a `MARKET_ADMIN_ROLE` holder; `CollateralVault` requires a `VAULT_ADMIN_ROLE` holder; `HandoverNotCancellable` / `AdminHandoverPending` does not name which precondition failed) (`R5-D24`); (b) because `renounceRole` is blocked for the last holder of `VAULT_ADMIN_ROLE`, `MARKET_ADMIN_ROLE`, or `PAUSE_GUARDIAN_ROLE` during a pending transfer or 7-day post-cancel cooldown (while `grantRole`/`revokeRole` are frozen), note that `MultisigKeyCutover` deliberately leaves one multisig holder per emergency role (rotate compromised signers inside that multisig during the scripted cutover), whereas for subsequent manual handovers operators should add a second emergency-role holder before calling `beginDefaultAdminTransfer` if they want the ability to renounce an entire role-holder address mid-handover (`R5-L-6`); (c) nominating a new default admin who is the sole holder of an operational role is allowed (used by `MultisigKeyCutover` by design) — while the outgoing admin (holding no operational role) can still cancel and restart a transfer during the 7-day cooldown, if a **different** new admin who is the sole holder of an operational role accepts a restarted transfer during the cooldown (via unpinned `acceptDefaultAdminTransfer()`), **that new admin** inherits the remaining cooldown and can neither grant/revoke roles nor start another handover (nor `renounceRole` if the sole role is an emergency role: `MARKET_ADMIN_ROLE`, `PAUSE_GUARDIAN_ROLE`, or `VAULT_ADMIN_ROLE`; `PARAM_ADMIN_ROLE` remains renounceable) until the cooldown ends (`R5-I-10`); and (d) after a cancelled typo, the pinned `acceptDefaultAdminTransfer(expectedSchedule)` form rejects a restarted transfer **only during the 7-day post-cancel cooldown and NOT for the sole account whose transfer was cancelled** (provided only that single address was cancelled during the cooldown; cancelling transfers to two different addresses sets `adminHandoverCancelledTo = address(1)`, in which case pinned acceptance rejects every nominee during the 7-day cooldown and unpinned acceptance leaves the cooldown active, `R5-D25`), while the unpinned `acceptDefaultAdminTransfer()` succeeds for a different new admin during cooldown — though that new admin's `DEFAULT_ADMIN_ROLE` powers stay frozen until the 7-day cooldown ends.

### On-Chain Enforcement vs. Acknowledged Design Scope & EIP-170 Headroom

Core ClearingHouse delegatecall modules (`ClearingHouse`, `ClearingHouseLogic`, `ClearingHouseViews`, `ClearingHouseFunding`, `ClearingHouseLiquidation`) and `CollateralVault` operate close to Ethereum's 24,576-byte runtime bytecode limit (`EIP-170`), and `ClearingHouse` and `ClearingHouseLogic` are also tight on Ethereum's 49,152-byte initcode limit (`EIP-3860`) because their constructors embed dependent module creation code, whereas `ClearingHouseFunding`, `ClearingHouseLiquidation`, `ClearingHouseViews`, and `CollateralVault` each retain >24,000 B of initcode headroom.

**Measured Round 11 bytecode headroom (`dadd5eb`):**

| Contract | Runtime Size (EIP-170 limit: 24,576 B) | Runtime Free | Initcode Size (EIP-3860 limit: 49,152 B) | Initcode Free |
|---|---:|---:|---:|---:|
| `ClearingHouse` | 23,489 B | 1,087 B | 48,781 B | 371 B bare / 307 B w/ 64 B args |
| `ClearingHouseLogic` | 24,142 B | 434 B | 48,761 B | 391 B |
| `ClearingHouseViews` | 24,443 B | 133 B | 24,469 B | 24,683 B |
| `ClearingHouseFunding` | 24,414 B | 162 B | — | >24,000 B |
| `ClearingHouseLiquidation` | 24,264 B | 312 B | — | >24,000 B |
| `CollateralVault` | 24,514 B | 62 B | — | >24,000 B |
| `vAMM` | 22,733 B | 1,843 B | — | — |
| `Oracle` | 22,807 B | 1,769 B | 22,942 B | 26,210 B |
| `CuOracle` | 13,617 B | 10,959 B | 14,108 B | 35,044 B |
| `MarketRegistry` | 20,022 B | 4,554 B | — | — |
| `InsuranceFund` | 13,933 B | 10,643 B | — | — |
| `FeeRouter` | 14,900 B | 9,676 B | — | — |

Within those limits, core solvency invariants, margin and liquidation waterfalls (including Round 4's Step 2.5 wipe-out haircut credit ordering after `InsuranceFund` and `fundingSurplus`), wipe-out custody protection, two-step handover freezes, proxy-only cross-phase Chainlink history (with bounded 32-byte `Oracle._readAggBounds`, `I-14`), Round 11's growing-side per-side toward-index OI cap (`ClearingHouseViews.checkOpenInterestCaps`, `L-1`), and Round 11's `ageCap`-bounded hold, freshness-conditional Row 6 recommit guard, and `setMarketRegistry` probe in `CuOracle` (`L-2`, `I-13`) are enforced on-chain.

Several items in **Known Design Trade-Offs & Acknowledged Behaviors** above already carry on-chain bounds (such as the 12-market active-position cap when adding a new market, FIFO post-wipeout profit haircuts, cross-book growing-side `2 * side <= maxGrossOI + maxNetOI` + non-toward `T = max(floor(G / 2), C)` caps on `ClearingHouseViews`, short-side `removeMargin` entry floor, `ageCap`-bounded hold & freshness-conditional Row 6 recommit guard on `CuOracle`, and `resetReserves` OI checks), while the documented edge cases, design trade-offs, and operator runbooks are explicitly acknowledged rather than additionally gated on-chain — including the accepted V1 single-curve `H-1` / `M-1` design boundary (deferring protocol-level curve-unwind margining to V2), Audit #7 `L-1` (`CuOracle` extreme cadence `hold - d` safe reveal margin, Row 6 latency-reserve & final-second recommit caveats, and `SafeOiCaps.requireSafeOracleCadence` conservative hold check), Audit #7 `L-2` (`CuOracle` renewal of expired commitment + stale signed owner/anchor reveal), Audit #7 `L-3` (open sibling market with unreadable index skipped during liquidation), Audit #7 `I-1`–`I-3`, `I-9`–`I-14`, `I-17`–`I-20` (unbounded `maxAge == 0` slot monopoly, withdrawals blocked during stale index, `penaltyCap` 1-raw-unit-per-recovery rounding, absence of EIP-7702/Safe identity validation in `_requireMultisigCode`, `TRANSFER_COLLATERAL_ORACLE=false`, single `NEW_LIQUIDATOR` forwarder pattern, absence of a mark-versus-index comparison in `requireLaunchReady` & `PostDeploymentSetup` unpause/missing-risk-param behavior, `SeedMarket` top-up buffer, Sepolia batch/JSON/verification script caveats, and unlisted standby contract handover), prior `L-1` (pre-existing OI `> M`, strict zero-OI rule before raising `imrBps` / loosening caps, and negative wipe-out credit `hole < 0` on early reopen), `L-3` (failing-router / paused-token / surcharge-token sweep skips), `L-4` (residual dust OI blocking `resetReserves` and Arbitrum One Chainlink USDC `1.05` `maxAnswer`), `I-1` (reverting-feed `recordPriceResume` window timing), `I-2` (`coverWipeoutHole` charging open-loser losses before liquidation), `I-8` (8-entry history budget under rapid same-price refreshes), `I-12` (gas-burning custom index oracle blocking `vAMM` pause/swap via `MarketRegistry`), `I-16` (blended flip event execution price vs exact opening-leg stored `entryPriceX18`), the Medium-rated design trade-offs `CL-03` (FIFO post-wipeout profit haircuts rather than pro-rata winner socialization) and `M-6` (pre-liquidation in-band mark push + next-block unwind), as well as the acknowledged Low/Informational items (`I-3`, `I-4`, `I-14`, `I-17`, `I-18`, `R4-L-3`, `R4-L-5`, `R4-L-6`, `R4-L-7`, `R4-L-9` — documented under "Supported quote tokens" above — `R4-L-20`, `R4-L-22`, `R4-L-23`, `R5-L-5`, `R6-L-1`, `R6-L-2`, `R4-I-1`, `R4-I-11`–`R4-I-15`, `R4-I-17`, `R4-I-19`–`R4-I-22`). Of these, `H-1` / `M-1` V2 curve-unwind margining, `CL-03`, `CL-27`, `L-1`, `L-3` (Audit #7 open-sibling unreadable-index payable funding credit in `ClearingHouseFunding`, `162 B` EIP-170 runtime headroom), `L-4` (short-step bound), `R4-L-7`, `R5-L-5`, `R6-L-1` (`ClearingHouse` retains `307 B` of EIP-3860 initcode headroom w/ 64 B args; `371 B` bare), and `R6-L-2` (`ClearingHouseFunding` retains `162 B` of EIP-170 runtime headroom) reside in EIP-170/3860-constrained core modules where additional state/branching would require extra indirection (and can be revisited once Ethereum raises the contract size limit, e.g. **EIP-7954** in Glamsterdam). By contrast, `M-6` is an explicit vAMM mark-design trade-off rather than an EIP-170 size deferral in `vAMM` (`vAMM` retains `1,843 B` of runtime headroom; switching to start-of-block / TWAP / external-index mark anchoring is an architectural design choice), and `DR-L026`, `DR-L028`, and `R4-I-11`–`R4-I-15`, `R4-I-17`, `R4-I-19`–`R4-I-22` are intentional architectural or operational boundaries documented in the runbooks above.

---

## Deployed Contracts (Sepolia Testnet)

> **Current Sepolia deployment** (see `deployments/sepolia.json`, `deployments/sepolia-h100.md`, `deployments/sepolia-addresses.md`, and `deployments/sepolia-adapters-12h.json` for full market & 12h adapter tables):

| Contract | Current Sepolia Address (`deployments/sepolia.json`) |
|----------|---------|
| ClearingHouse (Proxy) | `0xDf4DDD4019097B335dD507f916984A1A53E40a0d` |
| MarketRegistry | `0x236b75D39203506ee3180Ef2E1c7460a188C43c6` |
| CollateralVault | `0x44345dFCD97973329A88aaE8c1432ea90525Ed13` |
| InsuranceFund | `0x132Ba3d3073FDa7440fb0594210C47eC19087eaD` |
| FeeRouter | `0xBCEA366b30eb1dcAC6968AECcc215E8797553a5e` |
| CuOracle | `0x97f557594bA32e51c0eA215B1886111F24E957af` |
| Collateral Oracle | `0x27F4970bd037c09440823755657c5fcF107532ae` |
| Mock USDC | `0x947Cc17D8CbC0Fc1E64de138eE4947d3AF9C26EE` |

> **Legacy pre-audit Sepolia deployment (superseded):** ClearingHouse `0x18F863b1b0A3Eca6B2235dc1957291E357f490B0`, MarketRegistry `0x01D2bdbed2cc4eC55B0eA92edA1aAb47d57627fD`, CollateralVault `0x86A10164eB8F55EA6765185aFcbF5e073b249Dd2` (earlier superseded vault: `0xfe2c9c2A1f0c700d88C78dCBc2E7bD1a8BB30DF0`), InsuranceFund `0x3C1085dF918a38A95F84945E6705CC857b664074`, FeeRouter `0xa75839A6D2Bb2f47FE98dc81EC47eaD01D4A2c1F`, MultiAssetOracle `0xB44d652354d12Ac56b83112c6ece1fa2ccEfc683`, Mock USDC `0x8C68933688f94BF115ad2F9C8c8e251AE5d4ade7`, Mock WETH `0xc696f32d4F8219CbA41bcD5C949b2551df13A7d6`.

---

