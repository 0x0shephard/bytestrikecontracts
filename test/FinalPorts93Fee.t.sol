// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FinalPortsSixDecimalBase} from "./FinalPorts.t.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";

/// #93: a tiny close on an under-backed account on a market with a trade fee. The fee's whole-unit
/// round-up used to fail the backing checks, so a few-wei close reverted InsufficientQuoteCollateral.
/// The check now runs on the trade before the fee, and the fee is still rounded up (#76, #88).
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

    /// alice's vault shares after closing `size`, with the market fee and with the fee set to 0. Shares,
    /// not balances: below a loss index of 1e27 a one-unit transfer can round to no balance change.
    function _sharesWithAndWithoutFee(uint128 size, uint256 times) internal returns (uint256 withFee, uint256 noFee) {
        uint256 snap = vm.snapshotState();
        for (uint256 i = 0; i < times; i++) {
            vm.prank(alice);
            clearingHouse.closePosition(M6, size, 0, block.timestamp);
        }
        withFee = vault.sharesOf(alice, address(usdc6));
        vm.revertToState(snap);
        IMarketRegistry.Market memory m = marketRegistry.getMarket(M6);
        vm.startPrank(admin);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(M6, 0, m.feeRouter, m.insuranceFund);
        vm.stopPrank();
        for (uint256 i = 0; i < times; i++) {
            vm.prank(alice);
            clearingHouse.closePosition(M6, size, 0, block.timestamp);
        }
        noFee = vault.sharesOf(alice, address(usdc6));
        vm.revertToState(snap);
    }

    function test_TinyCloseWithFeeOnUnderbackedAccountPasses() public {
        _underback();
        vm.prank(alice);
        clearingHouse.closePosition(M6, 3, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, M6).size, int256(2e18 - 3));
    }

    /// A tiny close of an under-backed account still pays the fee, rounded up.
    function test_TinyUnderbackedClosePaysTheFee() public {
        _underback();
        (uint256 withFee, uint256 noFee) = _sharesWithAndWithoutFee(3, 1);
        assertGt(noFee, withFee, "fee paid");
    }

    /// Splitting a close into tiny slices pays the fee on every slice.
    function test_SplitTinyClosesPayTheFee() public {
        _underback();
        (uint256 withFee1, uint256 noFee1) = _sharesWithAndWithoutFee(1e11, 1);
        (uint256 withFee10, uint256 noFee10) = _sharesWithAndWithoutFee(1e11, 10);
        assertGe(noFee10 - withFee10, 10 * (noFee1 - withFee1) - 10, "each slice pays");
        assertGt(noFee1, withFee1);
    }

    /// The amountLimit check and the collected fee agree on a tiny under-backed close.
    function test_TinyCloseWithAmountLimitPasses() public {
        _underback();
        vm.prank(alice);
        clearingHouse.closePosition(M6, 1e11, 1, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, M6).size, int256(2e18 - 1e11));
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
