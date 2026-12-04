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
              | (fee split) |  | (bad debt)   |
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
mapping(bytes32 marketId => mapping(address user => Position)) public positions;
mapping(bytes32 marketId => RiskParams) public marketRiskParams;
mapping(address user => bytes32[] marketIds) private _userActiveMarkets;
mapping(address user => mapping(bytes32 marketId => bool)) private _isMarketActive;
```

**Position Structure**:
```solidity
struct Position {
    int256 size;              // Positive = long, negative = short
    uint256 margin;           // Collateral backing this position
    uint256 entryPriceX18;    // Weighted average entry price (18 decimals)
    int256 lastFundingIndex;  // Funding index at last settlement
    int256 realizedPnL;       // Accumulated realized profit/loss
}
```

**Risk Parameters Structure**:
```solidity
struct RiskParams {
    uint256 imrBps;                  // Initial Margin Requirement in basis points
    uint256 mmrBps;                  // Maintenance Margin Requirement in basis points
    uint256 liquidationPenaltyBps;   // Penalty charged on liquidation
    uint256 penaltyCap;              // Maximum penalty amount
    uint256 maxPositionSize;         // Maximum position per user (0 = unlimited)
    uint256 minPositionSize;         // Minimum position size
}
```

**Access Control**:
- `admin`: Can set risk parameters, pause markets, whitelist liquidators
- `whitelistedLiquidator`: Can execute liquidations
- Anyone: Can deposit, trade, withdraw (with restrictions)

---

### CollateralVault.sol
**Location**: `src/CollateralVault.sol`

**Purpose**: Custody and accounting of user collateral.

**Responsibilities**:
- Hold deposited tokens
- Track per-user, per-token balances
- Apply haircuts to non-stablecoin collateral
- Provide collateral value in USD

**Key State**:
```solidity
mapping(address user => mapping(address token => uint256)) public userBalances;
mapping(address token => CollateralConfig) public collateralConfigs;
address public clearinghouse;  // Only authorized caller for withdrawFor
address public oracle;         // For collateral price lookup
```

**Collateral Configuration**:
```solidity
struct CollateralConfig {
    address token;
    uint256 baseUnit;        // Token decimals (1e6 for USDC, 1e18 for ETH)
    uint16 haircutBps;       // Discount for volatile collateral (0 for stables)
    uint16 liqIncentiveBps;  // Bonus to liquidator
    uint256 cap;             // Max total deposits
    uint256 accountCap;      // Max per-account deposits
    bool enabled;
    bool depositPaused;
    bool withdrawPaused;
    string oracleSymbol;     // For price lookup
}
```

**Fee-on-Transfer Support**: Uses balance-delta pattern for accurate accounting with deflationary tokens:
```solidity
function withdrawFor(...) external returns (uint256 received) {
    uint256 balanceBefore = IERC20(token).balanceOf(to);
    IERC20(token).safeTransfer(to, amount);
    received = IERC20(token).balanceOf(to) - balanceBefore;
}
```

---

### MarketRegistry.sol
**Location**: `src/MarketRegistry.sol`

**Purpose**: Registry of all perpetual markets and their configurations.

**Key State**:
```solidity
struct Market {
    bytes32 marketId;
    address vamm;
    address oracle;
    address baseAsset;
    address quoteToken;
    uint256 baseUnit;
    uint16 feeBps;
    address feeRouter;
    address insuranceFund;
    bool paused;
}
mapping(bytes32 => Market) public markets;
bytes32[] public marketIds;
```

**Access Control**: `MARKET_ADMIN_ROLE` required for adding/modifying markets.

---

### vAMM.sol
**Location**: `src/vAMM.sol`

**Purpose**: Virtual AMM providing price discovery and trade execution.

**AMM Model**: Constant product (x * y = k) similar to Uniswap V2.

**Key State**:
```solidity
uint256 public baseReserve;     // Virtual base tokens (GPU hours)
uint256 public quoteReserve;    // Virtual quote tokens (USD)
uint128 public liquidity;       // Scaling factor for k

// Funding rate
int256 public cumulativeFundingPerUnitX18;  // Accumulated funding rate
uint256 public lastFundingTime;              // Last funding calculation timestamp

// TWAP
uint256[64] public observations;  // Ring buffer for TWAP
uint8 public observationIndex;
uint32 public observationWindow;  // TWAP window in seconds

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

