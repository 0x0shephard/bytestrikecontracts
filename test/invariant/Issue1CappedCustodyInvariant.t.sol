// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console} from "forge-std/console.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {IVAMM} from "../../src/Interfaces/IVAMM.sol";
import {SafeOiCaps} from "../../script/SafeOiCaps.sol";
import {Issue1InvariantBase} from "./Issue1Invariants.t.sol";

/// @notice H-1 Capped Custody Invariant Suite (NOGAP + SafeOiCaps on all three markets).
/// @dev Complements the deterministic H-1 custody proof in `test/audit-fixes-minimal/R7_Fixes.t.sol`
///      by verifying across stateful fuzz campaigns that:
///      - SafeOiCaps (`maxNetOI = floor(X0 * (IMR - PEN) / (10_000 + PEN))`, `maxGrossOI = 4 * maxNetOI`)
///        holds on every non-reduction open (checked in InvariantHandler._trade);
///      - Zero shortfall occurs (`NOGAP-1`, under L-4 short-side bounded steps);
///      - Passive depositor principal stays physically covered (`T + dustTol >= balanceOf(depositor)`);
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
            assertEq(maxGross, maxNet * 4, "CAPPED: maxGrossOI must be 4x maxNetOI");
        }
        vm.stopPrank();
    }

    /// @notice Sanity check complementing deterministic H-1 custody PoCs: passive depositor principal
    ///         remains physically backed by recognized vault custody (within fill dust).
    function invariant_H1_passiveDepositorBacked() public view {
        for (uint256 t = 0; t < 2; t++) {
            address tk = handler.tokenAt(t);
            (,,, uint256 uncovered,) = sys.ch.shortfallStats(tk);
            if (sys.vault.wipedOut(tk) || uncovered != 0) continue;
            uint256 phys = MockERC20(tk).balanceOf(address(sys.vault));
            uint256 acc = sys.vault.accounted(tk);
            uint256 T = phys < acc ? phys : acc;
            assertGe(
                T + handler.dustTolUnits(t),
                sys.vault.balanceOf(sys.depositor, tk),
                "H1-CUSTODY: recognized custody below passive depositor balance"
            );
        }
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
