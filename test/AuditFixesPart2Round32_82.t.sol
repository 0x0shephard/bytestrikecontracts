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

    /// @dev Inverted PoC: a reset to just above open interest is refused
    function test_ResetToShallowDepthIsRefused() public {
        _balancedBook();
        uint256 mark = vamm.getMarkPrice();
        vm.prank(admin);
        vm.expectRevert(bytes("depth too shallow"));
        vamm.resetReserves(mark, uint256(SIZE) + 1);

        uint256 floorDepth = uint256(SIZE) * vamm.MIN_RESET_DEPTH_OVER_OI();
        vm.prank(admin);
        vm.expectRevert(bytes("depth too shallow"));
        vamm.resetReserves(mark, floorDepth - 1);
    }

    /// @dev Cutting depth to the multiple of open interest, keeping it, or deepening it passes
    function test_ResetAtOrAboveTheFloorPasses() public {
        _balancedBook();
        uint256 mark = vamm.getMarkPrice();
        uint256 floorDepth = uint256(SIZE) * vamm.MIN_RESET_DEPTH_OVER_OI();
        vm.prank(admin);
        vamm.resetReserves(mark, floorDepth);
        (uint256 base,) = vamm.getReserves();
        assertEq(base, floorDepth);
    }

    /// @dev A book whose open interest grew past a tenth of its depth can still be reset to its own
    ///      depth or deeper (a rescue), but not shallower
    function test_RescueOfAShallowBookIsNotBlocked() public {
        _balancedBook();
        uint256 floorDepth = uint256(SIZE) * vamm.MIN_RESET_DEPTH_OVER_OI();
        uint256 mark = vamm.getMarkPrice();
        vm.prank(admin);
        vamm.resetReserves(mark, floorDepth);
        // open interest grows to 30 a side: the depth is now below ten times it
        openWithMargin(alice, ETH_PERP, true, 10e18, 0, 2_000e18);
        openWithMargin(bob, ETH_PERP, false, 10e18, 0, 2_000e18);
        vm.warp(vm.getBlockTimestamp() + vamm.RESET_COOLDOWN());
        (uint256 base,) = vamm.getReserves();
        assertLt(base, vamm.totalShortOI() * vamm.MIN_RESET_DEPTH_OVER_OI());

        mark = vamm.getMarkPrice();
        vm.prank(admin);
        vm.expectRevert(bytes("depth too shallow"));
        vamm.resetReserves(mark, base - 1);
        vm.prank(admin);
        vamm.resetReserves(mark, base + 50e18);
        (uint256 newBase,) = vamm.getReserves();
        assertEq(newBase, base + 50e18);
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
