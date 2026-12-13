// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Self-call every contract using BudgetedTransfer.sendWithin exposes (restricted to
///         msg.sender == address(this)) and implements with BudgetedTransfer.sendCapped, so a transfer
///         that costs more than its budget can be undone and retried smaller.
interface IBudgetedSender {
    function budgetedSend(address token, address to, uint256 amount, uint256 maxLoss)
        external
        returns (uint256 loss);
}

/// @notice Sends tokens out of the calling contract within a budget on what the contract itself loses.
/// @dev A token can take a surcharge from the sender on top of the amount it delivers. The surcharge
///      shows only once the token moves, so a holder that may spend `budget` in total cannot know
///      beforehand how much of it to send. Every transfer therefore runs in a self-call
///      (IBudgetedSender.budgetedSend) that reverts, undoing the transfer, when the holder's balance
///      fell by more than the budget left. The whole amount is tried first; if it does not fit, half
///      of it (rounded down) goes first, which shows the surcharge, and the rest is cut by it. When
///      even the first part does not fit, nothing is sent: sendWithin itself never reverts because
///      of a surcharge, and the caller keeps what was not sent booked.
library BudgetedTransfer {
    /// @notice A transfer would make the holder lose more than its budget.
    error OverBudget();
    /// @notice budgetedSend was called by an account other than the contract itself.
    error NotSelf();

    /// @notice Transfers up to `amount` of `token` to `to` so that this contract's balance of the token
    ///         falls by at most `budget`, surcharge included. Sends less, possibly nothing, when the
    ///         surcharge leaves no room; reverts only for a failure of the token unrelated to the budget.
    /// @return sent The amount passed to the token, in at most three attempts and two transfers:
    ///         `amount` (capped at `budget`) for a token without a sender surcharge, less for one with it.
    /// @return loss By how much this contract's balance fell: `sent` plus the surcharge, never above
    ///         `budget`.
    function sendWithin(IERC20 token, address to, uint256 amount, uint256 budget)
        internal
        returns (uint256 sent, uint256 loss)
    {
        if (amount > budget) amount = budget;
        if (amount == 0) return (0, 0);
        bool ok;
        (ok, loss) = trySend(token, to, amount, budget);
        if (ok) return (amount, loss);
        // Half rounded down goes first: a surcharge no larger than the part sent costs at most twice
        // the part, which never exceeds the budget.
        sent = amount / 2;
        if (sent == 0) return (0, 0);
        (ok, loss) = trySend(token, to, sent, budget);
        if (!ok) return (0, 0);
        // The second part is cut by the first part's surcharge, so a surcharge that does not grow
        // when the amount shrinks fits what is left of the budget; the self-call checks it anyway.
        uint256 surcharge = loss > sent ? loss - sent : 0;
        uint256 room = budget - loss;
        room = room > surcharge ? room - surcharge : 0;
        uint256 second = amount - sent;
        if (second > room) second = room;
        if (second != 0) {
            uint256 secondLoss;
            (ok, secondLoss) = trySend(token, to, second, budget - loss);
            if (ok) {
                sent += second;
                loss += secondLoss;
            }
        }
    }

    /// @dev Runs one transfer through the self-call. Returns false when it would exceed `maxLoss`
    ///      (OverBudget: it lost too much, or failed for want of tokens) and bubbles any other failure,
    ///      so a zero half (an amount of 1) never turns a paused or blocked token into "nothing sent".
    function trySend(IERC20 token, address to, uint256 amount, uint256 maxLoss)
        private
        returns (bool ok, uint256 loss)
    {
        try IBudgetedSender(address(this)).budgetedSend(address(token), to, amount, maxLoss) returns (uint256 l) {
            return (true, l);
        } catch (bytes memory reason) {
            if (reason.length == 4 && bytes4(reason) == OverBudget.selector) return (false, 0);
            assembly ("memory-safe") {
                revert(add(reason, 32), mload(reason))
            }
        }
    }

    /// @notice Body of IBudgetedSender.budgetedSend: transfers `amount` and reverts with OverBudget
    ///         when this contract's balance fell by more than `maxLoss`, or when the transfer fails for
    ///         want of tokens: the balance is below twice the amount (a surcharge no larger than the
    ///         amount can then exhaust it) and a transfer of nothing to the same recipient goes
    ///         through, so the failure depends on the amount. Any other failure (a paused token, a
    ///         blocked sender or recipient, a refused recipient) fails the zero transfer too and is
    ///         bubbled, whatever the amount, so the caller never reads it as "nothing fits".
    ///         Returns the loss.
    function sendCapped(address token, address to, uint256 amount, uint256 maxLoss)
        internal
        returns (uint256 loss)
    {
        if (msg.sender != address(this)) revert NotSelf();
        uint256 balanceBefore = IERC20(token).balanceOf(address(this));
        (bool success, bytes memory ret) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        if (!success || (ret.length == 0 ? token.code.length == 0 : !abi.decode(ret, (bool)))) {
            // The frame reverts either way, so the probe transfer leaves nothing behind
            if (balanceBefore / 2 < amount && _transferSucceeds(token, to, 0)) revert OverBudget();
            if (!success) {
                assembly ("memory-safe") {
                    revert(add(ret, 32), mload(ret))
                }
            }
            revert("BT: transfer failed");
        }
        uint256 balanceAfter = IERC20(token).balanceOf(address(this));
        loss = balanceBefore > balanceAfter ? balanceBefore - balanceAfter : 0;
        if (loss > maxLoss) revert OverBudget();
    }

    /// @dev Whether `token.transfer(to, amount)` goes through (a call that returns false or nothing
    ///      from an address without code counts as failed). Callers undo it by reverting.
    function _transferSucceeds(address token, address to, uint256 amount) private returns (bool) {
        (bool success, bytes memory ret) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        if (!success) return false;
        return ret.length == 0 ? token.code.length != 0 : (ret.length >= 32 && abi.decode(ret, (bool)));
    }
}
