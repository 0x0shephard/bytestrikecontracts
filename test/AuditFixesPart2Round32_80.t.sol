// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";

/// @notice Finding 80: CollateralVault.deposit checks the token cap against the deposits it has
///         credited (totalBalances), so tokens sent to the vault outside deposit do not use up
///         deposit capacity.
contract AuditFixesPart2Round32_80Test is BaseTest {
    uint256 internal constant CAP = 10_000 * USDC_UNIT;

    function setUp() public override {
        super.setUp();
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.cap = CAP;
        cfg.accountCap = 0;
        vm.prank(admin);
        vault.setCollateralParams(address(usdc), cfg);
    }

    function test_DonationDoesNotUseUpTheTokenCap() public {
        fundAndDeposit(alice, 1_000 * USDC_UNIT);
        // anyone fills the remaining headroom with a plain transfer
        address donor = makeAddr("donor");
        uint256 headroom = CAP - usdc.balanceOf(address(vault));
        usdc.mint(donor, headroom);
        vm.prank(donor);
        usdc.transfer(address(vault), headroom);
        assertEq(usdc.balanceOf(address(vault)), CAP);

        // deposits up to the cap on credited balances are still accepted
        uint256 room = CAP - vault.totalBalances(address(usdc));
        fundAndDeposit(bob, room);
        assertEq(vault.totalBalances(address(usdc)), CAP);
        assertEq(vault.balanceOf(bob, address(usdc)), room);
    }

    function test_CapStillBindsOnCreditedDeposits() public {
        fundAndDeposit(alice, CAP - 100 * USDC_UNIT);
        fundUser(bob, 101 * USDC_UNIT);
        vm.startPrank(bob);
        usdc.approve(address(vault), type(uint256).max);
        vm.expectRevert("CV: token cap");
        clearingHouse.deposit(address(usdc), 101 * USDC_UNIT);
        clearingHouse.deposit(address(usdc), 100 * USDC_UNIT);
        vm.stopPrank();
        assertEq(vault.totalBalances(address(usdc)), CAP);
    }

    function test_WithdrawalFreesCapacityDonationsCannotRefill() public {
        fundAndDeposit(alice, CAP);
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), 500 * USDC_UNIT);
        // a transfer of the freed amount to the vault does not take the capacity back
        usdc.mint(address(this), 500 * USDC_UNIT);
        usdc.transfer(address(vault), 500 * USDC_UNIT);
        fundAndDeposit(bob, 500 * USDC_UNIT);
        assertEq(vault.totalBalances(address(usdc)), CAP);
    }
}
