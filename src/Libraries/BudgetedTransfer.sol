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
///      rounded either way, stepped, capped), so the cost of a move, the amount plus its surcharge,
///      grows strictly with the amount.
///
///      The whole amount is tried first. When it goes through but costs more than the budget, a
///      smaller part is sent. When it fails outright, the failure is classified by probes, moves of
///      smaller amounts to the same recipient. A move of `y` that goes through at a surcharge `s` shows
///      that the whole costs at least the whole plus `s`. When that is more than the holder may spend
///      (the smaller of the budget and its balance), the whole could not be sent within them whatever
///      made it fail, and the parts that fit are sent instead. The probes search for the largest
///      amount below the whole whose cost the balance covers, the one carrying the largest surcharge a
///      move that goes through can show (the whole less one unit or the balance, then half of what
///      failed, then interpolation between the costs measured, bisecting once two probes fail after
///      one went through; at most MAX_PROBES), and stop once one shows it. While nothing has moved,
///      the widest gap between two failed amounts whose reasons differ in kind (a minimum transfer
///      below, a shortage above) is bisected first. When no smaller amount moves, a zero move that
///      goes through shows it the same way.
///      A message is only a hint. OpenZeppelin 5's ERC20InsufficientBalance naming this holder with a
///      balance below what was needed counts once any smaller move goes through: the error is about
///      this holder, and a pause or deny list would have failed that move too. No other message counts
///      (OpenZeppelin 4.x's "ERC20: transfer amount exceeds balance" names no account, and a token can
///      raise it about another one).
///
///      When the whole is not shown not to fit but some smaller move goes through (a move the
///      recipient refuses for delivering nothing included), the whole must still go out: the parts are
///      sent, and unless they deliver the whole amount the original failure is bubbled. A per-transfer
///      limit therefore reverts whenever it refuses an amount the holder could send within its budget
///      and balance, unless the whole goes out in two parts below the limit.
///      When no move of any size goes through (not even a zero move), nothing is sent only for a
///      failure consistent with a holder that cannot send anything the token takes. Either some
///      smaller move failed for another kind of reason than the whole (the token refuses small
///      amounts: a minimum transfer), the whole having failed with a reason rather than by returning
///      false (which says nothing of why); or the whole failed with OpenZeppelin 5's error naming this
///      holder short. And, sent to another recipient (PROBE_SINK), the smallest amount that failed
///      with each kind of reason (the whole included) fails too, so it is not the recipient that is
///      refused. Every other failure is bubbled: a pause, a deny list or a limit checked before
///      anything else fails every move for the same reason, and a refused recipient lets a move to
///      another one through.
///
///      What no move can tell apart, and how it resolves:
///      - A surcharge that jumps right above the largest amount the holder may spend, by at least the
///        gap to the whole, with every smaller move costing no more than the whole could: no move
///        tells it from a per-transfer limit at that amount. The whole must then go out in parts or
///        revert. It cannot arise when the whole is all the holder may spend (a draining transfer)
///        and any smaller move costs a surcharge; with a surcharge of zero on every smaller amount the
///        parts deliver the whole when it is at most twice the largest amount that moves.
///      - Nothing moves. A token that reports its shortage by returning false, or every failure the
///        same way, and enforces a minimum transfer is bubbled although the holder cannot send
///        anything. A token that checks its pause, or a deny list on the holder, only after the
///        balance sends nothing during the pause when the whole does not fit, instead of reverting.
///
///      The part sent instead of the whole is the largest amount any move measured to fit the budget
///      and the balance, its cost interpolated between the costs measured (a move of `y` costing
///      `y + s` that went through shows every amount up to `min(y, budget - s)` to fit). Once the whole
///      is shown not to fit, a per-transfer limit below that part can make the part smaller (no move
///      tells the limit from a surcharge jump there). A second part, no larger than the first and cut
///      by its surcharge, sends what the budget and the balance have left. Once the whole is shown not
///      to fit nothing else reverts the transfer: a first part that fails (below a minimum the token
///      enforces, say) sends nothing, and a second part that fails, for any reason (a per-block
///      limit, say), is dropped and the first is kept.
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
    ///         through (the zero and the self probes aside).
    uint256 internal constant MAX_PROBES = 10;
    /// @notice Recipient of the probe that checks whether only the real recipient is refused: an
    ///         address nobody holds a key for. budgetedSend sends to it with a plain transfer.
    address internal constant PROBE_SINK = address(uint160(uint256(keccak256("BudgetedTransfer.probe-sink"))));

    enum Outcome {
        Sent,
        OverBudget,
        Nothing,
        Failed
    }

    /// @dev What the moves measured. Move i of `y[i]` went through (`ok[i]`) costing `cost[i]`, or
    ///      failed with a reason of kind `kinds[i]` (see _kind). `target`: what the
    ///      holder may spend, the smaller of the budget and the balance. `shown`: a move proved the
    ///      whole not to fit the target. `named`: the whole failed with OpenZeppelin 5's error naming
    ///      this holder short. `movedNothing`: a probe went through the token but the recipient refused
    ///      it for delivering nothing. `kind`: the kind of the whole's failure.
    struct Moves {
        uint256 amount;
        uint256 balance;
        uint256 target;
        uint256 n;
        uint256 probes;
        bool shown;
        bool named;
        bool otherKind;
        bool movedNothing;
        bytes32 kind;
        uint256[MAX_PROBES + 1] y;
        uint256[MAX_PROBES + 1] cost;
        bool[MAX_PROBES + 1] ok;
        bytes32[MAX_PROBES + 1] kinds;
    }

    /// @notice Transfers up to `amount` of `token` to `to` so that this contract's balance of the token
    ///         falls by at most `budget`, surcharge included. Sends less, possibly nothing, when the
    ///         whole is shown not to fit the budget and the balance, or when nothing of any size moves
    ///         for a reason consistent with a holder that cannot send anything; bubbles every other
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
        (uint256 first, bool whole) =
            _size(token, to, amount, budget, o == Outcome.Failed, l, reason);
        // `whole`: nothing showed the whole not to fit, so the parts must deliver all of it
        if (first == 0) {
            if (whole) _bubble(reason);
            return (0, 0);
        }
        // A first part that fails (an amount below a minimum the token enforces, say) leaves nothing
        // to send once the whole is shown not to fit.
        (o, loss,) = _attempt(token, to, first, budget);
        if (o != Outcome.Sent) {
            if (whole) _bubble(reason);
            return (0, 0);
        }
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
        if (whole && sent != amount) _bubble(reason);
    }

    /// @dev The whole `amount` did not go through: it cost `wholeLoss`, more than the budget, or it
    ///      failed (`failed`) with `reason`. Returns the part to send next, the largest amount measured
    ///      to fit the budget and the balance (zero when none does), and whether the parts must deliver
    ///      the whole (no move showed the whole not to fit). Bubbles a failure no move explains.
    function _size(
        IERC20 token,
        address to,
        uint256 amount,
        uint256 budget,
        bool failed,
        uint256 wholeLoss,
        bytes memory reason
    ) private returns (uint256 first, bool whole) {
        Moves memory m;
        m.amount = amount;
        m.balance = token.balanceOf(address(this));
        m.target = budget < m.balance ? budget : m.balance;
        if (!failed) {
            _record(m, amount, true, wholeLoss, 0);
        } else {
            m.named = _namesThisHolder(reason);
            m.kind = _kind(reason);
            // Show that the whole does not fit: search up to what the balance covers
            _search(m, token, to, m.balance, true);
            bool moved = _anyOk(m) || m.movedNothing;
            if (!m.shown && !moved) {
                (bool ok, uint256 l, bytes32 k) = _probe(token, to, 0);
                if (ok) {
                    moved = true;
                    if (m.named || amount + l > m.target) m.shown = true;
                }
            }
            if (!m.shown) {
                if (!moved) {
                    // Nothing of any size moves: nothing is sent for a failure consistent with a
                    // holder that cannot send anything (see the library notes), else it is bubbled.
                    if ((m.otherKind && !_returnedFalse(m.kind)) || m.named) {
                        // For each kind of failure, the smallest amount that failed so (the whole
                        // included), sent to another recipient: one goes through when only the
                        // recipient is refused
                        bool elsewhere;
                        if (_smallestOfKind(m, amount, m.kind)) (elsewhere,,) = _probe(token, PROBE_SINK, amount);
                        for (uint256 i = 0; i < m.n && !elsewhere; i++) {
                            if (!m.ok[i] && _smallestOfKind(m, m.y[i], m.kinds[i])) {
                                (elsewhere,,) = _probe(token, PROBE_SINK, m.y[i]);
                            }
                        }
                        if (!elsewhere) return (0, false);
                    }
                    _bubble(reason);
                }
                whole = true;
            }
        }
        // Size the part: search up to what the budget and the balance cover
        _search(m, token, to, m.target, false);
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
    ///      MAX_PROBES ran, or (`showing`) a probe showed the whole not to fit.
    function _search(Moves memory m, IERC20 token, address to, uint256 target, bool showing) private {
        uint256 fails; // probes of this search that failed since one first went through
        bool found = _anyOk(m);
        while (m.probes < MAX_PROBES && !(showing && m.shown)) {
            uint256 c = _next(m, target, fails);
            if (c == 0) return;
            (bool ok, uint256 l, bytes32 k) = _probe(token, to, c);
            m.probes++;
            // A move the recipient refused for delivering nothing went through the token
            if (!ok && k == bytes32(NothingDelivered.selector)) m.movedNothing = true;
            if (!ok && k != m.kind && k != bytes32(NothingDelivered.selector)) m.otherKind = true;
            _record(m, c, ok, l, k);
            if (!ok) fails++;
            else if (!found) (found, fails) = (true, 0);
        }
    }

    /// @dev The next amount to probe for the largest amount whose cost fits `target`, or zero when it
    ///      is found. `lo`: the largest amount measured to fit; `hi`: the smallest amount above it that
    ///      failed or cost more (a failed one unit does not bound the search: a token may enforce a
    ///      minimum). While nothing has moved, the widest gap between two failed amounts whose failures
    ///      differ in kind (a minimum transfer below, a shortage above; a deny list) is bisected first,
    ///      since moves may hide there; then the search goes on below every failure. Between the bounds
    ///      the cost is
    ///      interpolated (secant through the nearest costs measured, or scaled from one), clamped
    ///      below `hi`; once two probes failed after one went through, no further than halfway.
    function _next(Moves memory m, uint256 target, uint256 fails) private pure returns (uint256 c) {
        uint256 hi = target < m.amount ? target + 1 : m.amount;
        // Before anything moved: the widest gap between two failures of different kinds (the whole
        // above them all), which a minimum transfer or a deny list may hide moves in, bisected first
        if (m.probes != 0 && !_anyOk(m)) {
            (uint256 a, uint256 b) = _widestMixedGap(m, hi);
            if (b > a + 1) return a + (b - a) / 2;
        }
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

    /// @dev The widest gap (a, b) below `top` between failed amounts adjacent in size whose failures
    ///      are of different kinds, `top` counting as a failure of the whole's kind.
    function _widestMixedGap(Moves memory m, uint256 top) private pure returns (uint256 a, uint256 b) {
        for (uint256 i = 0; i < m.n; i++) {
            uint256 y = m.y[i];
            if (m.ok[i] || y >= top) continue;
            (uint256 next, bytes32 nextKind) = (top, m.kind);
            for (uint256 j = 0; j < m.n; j++) {
                if (!m.ok[j] && m.y[j] > y && m.y[j] < next) (next, nextKind) = (m.y[j], m.kinds[j]);
            }
            if (nextKind != m.kinds[i] && next - y > b - a) (a, b) = (y, next);
        }
    }

    /// @dev Records a move: `ok` with its cost, or failed (`other`: for another kind of reason than
    ///      the whole). A move below the whole that went through shows the whole not to fit when its
    ///      surcharge puts the whole above the target, or when the whole failed with OpenZeppelin 5's
    ///      error naming this holder short.
    function _record(Moves memory m, uint256 y, bool ok, uint256 cost, bytes32 kind) private pure {
        uint256 i = m.n++;
        m.y[i] = y;
        m.ok[i] = ok;
        m.cost[i] = cost;
        m.kinds[i] = kind;
        if (ok && y < m.amount && (m.named || m.target < m.amount + (cost > y ? cost - y : 0))) m.shown = true;
    }

    /// @dev Whether no probe smaller than `y` failed with `kind`.
    function _smallestOfKind(Moves memory m, uint256 y, bytes32 kind) private pure returns (bool) {
        for (uint256 i = 0; i < m.n; i++) {
            if (!m.ok[i] && m.kinds[i] == kind && m.y[i] < y) return false;
        }
        return true;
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
    ///      what it cost the holder, or the kind of its failure.
    function _probe(IERC20 token, address to, uint256 amount)
        private
        returns (bool ok, uint256 loss, bytes32 kind)
    {
        try IBudgetedSender(address(this)).budgetedSend(address(token), to, amount, PROBE) {}
        catch (bytes memory reason) {
            if (reason.length == 36 && bytes4(reason) == Probed.selector) return (true, _word(reason), 0);
            kind = _kind(reason);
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

    /// @dev Whether `reason` is OpenZeppelin 5's ERC20InsufficientBalance(sender, balance, needed) with
    ///      this contract as the sender and balance below needed. A hint only: it counts once a smaller
    ///      move goes through (see the library notes).
    function _namesThisHolder(bytes memory reason) private view returns (bool) {
        if (reason.length != 100 || bytes4(reason) != 0xe450d38c) return false;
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

    /// @dev The kind of a failure: the selector of a custom error (whatever its arguments), else the
    ///      whole revert data (a message, a panic, nothing).
    function _kind(bytes memory reason) private pure returns (bytes32) {
        if (reason.length >= 4) {
            bytes4 sel = bytes4(reason);
            if (sel != 0x08c379a0 && sel != 0x4e487b71) return bytes32(sel);
        }
        return keccak256(reason);
    }

    /// @dev Whether a failure of `kind` is a token returning false (TransferReturnedFalse here, or
    ///      SafeERC20's error when the fund pulls).
    function _returnedFalse(bytes32 kind) private pure returns (bool) {
        return kind == bytes32(TransferReturnedFalse.selector)
            || kind == bytes32(bytes4(keccak256("SafeERC20FailedOperation(address)")));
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
