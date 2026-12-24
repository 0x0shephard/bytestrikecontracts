// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";

/// @title HandoverOwnableUpgradeable
/// @notice HandoverOwnable for UUPS proxies (ClearingHouse, vAMM): every owner lever, upgrades included,
///         freezes while an ownership transfer is pending.
/// @dev Same rules as HandoverOwnable: between transferOwnership and acceptOwnership every function
///      gated by onlyActiveOwner (and _authorizeUpgrade) reverts, freezing this contract's owner-gated
///      configuration during the handover. Settings on external contracts controlled by non-default-admin
///      roles (such as `MARKET_ADMIN_ROLE`, `PARAM_ADMIN_ROLE`, or `VAULT_ADMIN_ROLE` changing a market's
///      index oracle or collateral haircut) can still be updated by those role holders during a handover.
///      A mistyped transfer can be taken back at once (to zero or the current owner), but the levers
///      then stay frozen for HANDOVER_CANCEL_DELAY from the cancellation, whoever owns the proxy by
///      then, unless the address that accepts is the sole one whose transfer was taken back (then the
///      cooldown ends — unless transfers to two different addresses were cancelled during the same
///      cooldown, which sets `handoverCancelledTo` to `HANDOVER_CANCELLED_MIXED` and keeps setters
///      frozen until `handoverCooldownUntil` even when restarting to one of them); redirecting a
///      pending transfer directly to another address is always refused (cancel first). The new owner
///      may accept at any time (Ownable2Step has no delay), which ends the freeze of an uncancelled
///      transfer.
///      The handover state lives in an ERC-7201 namespaced slot, like OpenZeppelin's own owner and
///      pending owner, so the proxy's sequential storage layout does not move.
abstract contract HandoverOwnableUpgradeable is Ownable2StepUpgradeable {
    /// @notice How long after a transfer cancellation the owner levers stay frozen (direct redirects are always refused).
    uint256 public constant HANDOVER_CANCEL_DELAY = 7 days;

    /// @custom:storage-location erc7201:bytestrike.storage.HandoverOwnable
    struct HandoverOwnableStorage {
        uint256 handoverStartedAt;
        uint256 handoverCooldownUntil;
        /// @dev Appended: the pending owner whose transfer was taken back during the current cooldown
        address handoverCancelledTo;
        /// @dev Packed with handoverCancelledTo (0 extra slots): monotonic handover counter
        uint96 handoverNonce;
    }

    /// @dev handoverCancelledTo once transfers to two different addresses were taken back in one cooldown
    address internal constant HANDOVER_CANCELLED_MIXED = address(1);

    // keccak256(abi.encode(uint256(keccak256("bytestrike.storage.HandoverOwnable")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant HANDOVER_STORAGE_LOCATION =
        0x9cec5796e939ceb7725780b6d1a597f197da831c055fa5f8bf0f548d6e708900;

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

    function _getHandoverStorage() private pure returns (HandoverOwnableStorage storage $) {
        assembly {
            $.slot := HANDOVER_STORAGE_LOCATION
        }
    }

    /// @notice When the pending transfer started (0: none pending). A transfer started before this
    ///         version has no start recorded: its levers still freeze (they key on pendingOwner), but it
    ///         can be cancelled at once, so the key cutover scripts refuse it.
    function handoverStartedAt() public view returns (uint256) {
        return _getHandoverStorage().handoverStartedAt;
    }

    /// @notice Until when the owner levers stay frozen after a transfer was taken back
    function handoverCooldownUntil() public view returns (uint256) {
        return _getHandoverStorage().handoverCooldownUntil;
    }

    /// @notice The pending owner whose transfer was taken back during the current cooldown
    ///         (HANDOVER_CANCELLED_MIXED once transfers to different addresses were taken back). Its
    ///         acceptance of a later transfer ends the cooldown (unless set to HANDOVER_CANCELLED_MIXED).
    function handoverCancelledTo() public view returns (address) {
        return _getHandoverStorage().handoverCancelledTo;
    }

    /// @notice Monotonic handover counter incremented on each started ownership transfer.
    function handoverNonce() public view returns (uint96) {
        return _getHandoverStorage().handoverNonce;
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
        HandoverOwnableStorage storage $ = _getHandoverStorage();
        if (pending != address(0)) {
            if (newOwner == pending) return;
            if (newOwner != address(0) && newOwner != owner()) revert HandoverNotCancellable();
            if (block.timestamp >= $.handoverCooldownUntil) $.handoverCancelledTo = pending;
            else if ($.handoverCancelledTo != pending) $.handoverCancelledTo = HANDOVER_CANCELLED_MIXED;
            uint256 frozenUntil = block.timestamp + HANDOVER_CANCEL_DELAY;
            if (frozenUntil > $.handoverCooldownUntil) $.handoverCooldownUntil = frozenUntil;
            $.handoverStartedAt = 0;
            super.transferOwnership(address(0));
            emit HandoverCancelled(pending, $.handoverCooldownUntil);
            return;
        }
        if (newOwner == address(0) || newOwner == owner()) return;
        _requireHandoverReady();
        $.handoverStartedAt = block.timestamp;
        $.handoverNonce += 1;
        super.transferOwnership(newOwner);
        emit HandoverStarted(newOwner, block.timestamp);
    }

    /// @notice Accepts the pending transfer only if the handover nonce matches `expectedNonce`.
    function acceptOwnership(uint96 expectedNonce) public virtual {
        if (_getHandoverStorage().handoverNonce != expectedNonce) revert HandoverChanged();
        acceptOwnership();
    }

    /// @notice Accepts the pending transfer. When the new owner is the sole address whose transfer was
    ///         taken back during the current cooldown (`handoverCancelledTo == msg.sender`, i.e., not
    ///         `HANDOVER_CANCELLED_MIXED` after cancelling transfers to two different addresses), the
    ///         cooldown ends: it only keeps the outgoing owner, or an address it redirected to, from
    ///         acting after a cancel (or until `handoverCooldownUntil` once mixed cancellations occurred).
    function acceptOwnership() public virtual override {
        super.acceptOwnership();
        HandoverOwnableStorage storage $ = _getHandoverStorage();
        if ($.handoverCancelledTo == msg.sender) {
            delete $.handoverCooldownUntil;
            delete $.handoverCancelledTo;
        }
    }

    function _checkActiveOwner() internal view {
        _checkOwner();
        if (_handoverFrozen()) revert OwnershipHandoverPending();
    }

    function _handoverFrozen() internal view returns (bool) {
        return pendingOwner() != address(0) || block.timestamp < _getHandoverStorage().handoverCooldownUntil;
    }

    /// @dev Pre-handover readiness hook (e.g., disallowing owner-held side roles).
    function _requireHandoverReady() internal view virtual {}

    function _transferOwnership(address newOwner) internal virtual override {
        delete _getHandoverStorage().handoverStartedAt;
        super._transferOwnership(newOwner);
    }
}
