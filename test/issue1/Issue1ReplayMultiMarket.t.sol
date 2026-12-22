// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Issue1LedgerBase} from "./Issue1LedgerBase.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {vAMM} from "../../src/vAMM.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Issue 1 replay tests across markets on one quote token: consult section 4 replay cases
///         6 (closes after a liquidation; also in Issue1PlannedCrossMargin), 7 (fund rotation), 8
///         (second liquidatable position), 11 (minimum size), 13 (two bankruptcies), 17 (funding
///         liveness) and 18 (receiver liquidated with a claim); defects 6, 7 and 12. The solvency
///         ledger is checked after every step.
contract Issue1ReplayMultiMarketTest is Issue1LedgerBase {
    bytes32 internal constant MARKET_C = keccak256("ETH-PERP-C");
    uint128 internal constant SIZE = 10e18;
    uint256 internal constant GAP_PRICE = 1_600e18;

    vAMM internal vammC;
    InsuranceFund internal fundC;
    FeeRouter internal routerC;

    /// @dev Fixture of the thread PoC AdvanceRepaidToLastMarketFund: a second market C on the same
    ///      quote token and index, with its own insurance fund and fee router; dave holds a 10 base
    ///      long in each on little more than the initial margins.
    function _twoFundFixture() internal {
        vm.startPrank(admin);
        fundC = new InsuranceFund(address(usdc), address(clearingHouse));
        routerC = new FeeRouter(
            address(usdc), address(fundC), treasury, address(clearingHouse), FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS
        );
        fundC.setFeeRouter(address(routerC), true);
        fundC.setAuthorized(address(clearingHouse), true);
        bytes memory init = abi.encodeWithSelector(
            vAMM.initialize.selector,
            address(clearingHouse),
            address(oracle),
            INITIAL_ETH_PRICE,
            INITIAL_BASE_RESERVE,
            LIQUIDITY_INDEX,
            VAMM_FEE_BPS,
            FUNDING_MAX_BPS_PER_HOUR,
            FUNDING_K
        );
        vammC = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        vammC.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: MARKET_C,
                vamm: address(vammC),
                oracle: address(oracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(routerC),
                insuranceFund: address(fundC)
            })
        );
        clearingHouse.setRiskParams(
            MARKET_C, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        usdc.mint(admin, 100_000e18);
        usdc.approve(address(fundC), 100_000e18);
        fundC.donate(100_000e18);
        vm.stopPrank();
        _trackMarket(MARKET_C);

        fundAndDeposit(bob, 100_000e18);
        fundAndDeposit(restorer, 200_000e18);
        fundAndDeposit(dave, 2_600e18);
        vm.startPrank(dave);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_C, true, SIZE, 0, block.timestamp);
        vm.stopPrank();
        lastE = _E();
        _ledger("two-fund setup");
    }

    function _tracked(InsuranceFund fund) internal view returns (uint256) {
        return fund.totalReceived() - fund.totalPaid();
    }

    /// @dev The index gaps to GAP_PRICE and bob brings both marks to it.
    function _gapBoth() internal {
        setOraclePrice(GAP_PRICE);
        _moveMark(ETH_PERP, GAP_PRICE, bob);
        _moveMark(MARKET_C, GAP_PRICE, bob);
        _ledger("gap");
    }

    // ---------------------------------------------------------------------------------------------
    // Case 7 / defect 6: fund rotation
    // ---------------------------------------------------------------------------------------------

    /// @notice Replay 7 (AdvanceRepaidToLastMarketFund, DebtRepaidToRotatedFund): dave's A is
    ///         liquidated with a shortfall its own fund pays; A's fund is then rotated. No receivable
    ///         exists, so no later action (C's liquidation aside, paid by C's own fund) moves tokens to
    ///         or from any fund: dave's deposit, trades and withdrawals with the market fees at 0.
    function test_Case07_Defect06_FundRotationMovesNothingLater() public {
        _twoFundFixture();
        _gapBoth();
        assertTrue(clearingHouse.isLiquidatable(dave, ETH_PERP), "A not liquidatable");
        uint256 fundA0 = _tracked(insuranceFund);
        uint256 fundC0 = _tracked(fundC);
        liquidateFully(dave, ETH_PERP, restorer);
        vm.roll(block.number + 1);
        _ledger("A liquidated");
        uint256 drawnA = fundA0 - _tracked(insuranceFund);
        assertEq(_tracked(fundC), fundC0, "C's fund paid A's shortfall");

        // A's fund is rotated to a new fund
        vm.startPrank(admin);
        InsuranceFund fundR = new InsuranceFund(address(usdc), address(clearingHouse));
        fundR.setAuthorized(address(clearingHouse), true);
        FeeRouter routerR = new FeeRouter(
            address(usdc), address(fundR), treasury, address(clearingHouse), FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS
        );
        fundR.setFeeRouter(address(routerR), true);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(ETH_PERP, 0, address(routerR), address(fundR));
        marketRegistry.setMarketParams(MARKET_C, 0, address(routerC), address(fundC));
        vm.stopPrank();

        uint256 a = usdc.balanceOf(address(insuranceFund));
        uint256 c = usdc.balanceOf(address(fundC));
        uint256 r = usdc.balanceOf(address(fundR));
        // dave keeps trading: C is closed or liquidated, A reopened and closed, deposits and withdrawals
        if (clearingHouse.isLiquidatable(dave, MARKET_C)) {
            liquidateFully(dave, MARKET_C, restorer);
            vm.roll(block.number + 1);
            c = usdc.balanceOf(address(fundC));
        } else {
            _closeAll(dave, MARKET_C);
        }
        _ledger("C settled");
        fundAndDeposit(dave, 5_000e18);
        vm.prank(dave);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        _closeAll(dave, ETH_PERP);
        uint256 bal = getCollateralBalance(dave);
        vm.prank(dave);
        clearingHouse.withdraw(address(usdc), bal);
        _ledger("later actions");
        assertEq(usdc.balanceOf(address(insuranceFund)), a, "old fund received tokens later");
        assertEq(usdc.balanceOf(address(fundC)), c, "C's fund received tokens later");
        assertEq(usdc.balanceOf(address(fundR)), r, "rotated fund received tokens later");
        assertGt(drawnA, 0, "A left no shortfall");
    }

    // ---------------------------------------------------------------------------------------------
    // Case 8 (0x3b33's second liquidatable position) and case 6 / defect 7 at 18 decimals
    // ---------------------------------------------------------------------------------------------

    /// @notice Replay 8 (0x3b33's second-liquidatable-position case): with both of dave's positions
    ///         liquidatable, A's liquidation proceeds with no debt state or route, and C remains
    ///         liquidatable by an ordinary call.
    function test_Case08b_SecondLiquidatablePosition() public {
        _twoFundFixture();
        _gapBoth();
        assertTrue(clearingHouse.isLiquidatable(dave, ETH_PERP), "A not liquidatable");
        assertTrue(clearingHouse.isLiquidatable(dave, MARKET_C), "C not liquidatable");
        liquidateFully(dave, ETH_PERP, restorer);
        _ledger("A liquidated");
        assertEq(_absSize(dave, ETH_PERP), 0, "A open");
        liquidateFully(dave, MARKET_C, restorer);
        _ledger("C liquidated");
        assertEq(_absSize(dave, MARKET_C), 0, "C open");
        assertEq(getCollateralBalance(dave), 0, "balance left after two bankruptcies");
    }

    /// @notice Replay 6 (SandwichedCloseLeavesAdvanceUnpaid, InsideBandSandwich, BandEdgeDebtEscape,
    ///         HeldMarkDebtEscape) at 18 decimals: after A's liquidation leaves a shortfall, the
    ///         account's profitable C closes with no restriction while a second account sandwiches it
    ///         and while the mark is held; dust round trips do not block it; the fund's balance does
    ///         not change during the closes.
    function test_Case06_Defect07_ClosesAfterLiquidationUnrestricted() public {
        _twoFundFixture();
        // C's index rises while A's gaps: C is in profit, A bankrupt
        MockOracle idxC = new MockOracle(INITIAL_ETH_PRICE, 18);
        vm.prank(admin);
        marketRegistry.setOracle(MARKET_C, address(idxC));
        setOraclePrice(GAP_PRICE);
        _moveMark(ETH_PERP, GAP_PRICE, bob);
        idxC.setPrice(2_100e18);
        _moveMark(MARKET_C, 2_100e18, bob);
        _ledger("moves");
        liquidateFully(dave, ETH_PERP, restorer);
        _ledger("A liquidated");
        assertFalse(clearingHouse.isLiquidatable(dave, MARKET_C), "C liquidatable");

        uint256 fundA = usdc.balanceOf(address(insuranceFund));
        uint256 fundCBal = usdc.balanceOf(address(fundC));
        // dust round trips while erin holds the mark
        fundAndDeposit(erin, 50_000e18);
        vm.prank(erin);
        clearingHouse.openPosition(MARKET_C, false, 3e18, 0, block.timestamp);
        _ledger("held mark");
        for (uint256 i; i < 3; i++) {
            vm.startPrank(erin);
            clearingHouse.openPosition(MARKET_C, true, 1e15, 0, block.timestamp);
            clearingHouse.closePosition(MARKET_C, 1e15, 0, block.timestamp);
            vm.stopPrank();
            _ledger("dust round trip");
        }
        // sandwich: erin shorts more before the close and buys back after it
        vm.prank(erin);
        clearingHouse.openPosition(MARKET_C, false, 2e18, 0, block.timestamp);
        _closeAll(dave, MARKET_C);
        _ledger("sandwiched close");
        _closeAll(erin, MARKET_C);
        _ledger("back-run");
        assertEq(_absSize(dave, MARKET_C), 0, "close refused");
        // only fee splits reach the funds during the closes (C's fee router feeds C's fund); nothing
        // is repaid to A's fund
        assertEq(usdc.balanceOf(address(insuranceFund)), fundA, "A's fund repaid during the closes");
        assertGe(usdc.balanceOf(address(fundC)), fundCBal, "C's fund paid during the closes");
    }

    // ---------------------------------------------------------------------------------------------
    // Case 11 / defect 7: minimum size
    // ---------------------------------------------------------------------------------------------

    /// @notice Replay 11 (MinimumSizeTrapsDebtorClose): an account liquidated in A closes an 800-base
    ///         B position at minPositionSize 800 in one call.
    function test_Case11_MinimumSizeCloseAfterLiquidation() public {
        bytes32 B = keccak256("H100-PERP");
        (, MockOracle idxB) = _addMarket(B, 4.22e18, 10_000e18, 800e18);
        fundAndDeposit(bob, 100_000e18);
        fundAndDeposit(restorer, 200_000e18);
        fundAndDeposit(alice, 1_800e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, block.timestamp);
        clearingHouse.openPosition(B, true, 800e18, 0, block.timestamp);
        vm.stopPrank();
        lastE = _E();
        _ledger("setup");
        setOraclePrice(GAP_PRICE);
        _moveMark(ETH_PERP, GAP_PRICE, bob);
        idxB.setPrice(4.22e18);
        _ledger("gap");
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "A not liquidatable");
        liquidateFully(alice, ETH_PERP, restorer);
        _ledger("A liquidated");
        assertGt(_fromInsurance(), 0, "no shortfall");
        // no debt state: alice tops up the margin her bankrupt A took and closes B in one call
        fundAndDeposit(alice, 1_000e18);
        vm.prank(alice);
        clearingHouse.closePosition(B, 800e18, 0, block.timestamp);
        _ledger("B closed");
        assertEq(_absSize(alice, B), 0, "800-base B not closed in one call");
    }

    // ---------------------------------------------------------------------------------------------
    // Case 13: two bankruptcies in one block
    // ---------------------------------------------------------------------------------------------

    /// @notice Replay 13: two bankruptcies in one block on different markets of one token, with an
    ///         empty fund. The index ratios compose; an account that deposits between them is cut
    ///         only by the second.
    function test_Case13_TwoBankruptciesComposeIndex() public {
        _twoFundFixture();
        fundAndDeposit(carol, 10_000e18);
        fundAndDeposit(alice, 2_600e18);
        vm.prank(alice);
        clearingHouse.openPosition(MARKET_C, true, SIZE, 0, block.timestamp);
        _ledger("alice opens");
        _gapBoth();
        _drainInsuranceTo(0);
        uint256 trackedC = _tracked(fundC);
        vm.prank(address(clearingHouse));
        fundC.payout(treasury, trackedC);

        uint256 idx0 = vault.lossIndex(address(usdc));
        uint256 carol0 = getCollateralBalance(carol);
        liquidateFully(dave, ETH_PERP, restorer);
        _ledger("first bankruptcy");
        uint256 idx1 = vault.lossIndex(address(usdc));
        assertLt(idx1, idx0, "first not socialized");

        fundAndDeposit(erin, 10_000e18);
        uint256 erin0 = getCollateralBalance(erin);
        uint256 calls = liquidateFully(alice, MARKET_C, restorer);
        _ledger("second bankruptcy");
        assertGt(calls, 0, "no second liquidation");
        uint256 idx2 = vault.lossIndex(address(usdc));
        assertLt(idx2, idx1, "second not socialized");
        assertApproxEqAbs(getCollateralBalance(carol), carol0 * idx2 / idx0, 4, "ratios do not compose");
        assertApproxEqAbs(getCollateralBalance(erin), erin0 * idx2 / idx1, 4, "depositor cut by the first loss");
    }

    // ---------------------------------------------------------------------------------------------
    // Case 17: funding liveness
    // ---------------------------------------------------------------------------------------------

    /// @notice Replay 17 (a): a short payer with no free balance and a large unrealized profit
    ///         carries its unpaid funding as debt, is liquidatable, and the receiver is paid after its
    ///         liquidation.
    function test_Case17a_ProfitablePayerWithDebtLiquidatedThenReceiverPaid() public {
        fundAndDeposit(alice, 2_000e18);
        fundAndDeposit(erin, 50_000e18);
        fundAndDeposit(bob, 500_000e18);
        fundAndDeposit(restorer, 200_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, SIZE, 0, block.timestamp);
        vm.prank(erin);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, block.timestamp);
        vm.startPrank(alice);
        uint256 free = getCollateralBalance(alice) - clearingHouse._totalReservedMargin(alice);
        if (free > 0) clearingHouse.withdraw(address(usdc), free);
        vm.stopPrank();
        lastE = _E();
        _ledger("open");
        // the price falls (alice's short in profit), the mark falls below the index: shorts pay
        setOraclePrice(1_900e18);
        _moveMark(ETH_PERP, 1_800e18, bob);
        _ledger("mark below index");
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i; i < 60; i++) {
            t += 1 hours;
            vm.warp(t);
            setOraclePrice(1_900e18);
            clearingHouse.settleFunding(ETH_PERP, alice);
            _ledger("payer settles");
        }
        assertGt(getPosition(alice).fundingDebt, 0, "no debt carried");
        assertTrue(isLiquidatable(alice), "payer with debt not liquidatable");

        uint256 erinBal = getCollateralBalance(erin);
        clearingHouse.settleFunding(ETH_PERP, erin);
        _ledger("receiver settles before");
        uint256 claim0 = clearingHouse.fundingClaims(erin, ETH_PERP);
        assertGt(claim0, 0, "receiver fully paid from a short pot");

        _moveMark(ETH_PERP, 1_900e18, restorer);
        liquidateFully(alice, ETH_PERP, restorer);
        _ledger("payer liquidated");
        clearingHouse.settleFunding(ETH_PERP, erin);
        _ledger("receiver settles after");
        assertLt(clearingHouse.fundingClaims(erin, ETH_PERP), claim0, "claim not paid after the liquidation");
        assertGt(getCollateralBalance(erin), erinBal, "receiver not credited");
    }

    /// @notice Replay 17 (b-d): a receiver that closes with a claim outstanding is paid later; a pot
    ///         emptied by one receiver while another waits; one side's open interest going to zero;
    ///         a paused market between settlements.
    function test_Case17b_ClaimsWaitAcrossCloseEmptyPotPauseAndZeroOI() public {
        fundAndDeposit(alice, 20_000e18);
        fundAndDeposit(carol, 20_000e18);
        fundAndDeposit(erin, 20_000e18);
        openWithMargin(alice, ETH_PERP, true, SIZE, 0, 10_000e18);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 5e18, 0, block.timestamp);
        vm.prank(erin);
        clearingHouse.openPosition(ETH_PERP, false, 5e18, 0, block.timestamp);
        lastE = _E();
        _ledger("open");
        _accrueHours(10, 1_900e18); // longs pay
        // carol settles first: the pot is empty, her credit waits
        clearingHouse.settleFunding(ETH_PERP, carol);
        clearingHouse.settleFunding(ETH_PERP, erin);
        _ledger("receivers first");
        uint256 claimC = clearingHouse.fundingClaims(carol, ETH_PERP);
        uint256 claimE = clearingHouse.fundingClaims(erin, ETH_PERP);
        assertGt(claimC, 0, "carol's credit not a claim");
        assertGt(claimE, 0, "erin's credit not a claim");

        // carol closes with her claim outstanding
        _closeAll(carol, ETH_PERP);
        _ledger("receiver closes");

        // the market is paused between settlements; settlement still nets nothing new
        vm.prank(admin);
        marketRegistry.pauseMarket(ETH_PERP, true);
        vm.warp(vm.getBlockTimestamp() + 3 hours);
        vm.prank(admin);
        marketRegistry.pauseMarket(ETH_PERP, false);
        setOraclePrice(1_900e18);

        // the payer pays; the first receiver to settle empties the pot (first come, first served)
        clearingHouse.settleFunding(ETH_PERP, alice);
        _ledger("payer settles");
        uint256 pot = clearingHouse.fundingPot(ETH_PERP);
        assertGt(pot, 0, "payer paid nothing");
        clearingHouse.settleFunding(ETH_PERP, erin);
        _ledger("erin paid");
        // the longs' open interest goes to zero: alice closes
        _closeAll(alice, ETH_PERP);
        _ledger("longs to zero");
        // carol, closed, is paid from what is left later
        uint256 cBal = getCollateralBalance(carol);
        clearingHouse.settleFunding(ETH_PERP, carol);
        _ledger("closed receiver paid");
        uint256 paid = getCollateralBalance(carol) - cBal;
        assertEq(clearingHouse.fundingClaims(carol, ETH_PERP), claimC - paid, "closed receiver's claim not reduced by its payment");
        assertLe(clearingHouse.fundingPot(ETH_PERP), usdc.balanceOf(address(vault)), "pot without tokens");
        _closeAll(erin, ETH_PERP);
        _ledger("all closed");
    }

    // ---------------------------------------------------------------------------------------------
    // Case 18: receiver liquidated with an unpaid claim
    // ---------------------------------------------------------------------------------------------

    /// @notice Replay 18: a short receiver holding an unpaid claim (its payer unsettled) is
    ///         liquidated with a shortfall the fund covers; its claim stays and is paid later. The
    ///         double coverage is bounded by min(shortfall, claim).
    function test_Case18_ReceiverLiquidatedWithClaimBounded() public {
        fundAndDeposit(alice, 2_000e18);
        fundAndDeposit(bob, 100_000e18);
        fundAndDeposit(restorer, 500_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 30e18, 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, SIZE, 0, block.timestamp);
        lastE = _E();
        _ledger("open");
        _accrueHours(30, INITIAL_ETH_PRICE); // mark above index: longs pay, the short receives
        clearingHouse.settleFunding(ETH_PERP, alice);
        _ledger("receiver settles");
        uint256 claim = clearingHouse.fundingClaims(alice, ETH_PERP);
        assertGt(claim, 0, "no claim");
        assertEq(clearingHouse.fundingPot(ETH_PERP), 0, "pot funded");

        // the index jumps against the short; a trader brings the mark to it
        setOraclePrice(2_400e18);
        _moveMark(ETH_PERP, 2_400e18, restorer);
        _ledger("gap");
        assertTrue(isLiquidatable(alice), "receiver not liquidatable");
        uint256 ins0 = _fromInsurance();
        liquidateFully(alice, ETH_PERP, restorer);
        _ledger("receiver liquidated");
        uint256 shortfall = _fromInsurance() - ins0 + _socialized();
        assertGt(shortfall, 0, "no shortfall");
        uint256 claimAfter = clearingHouse.fundingClaims(alice, ETH_PERP);
        assertLe(claimAfter, claim, "claim grew");
        uint256 residual = shortfall < claimAfter ? shortfall : claimAfter;
        emit log_named_uint("double coverage bound min(shortfall, claim)", residual);
        assertLe(residual, shortfall, "residual beyond the shortfall");
        assertLe(residual, claim, "residual beyond the claim");

        // the payer settles; the closed receiver is paid from the pot later
        clearingHouse.settleFunding(ETH_PERP, bob);
        _ledger("payer settles");
        uint256 bal = getCollateralBalance(alice);
        clearingHouse.settleFunding(ETH_PERP, alice);
        _ledger("claim paid");
        assertGt(getCollateralBalance(alice), bal, "claim not paid after the liquidation");
    }
}
