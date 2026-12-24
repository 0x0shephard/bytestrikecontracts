// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Issue1LedgerBase} from "../issue1/Issue1LedgerBase.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {CutoverFixture} from "../utils/CutoverFixture.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {IVAMM} from "../../src/Interfaces/IVAMM.sol";
import {Calculations} from "../../src/Libraries/Calculations.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {MarketRegistry} from "../../src/MarketRegistry.sol";
import {vAMM} from "../../src/vAMM.sol";
import {CuOracle} from "../../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../../src/Oracle/CuOracleAdapter.sol";
import {SafeOiCaps} from "../../script/SafeOiCaps.sol";
import {MultisigKeyCutover} from "../../script/MultisigKeyCutover.s.sol";
import {UpgradeVAMMWithReserveProtection} from "../../script/UpgradeVAMMWithReserveProtection.s.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {R8EmptyPriceOracle, R8MinMaxAgeRegistryStub} from "./R8_Fixes.t.sol";

// ============================================================================
// Lightweight harnesses for R9 regression tests
// ============================================================================

contract R9SafeOiCapsHarness {
    function requireSafeOiCaps(ClearingHouse ch, bytes32 id, IVAMM v, uint256 imr, uint256 pen) external view {
        SafeOiCaps.requireSafeOiCaps(ch, id, v, imr, pen);
    }

    function requireSafeIndexOracleStep(address indexOracle, uint256 mmr, uint256 pen) external view {
        SafeOiCaps.requireSafeIndexOracleStep(indexOracle, mmr, pen);
    }
}

contract R9UpgradeVammHarness is UpgradeVAMMWithReserveProtection {
    function reconcileCapsAfterResetPublic(vAMM proxy) external {
        _reconcileCapsAfterReset(proxy);
    }
}

