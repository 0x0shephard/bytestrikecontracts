// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";

/// @notice The fund's reserve is tracked live; the lifetime counters only report and saturate, so
///         recycled inflows on a huge-supply token never make an inflow or a payout revert.
contract Round38Finding99Test is Test {
    address internal ch = makeAddr("clearinghouse");
    address internal donor = makeAddr("donor");

    MockERC20 internal token;
    InsuranceFund internal fund;

    uint256 internal constant CYCLE = 0.6e77;

    function setUp() public {
        token = new MockERC20("Huge", "HUGE", 77);
        fund = new InsuranceFund(address(token), ch);
        token.mint(donor, CYCLE + 10);
        vm.prank(donor);
        token.approve(address(fund), type(uint256).max);
    }

    function _cycle() internal {
        vm.prank(donor);
        fund.donate(CYCLE);
        vm.prank(ch);
        fund.payout(donor, CYCLE);
    }

    /// The auditor's case: two inflow-payout cycles of 0.6e77 took totalReceived past
    /// type(uint256).max and reverted with Panic(0x11) while the fund held nothing.
    function test_RecycledInflowsNeverOverflow() public {
        _cycle();
        _cycle();
        assertEq(fund.totalReceived(), type(uint256).max, "lifetime inflow counter saturates");
        assertEq(fund.trackedBalance(), 0, "live reserve is what is left");

        // every inflow path keeps working
        vm.prank(donor);
        fund.donate(CYCLE);
        assertEq(fund.trackedBalance(), CYCLE);
        vm.prank(donor);
        token.transfer(address(fund), 1);
        vm.prank(ch);
        assertEq(fund.onSurplusReceived(1), 1, "surplus still booked");
        assertEq(fund.trackedBalance(), CYCLE + 1);

        // payouts are sized by the live reserve, and the outflow counter saturates too
        vm.prank(ch);
        fund.payout(donor, CYCLE);
        _cycle();
        assertEq(fund.totalPaid(), type(uint256).max, "lifetime outflow counter saturates");
        assertEq(fund.trackedBalance(), 1);
        assertEq(token.balanceOf(address(fund)), 1);
    }

    function test_SyncStillBooksAfterSaturation() public {
        _cycle();
        _cycle();
        vm.prank(donor);
        token.transfer(address(fund), 5);
        assertEq(fund.sync(), 5);
        assertEq(fund.trackedBalance(), 5);
    }

    /// Below saturation the live reserve equals the counters' difference.
    function testFuzz_TrackedMatchesCountersBelowSaturation(uint96 a, uint96 b, uint96 c) public {
        token.mint(donor, uint256(a) + b + 1);
        vm.prank(donor);
        fund.donate(uint256(a) + 1);
        uint256 out = bound(b, 0, uint256(a) + 1);
        if (out > 0) {
            vm.prank(ch);
            fund.payout(donor, out);
        }
        if (c > 0 && c <= b) {
            vm.prank(donor);
            fund.donate(c);
        }
        assertEq(fund.trackedBalance(), fund.totalReceived() - fund.totalPaid());
        assertEq(fund.trackedBalance(), token.balanceOf(address(fund)));
    }
}