**Funding Rate Mechanism**:
```solidity
// Calculated every time funding is settled
premiumFraction = (markPrice - oraclePrice) * 1e18 / oraclePrice
fundingRate = clamp(kFundingX18 * premiumFraction / 1e18, -frMaxBpsPerHour, +frMaxBpsPerHour)
cumulativeFundingPerUnitX18 += fundingRate * elapsedHours
```

---

### FeeRouter.sol
**Location**: `src/FeeRouter.sol`

**Purpose**: Routes trading fees between insurance fund and treasury.

**Key State**:
```solidity
address public quoteToken;
address public insuranceFund;
address public treasury;
address public clearingHouse;
uint16 public tradeToFundBps;    // % of trade fees to insurance (e.g., 5000 = 50%)
uint16 public liqToFundBps;      // % of liquidation penalties to insurance
```

**Fee Distribution Flow**:
1. ClearingHouse collects fee from trader
2. ClearingHouse transfers fee to FeeRouter
3. FeeRouter splits: `tradeToFundBps` to InsuranceFund, remainder to Treasury

**Fee-on-Transfer Support**:
```solidity
function onTradeFee(uint256 amount) external onlyCH {
    uint256 actualBalance = IERC20(quoteToken).balanceOf(address(this));
    uint256 actualAmount = actualBalance < amount ? actualBalance : amount;
    // Split actualAmount, not expected amount
}
```

---

### InsuranceFund.sol
**Location**: `src/InsuranceFund.sol`

**Purpose**: Backstop for bad debt during liquidations.

**Key State**:
```solidity
address public quoteToken;
mapping(address => bool) public isFeeRouter;
mapping(address => bool) public isAuthorized;
```

**Responsibilities**:
- Receive fees from FeeRouter (`onFeeReceived`) and donations (`donate`); fund it with `donate`, not a plain transfer (owner `sync()` books plain transfers)
- Receive each market's funding surplus: `ClearingHouse.sweepFundingSurplus` pays it from the vault straight into the fund and books it with `onSurplusReceived`
- Receive back the advances it made for liquidated accounts once they repay: `ClearingHouse.sweepRecoveredAdvances` pays them from the vault into the fund that advanced them, also booked with `onSurplusReceived`
- Cover bad debt: when a liquidation realizes a loss (including funding debt carried on the position) beyond the trader's vault balance, ClearingHouse pays the uncovered part from the fund into the CollateralVault, which holds the winners' credits
- Pay the liquidator incentive when it cannot be collected from the liquidated account
- Track `totalReceived` / `totalPaid`; payouts are limited to the tracked balance `totalReceived - totalPaid`. `totalPaid` counts what the fund lost (a payout plus any surcharge the token takes from the sender), and `payout` returns the amount it sent, which is less than asked when the surcharge has to fit the balance too

**Graceful Degradation**: ClearingHouse sizes every payout by the fund's tracked balance, so an underfunded fund pays what it can rather than reverting. Only the part it cannot pay is added to `totalBadDebt` (`BadDebtRecorded`). A voluntary trade whose realized loss exceeds the trader's vault balance reverts instead of creating bad debt.

---

## Core Mechanisms

### Position Lifecycle

#### 1. Opening a Position
```
User calls: clearingHouse.openPosition(marketId, isLong, size, priceLimit)

Flow:
1. Settle any pending funding for user
2. Check user has no liquidatable positions in any market
3. Check size >= minPositionSize and (maxPositionSize == 0 || size <= maxPositionSize)
4. Get market config from MarketRegistry
5. Execute swap on vAMM:
   - Long: Buy base (size), pay quote
   - Short: Sell base (size), receive quote
6. Apply slippage check against priceLimit
7. Calculate fees: (size * executionPrice * feeBps / 10000)
8. Update position state:
   - size += deltaSize (positive for long, negative for short)
   - Update entry price (weighted average for same-direction increase)
   - Record funding index
9. Calculate required margin: (notionalValue * imrBps / 10000)
10. Verify: position.margin >= requiredMargin
11. Route fees to FeeRouter
12. Track user in _userActiveMarkets if new position
```