// ============================================================================
// 1. M-1: Per-side inventory cap (preserving Finding #50), global cross-book
//    SafeOiCaps bound, opposite-OI & cross-book swing sweep fuzz, and short
//    removeMargin entry-price floor.
// ============================================================================
contract R9_M1_CrossBookSweepAndShortMarginTest is Issue1LedgerBase {
    address internal honest = makeAddr("honest");
    address internal attackerA = makeAddr("attackerA");
    address internal attackerB = makeAddr("attackerB");
    address internal incumbent = makeAddr("incumbent");

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        // 10% IMR / 5% MMR / 2% penalty market (matching H100 / PostDeploymentSetup ratios)
        clearingHouse.setRiskParams(ETH_PERP, 1_000, 500, 200, 1_000e18, 0, 1e15);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        vm.stopPrank();
        fundAndDeposit(honest, 100_000e18);
    }

    function test_R9_M1_OneBlockGrossCapRatchetBlocked_AndBoundedArbPreserved() public {
        vm.startPrank(admin);
        (uint128 maxGross, uint128 maxNet) =
            SafeOiCaps.configureSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 1_000, 200);
        uint128 maxOneSide = SafeOiCaps.safeMaxOneSideOI(IVAMM(address(vamm)), 1_000, 200);
        vm.stopPrank();

        assertEq(maxOneSide, 18_874646269279064341, "exact cross-book M at X0=1000, 10%/2%");
        assertEq(maxNet, 12_583097512852709560, "exact maxNet = floor(2M/3)");
        assertEq(maxGross, 25_166195025705419120, "exact maxGross = 2 * maxNet");

        fundAndDeposit(attackerA, 200_000e18);
        fundAndDeposit(attackerB, 200_000e18);

        // Fill gross cap symmetrically: L = maxNet, S = maxNet (gross = 2 * maxNet == maxGross, net = 0)
        vm.prank(attackerA);
        clearingHouse.openPosition(ETH_PERP, true, maxNet, type(uint256).max, vm.getBlockTimestamp());
        vm.prank(attackerB);
        clearingHouse.openPosition(ETH_PERP, false, maxNet, 0, vm.getBlockTimestamp());
        assertEq(clearingHouse.totalLongOI(ETH_PERP), maxNet);
        assertEq(clearingHouse.totalShortOI(ETH_PERP), maxNet);

        // Finding #50 preserved under production caps: index moves up +5% -> toward-index long arb
        // across full maxGross SUCCEEDS up to side == (maxGross + maxNet) / 2!
        setOraclePrice(2_100e18);
        uint128 maxSide = uint128((uint256(maxGross) + uint256(maxNet)) / 2);
        uint128 arbRoom = maxSide - maxNet;
        vm.prank(attackerA);
        clearingHouse.openPosition(ETH_PERP, true, arbRoom, type(uint256).max, vm.getBlockTimestamp());
        assertEq(clearingHouse.totalLongOI(ETH_PERP), maxSide, "Finding #50 toward-index arb up to (G+C)/2 succeeds");

        // 1-block ratchet past (G+C)/2 is blocked even while still moving toward the higher index!
        fundAndDeposit(incumbent, 200_000e18);
        setOraclePrice(2_300e18);
        vm.prank(incumbent);
        vm.expectRevert(ClearingHouse.ExceedsMaxGrossOI.selector);
        clearingHouse.openPosition(ETH_PERP, true, 1e15, type(uint256).max, vm.getBlockTimestamp());

        // Opposite-side arb when index falls back STILL succeeds (side <= maxSide)!
        setOraclePrice(1_900e18);
        vm.prank(attackerB);
        clearingHouse.openPosition(ETH_PERP, false, arbRoom, 0, vm.getBlockTimestamp());
        assertEq(clearingHouse.totalShortOI(ETH_PERP), maxSide, "opposite toward-index arb up to (G+C)/2 succeeds");

        // Ratcheting short past (G+C)/2 reverts ExceedsMaxGrossOI!
        setOraclePrice(1_700e18);
        vm.prank(incumbent);
        vm.expectRevert(ClearingHouse.ExceedsMaxGrossOI.selector);
        clearingHouse.openPosition(ETH_PERP, false, 1e15, 0, vm.getBlockTimestamp());
    }

    /// @dev Executes a zero-OI cross-book swing (short to -C, hand off 5% to B at min IMR, close A's
    ///      95%, swing index up, open long +C so B is liquidated at the opposite end of the book).
    function _runCrossBookSwing(uint128 capNet, uint128 capGross)
        internal
        returns (int256 attackerNet, uint256 shortfall)
    {
        vm.prank(admin);
        clearingHouse.setOpenInterestCaps(ETH_PERP, capGross, capNet);

        // Zero-fee worst case
        vm.prank(admin);
        marketRegistry.setMarketParams(ETH_PERP, 0, address(feeRouter), address(insuranceFund));

        uint256 depA = 200_000e18;
        uint256 depB = 200_000e18;
        fundAndDeposit(attackerA, depA);
        fundAndDeposit(attackerB, depB);

        // Index at short peak: X = X0 + capNet
        (uint256 x0, uint256 y0) = vamm.getReserves();
        uint256 xShort = x0 + uint256(capNet);
        uint256 pShort = Calculations.mulDiv((x0 * y0 + xShort - 1) / xShort, 1e18, xShort);
        setOraclePrice(pShort);

        // 1. A opens capNet short, hands over 5% to B at pShort, and closes 95%
        vm.prank(attackerA);
        clearingHouse.openPosition(ETH_PERP, false, capNet, 0, vm.getBlockTimestamp());
        uint128 handoff = uint128((uint256(capNet) * 5) / 100);
        vm.prank(attackerA);
        clearingHouse.closePosition(ETH_PERP, handoff, type(uint256).max, vm.getBlockTimestamp());
        vm.prank(attackerB);
        clearingHouse.openPosition(ETH_PERP, false, handoff, 0, vm.getBlockTimestamp());
        // Strip B's free collateral down to exact IMR margin locked in position
        uint256 freeB = vault.balanceOf(attackerB, address(usdc)) - clearingHouse.getPosition(attackerB, ETH_PERP).margin;
        vm.prank(attackerB);
        clearingHouse.withdraw(address(usdc), freeB);

        uint128 remA = uint128(uint256(-clearingHouse.getPosition(attackerA, ETH_PERP).size));
        vm.prank(attackerA);
        clearingHouse.closePosition(ETH_PERP, remA, type(uint256).max, vm.getBlockTimestamp());

        // 2. Swing index up to long peak (matching X = X0 + handoff - capNet) and open capNet long
        uint256 xLong = x0 + uint256(handoff) - uint256(capNet);
        uint256 pLong = Calculations.mulDiv((x0 * y0 + xLong - 1) / xLong, 1e18, xLong);
        setOraclePrice(pLong);

        vm.prank(attackerA);
        clearingHouse.openPosition(ETH_PERP, true, capNet, type(uint256).max, vm.getBlockTimestamp());

        // 3. Liquidate B if liquidatable, then roll next block to unwind A's long and withdraw all A funds
        if (clearingHouse.isLiquidatable(attackerB, ETH_PERP)) {
            vm.prank(liquidator);
            clearingHouse.liquidate(attackerB, ETH_PERP, handoff, type(uint256).max);
            vm.roll(vm.getBlockNumber() + 1);
        }
        vm.prank(attackerA);
        clearingHouse.closePosition(ETH_PERP, capNet, 0, vm.getBlockTimestamp());
        uint256 balA = vault.balanceOf(attackerA, address(usdc));
        if (balA > 0) {
            vm.prank(attackerA);
            clearingHouse.withdraw(address(usdc), balA);
        }
        uint256 balB = vault.balanceOf(attackerB, address(usdc));
        uint256 lockedB = clearingHouse.getPosition(attackerB, ETH_PERP).margin;
        if (balB > lockedB) {
            vm.prank(attackerB);
            clearingHouse.withdraw(address(usdc), balB - lockedB);
        }

        (uint256 fi, uint256 fs, uint256 soc, uint256 unc, uint256 uf) = clearingHouse.shortfallStats(address(usdc));
        shortfall = fi + fs + soc + unc + uf;
        attackerNet = int256(usdc.balanceOf(attackerA) + usdc.balanceOf(attackerB)) - int256(depA + depB);
    }

    function test_R9_M1_FailingControl_HalfBookAndRound8CapsDrain_CrossBookCapStopsIt() public {
        uint256 snap = vm.snapshotState();

        // 1. Failing control: half-book cap (24.70 net / 49.40 gross) produces shortfall > 0 AND attacker profit > 0
        (int256 netHalf, uint256 sfHalf) = _runCrossBookSwing(24_699991424709795498, 49_399982849419590996);
        assertGt(sfHalf, 0, "half-book failing control MUST trigger insurance-fund shortfall");
        assertGt(netHalf, 0, "half-book failing control MUST yield attacker profit");

        // 2. Failing control: legacy Round 8 cap (38.47 net / 153.90 gross) produces large shortfall & profit
        vm.revertToState(snap);
        (int256 netR8, uint256 sfR8) = _runCrossBookSwing(38_475504067871409241, 153_902016271485636964);
        assertGt(sfR8, 0, "Round 8 failing control MUST trigger insurance-fund shortfall");
        assertGt(netR8, 0, "Round 8 failing control MUST yield attacker profit");

        // 3. Fixed Round 9 cross-book cap (12.58 net / 25.17 gross): ZERO shortfall and attacker net <= 0!
        vm.revertToState(snap);
        uint128 safeNet = SafeOiCaps.safeMaxNetOI(IVAMM(address(vamm)), 1_000, 200);
        (int256 netFixed, uint256 sfFixed) = _runCrossBookSwing(safeNet, safeNet * 2);
        assertEq(sfFixed, 0, "cross-book cap MUST produce zero shortfall");
        assertLe(netFixed, 0, "cross-book cap MUST prevent attacker profit");
    }

    function testFuzz_R9_M1_OppositeOISweepNoShortfallOrProfit(
        uint16 oppFracRaw,
        uint16 shareRaw,
        bool isLong,
        bool zeroFee
    ) public {
        uint256 oppFracBps = bound(uint256(oppFracRaw), 0, 10_000);
        uint256 shareBps = bound(uint256(shareRaw), 500, 10_000);

        vm.startPrank(admin);
        (uint128 maxGross, uint128 maxNet) =
            SafeOiCaps.configureSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 1_000, 200);
        if (zeroFee) marketRegistry.setMarketParams(ETH_PERP, 0, address(feeRouter), address(insuranceFund));
        vm.stopPrank();

        // Seed incumbent opposite OI across the full [0, maxSide] range:
        // when oppSize > maxNet, pre-fill maxNet opposite + extra attack-side (carol) + extra opposite (incumbent)
        // so gross = maxNet + 2 * extra <= 2 * maxNet == maxGross and net = maxNet!
        uint256 maxSide = (uint256(maxGross) + uint256(maxNet)) / 2;
        uint128 oppSize = uint128((maxSide * oppFracBps) / 10_000);
        uint128 preAttack = 0;
        if (oppSize >= 1e15) {
            fundAndDeposit(incumbent, 200_000e18);
            uint128 firstLeg = oppSize > maxNet ? maxNet : oppSize;
            vm.prank(incumbent);
            clearingHouse.openPosition(
                ETH_PERP, !isLong, firstLeg, !isLong ? type(uint256).max : 0, vm.getBlockTimestamp()
            );
            if (oppSize > maxNet) {
                preAttack = oppSize - maxNet;
                if (preAttack >= 1e15) {
                    fundAndDeposit(carol, 200_000e18);
                    vm.prank(carol);
                    clearingHouse.openPosition(
                        ETH_PERP, isLong, preAttack, isLong ? type(uint256).max : 0, vm.getBlockTimestamp()
                    );
                    // R10 M-1: growing the larger side above max(G/2, C) requires moving toward index,
                    // so place the index beyond the post-leg-3 mark before opening incumbent's extra leg.
                    setOraclePrice(!isLong ? 2_080e18 : 1_920e18);
                    vm.prank(incumbent);
                    clearingHouse.openPosition(
                        ETH_PERP, !isLong, preAttack, !isLong ? type(uint256).max : 0, vm.getBlockTimestamp()
                    );
                } else {
                    preAttack = 0;
                    oppSize = firstLeg;
                }
            }
        }

        // Compute max attack side room remaining up to per-side cap (G+C)/2 & net cap (oppSize + maxNet)
        uint256 targetAttackTotal = uint256(oppSize) + uint256(maxNet);
        if (targetAttackTotal > maxSide) targetAttackTotal = maxSide;
        uint256 room = targetAttackTotal - uint256(preAttack);
        if (room < 1e15) return;
        (uint256 xNow, uint256 yNow) = vamm.getReserves();
        uint256 x0 = xNow + clearingHouse.totalLongOI(ETH_PERP) - clearingHouse.totalShortOI(ETH_PERP);
        uint256 k0 = xNow * yNow;
        {
            uint256 xPeak = isLong ? xNow - room : xNow + room;
            uint256 yPeak = (k0 + xPeak - 1) / xPeak;
            uint256 pPeak = Calculations.mulDivRoundingUp(yPeak, 1e18, xPeak);
            // 1-wei pad in the trade's direction so discrete vAMM rounding never crosses pPeak on toward-index arb
            setOraclePrice(isLong ? pPeak + 1e6 : pPeak - 1e6);
        }

        uint256 depA = 200_000e18;
        uint256 depB = 200_000e18;
        fundAndDeposit(attackerA, depA);
        fundAndDeposit(attackerB, depB);

        vm.prank(attackerA);
        clearingHouse.openPosition(
            ETH_PERP, isLong, uint128(room), isLong ? type(uint256).max : 0, vm.getBlockTimestamp()
        );

        uint256 bTarget = (room * shareBps) / 10_000;
        uint128 slice = uint128(bTarget / 5);
        if (slice >= 1e15) {
            for (uint256 i = 0; i < 5; i++) {
                int256 curA = clearingHouse.getPosition(attackerA, ETH_PERP).size;
                uint128 absA = uint128(uint256(curA >= 0 ? curA : -curA));
                uint128 step = slice;
                if (absA <= step || absA - step < 1e15) step = absA;
                if (step == 0) break;
                vm.prank(attackerA);
                clearingHouse.closePosition(ETH_PERP, step, isLong ? 0 : type(uint256).max, vm.getBlockTimestamp());
                vm.prank(attackerB);
                clearingHouse.openPosition(
                    ETH_PERP, isLong, step, isLong ? type(uint256).max : 0, vm.getBlockTimestamp()
                );
            }
        }

        int256 remA = clearingHouse.getPosition(attackerA, ETH_PERP).size;
        uint128 absRemA = uint128(uint256(remA >= 0 ? remA : -remA));
        if (absRemA > 0) {
            vm.prank(attackerA);
            clearingHouse.closePosition(ETH_PERP, absRemA, isLong ? 0 : type(uint256).max, vm.getBlockTimestamp());
        }
        uint256 balA = vault.balanceOf(attackerA, address(usdc));
        if (balA > 0) {
            vm.prank(attackerA);
            clearingHouse.withdraw(address(usdc), balA);
        }
        uint256 balB = vault.balanceOf(attackerB, address(usdc));
        uint256 mB = clearingHouse.getPosition(attackerB, ETH_PERP).margin;
        if (balB > mB) {
            vm.prank(attackerB);
            clearingHouse.withdraw(address(usdc), balB - mB);
        }

        // Move index to the opposite extreme of the capped book [X0 - M, X0 + M] and liquidate B if liquidatable!
        {
            uint256 xOpp = isLong ? x0 + maxSide : x0 - maxSide;
            uint256 yOpp = (k0 + xOpp - 1) / xOpp;
            uint256 pOpp = Calculations.mulDiv(yOpp, 1e18, xOpp);
            setOraclePrice(pOpp);
        }
        if (clearingHouse.isLiquidatable(attackerB, ETH_PERP)) {
            int256 szB = clearingHouse.getPosition(attackerB, ETH_PERP).size;
            uint128 absB = uint128(uint256(szB >= 0 ? szB : -szB));
            vm.prank(liquidator);
            clearingHouse.liquidate(attackerB, ETH_PERP, absB, isLong ? 0 : type(uint256).max);
        }

        (uint256 fi, uint256 fs, uint256 soc, uint256 unc, uint256 uf) = clearingHouse.shortfallStats(address(usdc));
        assertEq(fi + fs + soc + unc + uf, 0, "M-1 opposite-OI fuzz: zero shortfall across all tiers");
        int256 netProfit = int256(usdc.balanceOf(attackerA) + usdc.balanceOf(attackerB)) - int256(depA + depB);
        assertLe(netProfit, 0, "M-1 opposite-OI fuzz: attacker cannot profit");
        uint256 nonAttackerClaims = vault.balanceOf(honest, address(usdc))
            + (oppSize >= 1e15 ? vault.balanceOf(incumbent, address(usdc)) - clearingHouse.getPosition(incumbent, ETH_PERP).margin : 0);
        assertGe(usdc.balanceOf(address(vault)), nonAttackerClaims, "honest + incumbent free custody intact");
    }

    function test_R9_M1_DeterministicOppositeBookLiquidation_BothSidesZeroShortfall() public {
        // Deterministic proof (both long & short) that B actually becomes liquidatable on a full cross-book
        // swing under Round 9 caps, is liquidated in full, and still produces ZERO shortfall across all tiers.
        uint256 snap = vm.snapshotState();
        for (uint256 dir = 0; dir < 2; dir++) {
            vm.revertToState(snap);
            bool isLong = dir == 0;
            vm.startPrank(admin);
            (uint128 maxGross, uint128 maxNet) =
                SafeOiCaps.configureSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 1_000, 200);
            marketRegistry.setMarketParams(ETH_PERP, 0, address(feeRouter), address(insuranceFund));
            vm.stopPrank();
            uint256 maxSide = (uint256(maxGross) + uint256(maxNet)) / 2;

            (uint256 x0, uint256 y0) = vamm.getReserves();
            uint256 k0 = x0 * y0;
            uint256 xPeak = isLong ? x0 - maxNet : x0 + maxNet;
            uint256 pPeak = Calculations.mulDivRoundingUp((k0 + xPeak - 1) / xPeak, 1e18, xPeak);
            setOraclePrice(isLong ? pPeak + 1e6 : pPeak - 1e6);

            uint256 dep = 200_000e18;
            fundAndDeposit(attackerA, dep);
            fundAndDeposit(attackerB, dep);
            vm.prank(attackerA);
            clearingHouse.openPosition(ETH_PERP, isLong, maxNet, isLong ? type(uint256).max : 0, vm.getBlockTimestamp());
            uint128 handoff = uint128((uint256(maxNet) * 5) / 100);
            vm.prank(attackerA);
            clearingHouse.closePosition(ETH_PERP, handoff, isLong ? 0 : type(uint256).max, vm.getBlockTimestamp());
            vm.prank(attackerB);
            clearingHouse.openPosition(ETH_PERP, isLong, handoff, isLong ? type(uint256).max : 0, vm.getBlockTimestamp());
            uint256 freeB = vault.balanceOf(attackerB, address(usdc)) - clearingHouse.getPosition(attackerB, ETH_PERP).margin;
            vm.prank(attackerB);
            clearingHouse.withdraw(address(usdc), freeB);
            vm.prank(attackerA);
            clearingHouse.closePosition(ETH_PERP, maxNet - handoff, isLong ? 0 : type(uint256).max, vm.getBlockTimestamp());

            // Swing index to the opposite extreme (x0 ± maxSide) and mark to ~x0 ± maxNet so B IS strictly liquidatable!
            uint256 xOpp = isLong ? x0 + maxSide : x0 - maxSide;
            uint256 pOpp = Calculations.mulDiv((k0 + xOpp - 1) / xOpp, 1e18, xOpp);
            setOraclePrice(pOpp);
            fundAndDeposit(incumbent, dep);
            vm.prank(incumbent);
            clearingHouse.openPosition(
                ETH_PERP, !isLong, maxNet, !isLong ? type(uint256).max : 0, vm.getBlockTimestamp()
            );

            assertTrue(clearingHouse.isLiquidatable(attackerB, ETH_PERP), "B MUST be liquidatable at opposite extreme");
            vm.prank(liquidator);
            clearingHouse.liquidate(attackerB, ETH_PERP, handoff, isLong ? 0 : type(uint256).max);
            assertEq(clearingHouse.getPosition(attackerB, ETH_PERP).size, 0, "B fully liquidated");
            (uint256 fi, uint256 fs, uint256 soc, uint256 unc, uint256 uf) = clearingHouse.shortfallStats(address(usdc));
            assertEq(fi + fs + soc + unc + uf, 0, "deterministic opposite-book liquidation MUST have zero shortfall");
        }
    }

    function test_R9_M1_HighImrShortRemoveMarginEntryPriceFloor() public {
        // PoC_R8_D control: 20% IMR / 5% MMR / 2% penalty market
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 2_000, 500, 200, 1_000e18, 0, 1e15);

        fundAndDeposit(attackerA, 50_000e18);
        // Open 10 ETH short at ~1,980 entry price
        vm.prank(attackerA);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0, vm.getBlockTimestamp());
        IClearingHouse.PositionView memory pos = clearingHouse.getPosition(attackerA, ETH_PERP);
        uint256 entryIMR = Calculations.mulDiv(Calculations.mulDiv(10e18, pos.entryPriceX18, 1e18), 2_000, 10_000);

        // Index & mark dip -10% below entry (short is in profit, max(mark, index) < entryPriceX18)
        setOraclePrice(1_750e18);
        fundAndDeposit(attackerB, 50_000e18);
        vm.prank(attackerB);
        clearingHouse.openPosition(ETH_PERP, false, 50e18, 0, vm.getBlockTimestamp());

        // Attempting to strip margin below entry-price IMR must revert IMRBreach!
        uint256 excessAboveEntry = pos.margin > entryIMR ? pos.margin - entryIMR : 0;
        vm.prank(attackerA);
        vm.expectRevert(ClearingHouse.IMRBreach.selector);
        clearingHouse.removeMargin(ETH_PERP, excessAboveEntry + 1e18);
    }
}

