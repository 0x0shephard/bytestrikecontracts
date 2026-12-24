// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title IFeeRouter
/// @notice Splits and routes protocol fees and liquidation penalties between an insurance fund and a treasury.
/// @dev Deploy one instance per quote token. Clearinghouse transfers tokens to the router, then calls hooks.
interface IFeeRouter {
    // ========= Events =========

    /// @notice Emitted when the clearinghouse address is updated.
    event ClearinghouseSet(address indexed ch);

    /// @notice Emitted when the insurance fund address is updated.
    event InsuranceFundSet(address indexed fund);

    /// @notice Emitted when the treasury admin address is updated.
    event TreasuryAdminSet(address indexed treasuryAdmin);

    /// @notice Emitted when treasury funds are withdrawn.
    event TreasuryWithdrawn(address indexed to, uint256 amount);

    /// @notice Emitted when the insurance-fund / treasury split ratios are updated.
    event SplitsSet(uint16 tradeToFundBps, uint16 liqToFundBps);

    /// @notice Emitted when a trade fee is split and routed.
    /// @dev `toTreasury` is the newly released treasury share and excludes any deferred fund share
    ///      (and its paired deferred treasury pool). If the router holds zero unreserved balance to
    ///      split, `totalAmount` still reports the full requested `amount` (with `0, 0` splits).
    event TradeFeeRouted(uint256 totalAmount, uint256 toInsuranceFund, uint256 toTreasury);

    /// @notice Emitted when a liquidation penalty is split and routed.
    /// @dev `toTreasury` is the newly released treasury share and excludes any deferred fund share
    ///      (and its paired deferred treasury pool). If the router holds zero unreserved balance to
    ///      split, `totalAmount` still reports the full requested `amount` (with `0, 0` splits).
    event LiquidationPenaltyRouted(uint256 totalAmount, uint256 toInsuranceFund, uint256 toTreasury);

    /// @notice Emitted when a fund share is deferred on a surcharge token, either due to budget
    ///         exhaustion or because a catch-up transfer from an existing pool is judged uneconomic
    ///         (net surcharge above the current receipt exceeds `toFund`, reverting `UneconomicCatchUp`).
    ///         In the uneconomic case, raw top-ups alone do not resolve the deferral: larger or accumulated smaller receipts can resolve an uneconomic catch-up once `toFund >= max(surcharge - actualAmount, 0)`.
    ///         Separately, the active owner can use `settleOwed()` whenever the router can deliver `totalOwed()` in full, including transfer costs.
    /// @dev The 3rd argument (`totalOwed`) emits that ledger's updated owed balance (`tradeFundOwed`
    ///      or `liqFundOwed`), not the combined sum `totalOwed()`.
    event FundShareDeferred(bool indexed isLiquidationPenalty, uint256 fundShare, uint256 totalOwed);

    /// @notice Emitted when part of a fund share cannot be backed after a partial send or undeliverable transfer.
    event FundShareWrittenOff(bool indexed isLiquidationPenalty, uint256 amount);

    /// @notice Emitted when deferred fund debt is explicitly settled by the owner via `settleOwed`.
    event FundOwedSettled(uint256 toInsuranceFund, uint256 routerLoss);

    /// @notice Emitted when deferred treasury reserves (`tradePool`/`liqPool` above `totalOwed()`) are
    ///         released by `settleOwed` or trimmed by an active-owner `withdrawTreasury` call.
    event DeferredTreasuryReleased(uint256 amount);

    // ========= Views =========

    /// @notice The ERC20 this router splits and withdraws; it cannot route any other token.
    function quoteToken() external view returns (address);

    /// @notice Total deferred insurance-fund share currently owed across trade and liquidation ledgers.
    function totalOwed() external view returns (uint256);

    // ========= Fee Routing =========

    /// @notice Routes a trade fee to the insurance fund and treasury according to the configured split.
    /// @dev Called by the clearinghouse after transferring quote tokens to this contract.
    /// @param amount Quote-token amount (native decimals) to route.
    function onTradeFee(uint256 amount) external;

    /// @notice Routes a liquidation penalty to the insurance fund and treasury according to the configured split.
    /// @dev Called by the clearinghouse after transferring quote tokens to this contract.
    /// @param amount Quote-token amount (native decimals) to route.
    function onLiquidationPenalty(uint256 amount) external;

    // ========= Admin =========

    /// @notice Updates the insurance fund destination for the fund share of fees.
    /// @param fund New insurance fund address; must not be zero.
    function setInsuranceFund(address fund) external;

    /// @notice Updates the address authorized to withdraw accumulated treasury fees.
    /// @param treasuryAdmin New treasury admin address; must not be zero.
    function setTreasuryAdmin(address treasuryAdmin) external;

    /// @notice Withdraws accumulated treasury fees to a specified address.
    /// @dev Callable by the treasury admin or the active contract owner (the owner cannot call during
    ///      an active ownership handover).
    /// @param to Destination address for the withdrawal; must not be zero.
    /// @param amount Quote-token amount to withdraw; must be greater than zero.
    function withdrawTreasury(address to, uint256 amount) external;

    /// @notice Updates the basis-point split ratios for insurance fund vs treasury.
    /// @param tradeToFundBps Portion of trade fees routed to the insurance fund (out of 10 000).
    /// @param liqToFundBps Portion of liquidation penalties routed to the insurance fund (out of 10 000).
    function setSplits(uint16 tradeToFundBps, uint16 liqToFundBps) external;

    /// @notice Settles all deferred insurance-fund debt atomically using the router's token balance.
    function settleOwed() external;
}
