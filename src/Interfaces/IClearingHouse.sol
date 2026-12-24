// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title IClearingHouse Interface
/// @notice Margin, PnL, funding, fee routing, and liquidation orchestration for perpetual vAMM markets only.
interface IClearingHouse {
    struct PositionView {
        int256 size;
        uint256 margin;
        uint256 entryPriceX18;
        uint256 lastFundingPayIndex;
        uint256 lastFundingReceiveIndex;
        int256 realizedPnL;
        // Funding the vault balance could not pay when it was settled, in quote value (1e18). Kept as a
        // claim on the position, subtracted from its equity, and retried at every settlement as well as
        // when the position closes.
        uint256 fundingDebt;
        // Funding surplus index (IVAMM.cumulative{Long,Short}SurplusPerUnitX18) of the position's side
        // at its last settlement.
        uint256 lastFundingSurplusIndex;
        // Part of fundingDebt that is the position's funding surplus share (protocol income, not owed to any receiver),
        // including any unpaid holding fee, in quote value (1e18). Eligible for booking to fundingSurplus
        // upon later settlement, subject to _bookPot capacity and carry rules (to cover shortfalls or flow
        // to the insurance fund; FeeRouter receives no share); dropped, with no insurance draw for it, if
        // the debt is written off.
        uint256 fundingDebtSurplus;
        // Market holding fee index (HoldingFee.cumulativeX18) at the position's last settlement.
        uint256 lastHoldingFeeIndexX18;
        // Liquidation penalty charged since the position last became liquidatable, in quote value
        // (1e18): a running total of the current episode, reset once the position is no longer
        // liquidatable (after a liquidation, a top-up, at a settlement or before a trade). The cap
        // on penalties is set by liquidationSizeRef, not by this total.
        uint256 liquidationPenaltyCharged;
        // Deprecated: the protocol's owed penalty share when it was booked at a value. Never read or
        // written; the owed share is held in token units only (ClearingHouse.liquidationPenaltyOwedUnits).
        uint256 deprecatedLiquidationPenaltyOwed;
        // Absolute size (base, 1e18) the position had at its first liquidation since its owner last
        // traded it, 0 if none. When penaltyCap > 0 (0 disables the absolute cap), each liquidation's
        // WAD penalty is additionally capped by the incremental cumulative-floor difference
        // floor(penaltyCap * (ref - after) / ref) - floor(penaltyCap * (ref - before) / ref), so while
        // unchanged the cumulative WAD penalty across all liquidations between two owner trades is at
        // most penaltyCap. However, raw quote-token units collected are not independent of intervening
        // healthy settlements/recoveries: each episode end while the position is healthy (e.g.,
        // settling a recovered position) resets liquidationPenaltyCharged, restarting cumulative
        // WAD-to-unit conversion and adding up to 1 raw quote unit of upward rounding per settled
        // recovery (I-3). setRiskParams does not re-base prior calls, so a cap change can exceed the
        // new cap. Reset by the owner's next trade.
        uint256 liquidationSizeRef;
        // What the position's funding debits, rounded up to whole quote-token units, took beyond the
        // debits (under one unit, in quote value 1e18). The units are in the market's pot, and the
        // position's next funding debit is reduced by this credit first, so settling a position
        // repeatedly charges the whole-token round-up once in total; after a socialized loss cut
        // (`_vaultIndex < 1e27`), however, vault share-burn rounding can still cause what the account
        // pays to vary by up to 1 extra raw unit per settlement (the underlying WAD debit itself does
        // not change).
        uint256 fundingRoundCreditX18;
        // The same for the position's holding fee debits, whose units went to the fee's destination:
        // the position's next holding fee is reduced by it first (with the same post-loss-cut caveat
        // of up to 1 extra raw unit per settlement from vault share rounding, while the underlying
        // WAD fee itself does not change).
        uint256 holdingFeeRoundCreditX18;
    }