// ============================================================================
// 2. L-2: Voluntary full close succeeds when liquidatable solely due to
//    funding/holding fee debt (eff >= mm), while partial close and unpaid-debt
//    shortfall still revert.
// ============================================================================
contract R9_L2_DebtOnlyVoluntaryFullCloseTest is Issue1LedgerBase {
    function _pokeEth() internal {
        vm.prank(address(clearingHouse));
        vamm.pokeFunding();
    }

    function test_R9_L2_ProfitableZeroBalanceFullClosePaysHoldingFeeDebt() public {
        vm.startPrank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 1_000, 500, 200, 1_000e18, 0, 1e15);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 10_000);
        vamm.setParams(0, 100, 1e18); // 100 bps/hr funding cap so debt accrues rapidly
        vm.stopPrank();
        _pokeEth();

        fundAndDeposit(alice, 2_000e18);
        // Alice opens 5 ETH short (~10,000 notional, ~1,000 IMR) and withdraws remaining free balance to 0
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 5e18, 0, vm.getBlockTimestamp());
        uint256 freeAlice = vault.balanceOf(alice, address(usdc)) - clearingHouse.getPosition(alice, ETH_PERP).margin;
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), freeAlice);

        // Index drops to 1,500 and Bob pushes mark to ~1,385 (< index), with Carol holding 1 ETH long
        // so shorts pay funding (~75/hr) + holding fee while Alice's short is deeply profitable!
        setOraclePrice(1_500e18);
        fundAndDeposit(carol, 10_000e18);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, type(uint256).max, vm.getBlockTimestamp());
        fundAndDeposit(bob, 300_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 200e18, 0, vm.getBlockTimestamp());

        // Accrue 45 hours so funding + holding fee drains Alice's ~1,000 margin and leaves fundingDebt > 0
        // while unrealized profit (+2,450) keeps eff >> mm (375)!
        for (uint256 i = 0; i < 45; i++) {
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            setOraclePrice(1_500e18);
            _pokeEth();
        }
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertGt(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, 0, "funding/holding fee debt accrued");
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "liquidatable solely due to fundingDebt");

        // Partial close MUST still revert PositionLiquidatable
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.PositionLiquidatable.selector);
        clearingHouse.closePosition(ETH_PERP, 2e18, type(uint256).max, vm.getBlockTimestamp());

        // Full voluntary close SUCCEEDS and settles full debt from realized profit!
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 5e18, type(uint256).max, vm.getBlockTimestamp());
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "fully closed");
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, 0, "debt settled in full");
        assertGt(vault.balanceOf(alice, address(usdc)), 1_500e18, "trader kept profit without liquidation penalty");
    }

    function test_R9_L2_InsufficientProfitToPayDebtStillReverts() public {
        // Realized profit + margin < fundingDebt must still revert InsufficientQuoteCollateral
        vm.prank(admin);
        vamm.setParams(0, 100, 1e18);
        setOraclePrice(2_350e18);
        _pokeEth();
        fundAndDeposit(alice, 30_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 100e18, type(uint256).max, vm.getBlockTimestamp());
        fundAndDeposit(bob, 10_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, vm.getBlockTimestamp());
        uint256 freeAlice = vault.balanceOf(alice, address(usdc)) - clearingHouse.getPosition(alice, ETH_PERP).margin;
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), freeAlice);

        // Accrue 35 hours of mark-over-index funding (> 5% IMR margin -> fundingDebt > 0, eff >> mm),
        // yet closing full 100 ETH down the curve realizes ~0 profit and cannot cover the carried debt!
        for (uint256 i = 0; i < 35; i++) {
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            setOraclePrice(2_350e18);
            _pokeEth();
        }
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertGt(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, 0, "funding debt accrued");
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "liquidatable due to fundingDebt");

        vm.prank(alice);
        vm.expectRevert(ClearingHouse.InsufficientQuoteCollateral.selector);
        clearingHouse.closePosition(ETH_PERP, 100e18, 0, vm.getBlockTimestamp());
    }
}

