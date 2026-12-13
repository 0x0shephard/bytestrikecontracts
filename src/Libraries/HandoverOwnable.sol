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
///      reopen the levers: they stay frozen until HANDOVER_CANCEL_DELAY after the cancelled transfer
///      started, whoever owns the contract by then. The outgoing owner therefore cannot use a cancel,
///      or a cancel and a new transfer to an address it controls, to change anything in the window.
///      Redirecting a pending transfer straight to another address is refused for the same delay.
///      Contracts with a price or publishing role keep it outside these levers, so a handover never
///      stops prices.
abstract contract HandoverOwnable is Ownable2Step {
    /// @notice How long a started transfer keeps the owner levers frozen (and cannot be redirected)
    uint256 public constant HANDOVER_CANCEL_DELAY = 7 days;

    /// @notice When the pending transfer started (0: none pending)
    uint256 public handoverStartedAt;
    /// @notice Until when the owner levers stay frozen after a transfer was taken back
    uint256 public handoverCooldownUntil;

    error OwnershipHandoverPending();
    error HandoverNotCancellable();

    event HandoverStarted(address indexed pendingOwner, uint256 startedAt);
    event HandoverCancelled(address indexed pendingOwner, uint256 leversFrozenUntil);

    /// @dev The owner, only while no ownership transfer is pending or cooling down
    modifier onlyActiveOwner() {
        _checkActiveOwner();
        _;
    }

    /// @notice Starts a transfer. While one is pending: naming the same pending owner again leaves it as
    ///         it is; naming zero or the current owner takes it back (the levers stay frozen until
    ///         HANDOVER_CANCEL_DELAY after its start); naming another address is refused until then.
    function transferOwnership(address newOwner) public virtual override onlyOwner {
        address pending = pendingOwner();
        if (pending != address(0)) {
            if (newOwner == pending) return;
            uint256 frozenUntil = handoverStartedAt + HANDOVER_CANCEL_DELAY;
            if (newOwner == address(0) || newOwner == owner()) {
                if (frozenUntil > handoverCooldownUntil) handoverCooldownUntil = frozenUntil;
                handoverStartedAt = 0;
                super.transferOwnership(address(0));
                emit HandoverCancelled(pending, handoverCooldownUntil);
                return;
            }
            if (block.timestamp < frozenUntil) revert HandoverNotCancellable();
        }
        if (newOwner == address(0) || newOwner == owner()) return;
        _requirePublishingSurvivesHandover();
        handoverStartedAt = block.timestamp;
        super.transferOwnership(newOwner);
        emit HandoverStarted(newOwner, block.timestamp);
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

    /// @dev Contracts whose owner may publish prices require a publisher outside the owner levers
    ///      before a transfer starts, so prices keep flowing while the levers are frozen
    function _requirePublishingSurvivesHandover() internal view virtual {}

    function _transferOwnership(address newOwner) internal virtual override {
        delete handoverStartedAt;
        super._transferOwnership(newOwner);
    }
}
