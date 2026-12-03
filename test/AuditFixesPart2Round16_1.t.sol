// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AuditFixesPart2Round15DebtPerMarketTest} from "./AuditFixesPart2Round15_1.t.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {FeeRouter} from "../src/FeeRouter.sol";

/// @notice Finding 1, round 16: liquidation debt is owed to the insurance fund that made the advance
///         and to the fee router owed the penalty share, as the market had them when the debt arose.
///         Recovery goes to those recipients after the market's fund and router are changed.
contract AuditFixesPart2Round16_1Test is AuditFixesPart2Round15DebtPerMarketTest {
    bytes4 internal constant SURPLUS_NOT_BOOKED = bytes4(keccak256("SurplusNotBooked()"));
    bytes4 internal constant AMOUNT_ZERO = bytes4(keccak256("AmountZero()"));
    bytes4 internal constant INVALID_FEE_ROUTE = bytes4(keccak256("InvalidFeeRoute()"));

    // C moves onto A's fund and router first, then A onto C's, so both funds keep serving a market
    function _swapRoutes() internal {
        vm.startPrank(admin);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(MARKET_C, TRADE_FEE_BPS, address(feeRouter), address(insuranceFund));
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(routerC), address(fundC));
        vm.stopPrank();
        assertEq(marketRegistry.getMarket(MARKET_C).insuranceFund, address(insuranceFund));
        assertEq(marketRegistry.getMarket(ETH_PERP).insuranceFund, address(fundC));
    }

    function _booked(InsuranceFund fund) internal view returns (uint256) {
        return clearingHouse.recoveredAdvances(address(fund), address(usdc));
    }

    function _pendingPenalties(FeeRouter router) internal view returns (uint256) {
        return clearingHouse.pendingLiqPenalties(address(router), address(usdc));
    }

    function _owedTo(address recipient) internal view returns (uint256 advance, uint256 penalty) {
        return clearingHouse.liquidationDebtsOwedTo(dave, recipient);
    }

    function _assertTotalIsTheSumOfTheParts() internal view {
        (uint256 advances, uint256 penalties,) = clearingHouse.liquidationDebts(dave, address(usdc));
        uint256 sumAdvances;
        uint256 sumPenalties;
        address[4] memory recipients = [address(insuranceFund), address(fundC), address(feeRouter), address(routerC)];
        for (uint256 i; i < 4; i++) {
            (uint256 a, uint256 p) = _owedTo(recipients[i]);
            sumAdvances += a;
            sumPenalties += p;
        }
        assertEq(advances, sumAdvances, "advances differ from the sum of the parts");
        assertEq(penalties, sumPenalties, "penalty shares differ from the sum of the parts");
    }

    function test_AdvanceIsRepaidToTheFundThatMadeItAfterARotation() public {
        (uint256 advanceA,) = _liquidateBoth();
        _swapRoutes();
        uint256 oldFundAfterAdvance = _tracked(insuranceFund);
        uint256 newFundBefore = _tracked(fundC);
        uint256 surplusA = clearingHouse.fundingSurplus(ETH_PERP);

        // dave repays A's advance only; C's is left
        fundAndDeposit(dave, advanceA);
        clearingHouse.recoupLiquidationDebt(dave, address(usdc));
        (uint256 leftA,) = _owedTo(address(insuranceFund));
        (uint256 leftC,) = _owedTo(address(fundC));
        assertEq(leftA, 0, "A's advance was not collected");
        assertGt(leftC, 0, "C's advance was also collected");
        _assertTotalIsTheSumOfTheParts();

        // it is booked for the fund that advanced it, not under A's market, whose fund is now C's
        assertEq(_booked(insuranceFund), advanceA, "recovery not booked for the original fund");
        assertEq(_booked(fundC), 0, "recovery booked for the replacement fund");
        assertEq(clearingHouse.fundingSurplus(ETH_PERP), surplusA, "recovery booked under the market");

        clearingHouse.sweepRecoveredAdvances(address(insuranceFund), address(usdc));
        assertEq(_tracked(insuranceFund), oldFundAfterAdvance + advanceA, "original fund not repaid");
        assertEq(_booked(insuranceFund), 0);
        assertEq(vault.balanceOf(address(insuranceFund), address(usdc)), 0, "vault balance left");

        // sweeping A's market, which now resolves to the replacement fund, pays it none of the recovery
        if (surplusA != 0) clearingHouse.sweepFundingSurplus(ETH_PERP);
        assertEq(_tracked(fundC), newFundBefore + surplusA, "replacement fund got the recovery");
    }

    function test_PenaltyShareIsRepaidToTheRouterOwedItAfterARotation() public {
        (uint256 advanceA, uint256 advanceC) = _liquidateBoth();
        (, uint256 penaltyA) = _owedTo(address(feeRouter));
        (, uint256 penaltyC) = _owedTo(address(routerC));
        assertGt(penaltyA, 0, "no penalty share owed to A's router");
        _swapRoutes();
        uint256 pendingA0 = _pendingPenalties(feeRouter);
        uint256 pendingC0 = _pendingPenalties(routerC);
        uint256 badDebt0 = clearingHouse.totalBadDebt();

        // both advances and A's penalty share (the older one) are repaid
        fundAndDeposit(dave, advanceA + advanceC + penaltyA);
        clearingHouse.recoupLiquidationDebt(dave, address(usdc));
        assertEq(_pendingPenalties(feeRouter) - pendingA0, penaltyA, "share not booked for the original router");
        assertEq(_pendingPenalties(routerC), pendingC0, "share booked for the replacement router");
        assertEq(badDebt0 - clearingHouse.totalBadDebt(), penaltyA, "recovered share still bad debt");
        (, uint256 left) = _owedTo(address(routerC));
        assertEq(left, penaltyC, "C's share collected");
        _assertTotalIsTheSumOfTheParts();

        uint256 routerTokens = usdc.balanceOf(address(feeRouter)) + _tracked(insuranceFund);
        clearingHouse.sweepFees(address(feeRouter), address(usdc));
        assertGe(usdc.balanceOf(address(feeRouter)) + _tracked(insuranceFund) - routerTokens, penaltyA, "share not paid");
    }

    function test_MarketLiquidatedBeforeAndAfterARotationOwesBothFunds() public {
        // A's first liquidation is a partial one before the rotation, the rest follows after it
        setOraclePrice(GAP_PRICE);
        _moveMark(vamm, ETH_PERP, GAP_PRICE);
        _moveMark(vammC, MARKET_C, GAP_PRICE);
        liquidateFully(dave, MARKET_C, restorer);
        uint256 paidA0 = insuranceFund.totalPaid();
        uint256 paidC0 = fundC.totalPaid();
        vm.prank(liquidator);
        clearingHouse.liquidate(dave, ETH_PERP, SIZE / 2, 0);
        uint256 firstAdvance = insuranceFund.totalPaid() - paidA0;
        assertGt(firstAdvance, 0, "first call drew nothing from A's fund");
        (uint256 owedCBefore,) = _owedTo(address(fundC));

        _swapRoutes();
        if (clearingHouse.getPosition(dave, ETH_PERP).size != 0) liquidateFully(dave, ETH_PERP, restorer);
        uint256 secondAdvance = fundC.totalPaid() - paidC0;
        assertGt(secondAdvance, 0, "second call drew nothing from A's new fund");
        assertEq(insuranceFund.totalPaid() - paidA0, firstAdvance, "old fund paid after the rotation");

        (uint256 owedA,) = _owedTo(address(insuranceFund));
        (uint256 owedC,) = _owedTo(address(fundC));
        assertEq(owedA, firstAdvance, "first advance not owed to the old fund");
        assertEq(owedC - owedCBefore, secondAdvance, "second advance not owed to the new fund");
        _assertTotalIsTheSumOfTheParts();

        // full repayment: each fund gets back what it advanced
        (uint256 advances, uint256 penalties,) = clearingHouse.liquidationDebts(dave, address(usdc));
        fundAndDeposit(dave, advances + penalties);
        clearingHouse.recoupLiquidationDebt(dave, address(usdc));
        (advances, penalties,) = clearingHouse.liquidationDebts(dave, address(usdc));
        assertEq(advances + penalties, 0, "debt left");
        assertEq(_booked(insuranceFund), owedA, "old fund's booking");
        assertEq(_booked(fundC), owedC, "new fund's booking");
        _assertTotalIsTheSumOfTheParts();
        vm.expectRevert();
        clearingHouse.liquidationDebtRecipients(dave, address(usdc), 0);
    }

    function test_PartialRepaymentAfterARotationPaysAdvancesFirstOldestFirst() public {
        (uint256 advanceA, uint256 advanceC) = _liquidateBoth();
        _swapRoutes();
        (, uint256 penaltyA) = _owedTo(address(feeRouter));
        uint256 pendingA0 = _pendingPenalties(feeRouter);

        fundAndDeposit(dave, advanceA + advanceC / 2);
        clearingHouse.recoupLiquidationDebt(dave, address(usdc));
        assertEq(_booked(insuranceFund), advanceA, "older advance not repaid first");
        assertEq(_booked(fundC), advanceC / 2, "newer advance");
        assertEq(_pendingPenalties(feeRouter), pendingA0, "penalty share paid before the advances");
        _assertTotalIsTheSumOfTheParts();

        fundAndDeposit(dave, advanceC - advanceC / 2 + penaltyA);
        clearingHouse.recoupLiquidationDebt(dave, address(usdc));
        assertEq(_booked(fundC), advanceC, "newer advance not completed");
        assertEq(_pendingPenalties(feeRouter) - pendingA0, penaltyA, "older penalty share not next");
        _assertTotalIsTheSumOfTheParts();
    }

    function test_FundThatCannotBePaidDoesNotBlockTheDebtorAndCanBeRerouted() public {
        (uint256 advanceA, uint256 advanceC) = _liquidateBoth();
        (, uint256 penaltyA) = _owedTo(address(feeRouter));
        (, uint256 penaltyC) = _owedTo(address(routerC));
        _swapRoutes();
        // the fund that advanced for A is retired: no market uses it and it stops accepting the
        // clearing house
        vm.startPrank(admin);
        marketRegistry.setMarketParams(MARKET_C, TRADE_FEE_BPS, address(routerC), address(fundC));
        insuranceFund.setAuthorized(address(clearingHouse), false);
        vm.stopPrank();

        // dave's own calls still go through: the recovery only moves inside the vault
        fundAndDeposit(dave, advanceA + advanceC + penaltyA + penaltyC + 100e18);
        vm.prank(dave);
        clearingHouse.withdraw(address(usdc), 100e18);
        (uint256 advances, uint256 penalties,) = clearingHouse.liquidationDebts(dave, address(usdc));
        assertEq(advances + penalties, 0, "debt left");
        assertEq(_booked(insuranceFund), advanceA);
        assertEq(vault.balanceOf(address(insuranceFund), address(usdc)), advanceA, "booking not backed");

        // the sweep to that fund reverts and leaves the amount booked
        vm.expectRevert(bytes("IF: not authorized"));
        clearingHouse.sweepRecoveredAdvances(address(insuranceFund), address(usdc));
        assertEq(_booked(insuranceFund), advanceA);

        // only the owner can move it, and only to a fund of the token
        vm.expectRevert();
        clearingHouse.rerouteRecoveredAdvances(address(insuranceFund), address(fundC), address(usdc));
        vm.startPrank(admin);
        vm.expectRevert(INVALID_FEE_ROUTE);
        clearingHouse.rerouteRecoveredAdvances(address(insuranceFund), address(insuranceFund), address(usdc));
        vm.expectRevert(AMOUNT_ZERO);
        clearingHouse.rerouteRecoveredAdvances(makeAddr("nothing booked"), address(fundC), address(usdc));
        clearingHouse.rerouteRecoveredAdvances(address(insuranceFund), address(fundC), address(usdc));
        vm.stopPrank();
        assertEq(_booked(insuranceFund), 0);
        assertEq(_booked(fundC), advanceA + advanceC);
        assertEq(vault.balanceOf(address(fundC), address(usdc)), advanceA + advanceC, "rerouted booking not backed");

        uint256 tracked = _tracked(fundC);
        clearingHouse.sweepRecoveredAdvances(address(fundC), address(usdc));
        assertEq(_tracked(fundC) - tracked, advanceA + advanceC, "rerouted recovery not paid");
    }

    function test_SweepOnlyPaysWhatIsBookedForAFund() public {
        // an account's own vault balance cannot be swept out through the fund path
        vm.expectRevert(AMOUNT_ZERO);
        clearingHouse.sweepRecoveredAdvances(bob, address(usdc));
        vm.expectRevert(AMOUNT_ZERO);
        clearingHouse.sweepRecoveredAdvances(address(insuranceFund), address(usdc));
    }
}