// ============================================================================
// 3. L-3 (ALL 4 Gaps) + I-1 (Case 2) + I-2 + I-16 in CuOracle
// ============================================================================
contract R9_CuOracleFixesTest is Test {
    address internal owner = makeAddr("owner");
    address internal newOwner = makeAddr("newOwner");
    address internal anchor = makeAddr("anchor");
    address internal p1 = makeAddr("p1");
    address internal p2 = makeAddr("p2");
    bytes32 internal constant ASSET = keccak256("H100");
    uint256 internal constant P0 = 2_000e18;

    CuOracle internal cu;
    R8MinMaxAgeRegistryStub internal regStub;

    function _commit(address who, uint256 px, bytes32 nonce) internal {
        vm.prank(who);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(px, nonce)), vm.getBlockTimestamp());
    }

    function _reveal(address who, uint256 px, bytes32 nonce) internal {
        vm.prank(who);
        cu.updatePrices(ASSET, px, nonce);
    }

    function setUp() public {
        vm.warp(1_760_000_000);
        vm.startPrank(owner);
        cu = new CuOracle(owner, 60);
        cu.grantRole(p1);
        cu.grantRole(p2);
        cu.registerAsset(ASSET);
        vm.stopPrank();

        _commit(owner, P0, keccak256("init"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(owner, P0, keccak256("init"));
    }

    function test_R9_L3_Gap1_And_Gap2_PerPublisherCommitClock() public {
        // Use 300s minTimeInterval so 63s hold is strictly inside minTimeInterval (discriminates old shared clock!)
        vm.startPrank(owner);
        cu.updateMinTimeInterval(300);
        cu.setAnchorPublisher(anchor);
        vm.stopPrank();
        vm.prank(anchor);
        cu.acceptAnchorPublisher();
        vm.prank(owner);
        cu.transferOwnership(newOwner);
        vm.prank(anchor);
        cu.suspendPublisher(p1);

        // Gap 1: suspended p1 makes ONE fresh non-renewal commit at T; at T + 63 (> 62s hold, < 300s minTimeInterval!),
        // honest p2 commits and MUST SUCCEED (old shared lastCommitTimestamp reverted MinTimeIntervalNotMet!)
        vm.warp(vm.getBlockTimestamp() + 300);
        _commit(p1, P0, keccak256("p1-c1"));
        vm.warp(vm.getBlockTimestamp() + 63);
        _commit(p2, P0, keccak256("p2-c1"));
        assertEq(cu.commitOwners(ASSET), p2, "Gap 1: honest p2 not blocked by suspended p1's 300s clock");

        // Gap 2: suspended p1 commits at T2, live self-renews at T2 + 301, REVEALS at T2 + 303 (clearing slot!),
        // and immediately tries to commit again at T2 + 303 -> MUST revert MinTimeIntervalNotMet!
        // (Old code left lastCommitTimestamp stale on live renewal and accepted the immediate post-reveal commit!)
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p2, P0, keccak256("p2-c1"));
        vm.warp(vm.getBlockTimestamp() + 300);
        _commit(p1, P0, keccak256("p1-r1"));
        vm.warp(vm.getBlockTimestamp() + 301);
        _commit(p1, P0, keccak256("p1-r2")); // live self-renewal updates _lastCommitByPublisher[p1]
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p1, P0, keccak256("p1-r2")); // clears slot
        vm.prank(p1);
        vm.expectRevert(CuOracle.MinTimeIntervalNotMet.selector);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(P0, keccak256("p1-r3"))), vm.getBlockTimestamp());
    }

    function test_R9_L3_Gap3_PerPublisherRevealSpacingAndSamePriceRefresh() public {
        vm.prank(owner);
        cu.updateMinTimeInterval(300);

        // p1 commits price move P1 and holds it for 400s before revealing
        uint256 p1Move1 = 2_010e18;
        uint256 p1Move2 = 2_020e18;
        vm.warp(vm.getBlockTimestamp() + 300);
        _commit(p1, p1Move1, keccak256("g3-1"));
        vm.warp(vm.getBlockTimestamp() + 400);
        _reveal(p1, p1Move1, keccak256("g3-1"));

        uint256 snapAfterReveal = vm.snapshotState();

        // Branch 1: p1 immediately commits a SECOND price move (allowed since p1's commit clock is 400s old)
        // and tries to reveal 2s later -> Gap 3 MUST revert MinTimeIntervalNotMet!
        _commit(p1, p1Move2, keccak256("g3-2"));
        vm.warp(vm.getBlockTimestamp() + 2);
        vm.prank(p1);
        vm.expectRevert(CuOracle.MinTimeIntervalNotMet.selector);
        cu.updatePrices(ASSET, p1Move2, keccak256("g3-2"));

        // Branch 2 (STRICTLY INSIDE the 300s interval!):
        // 2a. Same-price freshness refresh by p1 2s later SUCCEEDS!
        vm.revertToState(snapAfterReveal);
        _commit(p1, p1Move1, keccak256("g3-refresh"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p1, p1Move1, keccak256("g3-refresh"));

        // 2b. Honest p2's price-moving reveal 4s after p1's reveal SUCCEEDS (per-publisher reveal clock)!
        _commit(p2, p1Move2, keccak256("g3-p2"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p2, p1Move2, keccak256("g3-p2"));
        assertEq(cu.getLatestPrice(ASSET).price, p1Move2, "Gap 3: honest p2 unaffected inside 300s interval");
    }

    function test_R9_L3_Gap4_BoundedAdapterShieldCapPreservesOwnerCommit() public {
        // Wire a bounded adapter registry (maxAge = 3600)
        regStub = new R8MinMaxAgeRegistryStub(3_600);
        vm.prank(owner);
        cu.setMarketRegistry(address(regStub));

        // 1. Ordinary p1 commits and abandons -> after _suspendedCommitHold() (62s), p2 CAN take slot!
        vm.warp(vm.getBlockTimestamp() + 100);
        _commit(p1, 2_005e18, keccak256("g4-p1"));
        vm.warp(vm.getBlockTimestamp() + 61);
        vm.prank(p2);
        vm.expectRevert(CuOracle.CommitPendingFromAnotherPublisher.selector);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(uint256(2_005e18), keccak256("g4-p2"))), vm.getBlockTimestamp());

        vm.warp(vm.getBlockTimestamp() + 2); // now 63s > 62s hold
        _commit(p2, 2_005e18, keccak256("g4-p2"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p2, 2_005e18, keccak256("g4-p2"));
        assertEq(cu.getLatestPrice(ASSET).price, 2_005e18, "Gap 4: p2 evicted abandoned p1 commit after hold");

        // 2. Owner's pending commit on the SAME bounded registry stays shielded PAST _suspendedCommitHold()!
        vm.warp(vm.getBlockTimestamp() + 100);
        _commit(owner, 2_500e18, keccak256("g4-owner"));
        vm.warp(vm.getBlockTimestamp() + 1_000); // >> 62s hold, still < maxCommitAge (3600s)
        vm.prank(p2);
        vm.expectRevert(CuOracle.CommitPendingFromAnotherPublisher.selector);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(uint256(2_006e18), keccak256("g4-p2-evict"))), vm.getBlockTimestamp());
    }

    function test_R9_I16_ExpirySnapshotLowerAndDecreaseExpireIncrease() public {
        // 1. Pre-expiry increase still obeys original commitExpiresAt snapshot (never extends pending commit!)
        vm.warp(vm.getBlockTimestamp() + 100);
        _commit(p1, 2_005e18, keccak256("i16-1")); // expiresAt = T + 3600
        vm.warp(vm.getBlockTimestamp() + 100);
        vm.prank(owner);
        cu.updateMaxCommitAge(7_200); // raised BEFORE expiry
        vm.warp(vm.getBlockTimestamp() + 3_501); // now T + 3601 > original 3600 snapshot
        vm.prank(p1);
        vm.expectRevert(CuOracle.CommitExpired.selector);
        cu.updatePrices(ASSET, 2_005e18, keccak256("i16-1"));

        // 2. Immediate tightening + decrease -> expire -> increase NEVER resurrects (_commitExpiredBefore)!
        vm.warp(vm.getBlockTimestamp() + 100);
        _commit(p1, 2_006e18, keccak256("i16-2")); // committed under maxCommitAge = 7200
        vm.warp(vm.getBlockTimestamp() + 100);
        vm.prank(owner);
        cu.updateMaxCommitAge(600); // tighten to 600s
        vm.warp(vm.getBlockTimestamp() + 600); // now 700s old -> expired under 600s IMMEDIATELY!
        vm.prank(p1);
        vm.expectRevert(CuOracle.CommitExpired.selector);
        cu.updatePrices(ASSET, 2_006e18, keccak256("i16-2"));

        vm.prank(owner);
        cu.updateMaxCommitAge(7_200); // raise back to 7200s -> STILL expired!
        vm.prank(p1);
        vm.expectRevert(CuOracle.CommitExpired.selector);
        cu.updatePrices(ASSET, 2_006e18, keccak256("i16-2"));

        // 3. postLockoutReset keeps post-lockout self-renewal shielded against p2 through _suspendedCommitHold()!
        vm.startPrank(owner);
        cu.updateMaxCommitAge(3_600);
        cu.updateCommitRevealDelay(60);
        cu.setAnchorPublisher(anchor);
        vm.stopPrank();
        vm.prank(anchor);
        cu.acceptAnchorPublisher();
        vm.prank(owner);
        cu.transferOwnership(newOwner);
        vm.prank(anchor);
        cu.suspendPublisher(p1);

        // Anchor commits at tAnc, reveals at tAnc + 60 -> lockoutEnd = tAnc + 3600
        uint256 tAnc = vm.getBlockTimestamp() + 100;
        vm.warp(tAnc);
        _commit(anchor, P0, keccak256("i16-anc"));
        // p1 commits at tAnc + 61 (before anchor reveal) -> original slotExpiresAt = tAnc + 3661
        vm.warp(tAnc + 61);
        _commit(p1, P0, keccak256("i16-p1-pre"));
        // Anchor reveals -> p1 is locked out until tAnc + 3600
        _reveal(anchor, P0, keccak256("i16-anc"));
        // At tAnc + 3605 (after lockout, while slot still live), p1 self-renews -> postLockoutReset sets slotExpiresAt = lockoutEnd + maxCommitAge!
        vm.warp(tAnc + 3_605);
        _commit(p1, P0, keccak256("i16-p1-post"));
        // At tAnc + 3662 (PAST original 3661 slotExpiresAt, BEFORE lockoutEnd + hold = tAnc + 3780), p2 MUST be blocked!
        vm.warp(tAnc + 3_662);
        vm.prank(p2);
        vm.expectRevert(CuOracle.CommitPendingFromAnotherPublisher.selector);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(P0, keccak256("i16-p2-snipe"))), vm.getBlockTimestamp());
    }

    function test_R9_I1_And_I2_AnchorBoundsAndMidWindowNonErasure() public {
        // I-2: grant anchor allowedRoles and have it reveal as an ORDINARY publisher BEFORE accepting anchor role,
        // populating `_lastPublisherPrices` with `publisher = anchor` (old code half-band-blocks 2,000 -> 2,038!)
        vm.prank(owner);
        cu.grantRole(anchor);

        vm.warp(vm.getBlockTimestamp() + 100);
        _commit(anchor, P0, keccak256("i2-pub"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(anchor, P0, keccak256("i2-pub"));

        // Now nominate & accept anchor role, then start handover window 1
        vm.prank(owner);
        cu.setAnchorPublisher(anchor);
        vm.prank(anchor);
        cu.acceptAnchorPublisher();
        vm.prank(owner);
        cu.transferOwnership(newOwner);

        // Anchor moves full band (+190 bps = 2,038e18, strictly > 95 bps half-band!) -> SUCCEEDS because
        // I-2 excludes `anchorPublisher` in `_boundsAnchorStep`!
        vm.warp(vm.getBlockTimestamp() + 11 minutes);
        _commit(anchor, 2_038e18, keccak256("i2-1"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(anchor, 2_038e18, keccak256("i2-1"));
        assertEq(cu.getLatestPrice(ASSET).price, 2_038e18, "I-2: anchor not self-bounded by its own publisher reveal");

        // I-1 mid-window non-erasure: honest p2 reveals 2,000e18 (_referencePrices = (2,000, p2)),
        // then suspended p1 reveals 2,038e18 -> p2's _referencePrices MUST NOT be erased!
        vm.warp(vm.getBlockTimestamp() + 100);
        _commit(p2, 2_000e18, keccak256("i1-p2"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p2, 2_000e18, keccak256("i1-p2"));

        vm.prank(anchor);
        cu.suspendPublisher(p1);
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        _commit(p1, 2_038e18, keccak256("i1-p1-susp"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p1, 2_038e18, keccak256("i1-p1-susp"));

        vm.warp(vm.getBlockTimestamp() + 11 minutes);
        _commit(anchor, 2_076e18, keccak256("i1-anc-bad"));
        vm.warp(vm.getBlockTimestamp() + 2);
        vm.prank(anchor);
        vm.expectRevert(abi.encodeWithSelector(CuOracle.PriceMoveTooLarge.selector, 2_000e18, 2_076e18));
        cu.updatePrices(ASSET, 2_076e18, keccak256("i1-anc-bad"));
    }

    function test_R9_I1_Case2_ExactNextWindowBoundAfterAnchorDrift() public {
        vm.prank(owner);
        cu.setAnchorPublisher(anchor);
        vm.prank(anchor);
        cu.acceptAnchorPublisher();

        // Start window 1 and suspend p1
        vm.prank(owner);
        cu.transferOwnership(newOwner);
        vm.prank(anchor);
        cu.suspendPublisher(p1);

        // Suspended p1 reveals 1,970e18 (within 190 bps of 2,000); anchor is still 2,000
        vm.warp(vm.getBlockTimestamp() + 100);
        _commit(p1, 1_970e18, keccak256("c2-p1"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p1, 1_970e18, keccak256("c2-p1"));

        // In window 1, anchor ignores suspended p1 and moves anchor up to 2,038e18 (published? No, superseded reveal
        // so latestPrices stays 1,970e18 with _latestRevealer = p1 while anchor moves to 2,007e18!)
        // Wait: commit anchor BEFORE p1's commit? No, easier: anchor commits at t0, p1 commits at t0+1 & reveals 1,970,
        // then anchor reveals superseded 2,007 -> anchor becomes 2,007, latestPrices stays 1,970 (_latestRevealer = p1)!
        vm.warp(vm.getBlockTimestamp() + 11 minutes);
        _commit(anchor, 2_007e18, keccak256("c2-anc-sup"));
        vm.warp(vm.getBlockTimestamp() + 2);
        // p1 commits AFTER anchor commit and reveals 1,970 -> prevTime > anchor commitTime!
        _commit(p1, 1_970e18, keccak256("c2-p1-2"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p1, 1_970e18, keccak256("c2-p1-2"));
        // Now anchor's superseded reveal moves ownerAnchorPrices to 2,007 while latestPrices stays 1,970 (_latestRevealer = p1)!
        _reveal(anchor, 2_007e18, keccak256("c2-anc-sup"));
        assertEq(cu.ownerAnchorPrices(ASSET), 2_007e18);
        assertEq(cu.getLatestPrice(ASSET).price, 1_970e18);

        // Window 1 ends (acceptOwnership), newOwner confirms anchor, starts Window 2 (p1 is NO LONGER suspended!)
        vm.prank(newOwner);
        cu.acceptOwnership();
        vm.prank(newOwner);
        cu.confirmAnchorPublisher(anchor);
        vm.prank(newOwner);
        cu.transferOwnership(owner);

        // In window 2, anchor attempts 2,040e18 (within 190 bps of anchor 2,007 = 2,045, but > 190 bps of p1's live 1,970 = 2,007.43):
        // MUST REVERT PriceMoveTooLarge(1_970e18, 2_040e18)!
        vm.warp(vm.getBlockTimestamp() + 11 minutes);
        _commit(anchor, 2_040e18, keccak256("c2-w2-bad"));
        vm.warp(vm.getBlockTimestamp() + 2);
        vm.prank(anchor);
        vm.expectRevert(abi.encodeWithSelector(CuOracle.PriceMoveTooLarge.selector, 1_970e18, 2_040e18));
        cu.updatePrices(ASSET, 2_040e18, keccak256("c2-w2-bad"));
    }
}

// ============================================================================
// 4. I-5: Sibling market empty-returndata index oracle never panics
//    ClearingHouse (settleFunding, closePosition, addMargin, liquidate).
// ============================================================================
contract R9_I5_EmptyReturndataClearingHouseTest is Issue1LedgerBase {
    bytes32 internal constant M2_ID = keccak256("M2-PERP");
    vAMM internal vamm2;
    R8EmptyPriceOracle internal badOracle;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        badOracle = new R8EmptyPriceOracle(2_000e18, address(marketRegistry));
        vamm2 = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (address(clearingHouse), address(badOracle), 2_000e18, 1_000e18, 1e24, 0, 100, 1e18)
                    )
                )
            )
        );
        vamm2.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: M2_ID,
                vamm: address(vamm2),
                oracle: address(badOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 10,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(M2_ID, 1_000, 500, 200, 1_000e18, 0, 1e15);
        vm.stopPrank();
    }

    function test_R9_I5_SiblingEmptyReturndataDoesNotBreakHealthyMarket() public {
        fundAndDeposit(alice, 20_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 5e18, type(uint256).max, vm.getBlockTimestamp());
        clearingHouse.openPosition(M2_ID, true, 2e18, type(uint256).max, vm.getBlockTimestamp());
        vm.stopPrank();

        // Strip Alice's free balance (leaving 200e18 free for addMargin tests) BEFORE sibling oracle fails
        uint256 freeBefore = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), freeBefore - 200e18);

        // Sibling market M2's index oracle mutates to return 0 bytes on getPrice() (while M2 stays unpaused!)
        badOracle.setReturnEmpty(true);

        // 0. Strict withdraw protection preserved: withdraw reverts while sibling unpaused oracle is unreadable
        vm.prank(alice);
        vm.expectRevert();
        clearingHouse.withdraw(address(usdc), 1e18);

        // 1. settleFunding on ETH_PERP succeeds cleanly
        vm.warp(vm.getBlockTimestamp() + 60);
        setOraclePrice(2_000e18);
        clearingHouse.settleFunding(ETH_PERP, alice);

        // 2. addMargin on ETH_PERP succeeds cleanly
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, 100e18);

        // 3. closePosition on ETH_PERP succeeds cleanly
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, vm.getBlockTimestamp());

        // 4. addMargin on M2 itself (whose own oracle returns 0 bytes) succeeds cleanly without ABI decode panic!
        vm.prank(alice);
        clearingHouse.addMargin(M2_ID, 50e18);

        // 5. liquidate on ETH_PERP succeeds cleanly when ETH_PERP goes underwater
        setOraclePrice(1_500e18);
        // Move vAMM mark into liquidation band
        fundAndDeposit(bob, 100_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 120e18, 0, vm.getBlockTimestamp());
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP));
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 4e18, 0);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "I-5: liquidation succeeded despite sibling 0-byte oracle");
    }
}

