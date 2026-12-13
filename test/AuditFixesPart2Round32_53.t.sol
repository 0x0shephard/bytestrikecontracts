// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";

/// @notice Finding 53, round 32: resetReserves bounds its step by the index read at execution, so a
///         target fixed before the call can only move the mark toward the live index, never past or
///         away from it.
contract AuditFixesPart2Round32_53Test is BaseTest {
    uint128 internal constant SIZE = 20e18;

    function _absDiff(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a - b : b - a;
    }

    function _balancedBook() internal {
        fundAndDeposit(alice, 50_000e18);
        fundAndDeposit(bob, 50_000e18);
        openWithMargin(alice, ETH_PERP, true, SIZE, 0, 5_000e18);
        openWithMargin(bob, ETH_PERP, false, SIZE, 0, 5_000e18);
        assertEq(vamm.totalLongOI(), vamm.totalShortOI(), "balanced book");
        vm.warp(vm.getBlockTimestamp() + vamm.RESET_COOLDOWN());
    }

    /// @dev Inverted PoC: a stale target above the mark with the live index below it moves nothing
    function test_StaleTargetCannotMoveTheMarkAwayFromTheIndex() public {
        _balancedBook();
        uint256 staleTarget = INITIAL_ETH_PRICE * 11 / 10;
        oracle.setPrice(INITIAL_ETH_PRICE * 95 / 100);
        uint256 liveIndex = oracle.getPrice();
        uint256 markBefore = vamm.getMarkPrice();
        (uint256 baseReserve,) = vamm.getReserves();

        vm.prank(admin);
        vamm.resetReserves(staleTarget, baseReserve);
        uint256 markAfter = vamm.getMarkPrice();
        assertLe(markAfter, markBefore, "mark not moved up");
        assertLe(_absDiff(markAfter, liveIndex), _absDiff(markBefore, liveIndex), "gap to the index did not grow");
    }

    /// @dev A target past the index stops at the index
    function test_TargetPastTheIndexStopsAtTheIndex() public {
        _balancedBook();
        uint256 markBefore = vamm.getMarkPrice();
        uint256 index = markBefore * 104 / 100;
        oracle.setPrice(index);
        (uint256 baseReserve,) = vamm.getReserves();
        vm.prank(admin);
        vamm.resetReserves(markBefore * 11 / 10, baseReserve);
        uint256 markAfter = vamm.getMarkPrice();
        assertGt(markAfter, markBefore, "moved toward the index");
        assertLe(markAfter, index, "not past the index");
        assertApproxEqAbs(markAfter, index, 1e6);
    }

    /// @dev Passing the index itself still steps at most 10% toward it
    function test_IndexTargetStepsTenPercent() public {
        _balancedBook();
        uint256 markBefore = vamm.getMarkPrice();
        oracle.setPrice(markBefore * 2);
        (uint256 baseReserve,) = vamm.getReserves();
        vm.prank(admin);
        vamm.resetReserves(markBefore * 2, baseReserve);
        assertApproxEqAbs(vamm.getMarkPrice(), markBefore * 11 / 10, 1e6);
    }

    /// @dev While the index cannot be read, a reset keeps the mark and only changes depth
    function test_UnreadableIndexKeepsTheMark() public {
        _balancedBook();
        uint256 markBefore = vamm.getMarkPrice();
        (uint256 baseReserve,) = vamm.getReserves();
        vm.mockCallRevert(address(oracle), abi.encodeWithSignature("getPrice()"), "down");
        vm.prank(admin);
        vamm.resetReserves(markBefore * 11 / 10, baseReserve * 2);
        vm.clearMockedCalls();
        assertApproxEqAbs(vamm.getMarkPrice(), markBefore, 1);
        (uint256 newBase,) = vamm.getReserves();
        assertEq(newBase, baseReserve * 2);
    }
}