#### 2. Closing a Position
```
User calls: clearingHouse.closePosition(marketId, size, priceLimit)

Flow:
1. Settle pending funding
2. Revert if this position, or any other position of the account on the same quote token,
   is liquidatable (cure it with addMargin first). Another position whose index cannot be read,
   or a liquidatable one on a paused market, does not block the close (no keeper can liquidate
   it either), but while one is skipped the close's average fill must stay inside the
   liquidation price band around the index
3. Verify size <= |position.size|
4. Execute reverse swap on vAMM:
   - Long closing: Sell base, receive quote
   - Short closing: Buy base, pay quote
5. Apply slippage check
6. Calculate realized PnL:
   - Long: (exitPrice - entryPrice) * closedSize / 1e18
   - Short: (entryPrice - exitPrice) * closedSize / 1e18
7. Apply fees
8. Update position:
   - size -= closedSize (or += for shorts)
   - margin adjusted by PnL and fees
   - realizedPnL accumulated
9. If fully closed:
   - Return remaining margin to collateral
   - Remove from _userActiveMarkets
10. If partially closed:
   - The closed slice's loss is netted against that slice's margin share; only the excess reaches the remaining margin
   - Verify the remaining position stays above maintenance margin (IMR applies only to opens, increases and flips)
```

### Margin System

**Margin Types**:
- **Initial Margin Requirement (IMR)**: Required to open/increase position
- **Maintenance Margin Requirement (MMR)**: Required to keep position open

**Calculations**:
```solidity
// Maintenance and liquidation use the oracle (index) price
notionalValue = |position.size| * indexPrice / 1e18  // rounded up

requiredInitialMargin = notional * imrBps / 10000     // notional at max(markPrice, indexPrice)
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
// While a position on the same quote token is liquidatable, only liquidatable positions take margin
// (a position whose index cannot be read counts as not liquidatable for this check)

// Deposit quote tokens straight into a position's margin (top-up)
clearingHouse.depositMargin(marketId, tokenAmount)
// Works while vault deposits are paused, the caps are full or the quote token is disabled
// (being retired); reverts if the position's equity after it
// (margin + min(unrealizedPnL at the index, 0) - funding debt) exceeds IMR * size * index.
// The index alone bounds it: a mark pushed up for one block cannot enlarge the top-up.
// The amount is locked in the position (marginLocks): removeMargin does not count it towards
// the initial margin it must leave, so it is released only as the position is reduced or closed.
// Each reduction scales the lock down with the size that stays open (growing back does not raise
// it again), and a close or a flip ends it.

// Remove margin from position to collateral
clearingHouse.removeMargin(marketId, amount)
// Checked (unrealizedPnL at the index, funding debt deducted):
//          remaining margin + min(unrealizedPnL, 0) - locked depositMargin amount
//              >= IMR * size * max(mark, index)
//          remaining margin + unrealizedPnL >= MMR, and remaining margin >= liquidation penalty
// Transfers from position.margin back to vault balance
```

### Liquidation Flow

