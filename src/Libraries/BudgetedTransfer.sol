// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Self-call every contract using BudgetedTransfer.sendWithin exposes (restricted to
///         msg.sender == address(this)). It moves `amount` to `to` the way the contract really pays
///         (BudgetedTransfer.sendCapped for a plain transfer; FeeRouter lets the fund pull) and ends
///         with BudgetedTransfer.settle, so a move that costs more than its budget, or a probe, is
///         undone.
interface IBudgetedSender {
    function budgetedSend(address token, address to, uint256 amount, uint256 maxLoss)
        external
        returns (uint256 loss);
}

/// @notice Sends tokens out of the calling contract within a budget on what the contract itself loses.
/// @dev A token can take a surcharge from the sender on top of the amount it delivers. The surcharge
///      shows only once the token moves, so a holder that may spend `budget` in total cannot know
///      beforehand how much of it to send. Every move runs in a self-call (IBudgetedSender.budgetedSend)
///      that reverts, undoing it, when the holder's balance fell by more than the budget left.
///
///      A move can fail outright too. sendWithin then sends less (possibly nothing) only when the
///      failure is shown to come from the holder lacking the tokens for the amount and its surcharge;
///      any other failure is bubbled. It is shown when:
///      1. the token reports it: OpenZeppelin's ERC20InsufficientBalance naming this holder with a
///         balance below what was needed, or the OpenZeppelin 4.x message "ERC20: transfer amount
///         exceeds balance" (USDC's too); or
///      2. a smaller move to the same recipient goes through (one unit; half the amount; the amount
///         that would fit at the one-unit surcharge; or, when not even one unit fits, nothing) and
///         the surcharge it cost proves the whole unaffordable: the
///         holder's balance is below the amount plus that surcharge. This assumes the surcharge does
///         not shrink as the amount grows (flat, proportional, or both).
///      A pause, a deny list, a per-transfer limit, a refusing recipient or any other failure that
///      does not depend on the holder's balance is therefore bubbled, whatever the balance and the
///      amount: when every probe fails nothing is shown, and when a probe goes through the balance
///      covers the whole at the measured surcharge.
///      What cannot be shown, and is bubbled: a shortage that the token reports with its own message
///      or by returning false when (a) not even one unit fits and a zero move costs nothing, is
///      refused or does not fit either, or (b) the surcharge grows with the amount and the balance
///      lies between the amount plus the surcharge measured on half of it and the amount plus its own
///      surcharge. A failure is never read as a shortage it might not be: these revert.
///
///      After a whole move that does not fit, one smaller part is sized so that, by the same
///      assumption, it fits: the budget less the whole's surcharge when the whole went through over
///      budget, or the largest probe (one unit, half the amount, the amount that would fit at the
///      one-unit surcharge) that went through, cut by its surcharge. A second part, no larger
///      than the first, is cut by the first part's surcharge and capped at the balance left. Either
///      part failing outright is bubbled (the probes showed it affordable) unless the token reports a
///      shortage, which ends the transfer with what was sent.
library BudgetedTransfer {
    /// @notice The move went through but made the holder lose `loss`, more than its budget; undone.
    error OverBudget(uint256 loss);
    /// @notice Result of a probe move (always undone): what it made the holder lose.
    error Probed(uint256 loss);
    /// @notice The recipient refused the move because it received nothing (a recipient-side fee took
    ///         all of it); nothing of that size or smaller can be delivered.
    error NothingDelivered();
    /// @notice budgetedSend was called by an account other than the contract itself.
    error NotSelf();
    /// @notice The token reported a failed transfer by returning false.
    error TransferReturnedFalse();

    /// @dev maxLoss marking a probe: the self-call always reverts with Probed.
    uint256 private constant PROBE = type(uint256).max;

    enum Outcome {
        Sent,
        OverBudget,
        Nothing,
        Failed
    }

    /// @notice Transfers up to `amount` of `token` to `to` so that this contract's balance of the token
    ///         falls by at most `budget`, surcharge included. Sends less, possibly nothing, when the
    ///         surcharge leaves no room or the holder is shown to lack the tokens; bubbles every other
    ///         failure (see the library notes).
    /// @return sent The amount passed to the token, in at most two moves.
    /// @return loss By how much this contract's balance fell: `sent` plus the surcharge, never above
    ///         `budget`.
    function sendWithin(IERC20 token, address to, uint256 amount, uint256 budget)
        internal
        returns (uint256 sent, uint256 loss)
    {
        if (budget == PROBE) budget = PROBE - 1;
        if (amount > budget) amount = budget;
        if (amount == 0) return (0, 0);
        (Outcome o, uint256 l, bytes memory reason) = _attempt(token, to, amount, budget);
        if (o == Outcome.Sent) return (amount, l);
        if (o == Outcome.Nothing) return (0, 0);
        uint256 first = _size(token, to, amount, budget, o == Outcome.Failed, l, reason);
        if (first == 0) return (0, 0);
        (o, loss, reason) = _attempt(token, to, first, budget);
        if (o == Outcome.Failed && !reportsShortage(reason)) _bubble(reason);
        if (o != Outcome.Sent) return (0, 0);
        sent = first;
        // The second part is no larger than the first and cut by its surcharge, so it fits what is
        // left of the budget and of the balance; the self-call checks it anyway.
        uint256 surcharge2 = loss > sent ? loss - sent : 0;
        uint256 room = budget - loss;
        uint256 held = token.balanceOf(address(this));
        if (room > held) room = held;
        room = room > surcharge2 ? room - surcharge2 : 0;
        uint256 second = amount - sent;
        if (second > room) second = room;
        if (second > sent) second = sent;
        if (second != 0) {
            uint256 secondLoss;
            (o, secondLoss, reason) = _attempt(token, to, second, budget - loss);
            if (o == Outcome.Failed && !reportsShortage(reason)) _bubble(reason);
            if (o == Outcome.Sent) {
                sent += second;
                loss += secondLoss;
            }
        }
    }

    /// @dev The whole `amount` did not go through: it cost `wholeLoss`, more than the budget, or it
    ///      failed (`failed`) with `reason`. A failure is bubbled unless the holder is shown to lack the
    ///      tokens (see the library notes). Returns the part to send next, sized so that it fits
    ///      (zero when none does): the budget less the whole's surcharge, or a probe that went through,
    ///      cut by its surcharge. Probes no larger than the part already found are skipped.
    function _size(
        IERC20 token,
        address to,
        uint256 amount,
        uint256 budget,
        bool failed,
        uint256 wholeLoss,
        bytes memory reason
    ) private returns (uint256 first) {
        uint256 balance = token.balanceOf(address(this));
        bool probed;
        uint256 surcharge; // the largest surcharge a probe cost
        if (!failed) {
            // wholeLoss > budget >= amount; a surcharge that does not shrink with the amount fits this
            uint256 s = wholeLoss - amount;
            if (budget > s) first = budget - s;
        }
        if (amount > 1) {
            (bool ok, uint256 l) = _probe(token, to, 1);
            if (ok) {
                probed = true;
                surcharge = l > 1 ? l - 1 : 0;
                if (first == 0 && budget > surcharge) first = 1;
                // Half the amount, then what would fit the budget and the balance if the surcharge
                // were the one-unit surcharge (exact for a flat one)
                uint256 cap = budget < balance ? budget : balance;
                uint256 guess = cap > surcharge ? cap - surcharge : 0;
                uint256 half = amount / 2;
                for (uint256 i = 0; i < 2; i++) {
                    uint256 y = i == 0 ? half : guess;
                    if (y <= first || y >= amount || (i == 1 && y == half)) continue;
                    (ok, l) = _probe(token, to, y);
                    if (!ok) continue;
                    uint256 s = l > y ? l - y : 0;
                    if (s > surcharge) surcharge = s;
                    if (budget > s) {
                        uint256 fit = budget - s;
                        fit = fit < y ? fit : y;
                        if (fit > first) first = fit;
                    }
                }
            }
        }
        if (!failed) return first;
        if (!probed) {
            (bool ok, uint256 l) = _probe(token, to, 0);
            if (ok) {
                probed = true;
                surcharge = l;
            }
        }
        if (!reportsShortage(reason) && !(probed && balance < amount + surcharge)) _bubble(reason);
    }

    /// @dev One move through the self-call. Sent commits it; every other outcome is undone.
    function _attempt(IERC20 token, address to, uint256 amount, uint256 maxLoss)
        private
        returns (Outcome, uint256, bytes memory)
    {
        try IBudgetedSender(address(this)).budgetedSend(address(token), to, amount, maxLoss) returns (uint256 l) {
            return (Outcome.Sent, l, "");
        } catch (bytes memory reason) {
            if (reason.length == 36 && bytes4(reason) == OverBudget.selector) {
                return (Outcome.OverBudget, _word(reason), reason);
            }
            if (reason.length == 4 && bytes4(reason) == NothingDelivered.selector) {
                return (Outcome.Nothing, 0, reason);
            }
            return (Outcome.Failed, 0, reason);
        }
    }

    /// @dev Moves `amount` in a self-call that is always undone; returns whether it went through and
    ///      what it cost the holder.
    function _probe(IERC20 token, address to, uint256 amount) private returns (bool ok, uint256 loss) {
        try IBudgetedSender(address(this)).budgetedSend(address(token), to, amount, PROBE) {}
        catch (bytes memory reason) {
            if (reason.length == 36 && bytes4(reason) == Probed.selector) return (true, _word(reason));
        }
    }

    /// @notice Body of IBudgetedSender.budgetedSend for a plain transfer: transfers `amount` and settles
    ///         (see settle). A failed transfer is bubbled as the token reported it (TransferReturnedFalse
    ///         for one that returned false); sendWithin classifies it.
    function sendCapped(address token, address to, uint256 amount, uint256 maxLoss)
        internal
        returns (uint256 loss)
    {
        if (msg.sender != address(this)) revert NotSelf();
        uint256 balanceBefore = IERC20(token).balanceOf(address(this));
        (bool success, bytes memory ret) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        if (!success) _bubble(ret);
        if (ret.length == 0 ? token.code.length == 0 : (ret.length < 32 || abi.decode(ret, (uint256)) != 1)) {
            revert TransferReturnedFalse();
        }
        return settle(token, balanceBefore, maxLoss);
    }

    /// @notice Ends a budgeted move that went through: returns by how much this contract's balance
    ///         fell since `balanceBefore`, reverting (which undoes the move) with Probed for a probe and
    ///         with OverBudget when the loss exceeds `maxLoss`.
    function settle(address token, uint256 balanceBefore, uint256 maxLoss) internal view returns (uint256 loss) {
        uint256 balanceAfter = IERC20(token).balanceOf(address(this));
        loss = balanceBefore > balanceAfter ? balanceBefore - balanceAfter : 0;
        if (maxLoss == PROBE) revert Probed(loss);
        if (loss > maxLoss) revert OverBudget(loss);
    }

    /// @notice Whether `reason` is the token reporting that this holder lacks the tokens: OpenZeppelin
    ///         5.x ERC20InsufficientBalance(sender, balance, needed) with this contract as the sender and
    ///         balance below needed, or the OpenZeppelin 4.x (and USDC) message.
    function reportsShortage(bytes memory reason) internal view returns (bool) {
        if (reason.length == 100 && bytes4(reason) == 0xe450d38c) {
            address sender;
            uint256 held;
            uint256 needed;
            assembly ("memory-safe") {
                sender := mload(add(reason, 36))
                held := mload(add(reason, 68))
                needed := mload(add(reason, 100))
            }
            return sender == address(this) && held < needed;
        }
        return keccak256(reason)
            == keccak256(abi.encodeWithSignature("Error(string)", "ERC20: transfer amount exceeds balance"));
    }

    function _word(bytes memory reason) private pure returns (uint256 w) {
        assembly ("memory-safe") {
            w := mload(add(reason, 36))
        }
    }

    function _bubble(bytes memory reason) private pure {
        assembly ("memory-safe") {
            revert(add(reason, 32), mload(reason))
        }
    }
}
