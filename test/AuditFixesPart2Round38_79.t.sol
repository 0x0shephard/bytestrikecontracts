// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";

/// @notice Audit finding 79, round 38: the trade fee's collateral check runs on the balance the fee
///         leaves, so a haircut or a quote price above par does not overstate the fee's impact.
contract Round38Finding79Test is BaseTest {
    function _setHaircut(uint16 bps) internal {
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = bps;
        vm.prank(admin);
        vault.setCollateralParams(address(usdc), cfg);
    }

    function _setFee(uint16 feeBps) internal {
        vm.startPrank(admin);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        IMarketRegistry.Market memory m = marketRegistry.getMarket(ETH_PERP);
        marketRegistry.setMarketParams(ETH_PERP, feeBps, m.feeRouter, m.insuranceFund);
        vm.stopPrank();
    }

    /// @dev The auditor's setup: a healthy underbacked long whose haircut value is below the fee
    ///      while its raw balance holds over 3x the fee.
    function _underbackedBelowFee() internal {
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 1_000, 200, 100, PENALTY_CAP, 0, 0);
        _setFee(300);
        fundAndDeposit(alice, 263e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, vm.getBlockTimestamp());
        _setHaircut(7_500);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP));
        uint256 bal = vault.balanceOf(alice, address(usdc));
        assertGt(bal, 200e18);
        assertLt(vault.getTokenValueX18(address(usdc), bal), 60e18);
    }

    function test_UnderbackedFullCloseUnderHaircut() public {
        _underbackedBelowFee();
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, vm.getBlockTimestamp());
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0);
    }

    function test_UnderbackedPartialCloseUnderHaircut() public {
        _underbackedBelowFee();
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 0.5e18, 0, vm.getBlockTimestamp());
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0.5e18);
    }

    /// A fully backed open whose free collateral covers the fee's haircut value but not its raw
    /// amount goes through: the check runs on the balance the fee leaves.
    function test_FullyBackedOpenUnderHaircut() public {
        _setFee(300);
        _setHaircut(5_000);
        // Dry run with ample collateral: the margin the open reserves and the fee it pays
        fundAndDeposit(alice, 10_000e18);
        uint256 snap = vm.snapshotState();
        uint256 balBefore = vault.balanceOf(alice, address(usdc));
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, vm.getBlockTimestamp());
        uint256 margin = clearingHouse.getPosition(alice, ETH_PERP).margin;
        uint256 fee = balBefore - vault.balanceOf(alice, address(usdc));
        vm.revertToState(snap);

        // Keep a balance worth the margin plus 60% of the fee (value is half the balance)
        uint256 out = vault.balanceOf(alice, address(usdc)) - 2 * (margin + fee * 6 / 10);
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), out);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, vm.getBlockTimestamp());
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 1e18);
    }
}