    struct MarketRiskParams {
        uint256 imrBps; // initial margin requirement bps
        uint256 mmrBps; // maintenance margin requirement bps
        uint256 liquidationPenaltyBps;
        uint256 penaltyCap; // absolute cap in quote units (1e18)
        uint256 maxPositionSize; // max position size per user in base units (0 = unlimited)
        uint256 minPositionSize; // min position size in base units (0 = no minimum)
    }

    /// @notice Per-market limits on aggregate open interest, in base units (1e18). 0 = no cap.
    struct OpenInterestCaps {
        uint128 maxGrossOI; // cap on long OI + short OI
        uint128 maxNetOI; // cap on |long OI - short OI|
    }

    /// @notice Per-market holding fee: a continuing fee on every open position's absolute notional at
    ///         the index, settled with funding and routed to the market's fee router when paid at
    ///         settlement. Any unpaid holding fee becomes `fundingDebt` (with `fundingDebtSurplus`);
    ///         when paid later, it can be booked as `fundingSurplus` within `_bookPot` limits (covering
    ///         shortfalls or flowing to the insurance fund; `FeeRouter` receives no share).
    struct HoldingFee {
        uint256 rateBpsPerYear; // fee per year on notional, in bps
        // Fee accrued per unit of base since the market's first rate, in quote value (1e18): the rate
        // times the index price integrated over the live funding time (vAMM.liveIndexSeconds)
        uint256 cumulativeX18;
        // Timestamp of the last holding-fee sync: updated on every _accrueHoldingFee call while
        // rateBpsPerYear != 0 (even if cumulativeX18 did not grow, e.g. during pauses, outages, or
        // unreadable liveIndexSeconds) and on setHoldingFeeRate when the prior rate was 0 (even if
        // the new rate is also 0).
        uint256 updatedAt;
    }

    /// @notice Margin a position received through depositMargin, which bypasses the vault's deposit
    ///         pause and caps, and that is still in the position: `amount` (1e18 quote value), and the
    ///         position's `size` in base when the lock was last written (a top-up or a reduction).
    ///         Each reduction of the position scales `amount` down with the size that stays open, as
    ///         it releases that share of the margin; growing the position back does not raise it
    ///         again. It is cleared when the position closes or flips, and does not count towards
    ///         the initial margin removeMargin must leave. Losses, funding and penalties charged to
    ///         the position's margin deduct from the margin lock first (_spendMarginLock).
    struct MarginLock {
        uint256 amount;
        uint256 size;
    }

    /// @notice Deprecated: the layout of ClearingHouse's retired deferred keeper shares (slot 25),
    ///         kept only so that slot keeps its type. Never read or written: a keeper is paid at the
    ///         liquidation or not at all.
    struct KeeperShare {
        uint128 deprecatedValueX18;
        uint128 units;
        uint64 deferredAt;
    }

    /// @notice Running totals of the liquidation shortfall waterfall for one quote token, in token
    ///         units. `fromInsurance`: paid by insurance funds into the vault. `fromSurplus`: taken from
    ///         unswept funding surplus. `socialized`: includes losses paid from prior wipe-out haircut
    ///         credit (`HaircutCreditUsed`), pro-rata cuts of vault balances, sequential cuts of funding
    ///         pots once balances are exhausted, outside `coverWipeoutHole` payments absorbing
    ///         `uncovered`, and winners' profit haircuts (`ProfitHaircut`) absorbing `uncovered`.
    ///         `uncovered`: a trade loss beyond every balance, pot and surplus in the token (X in the
    ///         solvency ledger). `unfundedFunding`: a liquidated payer's unpaid funding that nothing
    ///         covered; it is not a liability of the vault (receivers' unpaid claims stay pending within
    ///         the same funding epoch, but can be voided when the market's funding epoch rolls over).
    struct ShortfallStats {
        uint256 fromInsurance;
        uint256 fromSurplus;
        uint256 socialized;
        uint256 uncovered;
        uint256 unfundedFunding;
    }

