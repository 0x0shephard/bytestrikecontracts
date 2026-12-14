// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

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
///      that reverts, undoing it, when the holder's balance fell by more than the budget left. Probes
///      are such moves that always revert and report what they cost.
///
///      This assumes the surcharge does not shrink as the amount grows (flat, proportional, both,
///      rounded either way, capped), so the cost of a move, the amount plus its surcharge, grows
///      strictly with the amount.
///
///      A whole move can fail outright. sendWithin then sends less (possibly nothing) only when the
///      failure is shown to come from the holder lacking the tokens for the amount and its surcharge;
///      any other failure is bubbled. It is shown when:
///      1. the token reports it: OpenZeppelin's ERC20InsufficientBalance naming this holder with a
///         balance below what was needed, or the OpenZeppelin 4.x messages "ERC20: transfer amount
///         exceeds balance" (USDC's too) and "ERC20: burn amount exceeds balance"; or
///      2. a smaller move to the same recipient goes through and the surcharge it cost proves the
///         whole unaffordable: the holder's balance is below the amount plus that surcharge. The
///         probes search for the largest amount below the whole whose cost fits the balance, the one
///         with the largest surcharge any move that fits can show (the largest amount the balance
///         covers, then interpolation between the costs measured, at most MAX_PROBES probes), and
///         stop once one shows the shortage. When not even one unit moves, a zero move that goes
///         through shows a balance below the amount plus what it cost.
///      A pause, a deny list, a per-transfer limit, a refusing recipient or any other failure that
///      does not depend on the holder's balance is therefore bubbled, whatever the balance and the
///      amount: when every probe fails nothing is shown, and every probe that goes through costs no
///      more than the whole would at the measured surcharge, which the balance covers.
///      What cannot be shown, and is bubbled: a shortage that the token reports with its own message
///      or by returning false when (a) no smaller move goes through within the probes (not even one
///      unit, or only amounts between a minimum the token enforces and the balance, a range the
///      probes may miss) and a zero move costs nothing, is refused or does not fit either; or (b) the
///      surcharge jumps exactly between the largest amount the balance covers and the whole, by more
///      than the gap between them, and the balance lies below the whole plus its surcharge but not
///      below the whole plus the surcharge of that largest amount. In (b) no move can tell the
///      shortage from a per-transfer limit at that largest amount, which must revert.
///
///      The part sent instead of the whole is the largest amount any move measured to fit the budget
///      and the balance, its cost interpolated between the costs measured (a move of `y` costing
///      `y + s` that went through shows every amount up to `min(y, budget - s)` to fit). A second
///      part, no larger than the first and cut by its surcharge, sends what the budget and the
///      balance have left. Once the whole is classified nothing else reverts the transfer: a first
///      part that fails (below a minimum the token enforces, say) sends nothing, and a second part
///      that fails, for any reason (a per-block limit, say), is dropped and the first is kept.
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
    /// @notice Most probes one budgeted transfer runs to classify and size a whole that did not go
    ///         through (the zero probe aside).
    uint256 internal constant MAX_PROBES = 10;

    enum Outcome {
        Sent,
        OverBudget,
        Nothing,
        Failed
    }

    /// @dev What the moves measured. Move i of `y[i]` went through (`ok[i]`) costing `cost[i]`, or
    ///      failed. `shown`: a move that went through proved the whole unaffordable.
    struct Moves {
        uint256 amount;
        uint256 balance;
        uint256 n;
        uint256 probes;
        bool shown;
        uint256[MAX_PROBES + 1] y;
        uint256[MAX_PROBES + 1] cost;
        bool[MAX_PROBES + 1] ok;
    }

    /// @notice Transfers up to `amount` of `token` to `to` so that this contract's balance of the token
    ///         falls by at most `budget`, surcharge included. Sends less, possibly nothing, when the
    ///         surcharge leaves no room or the holder is shown to lack the tokens; bubbles every other
    ///         failure of the whole (see the library notes).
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
        // The whole went through over budget or was shown unaffordable, so it is not paused, blocked
        // or over a per-transfer limit: a smaller part that still fails (an amount below a minimum
        // the token enforces, say) leaves nothing to send.
        (o, loss,) = _attempt(token, to, first, budget);
        if (o != Outcome.Sent) return (0, 0);
        sent = first;
        // The second part is no larger than the first and cut by its surcharge, so it fits what is
        // left of the budget and of the balance; the self-call checks it anyway.
        uint256 surcharge = loss > sent ? loss - sent : 0;
        uint256 room = budget - loss;
        uint256 held = token.balanceOf(address(this));
        if (room > held) room = held;
        room = room > surcharge ? room - surcharge : 0;
        uint256 second = amount - sent;
        if (second > room) second = room;
        if (second > sent) second = sent;
        if (second != 0) {
            uint256 secondLoss;
            (o, secondLoss,) = _attempt(token, to, second, budget - loss);
            // Any other outcome (a per-block limit, a shortage, anything) drops the second part only:
            // the first is sent and stays sent.
            if (o == Outcome.Sent) {
                sent += second;
                loss += secondLoss;
            }
        }
    }

    /// @dev The whole `amount` did not go through: it cost `wholeLoss`, more than the budget, or it
    ///      failed (`failed`) with `reason`. A failure is bubbled unless the holder is shown to lack the
    ///      tokens (see the library notes). Returns the part to send next, the largest amount measured
    ///      to fit the budget and the balance (zero when none does).
    function _size(
        IERC20 token,
        address to,
        uint256 amount,
        uint256 budget,
        bool failed,
        uint256 wholeLoss,
        bytes memory reason
    ) private returns (uint256 first) {
        Moves memory m;
        m.amount = amount;
        m.balance = token.balanceOf(address(this));
        if (!failed) {
            _record(m, amount, true, wholeLoss);
        } else if (!reportsShortage(reason)) {
            // Show the shortage: search up to what the balance covers
            _search(m, token, to, m.balance, true);
            if (!m.shown && !_anyOk(m)) {
                (bool ok, uint256 l) = _probe(token, to, 0);
                if (ok && m.balance < amount + l) m.shown = true;
            }
            if (!m.shown) _bubble(reason);
        }
        // Size the part: search up to what the budget and the balance cover
        _search(m, token, to, budget < m.balance ? budget : m.balance, false);
        for (uint256 i = 0; i < m.n; i++) {
            if (!m.ok[i]) continue;
            uint256 s = m.cost[i] > m.y[i] ? m.cost[i] - m.y[i] : 0;
            if (budget <= s) continue;
            uint256 fit = budget - s;
            if (fit > m.y[i]) fit = m.y[i];
            if (fit > first) first = fit;
        }
    }

    /// @dev Probes for the largest amount below the whole whose cost fits `target`, until it is found,
    ///      MAX_PROBES ran, or (`showing`) a probe showed the shortage.
    function _search(Moves memory m, IERC20 token, address to, uint256 target, bool showing) private {
        uint256 fails; // probes of this search that failed since one first went through
        bool found = _anyOk(m);
        while (m.probes < MAX_PROBES && !(showing && m.shown)) {
            uint256 c = _next(m, target, fails);
            if (c == 0) return;
            (bool ok, uint256 l) = _probe(token, to, c);
            m.probes++;
            _record(m, c, ok, l);
            if (!ok) fails++;
            else if (!found) (found, fails) = (true, 0);
        }
    }

    /// @dev The next amount to probe for the largest amount whose cost fits `target`, or zero when it
    ///      is found. `lo`: the largest amount measured to fit; `hi`: the smallest amount above it that
    ///      failed or cost more (a failed one unit does not bound the search: a token may enforce a
    ///      minimum). Between them the cost is interpolated (secant through the nearest costs measured,
    ///      or scaled from one), clamped below `hi`; once two probes failed after one went through, no further than halfway.
    function _next(Moves memory m, uint256 target, uint256 fails) private pure returns (uint256 c) {
        uint256 hi = target < m.amount ? target + 1 : m.amount;
        uint256 lo;
        uint256 costLo;
        for (uint256 i = 0; i < m.n; i++) {
            if (m.ok[i] && m.cost[i] <= target && m.y[i] > lo) (lo, costLo) = (m.y[i], m.cost[i]);
        }
        // The cost grows strictly with the amount: nothing above lo fits
        if (lo != 0 && costLo == target) return 0;
        uint256 up; // smallest amount above lo that went through costing more than the target
        uint256 costUp;
        uint256 below; // largest amount below lo that went through
        uint256 costBelow;
        bool oneTried;
        for (uint256 i = 0; i < m.n; i++) {
            uint256 y = m.y[i];
            if (y == 1) oneTried = true;
            if (y > lo) {
                if (!m.ok[i]) {
                    if (y > 1 && y < hi) hi = y;
                } else {
                    if (y < hi) hi = y;
                    if (up == 0 || y < up) (up, costUp) = (y, m.cost[i]);
                }
            } else if (m.ok[i] && y < lo && y > below) {
                (below, costBelow) = (y, m.cost[i]);
            }
        }
        if (lo + 1 >= hi) return 0;
        if (lo != 0) {
            if (up != 0 && costUp > costLo) c = lo + Math.mulDiv(target - costLo, up - lo, costUp - costLo);
            else if (below != 0 && costLo > costBelow) c = lo + Math.mulDiv(target - costLo, lo - below, costLo - costBelow);
            else if (costLo != 0) c = Math.mulDiv(lo, target, costLo);
            else c = hi - 1;
        } else if (up != 0) {
            c = Math.mulDiv(up, target, costUp);
        } else if (m.probes == 0) {
            c = hi - 1; // the largest candidate first: the most surcharge a fitting move can show
        } else if (fails == 1 || oneTried) {
            c = hi / 2;
        } else {
            c = 1;
        }
        // Overshot: one unit below the failure (a rounding), then at most halfway (a bisection)
        if (fails > 1 && c > lo + (hi - lo) / 2) c = lo + (hi - lo) / 2;
        if (c <= lo) c = lo + 1;
        if (c >= hi) c = hi - 1;
        if (c == 1 && lo == 0 && oneTried) return 0;
    }

    /// @dev Records a move: `ok` with its cost, or failed. A move below the whole that went through
    ///      with a surcharge putting the whole above the balance shows the shortage.
    function _record(Moves memory m, uint256 y, bool ok, uint256 cost) private pure {
        uint256 i = m.n++;
        m.y[i] = y;
        m.ok[i] = ok;
        m.cost[i] = cost;
        if (ok && y < m.amount && m.balance < m.amount + (cost > y ? cost - y : 0)) m.shown = true;
    }

    function _anyOk(Moves memory m) private pure returns (bool) {
        for (uint256 i = 0; i < m.n; i++) {
            if (m.ok[i]) return true;
        }
        return false;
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
    ///         balance below needed, or the OpenZeppelin 4.x transfer (and USDC) or burn message (a
    ///         burn-on-transfer token burning from the sender). Recognising a message only spares the
    ///         probes; a shortage reported otherwise is shown by them (see the library notes).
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
        bytes32 h = keccak256(reason);
        return h == keccak256(abi.encodeWithSignature("Error(string)", "ERC20: transfer amount exceeds balance"))
            || h == keccak256(abi.encodeWithSignature("Error(string)", "ERC20: burn amount exceeds balance"));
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
