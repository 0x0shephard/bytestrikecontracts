// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {FeeRouter} from "../src/FeeRouter.sol";

/// @dev An OpenZeppelin 4.x style token (reverts with 4.x's message), used as a reward token.
contract Round33dReward4 {
    mapping(address => uint256) public balanceOf;
    bool public ownMessage;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function setOwnMessage(bool b) external {
        ownMessage = b;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        if (ownMessage) require(balanceOf[msg.sender] >= a, "REWARD: pool empty");
        else require(balanceOf[msg.sender] >= a, "ERC20: transfer amount exceeds balance");
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }
}

/// @dev A quote token that pays its recipients a reward of 1% plus `base` in another (4.x) token, out of
///      a pool the token contract holds. An empty pool reverts with "ERC20: transfer amount exceeds
///      balance" about the pool's balance, not the sender's.
contract Round33dRewardingToken is MockERC20 {
    Round33dReward4 public immutable reward;
    uint256 public immutable base;

    constructor(Round33dReward4 r, uint256 base_) MockERC20("Rew", "REW", 6) {
        reward = r;
        base = base_;
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        uint256 r = value / 100 + base;
        if (from != address(0) && to != address(0) && r != 0) reward.transfer(to, r);
    }
}

/// @dev 1% (rounded up) sender surcharge, OpenZeppelin 5's shortage error, and a deny list on the
///      recipient checked after the move (an after-transfer hook).
contract Round33dDenyAfterToken is MockERC20 {
    address public blocked;

    constructor() MockERC20("Deny", "DNY", 6) {}

    function setBlocked(address b) external {
        blocked = b;
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (from != address(0) && to != address(0)) {
            super._update(from, address(0), (value + 99) / 100);
            require(to != blocked, "DNY: blocked");
        }
    }
}

/// @dev 1% (rounded down) sender surcharge with its own shortage message.
contract Round33dFloorOwnToken is MockERC20 {
    constructor() MockERC20("Floor", "FLR", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            require(balanceOf(from) >= value + value / 100, "FLR: low balance");
        }
        super._update(from, to, value);
        if (from != address(0) && to != address(0) && value / 100 != 0) super._update(from, address(0), value / 100);
    }
}

/// @dev Minimum transfer of 10 (zero refused), flat 2-unit sender surcharge, own shortage message; a
///      pause and a deny list checked before anything else.
contract Round33dMinFlatToken is MockERC20 {
    bool public paused;
    address public blocked;

    constructor() MockERC20("Min", "MIN", 6) {}

    function setPaused(bool p) external {
        paused = p;
    }

    function setBlocked(address b) external {
        blocked = b;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            require(!paused, "MIN: paused");
            require(to != blocked, "MIN: blocked");
            require(value >= 10, "MIN: below minimum");
            require(balanceOf(from) >= value + 2, "MIN: low balance");
        }
        super._update(from, to, value);
        if (from != address(0) && to != address(0)) super._update(from, address(0), 2);
    }
}