// ============================================================================
// 5. I-12 & I-19: MultisigKeyCutover.executeNominate & SafeOiCaps guards
// ============================================================================
contract R9_ScriptsFixesTest is CutoverFixture {
    function setUp() public override {
        super.setUp();
        _handAllToDeployer();
    }

    function test_R9_I12_NominateRequiresOracleAdminAndClearsStalePendingAnchor() public {
        MultisigKeyCutover cutover = new MultisigKeyCutover();
        MultisigKeyCutover.Config memory c = _config();

        // 1. Zero oracleAdmin rejected before broadcasting
        c.oracleAdmin = address(0);
        vm.expectRevert(bytes("ORACLE_ADMIN_MULTISIG not set"));
        cutover.executeNominate(c);

        // 2. When anchorPublisher == anchor AND a stale competing pendingAnchorPublisher exists,
        //    executeNominate clears pendingAnchorPublisher to address(0) cleanly!
        c = _config();
        address desiredAnchor = c.anchorPublisher;
        address staleNominee = makeAddr("staleNominee");
        // Set desiredAnchor as active anchorPublisher, then nominate staleNominee
        vm.prank(deployer);
        cuOracle.setAnchorPublisher(desiredAnchor);
        vm.prank(desiredAnchor);
        cuOracle.acceptAnchorPublisher();
        vm.prank(deployer);
        cuOracle.setAnchorPublisher(staleNominee);
        assertEq(cuOracle.anchorPublisher(), desiredAnchor);
        assertEq(cuOracle.pendingAnchorPublisher(), staleNominee);

        cutover.executeNominate(c);
        assertEq(cuOracle.pendingAnchorPublisher(), address(0), "I-12: stale pendingAnchorPublisher cleared");
        assertEq(cuOracle.anchorPublisher(), desiredAnchor, "I-12: active anchorPublisher preserved");
    }
}

