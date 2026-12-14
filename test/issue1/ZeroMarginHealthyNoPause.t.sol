// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";

// A healthy position whose margin funding drained to 0 (it survives on unrealized profit) lets its
// owner withdraw the whole balance. When that owner is the token's only holder the ledger is then
// empty behind open interest, but an ordinary debit never wipes the ledger out: deposits stay open,
// also across repeated 1-wei deposit and withdraw cycles. Only a shortfall reaching
// CollateralVault::socializeLoss pauses deposits.
contract ZeroMarginHealthyNoPause is BaseTest {
    address internal attacker;

    function setUp() public override {
        super.setUp();
        attacker = makeAddr("attacker");
    }

    function test_zeroMarginHealthyPositionCannotPauseDeposits() public {
        assertEq(vault.totalBalances(address(usdc)), 0);
        fundAndDeposit(attacker, 2_000e18);
        vm.prank(attacker);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);

        fundAndDeposit(bob, 1_000_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 200e18, 0, block.timestamp);
        address carol = makeAddr("carol");
        fundAndDeposit(carol, 100_000e18);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 5e18, 0, block.timestamp);
        oracle.setPrice(2_500e18);

        // Funding drains the attacker's margin to 0 without leaving debt.
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i; i < 200; ++i) {
            t += 10 minutes;
            vm.warp(t);
            oracle.setPrice(2_500e18);
            clearingHouse.settleFunding(ETH_PERP, attacker);
            if (clearingHouse.getPosition(attacker, ETH_PERP).margin == 0) break;
        }
        assertEq(clearingHouse.getPosition(attacker, ETH_PERP).margin, 0, "margin not drained");
        assertEq(clearingHouse.getPosition(attacker, ETH_PERP).fundingDebt, 0, "debt");

        // Every other holder leaves.
        vm.startPrank(bob);
        clearingHouse.closePosition(ETH_PERP, 200e18, 0, block.timestamp);
        clearingHouse.withdraw(address(usdc), vault.balanceOf(bob, address(usdc)));
        vm.stopPrank();
        assertEq(vault.balanceOf(bob, address(usdc)), 0);
        vm.startPrank(carol);
        clearingHouse.closePosition(ETH_PERP, 5e18, 0, block.timestamp);
        clearingHouse.withdraw(address(usdc), vault.balanceOf(carol, address(usdc)));
        vm.stopPrank();
        assertEq(vault.balanceOf(carol, address(usdc)), 0);

        // The attacker empties the ledger while its healthy position stays open.
        clearingHouse.settleFunding(ETH_PERP, attacker);
        assertFalse(clearingHouse.isLiquidatable(attacker, ETH_PERP), "attacker liquidatable");
        uint256 bal = vault.balanceOf(attacker, address(usdc));
        vm.prank(attacker);
        clearingHouse.withdraw(address(usdc), bal);
        assertEq(vault.totalBalances(address(usdc)), 0, "ledger not empty");
        assertTrue(clearingHouse.hasOpenInterest(address(usdc)), "no open interest");
        assertFalse(clearingHouse.isLiquidatable(attacker, ETH_PERP), "attacker liquidatable after");

        // No pause.
        assertFalse(vault.wipedOut(address(usdc)), "wiped out by a withdrawal");
        assertFalse(vault.isDepositPaused(address(usdc)), "paused by a withdrawal");

        // Repeated 1-wei deposit and withdraw cycles do not pause either.
        for (uint256 i; i < 3; ++i) {
            fundUser(attacker, 1);
            vm.startPrank(attacker);
            usdc.approve(address(vault), 1);
            clearingHouse.deposit(address(usdc), 1);
            clearingHouse.withdraw(address(usdc), vault.balanceOf(attacker, address(usdc)));
            vm.stopPrank();
            assertFalse(vault.wipedOut(address(usdc)), "wiped out by a 1-wei cycle");
            assertFalse(vault.isDepositPaused(address(usdc)), "paused by a 1-wei cycle");
        }

        // An honest deposit goes through.
        fundUser(alice, 1000e18);
        vm.startPrank(alice);
        usdc.approve(address(vault), 1000e18);
        clearingHouse.deposit(address(usdc), 1000e18);
        vm.stopPrank();
        assertEq(vault.balanceOf(alice, address(usdc)), 1000e18, "deposit not credited");
    }
}
