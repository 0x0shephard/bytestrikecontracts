// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {BudgetedTransfer} from "../src/Libraries/BudgetedTransfer.sol";

/// @dev A token whose pause refuses every transfer, zero included, with its own error.
contract Round33bPausableToken is MockERC20 {
    error Paused();

    bool public paused;

    constructor() MockERC20("Pause", "PAU", 6) {}

    function setPaused(bool p) external {
        paused = p;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (paused && from != address(0) && to != address(0)) revert Paused();
        super._update(from, to, value);
    }
}

/// @dev A token with a per-transfer cap: any transfer above `maxTx` reverts with its own error,
///      whatever the sender's balance.
contract Round33bMaxTxToken is MockERC20 {
    error MaxTxExceeded();

    uint256 public maxTx = type(uint256).max;

    constructor() MockERC20("MaxTx", "MTX", 6) {}

    function setMaxTx(uint256 m) external {
        maxTx = m;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0) && value > maxTx) revert MaxTxExceeded();
        super._update(from, to, value);
    }
}

/// @dev A token of configurable shape: a flat and a percentage (rounded up) surcharge, charged to the
///      sender on top of the amount or deducted from what the recipient gets; optionally charged on
///      zero transfers, refusing zero transfers, reporting a shortage with its own message or by
///      returning false instead of OpenZeppelin's error; plus failures unrelated to the balance: a
///      per-transfer limit, a pause and a deny-listed recipient.
contract Round33bShapeToken is MockERC20 {
    struct Shape {
        uint256 flat;
        uint256 pctBps;
        bool onZero;
        bool refuseZero;
        bool recipientPays;
        bool opaque;
        bool returnFalse;
    }

    Shape internal shape;
    bool public paused;
    address public blocked;
    uint256 public maxTx = type(uint256).max;

    constructor() MockERC20("Shape", "SHP", 6) {}

    function setShape(Shape calldata s) external {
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

    function feeOf(uint256 value) public view returns (uint256 fee) {
        if (value == 0 && !shape.onZero) return 0;
        fee = shape.flat + (value * shape.pctBps + 9_999) / 10_000;
        if (shape.recipientPays && fee > value) fee = value;
    }

    /// @notice What a transfer of `value` costs its sender.
    function costOf(uint256 value) public view returns (uint256) {
        return shape.recipientPays ? value : value + feeOf(value);
    }

    function _fits(address from, uint256 value) internal view returns (bool) {
        return balanceOf(from) >= costOf(value);
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        if (shape.returnFalse && !_fits(msg.sender, value)) return false;
        return super.transfer(to, value);
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        if (shape.returnFalse && !_fits(from, value)) return false;
        return super.transferFrom(from, to, value);
    }

    function _update(address from, address to, uint256 value) internal override {
        bool moving = from != address(0) && to != address(0);
        if (moving) {
            require(!paused, "paused");
            require(to != blocked, "blocked");
            require(value <= maxTx, "max tx");
            require(!shape.refuseZero || value > 0, "zero transfer");
            if (shape.opaque) require(_fits(from, value), "cannot send");
        }
        super._update(from, to, value);
        if (moving) {
            uint256 fee = feeOf(value);
            if (fee != 0) super._update(shape.recipientPays ? to : from, address(0), fee);
        }
    }
}

/// @notice Finding 66, round 33 (second pass): a budgeted transfer sends less only when the holder is
///         shown to lack the tokens for the amount and its surcharge. A per-transfer limit, a pause
///         and a fund that refuses the router revert whatever the balance and the amount, and the fund
///         share is pulled through the fund's own checks; over every surcharge shape, balance, amount
///         and split nothing reverts for want of tokens where it can be shown, and nothing exceeds its
///         budget.
contract AuditFixesPart2Round33_66bTest is Test {
    uint256 internal constant U = 1e6;
    address internal ch = makeAddr("ch");
    address internal to = makeAddr("to");
    address internal donor = makeAddr("donor");
    address internal treasury = makeAddr("treasury");

    // ----------------------------------------------------------------- the four breaks, inverted

    /// @dev A per-transfer limit (100) is not a shortage: a fund holding 1,000 reverts a payout of 500
    ///      instead of paying nothing, and a payout within the limit goes through.
    function test_MaxTxLimitRevertsThePayoutInsteadOfPayingNothing() public {
        Round33bMaxTxToken token = new Round33bMaxTxToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 1_000 * U);
        token.approve(address(fund), type(uint256).max);
        fund.donate(1_000 * U);
        token.setMaxTx(100 * U);

        vm.prank(ch);
        vm.expectRevert(Round33bMaxTxToken.MaxTxExceeded.selector);
        fund.payout(to, 500 * U);
        assertEq(fund.totalPaid(), 0);

        vm.prank(ch);
        assertEq(fund.payout(to, 100 * U), 100 * U);
        assertEq(token.balanceOf(to), 100 * U);
    }

    /// @dev The same limit at a 100% split: both router hooks revert instead of keeping the fund's
    ///      share with the treasury.
    function test_MaxTxLimitRevertsTheRouterInsteadOfKeepingTheFundShare() public {
        Round33bMaxTxToken token = new Round33bMaxTxToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        FeeRouter router = new FeeRouter(address(token), address(fund), treasury, ch, 10_000, 10_000);
        fund.setFeeRouter(address(router), true);
        token.mint(address(router), 500 * U);
        token.setMaxTx(100 * U);

        vm.prank(ch);
        vm.expectRevert(Round33bMaxTxToken.MaxTxExceeded.selector);
        router.onTradeFee(500 * U);
        vm.prank(ch);
        vm.expectRevert(Round33bMaxTxToken.MaxTxExceeded.selector);
        router.onLiquidationPenalty(500 * U);
        assertEq(fund.totalReceived(), 0);

        // within the limit the whole share reaches the fund
        vm.prank(ch);
        router.onTradeFee(100 * U);
        assertEq(fund.totalReceived(), 100 * U);
    }

    /// @dev A fund that refuses the router ("IF: not router") reverts the routing: the probes pull
    ///      through the fund too, so its refusal is never read as the router lacking tokens.
    function test_FundRefusingTheRouterRevertsTheRouting() public {
        MockERC20 token = new MockERC20("USD", "USD", 6);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        FeeRouter router = new FeeRouter(address(token), address(fund), treasury, ch, 10_000, 10_000);
        assertFalse(fund.isRouter(address(router)));
        token.mint(address(router), 1_000 * U);

        vm.prank(ch);
        vm.expectRevert(bytes("IF: not router"));
        router.onTradeFee(1_000 * U);
        vm.prank(ch);
        vm.expectRevert(bytes("IF: not router"));
        router.onLiquidationPenalty(1);
        assertEq(token.balanceOf(address(router)), 1_000 * U);
    }

    /// @dev A pause reverts the vault's budgeted withdrawal even when the vault holds less than the
    ///      amount (100 for 300): a balance below the amount is no longer a shortage on its own.
    function test_PauseRevertsEvenWithTheBalanceBelowTheAmount() public {
        Round33bPausableToken token = new Round33bPausableToken();
        CollateralVault vault = new CollateralVault();
        // the test plays the ClearingHouse, which must name the vault (CollateralVault.setClearinghouse)
        vm.mockCall(address(this), abi.encodeWithSignature("vault()"), abi.encode(address(vault)));
        vault.setClearinghouse(address(this));
        token.mint(address(vault), 100);
        token.setPaused(true);

        vm.expectRevert(Round33bPausableToken.Paused.selector);
        vault.withdrawWithin(address(0), address(token), 300, treasury);
        vm.expectRevert(Round33bPausableToken.Paused.selector);
        vault.withdrawWithin(address(0), address(token), 100, treasury);

        // unpaused, a balance below the amount is a shortage the probes show: the 100 held go out
        token.setPaused(false);
        (uint256 received, uint256 debited) = vault.withdrawWithin(address(0), address(token), 300, treasury);
        assertEq(debited, 100);
        assertEq(received, 100);
    }

    // ----------------------------------------------------------------- what cannot be shown

    /// @dev A token that reports its shortage only by returning false, under a 100% surcharge: a fund
    ///      holding 150 cannot afford a payout of 100 (200). Measuring only half the amount (50,
    ///      costing 100) did not show it; the search up to the balance does (75 goes through costing
    ///      150, so the whole costs at least 175 > 150), and the payout pays the 75 that fit, as under
    ///      OpenZeppelin's error.
    function test_ShortageBeyondTheHalfProbeIsShown() public {
        Round33bShapeToken.Shape memory s;
        s.pctBps = 10_000;
        s.returnFalse = true;
        for (uint256 i = 0; i < 2; i++) {
            (Round33bShapeToken token, InsuranceFund fund) = _fundHolding(_unset(), 150);
            _sync(fund, token, 150);
            token.setShape(s);
            vm.prank(ch);
            uint256 paid = fund.payout(to, 100);
            assertEq(paid, 75, "75 at a cost of 150");
            assertEq(fund.totalPaid(), 150);
            assertEq(token.balanceOf(address(fund)), 0);
            s.returnFalse = false;
        }
    }

    // ----------------------------------------------------------------- fuzz

    struct Case {
        Round33bShapeToken.Shape s;
        uint8 mode; // 0 none, 1 per-transfer limit, 2 pause, 3 deny-listed recipient, 4 fund refusing router
        uint256 maxTx;
        uint256 balance;
        uint256 amount;
        uint16 splitBps;
    }

    /// @dev Every surcharge shape (flat, percentage, both, recipient-charged, charged or refused zero
    ///      transfers, OpenZeppelin error, own message, return false) x every failure unrelated to the
    ///      balance x balance x amount (above the balance too) x split, through InsuranceFund.payout,
    ///      CollateralVault.withdrawWithin and both FeeRouter hooks:
    ///      - nothing exceeds its budget, and what the fund tracks stays backed;
    ///      - with no other failure, nothing reverts unless the token reports its shortage only with its
    ///        own message or by returning false and the shortage is one the library documents as
    ///        unprovable;
    ///      - a pause, a deny-listed recipient and a fund refusing the router always revert; a
    ///        per-transfer limit below the amount reverts whenever the holder could afford the whole.
    function testFuzz_BudgetedTransfersSendLessOnlyForAShownShortage(
        uint256 flat,
        uint256 pctBps,
        uint8 flags,
        uint8 mode,
        uint256 maxTx,
        uint256 balance,
        uint256 amount,
        uint16 splitBps
    ) public {
        Case memory c;
        c.s.flat = bound(flat, 0, 300);
        c.s.pctBps = bound(pctBps, 0, 30_000);
        c.s.onZero = (flags & 1) != 0;
        c.s.recipientPays = (flags & 2) != 0;
        c.s.opaque = (flags & 4) != 0;
        c.s.returnFalse = (flags & 8) != 0;
        c.s.refuseZero = (flags & 16) != 0;
        if ((flags & 32) != 0) c.s.pctBps = 0;
        if ((flags & 64) != 0) c.s.flat = 0;
        c.mode = uint8(bound(mode, 0, 4));
        c.balance = bound(balance, 1, 400);
        c.amount = bound(amount, 1, 2 * c.balance);
        c.maxTx = bound(maxTx, 0, c.amount);
        c.splitBps = uint16(bound(splitBps, 1, 10_000));

        _checkPayout(c);
        _checkVault(c);
        _checkRouter(c);
    }

    function _checkPayout(Case memory c) internal {
        if (c.mode == 4) return;
        (Round33bShapeToken token, InsuranceFund fund) = _fundHolding(_unset(), c.balance);
        _sync(fund, token, c.balance);
        token.setShape(c.s);
        _arm(token, c, to);
        uint256 draw = c.amount > c.balance ? c.balance : c.amount;
        vm.prank(ch);
        try fund.payout(to, draw) returns (uint256 paid) {
            assertLe(paid, draw);
            assertLe(fund.totalPaid(), c.balance, "within the tracked balance");
            assertEq(c.balance - token.balanceOf(address(fund)), fund.totalPaid(), "booked what it lost");
            _assertNoUnrelatedFailure(token, c, c.balance, draw, paid);
        } catch {
            _assertRevertAllowed(token, c, c.balance, draw);
        }
    }

    function _checkVault(Case memory c) internal {
        if (c.mode == 4) return;
        Round33bShapeToken token = new Round33bShapeToken();
        CollateralVault vault = new CollateralVault();
        // the test plays the ClearingHouse, which must name the vault (CollateralVault.setClearinghouse)
        vm.mockCall(address(this), abi.encodeWithSignature("vault()"), abi.encode(address(vault)));
        vault.setClearinghouse(address(this));
        token.mint(address(vault), c.balance);
        token.setShape(c.s);
        _arm(token, c, to);
        try vault.withdrawWithin(address(0), address(token), c.amount, to) returns (uint256 received, uint256 debited) {
            assertLe(debited, c.amount, "within the budget");
            assertLe(received, debited);
            assertEq(c.balance - token.balanceOf(address(vault)), debited, "debit is the vault's loss");
            uint256 target = c.amount < c.balance ? c.amount : c.balance;
            _assertNoUnrelatedFailure(token, c, target, c.amount, c.s.recipientPays ? debited : received);
        } catch {
            _assertRevertAllowed(token, c, c.balance, c.amount);
        }
    }

    function _checkRouter(Case memory c) internal {
        Round33bShapeToken token = new Round33bShapeToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        FeeRouter router = new FeeRouter(address(token), address(fund), treasury, ch, c.splitBps, c.splitBps);
        if (c.mode != 4) fund.setFeeRouter(address(router), true);
        token.mint(address(router), c.balance);
        token.setShape(c.s);
        _arm(token, c, address(fund));
        uint256 fee = c.amount > c.balance ? c.balance : c.amount;
        uint256 share = fee * c.splitBps / 10_000;
        vm.prank(ch);
        try router.onTradeFee(c.amount) {
            assertGe(token.balanceOf(address(fund)), fund.totalReceived(), "fund backed");
            assertEq(c.balance - token.balanceOf(address(router)) >= fund.totalReceived(), true);
            uint256 sent = c.s.recipientPays ? c.balance - token.balanceOf(address(router)) : fund.totalReceived();
            // the pull and its surcharge may spend only the fee being routed (FeeRouter._payFund), so
            // the fee, not the router's balance, is what it may spend
            if (share != 0) _assertNoUnrelatedFailure(token, c, fee, share, sent);
            if (share != 0 && c.mode == 4) fail("a refusing fund must revert");
        } catch {
            if (c.mode == 4) return;
            _assertRevertAllowed(token, c, fee, share);
        }
    }

    function _arm(Round33bShapeToken token, Case memory c, address recipient) internal {
        if (c.mode == 1) token.setMaxTx(c.maxTx);
        else if (c.mode == 2) token.setPaused(true);
        else if (c.mode == 3) token.setBlocked(recipient);
    }

    /// @dev The call went through: no failure unrelated to the balance may have been hidden. A limit
    ///      must revert when it refuses a whole that fits what the holder may spend (`target`, the
    ///      smaller of its budget and balance) and the whole did not go out in parts (`sent`).
    function _assertNoUnrelatedFailure(
        Round33bShapeToken token,
        Case memory c,
        uint256 target,
        uint256 amount,
        uint256 sent
    ) internal {
        if (c.mode == 2 || c.mode == 3) fail("a pause or deny list must revert");
        // (a rest the recipient-side fee would deliver as nothing is kept, not sent into the fee)
        bool restDeliversNothing = c.s.recipientPays && sent < amount && token.feeOf(amount - sent) >= amount - sent;
        if (c.mode == 1 && amount > c.maxTx && target >= token.costOf(amount) && sent < amount && !restDeliversNothing) {
            fail("a per-transfer limit on an affordable amount must revert");
        }
    }

    /// @dev The call reverted: allowed for a failure unrelated to the balance, and for a shortage only
    ///      where the library documents it as unprovable (a token reporting it with its own message or
    ///      by returning false, and either not even one unit fits or the surcharge grows with the
    ///      amount).
    function _assertRevertAllowed(Round33bShapeToken token, Case memory c, uint256 held, uint256 amount)
        internal
    {
        if (c.mode == 2 || c.mode == 3) return;
        if (c.mode == 1 && amount > c.maxTx) return;
        // every remaining revert is a shortage of the whole
        assertLt(held, token.costOf(amount), "reverted although the whole was affordable");
        assertTrue(c.s.opaque || c.s.returnFalse, "a shortage the token reports must not revert");
        // (documented: a shortage the token does not name, under a surcharge that grows by more than
        // one unit per unit sent, reads as a refusal between the bounds)
        if (c.s.pctBps > 10_000) return;
        bool oneUnitFits = held >= token.costOf(1) && (c.mode != 1 || c.maxTx >= 1);
        if (amount > 1 && oneUnitFits && c.s.pctBps == 0 && !c.s.recipientPays) {
            fail("a flat surcharge measured on one unit shows the shortage");
        }
        if (oneUnitFits && held < amount) {
            // (documented: under a surcharge rounded up, the unit right above the largest amount that
            // fits cannot be told from a cap when that amount costs less than the balance, e.g. 72 of a
            // balance of 94 at 28.8% costs 93, so 73 may cost 94; it reverts rather than keep the unit)
            uint256 f = held;
            while (f > 0 && token.costOf(f) > held) f--;
            if (f + 1 < amount && token.costOf(f) < held) return;
            fail("a balance below the amount is shown once one unit moves");
        }
    }

    // ----------------------------------------------------------------- helpers

    function _unset() internal pure returns (Round33bShapeToken.Shape memory s) {}

    /// @dev A fund that holds and tracks `amount` (minted to it, then synced by the owner).
    function _fundHolding(Round33bShapeToken.Shape memory s, uint256 amount)
        internal
        returns (Round33bShapeToken token, InsuranceFund fund)
    {
        token = new Round33bShapeToken();
        fund = new InsuranceFund(address(token), ch);
        token.setShape(s);
        token.mint(address(fund), amount);
    }

    function _sync(InsuranceFund fund, Round33bShapeToken token, uint256 amount) internal {
        fund.sync();
        assertEq(fund.totalReceived(), amount);
        assertEq(token.balanceOf(address(fund)), amount);
    }
}
