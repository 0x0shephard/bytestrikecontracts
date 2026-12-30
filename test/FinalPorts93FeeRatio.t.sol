// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FinalPortsSixDecimalBase} from "./FinalPorts.t.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";

/// #93: an under-backed pure reduction may not lower the account's backing ratio, its trade fee
/// included. Only the fee's round-up to a whole quote unit is allowed for.
contract FinalPorts93FeeRatioTest is FinalPortsSixDecimalBase {
    function _underbackDeep() internal {
        vm.prank(alice);
        clearingHouse.openPosition(M6, true, 2e18, 0, block.timestamp);
        vm.roll(block.number + 1);
        // The position is deep in profit at the index, so it stays healthy while a socialized loss
        // leaves its balance backing only a few percent of its margin.
        MockOracle(marketRegistry.getMarket(M6).oracle).setPrice(2500e18);
        uint256 cut = vault.balanceOf(alice, address(usdc6)) - 8 * U6;
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc6), cut);
        assertFalse(clearingHouse.isLiquidatable(alice, M6), "healthy");
        assertLt(vault.balanceOf(alice, address(usdc6)) * 1e12, clearingHouse._totalReservedMargin(alice), "backed");
    }

    /// A reduction whose fee of several units would lower the backing ratio reverts.
    function test_FeeCannotLowerBackingRatioOfUnderbackedReduction() public {
        _underbackDeep();
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.InsufficientQuoteCollateral.selector);
        clearingHouse.closePosition(M6, 1e18, 0, block.timestamp);
    }
}
