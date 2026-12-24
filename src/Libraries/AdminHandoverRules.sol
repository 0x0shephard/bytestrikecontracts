// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AccessControlDefaultAdminRules} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";

/// @title AdminHandoverRules
/// @notice AccessControlDefaultAdminRules whose default admin powers freeze while a default admin
///         transfer is pending, as HandoverOwnable does for an owner.
/// @dev Between beginDefaultAdminTransfer and acceptDefaultAdminTransfer the outgoing admin still holds
///      DEFAULT_ADMIN_ROLE. Here every check of that role (onlyRole(DEFAULT_ADMIN_ROLE): granting and
///      revoking the roles it administers, changing the delay, and the contract's own `_isActiveAdmin`
///      checks) fails in that window, freezing default-admin changes until acceptance. Holders of the
///      other roles (`MARKET_ADMIN_ROLE`, `PARAM_ADMIN_ROLE`, `PAUSE_GUARDIAN_ROLE`, `VAULT_ADMIN_ROLE`)
///      remain active during a default admin handover, so besides emergency pausing they can still
///      change settings gated by those roles (such as a market's index oracle via `setOracle`, trade
///      fees, or collateral haircuts/caps).
///      A transfer to a wrong address can be cancelled at once, but the default admin powers then stay
///      frozen for HANDOVER_CANCEL_DELAY from the cancellation, whoever is admin by
///      then, unless the admin that accepts is the sole one whose transfer was cancelled (then the
///      cooldown ends: it binds the outgoing admin, not the admin it was handing over to — unless
///      transfers to two different admins were cancelled during the same cooldown, which sets
///      `adminHandoverCancelledTo` to `ADMIN_HANDOVER_CANCELLED_MIXED` and keeps default admin powers
///      frozen until `adminHandoverCooldownUntil` even when restarting to one of them); redirecting a
///      pending transfer straight to another admin is always refused (cancel first).
///      Naming the pending admin again changes nothing.
abstract contract AdminHandoverRules is AccessControlDefaultAdminRules {
    /// @notice How long after a transfer cancellation the default admin powers stay frozen (direct redirects are always refused).
    uint256 public constant HANDOVER_CANCEL_DELAY = 7 days;
    /// @notice Maximum allowed default admin transfer delay (prevents multi-year delay lockouts).
    uint48 public constant MAX_ADMIN_DELAY = 30 days;

    /// @notice Until when the default admin powers stay frozen after a transfer was cancelled
    uint256 public adminHandoverCooldownUntil;
    /// @notice The pending admin whose transfer was cancelled during the current cooldown
    ///         (ADMIN_HANDOVER_CANCELLED_MIXED once transfers to different admins were cancelled). Its
    ///         acceptance of a later transfer ends the cooldown (unless set to
    ///         ADMIN_HANDOVER_CANCELLED_MIXED).
    address public adminHandoverCancelledTo;

    /// @dev adminHandoverCancelledTo once transfers to two different admins were cancelled in one cooldown
    address internal constant ADMIN_HANDOVER_CANCELLED_MIXED = address(1);

    error AdminHandoverPending();
    error HandoverNotCancellable();

    /// @notice Starts a default admin transfer. While one is pending, naming the same admin again does
    ///         nothing and redirecting to another admin is refused (cancel first). Rejects zero address
    ///         (renouncing default admin is disabled), self-transfer (`newAdmin == msg.sender`), any
    ///         pending delay change, an outgoing admin holding an operational role, or a missing
    ///         emergency role holder (`_hasEmergencyRoleHolder()`: `MarketRegistry` requires at least
    ///         one `PAUSE_GUARDIAN_ROLE` holder and at least one `MARKET_ADMIN_ROLE` holder;
    ///         `CollateralVault` requires at least one `VAULT_ADMIN_ROLE` holder). All precondition
    ///         failures revert uniformly with `HandoverNotCancellable` without distinguishing which
    ///         condition failed. After cancelling, another address may be nominated during cooldown,
    ///         but default admin powers stay frozen until the cooldown ends (only the cancelled
    ///         recipient's acceptance clears the cooldown early, unless transfers to two different
    ///         admins were cancelled during the same cooldown, which sets
    ///         `ADMIN_HANDOVER_CANCELLED_MIXED` and keeps default admin powers frozen until
    ///         `adminHandoverCooldownUntil` even when restarting to one of them).
    function beginDefaultAdminTransfer(address newAdmin) public virtual override {
        _requireDefaultAdminForHandover();
        (address pending, uint48 schedule) = pendingDefaultAdmin();
        if (pending != address(0) && newAdmin == pending) return;
        (, uint48 delaySchedule) = pendingDefaultAdminDelay();
        if (
            pending != address(0) || schedule != 0 || delaySchedule != 0 || newAdmin == address(0)
                || newAdmin == msg.sender || _holdsOperationalRole(msg.sender) || !_hasEmergencyRoleHolder()
        ) {
            revert HandoverNotCancellable();
        }
        _beginDefaultAdminTransfer(newAdmin);
    }

    /// @notice Schedules a change to the default admin transfer delay, bounded by MAX_ADMIN_DELAY.
    function changeDefaultAdminDelay(uint48 newDelay) public virtual override {
        if (newDelay > MAX_ADMIN_DELAY) revert HandoverNotCancellable();
        super.changeDefaultAdminDelay(newDelay);
    }

    /// @notice Cancels a pending default admin transfer. The default admin powers stay frozen for
    ///         HANDOVER_CANCEL_DELAY from the cancellation unless only that single cancelled address
    ///         was cancelled in the cooldown and later accepts (`adminHandoverCancelledTo !=
    ///         ADMIN_HANDOVER_CANCELLED_MIXED`).
    function cancelDefaultAdminTransfer() public virtual override {
        _requireDefaultAdminForHandover();
        (address pending, uint48 schedule) = pendingDefaultAdmin();
        if (pending != address(0) || schedule != 0) {
            if (pending == address(0)) adminHandoverCancelledTo = ADMIN_HANDOVER_CANCELLED_MIXED;
            else if (block.timestamp >= adminHandoverCooldownUntil) adminHandoverCancelledTo = pending;
            else if (adminHandoverCancelledTo != pending) adminHandoverCancelledTo = ADMIN_HANDOVER_CANCELLED_MIXED;
            uint256 frozenUntil = block.timestamp + HANDOVER_CANCEL_DELAY;
            if (frozenUntil > adminHandoverCooldownUntil) adminHandoverCooldownUntil = frozenUntil;
        }
        _cancelDefaultAdminTransfer();
    }

    /// @notice Accepts the pending default admin transfer only if its schedule matches `expectedSchedule`
    ///         and no foreign-nominee cancel cooldown is still active.
    function acceptDefaultAdminTransfer(uint48 expectedSchedule) public virtual {
        (, uint48 schedule) = pendingDefaultAdmin();
        if (schedule != expectedSchedule) revert HandoverNotCancellable();
        if (block.timestamp < adminHandoverCooldownUntil && adminHandoverCancelledTo != msg.sender) {
            revert AdminHandoverPending();
        }
        acceptDefaultAdminTransfer();
    }

    /// @notice Accepts the pending default admin transfer. When the new admin is the sole one whose
    ///         transfer was cancelled during the current cooldown (`adminHandoverCancelledTo == msg.sender`,
    ///         i.e., not `ADMIN_HANDOVER_CANCELLED_MIXED` after cancelling transfers to two different
    ///         admins), the cooldown ends.
    function acceptDefaultAdminTransfer() public virtual override {
        super.acceptDefaultAdminTransfer();
        if (adminHandoverCancelledTo == msg.sender) {
            delete adminHandoverCooldownUntil;
            delete adminHandoverCancelledTo;
        }
    }

    /// @notice Renounces `role` for `account`. Refused while a default admin handover is frozen if
    ///         doing so would leave `_hasEmergencyRoleHolder()` false (`MarketRegistry` requires both
    ///         `PAUSE_GUARDIAN_ROLE` and `MARKET_ADMIN_ROLE` to retain at least one holder;
    ///         `CollateralVault` requires `VAULT_ADMIN_ROLE` to retain at least one holder).
    function renounceRole(bytes32 role, address account) public virtual override {
        super.renounceRole(role, account);
        if (_adminHandoverFrozen() && !_hasEmergencyRoleHolder()) revert AdminHandoverPending();
    }

    /// @dev DEFAULT_ADMIN_ROLE does not pass while a default admin transfer is pending or cooling down
    function _checkRole(bytes32 role, address account) internal view virtual override {
        if (role == DEFAULT_ADMIN_ROLE && _adminHandoverFrozen()) revert AdminHandoverPending();
        super._checkRole(role, account);
    }

    /// @dev `account` holds DEFAULT_ADMIN_ROLE and its powers are not frozen by a handover
    function _isActiveAdmin(address account) internal view returns (bool) {
        return hasRole(DEFAULT_ADMIN_ROLE, account) && !_adminHandoverFrozen();
    }

    function _adminHandoverFrozen() internal view returns (bool) {
        (address pending, uint48 schedule) = pendingDefaultAdmin();
        return pending != address(0) || schedule != 0 || block.timestamp < adminHandoverCooldownUntil;
    }

    /// @dev Whether `account` still holds any operational sub-role that would survive the handover freeze.
    function _holdsOperationalRole(address account) internal view virtual returns (bool);

    /// @dev Whether the required emergency role holders exist to survive the handover freeze
    ///      (`MarketRegistry`: both a `PAUSE_GUARDIAN_ROLE` holder and a `MARKET_ADMIN_ROLE` holder;
    ///      `CollateralVault`: a `VAULT_ADMIN_ROLE` holder).
    function _hasEmergencyRoleHolder() internal view virtual returns (bool);

    function _requireDefaultAdminForHandover() private view {
        if (!hasRole(DEFAULT_ADMIN_ROLE, msg.sender)) {
            revert AccessControlUnauthorizedAccount(msg.sender, DEFAULT_ADMIN_ROLE);
        }
    }
}
