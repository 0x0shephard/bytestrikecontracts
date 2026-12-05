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
        // (1e18). The penalties of one liquidatable episode are capped at penaltyCap in total; reset
        // once the position is no longer liquidatable (after a liquidation, a top-up, at a settlement
        // or before a trade).
        uint256 liquidationPenaltyCharged;
        // Protocol share of the liquidation penalties of the current episode, in quote value (1e18), not
        // yet collected: a liquidation call that leaves size open collects only the keeper's share, so
        // the account's collateral still covers the loss of the later calls. Collected once the episode
        // ends (the position closed or no longer liquidatable); what the account cannot pay then is
        // recorded as bad debt.
        uint256 liquidationPenaltyOwed;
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
        uint256 cumulativeX18; // fee accrued per unit of notional since the market's first rate (1e18 = 100%)
        uint256 updatedAt; // last time cumulativeX18 was brought up to date
    }

    /// @notice What a liquidated account still owes on a quote token, in token units, summed over the
    ///         markets it was liquidated in: `insurance` is what their insurance funds advanced for it
    ///         (its uncovered trade loss and the keeper incentive its collateral could not pay),
    ///         `penalty` the protocol penalty shares it could not pay. Collected from the account's
    ///         later free balance on that token before it can be withdrawn or traded with. `marketId`
    ///         is the market whose liquidation last added to it. Whom each part is owed to is kept in
    ///         OwedLiquidationDebt, and each recovery goes to the fund or router that is owed it.
    struct LiquidationDebt {
        uint256 insurance;
        uint256 penalty;
        bytes32 marketId;
    }

    /// @notice The part of an account's LiquidationDebt owed to one recipient, in units of the quote
    ///         token: `insurance` is what an insurance fund advanced and is owed back, `penalty` the
    ///         penalty share a fee router is owed. The recipient is the fund or router the liquidated
    ///         market had when the debt arose, and stays the recipient if the market's fund and router
    ///         are changed later.
    struct OwedLiquidationDebt {
        uint256 insurance;
        uint256 penalty;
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

    /// @notice What an insurance fund paid into the vault for a position's unpaid funding debt, in
    ///         units of the quote token, and the fund that paid it. The receivers of that funding were
    ///         credited in full when they settled, so the fund backs their credits until the payer
    ///         pays: it advances up to the token units of the position's funding debt less its
    ///         surplus share (the part no receiver was credited) whenever a funding settlement leaves
    ///         more of it unbacked, and is repaid, into its vault balance booked in recoveredAdvances,
    ///         as that debt is paid. What a liquidation then cannot collect of the advanced part stays
    ///         owed by the account to this fund as liquidation debt. While `units` is not zero further
    ///         advances for the position come from the same fund, whatever fund the market has now.
    struct FundingAdvance {
        uint256 units;
        address insuranceFund;
    }

    // ===== Events =====
    event LiquidationDebtRecorded(
        address indexed account, address indexed quoteToken, bytes32 indexed marketId, uint256 insuranceUnits, uint256 penaltyUnits
    );
    event PendingFeesRerouted(
        address indexed fromRouter, address indexed toRouter, address indexed token, uint256 tradeFees, uint256 liqPenalties
    );
    event LiquidationDebtRecouped(
        address indexed account, address indexed quoteToken, address indexed recipient, uint256 insuranceUnits, uint256 penaltyUnits
    );
    event FundingDebtAdvanced(
        address indexed account, bytes32 indexed marketId, address indexed insuranceFund, uint256 units
    );
    event FundingAdvanceRepaid(
        address indexed account, bytes32 indexed marketId, address indexed insuranceFund, uint256 units
    );
    event BackstopAccountSet(address indexed account);
    event DebtSettledFromPosition(
        address indexed account, bytes32 indexed marketId, address indexed backstop, int256 size, uint256 priceX18
    );
    event RecoveredAdvancesSwept(address indexed insuranceFund, address indexed token, uint256 amount);
    event RecoveredAdvancesRerouted(
        address indexed fromFund, address indexed toFund, address indexed token, uint256 amount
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
    event BadDebtRecorded(
        address indexed account,
        bytes32 indexed marketId,
        uint256 shortfall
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
    /// @param amountLimit For longs (buying base): max quote to spend. For shorts (selling base): min quote to receive. 0 = no limit.
    function openPosition(bytes32 marketId, bool isLong, uint128 size, uint256 amountLimit) external;

    /// @notice Close or reduce a position size in base units.
    /// @param amountLimit For closing longs (selling base): min quote to receive. For closing shorts (buying base): max quote to spend. 0 = no limit.
    function closePosition(bytes32 marketId, uint128 size, uint256 amountLimit) external;

    /// @notice Liquidate a portion or full position if below maintenance margin.
    /// @param amountLimit For closing longs (selling base): min quote to receive. For closing shorts (buying base): max quote to spend. 0 = no limit.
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
