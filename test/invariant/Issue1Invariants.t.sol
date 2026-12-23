// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {CollateralVault} from "../../src/CollateralVault.sol";
import {MarketRegistry} from "../../src/MarketRegistry.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../../src/ClearingHouseLogic.sol";
import {vAMM} from "../../src/vAMM.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {CuOracle} from "../../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../../src/Oracle/CuOracleAdapter.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Sys} from "./InvariantTypes.sol";
import {InvariantHandler} from "./InvariantHandler.sol";
import {Issue1Deploy} from "./Issue1Deploy.sol";

/// @notice Invariant properties over the Issue1Deploy system (see Issue1Deploy for the deployment).
abstract contract Issue1InvariantBase is Issue1Deploy {
    InvariantHandler internal handler;

    uint256 internal constant VAC_EVERY = 32; // vacuity check every this many runs

    function _key() internal pure virtual returns (string memory);

    function setUp() public {
        _deploy();
        handler = new InvariantHandler(sys);
        targetContract(address(handler));
        bytes4[] memory s = new bytes4[](30);
        s[0] = InvariantHandler.deposit.selector;
        s[1] = InvariantHandler.withdraw.selector;
        s[2] = InvariantHandler.open.selector;
        s[3] = InvariantHandler.open.selector;
        s[4] = InvariantHandler.open.selector;
        s[5] = InvariantHandler.close.selector;
        s[6] = InvariantHandler.flip.selector;
        s[7] = InvariantHandler.addMargin.selector;
        s[8] = InvariantHandler.removeMargin.selector;
        s[9] = InvariantHandler.depositMargin.selector;
        s[10] = InvariantHandler.settleFunding.selector;
        s[11] = InvariantHandler.settleFunding.selector;
        s[12] = InvariantHandler.liquidate.selector;
        s[13] = InvariantHandler.liquidateAll.selector;
        s[14] = InvariantHandler.indexStep.selector;
        s[15] = InvariantHandler.indexGap.selector;
        s[16] = InvariantHandler.quotePrice.selector;
        s[17] = InvariantHandler.warp.selector;
        s[18] = InvariantHandler.warp.selector;
        s[19] = InvariantHandler.restoreMark.selector;
        s[20] = InvariantHandler.sweepFees.selector;
        s[21] = InvariantHandler.sweepSurplus.selector;
        s[22] = InvariantHandler.donate.selector;
        s[23] = InvariantHandler.pause.selector;
        s[24] = InvariantHandler.collude.selector;
        s[25] = InvariantHandler.liquidate.selector;
        s[26] = InvariantHandler.indexGap.selector;
        s[27] = InvariantHandler.indexStep.selector;
        s[28] = InvariantHandler.liquidateAll.selector;
        s[29] = InvariantHandler.burnDust.selector;
        targetSelector(StdInvariant.FuzzSelector({addr: address(handler), selectors: s}));
    }

    // =====================================================================================
    //                                      INVARIANTS
    // =====================================================================================

    /// Every per-call property checked in the handler (SOLV-2..5, INS-1..3, LIQ-1..4, FUND-1, FUND-4,
    /// FUND-5, VAULT-1, ECON-1, view mirror, no panics).
    function invariant_A_noPropertyFailures() public view {
        if (handler.failCount() != 0) {
            string[] memory f = handler.failureList();
            for (uint256 i = 0; i < f.length; i++) console.log(f[i]);
        }
        assertEq(handler.failCount(), 0, handler.firstFailure());
    }

    /// SOLV-1: E(q) = T - L - P - S - U + X >= 0 within fill rounding.
    function invariant_SOLV1_ledger() public view {
        for (uint256 t = 0; t < 2; t++) {
            assertGe(handler.E36(t), -handler.ledgerTolerance(), "SOLV-1: solvency ledger negative");
        }
    }

    /// ECON-1 support: each curve's quote reserve moved by exactly the quote the ghost saw traded.
    function invariant_ECON1_curveMatchesTrades() public view {
        for (uint256 m = 0; m < 3; m++) {
            assertEq(handler.curveDrift(m), 0, "ECON-1: curve quote reserve != ghost net quote");
        }
    }

    /// VAULT-2: sum(balanceOf) <= totalBalances, and the gap is rounding that grows with operations.
    function invariant_VAULT2_liabilityTracker() public view {
        address[] memory h = handler.holderList();
        CollateralVault v = sys.vault;
        for (uint256 t = 0; t < 2; t++) {
            address tk = handler.tokenAt(t);
            uint256 sum;
            for (uint256 i = 0; i < h.length; i++) sum += v.balanceOf(h[i], tk);
            uint256 total = v.totalBalances(tk);
            assertLe(sum, total, "VAULT-2: balances exceed totalBalances");
            assertLe(total - sum, 4 * handler.gOps() + 16, "VAULT-2: totalBalances drift beyond rounding");
        }
    }

    /// FUND-2: what the pot owes (claims + pending net credits - pot-side debts) is backed by the pot
    /// plus what the waterfall wrote off (pot cuts, unfunded funding), within rounding per operation.
    function invariant_FUND2_potCoversClaims() public view {
        for (uint256 m = 0; m < 3; m++) {
            (int256 owed, int256 backing) = handler.fundingBook(m);
            uint256 t = handler.marketTok(m);
            uint256 unitScale = t == 0 ? 1e12 : 1;
            int256 tol = int256((handler.gOps() + 1) * 4 * unitScale + handler.gOps() * 1e6);
            assertLe(owed, backing + tol, "FUND-2: funding owed by the pot exceeds its backing");
        }
    }

    /// INS-3: every fund holds at least what it tracks.
    function invariant_INS3_fundBacked() public view {
        for (uint256 t = 0; t < 2; t++) {
            InsuranceFund f = InsuranceFund(handler.fundAt(t));
            uint256 tracked;
            unchecked {
                tracked = f.totalReceived() - f.totalPaid();
            }
            assertGe(
                MockERC20(handler.tokenAt(t)).balanceOf(address(f)),
                tracked,
                "INS-3: fund tracks more than it holds"
            );
        }
    }

    /// NOGAP-1 (NOGAP mode only): with every index step within the exact short-side zero-shortfall bound
    /// `floor(penalty * 10_000 / (10_000 + MMR - penalty))` and the keeper liquidating every liquidatable
    /// position after each action with the mark restored inside the band, no shortfall is ever recognized:
    /// the fund is never drawn and nothing is socialized.
    function invariant_NOGAP1_fundNeverDrawn() public view {
        if (!_noGap()) return;
        for (uint256 t = 0; t < 2; t++) {
            (uint256 fi, uint256 fs, uint256 soc, uint256 unc, uint256 uf) = sys.ch.shortfallStats(handler.tokenAt(t));
            assertEq(fi + fs + soc + unc + uf, 0, "NOGAP-1: shortfall recognized without an index gap");
        }
    }

    /// WIPEOUT-1: wipeoutHole never exceeds shortfallStats.uncovered (absorb == haircut always).
    function invariant_WIPEOUT1_holeBoundedByUncovered() public view {
        for (uint256 t = 0; t < 2; t++) {
            address tk = handler.tokenAt(t);
            (,,, uint256 uncovered,) = sys.ch.shortfallStats(tk);
            assertLe(sys.ch.wipeoutHole(tk), uncovered, "WIPEOUT-1: wipeoutHole > uncovered");
        }
    }

    /// FEE-1: while a token has not been socialized, router pending ledgers never exceed vault balance.
    function invariant_FEE1_routerLedgersBackedAtRay() public view {
        for (uint256 t = 0; t < 2; t++) {
            address tk = handler.tokenAt(t);
            if (sys.vault.lossIndex(tk) != 1e27 || sys.vault.lossEpoch(tk) != 0) continue;
            address r = address(sys.routers[t]);
            uint256 booked = sys.ch.pendingTradeFees(r, tk) + sys.ch.pendingLiqPenalties(r, tk);
            assertLe(booked, sys.vault.balanceOf(r, tk), "FEE-1: pending fee ledgers exceed router vault balance");
        }
    }

    /// REOPEN-1: when a token is open with no open interest (U == 0), recognized custody covers all claims (L + P + S) within fill dust.
    function invariant_REOPEN1_custodyCoversLiability() public view {
        for (uint256 t = 0; t < 2; t++) {
            address tk = handler.tokenAt(t);
            if (sys.vault.wipedOut(tk) || sys.vault.getConfig(tk).depositPaused || sys.ch.hasOpenInterest(tk)) continue;
            uint256 phys = MockERC20(tk).balanceOf(address(sys.vault));
            uint256 acc = sys.vault.accounted(tk);
            uint256 T = phys < acc ? phys : acc;
            uint256 L = sys.vault.totalBalances(tk);
            uint256 ps;
            for (uint256 m = 0; m < 3; m++) {
                if (handler.marketTok(m) != t) continue;
                bytes32 id = handler.marketId(m);
                ps += sys.ch.fundingPot(id) + sys.ch.fundingSurplus(id);
            }
            assertGe(T + handler.dustTolUnits(t), L + ps, "REOPEN-1: closed-book open vault custody below L + P + S");
        }
    }

    /// CUSTODY-1 (CL-02): vault accounted custody never exceeds physical token balance.
    function invariant_CUSTODY1_accountedLePhysical() public view {
        for (uint256 t = 0; t < 2; t++) {
            address tk = handler.tokenAt(t);
            assertLe(
                sys.vault.accounted(tk),
                MockERC20(tk).balanceOf(address(sys.vault)),
                "CUSTODY-1: accounted exceeds physical balance"
            );
        }
    }

    /// FEE-2 (CL-38 / L-17): FeeRouter gross pools are backed by token balance and cover owed buckets.
    function invariant_FEE2_routerOwedBacked() public view {
        for (uint256 t = 0; t < 2; t++) {
            address tk = handler.tokenAt(t);
            FeeRouter r = sys.routers[t];
            assertGe(
                MockERC20(tk).balanceOf(address(r)),
                r.tradePool() + r.liqPool(),
                "FEE-2: FeeRouter gross pool exceeds token balance"
            );
            assertGe(r.tradePool(), r.tradeFundOwed(), "FEE-2: tradePool < tradeFundOwed");
            assertGe(r.liqPool(), r.liqFundOwed(), "FEE-2: liqPool < liqFundOwed");
        }
    }

    /// SOLV-6 (terminal) and the vacuity guards.
    function afterInvariant() external {
        handler.terminal(uint256(keccak256(abi.encode(handler.gOps(), handler.gFills(), block.timestamp))));
        if (handler.failCount() != 0) {
            string[] memory f = handler.failureList();
            for (uint256 i = 0; i < f.length; i++) console.log(f[i]);
        }
        assertEq(handler.failCount(), 0, handler.firstFailure());
        _afterTerminal();
        _vacuity();
    }

    /// @dev Optional post-terminal hook for derived invariant suites.
    function _afterTerminal() internal virtual {}

    // =====================================================================================
    //                                     VACUITY GUARD
    // =====================================================================================

    function _acc(string memory name, uint256 add) internal returns (uint256 total) {
        string memory k = string.concat("INV_ISSUE1_", _key(), "_", name);
        total = vm.envOr(k, uint256(0)) + add;
        vm.setEnv(k, vm.toString(total));
    }

    function _vacuity() internal {
        // Only full-length runs are counted. The shrinker replays shorter candidate sequences through
        // afterInvariant in the same process; counting them would trip the floors below (a 1-call
        // candidate has no liquidation) every VAC_EVERY candidates, and the shrinker would keep a
        // candidate that does not reproduce the original failure. (A handler call that reverts is
        // not counted, hence the 90% bound.)
        uint256 entries;
        for (uint256 i = 0; i < 21; i++) entries += handler.calls(i);
        entries += handler.calls(24);
        if (entries * 10 < vm.envOr("FOUNDRY_INVARIANT_DEPTH", uint256(500)) * 9) return;
        uint256 runs = _acc("runs", 1);
        uint256 rShort = _acc("runsShortfall", handler.nShortfall() > 0 ? 1 : 0);
        uint256 rSoc = _acc("runsSocialized", handler.nSocialized() > 0 ? 1 : 0);
        uint256 rFund = _acc("runsFundDraw", handler.nFundDraw() > 0 ? 1 : 0);
        uint256 rPotPay = _acc("runsPotPay", handler.nPotPay() > 0 ? 1 : 0);
        uint256 rClaim = _acc("runsClaim", handler.nClaimCreated() > 0 ? 1 : 0);
        uint256 rClaimPaid = _acc("runsClaimPaid", handler.nClaimPaid() > 0 ? 1 : 0);
        uint256 rPotCut = _acc("runsPotCut", handler.nPotCut() > 0 ? 1 : 0);
        uint256 rLiq = _acc("runsLiq", handler.nLiq() > 0 ? 1 : 0);
        uint256 rToPot = _acc("runsToPot", handler.nToPot() > 0 ? 1 : 0);
        uint256 rUnc = _acc("runsUncovered", handler.nUncovered() > 0 ? 1 : 0);
        uint256 rWipe = _acc("runsWipeout", handler.nWipeout() > 0 ? 1 : 0);
        uint256 shortfalls = _acc("shortfalls", handler.nShortfall());
        uint256 socs = _acc("socializations", handler.nSocialized());
        uint256 potPays = _acc("potPays", handler.nPotPay());
        uint256 liqs = _acc("liquidations", handler.nLiq());
        console.log(
            string.concat(
                "[",
                _key(),
                "] runs=",
                vm.toString(runs),
                " runsWith{shortfall=",
                vm.toString(rShort),
                " socialized=",
                vm.toString(rSoc),
                " fundDraw=",
                vm.toString(rFund),
                " potCut=",
                vm.toString(rPotCut),
                " toPot=",
                vm.toString(rToPot),
                " uncovered=",
                vm.toString(rUnc),
                " wipeout=",
                vm.toString(rWipe),
                " strandedClaim=",
                vm.toString(_acc("runsStrandedClaim", handler.nStrandedClaim() > 0 ? 1 : 0)),
                " dustShortWithdraw=",
                vm.toString(_acc("runsDust", handler.nDustShort() > 0 ? 1 : 0)),
                "}"
            )
        );
        console.log(
            string.concat(
                "[",
                _key(),
                "] runsWith{liq=",
                vm.toString(rLiq),
                " potPay=",
                vm.toString(rPotPay),
                " claim=",
                vm.toString(rClaim),
                " claimPaid=",
                vm.toString(rClaimPaid),
                "} totals{shortfalls=",
                vm.toString(shortfalls),
                " socializations=",
                vm.toString(socs),
                " potPays=",
                vm.toString(potPays),
                " liquidations=",
                vm.toString(liqs),
                "}"
            )
        );
        _log1dbb6cc();
        _logCounters();
        // Report mode: fail on purpose at the last run so forge prints the accumulated statistics.
        _accReverts();
        // (>=: forge prints the logs of its replay of the failing run, which counts as a later run)
        if (vm.envOr("INV_REPORT", false) && runs >= vm.envOr("FOUNDRY_INVARIANT_RUNS", uint256(0))) {
            _logReverts();
            _logTotals();
            revert("INV_REPORT: statistics printed above (not a property failure)");
        }
        if (runs % VAC_EVERY != 0) return;
        // every run must liquidate and move funding through the pots in a meaningful share of runs
        // NOGAP: positions reach maintenance only through bounded steps along a trend; 64x100 campaigns
        // reached 23% of runs with a liquidation, so its floor is 15% (40% in the gap modes).
        uint256 minLiq = _noGap() ? 15 : 40;
        assertGe(rLiq * 100, runs * minLiq, "VACUITY: liquidations below the mode's floor of runs");
        assertGe(rPotPay * 100, runs * 25, "VACUITY: pot payments in under 25% of runs");
        assertGe(rClaim * 100, runs * 10, "VACUITY: funding claims in under 10% of runs");
        if (!_noGap()) {
            assertGe(rShort * 100, runs * 25, "VACUITY: shortfalls in under 25% of runs");
            // FUNDED: the fund absorbs most shortfalls; 64x100 campaigns reached 9.4% of runs with a
            // socialization, so its floor is 5%. EMPTY: every shortfall beyond the surplus socializes.
            uint256 minSoc = _funded() ? 5 : 10;
            assertGe(rSoc * 100, runs * minSoc, "VACUITY: socializations below the mode's floor of runs");
            if (_funded()) assertGe(rFund * 100, runs * 20, "VACUITY: fund draws in under 20% of runs");
        }
    }

    /// @dev Accumulates the run's revert selector counts across runs (list kept in an env var).
    function _accReverts() internal {
        (bytes4[] memory sel, uint256[] memory cnt) = handler.revertSelectors();
        string memory listKey = string.concat("INV_ISSUE1_", _key(), "_revlist");
        string memory list = vm.envOr(listKey, string(""));
        for (uint256 i = 0; i < sel.length; i++) {
            string memory h = vm.toString(abi.encodePacked(sel[i]));
            string memory k = string.concat("INV_ISSUE1_", _key(), "_rev_", h);
            if (vm.envOr(k, uint256(0)) == 0) list = bytes(list).length == 0 ? h : string.concat(list, ",", h);
            _acc(string.concat("rev_", h), cnt[i]);
        }
        if (bytes(list).length != 0) vm.setEnv(listKey, list);
    }

    function _logTotals() internal {
        string memory line = string.concat("[", _key(), "] TOTAL calls/ok:");
        for (uint256 i = 0; i < 25; i++) {
            line = string.concat(
                line,
                " ",
                handler.actionLabel(i),
                "=",
                vm.toString(_acc(string.concat("calls_", vm.toString(i)), 0)),
                "/",
                vm.toString(_acc(string.concat("oks_", vm.toString(i)), 0))
            );
        }
        console.log(line);
        string memory list = vm.envOr(string.concat("INV_ISSUE1_", _key(), "_revlist"), string(""));
        string memory rl = string.concat("[", _key(), "] TOTAL revert selectors:");
        if (bytes(list).length != 0) {
            string[] memory parts = vm.split(list, ",");
            for (uint256 i = 0; i < parts.length; i++) {
                rl = string.concat(rl, " ", parts[i], "x", vm.toString(_acc(string.concat("rev_", parts[i]), 0)));
            }
        }
        console.log(rl);
    }

    function _logReverts() internal view {
        (bytes4[] memory sel, uint256[] memory cnt) = handler.revertSelectors();
        string memory line = string.concat("[", _key(), "] last-run revert selectors:");
        for (uint256 i = 0; i < sel.length; i++) {
            line = string.concat(line, " ", vm.toString(abi.encodePacked(sel[i])), "x", vm.toString(cnt[i]));
        }
        console.log(line);
    }

    function _log1dbb6cc() internal {
        console.log(
            string.concat(
                "[",
                _key(),
                "] runsWith{epochCarry=",
                vm.toString(_acc("runsEpochCarry", handler.nEpochCarry() > 0 ? 1 : 0)),
                " wipeExcess=",
                vm.toString(_acc("runsWipeExcess", handler.nWipeExcess() > 0 ? 1 : 0)),
                " depositPausedRevert=",
                vm.toString(_acc("runsDepositPaused", handler.nDepositPausedRevert() > 0 ? 1 : 0)),
                " depositReopen=",
                vm.toString(_acc("runsDepositReopen", handler.nDepositReopen() > 0 ? 1 : 0))
            )
        );
        console.log(
            string.concat(
                "[",
                _key(),
                "] runsWith{underbackedCure=",
                vm.toString(_acc("runsUnderbackedCure", handler.nUnderbackedCure() > 0 ? 1 : 0)),
                " underbackedByDepeg=",
                vm.toString(_acc("runsUnderbackedDepeg", handler.nUnderbackedDepeg() > 0 ? 1 : 0)),
                "}"
            )
        );
    }

    function _logCounters() internal {
        string memory line = string.concat("[", _key(), "] calls/ok:");
        for (uint256 i = 0; i < 25; i++) {
            uint256 c = handler.calls(i);
            uint256 o = handler.oks(i);
            _acc(string.concat("calls_", vm.toString(i)), c);
            _acc(string.concat("oks_", vm.toString(i)), o);
            line = string.concat(line, " ", handler.actionLabel(i), "=", vm.toString(c), "/", vm.toString(o));
        }
        console.log(line);
    }
}

