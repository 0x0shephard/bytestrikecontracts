// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FinalPortsSixDecimalBase} from "../FinalPorts.t.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";

/// @notice The onlyReduces IMR rounding allowance is valued net of the collateral haircut, as the
///         loss margin is, so a haircut cannot widen it: a multi-unit real curve loss on a partial
///         close reverts IMRBreach at a 99% haircut exactly as at 0% (#93)
contract HaircutIMRSlackBlocksIMRBreachBypassTest is FinalPortsSixDecimalBase {
    function test_HaircutIMRSlackBlocksIMRBreachBypass() public {
        uint256 ts = vm.getBlockTimestamp();

        // Set M6 trade fee to 0 to isolate the IMR rounding exemption
        IMarketRegistry.Market memory m = marketRegistry.getMarket(M6);
        vm.startPrank(admin);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(M6, 0, m.feeRouter, m.insuranceFund);
        vm.stopPrank();

        // Fund Bob so he can push the vAMM mark down by ~20%
        usdc6.mint(bob, 500_000 * U6);
        vm.startPrank(bob);
        usdc6.approve(address(vault), 500_000 * U6);
        clearingHouse.deposit(address(usdc6), 500_000 * U6);
        vm.stopPrank();

        // Alice opens a 1e12 base long on M6 (~200 raw USDC6 margin) and withdraws all free collateral
        vm.startPrank(alice);
        clearingHouse.openPosition(M6, true, 1e12, 0, ts);
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        uint256 keep = (reserved + UNIT6_X18 - 1) / UNIT6_X18;
        clearingHouse.withdraw(address(usdc6), vault.balanceOf(alice, address(usdc6)) - keep);
        vm.stopPrank();

        // Bob shorts 120 ETH pushing vAMM mark from ~$2,000 down to ~$1,594 while index moves to $2,500
        vm.prank(bob);
        clearingHouse.openPosition(M6, false, 120e18, 0, ts);
        MockOracle(marketRegistry.getMarket(M6).oracle).setPrice(2_500e18);

        assertFalse(clearingHouse.isLiquidatable(alice, M6), "alice healthy");
        uint256 snap = vm.snapshotState();

        // Control (0% haircut): closing 40% realizes ~163 raw units of curve loss (> ~80-unit sliceMargin)
        // and reverts IMRBreach because the remaining 60% margin drops far below its 150e12 IMR
        uint128 closeSize = 4e11;
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.IMRBreach.selector);
        clearingHouse.closePosition(M6, closeSize, 0, ts);

        // Bug (99% admitted haircut): un-haircut 2-unit slack scales by R / V = 100x to ~200e12,
        // letting the exact same ~163-unit real curve loss skip IMRBreach and strip remaining margin
        vm.revertToState(snap);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc6));
        cfg.haircutBps = 9_900;
        vm.prank(admin);
        vault.setCollateralParams(address(usdc6), cfg);

        assertFalse(clearingHouse.isLiquidatable(alice, M6), "alice healthy under haircut");
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.IMRBreach.selector);
        clearingHouse.closePosition(M6, closeSize, 0, ts);
    }
}