    /// @notice Wipe-out epoch and signed wipe-out hole (token units) per quote token: `hole > 0` is an
    ///         uncovered wipe-out hole (blocks early reopen while OI remains, and is cleared once open
    ///         interest reaches 0 in `ClearingHouseLogic._applyTrade`); `hole < 0` is an over-haircut
    ///         credit absorbed by subsequent losses that stays until a reopen at zero open interest
    ///         (`pokeQuoteMarkets`) or `reclaimVaultExcess`.
    struct WipeoutState {
        uint128 epoch;
        int128 hole;
    }

    /// @notice Cumulative un-owed margin weight consumed (`marginSpent`) while a position coexists
    ///         with an owed protocol penalty on the same quote token (`valueSpent` deprecated).
    struct UnowedSpend {
        uint256 valueSpent;
        uint256 marginSpent;
    }

    /// @notice Cumulative vAMM funding indices snapshotted when a market's funding epoch rolls over.
    struct EpochSnap {
        uint256 longPayX18;
        uint256 shortPayX18;
        uint256 longReceiveX18;
        uint256 shortReceiveX18;
        uint256 longSurplusX18;
        uint256 shortSurplusX18;
    }

    /// @notice Per-market funding epoch, rounding-credit reserve, and protected socialized pot state.
    struct FundingState {
        uint256 epoch;
        mapping(address => uint256) accountEpoch;
        uint256 roundCreditTotalX18;
        uint256 protectedPotUnits;
        bool potImpaired;
        mapping(uint256 => EpochSnap) snaps;
    }

