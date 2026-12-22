// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";

/// @notice Finding 82: resetReserves cannot cut the depth of a balanced book with open interest
///         below MIN_RESET_DEPTH_OVER_OI times that open interest; keeping or deepening it stays allowed.
contract AuditFixesPart2Round32_82Test is BaseTest {
    uint128 internal constant SIZE = 20e18;

    function _balancedBook() internal {
        fundAndDeposit(alice, 50_000e18);
        fundAndDeposit(bob, 50_000e18);
        openWithMargin(alice, ETH_PERP, true, SIZE, 0, 5_000e18);
        openWithMargin(bob, ETH_PERP, false, SIZE, 0, 5_000e18);
        assertEq(vamm.totalLongOI(), vamm.totalShortOI(), "balanced book");
        vm.warp(vm.getBlockTimestamp() + vamm.RESET_COOLDOWN());
    }

    /// @dev Inverted PoC: any depth change while open interest is nonzero is refused ("OI open")
    function test_ResetToShallowDepthIsRefused() public {
        _balancedBook();
        uint256 mark = vamm.getMarkPrice();
        vm.prank(admin);
        vm.expectRevert(bytes("OI open"));
        vamm.resetReserves(mark, uint256(SIZE) + 1);

        uint256 floorDepth = uint256(SIZE) * vamm.MIN_RESET_DEPTH_OVER_OI();
        vm.prank(admin);
        vm.expectRevert(bytes("OI open"));
        vamm.resetReserves(mark, floorDepth - 1);
    }

    /// @dev Keeping the current depth with balanced OI passes; changing depth requires 0 OI
    function test_ResetAtOrAboveTheFloorPasses() public {
        _balancedBook();
        (uint256 base,) = vamm.getReserves();
        uint256 mark = vamm.getMarkPrice();
        vm.prank(admin);
        vamm.resetReserves(mark, base);
        (uint256 baseAfter,) = vamm.getReserves();
        assertEq(baseAfter, base);
    }

    /// @dev A shallow book with balanced OI can still be price-reset at its own depth, while depth
    ///      changes require 0 OI (DR-L035)
    function test_RescueOfAShallowBookIsNotBlocked() public {
        vm.warp(vm.getBlockTimestamp() + vamm.RESET_COOLDOWN());
        uint256 floorDepth = uint256(SIZE) * vamm.MIN_RESET_DEPTH_OVER_OI();
        uint256 mark = vamm.getMarkPrice();
        vm.prank(admin);
        vamm.resetReserves(mark, floorDepth);
        _balancedBook();
        // open interest grows to 30 a side: the depth is now below ten times it
        openWithMargin(alice, ETH_PERP, true, 10e18, 0, 2_000e18);
        openWithMargin(bob, ETH_PERP, false, 10e18, 0, 2_000e18);
        vm.warp(vm.getBlockTimestamp() + vamm.RESET_COOLDOWN());
        (uint256 base,) = vamm.getReserves();
        assertLt(base, vamm.totalShortOI() * vamm.MIN_RESET_DEPTH_OVER_OI());

        mark = vamm.getMarkPrice();
        vm.prank(admin);
        vm.expectRevert(bytes("OI open"));
        vamm.resetReserves(mark, base - 1);
        vm.prank(admin);
        vm.expectRevert(bytes("OI open"));
        vamm.resetReserves(mark, base + 50e18);
        vm.prank(admin);
        vamm.resetReserves(mark, base);
        (uint256 newBase,) = vamm.getReserves();
        assertEq(newBase, base);
    }

    /// @dev Without open interest any depth passes the check
    function test_EmptyBookCanBeResetToAnyDepth() public {
        vm.warp(vm.getBlockTimestamp() + vamm.RESET_COOLDOWN());
        uint256 mark = vamm.getMarkPrice();
        vm.prank(admin);
        vamm.resetReserves(mark, 100e18);
        (uint256 base,) = vamm.getReserves();
        assertEq(base, 100e18);
    }
}