/// @notice Finding 66, round 33 (fourth pass): a recognised message is only a hint, so a token failing
///         with OpenZeppelin 4.x's message about another account's balance, or reporting a shortage
///         before a deny list it checks after the move, reverts instead of paying less; and a draining
///         insurance payout can no longer be made to revert by tokens donated or sent to the fund.
contract AuditFixesPart2Round33_66dTest is Test {
    address internal ch = makeAddr("ch");
    address internal vaultAddr = makeAddr("vault");
    address internal treasury = makeAddr("treasury");
    address internal griefer = makeAddr("griefer");

    bytes internal constant OZ4 = abi.encodeWithSignature("Error(string)", "ERC20: transfer amount exceeds balance");

    // ----------------------------------------------------------------- 4.x message about another account

    /// @dev The token's reward pool is empty, so every transfer fails with 4.x's message about the
    ///      pool. A fund holding and tracking 1,000 reverts a payout of 500 with that message instead
    ///      of paying nothing, exactly as it does when the same failure uses any other message.
    function test_ForeignOz4MessageRevertsAnAffordablePayout() public {
        Round33dReward4 reward = new Round33dReward4();
        Round33dRewardingToken token = new Round33dRewardingToken(reward, 1);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        reward.mint(address(token), 11);
        token.mint(address(this), 1_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(1_000);
        assertEq(reward.balanceOf(address(token)), 0);

        vm.prank(ch);
        vm.expectRevert(OZ4);
        fund.payout(vaultAddr, 500);
        // a draining payout too
        vm.prank(ch);
        vm.expectRevert(OZ4);
        fund.payout(vaultAddr, 1_000);

        reward.setOwnMessage(true);
        vm.prank(ch);
        vm.expectRevert(bytes("REWARD: pool empty"));
        fund.payout(vaultAddr, 500);
        assertEq(fund.totalPaid(), 0);
        assertEq(token.balanceOf(address(fund)), 1_000);
    }

    /// @dev The pool covers rewards of up to 3, so transfers of up to 399 go through. A payout of 500
    ///      from a fund holding 1,000 is not short: no move shows the whole not to fit, so it must go
    ///      out whole. It does, in three parts (399, then 99 and 2, which carry no reward), so nothing
    ///      is underpaid. With the pool at 2 units, three parts cannot deliver the whole and the payout
    ///      reverts with the token's message instead of paying what goes through.
    function test_ForeignOz4MessageDoesNotUnderpayAnAffordablePayout() public {
        Round33dReward4 reward = new Round33dReward4();
        Round33dRewardingToken token = new Round33dRewardingToken(reward, 0);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        reward.mint(address(token), 13);
        token.mint(address(this), 1_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(1_000);

        uint256 snap = vm.snapshotState();
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 500), 500, "whole, in parts");
        assertEq(fund.totalPaid(), 500);
        assertEq(token.balanceOf(vaultAddr), 500);
        vm.revertToState(snap);

        // a pool of 2 units covers one transfer of up to 299, then only transfers below 100 (no
        // reward): three parts cannot deliver 500
        vm.prank(address(token));
        reward.transfer(address(1), 1);
        vm.prank(ch);
        vm.expectRevert(OZ4);
        fund.payout(vaultAddr, 500);
        assertEq(fund.totalPaid(), 0);
        assertEq(token.balanceOf(address(fund)), 1_000);
    }

    /// @dev The same failure on the router at a 100% split: the fee routing reverts instead of keeping
    ///      the fund's whole share with the treasury.
    function test_ForeignOz4MessageRevertsTheRouterInsteadOfKeepingTheFundShare() public {
        Round33dReward4 reward = new Round33dReward4();
        Round33dRewardingToken token = new Round33dRewardingToken(reward, 1);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        FeeRouter router = new FeeRouter(address(token), address(fund), treasury, ch, 10_000, 10_000);
        fund.setFeeRouter(address(router), true);
        token.mint(address(router), 1_000);

        vm.prank(ch);
        vm.expectRevert(OZ4);
        router.onTradeFee(1_000);
        assertEq(fund.totalReceived(), 0);
        assertEq(token.balanceOf(address(router)), 1_000);

        reward.mint(address(token), 11);
        vm.prank(ch);
        router.onTradeFee(1_000);
        assertEq(fund.totalReceived(), 1_000);
    }

    // ----------------------------------------------------------------- deny list after the move

    /// @dev OpenZeppelin 5's error about the fund is reported (by the surcharge burn) before a deny list
    ///      the token checks after the move. An affordable payout reverts with the deny list; a
    ///      draining one, where no smaller move to the vault goes through, now reverts too (with the
    ///      original error) instead of paying nothing. Off the deny list it pays 990.
    function test_ShortageReportedBeforeADenyListStillReverts() public {
        Round33dDenyAfterToken token = new Round33dDenyAfterToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 2_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(1_000);
        token.setBlocked(vaultAddr);

        vm.prank(ch);
        vm.expectRevert(bytes("DNY: blocked"));
        fund.payout(vaultAddr, 500);

        vm.prank(ch);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, address(fund), 0, 10)
        );
        fund.payout(vaultAddr, 1_000);
        assertEq(fund.totalPaid(), 0);
        assertEq(token.balanceOf(address(fund)), 1_000);

        token.setBlocked(address(0));
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 1_000), 990);
        assertEq(fund.totalPaid(), 1_000);
    }

    // ----------------------------------------------------------------- donations shaped at (a) and (b)

    /// @dev 1% surcharge rounded down, own message. A griefer makes the tracked balance T a multiple of
    ///      100 and sends T/100 - 1 directly, so the fund holds exactly the cost of T - 1 and one unit
    ///      less than the cost of T. The draining payout of T no longer reverts: the move of T - 1
    ///      shows a surcharge that puts T above the tracked balance, so T could not be sent within the
    ///      budget whatever made it fail, and the fund pays 1,288 at a cost of exactly 1,300, as it
    ///      does without the griefer's transfer. The same holds for every T and every amount sent.
    function test_DonationsCannotForceARevertingDrainingPayoutCaseB() public {
        Round33dFloorOwnToken token = new Round33dFloorOwnToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 10_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(1_234);

        token.mint(griefer, 1_000);
        vm.startPrank(griefer);
        token.approve(address(fund), type(uint256).max);
        fund.donate(66);
        token.transfer(address(fund), 12);
        vm.stopPrank();
        uint256 t = fund.totalReceived() - fund.totalPaid();
        assertEq(t, 1_300);
        assertEq(token.balanceOf(address(fund)), 1_312);

        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, t), 1_288);
        assertEq(fund.totalPaid(), 1_300);
        assertEq(token.balanceOf(vaultAddr), 1_288);
        assertEq(token.balanceOf(address(fund)), 12, "only the untracked transfer is left");
    }

    /// @dev The same band for tracked balances of 100 to 2,000 and every amount sent directly up to
    ///      the cost of the whole: the draining payout never reverts and pays at least the largest
    ///      amount whose cost fits the tracked balance (at 100, where the surcharge of every smaller
    ///      amount is zero, 99 and 1 deliver all 100).
    function test_DonationsCannotForceCaseBForAnyBalance() public {
        for (uint256 t = 100; t <= 2_000; t += 100) {
            for (uint256 extra = 0; extra <= t / 100; extra++) {
                Round33dFloorOwnToken token = new Round33dFloorOwnToken();
                InsuranceFund fund = new InsuranceFund(address(token), ch);
                token.mint(address(fund), t);
                fund.sync();
                token.mint(address(fund), extra);
                uint256 fit = t;
                while (fit + fit / 100 > t) fit--;
                vm.prank(ch);
                uint256 paid = fund.payout(vaultAddr, t);
                // at least the largest single amount that fits; two parts may deliver more
                assertGe(paid, fit);
                assertLe(fund.totalPaid(), t);
            }
        }
    }

    /// @dev Minimum transfer 10, flat surcharge 2, own message: a griefer donates 10 to an empty fund,
    ///      which then holds tokens it cannot send at all (10 costs 12). No transfer of any size goes
    ///      through and no failure names the fund short, so nothing tells this fund from a paused token
    ///      and the draining payout reverts with the whole's failure (the documented residual: anyone
    ///      undoes it by donating the 2 units the fund lacks). A pause and a deny-listed vault revert
    ///      the same fund with their own reason, and a payout of 5, below the token's minimum, reverts
    ///      as it does for a fund holding 1,000.
    function test_DustDonationRevertsUntilTheFundCanSend() public {
        Round33dMinFlatToken token = new Round33dMinFlatToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(griefer, 12);
        vm.startPrank(griefer);
        token.approve(address(fund), type(uint256).max);
        fund.donate(10);
        vm.stopPrank();

        vm.prank(ch);
        vm.expectRevert(bytes("MIN: low balance"));
        fund.payout(vaultAddr, 10);
        assertEq(fund.totalPaid(), 0);
        assertEq(token.balanceOf(address(fund)), 10);

        token.setPaused(true);
        vm.prank(ch);
        vm.expectRevert(bytes("MIN: paused"));
        fund.payout(vaultAddr, 10);
        token.setPaused(false);

        token.setBlocked(vaultAddr);
        vm.prank(ch);
        vm.expectRevert(bytes("MIN: blocked"));
        fund.payout(vaultAddr, 10);
        token.setBlocked(address(0));

        vm.prank(ch);
        vm.expectRevert(bytes("MIN: below minimum"));
        fund.payout(vaultAddr, 5);

        // two more units (booked by the owner) make the fund able to pay: 10 at a cost of 12
        token.mint(address(fund), 2);
        fund.sync();
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 12), 10);
        assertEq(fund.totalPaid(), 12);

        // a fund holding 1,000 reverts a payout of 5 the same way: the token refuses it whatever the
        // balance
        token.mint(address(fund), 1_000);
        fund.sync();
        vm.prank(ch);
        vm.expectRevert(bytes("MIN: below minimum"));
        fund.payout(vaultAddr, 5);
    }

    // ----------------------------------------------------------------- fuzz: shaped donations

    /// @dev Case (b) shapes: a percentage surcharge (rounded down, so zero on small amounts) with its
    ///      own message, any tracked balance and any amount sent directly, including the band between
    ///      the cost of the largest amount that fits and the cost of the whole. The draining payout
    ///      never reverts, stays within the tracked balance and pays the largest amount that fits it
    ///      in at most two parts.
    function testFuzz_DonationsCannotForceARevertingDrainingPayout(uint256 bps, uint256 t, uint256 extra) public {
        bps = bound(bps, 1, 5_000);
        t = bound(t, 1, 100_000);
        Round33dPctOwnToken token = new Round33dPctOwnToken(bps);
        // shape the untracked amount around the band [cost(t) - surcharge(t - 1) - 1, cost(t))
        uint256 band = token.costOf(t) - t;
        extra = bound(extra, 0, band + 2);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(fund), t);
        fund.sync();
        token.mint(address(fund), extra);
        uint256 fit = _largestFit(token, t);
        vm.prank(ch);
        uint256 paid = fund.payout(vaultAddr, t);
        assertLe(fund.totalPaid(), t, "within the tracked balance");
        assertEq(t + extra - token.balanceOf(address(fund)), fund.totalPaid(), "booked what it lost");
        if (fit != 0) assertGe(paid, fit, "pays at least the largest amount that fits");
    }

    /// @dev Case (a) shapes: a minimum transfer and a flat surcharge with its own message, a tracked
    ///      balance below and above what the token lets the fund send, and any amount sent directly.
    ///      The draining payout never reverts once something the token takes fits the tracked balance
    ///      (it then pays something); when nothing does, it pays nothing or reverts, never paying more
    ///      than the tracked balance covers.
    function testFuzz_DustDonationsCannotForceARevertingDrainingPayout(
        uint256 minT,
        uint256 flat,
        uint256 t,
        uint256 extra
    ) public {
        minT = bound(minT, 2, 1_000);
        flat = bound(flat, 0, 100);
        t = bound(t, 1, 3 * minT + flat);
        extra = bound(extra, 0, minT + flat);
        Round33dMinFlatOwnToken token = new Round33dMinFlatOwnToken(minT, flat);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(fund), t);
        fund.sync();
        token.mint(address(fund), extra);
        if (t < minT) {
            // a payout below the token's minimum is refused whatever the balance
            vm.prank(ch);
            vm.expectRevert(bytes("MF: below minimum"));
            fund.payout(vaultAddr, t);
            return;
        }
        vm.prank(ch);
        try fund.payout(vaultAddr, t) returns (uint256 paid) {
            assertLe(fund.totalPaid(), t);
            assertEq(t + extra - token.balanceOf(address(fund)), fund.totalPaid());
            if (minT + flat <= t) assertGt(paid, 0, "something the token takes fits");
            else assertEq(paid, 0);
        } catch {
            assertGt(minT + flat, t, "reverted although something the token takes fits");
        }
    }

    function _largestFit(Round33dPctOwnToken token, uint256 budget) internal view returns (uint256 y) {
        y = budget;
        while (y > 0 && token.costOf(y) > budget) y--;
    }
}

