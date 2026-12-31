// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {Calculations} from "../../src/Libraries/Calculations.sol";

/// @notice Issue #105: on an uncapped 10 bps market a same-block front-run of more than twice the
///         base reserve no longer dilutes the measured liquidation volume, which is taken against the
///         base reserve before the block's first swap, so the back-run reverts in the same block.
contract SameBlockLargeFrontRunSandwichBlockedTest is BaseTest {
    function setUp() public override {
        super.setUp();
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 800, 500, 200, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE);
    }

    /// forge-config: default.isolate = true
    function test_PoC_SameBlockLargeFrontRunSandwichBlocked() public {
        // Alice opens a 1.59 ETH long at $2,000 on the default 10 bps uncapped market
        fundAndDeposit(alice, 3_500 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1.59e18, 0, vm.getBlockTimestamp());

        fundAndDeposit(liquidator, 100_000 * USDC_UNIT);

        // Index drops 90% to $200 while vAMM mark remains near $2,006
        vm.roll(vm.getBlockNumber() + 1);
        setOraclePrice(200e18);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "alice liquidatable");

        uint256 liqBalBefore = vault.balanceOf(liquidator, address(usdc));
        uint256 snap = vm.snapshotState();

        // Baseline: direct liquidation without same-block sandwich
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 1.59e18, 0);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "baseline liquidated");
        uint256 directLiquidatorGain = vault.balanceOf(liquidator, address(usdc)) - liqBalBefore;
        uint256 directAliceRemaining = vault.balanceOf(alice, address(usdc));

        // Same-block 3-tx bundle (isolate=true clears EIP-1153 tstore between calls, same block.number):
        // Tx 1: short 2,200 ETH (> 2x reserveBase), pushing mark to ~$195.51 (inside 300 bps band) and preX to ~3,198 ETH
        // Tx 2: liquidate 1.59 ETH (normX18 ~ 9.94e14 < 1e15, so _lastLiquidationBlock does not lock)
        // Tx 3: close the 2,200 ETH short in the same block with zero ending inventory and net profit > 2x fees
        vm.revertToState(snap);
        uint256 bundleBlock = vm.getBlockNumber();

        vm.prank(liquidator);
        clearingHouse.openPosition(ETH_PERP, false, 2_200e18, 0, vm.getBlockTimestamp());

        (uint256 preX,) = vamm.getReserves();
        assertLt(Calculations.mulDiv(1.59e18, 2e19 / TRADE_FEE_BPS, preX), 1e15, "normX18 below 1e15 lock");

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 1.59e18, 0);

        // Fixed: the fill is measured against the block-start base reserve, so the front-run does not
        // dilute it and the liquidation locks the block; the back-run close reverts
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(ETH_PERP, 2_200e18, 0, vm.getBlockTimestamp());
        assertEq(vm.getBlockNumber(), bundleBlock, "same block");
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "alice fully liquidated");
        (directLiquidatorGain, directAliceRemaining);
    }
}
