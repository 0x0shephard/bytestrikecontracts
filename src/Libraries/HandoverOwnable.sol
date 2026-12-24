// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @title HandoverOwnable
/// @notice Ownable2Step whose owner levers freeze while an ownership transfer is pending.
/// @dev Between transferOwnership and acceptOwnership the outgoing owner still owns the contract.
///      Here every function marked onlyActiveOwner reverts in that window, so what the new owner
///      accepts is exactly what was configured when the transfer started.
///      A transfer to a wrong address can be taken back at once (transferOwnership to zero or to the
///      current owner), so a mistyped handover never strands the contract, but taking it back does not
///      reopen the levers: they stay frozen for HANDOVER_CANCEL_DELAY from the cancellation,
///      unless the address that accepts ownership is the one whose transfer was taken back
///      (the cooldown binds the outgoing owner, not the owner it was handing over to). The outgoing
///      owner therefore cannot use a cancel, or a cancel and a new transfer to another address it
///      controls, to change anything in the window, while a transfer taken back and restarted to the
///      same new owner leaves that owner nothing frozen once it accepts — unless transfers to two
///      different addresses were cancelled during the same cooldown (which sets `handoverCancelledTo`
///      to `HANDOVER_CANCELLED_MIXED`, leaving setters frozen until `handoverCooldownUntil` even if
///      a transfer is restarted to a previously cancelled address).
///      Redirecting a pending transfer straight to another address is always refused (cancel first).
///      Contracts with a price or publishing role keep it outside these levers, so a handover never
///      stops prices.
abstract contract HandoverOwnable is Ownable2Step {
    /// @notice How long after a transfer cancellation the owner levers stay frozen (direct redirects are always refused).
    uint256 public constant HANDOVER_CANCEL_DELAY = 7 days;

    /// @notice When the pending transfer started (0: none pending)
    uint256 public handoverStartedAt;
    /// @notice Until when the owner levers stay frozen after a transfer was taken back
    uint256 public handoverCooldownUntil;
    /// @notice The pending owner whose transfer was taken back during the current cooldown
    ///         (HANDOVER_CANCELLED_MIXED once transfers to different addresses were taken back). Its
    ///         acceptance of a later transfer ends the cooldown (unless set to HANDOVER_CANCELLED_MIXED).
    address public handoverCancelledTo;
    /// @notice Monotonic handover counter, packed with handoverCancelledTo (0 extra slots).
    uint96 public handoverNonce;

    /// @dev handoverCancelledTo once transfers to two different addresses were taken back in one cooldown
    address internal constant HANDOVER_CANCELLED_MIXED = address(1);

    error OwnershipHandoverPending();
    error HandoverNotCancellable();
    error HandoverChanged();

    event HandoverStarted(address indexed pendingOwner, uint256 startedAt);
    event HandoverCancelled(address indexed pendingOwner, uint256 leversFrozenUntil);

    /// @dev The owner, only while no ownership transfer is pending or cooling down
    modifier onlyActiveOwner() {
        _checkActiveOwner();
        _;
    }

    /// @notice Starts a transfer. While one is pending: naming the same pending owner again leaves it as
    ///         it is; naming zero or the current owner takes it back (the levers stay frozen for
    ///         HANDOVER_CANCEL_DELAY from the cancellation); redirecting directly to another address is
    ///         refused (cancel first). After cancelling, another address may be nominated during cooldown,
    ///         but its owner levers stay frozen until the cooldown ends (only the cancelled recipient's
    ///         acceptance clears the cooldown early, unless transfers to two different addresses were
    ///         cancelled during the same cooldown, which sets `HANDOVER_CANCELLED_MIXED` and keeps
    ///         setters frozen until `handoverCooldownUntil` even when restarting to one of them).
    function transferOwnership(address newOwner) public virtual override onlyOwner {
        address pending = pendingOwner();
        if (pending != address(0)) {
            if (newOwner == pending) return;
            if (newOwner != address(0) && newOwner != owner()) revert HandoverNotCancellable();
            if (block.timestamp >= handoverCooldownUntil) handoverCancelledTo = pending;
            else if (handoverCancelledTo != pending) handoverCancelledTo = HANDOVER_CANCELLED_MIXED;
            uint256 frozenUntil = block.timestamp + HANDOVER_CANCEL_DELAY;
            if (frozenUntil > handoverCooldownUntil) handoverCooldownUntil = frozenUntil;
            handoverStartedAt = 0;
            super.transferOwnership(address(0));
            emit HandoverCancelled(pending, handoverCooldownUntil);
            return;
        }
        if (newOwner == address(0) || newOwner == owner()) return;
        _requireHandoverReady();
        handoverStartedAt = block.timestamp;
        handoverNonce += 1;
        super.transferOwnership(newOwner);
        emit HandoverStarted(newOwner, block.timestamp);
    }

    /// @notice Accepts the pending transfer only if the handover nonce matches `expectedNonce`.
    function acceptOwnership(uint96 expectedNonce) public virtual {
        if (handoverNonce != expectedNonce) revert HandoverChanged();
        acceptOwnership();
    }

    /// @notice Accepts the pending transfer. When the new owner is the sole address whose transfer was
    ///         taken back during the current cooldown (`handoverCancelledTo == msg.sender`, i.e., not
    ///         `HANDOVER_CANCELLED_MIXED` after cancelling transfers to two different addresses), the
    ///         cooldown ends: it only keeps the outgoing owner, or an address it redirected to, from
    ///         acting after a cancel (or until `handoverCooldownUntil` once mixed cancellations occurred).
    function acceptOwnership() public virtual override {
        super.acceptOwnership();
        if (handoverCancelledTo == msg.sender) {
            delete handoverCooldownUntil;
            delete handoverCancelledTo;
        }
    }

    /// @dev The owner while its levers are live, else zero: the outgoing owner has no special rights
    function _activeOwner() internal view returns (address) {
        return _handoverFrozen() ? address(0) : owner();
    }

    function _checkActiveOwner() internal view {
        _checkOwner();
        if (_handoverFrozen()) revert OwnershipHandoverPending();
    }

    function _handoverFrozen() internal view returns (bool) {
        return pendingOwner() != address(0) || block.timestamp < handoverCooldownUntil;
    }

    /// @dev Pre-handover readiness hook (e.g., separate publisher or non-owner side roles).
    function _requireHandoverReady() internal view virtual {}

    function _transferOwnership(address newOwner) internal virtual override {
        delete handoverStartedAt;
        super._transferOwnership(newOwner);
    }
}
