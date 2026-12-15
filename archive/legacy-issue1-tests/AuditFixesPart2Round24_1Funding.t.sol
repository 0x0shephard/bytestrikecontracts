// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {TransferFeeQuoteToken} from "./AuditFixesPart2Review1.t.sol";
import {Round19DebtSettlementBase} from "./AuditFixesPart2Round19_1.t.sol";

/// @notice Finding 1, funding credit gap. A payer can owe more funding than its vault balance pays
///         while the receivers are credited in full. The unpaid part (its funding debt less the
///         surplus share no receiver was credited) is now advanced into the vault by the market's
///         insurance fund at the settlement that leaves it unpaid, so the receivers and every other
///         depositor can withdraw what their balances say. The advance is recorded against the
///         position (ClearingHouse.fundingAdvances) and goes back to the fund (recoveredAdvances) as
///         the debt is paid; what a liquidation cannot collect of it stays owed to the fund as
///         liquidation debt and is not drawn a second time.
contract AuditFixesPart2Round24_1FundingTest is BaseTest {
    address internal carol;
    address internal restorer;

    uint256 internal constant HOURS = 40;
    uint256 internal constant LOW_INDEX = 1_900e18;
    uint256 internal constant DUST = 100;

    function setUp() public override {
        super.setUp();
        carol = makeAddr("carol");
        restorer = makeAddr("restorer");
        fundAndDeposit(alice, 1_250e18);
        fundAndDeposit(bob, 100_000e18);
        fundAndDeposit(carol, 10_000e18);
        fundAndDeposit(restorer, 200_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0, block.timestamp);
    }

    // ------------------------------------------------------------------ helpers

    // every balance in the vault plus the funding surplus booked for the fund
    function _claims() internal view returns (uint256) {
        return getCollateralBalance(alice) + getCollateralBalance(bob) + getCollateralBalance(carol)
            + getCollateralBalance(restorer) + getCollateralBalance(liquidator)
            + getCollateralBalance(address(feeRouter)) + getCollateralBalance(address(insuranceFund))
            + clearingHouse.fundingSurplus(ETH_PERP);
    }

    function _tokens() internal view returns (uint256) {
        return usdc.balanceOf(address(vault));
    }

    function _assertBacked(string memory what) internal view {
        assertGe(_tokens(), _claims(), what);
    }

    function _advance(address who) internal view returns (uint256 units, address fund) {
        (units, fund) = clearingHouse.fundingAdvances(who, ETH_PERP);
    }

    // token units of a position's funding debt that receivers were credited for
    function _owedUnits(address who) internal view returns (uint256) {
        IClearingHouse.PositionView memory p = clearingHouse.getPosition(who, ETH_PERP);
        uint256 owed = p.fundingDebt - p.fundingDebtSurplus;
        return (owed + 1e18 / USDC_UNIT - 1) / (1e18 / USDC_UNIT);
    }

    function _fundPaid() internal view returns (uint256) {
        return insuranceFund.totalPaid();
    }

    // funding accrues for HOURS hours with the index under the mark (longs pay); both sides are
    // settled every hour unless `payerUnsettled`, and the vault backs every balance after each
    function _accrue(bool payerUnsettled) internal {
        uint256 t = block.timestamp;
        for (uint256 i; i < HOURS; ++i) {
            t += 3600;
            vm.warp(t);
            setOraclePrice(LOW_INDEX);
            settleFunding(bob);
            if (!payerUnsettled) {
                settleFunding(alice);
                _assertBacked("vault short after a settlement");
            }
        }
    }

    function _withdrawAll(address who) internal {
        uint256 bal = getCollateralBalance(who);
        vm.prank(who);
        clearingHouse.withdraw(address(usdc), bal);
        assertEq(getCollateralBalance(who), 0);
    }

    function _closeAll(address who) internal {
        int256 s = getPosition(who).size;
        if (s == 0) return;
        vm.prank(who);
        clearingHouse.closePosition(ETH_PERP, uint128(uint256(s > 0 ? s : -s)), 0, block.timestamp);
    }

    function _insuranceDebt(address who) internal view returns (uint256 insurance) {
        (insurance,,) = clearingHouse.liquidationDebts(who, address(usdc));
    }

    function _recovered() internal view returns (uint256) {
        return clearingHouse.recoveredAdvances(address(insuranceFund), address(usdc));
    }

    // the fund paid out exactly what alice owes it and what it has been repaid, and the only bad debt
    // is the protocol penalty share alice could not pay (owed to the router, not drawn from the fund)
    function _assertFundConserved(uint256 paidBefore) internal view {
        assertEq(
            _fundPaid() - paidBefore, _insuranceDebt(alice) + _recovered(), "fund paid more than it is owed or repaid"
        );
        (, uint256 penalty,) = clearingHouse.liquidationDebts(alice, address(usdc));
        assertEq(clearingHouse.totalBadDebt(), penalty, "bad debt beyond the unpaid penalty share");
    }

    // units booked back to the fund by FundingAdvanceRepaid in `logs`
    function _repaidIn(Vm.Log[] memory logs) internal view returns (uint256 repaid) {
        for (uint256 i; i < logs.length; i++) {
            if (
                logs[i].emitter == address(clearingHouse) && logs[i].topics.length != 0
                    && logs[i].topics[0] == IClearingHouse.FundingAdvanceRepaid.selector
            ) repaid += abi.decode(logs[i].data, (uint256));
        }
    }

    // ------------------------------------------------------------------ the auditor's scenario

    /// The auditor's PoC turned around: the fund advances the payer's unpaid funding at each
    /// settlement, the receiver closes and withdraws, the last depositor withdraws all of hers, and
    /// the payer, liquidatable at once, is liquidated with the fund repaid what was collected and
    /// owed the rest, never drawn twice.
    function test_ReceiverAndLastDepositorWithdrawBeforeThePayerIsLiquidated() public {
        uint256 paidBefore = _fundPaid();
        uint256 trackedBefore = insuranceFund.totalReceived() - paidBefore;
        _accrue(false);

        uint256 debt = getPosition(alice).fundingDebt;
        assertGt(debt, 0, "payer has no unpaid funding");
        (uint256 units, address fund) = _advance(alice);
        assertEq(fund, address(insuranceFund), "advance not from the market's fund");
        assertEq(units, _owedUnits(alice), "advance is not the unpaid funding");
        assertEq(trackedBefore - (insuranceFund.totalReceived() - _fundPaid()), units, "fund did not pay the advance");
        assertTrue(isLiquidatable(alice), "payer not liquidatable");

        _closeAll(bob);
        _withdrawAll(bob);
        _withdrawAll(carol);
        _assertBacked("vault short after the withdrawals");

        liquidateFully(alice, ETH_PERP, restorer);
        assertEq(getPosition(alice).size, 0);
        (units, fund) = _advance(alice);
        assertEq(units, 0, "advance left on a closed position");
        assertEq(fund, address(0));
        _assertFundConserved(paidBefore);
        _closeAll(restorer);
        _assertBacked("vault short after the liquidation");
        assertLe(_tokens() - _claims(), DUST, "tokens unaccounted for");

        // what was recovered goes into the fund
        uint256 recovered = _recovered();
        if (recovered != 0) {
            uint256 held = usdc.balanceOf(address(insuranceFund));
            clearingHouse.sweepRecoveredAdvances(address(insuranceFund), address(usdc));
            assertEq(usdc.balanceOf(address(insuranceFund)) - held, recovered);
        }
    }

    /// The advance costs the fund what the payer's liquidation would have drawn for the same unpaid
    /// funding anyway: a payer settled every hour (advance at each settlement) and one settled only
    /// by the liquidation itself leave the fund the same loss, give or take the rounding of the hourly
    /// debits. So two accounts of one owner washing funding gain nothing beyond what the payer's
    /// liquidation would always have cost the fund, and the payer is liquidatable from its first
    /// advance on.
    function test_AdvanceCostsTheFundNoMoreThanThePayersLiquidation() public {
        uint256 paidBefore = _fundPaid();
        uint256 snap = vm.snapshotState();
        _accrue(true);
        liquidateFully(alice, ETH_PERP, restorer);
        uint256 lossOnce = _fundPaid() - paidBefore - _recovered();
        vm.revertToState(snap);

        _accrue(false);
        liquidateFully(alice, ETH_PERP, restorer);
        uint256 lossHourly = _fundPaid() - paidBefore - _recovered();
        assertGt(lossOnce, 0);
        assertApproxEqAbs(lossHourly, lossOnce, HOURS * 2, "advance changed what the fund loses");
        _assertFundConserved(paidBefore);
    }

    // ------------------------------------------------------------------ repayment

    /// A later deposit and settlement pays part of the debt: the advanced part of the payment goes
    /// back to the fund, and the rest of the advance stays recorded.
    function test_PartialPaymentLaterRepaysThatPartOfTheAdvance() public {
        _accrue(false);
        (uint256 units,) = _advance(alice);
        uint256 part = units / 3;
        fundAndDeposit(alice, part);
        settleFunding(alice);
        (uint256 left,) = _advance(alice);
        assertEq(left, _owedUnits(alice), "advance does not follow the debt");
        assertApproxEqAbs(units - left, part, 1, "payment not credited to the advance");
        assertEq(_recovered(), units - left, "repayment not booked for the fund");
        assertEq(getCollateralBalance(address(insuranceFund)), units - left);
        _assertBacked("vault short after the partial payment");

        uint256 held = usdc.balanceOf(address(insuranceFund));
        clearingHouse.sweepRecoveredAdvances(address(insuranceFund), address(usdc));
        assertEq(usdc.balanceOf(address(insuranceFund)) - held, units - left);
        assertEq(_recovered(), 0);
        _assertBacked("vault short after the sweep");
    }

    /// The payer deposits enough and settles: the debt is paid, the whole advance is booked for the
    /// fund and swept back, and the fund's tracked balance is what it was.
    function test_PayerDepositsAndRepaysTheWholeAdvance() public {
        uint256 trackedBefore = insuranceFund.totalReceived() - _fundPaid();
        _accrue(false);
        (uint256 units,) = _advance(alice);
        assertGt(units, 0);
        fundAndDeposit(alice, units + 1_000e18);
        settleFunding(alice);
        assertEq(getPosition(alice).fundingDebt, 0, "debt left");
        (uint256 left, address fund) = _advance(alice);
        assertEq(left, 0);
        assertEq(fund, address(0));
        assertEq(_recovered(), units, "advance not repaid in full");
        clearingHouse.sweepRecoveredAdvances(address(insuranceFund), address(usdc));
        assertEq(insuranceFund.totalReceived() - _fundPaid(), trackedBefore, "fund not made whole");
        _assertBacked("vault short after the repayment");

        // a second settlement does not repay it again
        settleFunding(alice);
        assertEq(_recovered(), 0);
    }

    /// A payer liquidated at a profit pays its funding debt out of the profit it realizes, and the
    /// fund gets the whole advance back.
    function test_PayerLiquidatedAtAProfitRepaysTheAdvance() public {
        uint256 paidBefore = _fundPaid();
        _accrue(false);
        (uint256 units,) = _advance(alice);
        assertGt(units, 0);
        // the index and the mark rise far enough that alice's long realizes more than its debt
        setOraclePrice(2_300e18);
        (uint256 x, uint256 y) = vamm.getReserves();
        uint256 xTarget = _sqrtBase((x * y / 2_300e18) * 1e18);
        vm.prank(restorer);
        clearingHouse.openPosition(ETH_PERP, true, uint128(x - xTarget), 0, block.timestamp);
        assertTrue(isLiquidatable(alice), "payer with funding debt not liquidatable");
        vm.recordLogs();
        liquidateFully(alice, ETH_PERP, restorer);
        assertEq(_repaidIn(vm.getRecordedLogs()), units, "advance not repaid from the profit");
        assertEq(getPosition(alice).fundingDebt, 0);
        (units,) = _advance(alice);
        assertEq(units, 0);
        _assertFundConserved(paidBefore);
    }

    /// A payer liquidated with nothing left: what the liquidation cannot collect of the advanced
    /// funding stays owed to the fund as liquidation debt and is not drawn again; only the trade loss
    /// beyond it is drawn.
    function test_PayerLiquidatedWithNothingIsNotDrawnTwice() public {
        uint256 paidBefore = _fundPaid();
        _accrue(false);
        (uint256 units,) = _advance(alice);
        uint256 paidAfterAdvance = _fundPaid();
        setOraclePrice(1_700e18);
        vm.recordLogs();
        liquidateFully(alice, ETH_PERP, restorer);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 drawnAtLiquidation = _fundPaid() - paidAfterAdvance;
        assertEq(getPosition(alice).size, 0);
        assertEq(getCollateralBalance(alice), 0, "payer had something left");
        // every unit the fund paid at the liquidation was for the trade loss or the keeper: none of
        // it for the advanced funding, which became debt owed to the fund without a payout
        assertEq(_insuranceDebt(alice), units + drawnAtLiquidation - _recovered(), "debt records do not add up");
        uint256 recorded;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == IClearingHouse.LiquidationDebtRecorded.selector) {
                (uint256 ins,) = abi.decode(logs[i].data, (uint256, uint256));
                recorded += ins;
            }
        }
        assertEq(recorded, _insuranceDebt(alice));
        _assertFundConserved(paidBefore);
        _closeAll(restorer);
        _closeAll(bob);
        _assertBacked("vault short at the end");
        assertLe(_tokens() - _claims(), DUST);
    }

    // ------------------------------------------------------------------ the fund

    /// A fund that cannot pay the whole advance pays what it holds and leaves the rest of the gap;
    /// the next settlement after it is topped up advances the rest.
    function test_FundShortOfTheAdvanceLeavesTheGapUntilItCanPay() public {
        uint256 tracked = insuranceFund.totalReceived() - _fundPaid();
        vm.prank(address(clearingHouse));
        insuranceFund.payout(admin, tracked - 50e18);
        assertEq(insuranceFund.totalReceived() - _fundPaid(), 50e18);

        uint256 t = block.timestamp;
        for (uint256 i; i < HOURS; ++i) {
            t += 3600;
            vm.warp(t);
            setOraclePrice(LOW_INDEX);
            settleFunding(bob);
            settleFunding(alice);
        }
        (uint256 units,) = _advance(alice);
        assertEq(units, 50e18, "fund did not pay what it held");
        uint256 owed = _owedUnits(alice);
        assertGt(owed, units);
        // the part the fund could not pay is still a gap, as before
        assertEq(_claims() - _tokens(), owed - units, "gap is not the unadvanced debt");

        usdc.mint(admin, 100_000e18);
        vm.startPrank(admin);
        usdc.approve(address(insuranceFund), 100_000e18);
        insuranceFund.donate(100_000e18);
        vm.stopPrank();
        settleFunding(alice);
        (units,) = _advance(alice);
        assertEq(units, _owedUnits(alice), "top-up not advanced at the next settlement");
        _assertBacked("vault short after the fund was topped up");
        _closeAll(bob);
        _withdrawAll(bob);
        _withdrawAll(carol);
    }

    /// The fund that made an advance is repaid even after the market's fund was rotated, and while
    /// any of its advance is left further advances for the position come from it.
    function test_RotatedFundIsStillRepaid() public {
        _accrue(false);
        (uint256 units,) = _advance(alice);
        vm.startPrank(admin);
        InsuranceFund other = new InsuranceFund(address(usdc), address(clearingHouse));
        FeeRouter otherRouter =
            new FeeRouter(address(usdc), address(other), treasury, address(clearingHouse), 5000, 5000);
        other.setFeeRouter(address(otherRouter), true);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(otherRouter), address(other));
        vm.stopPrank();

        // more unpaid funding: still advanced by the first fund
        vm.warp(block.timestamp + 3600);
        setOraclePrice(LOW_INDEX);
        settleFunding(bob);
        settleFunding(alice);
        (uint256 more, address fund) = _advance(alice);
        assertEq(fund, address(insuranceFund));
        assertGt(more, units);
        _assertBacked("vault short after the rotation");

        fundAndDeposit(alice, more + 1_000e18);
        settleFunding(alice);
        assertEq(_recovered(), more, "first fund not repaid");
        assertEq(clearingHouse.recoveredAdvances(address(other), address(usdc)), 0);
    }

    // ------------------------------------------------------------------ an unsettled payer

    /// A payer nobody has settled has no recorded debt: its debit is still inside its balance, which
    /// it cannot withdraw without a settlement. Anyone can settle it, which records the debt and
    /// makes the advance; the receiver and the last depositor then withdraw.
    function test_UnsettledPayerIsSettledByAnyoneAndAdvanced() public {
        _accrue(true);
        assertEq(getPosition(alice).fundingDebt, 0, "debt recorded without a settlement");
        (uint256 units,) = _advance(alice);
        assertEq(units, 0);
        assertGt(_claims(), _tokens(), "no gap while the payer is unsettled");
        assertTrue(isLiquidatable(alice), "unsettled payer not liquidatable");

        vm.prank(carol);
        clearingHouse.settleFunding(ETH_PERP, alice);
        (units,) = _advance(alice);
        assertGt(units, 0);
        assertEq(units, _owedUnits(alice));
        _assertBacked("vault short after the permissionless settlement");
        _closeAll(bob);
        _withdrawAll(bob);
        _withdrawAll(carol);
    }

    // ------------------------------------------------------------------ token kinds

    /// With a quote token that burns 1% of every transfer, only what the vault received counts as
    /// advanced; each settlement tops the advance up to the unpaid debt, and the repayment books
    /// exactly the units advanced.
    function test_FeeOnTransferQuoteTokenAdvancesWhatTheVaultReceived() public {
        TransferFeeQuoteToken withFee = new TransferFeeQuoteToken();
        vm.etch(address(usdc), address(withFee).code);

        vm.recordLogs();
        _accrueNoCheck();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 advanced;
        uint256 received;
        for (uint256 i; i < logs.length; i++) {
            Vm.Log memory l = logs[i];
            if (l.topics.length == 0) continue;
            if (l.emitter == address(clearingHouse) && l.topics[0] == IClearingHouse.FundingDebtAdvanced.selector) {
                advanced += abi.decode(l.data, (uint256));
            } else if (
                l.emitter == address(usdc) && l.topics[0] == IERC20.Transfer.selector
                    && address(uint160(uint256(l.topics[1]))) == address(insuranceFund)
                    && address(uint160(uint256(l.topics[2]))) == address(vault)
            ) {
                received += abi.decode(l.data, (uint256));
            }
        }
        (uint256 units,) = _advance(alice);
        assertGt(units, 0);
        assertEq(units, advanced, "record is not the sum of the advances");
        assertEq(units, received, "advance counts more than the vault received");
        // each settlement tops up what the last one's fee kept back
        assertLe(_owedUnits(alice) - units, _owedUnits(alice) / 50, "gap not topped up");
        settleFunding(alice);
        (units,) = _advance(alice);
        assertLe(_owedUnits(alice) - units, _owedUnits(alice) / 10_000 + 1, "second settlement did not top up");

        fundAndDeposit(alice, units * 2 + 1_000e18);
        settleFunding(alice);
        assertEq(getPosition(alice).fundingDebt, 0);
        assertEq(_recovered(), units, "repayment is not the units advanced");
    }

    function _accrueNoCheck() internal {
        uint256 t = block.timestamp;
        for (uint256 i; i < HOURS; ++i) {
            t += 3600;
            vm.warp(t);
            setOraclePrice(LOW_INDEX);
            settleFunding(bob);
            settleFunding(alice);
        }
    }

    /// The holding fee is carried as funding debt with an equal surplus share: no receiver is
    /// credited for it, so nothing is advanced for it.
    function test_UnpaidHoldingFeeIsNotAdvanced() public {
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 10_000);
        // alice's balance is spent on margin and fee, so the holding fee is left unpaid
        vm.warp(block.timestamp + 3600);
        settleFunding(bob);
        uint256 t = block.timestamp;
        for (uint256 i; i < 700; ++i) {
            t += 3600;
            vm.warp(t);
            settleFunding(alice);
            if (getPosition(alice).fundingDebt != 0) break;
        }
        IClearingHouse.PositionView memory p = getPosition(alice);
        assertGt(p.fundingDebt, 0, "no holding fee debt");
        assertEq(p.fundingDebt, p.fundingDebtSurplus, "holding fee debt credited to someone");
        (uint256 units,) = _advance(alice);
        assertEq(units, 0, "holding fee advanced");
    }
}

