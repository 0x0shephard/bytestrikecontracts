// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FinalPortsSixDecimalBase} from "./FinalPorts.t.sol";

/// #93: a tiny close on an under-backed account on a market with a trade fee. The fee's whole-unit
/// round-up used to fail the backing checks, so a few-wei close reverted InsufficientQuoteCollateral.
contract FinalPorts93FeeTest is FinalPortsSixDecimalBase {
    function _underback() internal {
        vm.prank(alice);
        clearingHouse.openPosition(M6, true, 2e18, 0, block.timestamp);
        vm.roll(block.number + 1);
        // A socialized loss on USDC6 (only alice holds it) leaves her balance below her reserved margin.
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc6), 49_670 * U6);
        assertFalse(clearingHouse.isLiquidatable(alice, M6), "healthy");
        assertFalse(vault.wipedOut(address(usdc6)), "not wiped");
        assertLt(vault.balanceOf(alice, address(usdc6)) * 1e12, clearingHouse.getPosition(alice, M6).margin, "underbacked");
    }

    function test_TinyCloseWithFeeOnUnderbackedAccountPasses() public {
        _underback();
        vm.prank(alice);
        clearingHouse.closePosition(M6, 3, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, M6).size, int256(2e18 - 3));
    }

    function test_EveryCloseSizeWithFeeOnUnderbackedAccountPasses() public {
        _underback();
        uint128[8] memory sizes = [uint128(1), 1e6, 1e9, 1e11, 1e13, 1e15, 1e18, 2e18];
        for (uint256 i = 0; i < sizes.length; i++) {
            uint256 snap = vm.snapshotState();
            vm.prank(alice);
            clearingHouse.closePosition(M6, sizes[i], 0, block.timestamp);
            assertEq(clearingHouse.getPosition(alice, M6).size, int256(2e18) - int256(uint256(sizes[i])));
            vm.revertToState(snap);
        }
    }

    /// The rounded-down fee is still charged on a close large enough to owe whole units.
    function test_UnderbackedCloseStillPaysTheFee() public {
        _underback();
        uint256 routerBefore = vault.balanceOf(address(router6), address(usdc6))
            + usdc6.balanceOf(address(router6)) + usdc6.balanceOf(address(fund6))
            + usdc6.balanceOf(treasury);
        vm.prank(alice);
        clearingHouse.closePosition(M6, 1e18, 0, block.timestamp);
        uint256 routerAfter = vault.balanceOf(address(router6), address(usdc6))
            + usdc6.balanceOf(address(router6)) + usdc6.balanceOf(address(fund6))
            + usdc6.balanceOf(treasury);
        assertGt(routerAfter, routerBefore, "fee charged");
    }

    /// A healthy (fully backed) account still pays the rounded-up fee: a 3-wei close costs one unit.
    function test_BackedTinyCloseRoundsFeeUp() public {
        vm.prank(alice);
        clearingHouse.openPosition(M6, true, 2e18, 0, block.timestamp);
        vm.roll(block.number + 1);
        uint256 balBefore = vault.balanceOf(alice, address(usdc6));
        vm.prank(alice);
        clearingHouse.closePosition(M6, 3, 0, block.timestamp);
        assertGe(balBefore - vault.balanceOf(alice, address(usdc6)), 1, "one unit fee");
    }
}
