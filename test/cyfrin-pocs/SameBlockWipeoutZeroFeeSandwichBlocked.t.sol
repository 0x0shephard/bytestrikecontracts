// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {Calculations} from "../../src/Libraries/Calculations.sol";

/// @notice Issue #105: during a quote-token wipe-out pure reductions trade fee-free, so a liquidation
///         fill of any size locks the block and two fee-free closes cannot sandwich it.
contract SameBlockWipeoutZeroFeeSandwichBlockedTest is BaseTest {
    function setUp() public override {
        super.setUp();
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 800, 500, 200, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE);
    }

    /// forge-config: default.isolate = true
    function test_PoC_SameBlockWipeoutZeroFeeSandwichBlocked() public {
        address longLeg = makeAddr("wipeoutLong");
        address shortLeg = makeAddr("wipeoutShort");

        // Open opposite positions that will both be in unrealized profit at $2,000:
        // First push mark down to ~$1,900, longLeg opens 15 ETH long; then push mark up to ~$2,100, shortLeg opens 15 ETH short
        fundAndDeposit(bob, 200_000 * USDC_UNIT);
        fundAndDeposit(longLeg, 5_000 * USDC_UNIT);
        fundAndDeposit(shortLeg, 5_000 * USDC_UNIT);

        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 45e18, 0, vm.getBlockTimestamp());
        vm.prank(longLeg);
        clearingHouse.openPosition(ETH_PERP, true, 15e18, 0, vm.getBlockTimestamp());

        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 45e18, 0, vm.getBlockTimestamp());
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 45e18, 0, vm.getBlockTimestamp());
        vm.prank(shortLeg);
        clearingHouse.openPosition(ETH_PERP, false, 15e18, 0, vm.getBlockTimestamp());

        // Return mark near $2,000 and open Alice's 0.45 ETH long (< 0.05% of 1,000 ETH reserveBase on 10 bps ETH_PERP)
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 45e18, 0, vm.getBlockTimestamp());
        fundAndDeposit(alice, 120 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 0.45e18, 0, vm.getBlockTimestamp());

        // Trigger a quote-token wipe-out so pure reductions pay 0 trade fee while vault retains unowned custody
        vm.roll(vm.getBlockNumber() + 1);
        uint256 totalBal = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), totalBal);
        assertTrue(vault.wipedOut(address(usdc)), "quote token wiped out");

        // Both legs are healthy on unrealized profit; Alice is liquidatable with zero vault balance
        assertFalse(clearingHouse.isLiquidatable(longLeg, ETH_PERP), "longLeg healthy");
        assertFalse(clearingHouse.isLiquidatable(shortLeg, ETH_PERP), "shortLeg healthy");
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "alice liquidatable");

        uint256 snap = vm.snapshotState();

        // Baseline: direct liquidation of Alice without same-block sandwich, then legs close on the next block
        uint256 fundBefore = usdc.balanceOf(address(insuranceFund));
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 0.45e18, 0);
        uint256 directFundAfter = usdc.balanceOf(address(insuranceFund));
        uint256 directFundDraw = fundBefore - directFundAfter;

        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(longLeg);
        clearingHouse.closePosition(ETH_PERP, 15e18, 0, vm.getBlockTimestamp());
        vm.prank(shortLeg);
        clearingHouse.closePosition(ETH_PERP, 15e18, 0, vm.getBlockTimestamp());
        uint256 baselinePairTotal =
            vault.balanceOf(longLeg, address(usdc)) + vault.balanceOf(shortLeg, address(usdc));

        // Same-block 3-tx bundle (isolate=true clears EIP-1153 tstore between calls, same block.number):
        // Tx 1: longLeg closes 15 ETH with 0 trade fee (pureReduction && wiped), pushing mark down inside band
        // Tx 2: liquidator liquidates Alice's 0.45 ETH long (normX18 < 1e15 on 10 bps market -> no block lock)
        // Tx 3: shortLeg closes 15 ETH with 0 trade fee in the SAME block, capturing risk-free extra profit
        vm.revertToState(snap);
        uint256 bundleBlock = vm.getBlockNumber();

        vm.prank(longLeg);
        clearingHouse.closePosition(ETH_PERP, 15e18, 0, vm.getBlockTimestamp());

        (uint256 preX,) = vamm.getReserves();
        assertLt(Calculations.mulDiv(0.45e18, 2e19 / TRADE_FEE_BPS, preX), 1e15, "normX18 below 1e15 lock");

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 0.45e18, 0);

        // Fixed: during a wipe-out any liquidation fill locks the block, so the fee-free back-run reverts
        vm.prank(shortLeg);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(ETH_PERP, 15e18, 0, vm.getBlockTimestamp());
        assertEq(vm.getBlockNumber(), bundleBlock, "same block");

        vm.roll(bundleBlock + 1);
        vm.prank(shortLeg);
        clearingHouse.closePosition(ETH_PERP, 15e18, 0, vm.getBlockTimestamp());
        assertEq(clearingHouse.getPosition(shortLeg, ETH_PERP).size, 0, "shortLeg closes next block");
        (directFundDraw, baselinePairTotal);
    }
}
