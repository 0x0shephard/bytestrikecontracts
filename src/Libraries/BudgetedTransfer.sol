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
///      Assumption: the holder's balance falls by the amount sent plus a surcharge that does not
///      shrink as the amount grows (flat, proportional, both, rounded either way, stepped, capped).
///      So the cost of a move grows strictly with the amount and is never below it.
///
///      The one rule: less than the whole is sent only on proof that the whole does not fit what the
///      holder may spend, the smaller of the budget left and its balance (the target). The proofs are:
///      - the whole went through but cost more than the budget (undone);
///      - the whole is more than the target (its cost is at least itself);
///      - a smaller move of `y` (zero included) went through at a surcharge `s` with whole + s above
///        the target (the whole costs at least the whole plus s);
///      - the token reverted the whole with OpenZeppelin 5's ERC20InsufficientBalance naming this
///        holder with a balance below what was needed (the token's own account of this holder).
///      Every other failure of the whole is bubbled: a pause, a deny list on either side, an
///      allowlist, a per-transfer limit, a minimum transfer, a cooldown or rate limit, a refusing
///      recipient, a token that returns false, any message about anything else. No message other than that error counts.
///
///      Sizing. The same facts bound the largest amount that fits: a move of `y` at a surcharge `s`
///      shows every amount up to min(y, target - s) to fit, and every amount from max(y,
///      target - s + 1) up, or from an amount the token named this holder short for, not to fit.
///      Probes (the whole less one unit or the target, then half of it; while nothing has moved, zero,
///      one, and the widest gap between two failed amounts whose failures differ in kind; then
///      amounts interpolated between the costs measured, bisecting once two fail; at most MAX_PROBES,
///      or MAX_PROBES + MAX_GAP_PROBES while nothing has gone through)
///      narrow the two bounds; then, while amounts right above the largest one shown to fit were
///      never probed, the gap up to the smallest failure or amount shown not to fit above it is
///      bisected (at most MAX_GAP_PROBES more). The largest amount shown to fit is sent as a part.
///      Parts go out one after the other, each sized against what is left, at most MAX_PARTS; the
///      surcharge of the smallest amount that moved at a positive surcharge also bounds the next part
///      (no larger amount costs less surcharge; a free move, zero say, bounds nothing). A zero that
///      moves does not count as a move that went through for the probe budget. A probe between the two bounds that failed other than by the token
///      naming this holder short is a refusal: it may hide what the holder could pay (a limit). The
///      failure of the one amount right above a part that moved is not counted as one: it leaves at
///      most the rounding of the surcharge there unpaid, which the next part tries to send.
///      - While the whole is not shown not to fit, the parts must deliver all of it (a limit that
///        refuses a whole fitting the target is crossed in up to MAX_PARTS parts); otherwise the
///        whole's failure is bubbled. One exception: once parts that paid a surcharge have gone out,
///        a last unit of which nothing fits, whose transfer fails with exactly the whole's revert
///        data, is their rounding and is left unsent (e.g. 101 from a balance of 106 under a 5%
///        surcharge rounded up, reported with the token's own message: 101 costs 107, the probe of
///        100 at 105 does not rule it out, 100 goes out and the last unit fails as 101 did). A part
///        went through to the same recipient in this transfer, so a pause or a deny list cannot be
///        what refused it. The whole was tried before any part moved, so a refusal the parts set
///        off themselves (a cooldown, a per-block transfer count, a pause after an outflow) did not
///        fail the whole, and fails the unit with other data unless the token reports it and the
///        whole's failure alike. A per-transfer limit that refused the whole lets one unit through.
///        So the unit fails exactly as the whole did only for a shortage, or when the token reports
///        a refusal and a shortage alike (returning false for both, say), or a cumulative limit (an
///        outflow cap per block) refused both with the same data; the rule fires only on a rest of
///        exactly one unit, so at most this one unit is left unpaid.
///      - Once it is, a part is final when the rest is shown not to fit what is left with no
///        refusal between the bounds, and no earlier part stopped short of a refusal with amounts
///        between them never probed. After a final part the rest is best effort: what more fits is
///        sent, and a failure ends the transfer, keeping what was sent. Before one, a part that
///        fails, or MAX_PARTS parts without a final one, bubble the whole's failure. So a refusal
///        never silently cuts what the target covers: it is crossed in parts or reverts.
///      - So nothing at all is sent only when, besides the proof, no amount is shown to fit and no
///        probe below the smallest amount shown not to fit was refused (zero and one are among the
///        first probes), or when the recipient refused a move of the whole for delivering nothing
///        (NothingDelivered; after parts, a rest refused that way is kept the same way).
///      Without a refusal, the part can stop short of the largest amount that fits only when the
///      probes run out with amounts between it and the smallest amount shown not to fit unprobed.
///
///      What follows from the rule (no transfer can tell these from a refusal, so they revert):
///      - A holder that can move no positive amount whose token fails without naming it short, when
///        no move that goes through shows a surcharge that rules out the whole: e.g. a flat surcharge
///        reported with the token's own message and a balance below the surcharge (a zero move costs
///        the surcharge, so it fails too); a minimum transfer above what the balance covers; a
///        proportional surcharge rounded up, its own message, and a balance of one unit (zero moves
///        free and so shows nothing; one unit costs two). Where zero moves are refused outright (the
///        fee router's pulls: InsuranceFund refuses a zero amount), the flat-surcharge window is a
///        balance of at most the surcharge, not below it. InsuranceFund pays 0 instead for such a
///        balance when it is at most the one-unit surcharge it measured and a unit fails as the
///        token reported a proven shortage (InsuranceFund.payout); ClearingHouse
///        sweeps each fee ledger on its own, so such a ledger stays booked without holding back the
///        other (ClearingHouseFunding.sweepFees).
///      - A whole that fails with no smaller move showing its surcharge pushes it past the target
///        (the surcharge is zero up to some amount and then jumps past the target): the parts must
///        deliver the whole, so it reverts above MAX_PARTS times the largest amount that moves.
///      - A refusal between the bounds that MAX_PARTS parts do not get past: a limit below a third of
///        what fits, a limit the probes do not pin down to the unit, or a shortage the token does not
///        name under a surcharge that grows by more than one unit per unit sent (a step, or above
///        100%), until the rest is shown not to fit.
///      - A part shown to fit that the token refuses (below a minimum transfer, say) before a final
///        part.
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
    /// @notice Most probes run to size one part.
    uint256 internal constant MAX_PROBES = 10;
    /// @notice Most probes run, after those, to close the gap above the largest amount that fits.
    uint256 internal constant MAX_GAP_PROBES = 16;
    /// @notice Most parts (transfers that are kept) one budgeted transfer sends.
    uint256 internal constant MAX_PARTS = 3;

    enum Outcome {
        Sent,
        OverBudget,
        Nothing,
        Failed,
        Probed
    }

    /// @dev What the moves of one part measured. Move i of `y[i]` went through (`ok[i]`) costing
    ///      `cost[i]`, or failed with a reason of kind `kinds[i]` (see _kind). `target`: what the holder may spend, the smaller of the
    ///      budget left and the balance. `notFit`: the smallest amount shown not to fit the target.
    ///      `kind`: the kind of the whole's failure.
    struct Moves {
        uint256 amount;
        uint256 target;
        uint256 notFit;
        uint256 n;
        uint256 probes;
        bytes32 kind;
        uint256[MAX_PROBES + MAX_GAP_PROBES + 1] y;
        uint256[MAX_PROBES + MAX_GAP_PROBES + 1] cost;
        bool[MAX_PROBES + MAX_GAP_PROBES + 1] ok;
        bytes32[MAX_PROBES + MAX_GAP_PROBES + 1] kinds;
    }

    /// @notice Transfers up to `amount` of `token` to `to` so that this contract's balance of the token
    ///         falls by at most `budget`, surcharge included. Sends less, possibly nothing, only when
    ///         the whole is shown not to fit the budget and the balance; bubbles every other failure of
    ///         the whole (see the library notes).
    /// @return sent The amount passed to the token, in at most MAX_PARTS transfers.
    /// @return loss By how much this contract's balance fell: `sent` plus the surcharge, never above
    ///         `budget`.
    function sendWithin(IERC20 token, address to, uint256 amount, uint256 budget)
        internal
        returns (uint256 sent, uint256 loss)
    {
        if (budget == PROBE) budget = PROBE - 1;
        if (amount > budget) amount = budget;
        if (amount == 0) return (0, 0);
        bytes memory reason; // the whole's failure, bubbled unless the whole is shown not to fit
        bool shown; // the whole was shown not to fit, and no part stopped short of a refusal
        bool settled; // a final part was sent: the rest is best effort
        // The smallest amount measured to go through at a positive surcharge, and that surcharge
        // plus one (zero for none), carried to the next part: no larger amount costs less surcharge
        uint256[2] memory floor_;
        for (uint256 part = 0; part < MAX_PARTS; part++) {
            (Outcome o, uint256 l, bytes memory r) = _attempt(token, to, amount - sent, budget - loss);
            if (o == Outcome.Sent) return (amount, loss + l);
            if (o == Outcome.Nothing) return (sent, loss);
            if (part == 0) reason = r;
            (uint256 p, bool over, bool refused, bool open) =
                _size(token, to, amount - sent, budget - loss, o, l, r, floor_);
            if (part == 0) shown = over;
            // A part that may not be the largest one below a refusal rules out a final one later
            if (open) shown = false;
            bool final_ = shown && over && !refused;
            if (p == 0) {
                // A last unit that fails as the whole did, after parts that paid a surcharge, is their
                // rounding (see the library notes), not a refusal
                if (settled || final_ || (amount - sent == 1 && loss > sent && keccak256(r) == keccak256(reason))) {
                    return (sent, loss);
                }
                break;
            }
            (o, l,) = _attempt(token, to, p, budget - loss);
            if (o != Outcome.Sent) {
                if (settled) return (sent, loss);
                break;
            }
            sent += p;
            loss += l;
            if (final_) settled = true;
        }
        if (!settled) _bubble(reason);
    }

    /// @dev `amount` did not go through within `budget`: it cost `wholeLoss`, more than the budget
    ///      (`o` OverBudget), or failed with `reason`. Returns the largest amount shown to fit, whether
    ///      `amount` was shown not to fit, and whether a probe between the two bounds was refused for
    ///      another reason than a shortage.
    function _size(
        IERC20 token,
        address to,
        uint256 amount,
        uint256 budget,
        Outcome o,
        uint256 wholeLoss,
        bytes memory reason,
        uint256[2] memory floor_
    ) private returns (uint256 fit, bool over, bool refused, bool open) {
        Moves memory m;
        m.amount = amount;
        uint256 held = token.balanceOf(address(this));
        m.target = budget < held ? budget : held;
        // Every move costs at least the amount: nothing above the target fits
        m.notFit = m.target + 1;
        // What an earlier part measured only bounds what does not fit (no amount from floor_[0] up
        // costs less than itself plus floor_[1] less one)
        if (floor_[1] != 0) _bound(m, floor_[0], floor_[1] - 1);
        if (o == Outcome.OverBudget) {
            _record(m, amount, true, wholeLoss, "");
        } else {
            m.kind = _kind(reason);
            if (_namesThisHolder(reason) && amount < m.notFit) m.notFit = amount;
        }
        uint256 fails; // probes that failed since one first went through
        bool found = o == Outcome.OverBudget;
        // MAX_PROBES search the bounds (all of them while nothing has gone through); the rest bisect
        // amounts between the part and what bounds it from above (the smallest failure above it, or
        // the smallest amount shown not to fit) never probed, so the part is the largest amount that
        // goes through within the target
        while (m.probes < MAX_PROBES + MAX_GAP_PROBES) {
            (bool more, uint256 c) = (false, 0);
            if (m.probes < MAX_PROBES || !found) {
                (more, c) = _next(m, fails);
            } else {
                uint256 f = _fit(m);
                uint256 g = _above(m, f);
                (more, c) = (f != 0 && g > f + 1, f + (g - f) / 2);
            }
            if (!more) break;
            (Outcome po, uint256 l, bytes memory r) = _attempt(token, to, c, PROBE);
            bool ok = po == Outcome.Probed;
            m.probes++;
            _record(m, c, ok, l, r);
            if (!ok) fails++;
            // (a zero that moved shows nothing fits: it does not end the search)
            else if (!found && c != 0) (found, fails) = (true, 0);
        }
        // Only a move that paid a surcharge bounds the next part (a free move, zero say, shows none)
        for (uint256 i = 0; i < m.n; i++) {
            if (m.ok[i] && m.cost[i] > m.y[i] && (floor_[1] == 0 || m.y[i] < floor_[0])) {
                (floor_[0], floor_[1]) = (m.y[i], m.cost[i] - m.y[i] + 1);
            }
        }
        fit = _fit(m);
        over = m.notFit <= amount;
        // A failure between the bounds may be a refusal (a limit) hiding what the holder could pay.
        // Once a part moves, a failure of the one amount right above it is not counted: it leaves
        // at most the rounding of the surcharge there unpaid, and the next part tries to send it.
        // (a failure naming this holder short is never below notFit)
        refused = _above(m, fit == 0 ? 0 : fit + 1) < m.notFit;
        // Amounts right above the part never probed below a refusal
        uint256 gap = _above(m, fit);
        open = fit != 0 && gap > fit + 1 && gap < m.notFit;
    }

    /// @dev The largest amount shown to fit the target: min(y, target - s) over the moves that went
    ///      through.
    function _fit(Moves memory m) private pure returns (uint256 fit) {
        for (uint256 i = 0; i < m.n; i++) {
            if (!m.ok[i]) continue;
            uint256 s = m.cost[i] > m.y[i] ? m.cost[i] - m.y[i] : 0;
            if (s > m.target) continue;
            uint256 f = m.target - s;
            if (f > m.y[i]) f = m.y[i];
            if (f > fit) fit = f;
        }
        if (fit >= m.amount) fit = m.amount - 1;
    }

    /// @dev The smallest failed amount above `lo` and below the smallest amount shown not to fit,
    ///      else the latter.
    function _above(Moves memory m, uint256 lo) private pure returns (uint256 r) {
        r = m.notFit;
        for (uint256 i = 0; i < m.n; i++) {
            if (!m.ok[i] && m.y[i] > lo && m.y[i] < r) r = m.y[i];
        }
    }

    /// @dev The next amount to probe, or `more` false once the bounds meet. `base`: the largest amount
    ///      shown to fit; `hi`: the smallest amount above it shown not to fit, or that failed (a failed
    ///      zero or one does not bound the search: a token may enforce a minimum). First `hi` less one,
    ///      then half of it; while nothing has moved, zero and one, then the widest gap between two
    ///      failed amounts whose failures differ in kind (a minimum transfer below, a shortage above)
    ///      is bisected. Between the bounds the cost is interpolated (secant through the nearest costs
    ///      measured, or the surcharge of one taken as constant or scaled), clamped below `hi`; once two probes failed after one went
    ///      through, no further than halfway.
    function _next(Moves memory m, uint256 fails) private pure returns (bool, uint256 c) {
        uint256 target = m.target;
        uint256 base = _fit(m);
        uint256 top = m.notFit < m.amount ? m.notFit : m.amount;
        uint256 hi = top;
        uint256 lo; // largest amount measured to fit (`hasLo`)
        uint256 costLo;
        bool hasLo;
        bool moved;
        bool zeroTried;
        bool oneTried;
        for (uint256 i = 0; i < m.n; i++) {
            if (m.y[i] == 0) zeroTried = true;
            if (m.y[i] == 1) oneTried = true;
            if (!m.ok[i]) continue;
            // (a zero that moved says nothing of what a unit costs)
            if (m.y[i] != 0) moved = true;
            if (m.cost[i] <= target && (!hasLo || m.y[i] > lo)) (lo, costLo, hasLo) = (m.y[i], m.cost[i], true);
        }
        if (lo > base) base = lo;
        uint256 up; // smallest amount above lo that went through costing more than the target
        uint256 costUp;
        uint256 below; // largest amount below lo that went through (`hasBelow`)
        uint256 costBelow;
        bool hasBelow;
        for (uint256 i = 0; i < m.n; i++) {
            uint256 y = m.y[i];
            if (!m.ok[i]) {
                if (y > 1 && y > base && y < hi) hi = y;
            } else if (!hasLo || y > lo) {
                if (up == 0 || y < up) (up, costUp) = (y, m.cost[i]);
            } else if (y < lo && (!hasBelow || y > below)) {
                (below, costBelow, hasBelow) = (y, m.cost[i], true);
            }
        }
        if (m.probes == 0 && base + 1 < hi) return (true, hi - 1);
        // While nothing moved: half of what failed, then zero (it may show the whole not to fit, or
        // nothing to fit), then one
        if (!moved && !zeroTried && m.notFit > base + 1 && (m.probes > 1 || hi <= 2)) return (true, 0);
        if (base + 1 >= hi) return (false, 0);
        if (!moved) {
            if (m.probes > 1) {
                if (!oneTried) return (true, 1);
                // (failures of one kind may sit below failures of another: not bounded by `hi`)
                (uint256 a, uint256 b) = _widestMixedGap(m, top);
                if (b > a + 1) return (true, a + (b - a) / 2);
            }
            c = hi / 2;
        } else if (hasLo) {
            // secant through the nearest costs measured; with one, scaled (a constant surcharge from zero)
            if (up != 0 && costUp > costLo) c = lo + Math.mulDiv(target - costLo, up - lo, costUp - costLo);
            else if (hasBelow && costLo > costBelow) c = lo + Math.mulDiv(target - costLo, lo - below, costLo - costBelow);
            else c = lo == 0 || costLo == 0 ? target - costLo : Math.mulDiv(lo, target, costLo);
        } else if (up != 0) {
            // the surcharge measured on the smallest amount above the target, taken as constant
            c = target + up > costUp ? target + up - costUp : 0;
        } else {
            c = hi / 2;
        }
        // Overshot: at most halfway (a bisection)
        if (moved && fails > 1 && c > base + (hi - base) / 2) c = base + (hi - base) / 2;
        if (c <= base) c = base + 1;
        if (c >= hi) c = hi - 1;
        if (c == 1 && oneTried) {
            if (hi <= 2) return (false, 0);
            c = 2;
        }
        return (true, c);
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

    /// @dev Records a move: `ok` with its cost, or failed with `reason`. A move of `y` at a surcharge
    ///      `s` shows every amount from max(y, target - s + 1) up not to fit; a failure naming this
    ///      holder short shows `y` and up not to fit.
    function _record(Moves memory m, uint256 y, bool ok, uint256 cost, bytes memory reason) private view {
        uint256 i = m.n++;
        m.y[i] = y;
        m.ok[i] = ok;
        m.cost[i] = cost;
        if (ok) {
            _bound(m, y, cost > y ? cost - y : 0);
        } else {
            m.kinds[i] = _kind(reason);
            if (_namesThisHolder(reason) && y < m.notFit) m.notFit = y;
        }
    }

    /// @dev No amount from `y` up costs less than itself plus `s`: every amount from
    ///      max(y, target - s + 1) up does not fit.
    function _bound(Moves memory m, uint256 y, uint256 s) private pure {
        if (m.target + 1 > s && m.target + 1 - s > y) y = m.target + 1 - s;
        if (y < m.notFit) m.notFit = y;
    }

    /// @dev One move through the self-call (a probe with `maxLoss` PROBE). Sent commits it; every
    ///      other outcome is undone.
    function _attempt(IERC20 token, address to, uint256 amount, uint256 maxLoss)
        private
        returns (Outcome, uint256, bytes memory)
    {
        try IBudgetedSender(address(this)).budgetedSend(address(token), to, amount, maxLoss) returns (uint256 l) {
            return (Outcome.Sent, l, "");
        } catch (bytes memory reason) {
            if (reason.length == 36) {
                bytes4 sel = bytes4(reason);
                if (sel == OverBudget.selector) return (Outcome.OverBudget, _word(reason), reason);
                if (sel == Probed.selector) return (Outcome.Probed, _word(reason), "");
            }
            if (reason.length == 4 && bytes4(reason) == NothingDelivered.selector) {
                return (Outcome.Nothing, 0, reason);
            }
            return (Outcome.Failed, 0, reason);
        }
    }

    /// @notice One move of `amount` to `to` through the self-call, always undone: whether it went
    ///         through, what it cost the holder if it did, and the revert data if it did not.
    function probe(IERC20 token, address to, uint256 amount)
        internal
        returns (bool moved, uint256 cost, bytes memory reason)
    {
        Outcome o;
        (o, cost, reason) = _attempt(token, to, amount, PROBE);
        moved = o == Outcome.Probed;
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
    ///      this contract as the sender and balance below needed: the token's own account that this
    ///      holder lacks the tokens for the move.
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
