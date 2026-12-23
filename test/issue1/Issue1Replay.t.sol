// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {Issue1LedgerBase} from "./Issue1LedgerBase.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {vAMM} from "../../src/vAMM.sol";

/// @dev The test quote token after it adopts a 1% transfer fee (burned); same storage layout as
///      MockERC20. Fixture of the thread PoC InsuranceDrawShortWithTransferFee.
contract TransferFeeQuoteToken is MockERC20 {
    uint256 internal constant FEE_BPS = 100;

    constructor() MockERC20("USD Coin", "USDC", 18) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value * FEE_BPS / 10_000;
            super._update(from, address(0), fee);
            super._update(from, to, value - fee);
        } else {
            super._update(from, to, value);
        }
    }
}

/// @notice Issue 1 replay tests (single market): consult section 4 replay cases 1-4, 8-10, 12, 14,
///         15, 19, 20, the Decision 10 case, and defects 1-4, 8-12 of the brief. Every step checks
///         the solvency ledger (Issue1LedgerBase._ledger). Multi-market cases are in
///         Issue1ReplayMultiMarket.t.sol and the planned-scale cross-margin case in
///         Issue1PlannedCrossMargin.t.sol.
contract Issue1ReplayTest is Issue1LedgerBase {
    uint128 internal constant ALICE_SIZE = 30e18;
    uint256 internal constant CAROL_DEPOSIT = 10_000e18;
    uint256 internal constant GAP_INDEX = 1_800e18;
    uint128 internal bobSize;

    // ---------------------------------------------------------------------------------------------
    // Fixtures
    // ---------------------------------------------------------------------------------------------

    /// @dev Original PoC (BadDebtLeavesVaultUnbacked) on a 10x deeper vAMM so that the 30 ETH close
    ///      fits one call within the liquidation fill bound: alice's 30 ETH long on a 4,300 deposit,
    ///      the index gaps to 1,800 and bob's short brings the mark to it; carol never trades.
    function _underwaterLong() internal {
        vm.warp(block.timestamp + 1 days); // past the reset cooldown
        vm.prank(admin);
        vamm.resetReserves(INITIAL_ETH_PRICE, 10 * INITIAL_BASE_RESERVE);
        delete ledgerMarkets;
        _trackMarket(ETH_PERP);

        fundAndDeposit(carol, CAROL_DEPOSIT);
        fundAndDeposit(alice, 4_300e18);
        openWithMargin(alice, ETH_PERP, true, ALICE_SIZE, 0, 1_000e18);
        setOraclePrice(GAP_INDEX);
        fundAndDeposit(bob, 100_000e18);
        (uint256 x, uint256 y) = getReserves();
        bobSize = uint128(_sqrtBase((x * y / GAP_INDEX) * 1e18) - x);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, bobSize, 0, block.timestamp);
        assertTrue(isLiquidatable(alice), "alice should be liquidatable");
        lastE = _E();
        _ledger("setup");
    }

    /// @dev The shortfall the liquidation of the fixture leaves (dry run against a full fund).
    function _dryRunShortfall() internal returns (uint256 shortfall) {
        uint256 snap = vm.snapshotState();
        uint256 before = _fromInsurance();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        shortfall = _fromInsurance() - before + _socialized() + _uncovered();
        vm.revertToState(snap);
    }

    /// @dev Withdraws the user's whole balance; the last withdrawer may be short by the wei-level
    ///      per-fill rounding dust the ledger tolerates (LEDGER_TOL), so it takes what is there.
    function _withdrawAll(address user) internal {
        uint256 b = getCollateralBalance(user);
        uint256 t = usdc.balanceOf(address(vault));
        if (b > t) {
            assertLe(b - t, LEDGER_TOL, "vault short beyond rounding dust");
            b = t;
        }
        if (b == 0) return;
        uint256 w = usdc.balanceOf(user);
        vm.prank(user);
        clearingHouse.withdraw(address(usdc), b);
        assertEq(usdc.balanceOf(user) - w, b, "withdrawal short");
    }

    // ---------------------------------------------------------------------------------------------
    // Case 1 / defect 1: loss beyond the balance
    // ---------------------------------------------------------------------------------------------

    /// @notice Replay 1 (BadDebtLeavesVaultUnbacked): the fund pays the shortfall into the vault, no
    ///         keeper is paid by the fund, nothing is bad debt, and Bob then Carol withdraw in full.
    function test_Case01_Defect01_FundPaysShortfallAndEveryoneWithdraws() public {
        _underwaterLong();
        uint256 shortfall = _dryRunShortfall();
        assertGt(shortfall, 0, "fixture leaves no shortfall");
        uint256 fundBefore = _trackedInsurance();
        uint256 vaultTokens = usdc.balanceOf(address(vault));
        uint256 keeperWallet = usdc.balanceOf(liquidator);

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        _ledger("liquidation");
        assertEq(getPosition(alice).size, 0, "not closed in one call");
        assertEq(getCollateralBalance(alice), 0, "alice's balance not used first");
        assertEq(fundBefore - _trackedInsurance(), shortfall, "fund did not pay the shortfall");
        assertEq(usdc.balanceOf(address(vault)) - vaultTokens, shortfall, "draw did not enter the vault");
        assertEq(usdc.balanceOf(liquidator), keeperWallet, "fund paid the keeper");
        assertEq(getCollateralBalance(liquidator), 0, "keeper paid beyond what alice had left");
        assertEq(clearingHouse.totalBadDebt(), 0, "covered loss recorded as bad debt");
        assertEq(_socialized() + _uncovered(), 0, "covered loss socialized");

        _closeAll(bob, ETH_PERP);
        _ledger("bob close");
        _withdrawAll(bob);
        _ledger("bob withdraw");
        _withdrawAll(carol);
        assertApproxEqAbs(usdc.balanceOf(carol), CAROL_DEPOSIT, LEDGER_TOL, "last depositor short");
        _ledger("carol withdraw");
        assertGe(usdc.balanceOf(address(vault)) + LEDGER_TOL, vault.totalBalances(address(usdc)), "balances unbacked");
    }

    /// @notice Replay 1, empty fund: every balance is cut by the same ratio, the sum cut equals the
    ///         shortfall, and both withdraw what is left.
    function test_Case01b_EmptyFundSocializesProRata() public {
        _underwaterLong();
        uint256 shortfall = _dryRunShortfall();
        _drainInsuranceTo(0);
        uint256 bob0 = getCollateralBalance(bob);
        uint256 carol0 = getCollateralBalance(carol);
        uint256 idx0 = vault.lossIndex(address(usdc));

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        _ledger("liquidation");
        uint256 idx1 = vault.lossIndex(address(usdc));
        assertLt(idx1, idx0, "index not cut");
        assertEq(_socialized(), shortfall, "socialized differs from the shortfall");
        uint256 bob1 = getCollateralBalance(bob);
        uint256 carol1 = getCollateralBalance(carol);
        assertApproxEqAbs(carol1, carol0 * idx1 / idx0, 2, "carol not cut by the index ratio");
        assertApproxEqAbs(bob1, bob0 * idx1 / idx0, 2, "bob not cut by the index ratio");
        assertApproxEqAbs((bob0 - bob1) + (carol0 - carol1), shortfall, 4, "sum cut differs from the shortfall");
        assertEq(clearingHouse.totalBadDebt(), shortfall, "statistic differs from socialized");

        _closeAll(bob, ETH_PERP);
        _ledger("bob close");
        _withdrawAll(bob);
        _withdrawAll(carol);
        _ledger("withdrawals");
    }

    // ---------------------------------------------------------------------------------------------
    // Case 2 / defect 2: zero-fee voluntary close
    // ---------------------------------------------------------------------------------------------

    /// @notice Replay 2: with a zero market fee, a voluntary close whose loss on the curve exceeds the
    ///         balance reverts; repeating it from two accounts moves no fund tokens.
    function test_Case02_Defect02_VoluntaryLossBeyondBalanceReverts() public {
        IMarketRegistry.Market memory m = marketRegistry.getMarket(ETH_PERP);
        _setMarketFee(ETH_PERP, m, 0);
        fundAndDeposit(alice, 5_200e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, ALICE_SIZE, 0, block.timestamp);
        fundAndDeposit(dave, 15_000e18);
        vm.prank(dave);
        clearingHouse.openPosition(ETH_PERP, true, ALICE_SIZE, 0, block.timestamp);
        fundAndDeposit(bob, 500_000e18);
        // bob pushes the mark far below the entries while the index stays at 2,000
        _moveMark(ETH_PERP, 1_500e18, bob);
        lastE = _E();
        _ledger("setup");
        uint256 fund = usdc.balanceOf(address(insuranceFund));
        uint256 tokens = usdc.balanceOf(address(vault));

        for (uint256 i; i < 2; i++) {
            address who = i == 0 ? alice : dave;
            vm.prank(who);
            vm.expectRevert();
            clearingHouse.closePosition(ETH_PERP, ALICE_SIZE, 0, block.timestamp);
        }
        assertEq(usdc.balanceOf(address(insuranceFund)), fund, "fund tokens moved");
        assertEq(usdc.balanceOf(address(vault)), tokens, "vault tokens moved");
        assertEq(_fromInsurance(), 0, "insurance drawn outside a liquidation");
        _ledger("reverted closes");
    }

    // ---------------------------------------------------------------------------------------------
    // Case 3 / defects 3 and 12: two-account round on the planned H100 parameters
    // ---------------------------------------------------------------------------------------------

    /// @notice Replay 3 (0x3b33's round, fixture of AuditFixesPart2LiquidationImpact): the long account
    ///         sits at the maintenance edge with its entry far above the index, the short account
    ///         brings the mark to the index and buys back between capped liquidation calls. The fill
    ///         is bounded, the fund pays at most the long's equity below maintenance, the pair ends
    ///         with no gain.
    function test_Case03_Defect03_Defect12_TwoAccountRoundCapped() public {
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 1_000, 500, 200, PENALTY_CAP, 0, 0);
        uint128 size = 100 ether;
        fundAndDeposit(dave, 100_000e18);
        vm.startPrank(dave);
        clearingHouse.openPosition(ETH_PERP, true, 1 ether, 0, block.timestamp);
        clearingHouse.addMargin(ETH_PERP, 8_000e18);
        clearingHouse.openPosition(ETH_PERP, true, size - 1 ether, 0, block.timestamp);
        uint256 free = getCollateralBalance(dave) - clearingHouse._totalReservedMargin(dave);
        clearingHouse.withdraw(address(usdc), free);
        vm.stopPrank();
        uint256 longIn = 100_000e18 - free;

        IClearingHouse.PositionView memory pos = clearingHouse.getPosition(dave, ETH_PERP);
        uint256 s = uint256(pos.size);
        uint256 edge = ((pos.entryPriceX18 * s / 1e18 - pos.margin) * 1e18 / s) * 10_000 / (10_000 - 500);
        setOraclePrice(edge - edge / 10_000);
        assertTrue(clearingHouse.isLiquidatable(dave, ETH_PERP), "long not at the edge");
        uint256 index = oracle.getPrice();

        uint256 shortIn = 100_000e18;
        fundAndDeposit(erin, shortIn);
        _moveMarkUnfeed(index, erin);
        lastE = _E();
        _ledger("setup");

        // the long's equity below maintenance: the only shortfall bounded fills can produce
        int256 eq = int256(pos.margin) + (int256(index) - int256(pos.entryPriceX18)) * int256(s) / 1e18;
        uint256 mm = (s * index / 1e18) * 500 / 10_000;
        uint256 legit = eq < int256(mm) ? mm - uint256(eq) + 1e15 : 0;
        uint256 bound = index * (10_000 - 300) / 10_000;

        for (uint256 i; i < 20 && _absSize(dave, ETH_PERP) != 0; i++) {
            (uint256 x0, uint256 yA) = getReserves();
            uint128 req = _absSize(dave, ETH_PERP);
            vm.prank(liquidator);
            clearingHouse.liquidate(dave, ETH_PERP, req, 0);
            vm.roll(vm.getBlockNumber() + 1);
            _ledger("liquidation call");
            (uint256 x1, uint256 yB) = getReserves();
            assertGe((yA - yB) * 1e18 / (x1 - x0), bound, "fill beyond the bound");
            vm.prank(erin);
            clearingHouse.closePosition(ETH_PERP, uint128(x1 - x0), 0, block.timestamp);
            _ledger("buy back");
        }
        assertEq(_absSize(dave, ETH_PERP), 0, "long not liquidated");
        _closeAll(erin, ETH_PERP);
        _ledger("short close");

        int256 net = int256(getCollateralBalance(erin)) - int256(shortIn) + int256(getCollateralBalance(dave))
            - int256(longIn);
        assertLe(net, 0, "pair extracted value");
        assertLe(_fromInsurance(), legit, "fund paid beyond the long's equity below maintenance");
        assertEq(_socialized() + _uncovered(), 0, "loss passed to depositors");
    }

    function _moveMarkUnfeed(uint256 target, address trader) internal {
        (uint256 xs, uint256 ys) = getReserves();
        vm.prank(trader);
        clearingHouse.openPosition(ETH_PERP, false, uint128(_sqrtBase((xs * ys / target) * 1e18) - xs), 0, block.timestamp);
    }

    // ---------------------------------------------------------------------------------------------
    // Case 4 / defect 4: transfer-fee quote token
    // ---------------------------------------------------------------------------------------------

    /// @notice Replay 4 (InsuranceDrawShortWithTransferFee): the quote token adopts a 1% transfer fee;
    ///         what the fee ate of the fund's payment is socialized in the same call, and after the
    ///         winners close no unbacked credit remains.
    function test_Case04_Defect04_TransferFeeShortfallSocialized() public {
        fundAndDeposit(carol, CAROL_DEPOSIT);
        fundAndDeposit(restorer, 200_000e18);
        fundAndDeposit(alice, 5_200e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, ALICE_SIZE, 0, block.timestamp);
        setOraclePrice(GAP_INDEX);
        fundAndDeposit(bob, 100_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 84e18, 0, block.timestamp);
        assertTrue(isLiquidatable(alice));
        lastE = _E();
        _ledger("setup");

        TransferFeeQuoteToken withFee = new TransferFeeQuoteToken();
        vm.etch(address(usdc), address(withFee).code);

        vm.recordLogs();
        liquidateFully(alice, ETH_PERP, restorer);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _ledger("liquidation");
        assertEq(getPosition(alice).size, 0);

        uint256 asked;
        uint256 received;
        for (uint256 i; i < logs.length; i++) {
            Vm.Log memory l = logs[i];
            if (l.topics.length < 3 || l.emitter != address(usdc) || l.topics[0] != IERC20.Transfer.selector) continue;
            if (
                address(uint160(uint256(l.topics[1]))) == address(insuranceFund)
                    && address(uint160(uint256(l.topics[2]))) == address(vault)
            ) received += abi.decode(l.data, (uint256));
        }
        asked = _fromInsurance();
        assertGt(received, 0, "fund paid nothing");
        assertEq(asked, received, "insurance statistic counts more than the vault received");
        assertGt(_socialized(), 0, "what the fee ate was not socialized");

        _closeAll(bob, ETH_PERP);
        _closeAll(restorer, ETH_PERP);
        _ledger("winners close");
        assertGe(usdc.balanceOf(address(vault)) + LEDGER_TOL, vault.totalBalances(address(usdc)), "unbacked credit remains");
    }

    // ---------------------------------------------------------------------------------------------
    // Case 8 / defects 8, 9 (route), 10c, 11
    // ---------------------------------------------------------------------------------------------

    /// @notice Replay 8 (IndexSettlementPriority, PenaltyCapPriorityPoC, QuotePenaltyRoutePoC): the
    ///         debt, index-settlement, backstop and route entry points are gone; a liquidation of the
    ///         same state with a quote price of 0.90 and a capped penalty uses the bounded curve fill
    ///         and charges the keeper and protocol only from what the account has left.
    function test_Case08_Defects08_09_10c_11_EntryPointsGoneAndPenaltyFromWhatIsLeft() public {
        bytes[6] memory calls = [
            abi.encodeWithSignature("settleDebtFromPosition(bytes32)", ETH_PERP),
            abi.encodeWithSignature("recoupLiquidationDebt(address,address)", alice, address(usdc)),
            abi.encodeWithSignature("setBackstopAccount(address)", bob),
            abi.encodeWithSignature("syncFundingAdvance(address,bytes32,uint256)", alice, ETH_PERP, 1),
            abi.encodeWithSignature("sweepRecoveredAdvances(address,address)", address(insuranceFund), address(usdc)),
            abi.encodeWithSignature(
                "rerouteRecoveredAdvances(address,address,address)", address(insuranceFund), bob, address(usdc)
            )
        ];
        for (uint256 i; i < calls.length; i++) {
            vm.prank(admin);
            (bool ok,) = address(clearingHouse).call(calls[i]);
            assertFalse(ok, "retired entry point still callable");
        }

        _underwaterLong();
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, 10e18, 0, 0);
        oracle.setSymbolPrice("USDC", 0.9e18);
        lastE = _E();
        uint256 keeperVault = getCollateralBalance(liquidator);
        uint256 keeperWallet = usdc.balanceOf(liquidator);
        uint256 routerWallet = usdc.balanceOf(address(feeRouter));
        uint256 fundTokens = usdc.balanceOf(address(insuranceFund));
        uint256 fundTracked = _trackedInsurance();

        (uint256 x0,) = getReserves();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        _ledger("liquidation");
        (uint256 x1,) = getReserves();
        assertEq(x1 - x0, ALICE_SIZE, "not filled on the curve");
        assertEq(getCollateralBalance(alice), 0, "balance left");
        // a shortfall: nothing was left, so no keeper share, no protocol share, and the fund only paid
        uint256 drawn = _fromInsurance();
        assertGt(drawn, 0, "no shortfall");
        assertEq(getCollateralBalance(liquidator), keeperVault, "keeper paid without anything left");
        assertEq(usdc.balanceOf(liquidator), keeperWallet, "keeper paid from outside the vault");
        assertEq(usdc.balanceOf(address(feeRouter)), routerWallet, "protocol share paid without anything left");
        assertEq(fundTracked - _trackedInsurance(), drawn, "fund moved beyond the draw");
        assertEq(fundTokens - usdc.balanceOf(address(insuranceFund)), drawn, "fund tokens moved beyond the draw");
        assertEq(clearingHouse.totalBadDebt(), 0, "bad debt");
    }

    // ---------------------------------------------------------------------------------------------
    // Case 9 / defects 9 (receiver credit), 10a
    // ---------------------------------------------------------------------------------------------

    function _fundingFixture(bool settleAlice) internal {
        fundAndDeposit(alice, 1_250e18);
        fundAndDeposit(bob, 100_000e18);
        fundAndDeposit(carol, 10_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0, block.timestamp);
        lastE = _E();
        _ledger("open");
        uint256 t = block.timestamp;
        for (uint256 i; i < 40; ++i) {
            t += 3600;
            vm.warp(t);
            setOraclePrice(1_900e18);
            settleFunding(bob);
            _ledger("bob settles");
        }
        if (settleAlice) {
            settleFunding(alice);
            _ledger("alice settles");
        }
    }

    /// @notice Replay 9 (UnsettledPayerWithdrawPoC): Bob's settlements pay nothing while Alice is
    ///         unsettled; Bob closes and withdraws; Carol withdraws 10,000; after Alice is settled and
    ///         liquidated the pot is filled and Bob's claim is paid.
    function test_Case09_Defect10a_UnsettledPayerReceiverWaits() public {
        _fundingFixture(false);
        uint256 bobBefore = 100_000e18;
        assertEq(clearingHouse.fundingPot(ETH_PERP), 0, "pot funded without a payer");
        uint256 claim = clearingHouse.fundingClaims(bob, ETH_PERP);
        assertGt(claim, 0, "no claim");
        assertLe(getCollateralBalance(bob), bobBefore, "receiver credited before the payer paid");

        _closeAll(bob, ETH_PERP);
        _ledger("bob close");
        _withdrawAll(bob);
        _ledger("bob withdraw");
        _withdrawAll(carol);
        assertEq(usdc.balanceOf(carol), 10_000e18, "carol stuck");
        _ledger("carol withdraw");

        settleFunding(alice);
        _ledger("alice settles");
        assertTrue(isLiquidatable(alice), "payer with debt not liquidatable");
        liquidateFully(alice, ETH_PERP, restorer);
        _ledger("alice liquidated");
        uint256 claimLeft = clearingHouse.fundingClaims(bob, ETH_PERP);
        uint256 pot = clearingHouse.fundingPot(ETH_PERP);
        assertGt(pot, 0, "pot not filled by the liquidation");

        uint256 bal = getCollateralBalance(bob);
        settleFunding(bob);
        _ledger("bob paid");
        uint256 paid = getCollateralBalance(bob) - bal;
        assertGt(paid, 0, "claim not paid");
        assertEq(paid, claimLeft < pot ? claimLeft : pot, "paid differs from min(claim, pot)");
        _withdrawAll(bob);
        _ledger("bob withdraws claim");
    }

    /// @notice Replay 9 (FundingWithdrawPoC): Alice is settled with unpaid funding (carried as debt);
    ///         Bob is paid only what Alice paid into the pot; Bob closes and withdraws and Carol, last,
    ///         withdraws in full.
    function test_Case09b_Defect09_PayerDebtNoUnbackedCredit() public {
        _fundingFixture(true);
        uint256 debt = clearingHouse.getPosition(alice, ETH_PERP).fundingDebt;
        assertGt(debt, 0, "payer has no unpaid funding");
        assertLe(clearingHouse.fundingClaims(bob, ETH_PERP), claimCap(), "claim exceeds the paid rate");

        _closeAll(bob, ETH_PERP);
        _ledger("bob close");
        _withdrawAll(bob);
        _ledger("bob withdraw");
        _withdrawAll(carol);
        assertEq(usdc.balanceOf(carol), 10_000e18, "carol stuck");
        _ledger("carol withdraw");
        assertLe(clearingHouse.fundingPot(ETH_PERP), usdc.balanceOf(address(vault)), "pot without tokens");
    }

    function claimCap() internal view returns (uint256) {
        return (vamm.cumulativeShortReceivePerUnitX18() * 10e18) / 1e18 + 1;
    }

    // ---------------------------------------------------------------------------------------------
    // Case 10 / defect 10b: reversal
    // ---------------------------------------------------------------------------------------------

    /// @notice Replay 10 (FundingAdvanceReversalPoC): Alice carries unpaid funding, then funding
    ///         reverses while Bob, the new payer, is unsettled. The netting moves no balance, creates no
    ///         fund claim, and total claims never exceed the vault's tokens.
    function test_Case10_Defect10b_ReversalNetsWithoutCash() public {
        _fundingFixture(true);
        uint256 debt0 = clearingHouse.getPosition(alice, ETH_PERP).fundingDebt;
        assertGt(debt0, 0, "no debt");
        uint256 aliceBal = getCollateralBalance(alice);
        uint256 bobBal = getCollateralBalance(bob);
        uint256 pot0 = clearingHouse.fundingPot(ETH_PERP);
        uint256 fund0 = usdc.balanceOf(address(insuranceFund));

        setOraclePrice(2_100e18);
        settleFunding(alice);
        _ledger("refresh");
        vm.warp(vm.getBlockTimestamp() + 3600);
        setOraclePrice(2_100e18);
        settleFunding(alice); // bob, the new payer, is unsettled
        _ledger("reversal");

        IClearingHouse.PositionView memory p = clearingHouse.getPosition(alice, ETH_PERP);
        assertLt(p.fundingDebt, debt0, "reverse credit did not net the debt");
        assertEq(getCollateralBalance(alice), aliceBal, "netting moved alice's balance");
        assertEq(getCollateralBalance(bob), bobBal, "netting moved bob's balance");
        assertEq(clearingHouse.fundingPot(ETH_PERP), pot0, "netting moved the pot");
        assertEq(usdc.balanceOf(address(insuranceFund)), fund0, "fund credited without tokens");
        assertLe(_claimsOf(ETH_PERP), usdc.balanceOf(address(vault)), "claims exceed tokens");
    }

    // ---------------------------------------------------------------------------------------------
    // Stress cases
    // ---------------------------------------------------------------------------------------------

    /// @notice Replay 12: fund exactly one unit short of the shortfall, and empty. (A fund paying less
    ///         than asked through a sender-side surcharge is case 4.)
    function test_Case12_FundOneUnitShortAndEmpty() public {
        _underwaterLong();
        uint256 shortfall = _dryRunShortfall();

        uint256 snap = vm.snapshotState();
        _drainInsuranceTo(shortfall - 1);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        _ledger("one unit short");
        assertEq(_fromInsurance(), shortfall - 1, "fund not drawn to zero");
        assertEq(_socialized(), 1, "the unit not socialized");
        assertEq(_trackedInsurance(), 0, "fund not empty");
        vm.revertToState(snap);

        lastE = _E();
        _drainInsuranceTo(0);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        _ledger("empty fund");
        assertEq(_fromInsurance(), 0, "empty fund drawn");
        assertEq(_socialized(), shortfall, "shortfall not socialized");
        assertEq(_uncovered(), 0, "uncovered while balances remain");
    }

    /// @notice Replay 14 (wipe-out): a payer's unpaid funding far beyond every balance and pot in
    ///         the token. The waterfall takes the fund (empty), surplus, every balance and pot, and
    ///         records only the rest; balances restart in a new epoch, so a later deposit is not cut.
    /// @dev    A price-loss wipe-out needs a counterparty whose margin is smaller than the loss it
    ///         won on the curve, which the open-time margin rules prevent at test scale; funding
    ///         accrued over a long keeper delay reaches the same vault path (socializeLoss of
    ///         everything, epoch bump). The uncovered funding is recorded as unfundedFunding.
    function test_Case14_WipeOutStartsNewEpoch() public {
        fundAndDeposit(alice, 1_250e18);
        fundAndDeposit(bob, 3_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        // equal open interest: alice's whole funding debit is owed to bob (no surplus share)
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0, block.timestamp);
        _drainInsuranceTo(0);
        lastE = _E();
        _ledger("open");
        _accrueHours(400, 1_900e18);
        uint256 epoch0 = vault.lossEpoch(address(usdc));

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        _ledger("wipe-out liquidation");
        (,,,, uint256 unfunded) = clearingHouse.shortfallStats(address(usdc));
        assertGt(unfunded, 0, "rest not recorded");
        assertEq(vault.lossEpoch(address(usdc)), epoch0 + 1, "no new epoch");
        assertEq(vault.totalBalances(address(usdc)), 0, "balances survive a wipe-out");
        assertEq(getCollateralBalance(bob), 0, "bob not wiped");
        // the wipe-out paused deposits: the open book has no collateral left, and a new deposit
        // would bear its later losses
        assertTrue(vault.isDepositPaused(address(usdc)), "deposits open after a wipe-out");
        usdc.mint(erin, 777e18);
        vm.startPrank(erin);
        usdc.approve(address(clearingHouse), 777e18);
        vm.expectRevert(bytes("CV: deposits paused"));
        clearingHouse.deposit(address(usdc), 777e18);
        vm.stopPrank();
        // the admin reopens deposits once the book is closed
        if (_absSize(bob, ETH_PERP) != 0) _closeAll(bob, ETH_PERP);
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);

        fundAndDeposit(erin, 777e18);
        assertEq(getCollateralBalance(erin), 777e18, "later deposit cut by the past loss");
        _withdrawAll(erin);
        _ledger("later depositor");
    }

    /// @notice Replay 15: a bankrupt account liquidated over several capped calls (default vAMM
    ///         depth): each call's shortfall is covered in that call, calls that start with nothing
    ///         left pay no keeper or protocol share, and the position ends closed.
    function test_Case15_PartialCappedLiquidationOfBankruptAccount() public {
        fundAndDeposit(carol, CAROL_DEPOSIT);
        fundAndDeposit(restorer, 200_000e18);
        fundAndDeposit(alice, 5_200e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, ALICE_SIZE, 0, block.timestamp);
        setOraclePrice(GAP_INDEX);
        fundAndDeposit(bob, 100_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 84e18, 0, block.timestamp);
        lastE = _E();
        _ledger("setup");

        uint256 calls;
        for (; calls < 30 && _absSize(alice, ETH_PERP) != 0; calls++) {
            uint256 startBal = getCollateralBalance(alice);
            uint256 keeper = getCollateralBalance(liquidator) + usdc.balanceOf(liquidator);
            uint256 router = getCollateralBalance(address(feeRouter)) + usdc.balanceOf(address(feeRouter));
            uint128 req = _absSize(alice, ETH_PERP);
            vm.prank(liquidator);
            clearingHouse.liquidate(alice, ETH_PERP, req, 0);
            vm.roll(vm.getBlockNumber() + 1);
            _ledger("capped call");
            if (startBal == 0) {
                assertEq(getCollateralBalance(liquidator) + usdc.balanceOf(liquidator), keeper, "keeper paid from nothing");
                assertEq(
                    getCollateralBalance(address(feeRouter)) + usdc.balanceOf(address(feeRouter)),
                    router,
                    "protocol paid from nothing"
                );
            }
            if (_absSize(alice, ETH_PERP) != 0) _moveMark(ETH_PERP, oracle.getPrice(), restorer);
            _ledger("restore");
        }
        assertGt(calls, 1, "closed in one call");
        assertEq(_absSize(alice, ETH_PERP), 0, "not closed");
        assertEq(clearingHouse.totalBadDebt(), 0, "bad debt with a funded insurance fund");
    }

    /// @notice Replay 19: fees parked on the router's vault balance (the push failed while
    ///         withdrawals were paused) across a socialization; sweepFees pays the reduced balance and
    ///         does not revert.
    function test_Case19_ParkedFeesAcrossSocialization() public {
        _underwaterLong();
        vm.prank(admin);
        vault.setPause(address(usdc), false, true);
        // a trade fee is booked but cannot be pushed
        fundAndDeposit(dave, 10_000e18);
        vm.prank(dave);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        uint256 parked = clearingHouse.pendingTradeFees(address(feeRouter), address(usdc));
        assertGt(parked, 0, "no fee parked");
        assertEq(getCollateralBalance(address(feeRouter)), parked, "parked fee not on the router balance");
        lastE = _E();

        _drainInsuranceTo(0);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        _ledger("socialization");
        uint256 live = getCollateralBalance(address(feeRouter));
        assertLt(live, parked, "router balance not cut");

        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        clearingHouse.sweepFees(address(feeRouter), address(usdc));
        _ledger("sweep");
        assertEq(getCollateralBalance(address(feeRouter)), 0, "router balance left");
        assertEq(clearingHouse.pendingTradeFees(address(feeRouter), address(usdc)), 0, "pending left");
    }

    /// @notice Replay 20 (first mover): Carol withdraws before the liquidation; it succeeds, the
    ///         remaining holders bear the whole cut, and each remaining balance falls only by the
    ///         index ratio.
    function test_Case20_FirstMoverWithdrawsBeforeRecognition() public {
        _underwaterLong();
        uint256 shortfall = _dryRunShortfall();
        _drainInsuranceTo(0);
        _withdrawAll(carol);
        assertEq(usdc.balanceOf(carol), CAROL_DEPOSIT, "first mover short");
        _ledger("carol withdraw");
        uint256 bob0 = getCollateralBalance(bob);
        uint256 idx0 = vault.lossIndex(address(usdc));

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        _ledger("liquidation");
        assertEq(_socialized(), shortfall, "remaining holders do not bear the whole cut");
        assertApproxEqAbs(getCollateralBalance(bob), bob0 * vault.lossIndex(address(usdc)) / idx0, 2, "cut not pro rata");
        assertApproxEqAbs(bob0 - getCollateralBalance(bob), shortfall, 2, "bob (only holder) did not bear the cut");
    }

    // ---------------------------------------------------------------------------------------------
    // Decision 10
    // ---------------------------------------------------------------------------------------------

    /// @notice Decision 10 replay (the "100 = 70 + 30" case, at test scale), as amended after the
    ///         hunter review: the vault's tokens equal the balances plus a funding pot (and unswept
    ///         surplus) of a second market; a winner realizes her profit and withdraws everything
    ///         while the loser's loss is still open on the curve; the loser's liquidation then leaves
    ///         a shortfall with an empty fund. The waterfall absorbs the unswept surplus first, then
    ///         cuts the balances through the index; the pot is untouched while balances remain, so
    ///         no receiver bears a first-come cut, no pot exceeds the vault's tokens and E(q) holds.
    function test_Decision10_PotsSeniorToBalances() public {
        bytes32 B = keccak256("B-PERP");
        (, MockOracle idxB) = _addMarket(B, INITIAL_ETH_PRICE, INITIAL_BASE_RESERVE, 0);
        lastE = _E();

        // market B: dave pays funding into B's pot (index below mark); carol's credit waits as a claim
        fundAndDeposit(dave, 3_000e18);
        fundAndDeposit(carol, 3_000e18);
        vm.prank(dave);
        clearingHouse.openPosition(B, true, 10e18, 0, block.timestamp);
        vm.prank(carol);
        clearingHouse.openPosition(B, false, 8e18, 0, block.timestamp);
        _ledger("B open");
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i; i < 10; i++) {
            t += 1 hours;
            vm.warp(t);
            idxB.setPrice(1_900e18);
            clearingHouse.settleFunding(B, dave);
            _ledger("B funding");
        }
        uint256 pot0 = clearingHouse.fundingPot(B);
        uint256 surplus0 = clearingHouse.fundingSurplus(B);
        assertGt(pot0, 0, "no pot");
        assertGt(surplus0, 0, "no unswept surplus");

        // market A: the original fixture (10x depth), plus erin's short opened before the gap
        vm.prank(admin);
        vamm.resetReserves(INITIAL_ETH_PRICE, 10 * INITIAL_BASE_RESERVE);
        (, uint256 yA) = vamm.getReserves();
        y0[ETH_PERP] = yA;
        lastE = _E();
        fundAndDeposit(alice, 4_300e18);
        openWithMargin(alice, ETH_PERP, true, ALICE_SIZE, 0, 1_000e18);
        fundAndDeposit(erin, 3_000e18);
        vm.prank(erin);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0, block.timestamp);
        setOraclePrice(GAP_INDEX);
        idxB.setPrice(1_900e18);
        fundAndDeposit(bob, 100_000e18);
        _moveMark(ETH_PERP, GAP_INDEX, bob);
        _ledger("gap");

        // the winner realizes her profit and withdraws everything
        _closeAll(erin, ETH_PERP);
        _withdrawAll(erin);
        _ledger("winner withdraws");
        _moveMark(ETH_PERP, GAP_INDEX, bob);
        _ledger("mark restored");
        uint256 tokens0 = usdc.balanceOf(address(vault));
        assertLt(tokens0, vault.totalBalances(address(usdc)) + pot0 + surplus0, "fixture: tokens cover every liability");
        assertTrue(isLiquidatable(alice), "loser not liquidatable");

        _drainInsuranceTo(0);
        uint256 L0 = vault.totalBalances(address(usdc)) - getCollateralBalance(alice);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        _ledger("loser liquidation");

        (uint256 ins, uint256 fromSurplus, uint256 soc, uint256 unc,) = clearingHouse.shortfallStats(address(usdc));
        assertEq(ins, 0, "empty fund paid");
        assertEq(fromSurplus, surplus0, "unswept surplus not absorbed first");
        assertEq(clearingHouse.fundingSurplus(B), 0, "surplus left");
        assertGt(soc, 0, "nothing socialized");
        assertEq(unc, 0, "uncovered while balances and pots remain");
        uint256 pot1 = clearingHouse.fundingPot(B);
        assertEq(pot1, pot0, "pot cut while balances remain");
        uint256 L1 = vault.totalBalances(address(usdc));
        assertGt(L1, 0, "fixture: balances wiped");
        // The liability is derived from the shares at the new index (rounded down), so it falls by
        // the socialized amount and at most a unit more per holder.
        assertGe(L0 - L1, soc, "balance cut below the socialized amount");
        assertLe(L0 - L1, soc + 8, "balance cut differs from the socialized amount");

        uint256 tokens = usdc.balanceOf(address(vault));
        assertLe(pot1, tokens, "pot exceeds tokens");
        uint256 claim = clearingHouse.fundingClaims(carol, B);
        assertLe(claim < pot1 ? claim : pot1, tokens, "payable claim exceeds tokens");

        // every position closes and every holder withdraws: nothing recorded is left without tokens
        _closeAll(bob, ETH_PERP);
        if (clearingHouse.isLiquidatable(dave, B)) {
            fundAndDeposit(restorer, 50_000e18);
            liquidateFully(dave, B, restorer);
            _closeAll(restorer, B);
        } else {
            _closeAll(dave, B);
        }
        _closeAll(carol, B);
        _ledger("all closed");
        clearingHouse.settleFunding(B, carol);
        _withdrawAll(bob);
        _withdrawAll(dave);
        _withdrawAll(carol);
        _withdrawAll(liquidator);
        _withdrawAll(restorer);
        _ledger("all withdrawn");
        assertLe(clearingHouse.fundingPot(B) + clearingHouse.fundingSurplus(B), usdc.balanceOf(address(vault)) + LEDGER_TOL, "pot left without tokens");
    }

    // ---------------------------------------------------------------------------------------------
    // Hunter-wave regressions (fixes on top of the redesign)
    // ---------------------------------------------------------------------------------------------

    /// @notice After a socialization moves the share index off RAY, sweepFundingSurplus still moves
    ///         the booked surplus to the market's insurance fund (it no longer round-trips the amount
    ///         through a rounded share balance).
    function test_Hunt_SweepAfterSocialization() public {
        _underwaterLong();
        _drainInsuranceTo(0);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        _ledger("socialization");
        assertLt(vault.lossIndex(address(usdc)), 1e27, "fixture: index not cut");

        // bob's short is the only open interest besides dave's small long: with the index above the
        // mark, shorts pay and their excess over the longs' receipt is surplus
        fundAndDeposit(dave, 10_000e18);
        vm.prank(dave);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        _accrueHours(6, 1_850e18);
        clearingHouse.settleFunding(ETH_PERP, bob);
        _ledger("surplus accrued");
        uint256 amount = clearingHouse.fundingSurplus(ETH_PERP);
        assertGt(amount, 0, "fixture: no surplus");
        uint256 idx = vault.lossIndex(address(usdc));
        assertTrue(amount * 1e27 % idx != 0, "fixture: index divides the amount");

        uint256 fund0 = _trackedInsurance();
        clearingHouse.sweepFundingSurplus(ETH_PERP);
        _ledger("sweep");
        assertEq(clearingHouse.fundingSurplus(ETH_PERP), 0, "surplus left booked");
        assertEq(_trackedInsurance() - fund0, amount, "fund did not receive the surplus");
        assertEq(getCollateralBalance(address(clearingHouse)), 0, "clearing house holds a balance");
    }

    /// @notice A payout the insurance fund cannot make (its transfer reverts: the quote token is
    ///         paused or the fund's address blocked) reverts the liquidation instead of treating the
    ///         fund as empty and socializing what it holds; once the transfer works the fund pays.
    function test_Hunt_InsurancePayoutFailureReverts() public {
        _underwaterLong();
        uint256 shortfall = _dryRunShortfall();
        uint256 idx0 = vault.lossIndex(address(usdc));
        vm.mockCallRevert(address(usdc), abi.encodeWithSelector(IERC20.transfer.selector), bytes("paused"));
        vm.prank(liquidator);
        vm.expectRevert();
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        vm.clearMockedCalls();
        assertEq(vault.lossIndex(address(usdc)), idx0, "balances cut");

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        _ledger("liquidation");
        assertEq(_fromInsurance(), shortfall, "fund did not pay");
        assertEq(_socialized(), 0, "socialized with a funded fund");
    }

    /// @notice A bankrupt position closed over several capped calls pays the keeper nothing in any
    ///         call: while size stays open, what the remainder's margin cannot cover of its loss is
    ///         kept for the later calls instead of paying the keeper (replay 15, every call checked).
    function test_Hunt_NoKeeperPayFromBankruptRemainder() public {
        fundAndDeposit(carol, CAROL_DEPOSIT);
        fundAndDeposit(restorer, 200_000e18);
        fundAndDeposit(alice, 5_200e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, ALICE_SIZE, 0, block.timestamp);
        setOraclePrice(GAP_INDEX);
        fundAndDeposit(bob, 100_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 84e18, 0, block.timestamp);
        lastE = _E();
        _ledger("setup");
        IClearingHouse.PositionView memory pa = clearingHouse.getPosition(alice, ETH_PERP);
        uint256 lossAtIndex = uint256(pa.size) * (pa.entryPriceX18 - GAP_INDEX) / 1e18;
        assertGt(lossAtIndex, getCollateralBalance(alice), "fixture: not bankrupt");

        uint256 keeper0 = getCollateralBalance(liquidator) + usdc.balanceOf(liquidator);
        uint256 calls;
        for (; calls < 30 && _absSize(alice, ETH_PERP) != 0; calls++) {
            uint128 req = _absSize(alice, ETH_PERP);
            vm.prank(liquidator);
            clearingHouse.liquidate(alice, ETH_PERP, req, 0);
            vm.roll(vm.getBlockNumber() + 1);
            _ledger("capped call");
            if (_absSize(alice, ETH_PERP) != 0) _moveMark(ETH_PERP, oracle.getPrice(), restorer);
        }
        assertGt(calls, 1, "fixture: closed in one call");
        assertEq(_absSize(alice, ETH_PERP), 0, "not closed");
        assertEq(getCollateralBalance(liquidator) + usdc.balanceOf(liquidator), keeper0, "keeper paid from a bankrupt account");
    }

    /// @notice The share index never decays below MIN_INDEX: a cut that would take it lower starts a
    ///         new epoch that carries every balance over (rounded down), and only a wipe-out (nothing
    ///         left) zeroes balances and pauses the token's deposits.
    function test_Hunt_IndexRescaleAndWipeOutPause() public {
        fundAndDeposit(carol, 3_000e18);
        fundAndDeposit(bob, 1_000e18);
        uint256 total = vault.totalBalances(address(usdc));
        uint256 epoch0 = vault.lossEpoch(address(usdc));

        // leave one part in 1e10: the index would fall to 1e17 < MIN_INDEX
        uint256 left = total / 1e10;
        vm.prank(address(clearingHouse));
        uint256 removed = vault.socializeLoss(address(usdc), total - left);
        assertEq(removed, total - left, "removed more than asked");
        assertEq(vault.lossEpoch(address(usdc)), epoch0 + 1, "no rescale epoch");
        assertEq(vault.lossIndex(address(usdc)), 1e27, "index not restarted");
        assertEq(vault.totalBalances(address(usdc)), left, "liability not the remainder");
        assertApproxEqAbs(getCollateralBalance(carol), 3_000e18 / 1e10, 1, "carol not carried over");
        assertApproxEqAbs(getCollateralBalance(bob), 1_000e18 / 1e10, 1, "bob not carried over");
        assertLe(getCollateralBalance(carol) + getCollateralBalance(bob), left, "balances exceed the liability");
        assertFalse(vault.isDepositPaused(address(usdc)), "deposits paused without a wipe-out");

        // later cuts keep full precision: a 10% cut takes 10% (to the unit) from each balance
        uint256 c0 = getCollateralBalance(carol);
        uint256 total1 = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), total1 / 10);
        assertApproxEqAbs(getCollateralBalance(carol), c0 - c0 / 10, 2, "imprecise cut after the rescale");

        // carol's carried shares still withdraw
        uint256 cb = getCollateralBalance(carol);
        vm.prank(carol);
        clearingHouse.withdraw(address(usdc), cb);
        assertEq(getCollateralBalance(carol), 0, "carol left a balance");

        // a wipe-out zeroes every balance and pauses deposits
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), type(uint256).max);
        assertEq(vault.totalBalances(address(usdc)), 0, "liability left after a wipe-out");
        assertEq(getCollateralBalance(bob), 0, "bob not wiped");
        assertTrue(vault.isDepositPaused(address(usdc)), "deposits open after a wipe-out");
    }

    /// @notice After a wipe-out, depositMargin is refused like deposit until the admin reopens
    ///         deposits: new money must not bear the open book's later losses (fix review F-001).
    function test_Hunt_WipeOutBlocksDepositMargin() public {
        fundAndDeposit(alice, 5_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), type(uint256).max);
        assertTrue(vault.wipedOut(address(usdc)), "no wipe-out flag");

        usdc.mint(alice, 1_000e18);
        vm.startPrank(alice);
        usdc.approve(address(clearingHouse), type(uint256).max);
        usdc.approve(address(vault), type(uint256).max);
        vm.expectRevert(bytes("CV: deposits paused"));
        clearingHouse.depositMargin(ETH_PERP, 50e18);
        vm.stopPrank();

        // Clearing the pause flag through setCollateralParams does not reopen either deposit path.
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.depositPaused = false;
        vm.prank(admin);
        vault.setCollateralParams(address(usdc), cfg);
        vm.prank(alice);
        vm.expectRevert(bytes("CV: deposits paused"));
        clearingHouse.deposit(address(usdc), 50e18);
        vm.prank(alice);
        vm.expectRevert(bytes("CV: deposits paused"));
        clearingHouse.depositMargin(ETH_PERP, 50e18);

        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        assertFalse(vault.wipedOut(address(usdc)), "flag kept after reopening");
        // Alice's long is still open on an empty ledger, but the admin's setPause is an explicit
        // override: the vault refuses deposits only on the wipe-out flag (CollateralVault.wipedOut),
        // so both deposit paths work again.
        assertEq(vault.totalBalances(address(usdc)), 0, "ledger not empty");
        vm.prank(alice);
        clearingHouse.depositMargin(ETH_PERP, 50e18);
        assertEq(getCollateralBalance(alice), 50e18, "top-up not credited");
        vm.prank(alice);
        clearingHouse.deposit(address(usdc), 50e18);
        assertEq(getCollateralBalance(alice), 100e18, "deposit not credited");
    }

    /// @notice The keeper cap is account-wide: a capped liquidation of a position whose own margin
    ///         is short of its loss still pays the keeper when the account's free collateral covers
    ///         every open loss (fix review F-002), and pays nothing when it does not (replay 15).
    function test_Hunt_KeeperPaidWhenAccountCoversLosses() public {
        fundAndDeposit(carol, CAROL_DEPOSIT);
        fundAndDeposit(restorer, 200_000e18);
        fundAndDeposit(alice, 5_200e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, ALICE_SIZE, 0, block.timestamp);
        setOraclePrice(GAP_INDEX);
        fundAndDeposit(bob, 100_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 84e18, 0, block.timestamp);
        // alice adds free collateral far above her loss (deposit, not margin)
        fundAndDeposit(alice, 100_000e18);
        lastE = _E();
        assertTrue(isLiquidatable(alice), "fixture: not liquidatable");

        uint256 keeper0 = getCollateralBalance(liquidator) + usdc.balanceOf(liquidator);
        uint128 full = _absSize(alice, ETH_PERP);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, full, 0);
        vm.roll(vm.getBlockNumber() + 1);
        _ledger("capped call");
        assertGt(_absSize(alice, ETH_PERP), 0, "fixture: not capped");
        assertGt(getCollateralBalance(liquidator) + usdc.balanceOf(liquidator), keeper0, "keeper unpaid on a solvent account");
    }

    /// @notice A long scaled in many times at falling prices and then closed leaves the vault holding
    ///         at least what it owes (18-decimal quote token): the averaged entry is rounded against
    ///         the trader, so its per-step error never accumulates into unbacked PnL (fix review F-003).
    function test_Hunt_AveragedEntryNoDust() public {
        fundAndDeposit(alice, 1_000_000e18);
        fundAndDeposit(bob, 1_000_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 100e18 + 123_456_789, 0, block.timestamp);
        for (uint256 i; i < 25; i++) {
            vm.prank(bob);
            clearingHouse.openPosition(ETH_PERP, false, uint128(3e18 + i * 7_777_777), 0, block.timestamp);
            vm.prank(alice);
            clearingHouse.openPosition(ETH_PERP, true, uint128(1e18 + i * 1_234_567_891), 0, block.timestamp);
        }
        _closeAll(alice, ETH_PERP);
        _closeAll(bob, ETH_PERP);
        uint256 owed = vault.totalBalances(address(usdc)) + clearingHouse.fundingPot(ETH_PERP)
            + clearingHouse.fundingSurplus(ETH_PERP);
        assertGe(usdc.balanceOf(address(vault)), owed, "liabilities without tokens");
    }
}
