// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FinalPortsSixDecimalBase} from "../FinalPorts.t.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";

/// @notice The realized loss's debit rounding is never counted again as fee slack: an under-backed
///         pure reduction paying a multi-unit real trade fee reverts whether it realizes a small
///         profit or a small loss (#93)
contract LossRoundingNotCountedAsFeeSlackTest is FinalPortsSixDecimalBase {
    function test_LossRoundingNotCountedAsFeeSlack() public {
        uint256 ts = vm.getBlockTimestamp();

        // Set M6 trade fee to 300 bps (MAX_FEE_BPS) at 0% collateral haircut
        IMarketRegistry.Market memory m = marketRegistry.getMarket(M6);
        vm.startPrank(admin);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(M6, 300, m.feeRouter, m.insuranceFund);
        vm.stopPrank();

        // Alice opens a 2 ETH long on M6 and withdraws down to an exact multiple of 1000 raw USDC6
        vm.startPrank(alice);
        clearingHouse.openPosition(M6, true, 2e18, 0, ts);
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        uint256 keep = (((reserved + UNIT6_X18 - 1) / UNIT6_X18) / 1000 + 1) * 1000;
        clearingHouse.withdraw(address(usdc6), vault.balanceOf(alice, address(usdc6)) - keep);
        vm.stopPrank();
        vm.roll(vm.getBlockNumber() + 1);

        uint256 baseSnap = vm.snapshotState();
        uint128 closeSize = 3e10;

        // Control: mark > entry so realized > 0 (sub-unit profit, 0 credited units, flipExcess == 0)
        // Closing 3e10 base pays ~1.80 raw units of real fee (> ~1.20 released backing) and reverts
        MockOracle(marketRegistry.getMarket(M6).oracle).setPrice(2_500e18);
        uint256 totalCtrl = vault.totalBalances(address(usdc6));
        assertEq(totalCtrl % 1000, 0, "control total divisible by 1000");
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc6), (totalCtrl * 801) / 1000);

        assertEq(vault.lossIndex(address(usdc6)), 199e24, "exact 0.199e27 lossIndex");
        assertFalse(clearingHouse.isLiquidatable(alice, M6), "alice healthy in control");

        vm.prank(alice);
        vm.expectRevert(ClearingHouse.InsufficientQuoteCollateral.selector);
        clearingHouse.closePosition(M6, closeSize, 0, ts);

        // Bug: Bob sells 1.1 ETH so mark dips just below Alice's entry (realized < 0, lossUnits = 1)
        // lossMargin already reduces reserved margin for the full 2-unit loss drop, yet flipExcess
        // adds those ~2 units again to slack in _chargeAndCheckTradeFee, letting the ~1.80-unit real
        // trade fee pass and strictly lower Alice's backing ratio
        vm.revertToState(baseSnap);
        usdc6.mint(bob, 1_000 * U6);
        vm.startPrank(bob);
        usdc6.approve(address(vault), 1_000 * U6);
        clearingHouse.deposit(address(usdc6), 1_000 * U6);
        clearingHouse.openPosition(M6, false, 1.1e18, 0, ts);
        uint256 rem = vault.totalBalances(address(usdc6)) % 1000;
        if (rem != 0) {
            clearingHouse.withdraw(address(usdc6), rem);
        }
        vm.stopPrank();

        MockOracle(marketRegistry.getMarket(M6).oracle).setPrice(2_500e18);
        uint256 totalBug = vault.totalBalances(address(usdc6));
        assertEq(totalBug % 1000, 0, "bug total divisible by 1000");
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc6), (totalBug * 801) / 1000);

        assertEq(vault.lossIndex(address(usdc6)), 199e24, "exact 0.199e27 lossIndex");
        assertFalse(clearingHouse.isLiquidatable(alice, M6), "alice healthy in bug branch");

        vm.prank(alice);
        vm.expectRevert(ClearingHouse.InsufficientQuoteCollateral.selector);
        clearingHouse.closePosition(M6, closeSize, 0, ts);
    }
}