```
Liquidator calls: clearingHouse.liquidate(user, marketId)

Flow:
1. Settle user's pending funding (updates unrealizedPnL). Liquidation stays closed for 30 minutes
   after the quote oracle's post-restart sequencer grace period ends (Oracle.sequencerGraceEndsAt),
   and for 30 minutes after a quote price round lands that ends a stale period
   (Oracle.priceResumedAt), so traders can top up first
2. Check isLiquidatable(user, marketId):
   - equity < requiredMaintenanceMargin (getMarginRatio < mmrBps * 1e14), or settling funding
     would leave the position with funding debt
3. Close up to `size` of the position at market price via vAMM. The pre-trade mark must be
   within the liquidation price band of the index, and the fill is capped at the size whose
   average price stays within d = (mmrBps - liquidationPenaltyBps) / 10000 of the index (at or above
   index * (1 - d) closing a long, at or below index * (1 + d) closing a short). The rest
   stays open for later calls once arbitrage restores the mark.
   Liquidation progress therefore depends on arbitrage: a capped call from a mark at the index
   leaves the mark at about index * (1 - d)^2 (index * (1 + d)^2 for a short), outside the band,
   so further liquidations on that side revert until someone trades the mark back toward the
   index (or the index moves to it). In a fast move, liquidations of large positions (and of
   other positions on the same side) can lag behind the index for as long as the mark is not
   restored, and that delay can add bad debt. Operators should run a mark-restoring arbitrage
   bot next to the liquidation keepers, with collateral to trade the mark back after each
   capped call.
4. Calculate liquidation penalty:
   penalty = min(notional * liquidationPenaltyBps / 10000, penaltyCap - alreadyCharged)
   where alreadyCharged is the penalty the position has paid since it last became liquidatable,
   so a liquidation split over several calls pays at most penaltyCap in total. The running
   total resets once the position is no longer liquidatable, at the first of: a liquidation
   that leaves it healthy or closed, a top-up (addMargin, depositMargin) that cures it, the
   settlement before the account opens or changes a position with openPosition or withdraws
   (every one of its positions), or a settlement of that position's own market (closePosition
   or settleFunding on it). closePosition, settleFunding and liquidate on another market leave
   the position's episode open. A top-up that leaves it liquidatable keeps the running total.
   A call that leaves size open collects only the keeper's half of its penalty; the protocol's
   half stays owed on the position (PositionView.liquidationPenaltyOwed) until the episode ends,
   so the account's collateral first covers the loss of the later calls and the insurance fund
   never pays for loss that half would have covered. At the end of the episode the owed half is
   collected (free collateral, then surplus margin); what the account cannot pay is recorded as
   bad debt.
   While an episode is open its owed share stays out of the free collateral the account can
   spend: a later penalty, addMargin, a voluntary trade's realized loss, fee or margin
   reservation, and a funding or holding-fee debit (including the funding debt a voluntary
   close settles) on any position on the same quote token use only free collateral net of the
   owed shares. Funding the cap leaves unpaid stays on the position as funding debt; only a
   liquidation's settlement of funding debt may still spend the owed shares, so counterparties
   are paid before the protocol's deferred share. The health check replays pending funding under
   the same cap, so a position whose settlement would leave funding debt that only its owed shares
   could pay stays liquidatable and its episode stays open (running total and owed share kept).
5. Calculate equity:
   equity = position.margin + realizedPnL (from closing)

6. If equity >= penalty (healthy liquidation):
   - liquidatorReward = penalty / 2
   - insurancePortion = penalty - liquidatorReward
   - Transfer liquidatorReward to liquidator
   - Transfer insurancePortion to InsuranceFund via FeeRouter
   - Return (equity - penalty) to user's vault balance

7. If equity < penalty but equity > 0 (partial bad debt):
   - liquidatorReward = equity / 2
   - insurancePortion = equity - liquidatorReward
   - Transfer rewards
   - User receives nothing

8. If equity <= 0 (full bad debt):
   - badDebt = |equity|
   - InsuranceFund covers badDebt (graceful degradation)
   - Liquidator receives nothing from user

9. Clear position (size = 0, margin = 0)
10. Remove from _userActiveMarkets
```

### Funding Rate

**Purpose**: Keep perpetual price aligned with oracle (spot) price.

**Calculation** (on each funding settlement):
```solidity
elapsedTime = block.timestamp - lastFundingTime
elapsedHours = elapsedTime / 3600

markPrice = vamm.getMarkPrice()
oraclePrice = oracle.getPrice()

premiumFraction = (markPrice - oraclePrice) * 1e18 / oraclePrice
fundingRatePerHour = clamp(kFundingX18 * premiumFraction / 1e18, -frMaxBpsPerHour, +frMaxBpsPerHour)

cumulativeFundingPerUnitX18 += fundingRatePerHour * elapsedHours
lastFundingTime = block.timestamp
```

**Accrual cap and funding keeper**: one accrual covers at most `MAX_FUNDING_ELAPSED` (1 hour); the funding clock still moves to the current time, so the part of a gap past the first hour is never charged. The cap is kept because it bounds what the first settlement after an oracle outage that no settlement observed can charge. A keeper must therefore call `ClearingHouse.settleFunding(marketId, address(0))` on every market at least every 30 minutes (`script/FundingKeeper.s.sol`, run with `CLEARING_HOUSE` and a comma-separated `MARKET_IDS`). While the quote-token oracle or the index is down, settlement accrues funding for the time before the outage and skips only the outage itself; an outage that ended before any settlement saw it is skipped the same way (see "Oracle outages and setting changes").

