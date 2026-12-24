// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console} from "forge-std/console.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {IVAMM} from "../../src/Interfaces/IVAMM.sol";
import {vAMM} from "../../src/vAMM.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {Calculations} from "../../src/Libraries/Calculations.sol";
import {SafeOiCaps} from "../../script/SafeOiCaps.sol";
import {Issue1InvariantBase} from "./Issue1Invariants.t.sol";

/// @notice H-1 / M-1 Capped Custody Invariant Suite (NOGAP + exact sqrt SafeOiCaps on all three markets).
/// @dev Complements the deterministic M-1 fractional hand-over proof in `test/audit-fixes-minimal/R8_Fixes.t.sol`
///      by verifying across stateful fuzz campaigns that:
///      - SafeOiCaps (`M = safeMaxOneSideOI = floor(X0 * (r - 1) / (r + 1))` where
///        `r = sqrt((10_000 + IMR) / (10_000 + PEN))`, requiring `G + C <= 2 * M`, with default
///        `C = maxNetOI = floor(2 * M / 3)` and `G = maxGrossOI = 2 * C`) enforced via growing-side
///        `checkOpenInterestCaps` on every non-reduction open (net-cap and dominant-side growth
///        assertions in InvariantHandler._trade);
///      - Zero shortfall occurs (`NOGAP-1`, under L-4 short-side bounded steps);
///      - ALL withdrawable claims across every holder plus funding pots & surplus remain physically backed
///        by recognized vault custody (accounting only for exact IMR-to-MMR margin erosion slack and fill dust);
///      - A deterministic failing-control test proves that the exact same custody predicate FAILS under both
///        the superseded linear cap and a 6x cap with zero erosion slack, while PASSING under the new sqrt cap;
///      - Terminal unwind closes all OI with zero shortened withdrawals, zero shortfall, and
///        `T + dustTol >= L + P + S`.
contract Issue1CappedCustodyInvariantTest is Issue1InvariantBase {
    function _funded() internal pure override returns (bool) {
        return true;
    }

    function _noGap() internal pure override returns (bool) {
        return true;
    }

    function _key() internal pure override returns (string memory) {
        return "CAPPED";
    }

    function _afterDeploy() internal override {
        sys.capped = true;
        vm.startPrank(sys.admin);
        for (uint256 m = 0; m < 3; m++) {
            (uint128 maxGross, uint128 maxNet) =
                SafeOiCaps.configureSafeOiCaps(sys.ch, sys.ids[m], IVAMM(address(sys.vamms[m])), 1000, 200);
            assertGt(maxNet, 0, "CAPPED: maxNetOI must be nonzero");
            assertEq(maxGross, maxNet * 2, "CAPPED: maxGrossOI must be 2x maxNetOI");
        }
        vm.stopPrank();
    }

    /// @dev Mirrors `ClearingHouseLogicBase._unitsWorth`: fewest quote-token units whose par-capped
    ///      haircut valuation is at least `valueX18`.
    function _unitsWorth(address tk, uint256 valueX18) internal view returns (uint256) {
        if (valueX18 == 0) return 0;
        ICollateralVault.CollateralConfig memory cfg = sys.vault.getConfig(tk);
        uint256 px = sys.qOracle.getPrice(cfg.oracleSymbol);
        if (px == 0) return 0;
        uint256 p = px < 1e18 ? px : 1e18;
        return Calculations.mulDivRoundingUp(
            Calculations.mulDivRoundingUp(valueX18, 10_000, 10_000 - cfg.haircutBps), cfg.baseUnit, p
        );
    }

    /// @dev Computes the aggregate withdrawable-claims custody check for quote token `t`:
    ///      `recognizedCustody (T)` vs `sum_u freeUnits(u, tk) + P + S` and exact IMR-to-MMR `erosionSlack`.
    function _withdrawableCustodySnapshot(uint256 t)
        internal
        view
        returns (bool skip, uint256 recognizedT, uint256 totalClaims, uint256 totalErosionSlack)
    {
        address tk = handler.tokenAt(t);
        (,,, uint256 uncovered,) = sys.ch.shortfallStats(tk);
        if (sys.vault.wipedOut(tk) || uncovered != 0) return (true, 0, 0, 0);

        uint256 ps;
        for (uint256 m = 0; m < 3; m++) {
            if (handler.marketTok(m) != t) continue;
            if (sys.reg.isPaused(sys.ids[m])) return (true, 0, 0, 0);
            ps += sys.ch.fundingPot(sys.ids[m]) + sys.ch.fundingSurplus(sys.ids[m]);
        }

        uint256 phys = MockERC20(tk).balanceOf(address(sys.vault));
        uint256 acc = sys.vault.accounted(tk);
        recognizedT = phys < acc ? phys : acc;

        address[] memory holders = handler.holderList();
        uint256 totalFree;
        for (uint256 i = 0; i < holders.length; i++) {
            address u = holders[i];
            uint256 bal = sys.vault.balanceOf(u, tk);
            uint256 reservedX18;
            uint256 owed;
            uint256 imrFloorX18;
            for (uint256 m = 0; m < 3; m++) {
                if (handler.marketTok(m) != t) continue;
                IClearingHouse.PositionView memory pos = sys.ch.getPosition(u, sys.ids[m]);
                reservedX18 += pos.margin;
                owed += sys.ch.liquidationPenaltyOwedUnits(u, sys.ids[m]);
                if (pos.size != 0) {
                    uint256 absSize = uint256(pos.size >= 0 ? pos.size : -pos.size);
                    uint256 curIdx = sys.adapters[m].getPrice();
                    uint256 pxRef = pos.entryPriceX18 < curIdx ? pos.entryPriceX18 : curIdx;
                    (uint256 imrBps,,,,,) = sys.ch.marketRiskParams(sys.ids[m]);
                    uint256 notional = Calculations.mulDiv(absSize, pxRef, 1e18);
                    imrFloorX18 += Calculations.mulDiv(notional, imrBps, 10_000);
                }
            }
            uint256 lockedMarginUnits = _unitsWorth(tk, reservedX18);
            uint256 lockedUnits = lockedMarginUnits + owed;
            if (bal > lockedUnits) {
                totalFree += bal - lockedUnits;
            }
            uint256 imrUnits = _unitsWorth(tk, imrFloorX18);
            if (imrUnits > lockedMarginUnits) {
                totalErosionSlack += imrUnits - lockedMarginUnits;
            }
        }
        totalClaims = totalFree + ps;
    }

    /// @notice Every holder's withdrawable free balance plus funding pots & surplus stays physically
    ///         backed by recognized vault custody (within fill dust and exact IMR-to-MMR erosion slack).
    function invariant_H1_allWithdrawableClaimsBacked() public view {
        for (uint256 t = 0; t < 2; t++) {
            (bool skip, uint256 T, uint256 totalClaims, uint256 erosionSlack) = _withdrawableCustodySnapshot(t);
            if (skip) continue;
            assertGe(
                T + handler.dustTolUnits(t) + erosionSlack,
                totalClaims,
                "H1-CUSTODY: recognized custody below withdrawable free claims + P + S"
            );
        }
    }

    /// @dev Helper for the deterministic failing-control test: executes a 37% fractional hand-over on m0
    ///      (using the system's real holders traders[4] & traders[5]) after moving m0's index up to match
    ///      the peak mark for `capSize`, then evaluates `_withdrawableCustodySnapshot(0)`.
    function _runFractionalHandoverOnM0(uint128 capSize, uint128 grossMult)
        internal
        returns (uint256 T, uint256 totalClaims, uint256 erosionSlack)
    {
        bytes32 mId = sys.ids[0];
        vAMM v = sys.vamms[0];
        address A = sys.traders[4];
        address B = sys.traders[5];

        // Fund A & B so even the 6x cap failing control has enough margin to open at the peak
        sys.tok[0].mint(A, 500_000e6);
        sys.tok[0].mint(B, 500_000e6);
        vm.startPrank(A);
        sys.tok[0].approve(address(sys.vault), 500_000e6);
        sys.ch.deposit(address(sys.tok[0]), 500_000e6);
        vm.stopPrank();
        vm.startPrank(B);
        sys.tok[0].approve(address(sys.vault), 500_000e6);
        sys.ch.deposit(address(sys.tok[0]), 500_000e6);
        vm.stopPrank();

        vm.prank(sys.admin);
        sys.ch.setOpenInterestCaps(mId, capSize * grossMult, capSize);

        // Move index up to match the post-open peak mark (m0 reserves: X0 = 2000e18, Y0 = 4_000_000e18).
        (uint256 x0, uint256 y0) = v.getReserves();
        uint256 xPeak = x0 - uint256(capSize);
        uint256 yPeak = (x0 * y0 + xPeak - 1) / xPeak;
        uint256 pPeak = Calculations.mulDiv(yPeak, 1e18, xPeak);

        vm.warp(vm.getBlockTimestamp() + 2);
        bytes32 nonce = keccak256(abi.encode("m1-ctrl", capSize));
        vm.startPrank(sys.admin);
        sys.cu.commitPrice(sys.assets[0], keccak256(abi.encodePacked(pPeak, nonce)), vm.getBlockTimestamp());
        vm.warp(vm.getBlockTimestamp() + 2);
        sys.cu.updatePrices(sys.assets[0], pPeak, nonce);
        vm.stopPrank();

        // A opens full capSize long (mark reaches pPeak).
        vm.prank(A);
        sys.ch.openPosition(mId, true, capSize, type(uint256).max, vm.getBlockTimestamp());

        // Hand over 37% in 20 small slices at the peak of the curve.
        uint256 bTarget = (uint256(capSize) * 37) / 100;
        uint256 slices = 20;
        uint128 slice = uint128(bTarget / slices);
        for (uint256 i = 0; i < slices; i++) {
            vm.prank(A);
            sys.ch.closePosition(mId, slice, 0, vm.getBlockTimestamp());
            vm.prank(B);
            sys.ch.openPosition(mId, true, slice, type(uint256).max, vm.getBlockTimestamp());
        }

        // A closes remaining ~63% down the curve and withdraws realized profit from its balance.
        int256 rem = sys.ch.getPosition(A, mId).size;
        vm.prank(A);
        sys.ch.closePosition(mId, uint128(uint256(rem)), 0, vm.getBlockTimestamp());

        bool skip;
        (skip, T, totalClaims, erosionSlack) = _withdrawableCustodySnapshot(0);
        assertFalse(skip, "M1-CTRL: snapshot unexpectedly skipped");
    }

    /// @notice Deterministic failing-control proof for `invariant_H1_allWithdrawableClaimsBacked`:
    ///         proves `erosionSlack == 0` identically, and that the exact same predicate FAILS under both
    ///         the superseded linear cap (`X0 * (IMR - PEN) / (10_000 + PEN)`) and a 6x cap, while
    ///         PASSING under the Round 8 exact sqrt cap.
    function test_H1_FailingControl_OversizedCapBreaksWithdrawableCustody() public {
        uint256 snap = vm.snapshotState();
        (uint256 x0,) = sys.vamms[0].getReserves();
        uint128 linearCap = uint128((x0 * (1000 - 200)) / (10_000 + 200));
        uint128 sqrtCap = SafeOiCaps.safeMaxNetOI(IVAMM(address(sys.vamms[0])), 1000, 200);
        assertEq(sqrtCap, 25_166195025705419122, "M1-CTRL: exact cross-book net cap on m0 (X0=2000e18)");

        // 1. Superseded linear cap (~156.86 base on X0=2000e18) -> FAILS withdrawable custody invariant!
        (uint256 tLin, uint256 cLin, uint256 sLin) = _runFractionalHandoverOnM0(linearCap, 4);
        assertEq(sLin, 0, "M1-CTRL linear: zero erosion slack expected");
        assertGt(cLin, tLin + handler.dustTolUnits(0), "M1-CTRL linear: MUST break withdrawable custody invariant");

        // 2. 6x cap (~151.00 base on X0=2000e18) -> FAILS massively!
        vm.revertToState(snap);
        (uint256 t6x, uint256 c6x, uint256 s6x) = _runFractionalHandoverOnM0(sqrtCap * 6, 4);
        assertEq(s6x, 0, "M1-CTRL 6x: zero erosion slack expected");
        assertGt(c6x, t6x + handler.dustTolUnits(0), "M1-CTRL 6x: MUST break withdrawable custody invariant");

        // 3. Round 9 exact cross-book cap (~25.17 base, 2x gross on X0=2000e18) -> PASSES with zero erosion slack!
        vm.revertToState(snap);
        (uint256 tSqrt, uint256 cSqrt, uint256 sSqrt) = _runFractionalHandoverOnM0(sqrtCap, 2);
        assertEq(sSqrt, 0, "M1-CTRL sqrt: zero erosion slack expected");
        assertGe(tSqrt + handler.dustTolUnits(0), cSqrt, "M1-CTRL sqrt: MUST preserve withdrawable custody");

        vm.revertToState(snap);
    }

    function _afterTerminal() internal override {
        for (uint256 m = 0; m < 3; m++) {
            assertEq(sys.ch.totalLongOI(sys.ids[m]), 0, "H1-TERM: remaining long OI");
            assertEq(sys.ch.totalShortOI(sys.ids[m]), 0, "H1-TERM: remaining short OI");
        }
        assertEq(handler.nTerminalShortened(), 0, "H1-TERM: shortened terminal withdrawal");
        for (uint256 t = 0; t < 2; t++) {
            address tk = handler.tokenAt(t);
            (uint256 fi, uint256 fs, uint256 soc, uint256 unc, uint256 uf) = sys.ch.shortfallStats(tk);
            assertEq(fi + fs + soc + unc + uf, 0, "H1-TERM: unexpected shortfall");
            uint256 phys = MockERC20(tk).balanceOf(address(sys.vault));
            uint256 acc = sys.vault.accounted(tk);
            uint256 T = phys < acc ? phys : acc;
            uint256 L = sys.vault.totalBalances(tk);
            uint256 ps;
            for (uint256 m = 0; m < 3; m++) {
                if (handler.marketTok(m) != t) continue;
                ps += sys.ch.fundingPot(sys.ids[m]) + sys.ch.fundingSurplus(sys.ids[m]);
            }
            assertGe(T + handler.dustTolUnits(t), L + ps, "H1-TERM: terminal custody below L + P + S");
        }
        if (handler.nTerminalTopUps() > 0) {
            console.log("CAPPED terminal underbacked cure top-ups:", handler.nTerminalTopUps());
        }
    }
}
