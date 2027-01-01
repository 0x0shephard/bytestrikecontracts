// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";

/// @notice Liquidation volume is kept per side, so a dust long liquidation after a same-block sale
///         does not block the second of two short liquidations on the locking side (#105)
contract SameSideLiquidationNotBlockedByDustMarkTest is BaseTest {
    /// forge-config: default.isolate = true
    function test_SameSideLiquidationNotBlockedByDustMark() public {
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 800, 500, 200, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE);
        address arb = makeAddr("arb");
        address seller = makeAddr("seller");
        address shortA = makeAddr("shortA");
        address shortB = makeAddr("shortB");

        fundAndDeposit(alice, 3_800 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 15e18, 0, vm.getBlockTimestamp());

        // Index moves to $1,800 and arb aligns the mark
        setOraclePrice(1_800e18);
        fundAndDeposit(arb, 50_000 * USDC_UNIT);
        vm.prank(arb);
        clearingHouse.openPosition(ETH_PERP, false, 69e18, 0, vm.getBlockTimestamp());

        // Two shorts open at the same price, each after an equal buy
        fundAndDeposit(seller, 5_000 * USDC_UNIT);
        fundAndDeposit(shortA, 1_100 * USDC_UNIT);
        fundAndDeposit(shortB, 1_100 * USDC_UNIT);
        vm.prank(seller);
        clearingHouse.openPosition(ETH_PERP, true, 7.5e18, 0, vm.getBlockTimestamp());
        vm.prank(shortA);
        clearingHouse.openPosition(ETH_PERP, false, 7.5e18, 0, vm.getBlockTimestamp());
        vm.prank(seller);
        clearingHouse.openPosition(ETH_PERP, true, 7.5e18, 0, vm.getBlockTimestamp());
        vm.prank(shortB);
        clearingHouse.openPosition(ETH_PERP, false, 7.5e18, 0, vm.getBlockTimestamp());

        // Index rebounds to $1,880 and arb aligns the mark
        vm.roll(vm.getBlockNumber() + 1);
        setOraclePrice(1_880e18);
        vm.prank(arb);
        clearingHouse.closePosition(ETH_PERP, 22.5e18, 0, vm.getBlockTimestamp());
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "alice liquidatable");
        assertTrue(clearingHouse.isLiquidatable(shortA, ETH_PERP), "shortA liquidatable");
        assertTrue(clearingHouse.isLiquidatable(shortB, ETH_PERP), "shortB liquidatable");

        vm.roll(vm.getBlockNumber() + 1);
        uint256 liqBlock = vm.getBlockNumber();
        uint256 snap = vm.snapshotState();

        // Control: after the same sale both shorts are liquidated in one block
        vm.prank(seller);
        clearingHouse.closePosition(ETH_PERP, 0.1e18, 0, vm.getBlockTimestamp());
        vm.prank(liquidator);
        clearingHouse.liquidate(shortA, ETH_PERP, 7.5e18, 0);
        vm.prank(liquidator);
        clearingHouse.liquidate(shortB, ETH_PERP, 7.5e18, 0);
        assertEq(clearingHouse.getPosition(shortB, ETH_PERP).size, 0, "control: shortB liquidated");

        // Same sequence with a dust long liquidation after the sale
        vm.revertToState(snap);
        vm.prank(seller);
        clearingHouse.closePosition(ETH_PERP, 0.1e18, 0, vm.getBlockTimestamp());
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 0.1e18, 0);

        // The dust fill did not lock trading
        vm.prank(seller);
        clearingHouse.closePosition(ETH_PERP, 0.1e18, 0, vm.getBlockTimestamp());

        // The first short locks trading, and the second short on the same side still liquidates
        vm.prank(liquidator);
        clearingHouse.liquidate(shortA, ETH_PERP, 7.5e18, 0);
        vm.prank(liquidator);
        clearingHouse.liquidate(shortB, ETH_PERP, 7.5e18, 0);
        assertEq(vm.getBlockNumber(), liqBlock, "same block");
        assertEq(clearingHouse.getPosition(shortB, ETH_PERP).size, 0, "shortB liquidated");

        // Trading stays locked for the block
        vm.prank(seller);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(ETH_PERP, 0.1e18, 0, vm.getBlockTimestamp());
    }
}