**Settlement for User**:
```solidity
fundingDelta = cumulativeFundingPerUnitX18 - position.lastFundingIndex
fundingPayment = position.size * fundingDelta / 1e18

// Positive fundingPayment = user pays (longs when funding positive)
// Negative fundingPayment = user receives
position.margin -= fundingPayment  // Can go negative, triggering liquidatability
position.lastFundingIndex = cumulativeFundingPerUnitX18
```

**Funding debt**: a funding debit larger than the trader's vault balance is not written off. The part the balance cannot pay is kept on the position as `fundingDebt`, netted against later funding, retried against the balance at every settlement (and after the account's other markets on the same quote token are settled, so their credits pay it), and subtracted from equity in every margin check. A position carrying funding debt, or whose pending funding would leave it with debt, is liquidatable. The debt is settled when the position closes or flips: a voluntary close that cannot pay it reverts, a liquidation writes off the rest (insurance fund first, then `totalBadDebt`).

**Oracle outages and setting changes**: funding and the holding fee accrue only over time in which the quote token's price and the market's index were both readable. At each accrual the vAMM counts those seconds since its last accrual, accrues them (one hour at most) and moves its clock past the rest, so it does not matter where in the interval an outage lay, how many there were, or whether the last one is over: a settlement during an outage accrues the readable time before it, and the first settlement after a recovery accrues only the time since the price came back. The vAMM's `current*` views count the same seconds.

- *Quote price.* `Oracle.priceLiveSeconds(symbol, from, to, cap)` reads the history from the feeds: it walks the price feed's rounds back from the latest (a round is readable from its `updatedAt` for the stale period at most, until the next round lands, unless its answer is non-positive, incomplete or at the aggregator's bounds) and the sequencer uptime feed's status rounds (down, or up for less than the grace period, blocks the price). Each moment is classified under the settings in force at that moment: every change of a symbol's feed or stale period (zero included) and of the uptime feed is recorded with its time (`Oracle.feedEpochs`, `Oracle.uptimeEpochs`), so a change never reclassifies the time before it and no settlement is needed in the transaction that makes it. `Oracle.priceUnavailableSince` reports the start of the current unreadable period from the same history. Where a feed's previous round cannot be fetched (the first round of a new aggregator phase), the time before the oldest round seen counts as readable when that round is readable and as unreadable otherwise; time further back than 256 rounds of one feed setting counts as unreadable. Time before a symbol was first given a feed and a stale period counts as unreadable.
- *Index.* A `CuOracleAdapter` or `MultiAssetOracleAdapter` with a `maxAge` reports its latest unreadable period (`lastPriceOutage`): from the previous price's `maxAge` until the next price arrived (for a `CuOracle`, its reveal, which the oracle now records in `revealedAt`). Only that latest period is known; an index that went stale twice between two settlements has the earlier period counted as readable, within the one-hour cap. An adapter in front of a `CuOracle` or `MultiAssetOracle` deployed before these records existed only reports an outage while it lasts.
- *Replacing the vault's oracle.* `CollateralVault.setOracle` points the vault at another oracle contract, and a change of the quote token's oracle symbol points it at another symbol; neither history includes what the old one showed. Settle every market (`settleFunding(marketId, address(0))`) in the transaction that makes such a change.

An oracle read that fails because the caller supplied too little gas is not taken for an outage: the call reverts (`OracleProbeOutOfGas`).

---

## User Flows

### Complete Trading Flow
```solidity
// 1. Approve collateral
IERC20(usdc).approve(address(vault), amount);

// 2. Deposit collateral (goes to vault balance)
clearingHouse.deposit(usdc, amount);

// 3. Open position (long 10 units, max price $5); IMR is reserved from free collateral
clearingHouse.openPosition(marketId, true, 10e18, 5e18);

// 4. Optionally add margin to the open position
clearingHouse.addMargin(marketId, marginAmount);

// ... time passes, funding accrues ...

// 5. Close position (min price $4)
clearingHouse.closePosition(marketId, 10e18, 4e18);

// 6. Remove margin back to vault balance
clearingHouse.removeMargin(marketId, profitAmount);

// 7. Withdraw from vault
clearingHouse.withdraw(usdc, totalAmount);
```

### Liquidation Flow
```solidity
// Liquidator (must be whitelisted) monitors positions
bool canLiquidate = clearingHouse.isLiquidatable(user, marketId);

if (canLiquidate) {
    // Execute liquidation
    clearingHouse.liquidate(user, marketId);
    // Receives liquidation reward (half of penalty, capped by user's equity)
}
```

