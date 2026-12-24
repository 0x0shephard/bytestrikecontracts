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
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Sys} from "./InvariantTypes.sol";
import {InvariantHandler} from "./InvariantHandler.sol";
import {Issue1Deploy} from "./Issue1Deploy.sol";

/// @notice Invariant properties over the Issue1Deploy system (see Issue1Deploy for the deployment).
abstract contract Issue1InvariantBase is Issue1Deploy {
    InvariantHandler internal handler;

    uint256 internal constant VAC_EVERY = 32; // vacuity check every this many runs
    uint256 internal constant Z_X100 = 309; // one-sided 0.1% normal quantile, times 100
    // Share of runs with each event, in bps: the lowest share two 64x100 campaigns (seeds 11 and 23)
    // of each mode reached at e48c162 with the handler's NOGAP trend steps, rounded down to 5%. The
    // counts are of 65 runs (INV_REPORT counts the replay of the reported run).
    uint256 internal constant P_LIQ_NOGAP = 6500; // 43 and 46
    uint256 internal constant P_LIQ_GAP = 7500; // FUNDED 49, 52; EMPTY 54, 51
    uint256 internal constant P_POT_PAY = 9000; // 60 to 65 in every mode
    uint256 internal constant P_CLAIM = 9000; // 59 to 65
    uint256 internal constant P_SHORTFALL_FUNDED = 4500; // 31, 32
    uint256 internal constant P_SHORTFALL_EMPTY = 4000; // 28, 26
    uint256 internal constant P_SOC_FUNDED = 2500; // 19, 17
    uint256 internal constant P_SOC_EMPTY = 4000; // 27, 26
    uint256 internal constant P_FUND_DRAW = 4500; // 31, 32

    function _key() internal pure virtual returns (string memory);

    function setUp() public {
        _deploy();
        handler = new InvariantHandler(sys);
        targetContract(address(handler));
        bytes4[] memory s = new bytes4[](29);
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
        targetSelector(StdInvariant.FuzzSelector({addr: address(handler), selectors: s}));
    }

    // =====================================================================================
    //                                      INVARIANTS
    // =====================================================================================

    /// Every per-call property checked in the handler (SOLV-2..5, INS-1..3, LIQ-1..4, FUND-1, FUND-4,
    /// FUND-5, VAULT-1, ECON-1, view mirror, no panics). Also the vacuity guard's only writer
    /// (_vacuityAtRunEnd).
    function invariant_A_noPropertyFailures() public {
        if (handler.failCount() != 0) {
            string[] memory f = handler.failureList();
            for (uint256 i = 0; i < f.length; i++) console.log(f[i]);
        }
        assertEq(handler.failCount(), 0, handler.firstFailure());
        _vacuityAtRunEnd();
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
            assertGe(
                MockERC20(handler.tokenAt(t)).balanceOf(address(f)),
                f.totalReceived() - f.totalPaid(),
                "INS-3: fund tracks more than it holds"
            );
        }
    }

    /// NOGAP-1 (NOGAP mode only): with every index step at most the penalty rate and the keeper
    /// liquidating every liquidatable position after each action with the mark restored inside the
    /// band, no shortfall is ever recognized: the fund is never drawn and nothing is socialized.
    function invariant_NOGAP1_fundNeverDrawn() public view {
        if (!_noGap()) return;
        for (uint256 t = 0; t < 2; t++) {
            (uint256 fi, uint256 fs, uint256 soc, uint256 unc, uint256 uf) = sys.ch.shortfallStats(handler.tokenAt(t));
            assertEq(fi + fs + soc + unc + uf, 0, "NOGAP-1: shortfall recognized without an index gap");
        }
    }

    /// SOLV-6 (terminal).
    function afterInvariant() external {
        handler.terminal(_terminalSeed());
        if (handler.failCount() != 0) {
            string[] memory f = handler.failureList();
            for (uint256 i = 0; i < f.length; i++) console.log(f[i]);
        }
        assertEq(handler.failCount(), 0, handler.firstFailure());
    }

    function _terminalSeed() internal view returns (uint256) {
        return uint256(keccak256(abi.encode(handler.gOps(), handler.gFills(), block.timestamp)));
    }

    // =====================================================================================
    //                                     VACUITY GUARD
    // =====================================================================================

    function _acc(string memory name, uint256 add) internal returns (uint256 total) {
        string memory k = string.concat("INV_ISSUE1_", _key(), "_", name);
        total = vm.envOr(k, uint256(0)) + add;
        vm.setEnv(k, vm.toString(total));
    }

    /// @dev The counters live in environment variables, the only state that outlasts a run. Forge runs
    ///      each invariant_* function as its own campaign, in parallel, and afterInvariant ends the runs
    ///      of every one of them: when it kept the counters, seven campaigns did unlocked read-add-write
    ///      updates of the same variables, so updates were lost and the floors were checked at run
    ///      counts that skipped or repeated. Only invariant_A_noPropertyFailures counts now, once per
    ///      run, after the run's last call (the handler has counted `depth` calls), so one campaign
    ///      writes the variables of its contract, sequentially. That last check replays the terminal
    ///      sweep afterInvariant will run, on a snapshot it reverts, so the runs are counted with what
    ///      the sweep liquidates and settles, as they were in afterInvariant.
    ///      Only full-length runs are counted. The shrinker replays shorter candidate sequences in the
    ///      same process; counting them would trip the floors below (a 1-call candidate has no
    ///      liquidation) every VAC_EVERY candidates, and the shrinker would keep a candidate that does
    ///      not reproduce the original failure. A handler call that reverts is not counted by the
    ///      handler, so a run with one is skipped; the handler catches every protocol revert.
    function _vacuityAtRunEnd() internal {
        uint256 entries;
        for (uint256 i = 0; i < 21; i++) entries += handler.calls(i);
        if (entries != vm.envOr("FOUNDRY_INVARIANT_DEPTH", uint256(500))) return;
        uint256 snap = vm.snapshotState();
        handler.terminal(_terminalSeed());
        _vacuity();
        vm.revertToStateAndDelete(snap);
    }

    /// @dev One-sided binomial floor: fails when `hits` of `n` runs is below the lower 0.1% tail of a
    ///      binomial at the measured rate `pBps` (normal approximation, z = 3.09), so each check fails
    ///      by chance about 0.1% of the time at that rate, at any run count, and the floor tightens
    ///      towards the rate as runs accumulate. The 0.1% tail keeps the chance of a false failure low
    ///      across the many checks of a default 256-run campaign (seven per mode every 32 runs). A fixed floor at a fraction of the rate instead fails
    ///      by chance at a rate that depends on the run count (15% of 32 runs at a 23% rate: about 10%).
    function _assertRate(uint256 hits, uint256 n, uint256 pBps, string memory what) internal pure {
        int256 lower = int256(n * pBps) - int256(Math.sqrt(n * pBps * (10_000 - pBps)) * Z_X100 / 100);
        if (int256(hits * 10_000) >= lower) return;
        revert(
            string.concat(
                "VACUITY: ",
                what,
                " in ",
                vm.toString(hits),
                " of ",
                vm.toString(n),
                " runs, below the 0.1% tail at the measured ",
                vm.toString(pBps / 100),
                "%"
            )
        );
    }

    function _vacuity() internal {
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
        // Each event must occur in a share of the runs consistent with the rate measured for the mode
        // (_assertRate, rates above).
        // NOGAP: positions reach maintenance only through bounded steps along a trend.
        _assertRate(rLiq, runs, _noGap() ? P_LIQ_NOGAP : P_LIQ_GAP, "liquidations");
        _assertRate(rPotPay, runs, P_POT_PAY, "pot payments");
        _assertRate(rClaim, runs, P_CLAIM, "funding claims");
        if (!_noGap()) {
            _assertRate(rShort, runs, _funded() ? P_SHORTFALL_FUNDED : P_SHORTFALL_EMPTY, "shortfalls");
            // FUNDED: the fund absorbs most shortfalls. EMPTY: every shortfall beyond the surplus
            // socializes.
            _assertRate(rSoc, runs, _funded() ? P_SOC_FUNDED : P_SOC_EMPTY, "socializations");
            if (_funded()) _assertRate(rFund, runs, P_FUND_DRAW, "fund draws");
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
        for (uint256 i = 0; i < 24; i++) {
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
        for (uint256 i = 0; i < 24; i++) {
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

/// @notice NOGAP-1: index moves only by steps no larger than the penalty rate (publisher or owner), warps
///         at most one hour, no pauses, and the keeper liquidates every liquidatable position after each
///         action with the mark restored inside the band first.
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
