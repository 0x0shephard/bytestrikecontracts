// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title IInsuranceFund
/// @notice Receives protocol fee share and maintains reserves to cover bad-debt shortfalls (not liquidation incentives).
/// @dev Interface only; implementations may use AccessControl for auth (e.g., CLEARINGHOUSE_ROLE, ADMIN_ROLE).
interface IInsuranceFund {
    // ========= Events =========
    /// @notice Emitted when fees are routed in by the fee router (accounting hook).
    event FeeReceived(address indexed from, uint256 amount);

    /// @notice Emitted when someone voluntarily tops up the fund or when protocol surplus is swept into it (`onSurplusReceived`).
    event Donated(address indexed from, uint256 amount);

    /// @notice Emitted on successful payout from the fund.
    event Payout(address indexed to, uint256 amount);

    /// @notice Admin updates the fee router that is allowed to notify fee intake.
    event RouterUpdated(address indexed router, bool allowed);
    event ClearinghouseUpdated(address indexed clearinghouse);

    /// @notice Admin updates authorized caller (e.g., clearinghouse) that can request payouts.
    event AuthorizedUpdated(address indexed caller, bool allowed);

    /// @notice Emitted when quote tokens received by plain transfer are booked into the tracked balance.
    event Synced(uint256 amount);

    /// @notice Admin rescues arbitrary tokens accidentally sent to the fund.
    event TokenRescued(address indexed token, address indexed to, uint256 amount);

    // ========= Admin/Mutative =========
    /// @notice Pulls `amount` quote tokens from the authorized fee router via safeTransferFrom and books
    ///         the actual balance delta received.
    /// @dev Implementations should restrict caller to the configured router.
    /// @param amount Amount of quote tokens to pull (1e18 if quote has 18 decimals).
    function onFeeReceived(uint256 amount) external;

    /// @notice Transfer funds out to a target to cover bad-debt shortfalls (liquidation incentives are paid from liquidated collateral, not this fund).
    /// @dev Implementations should restrict caller to an authorized module (e.g., Clearinghouse).
    ///      Reverts if `amount` exceeds the modular tracked balance
    ///      (`unchecked { totalReceived() - totalPaid() }`) or if the spendable balance (tracked
    ///      balance capped at actual token holdings) is zero — it does not silently pay a smaller
    ///      amount in those cases. Otherwise, pays less than `amount` (possibly 0) only on proof that
    ///      `amount` plus any sender-side token surcharge exceeds spendable balance; other transfer
    ///      failures revert.
    /// @return paid The amount sent to `to`: `amount`, or less when any sender-side token surcharge
    ///         has to fit the spendable balance too.
    function payout(address to, uint256 amount) external returns (uint256 paid);

    /// @notice Books up to `amount` quote tokens an authorized module transferred straight to the fund.
    /// @return booked The amount added to the tracked balance.
    function onSurplusReceived(uint256 amount) external returns (uint256 booked);

    /// @notice Pulls `amount` quote tokens from the caller via safeTransferFrom (requires prior approval)
    ///         and books the actual balance delta received.
    function donate(uint256 amount) external;

    /// @notice Set or revoke an authorized caller that can request payouts.
    function setAuthorized(address caller, bool allowed) external;

    /// @notice Enable or disable a fee router that is allowed to notify fee intake.
    function setFeeRouter(address router, bool allowed) external;

    /// @notice Book quote tokens sent to the fund by plain transfer into the tracked balance.
    /// @dev Owner-only. Returns the amount booked (token balance minus tracked balance, or 0).
    function sync() external returns (uint256 booked);

    /// @notice Rescue arbitrary tokens mistakenly sent to this contract.
    /// @dev Admin-only in implementation; quote token rescue should typically be disallowed or guarded.
    function rescueToken(address token, address to, uint256 amount) external;

    // ========= Views =========
    /// @notice Quote token held by this fund for payouts (one shared InsuranceFund per quote token
    ///         is recommended: separate funds on the same quote token cause cross-fund excess
    ///         redirection via `reclaimVaultExcess`/zero-OI reopen to the first listed market's fund
    ///         and liquidation-order sensitivity across funds).
    function quoteToken() external view returns (address);

    /// @notice Current clearinghouse address.
    function clearinghouse() external view returns (address);

    /// @notice Returns whether an address is an authorized fee router.
    function isRouter(address router) external view returns (bool);

    /// @notice Returns whether an address is authorized to request payouts.
    function isAuthorized(address caller) external view returns (bool);

    /// @notice Raw quote token balance held by the fund.
    /// @dev Can exceed the payable tracked balance (computed via modular `unchecked { totalReceived() - totalPaid() }`)
    ///      after a plain transfer; size payouts by that modular tracked balance, not by raw balance().
    function balance() external view returns (uint256);

    /// @notice Cumulative accounting: total fees and donations received.
    function totalReceived() external view returns (uint256);

    /// @notice Cumulative accounting: total balance lost by the fund on payouts (payouts sent plus any
    ///         sender-side surcharge taken by the token); `unchecked { totalReceived() - totalPaid() }`
    ///         gives the modular tracked balance.
    function totalPaid() external view returns (uint256);
}
