// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @title HandoverOwnable
/// @notice Ownable2Step whose owner levers freeze while an ownership transfer is pending.
/// @dev Between transferOwnership and acceptOwnership the outgoing owner still owns the contract.
///      Here every function marked onlyActiveOwner reverts in that window, so what the new owner
///      accepts is exactly what was configured when the transfer started. The outgoing owner cannot
///      reopen the levers by cancelling or redirecting the transfer: the pending owner can only be
///      replaced HANDOVER_CANCEL_DELAY after the transfer started (by then the new owner has had a
///      week to accept, and an acceptance script that sees the transfer gone stops).
abstract contract HandoverOwnable is Ownable2Step {
    /// @notice How long a started transfer stays fixed before the owner may cancel or redirect it
    uint256 public constant HANDOVER_CANCEL_DELAY = 7 days;

    /// @notice When the pending transfer started (0: none pending)
    uint256 public handoverStartedAt;

    error OwnershipHandoverPending();
    error HandoverNotCancellable();

    event HandoverStarted(address indexed pendingOwner, uint256 startedAt);

    /// @dev The owner, only while no ownership transfer is pending
    modifier onlyActiveOwner() {
        _checkActiveOwner();
        _;
    }

    /// @notice Starts (or, HANDOVER_CANCEL_DELAY after the start, cancels or redirects) a transfer.
    ///         Naming the current pending owner again leaves the transfer as it is.
    function transferOwnership(address newOwner) public virtual override onlyOwner {
        address pending = pendingOwner();
        if (pending != address(0)) {
            if (newOwner == pending) return;
            if (block.timestamp < handoverStartedAt + HANDOVER_CANCEL_DELAY) revert HandoverNotCancellable();
        }
        handoverStartedAt = newOwner == address(0) ? 0 : block.timestamp;
        super.transferOwnership(newOwner);
        if (newOwner != address(0)) emit HandoverStarted(newOwner, block.timestamp);
    }

    /// @dev The owner while no transfer is pending, else zero: the outgoing owner has no special rights
    function _activeOwner() internal view returns (address) {
        return pendingOwner() == address(0) ? owner() : address(0);
    }

    function _checkActiveOwner() internal view {
        _checkOwner();
        if (pendingOwner() != address(0)) revert OwnershipHandoverPending();
    }

    function _transferOwnership(address newOwner) internal virtual override {
        delete handoverStartedAt;
        super._transferOwnership(newOwner);
    }
}
