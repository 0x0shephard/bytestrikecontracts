// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console} from "forge-std/Test.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {ReexpressedRound15SurchargeBase} from "./issue1/ReexpressedRound15_66.t.sol";

/// @dev OpenZeppelin 4.x style burn-on-transfer: the amount moves, then a 1% (rounded up) burn is
///      taken from the sender with OpenZeppelin 4.x's _burn message.
contract Round33cBurnToken is MockERC20 {
    constructor() MockERC20("Burn", "BRN", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (from != address(0) && to != address(0)) {
            uint256 fee = (value * 100 + 9_999) / 10_000;
            require(balanceOf(from) >= fee, "ERC20: burn amount exceeds balance");
            super._update(from, address(0), fee);
        }
    }
}

/// @dev A 2% (rounded down) sender surcharge that reports a shortage only with its own message. No
///      storage of its own, so its code can replace a MockERC20's in place.
contract Round33cOwnMessageToken is MockERC20 {
    constructor() MockERC20("Own", "OWN", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            require(balanceOf(from) >= value + value * 2 / 100, "OWN: low balance");
        }
        super._update(from, to, value);
        if (from != address(0) && to != address(0)) super._update(from, address(0), value * 2 / 100);
    }
}

/// @dev A token of configurable shape: a flat, a percentage (rounded up or down) and a step
///      surcharge, optionally capped, charged to the sender on top of the amount or deducted from
///      what the recipient gets; optionally charged on zero transfers or refusing them; a minimum
///      transfer; one outgoing transfer per sender per block; and a shortage reported with
///      OpenZeppelin 5's error, OpenZeppelin 4's transfer or burn message, its own message or by
///      returning false. Failures unrelated to the balance: a per-transfer limit, a pause and a
///      deny-listed recipient.
contract Round33cShapeToken is MockERC20 {
    struct Shape {
        uint256 flat;
        uint256 pctBps;
        bool roundDown;
        uint256 feeCap; // 0: none
        uint256 stepAbove; // 0: none; amounts above it pay stepFee more
        uint256 stepFee;
        bool recipientPays;
        bool onZero;
        bool refuseZero;
        uint256 minTransfer;
        bool cooldown;
        uint8 report; // 0 OZ5 error, 1 OZ4 transfer message, 2 OZ4 burn message, 3 own message, 4 false
    }

    Shape internal shape;
    bool public paused;
    address public blocked;
    address public blockedAfter; // deny list checked after the move and its surcharge
    uint256 public maxTx = type(uint256).max;
    uint256 public foreignCap = type(uint256).max; // above it, 4.x's message about another account
    mapping(address => uint256) public lastOut;

    constructor() MockERC20("Shape", "SHP", 6) {}

    function setShape(Shape memory s) public {
        shape = s;
    }

    function setPaused(bool p) external {
        paused = p;
    }

    function setBlocked(address who) external {
        blocked = who;
    }

    function setMaxTx(uint256 m) external {
        maxTx = m;
    }

    function setBlockedAfter(address who) external {
        blockedAfter = who;
    }

    function setForeignCap(uint256 c) external {
        foreignCap = c;
    }

    function getShape() external view returns (Shape memory) {
        return shape;
    }

    function feeOf(uint256 value) public view returns (uint256 fee) {
        if (value == 0 && !shape.onZero) return 0;
        uint256 p = value * shape.pctBps;
        fee = shape.flat + (shape.roundDown ? p / 10_000 : (p + 9_999) / 10_000);
        if (shape.stepAbove != 0 && value > shape.stepAbove) fee += shape.stepFee;
        if (shape.feeCap != 0 && fee > shape.feeCap) fee = shape.feeCap;
        if (shape.recipientPays && fee > value) fee = value;
    }

    /// @notice What a transfer of `value` costs its sender.
    function costOf(uint256 value) public view returns (uint256) {
        return shape.recipientPays ? value : value + feeOf(value);
    }

    /// @notice Whether the token takes `value` at all, whatever the balance.
    function accepts(uint256 value) public view returns (bool) {
        return value <= maxTx && value <= foreignCap && value >= shape.minTransfer
            && (value != 0 || !shape.refuseZero);
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        if (shape.report == 4 && balanceOf(msg.sender) < costOf(value)) return false;
        return super.transfer(to, value);
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        if (shape.report == 4 && balanceOf(from) < costOf(value)) return false;
        return super.transferFrom(from, to, value);
    }

    function _update(address from, address to, uint256 value) internal override {
        bool moving = from != address(0) && to != address(0);
        if (moving) {
            require(!paused, "paused");
            require(to != blocked, "blocked");
            require(value <= maxTx, "max tx");
            // a reward or pool account inside the token runs dry: 4.x's message, about another account
            require(value <= foreignCap, "ERC20: transfer amount exceeds balance");
            require(!shape.refuseZero || value > 0, "zero transfer");
            require(value >= shape.minTransfer, "below minimum");
            if (shape.cooldown) {
                require(lastOut[from] != block.number, "cooldown");
                lastOut[from] = block.number;
            }
            uint256 held = balanceOf(from);
            uint256 cost = costOf(value);
            if (held < cost) {
                if (shape.report == 0) revert IERC20Errors.ERC20InsufficientBalance(from, held, cost);
                if (shape.report == 1 || (shape.report == 2 && held < value)) {
                    revert("ERC20: transfer amount exceeds balance");
                }
                if (shape.report == 2) revert("ERC20: burn amount exceeds balance");
                revert("cannot send");
            }
        }
        super._update(from, to, value);
        if (moving) {
            uint256 fee = feeOf(value);
            if (fee != 0) super._update(shape.recipientPays ? to : from, address(0), fee);
            require(to != blockedAfter, "blocked after");
        }
    }
}

