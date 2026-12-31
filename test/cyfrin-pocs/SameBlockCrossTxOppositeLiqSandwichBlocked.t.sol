// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";

/// @notice Issue #105: a whitelisted liquidator closes one leg of a delta-neutral pair, liquidates a
///         victim in the same direction (locking the block), then tries to unwind its opposite leg
///         through ClearingHouse::liquidate in the same block. The opposite-side liquidation reverts
///         after such a front-run and goes through the next block.
contract SameBlockCrossTxOppositeLiqSandwichBlockedTest is BaseTest {
    function setUp() public override {
        super.setUp();
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 800, 500, 200, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE);
    }

    /// forge-config: default.isolate = true
    function test_PoC_SameBlockCrossTxOppositeLiqSandwichBlocked() public {
        address arb = makeAddr("arb");
        address longLeg = makeAddr("attackerLong");
        address shortLeg = makeAddr("attackerShort");

        // Alice opens a 15 ETH long at $2,000 (1.5% of reserveBase, well above the 0.05% lock threshold)
        fundAndDeposit(alice, 3_800 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 15e18, 0, vm.getBlockTimestamp());

        // Index moves to $1,800 and arb aligns mark near $1,800
        setOraclePrice(1_800e18);
        fundAndDeposit(arb, 50_000 * USDC_UNIT);
        vm.prank(arb);
        clearingHouse.openPosition(ETH_PERP, false, 69e18, 0, vm.getBlockTimestamp());

        // Liquidator opens a delta-neutral pair (+7.5 ETH long, -7.5 ETH short) at $1,800
        uint256 longLegCapital = 5_000 * USDC_UNIT;
        uint256 shortLegCapital = 1_100 * USDC_UNIT;
        fundAndDeposit(longLeg, longLegCapital);
        fundAndDeposit(shortLeg, shortLegCapital);

        vm.prank(longLeg);
        clearingHouse.openPosition(ETH_PERP, true, 7.5e18, 0, vm.getBlockTimestamp());
        vm.prank(shortLeg);
        clearingHouse.openPosition(ETH_PERP, false, 7.5e18, 0, vm.getBlockTimestamp());

        // Index rebounds to $1,880 and arb aligns mark near $1,880: both alice (long) and shortLeg (short) are liquidatable
        vm.roll(vm.getBlockNumber() + 1);
        setOraclePrice(1_880e18);
        vm.prank(arb);
        clearingHouse.closePosition(ETH_PERP, 22.5e18, 0, vm.getBlockTimestamp());

        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "alice liquidatable");
        assertTrue(clearingHouse.isLiquidatable(shortLeg, ETH_PERP), "shortLeg liquidatable");
        assertFalse(clearingHouse.isLiquidatable(longLeg, ETH_PERP), "longLeg healthy");

        vm.roll(vm.getBlockNumber() + 1);
        uint256 attackBlock = vm.getBlockNumber();
        uint256 liqBalBefore = vault.balanceOf(liquidator, address(usdc));
        uint256 snap = vm.snapshotState();

        // Baseline: direct liquidation of alice without same-block sandwich
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 15e18, 0);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "baseline alice liquidated");
        uint256 directLiquidatorGain = vault.balanceOf(liquidator, address(usdc)) - liqBalBefore;
        uint256 directAliceRemaining = vault.balanceOf(alice, address(usdc));

        // Same-block 3-tx bundle (isolate=true clears EIP-1153 tstore between calls, same block.number):
        // Tx 1: longLeg closes +7.5 ETH, pushing mark down within the 300 bps band
        // Tx 2: liquidator liquidates alice's 15 ETH long, arming _lastLiquidationBlock (normX18 >= 1e15)
        // Tx 3: liquidator liquidates shortLeg's -7.5 ETH in the same block, bypassing _lastLiquidationBlock
        vm.revertToState(snap);

        vm.prank(longLeg);
        clearingHouse.closePosition(ETH_PERP, 7.5e18, 0, vm.getBlockTimestamp());

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 15e18, 0);

        // Confirm the block-scoped trade lock is active on ETH_PERP for the rest of this block
        vm.prank(arb);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, vm.getBlockTimestamp());

        // Fixed: after a front-run, the opposite-side liquidation cannot be the same-block back-run
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.liquidate(shortLeg, ETH_PERP, 7.5e18, 0);
        assertEq(vm.getBlockNumber(), attackBlock, "same block");

        // The next block it is liquidated as usual
        vm.roll(attackBlock + 1);
        vm.prank(liquidator);
        clearingHouse.liquidate(shortLeg, ETH_PERP, 7.5e18, 0);
        assertEq(clearingHouse.getPosition(shortLeg, ETH_PERP).size, 0, "shortLeg liquidated next block");
        (directLiquidatorGain, directAliceRemaining);
    }
}
