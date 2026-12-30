// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";

/// @notice Production verification for quote-depeg margin valuation:
///         1) Original PnL depeg gap is fixed by 1:1 par settlement (_pnlToQuoteUnits)
///         2) Residual depeg discounting remains in _parValueX18: under a USDC depeg,
///            USD-index short liquidations revert LiquidationPriceOutOfBand once mark moves past the
///            band, and USDC-denominated indices double-depeg solvent collateral into false liquidation
contract Issue7DepegSW04bTest is BaseTest {
    uint256 internal constant DEPOSIT = 200_000e18;

    function _gap() internal view returns (int256) {
        uint256 owed = getCollateralBalance(alice) + getCollateralBalance(bob);
        return int256(owed) - int256(usdc.balanceOf(address(vault)));
    }

    function test_PoC_Issue7OriginalDepegGapFixed() public {
        fundAndDeposit(alice, DEPOSIT);
        fundAndDeposit(bob, DEPOSIT);
        assertEq(_gap(), 0, "vault starts fully backed");

        openLongPosition(alice, ethQty(20), 0);
        openShortPosition(bob, ethQty(20), 0);

        closePosition(alice, ethQty(20), 0);
        oracle.setSymbolPrice("USDC", 0.9e18);
        closePosition(bob, ethQty(20), 0);

        assertLe(_gap(), 0, "1:1 par settlement leaves zero unbacked gap across USDC depeg");
        assertEq(clearingHouse.totalBadDebt(), 0, "no bad debt recorded");
    }

    function test_PoC_Issue7SW04bDepegValuesMarginAtPar() public {
        uint256 snap = vm.snapshotState();

        // Part 1: USD-index mode short liquidation lockout under USDC depeg
        fundAndDeposit(alice, 500e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);
        uint256 free = getCollateralBalance(alice) - getMargin(alice);
        clearingHouse.withdraw(address(usdc), free);
        vm.stopPrank();

        fundAndDeposit(bob, 500_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 25e18, 0, block.timestamp);

        oracle.setSymbolPrice("USDC", 0.4e18);
        // Fixed: margin is valued at par in the quote token, so a quote depeg alone flags nothing
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "depeg alone does not flag the short");

        // Part 2: USDC-denominated index double-depeg flags a solvent 4x-MMR short liquidatable
        vm.revertToState(snap);

        fundAndDeposit(alice, 2_500e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);
        uint256 free2 = getCollateralBalance(alice) - getMargin(alice);
        clearingHouse.addMargin(ETH_PERP, free2);
        vm.stopPrank();

        oracle.setSymbolPrice("USDC", 0.5e18);
        setOraclePrice(4_000e18);

        uint256 entry = getPosition(alice).entryPriceX18;
        uint256 trueUsdcLoss = 4_000e18 - entry;
        uint256 bal = getCollateralBalance(alice);
        assertGt(bal - trueUsdcLoss, 400e18, "true USDC equity is >4x the 100 USDC MMR");
        // Fixed: the solvent short is not liquidatable
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "solvent short not liquidatable");
    }
}