/// @notice Finding 66, round 33 (third pass): a budgeted transfer searches for the largest amount the
///         holder's balance covers, so a shortage of any surcharge that does not shrink with the amount
///         is shown wherever a move can show it, whatever was sent to the holder directly; once a part
///         is sent, a later part's failure keeps it instead of reverting; the probes do not depend on
///         one unit moving; and the extra gas of a draining payout under a surcharge stays bounded.
contract AuditFixesPart2Round33_66cTest is Test {
    address internal ch = makeAddr("ch");
    address internal to = makeAddr("to");
    address internal griefer = makeAddr("griefer");
    address internal treasury = makeAddr("treasury");
    address public vault;

    // ----------------------------------------------------------------- the two breaks, inverted

    /// @dev A fund tracking 1,000 holds 1,007 after a direct transfer of 7. The draining payout of
    ///      1,000 costs 1,010 under a 1% (rounded up) burn and fails with OpenZeppelin 4's burn
    ///      message. It now pays 990 at a cost of 1,000, as without the donation.
    function test_DonationIntoTheBandPaysWhatFits() public {
        Round33cBurnToken token = new Round33cBurnToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 2_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(1_000);
        assertEq(token.balanceOf(address(fund)), 1_000);

        uint256 snap = vm.snapshotState();
        vm.prank(ch);
        assertEq(fund.payout(to, 1_000), 990, "baseline");
        vm.revertToState(snap);

        token.mint(griefer, 100);
        vm.prank(griefer);
        token.transfer(address(fund), 7);
        assertEq(token.balanceOf(address(fund)), 1_007);

        vm.prank(ch);
        uint256 paid = fund.payout(to, 1_000);
        assertEq(paid, 990, "990 + 10 fits");
        assertEq(fund.totalPaid(), 1_000);
        assertEq(token.balanceOf(to), 990);
        assertEq(token.balanceOf(address(fund)), 7, "only the donation is left");
    }

    /// @dev The same band with a message the library does not know: the probes show the shortage (a
    ///      move of 997 goes through costing 1,007, so the whole costs at least 1,010 > 1,007) and the
    ///      payout pays 990, for every donation up to the whole's cost less one.
    function test_DonationIntoTheBandPaysWhatFitsWithAnUnknownMessage() public {
        for (uint256 donation = 0; donation < 10; donation++) {
            (Round33cShapeToken token, InsuranceFund fund) = _fund(_pct(100, false, 3), 1_000, donation);
            vm.prank(ch);
            assertEq(fund.payout(to, 1_000), 990);
            assertEq(fund.totalPaid(), 1_000);
            assertEq(token.balanceOf(address(fund)), donation);
        }
    }

    /// @dev 1% (rounded up) surcharge under OpenZeppelin 5's error and one outgoing transfer per sender
    ///      per block: the draining payout of 899 pays 890 at a cost of 899 in one transfer, in the same
    ///      block as an earlier payout of the fund's.
    function test_PerBlockLimitDoesNotRevertTheDrainingPayout() public {
        Round33cShapeToken.Shape memory s = _pct(100, false, 0);
        s.cooldown = true;
        (Round33cShapeToken token, InsuranceFund fund) = _fund(s, 1_000, 0);
        vm.roll(10);
        vm.prank(ch);
        assertEq(fund.payout(to, 100), 100);
        vm.roll(11);
        uint256 tracked = fund.totalReceived() - fund.totalPaid();
        assertEq(tracked, 899);
        vm.prank(ch);
        assertEq(fund.payout(to, tracked), 890);
        assertEq(fund.totalPaid(), 101 + 899);
        assertEq(token.balanceOf(address(fund)), 0);
    }

    /// @dev A surcharge that steps up by 90 above 100: of a payout of 150 the first part is at most 100
    ///      (101 would cost 191), and a second part fits what is left. Under the per-block limit the
    ///      second part fails: the first part is kept and the payout returns it instead of reverting.
    function test_SecondPartFailureKeepsTheFirstPart() public {
        Round33cShapeToken.Shape memory s;
        s.stepAbove = 100;
        s.stepFee = 90;
        (Round33cShapeToken token, InsuranceFund fund) = _fund(s, 150, 0);
        uint256 snap = vm.snapshotState();
        vm.prank(ch);
        assertEq(fund.payout(to, 150), 150, "two parts without the limit");
        assertEq(token.balanceOf(address(fund)), 0);
        vm.revertToState(snap);

        s.cooldown = true;
        token.setShape(s);
        vm.prank(ch);
        uint256 paid = fund.payout(to, 150);
        assertLe(paid, 100, "only the first part");
        assertGe(paid, 90, "the first part is kept");
        assertEq(fund.totalPaid(), paid);
        assertEq(token.balanceOf(address(fund)), 150 - paid);
        assertEq(token.balanceOf(to), paid);
    }

    // ----------------------------------------------------------------- the observations

    /// @dev A token refusing transfers below 10: the one-unit probe fails, the search goes on, and a
    ///      reported shortage still pays what fits (990 of 1,000 at a 1% surcharge, rounded up),
    ///      under OpenZeppelin's error and under a message the library does not know.
    function test_MinimumTransferTokenStillPaysWhatFits() public {
        for (uint8 report = 0; report <= 3; report += 3) {
            Round33cShapeToken.Shape memory s = _pct(100, false, report);
            s.minTransfer = 10;
            (, InsuranceFund fund) = _fund(s, 1_000, 0);
            vm.prank(ch);
            assertEq(fund.payout(to, 1_000), 990);
        }
    }

    /// @dev Under a per-transfer limit the probes never show a shortage the holder does not have. A
    ///      fund tracking 5,000 pays a payout of 1,000 (costing 1,010, which fits) that a limit of 400
    ///      refuses whole, in three parts below the limit; under a limit of 200 it would need five, so
    ///      it reverts with the token's own message instead of paying less. A limit of 999 lets it out
    ///      whole in two parts. A fund tracking 1,000 and holding 20 more pays 990 at a cost of 1,000
    ///      on its draining payout of 1,000 under the limit of 999: the move of 999 shows the 1,000 to
    ///      cost more than the fund may spend, and 990 is what it pays without the limit too.
    function test_PerTransferLimitRevertsOnlyWhereItChangesThePayout() public {
        (Round33cShapeToken token, InsuranceFund fund) = _fund(_pct(100, false, 3), 5_000, 0);
        uint256 snap0 = vm.snapshotState();
        token.setMaxTx(400);
        vm.prank(ch);
        assertEq(fund.payout(to, 1_000), 1_000, "three parts");
        vm.revertToState(snap0);
        token.setMaxTx(200);
        vm.prank(ch);
        vm.expectRevert(bytes("max tx"));
        fund.payout(to, 1_000);
        token.setMaxTx(999);
        vm.prank(ch);
        assertEq(fund.payout(to, 1_000), 1_000);

        (token, fund) = _fund(_pct(100, false, 3), 1_000, 20);
        uint256 snap = vm.snapshotState();
        vm.prank(ch);
        assertEq(fund.payout(to, 1_000), 990, "without the limit");
        vm.revertToState(snap);
        token.setMaxTx(999);
        vm.prank(ch);
        assertEq(fund.payout(to, 1_000), 990, "with the limit");
        assertEq(fund.totalPaid(), 1_000);
    }

    /// @dev Documented rounding ambiguity boundary (`BudgetedTransfer` NatSpec): at `held = target = amount = 106`
    ///      under a 5% rounded-up sender surcharge with a non-OZ5 shortage message (`report != 0`), 100 costs 105
    ///      (leaving 1 unit of apparent headroom) while 101 costs 107 > 106. The transfer cannot distinguish that
    ///      failure at 101 from a refusal right above the part, so it reverts; `_assertRevertAllowed` reaches
    ///      `shown && partMoves` and cleanly exempts this exact boundary.
    function test_DocumentedRoundingAmbiguityBoundary_106At5Pct() public {
        Case memory c;
        c.s = _pct(500, false, 3);
        c.balance = 106;
        c.donation = 0;
        c.amount = 106;

        (Round33cShapeToken token, InsuranceFund fund) = _fund(c.s, 106, 0);
        assertEq(token.costOf(100), 105);
        assertEq(token.costOf(101), 107);
        assertEq(token.costOf(106), 112);

        bool reverted;
        vm.prank(ch);
        try fund.payout(to, 106) returns (uint256) {}
        catch {
            reverted = true;
            _assertRevertAllowed(token, c, 106, 106, 106, false);
        }
        assertTrue(reverted, "106 at 5% rounded-up with non-OZ5 message must revert");

        _checkPayout(c);
        _checkVault(c);
    }

    // ----------------------------------------------------------------- fuzz

    struct Case {
        Round33cShapeToken.Shape s;
        // 0 none, 1 per-transfer limit, 2 pause, 3 deny-listed recipient, 4 fund refusing router,
        // 5 4.x's message about another account above maxTx, 6 recipient deny list checked after the move
        uint8 mode;
        uint256 maxTx;
        uint256 balance;
        uint256 donation;
        uint256 amount;
        uint16 splitBps;
    }

    /// @dev Every surcharge shape (flat, percentage rounded up or down, step, capped, recipient-side,
    ///      charged or refused zero transfers, a minimum transfer, a per-block limit) x every way to
    ///      report a shortage (OpenZeppelin 5, OpenZeppelin 4 transfer or burn message, own message,
    ///      return false) x every failure unrelated to the balance x tokens sent directly to the holder
    ///      x balance x amount x split, through InsuranceFund.payout, CollateralVault.withdrawWithin and
    ///      FeeRouter.onTradeFee:
    ///      - nothing exceeds its budget, the fund books what it lost and the vault debits its loss;
    ///      - a pause, a deny-listed recipient and a fund refusing the router always revert; a deny list
    ///        checked after the move does too, except for a holder that cannot send anything the token
    ///        takes; and a per-transfer limit, or 4.x's message about another account, that refuses an
    ///        amount fitting the budget and the balance reverts unless the whole went out in parts;
    ///      - a shortage a move can show never reverts, nor does OpenZeppelin 5's error once a smaller
    ///        move goes through, nor a holder that cannot send anything for a reason consistent with a
    ///        shortage. Flag 2048 shapes the tokens sent to the holder at the band right below the
    ///        whole's cost (case b), with a minimum transfer the dust of case a.
    function testFuzz_ShortagesNeverRevertWhereShown(
        uint256[6] memory raw,
        uint16 flags,
        uint8 report,
        uint8 mode,
        uint256 donation,
        uint16 splitBps
    ) public {
        Case memory c;
        c.s.flat = (flags & 1) != 0 ? bound(raw[0], 0, 300) : 0;
        c.s.pctBps = (flags & 2) != 0 ? bound(raw[1], 0, 30_000) : 0;
        c.s.roundDown = (flags & 4) != 0;
        c.s.feeCap = (flags & 8) != 0 ? bound(raw[2], 1, 300) : 0;
        if ((flags & 16) != 0) {
            c.s.stepAbove = bound(raw[2] >> 16, 1, 400);
            c.s.stepFee = bound(raw[2] >> 32, 1, 300);
        }
        c.s.recipientPays = (flags & 32) != 0;
        c.s.onZero = (flags & 64) != 0;
        c.s.refuseZero = (flags & 128) != 0;
        c.s.minTransfer = (flags & 256) != 0 ? bound(raw[3], 1, 100) : 0;
        c.s.cooldown = (flags & 512) != 0;
        c.s.report = uint8(bound(report, 0, 4));
        c.mode = uint8(bound(mode, 0, 6));
        c.balance = bound(raw[4], 1, 400);
        c.donation = (flags & 1024) != 0 ? bound(donation, 1, 400) : 0;
        c.amount = bound(raw[5], 1, 2 * c.balance);
        c.maxTx = bound(raw[3] >> 8, 0, c.amount);
        c.splitBps = uint16(bound(splitBps, 1, 10_000));
        if ((flags & 2048) != 0) {
            // tokens sent directly so that the holder lies right below the cost of the whole
            Round33cShapeToken probe = new Round33cShapeToken();
            probe.setShape(c.s);
            uint256 whole = c.amount > c.balance ? c.balance : c.amount;
            uint256 surcharge = probe.costOf(whole) - whole;
            c.donation = surcharge == 0 ? 0 : surcharge - 1 - (donation % surcharge);
        }

        _checkPayout(c);
        _checkVault(c);
        _checkRouter(c);
    }

    function _checkPayout(Case memory c) internal {
        if (c.mode == 4) return;
        (Round33cShapeToken token, InsuranceFund fund) = _fund(c.s, c.balance, c.donation);
        _arm(token, c, to);
        uint256 draw = c.amount > c.balance ? c.balance : c.amount;
        uint256 held = c.balance + c.donation;
        // the fund may spend its tracked balance, which its holding covers
        uint256 target = c.balance;
        vm.prank(ch);
        try fund.payout(to, draw) returns (uint256 paid) {
            assertLe(paid, draw);
            assertLe(fund.totalPaid(), c.balance, "within the tracked balance");
            assertEq(held - token.balanceOf(address(fund)), fund.totalPaid(), "booked what it lost");
            _assertNoUnrelatedFailure(token, c, held, draw, target, paid, false);
        } catch {
            _assertRevertAllowed(token, c, held, draw, target, false);
        }
    }

    function _checkVault(Case memory c) internal {
        if (c.mode == 4) return;
        Round33cShapeToken token = new Round33cShapeToken();
        CollateralVault v = new CollateralVault();
        vault = address(v);
        v.setClearinghouse(address(this));
        uint256 held = c.balance + c.donation;
        token.mint(address(v), held);
        token.setShape(c.s);
        _arm(token, c, to);
        uint256 target = c.amount < held ? c.amount : held;
        try v.withdrawWithin(address(0), address(token), c.amount, to) returns (uint256 received, uint256 debited) {
            assertLe(debited, c.amount, "within the budget");
            assertLe(received, debited);
            assertEq(held - token.balanceOf(address(v)), debited, "debit is the vault's loss");
            uint256 sent = c.s.recipientPays ? debited : received;
            _assertNoUnrelatedFailure(token, c, held, c.amount, target, sent, false);
        } catch {
            _assertRevertAllowed(token, c, held, c.amount, target, false);
        }
    }

    function _checkRouter(Case memory c) internal {
        Round33cShapeToken token = new Round33cShapeToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        FeeRouter router = new FeeRouter(address(token), address(fund), treasury, ch, c.splitBps, c.splitBps);
        if (c.mode != 4) fund.setFeeRouter(address(router), true);
        uint256 held = c.balance + c.donation;
        token.mint(address(router), held);
        token.setShape(c.s);
        _arm(token, c, address(fund));
        uint256 fee = c.amount > c.balance ? c.balance : c.amount;
        uint256 share = fee * c.splitBps / 10_000;
        vm.prank(ch);
        try router.onTradeFee(fee) {
            assertGe(token.balanceOf(address(fund)), fund.totalReceived(), "fund backed");
            assertGe(held - token.balanceOf(address(router)), fund.totalReceived(), "router lost what the fund got");
            // the router keeps the treasury's part, so what it lost is what it sent to the fund
            uint256 sent = c.s.recipientPays ? held - token.balanceOf(address(router)) : fund.totalReceived();
            if (share != 0) _assertNoUnrelatedFailure(token, c, held, share, fee, sent, true);
            if (share != 0 && c.mode == 4) fail("a refusing fund must revert");
        } catch {
            if (c.mode == 4) return;
            _assertRevertAllowed(token, c, held, share, fee, true);
        }
    }

    function _arm(Round33cShapeToken token, Case memory c, address recipient) internal {
        if (c.mode == 1) token.setMaxTx(c.maxTx);
        else if (c.mode == 2) token.setPaused(true);
        else if (c.mode == 3) token.setBlocked(recipient);
        else if (c.mode == 5) token.setForeignCap(c.maxTx);
        else if (c.mode == 6) token.setBlockedAfter(recipient);
    }

    /// @dev Whether some positive amount below `amount` moves: the token takes it and `held` covers it.
    function _anyMoves(Round33cShapeToken token, uint256 held, uint256 amount) internal view returns (bool) {
        for (uint256 y = amount - 1; y > 0; y--) {
            if (token.accepts(y) && token.costOf(y) <= held) return true;
        }
        return false;
    }

    /// @dev The call went through: no failure unrelated to the balance may have been hidden, and less
    ///      than the whole may have been sent only when the whole does not fit what the holder may
    ///      spend (`target`, the smaller of its budget and balance), or when the fund refused a pull
    ///      that delivered it nothing. `sent`: what went out.
    function _assertNoUnrelatedFailure(
        Round33cShapeToken token,
        Case memory c,
        uint256 held,
        uint256 amount,
        uint256 target,
        uint256 sent,
        bool fundPulls
    ) internal view {
        if (c.mode == 2 || c.mode == 3) revert("a pause or deny list must revert");
        if (c.mode == 6 && _anyMoves(token, held, amount)) {
            revert("a deny list after the move must revert unless nothing can be sent");
        }
        if (sent < amount && token.costOf(amount) <= target) {
            // (a rest the recipient-side fee would deliver as nothing is kept, after parts that a
            // limit forced)
            bool deliversNothing = fundPulls && c.s.recipientPays
                && (token.feeOf(amount) >= amount || token.feeOf(amount - sent) >= amount - sent);
            if (!deliversNothing) revert("sent less although the whole fits");
        }
        // No silent underpay: the largest amount one transfer the token takes could send within the
        // target goes out (less at most the one unit of surcharge rounding the library leaves); a
        // limit below what fits is crossed in parts or reverts
        Round33cShapeToken.Shape memory s = token.getShape();
        if (sent < amount && s.minTransfer <= 1 && !s.cooldown && !s.recipientPays && c.mode != 6) {
            uint256 fit = amount - 1;
            while (fit > 0 && (token.costOf(fit) > target || !token.accepts(fit))) fit--;
            if (sent + 1 < fit) revert("sent less than one transfer could");
        }
    }

    /// @dev The call reverted: allowed for a failure unrelated to the balance (a pause, a deny list, a
    ///      limit refusing the whole, an amount the token refuses whatever the balance), and for a
    ///      shortage no move proves. Not allowed when a proof exists and a part the token takes fits:
    ///      OpenZeppelin 5's error, a whole above the target, or a smaller move whose surcharge puts the
    ///      whole above the target; nor for a holder the token names short for one unit. A minimum
    ///      transfer or a per-block limit may refuse a part shown to fit (documented), so they may
    ///      revert.
    function _assertRevertAllowed(
        Round33cShapeToken token,
        Case memory c,
        uint256 held,
        uint256 amount,
        uint256 target,
        bool fundPulls // the fund refuses a pull of zero ("IF: amount=0"), so no zero move exists
    ) internal view {
        if (c.mode == 2 || c.mode == 3 || c.mode == 6) return;
        if ((c.mode == 1 || c.mode == 5) && amount > c.maxTx) return;
        if (!token.accepts(amount)) return;
        assertLt(target, token.costOf(amount), "reverted although the whole was affordable");
        Round33cShapeToken.Shape memory s = token.getShape();
        if (s.minTransfer > 1 || s.cooldown) return;
        bool shown = s.report == 0 || amount > target;
        bool partMoves;
        for (uint256 y = amount - 1; y > 0; y--) {
            if (!token.accepts(y) || token.costOf(y) > held) continue;
            partMoves = true;
            if (target < amount + token.costOf(y) - y) shown = true;
        }
        bool zeroMoves = !fundPulls && token.accepts(0) && token.costOf(0) <= held;
        if (zeroMoves && target < amount + token.costOf(0)) shown = true;
        // (documented: a shortage the token does not name, under a surcharge that grows by more than
        // one unit per unit sent, reads as a refusal between the bounds)
        bool steep = (s.stepAbove != 0 && s.stepFee > 1) || s.pctBps > 10_000;
        if (s.report != 0 && steep) return;
        // Documented in BudgetedTransfer: under a non-OZ5 shortage message, if the largest affordable
        // accepted amount `f` leaves 1 unit of apparent headroom (`costOf(f) + 1 <= target`) while
        // `f + 1` exceeds `held`, the probe cannot distinguish a shortage from a refusal.
        if (s.report != 0) {
            uint256 f = amount - 1;
            while (f > 0 && (!token.accepts(f) || token.costOf(f) > target)) f--;
            if (
                f != 0 && token.accepts(f + 1) && token.costOf(f + 1) > held
                    && token.costOf(f) + 1 <= target
            ) return;
        }
        if (shown && partMoves) revert("a shortage shown with a part that fits must not revert");
        if (!partMoves && s.report == 0 && token.accepts(1)) revert("a holder named short for one unit sends nothing");
        if (!partMoves && zeroMoves && target < 1 + token.costOf(0)) revert("a zero move shows nothing fits");
    }

    // ----------------------------------------------------------------- helpers

    function _pct(uint256 bps, bool roundDown, uint8 report) internal pure returns (Round33cShapeToken.Shape memory s) {
        s.pctBps = bps;
        s.roundDown = roundDown;
        s.report = report;
    }

    /// @dev A fund that tracks `tracked`, plus `donation` sent to it directly (untracked).
    function _fund(Round33cShapeToken.Shape memory s, uint256 tracked, uint256 donation)
        internal
        returns (Round33cShapeToken token, InsuranceFund fund)
    {
        token = new Round33cShapeToken();
        fund = new InsuranceFund(address(token), ch);
        token.mint(address(fund), tracked);
        fund.sync();
        token.mint(address(fund), donation);
        token.setShape(s);
        assertEq(fund.totalReceived(), tracked);
        assertEq(token.balanceOf(address(fund)), tracked + donation);
    }
}

