// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {Calculations} from "../../src/Libraries/Calculations.sol";

/// @notice vAMM records the lowest base reserve any swap of the block started from, so an earlier buy
///         in the block cannot leave a larger reserve for a sell front-run to dilute a liquidation
///         against: the liquidation locks the block and the same-block unwind reverts (#105)
contract SameBlockEarlierBuyDilutionBlockedTest is BaseTest {
    function setUp() public override {
        super.setUp();
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 800, 500, 200, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE);
    }

    /// forge-config: default.isolate = true
    function test_SameBlockEarlierBuyDilutionBlocked() public {
        // Alice opens a 1.59 ETH long at $2,000 on the default 10 bps uncapped market
        fundAndDeposit(alice, 3_500 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1.59e18, 0, vm.getBlockTimestamp());

        // Index drops 90% to $200 and Bob aligns mark near $195.51 by opening a 2,200 ETH short
        vm.roll(vm.getBlockNumber() + 1);
        setOraclePrice(200e18);
        fundAndDeposit(bob, 500_000 * USDC_UNIT);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 2_200e18, 0, vm.getBlockTimestamp());

        fundAndDeposit(liquidator, 100_000 * USDC_UNIT);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "alice liquidatable");

        // Next block starts with reserveBase ~ 3,198.41 ETH
        vm.roll(vm.getBlockNumber() + 1);
        uint256 attackBlock = vm.getBlockNumber();

        // Tx 0 in attackBlock: Bob closes his 2,200 ETH short (a buy), recording xs ~ 3,198.41 ETH in
        // vAMM::_blockStartBase while shrinking reserveBase to ~ 998.41 ETH
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 2_200e18, 0, vm.getBlockTimestamp());

        (uint256 xAfterBuy,) = vamm.getReserves();
        (uint256 xsRecorded,, bool boughtFlag) = vamm.blockStartState();
        assertTrue(boughtFlag, "buy flagged in block");
        assertGt(xsRecorded, xAfterBuy * 3, "before the next swap the record is the pre-buy reserve");

        uint256 liqBalBefore = vault.balanceOf(liquidator, address(usdc));
        uint256 snap = vm.snapshotState();

        // Baseline: direct liquidation of Alice without same-block sandwich
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 1.59e18, 0);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "baseline liquidated");
        uint256 directLiquidatorGain = vault.balanceOf(liquidator, address(usdc)) - liqBalBefore;
        uint256 directAliceRemaining = vault.balanceOf(alice, address(usdc));

        // Same-block 3-tx bundle (isolate=true clears EIP-1153 tstore between calls, same block.number):
        // Tx 1: liquidator shorts 2,200 ETH, restoring reserveBase to ~3,198.41 ETH (= xsRecorded)
        // Tx 2: liquidator liquidates Alice's 1.59 ETH long; min(preX, xsRecorded) = 3,198.41 ETH so normX18 < 1e15
        // Tx 3: liquidator closes the 2,200 ETH short in the same block with zero inventory and net profit > 2x fees
        vm.revertToState(snap);

        vm.prank(liquidator);
        clearingHouse.openPosition(ETH_PERP, false, 2_200e18, 0, vm.getBlockTimestamp());

        (uint256 preX,) = vamm.getReserves();
        (uint256 xsNow,,) = vamm.blockStartState();
        assertEq(xsNow, xAfterBuy, "the front-run's starting reserve is the block's lowest");
        assertLt(xsNow, preX, "lower than the inflated pre-liquidation reserve");
        assertGe(Calculations.mulDiv(1.59e18, 2e19 / TRADE_FEE_BPS, xsNow), 1e15, "normX18 at the lock");

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 1.59e18, 0);

        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(ETH_PERP, 2_200e18, 0, vm.getBlockTimestamp());
        assertEq(vm.getBlockNumber(), attackBlock, "same block");

        // The next block the unwind goes through.
        vm.roll(attackBlock + 1);
        vm.prank(liquidator);
        clearingHouse.closePosition(ETH_PERP, 2_200e18, 0, vm.getBlockTimestamp());
        assertEq(clearingHouse.getPosition(liquidator, ETH_PERP).size, 0, "unwound next block");
        (directLiquidatorGain, directAliceRemaining);
    }
}