/// @notice The same rules on six-decimal USDC with a 1% haircut (the Round 17/19 fixture), for a
///         payer that owes no liquidation debt and for a debtor whose funding debt is within its
///         grace amount.
contract AuditFixesPart2Round24_1FundingSixDecimalTest is Round19DebtSettlementBase {
    function _advanced(address who, bytes32 marketId) internal view returns (uint256 units) {
        (units,) = clearingHouse.fundingAdvances(who, marketId);
    }

    function _owed6(address who, bytes32 marketId) internal view returns (uint256) {
        IClearingHouse.PositionView memory p = clearingHouse.getPosition(who, marketId);
        return (p.fundingDebt - p.fundingDebtSurplus + 1e12 - 1) / 1e12;
    }

    function _recovered() internal view returns (uint256) {
        return clearingHouse.recoveredAdvances(address(insuranceFund), address(usdc));
    }

    // A long on A pays funding once A's index is revealed under the mark; it has margin and little else.
    function test_SixDecimalPayerIsAdvancedAndRepaysOnLiquidation() public {
        address pam = makeAddr("pam");
        _fundAndDeposit(pam, 250e6);
        vm.prank(pam);
        clearingHouse.openPosition(MARKET_A, true, SIZE_A, 0, block.timestamp);
        // the receiving side: a well-funded short of the same size
        address carl = makeAddr("carl");
        _fundAndDeposit(carl, 50_000e6);
        vm.prank(carl);
        clearingHouse.openPosition(MARKET_A, false, 2 * SIZE_A, 0, block.timestamp);
        // A's index is revealed 2% under the mark: longs pay the funding clamp every hour
        uint256 low = PRICE_A * 98 / 100;
        vm.startPrank(admin);
        _commitReveal(cuA, MARKET_A, low, bytes32(uint256(77)));
        vm.stopPrank();

        uint256 paidBefore = insuranceFund.totalPaid();
        uint256 vaultBefore = usdc.balanceOf(address(vault));
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i; i < 400 && clearingHouse.getPosition(pam, MARKET_A).fundingDebt == 0; ++i) {
            t += 3600;
            vm.warp(t);
            clearingHouse.settleFunding(MARKET_A, pam);
        }
        assertGt(clearingHouse.getPosition(pam, MARKET_A).fundingDebt, 0, "no funding debt");
        uint256 units = _advanced(pam, MARKET_A);
        assertGt(units, 0);
        assertEq(units, _owed6(pam, MARKET_A), "advance is not the unpaid funding in whole units");
        // the account's settlement retries a market left in debt with what the balance still pays, so
        // part of the advance can come back in the same call; it is booked for the fund
        assertEq(insuranceFund.totalPaid() - paidBefore, units + _recovered(), "fund did not pay the advance");
        assertEq(usdc.balanceOf(address(vault)) - vaultBefore, units + _recovered(), "vault did not receive it");
        assertTrue(clearingHouse.isLiquidatable(pam, MARKET_A));

        // the keeper liquidates: the fund is repaid what was collected and owed the rest (B's publisher
        // has kept its index fresh meanwhile)
        vm.startPrank(publisher);
        _commitReveal(cuB, ASSET_B, _indexB(), bytes32(uint256(78)));
        vm.stopPrank();
        uint256 paidMid = insuranceFund.totalPaid();
        for (uint256 calls; calls < 50; ++calls) {
            int256 size = clearingHouse.getPosition(pam, MARKET_A).size;
            if (size == 0 || !clearingHouse.isLiquidatable(pam, MARKET_A)) break;
            vm.prank(liquidator);
            clearingHouse.liquidate(pam, MARKET_A, uint128(uint256(size)), 0);
            _tradeMarkTo(bob, MARKET_A, low);
        }
        assertEq(clearingHouse.getPosition(pam, MARKET_A).size, 0);
        assertEq(_advanced(pam, MARKET_A), 0, "advance left after the liquidation");
        (uint256 insuranceDebt,,) = clearingHouse.liquidationDebts(pam, address(usdc));
        assertEq(
            insuranceFund.totalPaid() - paidBefore,
            insuranceDebt + _recovered(),
            "fund paid more than it is owed or repaid"
        );
        assertLe(insuranceFund.totalPaid() - paidMid, insuranceDebt, "advance drawn again");
    }

    // a second account trades one base against alice's side for one block and closes it again
    function _nudgeAndWait() internal {
        vm.prank(dave);
        clearingHouse.openPosition(MARKET_B, _aliceLong(), 1e18, 0, block.timestamp);
        vm.warp(vm.getBlockTimestamp() + 12);
        vm.prank(dave);
        clearingHouse.closePosition(MARKET_B, 1e18, 0, block.timestamp);
    }

    /// A debtor's funding debt inside its grace amount does not make its position liquidatable; it
    /// is advanced like any other, and the debtor's close repays the liquidation debt and the
    /// advance.
    function test_DebtorWithinItsGraceIsAdvancedAndRepaysOnClose() public {
        _createDebtAt(_aliceLong() ? 1_300e18 : 700e18);
        (uint256 debt,,) = clearingHouse.liquidationDebts(alice, address(usdc));
        _nudgeAndWait();
        uint256 paidBefore = insuranceFund.totalPaid();
        clearingHouse.settleFunding(MARKET_B, alice);
        IClearingHouse.PositionView memory p = clearingHouse.getPosition(alice, MARKET_B);
        assertGt(p.fundingDebt, 0, "no funding debt");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "debtor liquidatable inside the grace");
        uint256 units = _advanced(alice, MARKET_B);
        assertEq(units, _owed6(alice, MARKET_B));
        assertEq(insuranceFund.totalPaid() - paidBefore, units);

        uint256 recoveredBefore = _recovered();
        _aliceCloses(SIZE_B);
        assertEq(_debt(), 0, "close left liquidation debt");
        assertEq(_advanced(alice, MARKET_B), 0, "advance left");
        assertEq(_recovered() - recoveredBefore, debt + units, "fund not repaid its advances");
    }
}
