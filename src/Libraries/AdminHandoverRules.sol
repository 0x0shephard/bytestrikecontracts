// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AccessControlDefaultAdminRules} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";

/// @title AdminHandoverRules
/// @notice AccessControlDefaultAdminRules whose default admin powers freeze while a default admin
///         transfer is pending, as HandoverOwnable does for an owner.
/// @dev Between beginDefaultAdminTransfer and acceptDefaultAdminTransfer the outgoing admin still holds
///      DEFAULT_ADMIN_ROLE. Here every check of that role (onlyRole(DEFAULT_ADMIN_ROLE): granting and
///      revoking the roles it administers, changing the delay, and the contract's own `_isActiveAdmin`
///      checks) fails in that window, so what the new admin accepts is what was configured when the
///      transfer started. Holders of the other roles (market, parameter, pause guardian, vault admin)
///      keep acting, so a pause guardian or vault admin granted before the transfer can still pause in
///      an emergency. The default admin itself holds none of them while a transfer is pending or cooling
///      down: a transfer cannot start while it holds any other role (it revokes them first, and granting
///      is frozen in the window), and any other role it still holds does not pass for it in that window
///      (_checkRole, _hasLiveRole), so the outgoing admin keeps no lever through another role.
///      DEFAULT_ADMIN_ROLE cannot be renounced (renounceRole, or a transfer to address(0)): the role
///      administers every other one and these contracts are not upgradeable, so losing it could never be
///      undone.
///      A transfer to a wrong address can be cancelled at once, but the default admin powers then stay
///      frozen for HANDOVER_CANCEL_DELAY from the cancellation (however long the transfer was pending),
///      whoever is admin by then, unless the admin that accepts is the one whose transfer was cancelled
///      (then the cooldown ends: it binds the outgoing admin, not the admin it was handing over to);
///      redirecting a pending transfer straight to another admin is refused for HANDOVER_CANCEL_DELAY
///      after its schedule. Naming the pending admin again changes nothing.
abstract contract AdminHandoverRules is AccessControlDefaultAdminRules {
    /// @notice How long the default admin powers stay frozen after a transfer is cancelled, counted from
    ///         the cancellation (and how long after its schedule a pending transfer cannot be redirected)
    uint256 public constant HANDOVER_CANCEL_DELAY = 7 days;

    /// @notice Until when the default admin powers stay frozen after a transfer was cancelled
    uint256 public adminHandoverCooldownUntil;
    /// @notice The pending admin whose transfer was cancelled during the current cooldown
    ///         (ADMIN_HANDOVER_CANCELLED_MIXED once transfers to different admins were cancelled). Its
    ///         acceptance of a later transfer ends the cooldown.
    address public adminHandoverCancelledTo;

    /// @dev adminHandoverCancelledTo once transfers to two different admins were cancelled in one cooldown
    address internal constant ADMIN_HANDOVER_CANCELLED_MIXED = address(1);

    error AdminHandoverPending();
    error HandoverNotCancellable();
    /// @dev DEFAULT_ADMIN_ROLE cannot be renounced or transferred to address(0)
    error DefaultAdminRenounceDisabled();
    /// @dev A default admin transfer cannot start while the admin holds another role
    error AdminHoldsOtherRoles();

    /// @notice Starts a default admin transfer. While one is pending, naming the same admin again does
    ///         nothing, and naming another one is refused until HANDOVER_CANCEL_DELAY after its schedule
    ///         (cancel it first). address(0) is refused (the role cannot be renounced), and so is any
    ///         transfer while the admin holds another role: it revokes its other roles first, so nothing
    ///         it holds keeps working while its default admin powers are frozen, or after it retires.
    function beginDefaultAdminTransfer(address newAdmin) public virtual override {
        _requireDefaultAdminForHandover();
        if (newAdmin == address(0)) revert DefaultAdminRenounceDisabled();
        if (_holdsOtherRoles(msg.sender)) revert AdminHoldsOtherRoles();
        (address pending, uint48 schedule) = pendingDefaultAdmin();
        if (pending != address(0)) {
            if (newAdmin == pending) return;
            if (block.timestamp < uint256(schedule) + HANDOVER_CANCEL_DELAY) revert HandoverNotCancellable();
        }
        _beginDefaultAdminTransfer(newAdmin);
    }

    /// @notice Cancels a pending default admin transfer. The default admin powers stay frozen for
    ///         HANDOVER_CANCEL_DELAY from now, however long the transfer was pending, so a cancel never
    ///         unfreezes them at once.
    function cancelDefaultAdminTransfer() public virtual override {
        _requireDefaultAdminForHandover();
        (address pending, uint48 schedule) = pendingDefaultAdmin();
        if (pending != address(0) || schedule != 0) {
            uint256 frozenUntil = block.timestamp + HANDOVER_CANCEL_DELAY;
            if (block.timestamp >= adminHandoverCooldownUntil) adminHandoverCancelledTo = pending;
            else if (adminHandoverCancelledTo != pending) adminHandoverCancelledTo = ADMIN_HANDOVER_CANCELLED_MIXED;
            if (frozenUntil > adminHandoverCooldownUntil) adminHandoverCooldownUntil = frozenUntil;
        }
        _cancelDefaultAdminTransfer();
    }

    /// @notice Accepts the pending default admin transfer. When the new admin is the one whose transfer
    ///         was cancelled during the current cooldown, the cooldown ends.
    function acceptDefaultAdminTransfer() public virtual override {
        super.acceptDefaultAdminTransfer();
        if (adminHandoverCancelledTo == msg.sender) {
            delete adminHandoverCooldownUntil;
            delete adminHandoverCancelledTo;
        }
    }

    /// @notice DEFAULT_ADMIN_ROLE cannot be renounced; any other role can, by its holder, as usual
    function renounceRole(bytes32 role, address account) public virtual override {
        if (role == DEFAULT_ADMIN_ROLE) revert DefaultAdminRenounceDisabled();
        super.renounceRole(role, account);
    }

    /// @dev While a default admin transfer is pending or cooling down, DEFAULT_ADMIN_ROLE does not pass,
    ///      and no other role passes for the default admin either
    function _checkRole(bytes32 role, address account) internal view virtual override {
        if (_adminHandoverFrozen() && (role == DEFAULT_ADMIN_ROLE || account == defaultAdmin())) {
            revert AdminHandoverPending();
        }
        super._checkRole(role, account);
    }

    /// @dev `account` holds `role`, unless it is the default admin while its powers are frozen by a handover.
    ///      Use it, not hasRole, wherever a role other than DEFAULT_ADMIN_ROLE authorizes a call.
    function _hasLiveRole(bytes32 role, address account) internal view returns (bool) {
        return hasRole(role, account) && !(account == defaultAdmin() && _adminHandoverFrozen());
    }

    /// @dev `account` holds DEFAULT_ADMIN_ROLE and its powers are not frozen by a handover
    function _isActiveAdmin(address account) internal view returns (bool) {
        return hasRole(DEFAULT_ADMIN_ROLE, account) && !_adminHandoverFrozen();
    }

    /// @dev A transfer (or a renouncement scheduled before this version) is pending, or a cancelled one
    ///      is cooling down
    function _adminHandoverFrozen() internal view returns (bool) {
        (address pending, uint48 schedule) = pendingDefaultAdmin();
        return pending != address(0) || schedule != 0 || block.timestamp < adminHandoverCooldownUntil;
    }

    /// @dev Whether `account` holds any of the contract's roles other than DEFAULT_ADMIN_ROLE
    function _holdsOtherRoles(address account) internal view virtual returns (bool);

    function _requireDefaultAdminForHandover() private view {
        if (!hasRole(DEFAULT_ADMIN_ROLE, msg.sender)) {
            revert AccessControlUnauthorizedAccount(msg.sender, DEFAULT_ADMIN_ROLE);
        }
    }
}
