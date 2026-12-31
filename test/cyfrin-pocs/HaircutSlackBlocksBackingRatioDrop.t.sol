// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FinalPortsSixDecimalBase} from "../FinalPorts.t.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";

/// @notice Issue #93: the fee slack in ClearingHouseLogic._chargeAndCheckTradeFee is valued with the
///         collateral haircut, like the backing check, so a haircut cannot widen it into multi-unit
///         backing-ratio drops.
contract HaircutUnitSlackBlocksBackingRatioDropTest is FinalPortsSixDecimalBase {
    function test_PoC_HaircutSlackBlocksBackingRatioDrop() public {
        uint256 ts = vm.getBlockTimestamp();

        // Set M6 trade fee to 300 bps (MAX_FEE_BPS)
        IMarketRegistry.Market memory m = marketRegistry.getMarket(M6);
        vm.startPrank(admin);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(M6, 300, m.feeRouter, m.insuranceFund);
        vm.stopPrank();

        // Alice opens a 2 ETH long on M6 and is deeply under-backed after a socialized loss while healthy
        vm.prank(alice);
        clearingHouse.openPosition(M6, true, 2e18, 0, ts);
        vm.roll(vm.getBlockNumber() + 1);

        MockOracle(marketRegistry.getMarket(M6).oracle).setPrice(2500e18);
        uint256 cut = vault.balanceOf(alice, address(usdc6)) - 8 * U6;
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc6), cut);

        assertFalse(clearingHouse.isLiquidatable(alice, M6), "healthy");
        uint256 snap = vm.snapshotState();

        // Control (0% haircut): closing 1.5e12 base incurs ~91 raw units of fee and reverts InsufficientQuoteCollateral
        uint128 closeSize = 1_500_000_000_000;
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.InsufficientQuoteCollateral.selector);
        clearingHouse.closePosition(M6, closeSize, 0, ts);

        vm.revertToState(snap);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc6));
        cfg.haircutBps = 9_900;
        vm.prank(admin);
        vault.setCollateralParams(address(usdc6), cfg);

        uint256 valBefore = vault.getTokenValueX18(address(usdc6), vault.balanceOf(alice, address(usdc6)));
        assertFalse(clearingHouse.isLiquidatable(alice, M6), "healthy under haircut");
        assertLt(valBefore, clearingHouse._totalReservedMargin(alice), "under-backed");

        // Fixed: the slack is valued like the backing check (haircut included), so the same
        // reduction that lowers the backing ratio reverts under a 99% haircut as at 0%
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.InsufficientQuoteCollateral.selector);
        clearingHouse.closePosition(M6, closeSize, 0, ts);
    }
}
