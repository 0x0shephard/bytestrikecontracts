// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Issue 61 (round 27): a funding debit cuts the paying margin by the nominal margin the
///         tokens paid used (their value at the balance's own rate, or their share of the reserved
///         margin when the balance is worth less than it), not by the par amount; and a voluntary
///         realized loss is capped at the tokens the value cap is worth at the balance's own rate.
///         Covered below par, under a haircut at par, and above par (valued at par).
contract AuditFixesPart2Round27_61Test is BaseTest {
    bytes32 internal constant MARKET_B = keccak256("B-PERP");

    function _addMarket(bytes32 marketId) internal returns (MockOracle o) {
        vm.startPrank(admin);
        o = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(o),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        vAMM v = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        v.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: marketId,
                vamm: address(v),
                oracle: address(o),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(
            marketId, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
    }

    function _setHaircut(uint16 haircutBps) internal {
        vm.startPrank(admin);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = haircutBps;
        vault.setCollateralParams(address(usdc), cfg);
        vm.stopPrank();
    }

    /// @dev The balance's value as margin: the vault's haircut value with the price capped at par.
    function _marginValue(uint256 bal) internal view returns (uint256) {
        uint256 v = vault.getTokenValueX18(address(usdc), bal);
        uint256 par = bal * (10_000 - vault.getConfig(address(usdc)).haircutBps) / 10_000;
        return v < par ? v : par;
    }

    function _mm(uint256 entry) internal view returns (uint256) {
        return Calculations.mulDivRoundingUp(
            Calculations.mulDivRoundingUp(10e18, entry, 1e18), MMR_BPS, clearingHouse.BPS_DENOMINATOR()
        );
    }

    // ---------------------------------------------------------------------------------------------
    // Fully backed payer: the margin drops by the value the tokens paid were worth
    // ---------------------------------------------------------------------------------------------

    /// @dev The fully backed single-position scenario of the report; `rate` is applied by `discount`
    ///      (0: USDC at 0.50, 1: 50% haircut at par, 2: USDC at 1.50).
    function _fullyBackedFunding(uint8 discount) internal returns (uint256 entry, uint256 paid, uint256 cut) {
        address carol = makeAddr("carol");
        fundAndDeposit(alice, 2_500e18);
        fundAndDeposit(bob, 200_000e18);
        fundAndDeposit(carol, 200_000e18);

        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        entry = getPosition(alice).entryPriceX18;
        setOraclePrice(entry);

        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 60e18, 0, block.timestamp);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0, block.timestamp);
        settleFunding(carol);

        if (discount == 0) oracle.setSymbolPrice("USDC", 0.5e18);
        else if (discount == 1) _setHaircut(5_000);
        else oracle.setSymbolPrice("USDC", 1.5e18);

        uint256 t = vm.getBlockTimestamp();
        for (uint256 h; h < 8; ++h) {
            t += 1 hours;
            vm.warp(t);
            settleFunding(carol);
        }

        uint256 balBefore = getCollateralBalance(alice);
        uint256 valBefore = _marginValue(balBefore);
        uint256 marginBefore = getMargin(alice);
        assertGe(valBefore, marginBefore, "account not fully backed before funding");
        // The view replays the settlement: it already reads the post-settlement health.
        bool viewLiq = clearingHouse.isLiquidatable(alice, ETH_PERP);

        settleFunding(alice);
        paid = balBefore - getCollateralBalance(alice);
        cut = marginBefore - getMargin(alice);
        assertEq(getPosition(alice).fundingDebt, 0, "funding debt left");
        assertEq(cut, Calculations.mulDivRoundingUp(paid, valBefore, balBefore), "margin not cut by the value paid");
        assertEq(clearingHouse.isLiquidatable(alice, ETH_PERP), viewLiq, "view disagrees with the settlement");
    }

    function test_FundingBelowParCutsValuePaidAndFullyBackedPositionStaysHealthy() public {
        (uint256 entry, uint256 paid, uint256 cut) = _fullyBackedFunding(0);
        // ~811 tokens paid at 0.50 used ~405 of margin, not ~811
        assertApproxEqAbs(cut * 2, paid, 2, "cut is not half the tokens paid");
        assertGt(getMargin(alice), _mm(entry) + 300e18, "margin not well above MMR");
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "healthy position flagged liquidatable");

        vm.prank(liquidator);
        vm.expectRevert();
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        assertEq(getPosition(alice).size, 10e18, "healthy position liquidated");
    }

    function test_FundingUnderHaircutAtParCutsValuePaidAndPositionStaysHealthy() public {
        (uint256 entry, uint256 paid, uint256 cut) = _fullyBackedFunding(1);
        assertApproxEqAbs(cut * 2, paid, 2, "cut is not the haircut value of the tokens paid");
        assertGt(getMargin(alice), _mm(entry) + 300e18, "margin not well above MMR");
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "healthy position flagged liquidatable");

        vm.prank(liquidator);
        vm.expectRevert();
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
    }

    function test_FundingAboveParCutsParAmountAsValueIsCappedAtPar() public {
        (, uint256 paid, uint256 cut) = _fullyBackedFunding(2);
        // Above par a token backs at most par, so the value paid is the par amount.
        assertEq(cut, paid, "cut differs from the par amount above par");
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "the par debit leaves the position below MMR");
    }

    // ---------------------------------------------------------------------------------------------
    // Underbacked payer: its margin drops by the value it paid's share of the reserved margin
    // (round 30: measured on the balance's value before and after the debit), siblings keep theirs
    // ---------------------------------------------------------------------------------------------

    function _underbackedFunding(bool haircut) internal {
        MockOracle oracleB = _addMarket(MARKET_B);
        address carol = makeAddr("carol");
        fundAndDeposit(alice, 4_000e18);
        fundAndDeposit(bob, 200_000e18);
        fundAndDeposit(carol, 200_000e18);

        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 10e18, 0, block.timestamp);
        vm.stopPrank();
        uint256 entryA = clearingHouse.getPosition(alice, ETH_PERP).entryPriceX18;
        setOraclePrice(entryA);
        oracleB.setPrice(clearingHouse.getPosition(alice, MARKET_B).entryPriceX18);
        uint256 free = getCollateralBalance(alice) - clearingHouse._totalReservedMargin(alice);
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), free);

        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 60e18, 0, block.timestamp);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0, block.timestamp);
        settleFunding(carol);

        if (haircut) _setHaircut(3_500);
        else oracle.setSymbolPrice("USDC", 0.65e18);

        uint256 balBefore = getCollateralBalance(alice);
        uint256 valBefore = _marginValue(balBefore);
        uint256 resBefore = clearingHouse._totalReservedMargin(alice);
        uint256 marginABefore = clearingHouse.getPosition(alice, ETH_PERP).margin;
        uint256 marginBBefore = clearingHouse.getPosition(alice, MARKET_B).margin;
        uint256 backedABefore = Calculations.mulDiv(marginABefore, valBefore, resBefore);
        uint256 backedBBefore = Calculations.mulDiv(marginBBefore, valBefore, resBefore);
        assertLt(valBefore, resBefore, "account not underbacked");

        uint256 t = vm.getBlockTimestamp();
        for (uint256 h; h < 4; ++h) {
            t += 1 hours;
            vm.warp(t);
            settleFunding(carol);
        }
        bool viewLiq = clearingHouse.isLiquidatable(alice, ETH_PERP);

        settleFunding(alice);
        uint256 paid = balBefore - getCollateralBalance(alice);
        uint256 valAfter = _marginValue(getCollateralBalance(alice));
        uint256 resAfter = clearingHouse._totalReservedMargin(alice);
        uint256 marginAAfter = clearingHouse.getPosition(alice, ETH_PERP).margin;
        uint256 backedAAfter = Calculations.mulDiv(marginAAfter, valAfter, resAfter);
        uint256 backedBAfter = Calculations.mulDiv(marginBBefore, valAfter, resAfter);
        uint256 expectedBackedA = backedABefore - _marginValue(paid);

        assertEq(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, 0, "A carries funding debt");
        assertEq(
            marginABefore - marginAAfter,
            Calculations.mulDivRoundingUp(valBefore - valAfter, resBefore, valBefore),
            "A not cut by its share of the reserved margin"
        );
        assertEq(clearingHouse.getPosition(alice, MARKET_B).margin, marginBBefore, "sibling margin changed");
        assertApproxEqAbs(backedAAfter, expectedBackedA, 1e9, "A lost more backing than it paid");
        assertApproxEqAbs(backedBAfter, backedBBefore, 1e9, "sibling B absorbed A's backing");
        assertGt(backedAAfter, _mm(entryA), "A backed margin below MMR");
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "A flagged liquidatable");
        assertEq(viewLiq, false, "view disagrees with the settlement");

        vm.prank(liquidator);
        vm.expectRevert();
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
    }

    function test_FundingBelowParKeepsUnderbackedPayerBackingAndSiblingRatio() public {
        _underbackedFunding(false);
    }

    function test_FundingUnderHaircutKeepsUnderbackedPayerBackingAndSiblingRatio() public {
        _underbackedFunding(true);
    }

    // ---------------------------------------------------------------------------------------------
    // Voluntary realized-loss cap converted at the balance's own rate
    // ---------------------------------------------------------------------------------------------

    /// @dev Alice holds 1,600 USDC as the margin of a 10 ETH long; the mark is pushed below the index.
    function _closeSetup() internal {
        fundAndDeposit(alice, 2_000e18);
        fundAndDeposit(bob, 200_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        uint256 topUp = 1_600e18 - getMargin(alice);
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, topUp);
        uint256 excess = getCollateralBalance(alice) - 1_600e18;
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), excess);
        assertEq(getCollateralBalance(alice), 1_600e18, "balance");
    }

    function _closeHealthy() internal {
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "Alice liquidatable before mark move");
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 30e18, 0, block.timestamp);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "Alice liquidatable after mark move");

        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 10e18, 0, block.timestamp);
        assertEq(getPosition(alice).size, 0, "healthy position could not close");
        assertGt(getCollateralBalance(alice), 390e18, "balance did not cover loss with surplus");
    }

    function test_VoluntaryCloseBelowParPaysLossFromBalance() public {
        _closeSetup();
        oracle.setSymbolPrice("USDC", 0.5e18);
        _closeHealthy();
    }

    function test_VoluntaryCloseUnderHaircutAtParPaysLossFromBalance() public {
        _closeSetup();
        _setHaircut(5_000);
        _closeHealthy();
    }

    function test_VoluntaryCloseAboveParPaysLossFromBalance() public {
        _closeSetup();
        oracle.setSymbolPrice("USDC", 1.5e18);
        _closeHealthy();
    }
    /// @dev A partial close below par: the realized loss uses the value of the tokens it takes, so the
    ///      size that stays open loses only what that value exceeds the closed slice's margin by.
    function test_PartialCloseBelowParCutsRemainingMarginByLossValue() public {
        fundAndDeposit(alice, 4_000e18);
        fundAndDeposit(bob, 200_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        oracle.setSymbolPrice("USDC", 0.5e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 60e18, 0, block.timestamp);

        uint256 bal = getCollateralBalance(alice);
        uint256 val = _marginValue(bal);
        uint256 marginBefore = getMargin(alice);
        uint256 slice = marginBefore / 2;
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 5e18, 0, block.timestamp);
        uint256 lossUnits = uint256(-getPosition(alice).realizedPnL);
        uint256 lossMargin = Calculations.mulDivRoundingUp(lossUnits, val, bal);
        assertGt(lossUnits, slice, "par loss does not exceed the slice margin");
        assertEq(
            getMargin(alice),
            marginBefore - (lossMargin > slice ? lossMargin : slice),
            "remaining margin not cut by the loss value"
        );
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "remaining size liquidatable");
    }
}