/// @notice Gas of a liquidation whose insurance draw drains a fund under a sender-surcharge quote
///         token (the payout does not go through whole, so it is sized by probes).
contract AuditFixesPart2Round33_66cGasTest is ReexpressedRound15SurchargeBase {
    uint128 internal constant ALICE_SIZE = 30e18;

    function _marketFeeBps() internal pure override returns (uint16) {
        return 0;
    }

    function _donate(uint256 amount) internal {
        usdc.mint(admin, amount * 102 / 100 + 1);
        vm.startPrank(admin);
        usdc.approve(address(insuranceFund), type(uint256).max);
        insuranceFund.donate(amount);
        vm.stopPrank();
    }

    function _setUpUnderwaterLong() internal {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(admin);
        vamm.resetReserves(INITIAL_ETH_PRICE, 10 * INITIAL_BASE_RESERVE);
        _deposit(alice, 4_300 * U);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, ALICE_SIZE, 0, block.timestamp);
        clearingHouse.addMargin(ETH_PERP, 1_000e18);
        vm.stopPrank();
        setOraclePrice(1_800e18);
        _deposit(bob, 100_000 * U);
        (uint256 x, uint256 y) = getReserves();
        uint128 bobSize = uint128(_sqrtBase((x * y / 1_800e18) * 1e18) - x);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, bobSize, 0, block.timestamp);
        assertTrue(isLiquidatable(alice));
    }

    /// @dev The fund holds 100 USDC, less than the loss: the draw drains it. Measured for the 2%
    ///      surcharge under OpenZeppelin 5's error (sized by probes) and, with the same balances, for
    ///      a token reporting its shortage only with its own message (shown by probes, then sized),
    ///      plus 7 units sent to the fund directly.
    function test_DrainingLiquidationGasWithASurchargeToken() public {
        _setUpUnderwaterLong();
        uint256 snap = vm.snapshotState();
        // baseline: a fund holding more than the draw and its surcharge pays it whole, without probes
        _donate(1_000_000 * U);
        uint256 gasWhole = _liquidateGas();
        vm.revertToState(snap);

        _donate(100 * U);
        snap = vm.snapshotState();

        uint256 gasReported = _liquidateGas();
        assertLt(_tracked(), 3 * U, "the fund was drained");
        vm.revertToState(snap);

        vm.etch(address(usdc), address(new Round33cOwnMessageToken()).code);
        usdc.mint(address(insuranceFund), 7);
        uint256 gasShown = _liquidateGas();
        assertLt(_tracked(), 3 * U, "the fund was drained");

        console.log("liquidation whose draw goes through whole:", gasWhole);
        console.log("draining liquidation, surcharge reported by OZ5 error:", gasReported);
        console.log("draining liquidation, surcharge shown by probes:", gasShown);
        // Probes + wipe-out EpochSnap cold SSTOREs stay strictly bounded relative to a whole draw.
        assertLt(gasReported, gasWhole + 250_000, "probes bounded");
        assertLt(gasShown, gasWhole + 250_000, "probes bounded");
    }

    function _liquidateGas() internal returns (uint256 used) {
        uint256 g = gasleft();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        used = g - gasleft();
    }
}
