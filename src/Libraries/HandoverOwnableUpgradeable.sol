// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";

/// @title HandoverOwnableUpgradeable
/// @notice HandoverOwnable for UUPS proxies (ClearingHouse, vAMM): every owner lever, upgrades included,
///         freezes while an ownership transfer is pending.
/// @dev Same rules as HandoverOwnable: between transferOwnership and acceptOwnership every function
///      gated by onlyActiveOwner (and _authorizeUpgrade) reverts, so what the new owner accepts is what
///      was configured, and running, when the transfer started. A mistyped transfer can be taken back at
///      once (to zero or the current owner), but the levers then stay frozen for HANDOVER_CANCEL_DELAY
///      from the cancellation, whoever owns the proxy by then, unless the address that accepts is the
///      one whose transfer was taken back (then the cooldown ends); redirecting a pending transfer to
///      another address is refused for HANDOVER_CANCEL_DELAY after its start. The new owner may accept at
///      any time (Ownable2Step has no delay), which ends the freeze of an uncancelled transfer, and can
///      bind its acceptance to the transfer it reviewed (acceptOwnership(startedAt)).
///      A transfer cannot start while the owner also holds a role the contract grants outside the owner
///      levers (_requireHandoverReady), so the outgoing owner keeps no lever through it.
///      The handover state lives in an ERC-7201 namespaced slot, like OpenZeppelin's own owner and
///      pending owner, so the proxy's sequential storage layout does not move.
abstract contract HandoverOwnableUpgradeable is Ownable2StepUpgradeable {
    /// @notice How long the owner levers stay frozen after a transfer is taken back, counted from the
    ///         cancellation (and how long after its start a pending transfer cannot be redirected)
    uint256 public constant HANDOVER_CANCEL_DELAY = 7 days;

    /// @custom:storage-location erc7201:bytestrike.storage.HandoverOwnable
    struct HandoverOwnableStorage {
        uint256 handoverStartedAt;
        uint256 handoverCooldownUntil;
        /// @dev Appended: the pending owner whose transfer was taken back during the current cooldown
        address handoverCancelledTo;
    }

    /// @dev handoverCancelledTo once transfers to two different addresses were taken back in one cooldown
    address internal constant HANDOVER_CANCELLED_MIXED = address(1);

    // keccak256(abi.encode(uint256(keccak256("bytestrike.storage.HandoverOwnable")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant HANDOVER_STORAGE_LOCATION =
        0x9cec5796e939ceb7725780b6d1a597f197da831c055fa5f8bf0f548d6e708900;

    error OwnershipHandoverPending();
    error HandoverNotCancellable();
    /// @dev acceptOwnership(startedAt) named a transfer other than the pending one
    error HandoverMismatch();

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
    ///         acceptance of a later transfer ends the cooldown.
    function handoverCancelledTo() public view returns (address) {
        return _getHandoverStorage().handoverCancelledTo;
    }

    /// @notice Starts a transfer. While one is pending: naming the same pending owner again leaves it as
    ///         it is; naming zero or the current owner takes it back (the levers stay frozen for
    ///         HANDOVER_CANCEL_DELAY from now); naming another address is refused until
    ///         HANDOVER_CANCEL_DELAY after its start.
    function transferOwnership(address newOwner) public virtual override onlyOwner {
        address pending = pendingOwner();
        HandoverOwnableStorage storage $ = _getHandoverStorage();
        if (pending != address(0)) {
            if (newOwner == pending) return;
            if (newOwner == address(0) || newOwner == owner()) {
                uint256 frozenUntil = block.timestamp + HANDOVER_CANCEL_DELAY;
                if (block.timestamp >= $.handoverCooldownUntil) $.handoverCancelledTo = pending;
                else if ($.handoverCancelledTo != pending) $.handoverCancelledTo = HANDOVER_CANCELLED_MIXED;
                if (frozenUntil > $.handoverCooldownUntil) $.handoverCooldownUntil = frozenUntil;
                $.handoverStartedAt = 0;
                super.transferOwnership(address(0));
                emit HandoverCancelled(pending, $.handoverCooldownUntil);
                return;
            }
            if (block.timestamp < $.handoverStartedAt + HANDOVER_CANCEL_DELAY) revert HandoverNotCancellable();
        }
        if (newOwner == address(0) || newOwner == owner()) return;
        _requireHandoverReady();
        $.handoverStartedAt = block.timestamp;
        super.transferOwnership(newOwner);
        emit HandoverStarted(newOwner, block.timestamp);
    }

    /// @notice Accepts the pending transfer. When the new owner is the address whose transfer was taken
    ///         back during the current cooldown, the cooldown ends: it only keeps the outgoing owner, or
    ///         an address it redirected to, from acting after a cancel.
    function acceptOwnership() public virtual override {
        super.acceptOwnership();
        _endCooldownFor(msg.sender);
    }

    /// @notice Accepts the pending transfer only if it is the one that started at `startedAt`
    ///         (handoverStartedAt), so an acceptance prepared for one transfer reverts once that transfer
    ///         was taken back, even if another one to the same address was started since
    function acceptOwnership(uint256 startedAt) external virtual {
        if (startedAt != _getHandoverStorage().handoverStartedAt) revert HandoverMismatch();
        acceptOwnership();
    }

    function _endCooldownFor(address newOwner) private {
        HandoverOwnableStorage storage $ = _getHandoverStorage();
        if ($.handoverCancelledTo == newOwner) {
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

    /// @dev Contracts that grant a role outside the owner levers refuse to start a transfer while the
    ///      owner holds it
    function _requireHandoverReady() internal view virtual {}

    function _transferOwnership(address newOwner) internal virtual override {
        delete _getHandoverStorage().handoverStartedAt;
        super._transferOwnership(newOwner);
    }
}