---

## Risk Parameters

| Parameter | Description | Typical Value | Max Leverage |
|-----------|-------------|---------------|--------------|
| `imrBps` | Initial Margin Requirement | 1000 (10%) | 10x |
| `mmrBps` | Maintenance Margin Requirement | 500 (5%) | Liquidation at 5% |
| `liquidationPenaltyBps` | Penalty on liquidation | 250 (2.5%) | - |
| `penaltyCap` | Maximum penalty in USD per liquidatable episode (all calls together) | 1000e18 ($1000) | - |
| `maxPositionSize` | Maximum position per user | 0 (unlimited) | - |
| `minPositionSize` | Minimum position size | 1e18 (1 unit) | Prevents dust |

---

## Fee Structure

### Trading Fees
- Charged on every position open/close
- Calculated: `notionalValue * feeBps / 10000` using the market's feeBps
- Typical: 20 bps (0.2%)
- The vAMM swap fee is fixed at 0: a fee kept in the virtual reserves would drift the mark
  and leave USDC in the vault that no account owns
- Precision: Uses `mulDivRoundingUp` for low-decimal tokens

### Holding Fee
- Optional per market, set by the owner with `setHoldingFeeRate(marketId, rateBpsPerYear)` (0 = off,
  at most 10,000 = 100% a year); a change applies from the moment it is set
- Every open position pays `|size| * indexPrice * rate * time` at each funding settlement, so a
  delta-neutral pair parked on the gross OI cap pays for the capacity it blocks
- Charged after funding, up to the position's margin plus free collateral, and booked to the market's
  fee router like a trade fee (pushed by `sweepFees`); without a router it goes to the funding
  surplus. What the balance cannot pay is carried as funding debt (the position becomes liquidatable)
  and goes to the insurance fund once paid
- The fee runs on the vAMM's funding clock (`vAMM.liveFundingSeconds`): it is charged for exactly the
  seconds funding accrues. Time in which funding is skipped (market paused, quote or index oracle down)
  is not charged, the live time before a pause or an oracle outage still is, and a gap no settlement
  observes counts at most one hour (`MAX_FUNDING_ELAPSED`), as for funding, so the funding keeper's
  30-minute cadence also keeps the holding fee whole. A rate change first brings the market's funding
  clock up to now, so it charges no paused or outage time at the old rate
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
    +-- Liquidator (50%)
    |
    +-- Remaining (50%)
         |
         +-- Insurance Fund (liqToFundBps portion)
         |
         +-- Treasury (remainder)
