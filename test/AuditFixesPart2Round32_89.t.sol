// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";

/// @notice Finding 89: openPosition and closePosition take a deadline, after which the trade reverts
///         instead of executing against an index the trader never saw.
contract AuditFixesPart2Round32_89Test is BaseTest {
    uint128 internal constant SIZE = 1e18;

    function setUp() public override {
        super.setUp();
        fundAndDeposit(alice, 20_000e18);
    }

    function test_OpenAfterDeadlineReverts() public {
        uint256 deadline = vm.getBlockTimestamp() + 60;
        vm.warp(deadline + 1);
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.DeadlineExpired.selector);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, deadline);
    }

    function test_OpenAtDeadlineExecutes() public {
        uint256 deadline = vm.getBlockTimestamp() + 60;
        vm.warp(deadline);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, deadline);
        assertEq(getPosition(alice).size, int256(uint256(SIZE)));
    }

    function test_CloseAfterDeadlineReverts() public {
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, vm.getBlockTimestamp());
        uint256 deadline = vm.getBlockTimestamp() + 60;
        vm.warp(deadline + 1);
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.DeadlineExpired.selector);
        clearingHouse.closePosition(ETH_PERP, SIZE, 0, deadline);
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, SIZE, 0, vm.getBlockTimestamp());
        assertEq(getPosition(alice).size, 0);
    }

    /// @dev An expired open moves nothing.
    function test_ExpiredOpenChangesNothing() public {
        uint256 deadline = vm.getBlockTimestamp();
        vm.warp(deadline + 1);
        uint256 balance = getCollateralBalance(alice);
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.DeadlineExpired.selector);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, deadline);
        assertEq(getCollateralBalance(alice), balance);
    }
}
