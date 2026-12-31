// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";

/// @notice Issue #105: an unrelated buy earlier in the block leaves the base reserve back at its block
///         start after the attacker's front-run, so a net-movement test would miss it. The vAMM flags
///         any same-block swap in the liquidation's direction, so the opposite-side liquidation of
///         the attacker's other leg still cannot be the same-block back-run.
contract SameBlockCounterflowFrontRunBlockedTest is BaseTest {
    /// forge-config: default.isolate = true
    function test_PoC_CounterflowDoesNotHideFrontRun() public {
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 800, 500, 200, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE);
        address arb = makeAddr("arb");
        address longLeg = makeAddr("attackerLong");
        address shortLeg = makeAddr("attackerShort");
        address buyer = makeAddr("buyer");

        fundAndDeposit(alice, 3_800 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 15e18, 0, vm.getBlockTimestamp());
        setOraclePrice(1_800e18);
        fundAndDeposit(arb, 50_000 * USDC_UNIT);
        vm.prank(arb);
        clearingHouse.openPosition(ETH_PERP, false, 69e18, 0, vm.getBlockTimestamp());
        fundAndDeposit(longLeg, 5_000 * USDC_UNIT);
        fundAndDeposit(shortLeg, 1_100 * USDC_UNIT);
        vm.prank(longLeg);
        clearingHouse.openPosition(ETH_PERP, true, 7.5e18, 0, vm.getBlockTimestamp());
        vm.prank(shortLeg);
        clearingHouse.openPosition(ETH_PERP, false, 7.5e18, 0, vm.getBlockTimestamp());
        vm.roll(vm.getBlockNumber() + 1);
        setOraclePrice(1_880e18);
        vm.prank(arb);
        clearingHouse.closePosition(ETH_PERP, 22.5e18, 0, vm.getBlockTimestamp());
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "alice liquidatable");
        assertTrue(clearingHouse.isLiquidatable(shortLeg, ETH_PERP), "shortLeg liquidatable");
        fundAndDeposit(buyer, 5_000 * USDC_UNIT);

        vm.roll(vm.getBlockNumber() + 1);
        uint256 attackBlock = vm.getBlockNumber();
        (uint256 x0,) = vamm.getReserves();

        // An unrelated buy, then the front-run that brings the reserve back to its block start
        vm.prank(buyer);
        clearingHouse.openPosition(ETH_PERP, true, 7.5e18, 0, vm.getBlockTimestamp());
        vm.prank(longLeg);
        clearingHouse.closePosition(ETH_PERP, 7.5e18, 0, vm.getBlockTimestamp());
        (uint256 x1,) = vamm.getReserves();
        assertApproxEqAbs(x1, x0, 1e15, "reserve back at its block start");

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 15e18, 0);

        // Fixed: the opposite-side liquidation cannot be the same-block back-run
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.liquidate(shortLeg, ETH_PERP, 7.5e18, 0);
        assertEq(vm.getBlockNumber(), attackBlock, "same block");

        vm.roll(attackBlock + 1);
        vm.prank(liquidator);
        clearingHouse.liquidate(shortLeg, ETH_PERP, 7.5e18, 0);
        assertEq(clearingHouse.getPosition(shortLeg, ETH_PERP).size, 0, "shortLeg liquidated next block");
    }
}