```

---

## Oracle System

### CuOracle.sol
**Purpose**: Commit-reveal oracle for GPU prices (prevents front-running).

**Flow**:
1. Admin commits: `commitPrice(assetId, keccak256(price, nonce))`
2. Wait minimum delay
3. Admin reveals: `updatePrices(assetId, price, nonce)`

**Publisher bounds**: a publisher (non-owner) reveal must be within `maxPriceMoveBps` (default 300 = 3%)
of both the asset's last price and the owner's last revealed price (`ownerAnchorPrices`), so chained
publisher reveals cannot compound. Only the owner can set the first price or move beyond the band; an
owner reveal re-centres the anchor.

**State**:
```solidity
mapping(bytes32 assetId => uint256 price) public prices;
mapping(bytes32 assetId => uint256 timestamp) public lastUpdated;
mapping(bytes32 assetId => bytes32 commitment) public commitments;
```

### CuOracleAdapter.sol
**Purpose**: Wraps CuOracle to IOracle interface for vAMM compatibility.

```solidity
function getPrice() external view returns (uint256) {
    (uint256 price, uint256 timestamp) = cuOracle.getPrice(assetId);
    require(block.timestamp - timestamp <= maxAge, "stale");
    return price;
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
forge test --match-path test/ClearingHouseTest.t.sol

# Run specific test
forge test --match-test testLiquidation -vvv

# Gas report
forge test --gas-report

# Coverage
forge coverage
```

### Running Scripts (Signing)

Broadcasting scripts never read a private key from the environment. Each script calls a bare
`vm.startBroadcast()` and signs with the wallet passed on the command line:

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

Inside scripts, the signer address is `msg.sender`. Seed-trade scripts still read the
non-privileged seed wallets (`SEED_LONG_PK`, `SEED_SHORT_PK`) from the environment.

### Deployment and Operations Notes

- **Registry binding.** After deploying the ClearingHouse proxy, the registry's default admin calls
  `MarketRegistry.setClearingHouse(proxy)` once, before the first `addMarket`. The proxy must already
  read that registry, the value cannot be changed afterwards, and every market's vAMM must be
  initialized with the same proxy.
- **Insurance fund and fee router.** Construct each `InsuranceFund` with the ClearingHouse proxy
  (this records it and authorizes it for payouts), and call `fund.setFeeRouter(router, true)` before
  `addMarket` or `setMarketParams` names the pair; the router permission is required whenever the
  router sends a share of trade fees or liquidation penalties to the fund. The router's
  `insuranceFund` must be the market's fund, and the router must be bound to the same ClearingHouse
  as the market's vAMM.
- **Rotating a fund or router.** The fund's ClearingHouse authorization cannot be revoked while a
  registered market (paused ones included) uses the fund, and a router's permission cannot be revoked
  while a market pairs it with the fund and it sends the fund a share, or while the ClearingHouse
  still holds fees booked for it. To rotate: deploy a new fund and a new router that names it, wire
  them, switch the market's pair with `setMarketParams`, drain the old router's fees with
  `ClearingHouse.sweepFees`, then revoke. `FeeRouter.setInsuranceFund` is refused while any
  registered market uses the router.
- **Trading with liquidation debt.** While an account owes liquidation debt on a quote token it can
  only reduce its positions on that token, and a close, or a reduction through `openPosition`, must
  repay the debt in full from its proceeds: one that would still leave debt reverts with
  `LiquidationDebtOutstanding`, whatever the mark and the size. A debtor whose close would fall
  short deposits the debt first, or settles it without the pool (next point).
- **Backstop account and `settleDebtFromPosition`.** `ClearingHouse.settleDebtFromPosition(account,
  marketId)` can be called by anyone, the debtor or a keeper, for an account that owes liquidation
  debt on the market's quote token and whose position there has a profit at the index. It moves the
  smallest part of the position whose profit at the index and released margin clear the debt (and
  back the margin that stays open) to the backstop account at exactly the index price: no vAMM
  swap, no trade fee, open interest unchanged. The whole position moves when a part cannot clear
  the debt or would leave less than the market's `minPositionSize`. The debt therefore recovers
  the position's value at the index whatever the mark is or was. The call reverts while the market
  is not active, its index cannot be read, the account or the backstop has a liquidatable position
  on the token, or the backstop is unset, owes liquidation debt, or lacks the collateral.
  The backstop account is set by the owner with `setBackstopAccount` (zero unsets it; until it is
  set a debtor can only deposit or repay in full by a close). It is an ordinary account and the
  owner must run it as one: it needs deposited collateral for the initial margin of every position
  it receives, it pays and receives funding, it can be liquidated, and it carries the difference
  between the index it took a position at and what the pool pays when the position is unwound.
  Unwind with `closePosition` and an `amountLimit`, in sizes the pool takes near the index; a keeper
  should call `settleDebtFromPosition` for debtors with a profitable position as part of its
  liquidation round. The account is exempt only from `minPositionSize`, `maxPositionSize` and the
  open interest caps for what it receives.
- **Liquidation debt and rotations.** What a liquidated account still owes is recorded for the fund
  that made the advance and the router owed the penalty share at the time
  (`liquidationDebtsOwedTo`), and is repaid to them after the market's pair is switched. A repaid
  advance is booked in `recoveredAdvances[fund][token]` and paid into that fund by the
  permissionless `ClearingHouse.sweepRecoveredAdvances(fund, token)`; a repaid penalty share is
  booked for its router and goes out with `sweepFees`. Keep the old fund's ClearingHouse
  authorization until its recovered advances are swept, and run both sweeps for an old pair as part
  of the rotation and again whenever a debtor repays later. For a fund that can no longer take the
  amount, the owner moves the booking to another fund of the token with
  `rerouteRecoveredAdvances(fromFund, toFund, token)`, as `reroutePendingFees` does for a router.
- **CuOracle cadence.** Before a `CuOracleAdapter` with a non-zero `maxAge` is listed (`addMarket` or
  `setOracle`), the oracle owner calls `CuOracle.setMarketRegistry(registry)`.
  `max(minTimeInterval, minCommitRevealDelay) + minCommitRevealDelay` must stay at or below the
  smallest such `maxAge` among the registry's markets; the registry checks it on listing and the
  oracle's cadence setters keep it. A CuOracle holds one pending commitment per asset, so the next
  price can be committed only once the current commitment is revealed: with a reveal delay longer
  than the interval, the delay counts twice.
- **Quote oracle changes.** Changing a symbol's stale period or feed, or the sequencer uptime feed,
  on `Oracle` needs no settlement: the oracle keeps the time of each change and classifies earlier
  time under the earlier settings. Replacing the vault's oracle contract
  (`CollateralVault.setOracle`) or the quote token's oracle symbol does: settle every market in the
  same transaction (see "Oracle outages and setting changes"). The funding clock reads
  `Oracle.priceLiveSeconds`, `CuOracle.revealedAt` / `previousUpdatedAt` and
  `MultiAssetOracle.previousUpdated`, so these oracles and their adapters are redeployed with the
  vAMM and ClearingHouseLogic upgrade; in front of an older oracle the clock only sees an outage
  while it lasts.
- **Key cutover.** `MultisigKeyCutover` revokes `OLD_ORACLE_PUBLISHER` (default `OLD_ADMIN`) and every
  address in `OLD_ORACLE_PUBLISHERS` (comma-separated). List every retiring publisher there: on a
  CuOracle that reports `publisherCount`, the run reverts unless the new publisher is the only one
  left.
- **Sender-surcharge collateral.** For a collateral token that takes an extra amount from the sender
  on transfer, a withdrawal also debits that surcharge from the withdrawing account's vault balance,
  and reverts when the remaining balance cannot cover it. The protocol's own transfers of such a
  token stay within what they hold for it: fee pushes, `sweepFees` and `sweepFundingSurplus` withdraw
  through `CollateralVault.withdrawWithin`, which sends less so that the vault's whole debit fits the
  booked amount (what was not debited stays booked and backed, and goes out with a later sweep);
  `InsuranceFund.payout` books what the fund actually lost and pays what fits its balance; and the
  fee router pulls the fund's share in two parts when the treasury's share cannot absorb the surcharge.
- **Versions that go together.** The ClearingHouse calls `CollateralVault.withdrawWithin`,
  `InsuranceFund.onSurplusReceived` (the funding surplus is paid from the vault straight into the
  fund) and reads the amount `InsuranceFund.payout` returns. Run a ClearingHouse implementation of
  this revision only against a vault and insurance funds of this revision: against older ones fee
  pushes stay booked, surplus sweeps revert and keeper incentive draws from the fund fail. Each fund
  must authorize the ClearingHouse (constructing the fund with the proxy does it).
- **Backstop upgrade.** The backstop account is a new ClearingHouse storage slot (25, after
  `recoveredAdvances`), empty after the upgrade. Deploy a new ClearingHouseLogic (its constructor
  deploys ClearingHouseViews) and a ClearingHouse implementation built on it, upgrade the proxy,
  then deposit collateral from the backstop account and call `setBackstopAccount`. The vAMM is
  unchanged.

---

## Deployed Contracts (Sepolia Testnet)

| Contract | Address |
|----------|---------|
| ClearingHouse (Proxy) | `0x18F863b1b0A3Eca6B2235dc1957291E357f490B0` |
| MarketRegistry | `0x01D2bdbed2cc4eC55B0eA92edA1aAb47d57627fD` |
| CollateralVault | `0xfe2c9c2A1f0c700d88C78dCBc2E7bD1a8BB30DF0` |
| InsuranceFund | `0x3C1085dF918a38A95F84945E6705CC857b664074` |
| FeeRouter | `0xa75839A6D2Bb2f47FE98dc81EC47eaD01D4A2c1F` |
| MultiAssetOracle | `0xB44d652354d12Ac56b83112c6ece1fa2ccEfc683` |
| Mock USDC | `0x8C68933688f94BF115ad2F9C8c8e251AE5d4ade7` |
| Mock WETH | `0xc696f32d4F8219CbA41bcD5C949b2551df13A7d6` |

---