    // ===== Events =====
    event WipeoutHoleCovered(address indexed quoteToken, address indexed payer, uint256 applied, uint256 remainingHole);
    event ProfitHaircut(address indexed account, bytes32 indexed marketId, address indexed quoteToken, uint256 haircut);
    /// @notice Prior wipe-out profit-haircut credit (`hole < 0`) consumed in Step 2.5 of the shortfall
    ///         waterfall (after InsuranceFund and FundingSurplus, before depositor socialization), in
    ///         quote-token units. Folded into `ShortfallCovered.socialized` and `shortfallStats.socialized`.
    event HaircutCreditUsed(bytes32 indexed marketId, uint256 units);
    /// @notice One liquidation shortfall and how the waterfall covered it, in quote-token units:
    ///         shortfall == fromInsurance + fromSurplus + socialized + uncovered (after cancelling any
    ///         whole-unit unbooked funding surplus carry on toPot shortfalls). `toPot` marks a
    ///         payer's unpaid funding, whose covered part was added to the market's funding pot.
    event ShortfallCovered(
        bytes32 indexed marketId,
        address indexed account,
        uint256 shortfall,
        uint256 fromInsurance,
        uint256 fromSurplus,
        uint256 socialized,
        uint256 uncovered,
        bool toPot
    );
    /// @notice Net change in a market's funding pot in quote-token units (`units`), with `claimX18`
    ///         reporting the receiver's remaining claim (0 for non-receiver moves): positive when a
    ///         payer's debit or liquidation funding-shortfall cover (`coverShortfall` with `toPot`,
    ///         emitted under the liquidated payer's `account`) adds to the pot; negative when a
    ///         receiver is paid from the pot (`claimX18` = claim left) or when booked protocol funding
    ///         surplus leaves the pot (`_bookPot` when `paid < units`, e.g., flushing carried
    ///         `fundingSurplusCarryX18` into `fundingSurplus`, emitted under the settling `account`
    ///         with `claimX18 == 0`). Not emitted when a wipe-out Step-4 pot cut
    ///         (`ClearingHouseViews.coverShortfall`) lowers `fundingPot` to absorb a liquidation
    ///         shortfall (those cuts are reported in `ShortfallCovered.socialized` and
    ///         `shortfallStats.socialized` instead).
    event FundingPotMoved(bytes32 indexed marketId, address indexed account, int256 units, uint256 claimX18);
    event PendingFeesRerouted(
        address indexed fromRouter, address indexed toRouter, address indexed token, uint256 tradeFees, uint256 liqPenalties
    );
    event HoldingFeeRateSet(bytes32 indexed marketId, uint256 rateBpsPerYear);
    event MarginAdded(address indexed user, bytes32 indexed marketId, uint256 amount);
    event CollateralDeposited(address indexed user, address indexed token, uint256 amount);
    event CollateralWithdrawn(address indexed user, address indexed token, uint256 amount, uint256 received);
    event MarginRemoved(address indexed user, bytes32 indexed marketId, uint256 amount);
    event RiskParamsSet(
        bytes32 indexed marketId,
        uint256 imrBps,
        uint256 mmrBps,
        uint256 liquidationPenaltyBps,
        uint256 penaltyCap,
        uint256 maxPositionSize,
        uint256 minPositionSize
    );
    event FundingSettled(bytes32 indexed marketId, address indexed account, int256 fundingPayment);
    event LiquidatorWhitelistUpdated(address indexed liquidator, bool isWhitelisted);
    event AllowlistManagerUpdated(address indexed manager);
    event AllowlistEnforcementUpdated(bool enforced);
    event TraderAllowlistUpdated(address indexed trader, bool isAllowed);
    event OpenInterestCapsSet(bytes32 indexed marketId, uint256 maxGrossOI, uint256 maxNetOI);
    event LiquidationPriceBandSet(bytes32 indexed marketId, uint256 bandBps);
    /// @notice Legacy event kept for ABI compatibility; never emitted by ClearingHouse.
    event VaultUpdated(address indexed oldVault, address indexed newVault);
    /// @notice Legacy event kept for ABI compatibility; never emitted by ClearingHouse.
    event LegacyVaultWithdrawal(address indexed user, address indexed legacyVault, address indexed token, uint256 amount, uint256 received);
    /// @notice Emitted on liquidation execution. `penalty`, `liquidatorReward`, and `protocolFee` report
    ///         the charged amounts computed from the fill; actual collected keeper and protocol amounts
    ///         may be lower under bad debt or shortfall room caps.
    event LiquidationExecuted(
        bytes32 indexed marketId,
        address indexed liquidator,
        address indexed account,
        uint128 size,
        uint256 notional,
        uint256 penalty,
        uint256 liquidatorReward,
        uint256 protocolFee,
        uint256 insurancePayout
    );
    /// @notice Emitted on `openPosition`. On a position flip/reversal, `entryPrice` is the blended
    ///         execution price across the closing and opening legs, whereas stored
    ///         `PositionView.entryPriceX18` records the opening leg's exact entry price.
    event PositionOpened(
        address indexed user,
        bytes32 indexed marketId,
        bool isLong,
        uint128 size,
        uint256 entryPrice,
        uint256 margin
    );
    /// @notice Emitted on `closePosition`. `realizedPnL` reports the pre-haircut realized PnL; during
    ///         a quote-token wipe-out, any profit write-down is emitted separately via `ProfitHaircut`.
    event PositionClosed(
        address indexed user,
        bytes32 indexed marketId,
        uint128 size,
        uint256 exitPrice,
        int256 realizedPnL
    );
    /// @notice Emitted on trade execution. `realizedPnL` reports the pre-haircut realized PnL; during
    ///         a quote-token wipe-out, any profit write-down is emitted separately via `ProfitHaircut`.
    ///         On a position flip/reversal, `executionPrice` is the blended execution price across the
    ///         closing and opening legs, whereas stored `PositionView.entryPriceX18` records the
    ///         opening leg's exact entry price.
    event TradeExecuted(
        address indexed user,
        bytes32 indexed marketId,
        int256 baseDelta,
        int256 quoteDelta,
        uint256 executionPrice,
        int256 newSize,
        uint256 newMargin,
        int256 realizedPnL,
        uint256 fee
    );
    /// @notice Legacy event kept for ABI compatibility; never emitted by ClearingHouse.
    event PositionCleared(
        address indexed user,
        bytes32 indexed marketId,
        uint256 clearedMargin,
        uint256 oldReservedMargin,
        uint256 newReservedMargin
    );