/// @dev Percentage sender surcharge rounded down, own shortage message.
contract Round33dPctOwnToken is MockERC20 {
    uint256 public immutable bps;

    constructor(uint256 bps_) MockERC20("Pct", "PCT", 6) {
        bps = bps_;
    }

    function costOf(uint256 value) public view returns (uint256) {
        return value + value * bps / 10_000;
    }

    function _update(address from, address to, uint256 value) internal override {
        bool moving = from != address(0) && to != address(0);
        if (moving) require(balanceOf(from) >= costOf(value), "PCT: low balance");
        super._update(from, to, value);
        uint256 fee = value * bps / 10_000;
        if (moving && fee != 0) super._update(from, address(0), fee);
    }
}

/// @dev A minimum transfer (zero refused) and a flat sender surcharge, own shortage message.
contract Round33dMinFlatOwnToken is MockERC20 {
    uint256 public immutable minT;
    uint256 public immutable flat;

    constructor(uint256 minT_, uint256 flat_) MockERC20("MinFlat", "MF", 6) {
        minT = minT_;
        flat = flat_;
    }

    function _update(address from, address to, uint256 value) internal override {
        bool moving = from != address(0) && to != address(0);
        if (moving) {
            require(value >= minT, "MF: below minimum");
            require(balanceOf(from) >= value + flat, "MF: low balance");
        }
        super._update(from, to, value);
        if (moving && flat != 0) super._update(from, address(0), flat);
    }
}
