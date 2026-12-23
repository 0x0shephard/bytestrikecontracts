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
        vm.expectRevert(bytes("target clamped to mark"));
        vamm.resetReserves(staleTarget, baseReserve);
        uint256 markAfter = vamm.getMarkPrice();
        assertEq(markAfter, markBefore, "mark unchanged");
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

    /// @dev While the index cannot be read, a reset keeps the mark and (with 0 OI) changes depth
    function test_UnreadableIndexKeepsTheMark() public {
        vm.warp(vm.getBlockTimestamp() + vamm.RESET_COOLDOWN());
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

    /// @dev Moves the mark to a price that no round depth represents exactly, with no open interest.
    function _oddMark() internal returns (uint256 mark) {
        oracle.setPrice(INITIAL_ETH_PRICE * 10_123 / 10_000 + 7);
        vm.warp(vm.getBlockTimestamp() + vamm.RESET_COOLDOWN());
        uint256 index = oracle.getPrice();
        vm.prank(admin);
        vamm.resetReserves(index, INITIAL_BASE_RESERVE);
        mark = vamm.getMarkPrice();
        assertEq(mark, index, "exact at a whole-unit depth");
        vm.warp(vm.getBlockTimestamp() + vamm.RESET_COOLDOWN());
    }

    /// @dev A depth-only reset (target at the mark) keeps the mark exactly, at an odd depth too
    function test_DepthOnlyResetKeepsTheMarkExactly() public {
        uint256 mark = _oddMark();
        vm.prank(admin);
        vamm.resetReserves(mark, INITIAL_BASE_RESERVE * 3 + 12_345);
        assertEq(vamm.getMarkPrice(), mark, "mark kept to the wei");
    }

    /// @dev At a sub-unit depth no quote reserve gives the mark exactly; the reset reverts instead of
    ///      leaving a mark outside [mark, index] (it would have rounded the mark down by up to 1e18/X)
    function test_TinyDepthCannotLeaveTheBand() public {
        uint256 mark = _oddMark();
        vm.mockCallRevert(address(oracle), abi.encodeWithSignature("getPrice()"), "down");
        vm.prank(admin);
        vm.expectRevert("depth cannot hold the price");
        vamm.resetReserves(mark, 3);
        vm.clearMockedCalls();
        assertEq(vamm.getMarkPrice(), mark);
    }

    /// @dev Whatever the depth, index and target, a reset that succeeds leaves the mark in
    ///      [min(mark, index), max(mark, index)] and within 10% of the mark, exactly
    function testFuzz_ResetEndsBetweenMarkAndIndex(uint256 depth, uint256 indexBps, uint256 target) public {
        uint256 mark = _oddMark();
        depth = bound(depth, 1, 1e22);
        uint256 index = mark * bound(indexBps, 8_000, 12_000) / 10_000 + (depth % 997);
        target = bound(target, 1, mark * 3);
        oracle.setPrice(index);
        vm.prank(admin);
        try vamm.resetReserves(target, depth) {
            uint256 m = vamm.getMarkPrice();
            assertGe(m, mark < index ? mark : index, "not below the band");
            assertLe(m, mark > index ? mark : index, "not above the band");
            assertLe(_absDiff(m, mark), mark * 1000 / 10_000, "within the step");
        } catch {}
    }
}