/// @notice Full action set, insurance funds funded (10k each, 50% of fees and penalties, surplus sweeps,
///         donations), index gaps up to 40% by the owner and publisher steps up to 3%.
contract Issue1InvariantFundedTest is Issue1InvariantBase {
    function _funded() internal pure override returns (bool) {
        return true;
    }

    function _noGap() internal pure override returns (bool) {
        return false;
    }

    function _key() internal pure override returns (string memory) {
        return "FUNDED";
    }
}

/// @notice Full action set with empty insurance funds (no donation, no fee split, no surplus sweep):
///         every shortfall goes to surplus, socialization or uncovered.
contract Issue1InvariantEmptyFundTest is Issue1InvariantBase {
    function _funded() internal pure override returns (bool) {
        return false;
    }

    function _noGap() internal pure override returns (bool) {
        return false;
    }

    function _key() internal pure override returns (string memory) {
        return "EMPTY";
    }
}

/// @notice NOGAP-1: index moves only by steps within the exact L-4 short-side zero-shortfall bound
///         (publisher or owner), warps at most one hour, no pauses, and the keeper liquidates every
///         liquidatable position after each action with the mark restored inside the band first.
contract Issue1InvariantNoGapTest is Issue1InvariantBase {
    function _funded() internal pure override returns (bool) {
        return true;
    }

    function _noGap() internal pure override returns (bool) {
        return true;
    }

    function _key() internal pure override returns (string memory) {
        return "NOGAP";
    }
}