    /// @notice The MarketRegistry this ClearingHouse reads markets from.
    function marketRegistry() external view returns (address);

    /// @notice Deposit collateral into the vault.
    function deposit(address token, uint256 amount) external;

    /// @notice Withdraw collateral from the vault.
    function withdraw(address token, uint256 amount) external;

    /// @notice Add margin to an open position (allowed while the market is paused).
    function addMargin(bytes32 marketId, uint256 amount) external;

    /// @notice Deposit quote tokens and add them to an open position's margin in one call. Ignores the
    ///         vault's deposit pause and caps (reverts while wipedOut, or QuoteOracleUnavailable during
    ///         any quote-oracle outage). Bounded by initial margin at the index, except during an index
    ///         outage (bounded by 100% notional at cachedIndexPrice, where carried funding debt stays
    ///         stored) or when curing carried funding debt while the index is readable (which pays debt
    ///         first before applying the IMR cap).
    function depositMargin(bytes32 marketId, uint256 amount) external;

    /// @notice Remove margin from a specific position.
    function removeMargin(bytes32 marketId, uint256 amount) external;

    /// @notice Open or increase a position, if executed no later than `deadline` (DeadlineExpired after
    ///         it), so a trade included late cannot execute against an index the trader never saw.
    /// @param marketId Bytes32 key (e.g., keccak256("H100-PERP"))
    /// @param isLong True for long (buy base), false for short (sell base)
    /// @param size Base units (1e18) to add in absolute value
    /// @param amountLimit For longs (buying base): max quote to spend, trade fee included. For shorts
    ///        (selling base): min quote to receive, net of the trade fee. During a wipe-out, also
    ///        covers any realized `ProfitHaircut` (including on flips). 0 = no limit.
    /// @param deadline Last timestamp at which the trade may execute.
    function openPosition(bytes32 marketId, bool isLong, uint128 size, uint256 amountLimit, uint256 deadline)
        external;

    /// @notice Close or reduce a position size in base units, if executed no later than `deadline`
    ///         (DeadlineExpired after it).
    /// @param amountLimit For closing longs (selling base): min quote to receive, net of the trade fee.
    ///        For closing shorts (buying base): max quote to spend, trade fee included. During a
    ///        wipe-out, also covers any realized `ProfitHaircut`. 0 = no limit.
    /// @param deadline Last timestamp at which the close may execute.
    function closePosition(bytes32 marketId, uint128 size, uint256 amountLimit, uint256 deadline) external;

    /// @notice Liquidate a portion or full position if below maintenance margin.
    /// @param amountLimit For closing longs (selling base): min quote to receive. For closing shorts (buying base): max quote to spend. 0 = no limit.
    /// @dev Takes no deadline: the keeper pays nothing and takes no position, and liquidatability, the
    ///      fill band and the penalty are all measured at execution, so a late call liquidates only a
    ///      position that is liquidatable when it lands.
    function liquidate(address account, bytes32 marketId, uint128 size, uint256 amountLimit) external;

    /// @notice Settle funding up to latest index for a given account on a market.
    function settleFunding(bytes32 marketId, address account) external;

    /// @notice Set risk parameters for a market.
    function setRiskParams(
        bytes32 marketId,
        uint256 imrBps,
        uint256 mmrBps,
        uint256 liquidationPenaltyBps,
        uint256 penaltyCap,
        uint256 maxPositionSize,
        uint256 minPositionSize
    ) external;

    /// @notice Check if a position is liquidatable.
    function isLiquidatable(address account, bytes32 marketId) external view returns (bool);

    /// @notice Get position details.
    function getPosition(address account, bytes32 marketId) external view returns (PositionView memory);

    /// @notice Get notional value of a position.
    function getNotional(address account, bytes32 marketId) external view returns (uint256);

    /// @notice Get margin ratio of a position.
    function getMarginRatio(address account, bytes32 marketId) external view returns (uint256);

    /// @notice Get total account value.
    function getAccountValue(address account) external view returns (int256);
}