contract R9_I19_SafeOiCapsGuardsTest is Issue1LedgerBase {
    function test_R9_I19_GrossCapUpperBoundAndFailClosedIndexStep() public {
        R9SafeOiCapsHarness h = new R9SafeOiCapsHarness();
        uint128 m = SafeOiCaps.safeMaxOneSideOI(IVAMM(address(vamm)), 500, 150);
        uint128 safeNet = SafeOiCaps.safeMaxNetOI(IVAMM(address(vamm)), 500, 150);

        // 1. requireSafeOiCaps rejects grossCap + netCap > 2 * maxOneSide (e.g., legacy 4x gross!)
        vm.prank(admin);
        clearingHouse.setOpenInterestCaps(ETH_PERP, safeNet * 4, safeNet);
        vm.expectRevert(bytes("SafeOiCaps: caps exceed sweep bound"));
        h.requireSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 150);

        // 2. reconcileSafeOiCaps tightens legacy 4x gross down to <= 2 * maxOneSide - netCap
        vm.startPrank(admin);
        assertTrue(SafeOiCaps.reconcileSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 150));
        vm.stopPrank();
        (uint128 gRec, uint128 nRec) = clearingHouse.openInterestCaps(ETH_PERP);
        assertLe(uint256(gRec) + uint256(nRec), 2 * uint256(m), "reconciled caps obey G + C <= 2M");
        h.requireSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 150);

        // 3. Valid custom (M, M) config passes requireSafeOiCaps and is preserved as no-op by reconcileSafeOiCaps
        vm.startPrank(admin);
        clearingHouse.setOpenInterestCaps(ETH_PERP, m, m);
        h.requireSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 150);
        assertFalse(SafeOiCaps.reconcileSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 150));
        vm.stopPrank();

        // 4. requireSafeIndexOracleStep FAILS CLOSED on a push oracle lacking maxPriceMoveBps() (MockOracle)
        vm.expectRevert(bytes("SafeOiCaps: index publisher lacks maxPriceMoveBps"));
        h.requireSafeIndexOracleStep(address(oracle), 500, 200);
    }

    function test_R9_I4_UpgradeVammReconcileCapsAfterResetAndHandoverSkip() public {
        R9UpgradeVammHarness upg = new R9UpgradeVammHarness();
        // Set oversized caps on ETH_PERP, then run _reconcileCapsAfterReset as shared owner (admin -> upg)
        vm.startPrank(admin);
        clearingHouse.setOpenInterestCaps(ETH_PERP, 100e18, 50e18);
        clearingHouse.transferOwnership(address(upg));
        vamm.transferOwnership(address(upg));
        vm.stopPrank();
        vm.startPrank(address(upg));
        clearingHouse.acceptOwnership();
        vamm.acceptOwnership();
        vm.stopPrank();

        // Active shared owner reconciles caps cleanly
        upg.reconcileCapsAfterResetPublic(vamm);
        uint128 m = SafeOiCaps.safeMaxOneSideOI(IVAMM(address(vamm)), 500, 150);
        (uint128 g1, uint128 n1) = clearingHouse.openInterestCaps(ETH_PERP);
        assertLe(uint256(g1) + uint256(n1), 2 * uint256(m), "I-4: reconcile tightened caps after reset");

        // During a ClearingHouse handover (activeOwner == address(0)) with OVERSIZED caps,
        // _reconcileCapsAfterReset MUST skip cleanly without reverting AND leave caps unchanged!
        vm.startPrank(address(upg));
        clearingHouse.setOpenInterestCaps(ETH_PERP, 100e18, 50e18);
        clearingHouse.transferOwnership(admin);
        vm.stopPrank();
        assertEq(clearingHouse.activeOwner(), address(0));
        upg.reconcileCapsAfterResetPublic(vamm);
        (uint128 g2, uint128 n2) = clearingHouse.openInterestCaps(ETH_PERP);
        assertEq(g2, 100e18, "I-4: handover skip left gross cap untouched");
        assertEq(n2, 50e18, "I-4: handover skip left net cap untouched");
    }
}
