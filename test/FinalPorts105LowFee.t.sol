// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";

/// #105: the block lock's normalized volume divides a liquidation's fill by the base reserve just
/// before it, which already includes a same-block front-run. On a market with a fee below 20 bps the
/// lock trips at half the fee's share of that reserve, so a sandwich around a liquidation just under
/// the fee's share is locked out of its back-run.
contract FinalPorts105LowFeeTest is BaseTest {
    /// forge-config: default.isolate = true
    function test_SandwichJustUnderTheFeeShareIsLocked() public {
        fundAndDeposit(alice, 1_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1.0099e18, 0, block.timestamp);
        vm.roll(block.number + 1);
        setOraclePrice(1930e18);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "victim liquidatable");

        // Same block: a 15 ETH front-run, then a liquidation of 1.0099 ETH, just under 0.1%
        // (TRADE_FEE_BPS) of the reserve after the front-run.
        fundAndDeposit(bob, 100_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 15e18, 0, block.timestamp);
        (uint256 preX,) = vamm.getReserves();
        assertLt(1.0099e18, preX * TRADE_FEE_BPS / 10_000, "fill not under the fee share");
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 1.0099e18, 0);

        vm.prank(bob);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(ETH_PERP, 15e18, 0, block.timestamp);

        vm.roll(block.number + 1);
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 15e18, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(bob, ETH_PERP).size, 0, "back-run not closed next block");
    }
}
