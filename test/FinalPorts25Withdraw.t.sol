// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {G3WindowOracle} from "./audit-fixes-minimal/G3_MarginLiq.t.sol";

/// #25: withdraw waits out the liquidation reaction window for an account with positions on the
/// token, as removeMargin and risk-adding opens do.
contract FinalPorts25WithdrawTest is BaseTest {
    G3WindowOracle internal wo;

    function setUp() public override {
        super.setUp();
        vm.warp(100_000);
        wo = new G3WindowOracle();
        vm.prank(admin);
        vault.setOracle(address(wo));
    }

    function test_WithdrawWithPositionBlockedInWindow() public {
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        wo.setResumedAt(vm.getBlockTimestamp());

        vm.prank(alice);
        vm.expectRevert(ClearingHouse.LiquidationReactionWindow.selector);
        clearingHouse.withdraw(address(usdc), 100 * USDC_UNIT);

        // A pure reduction stays open in the window
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 0.5e18, 0, vm.getBlockTimestamp());

        vm.warp(vm.getBlockTimestamp() + 30 minutes);
        uint256 before = usdc.balanceOf(alice);
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), 100 * USDC_UNIT);
        assertEq(usdc.balanceOf(alice) - before, 100 * USDC_UNIT);
    }

    /// An account with no position on the token is not held by the window.
    function test_WithdrawWithoutPositionOpenInWindow() public {
        fundAndDeposit(bob, 1_000 * USDC_UNIT);
        wo.setResumedAt(vm.getBlockTimestamp());
        uint256 before = usdc.balanceOf(bob);
        vm.prank(bob);
        clearingHouse.withdraw(address(usdc), 1_000 * USDC_UNIT);
        assertEq(usdc.balanceOf(bob) - before, 1_000 * USDC_UNIT);
    }

    /// After a full close the account withdraws everything even inside the window.
    function test_WithdrawAfterFullCloseOpenInWindow() public {
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        wo.setResumedAt(vm.getBlockTimestamp());
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, vm.getBlockTimestamp());
        uint256 bal = vault.balanceOf(alice, address(usdc));
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), bal);
        assertEq(vault.balanceOf(alice, address(usdc)), 0);
    }
}
