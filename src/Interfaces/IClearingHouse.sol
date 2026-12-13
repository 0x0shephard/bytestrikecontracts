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
        // claim on the position, subtracted from its equity, and settled when the position closes.
        uint256 fundingDebt;
        // Funding surplus index (IVAMM.cumulative{Long,Short}SurplusPerUnitX18) of the position's side
        // at its last settlement.
        uint256 lastFundingSurplusIndex;
        // Part of fundingDebt that is the position's funding surplus share (owed to the insurance fund,
        // not to any receiver), in quote value (1e18). Booked to fundingSurplus once the debt is paid;
        // dropped, with no insurance draw for it, if the debt is written off.
        uint256 fundingDebtSurplus;
        // Market holding fee index (HoldingFee.cumulativeX18) at the position's last settlement.
        uint256 lastHoldingFeeIndexX18;
        // Liquidation penalty charged since the position last became liquidatable, in quote value
        // (1e18): a running total of the current episode, reset once the position is no longer
        // liquidatable (after a liquidation, a top-up, at a settlement or before a trade). The cap
        // on penalties is set by liquidationSizeRef, not by this total.
        uint256 liquidationPenaltyCharged;
        // Protocol share of the liquidation penalties of the current episode, in quote value (1e18), not
        // yet collected: a liquidation call that leaves size open collects only the keeper's share, so
        // the account's collateral still covers the loss of the later calls. Collected once the episode
        // ends (the position closed or no longer liquidatable); what the account cannot pay then is
        // dropped (protocol income is never insured, socialized or owed).
        uint256 liquidationPenaltyOwed;
        // Absolute size (base, 1e18) the position had at its first liquidation since its owner last
        // traded it, 0 if none. Each liquidation's penalty is capped at penaltyCap * filled /
        // liquidationSizeRef, so all the liquidations between two trades of the owner pay at most
        // penaltyCap together, however they are split and whether or not the position recovered in
        // between. Reset by the owner's next trade.
        uint256 liquidationSizeRef;
        // What the position's funding debits, rounded up to whole quote-token units, took beyond the
        // debits (under one unit, in quote value 1e18). The units are in the market's pot, and the
        // position's next funding debit is reduced by this credit first, so settling a position
        // repeatedly charges the round-up once in total, not once per settlement.
        uint256 fundingRoundCreditX18;
        // The same for the position's holding fee debits, whose units went to the fee's destination:
        // the position's next holding fee is reduced by it first.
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
    ///         the index, settled with funding and routed to the market's fee router.
    struct HoldingFee {
        uint256 rateBpsPerYear; // fee per year on notional, in bps
        // Fee accrued per unit of base since the market's first rate, in quote value (1e18): the rate
        // times the index price integrated over the live funding time (vAMM.liveIndexSeconds)
        uint256 cumulativeX18;
        uint256 updatedAt; // last time cumulativeX18 was brought up to date (not moved while the rate is 0)
    }

    /// @notice Margin a position received through depositMargin, which bypasses the vault's deposit
    ///         pause and caps, and that is still in the position: `amount` (1e18 quote value), and the
    ///         position's `size` in base when the lock was last written (a top-up or a reduction).
    ///         Each reduction of the position scales `amount` down with the size that stays open, as
    ///         it releases that share of the margin; growing the position back does not raise it
    ///         again. It is cleared when the position closes or flips, and does not count towards
    ///         the initial margin removeMargin must leave. Losses, funding and penalties charged to
    ///         the position's margin do not lower it: they come out of the margin above the lock.
    struct MarginLock {
        uint256 amount;
        uint256 size;
    }

    /// @notice A keeper's share of an account's liquidations on one quote token that was deferred
    ///         because a sibling position's loss could not be measured (its index was down):
    ///         its value as the balance checks valued it when booked (1e18), the token units it
    ///         was booked from and when it was last added to. Paid to the keeper by the account's next
    ///         settlement that can measure every loss on the token, or by claimKeeperShare (anyone);
    ///         released DEFERRED_KEEPER_SHARE_EXPIRY after `deferredAt` if still unpaid.
    struct KeeperShare {
        uint128 valueX18;
        uint128 units;
        uint64 deferredAt;
    }

    /// @notice Running totals of the liquidation shortfall waterfall for one quote token, in token
    ///         units. `fromInsurance`: paid by insurance funds into the vault. `fromSurplus`: taken from
    ///         unswept funding surplus. `socialized`: removed pro rata from vault balances and funding
    ///         pots. `uncovered`: a trade loss beyond every balance, pot and surplus in the token (X in
    ///         the solvency ledger). `unfundedFunding`: a liquidated payer's unpaid funding that nothing
    ///         covered; it is not a liability of the vault (receivers' claims stay pending).
    struct ShortfallStats {
        uint256 fromInsurance;
        uint256 fromSurplus;
        uint256 socialized;
        uint256 uncovered;
        uint256 unfundedFunding;
    }

    // ===== Events =====
    /// @notice One liquidation shortfall and how the waterfall covered it, in quote-token units:
    ///         shortfall == fromInsurance + fromSurplus + socialized + uncovered. `toPot` marks a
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
    /// @notice Funding a payer paid into the market's pot (`units`), or a receiver was paid from it
    ///         (`units` negative), in quote-token units; `claimX18` is the receiver's claim left.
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
    event VaultUpdated(address indexed oldVault, address indexed newVault);
    event LegacyVaultWithdrawal(address indexed user, address indexed legacyVault, address indexed token, uint256 amount, uint256 received);
    /// @notice A closing position's owed protocol penalty share moved onto a same-quote sibling whose
    ///         loss could not be measured, to be collected when that sibling's episode ends.
    event PenaltyShareMoved(address indexed account, bytes32 indexed fromMarket, bytes32 indexed toMarket, uint256 valueX18);
    /// @notice A keeper's share deferred while a sibling's loss could not be measured.
    event KeeperShareDeferred(
        address indexed account, address indexed quoteToken, address indexed keeper, uint256 valueX18, uint256 units
    );
    /// @notice A deferred keeper share paid out (`units`; what the cap left of it).
    event KeeperShareClaimed(address indexed account, address indexed quoteToken, address indexed keeper, uint256 units);
    /// @notice What was left unpaid of a deferred keeper share released to the account at its expiry.
    event KeeperShareReleased(address indexed account, address indexed quoteToken, address indexed keeper, uint256 valueX18);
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
    event PositionOpened(
        address indexed user,
        bytes32 indexed marketId,
        bool isLong,
        uint128 size,
        uint256 entryPrice,
        uint256 margin
    );
    event PositionClosed(
        address indexed user,
        bytes32 indexed marketId,
        uint128 size,
        uint256 exitPrice,
        int256 realizedPnL
    );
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
    ///         vault's deposit pause and caps; the margin after it may not exceed the initial margin.
    function depositMargin(bytes32 marketId, uint256 amount) external;

    /// @notice Remove margin from a specific position.
    function removeMargin(bytes32 marketId, uint256 amount) external;

    /// @notice Open or increase a position.
    /// @param marketId Bytes32 key (e.g., keccak256("H100-PERP"))
    /// @param isLong True for long (buy base), false for short (sell base)
    /// @param size Base units (1e18) to add in absolute value
    /// @param amountLimit For longs (buying base): max quote to spend, trade fee included. For shorts
    ///        (selling base): min quote to receive, net of the trade fee. 0 = no limit.
    function openPosition(bytes32 marketId, bool isLong, uint128 size, uint256 amountLimit) external;

    /// @notice openPosition that reverts (DeadlineExpired) when executed after `deadline`, so a trade
    ///         included late cannot execute against an index the trader never saw.
    function openPosition(bytes32 marketId, bool isLong, uint128 size, uint256 amountLimit, uint256 deadline)
        external;

    /// @notice Close or reduce a position size in base units.
    /// @param amountLimit For closing longs (selling base): min quote to receive, net of the trade fee.
    ///        For closing shorts (buying base): max quote to spend, trade fee included. 0 = no limit.
    function closePosition(bytes32 marketId, uint128 size, uint256 amountLimit) external;

    /// @notice closePosition that reverts (DeadlineExpired) when executed after `deadline`.
    function closePosition(bytes32 marketId, uint128 size, uint256 amountLimit, uint256 deadline) external;

    /// @notice Liquidate a portion or full position if below maintenance margin.
    /// @param amountLimit For closing longs (selling base): min quote to receive. For closing shorts (buying base): max quote to spend. 0 = no limit.
    function liquidate(address account, bytes32 marketId, uint128 size, uint256 amountLimit) external;

    /// @notice Pays `keeper` its share of `account`'s liquidations on `quoteToken` deferred while
    ///         another position's loss on the token could not be measured. Callable by anyone.
    function claimKeeperShare(address account, address quoteToken, address keeper) external;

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
