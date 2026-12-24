// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {CollateralVault} from "../../src/CollateralVault.sol";
import {MarketRegistry} from "../../src/MarketRegistry.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {vAMM} from "../../src/vAMM.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {CuOracle} from "../../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../../src/Oracle/CuOracleAdapter.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {Calculations} from "../../src/Libraries/Calculations.sol";
import {Sys} from "./InvariantTypes.sol";

/// @notice Stateful fuzzing handler for the issue-1 redesign (shortfall waterfall, funding pots,
///         vault share index). It drives only public entry points, from a fixed actor set, and keeps
///         its own ghost ledger built from token Transfer events and protocol events, independent
///         of the contracts' aggregates. Per-call properties are checked in `_post` and recorded as
///         failures (a revert inside a handler would be swallowed with fail_on_revert = false); the
///         invariant contract asserts there are none.
contract InvariantHandler is Test {
    // ---------------------------------------------------------------- wiring
    ClearingHouse internal ch;
    CollateralVault internal vault;
    MarketRegistry internal reg;
    MockOracle internal qOracle;
    CuOracle internal cu;
    address internal admin;
    address internal publisher;
    address internal keeper;
    address internal arb;
    address internal depositor;
    MockERC20[2] internal tok;
    bytes32[3] internal ids;
    vAMM[3] internal vamms;
    CuOracleAdapter[3] internal adapters;
    bytes32[3] internal assets;
    uint8[3] internal mTok;
    InsuranceFund[2] internal funds;
    FeeRouter[2] internal routers;
    address[6] internal traders;
    bool public funded;
    bool public noGap;
    bool public capped;
    uint256 public nTerminalShortened;
    uint256 public nTerminalTopUps;

    address[] internal actors; // traders 0-5, depositor 6, keeper 7, arb 8
    address[] internal holders; // actors + routers + clearing house (every possible vault balance holder)
    uint256[2] internal unit;
    uint256[3] internal y0;
    uint256[3] internal initIndex;
    string[2] internal sym;

    // ---------------------------------------------------------------- parameters
    uint256 internal constant MMR = 500;
    uint256 internal constant PEN = 200;
    uint256 internal constant D = MMR - PEN; // liquidation fill bound
    uint256 internal constant BAND = 300; // effective liquidation price band: min(500, mmr - penalty)
    int256 internal constant FILL_TOL36 = 1e25; // ledger tolerance per fill (1e7 value-wei)

    // ---------------------------------------------------------------- call kinds
    uint8 internal constant K_TRADE = 1;
    uint8 internal constant K_LIQ = 2;
    uint8 internal constant K_DEP = 3;
    uint8 internal constant K_WD = 4;
    uint8 internal constant K_SETTLE = 5;
    uint8 internal constant K_MARGIN = 6;
    uint8 internal constant K_OTHER = 7; // oracle, time, pause, sweeps, donations

    // ---------------------------------------------------------------- action ids (counters)
    uint256 internal constant NA = 25;
    string[NA] internal actionName = [
        "deposit",
        "withdraw",
        "open",
        "close",
        "flip",
        "addMargin",
        "removeMargin",
        "depositMargin",
        "settleFunding",
        "liquidate",
        "liquidateAll",
        "indexStep",
        "indexGap",
        "quotePrice",
        "warp",
        "restoreMark",
        "sweepFees",
        "sweepSurplus",
        "donate",
        "pause",
        "collude",
        "keeperLiq",
        "arbTrade",
        "terminalWithdraw",
        "burnDust"
    ];
    uint256[NA] public calls;
    uint256[NA] public oks;

    // ---------------------------------------------------------------- ghosts
    int256[3] public gY; // net quote paid into each curve (TradeExecuted)
    uint256 public gFills;
    uint256 public gOps; // protocol calls observed
    uint256[2] public gT0;
    uint256[2] public gDepIn;
    uint256[2] public gFundIn;
    uint256[2] public gHoleIn;
    uint256[2] public gWdOut;
    uint256[2] public gProtoOut;
    mapping(address => uint256[2]) public gDeposited;
    mapping(address => uint256[2]) public gWithdrawn;
    int256[3] public gPot;
    uint256[3] public gCut; // pot write-downs by the waterfall
    uint256[3] public gUnfunded; // toPot shortfall nothing covered
    uint256[3] public gPotFill; // toPot shortfall covered into the pot
    uint256[2] public gSocialized;
    uint256[2] public gFromInsurance;
    uint256[2] public gUncovered;

    // run statistics (vacuity guards)
    uint256 public nShortfall;
    uint256 public nFundDraw;
    uint256 public nSurplusDraw;
    uint256 public nSocialized;
    uint256 public nPotCut;
    uint256 public nUncovered;
    uint256 public nToPot;
    uint256 public nPotIn;
    uint256 public nPotPay;
    uint256 public nClaimCreated;
    uint256 public nClaimPaid;
    uint256 public nWipeout;
    uint256 public nLiq;
    uint256 public nLiqTerminal;
    uint256 public nIndexStep;
    uint256 public nIndexGap;
    uint256 public maxShortfallUnits;
    uint256 public nDustShort;
    uint256[2] public dustShortUnits;
    uint256[2] public maxTerminalShortUnits;
    uint256 public nWipeExcess; // wipe-outs that removed more than the ask (booked as surplus)
    uint256 public nEpochCarry; // new vault epochs that carried balances over (index below MIN_INDEX)
    uint256 public nDepositPausedRevert; // deposits refused after a wipe-out paused the token
    uint256 public nDepositReopen; // admin reopened deposits once the token's book was closed
    uint256 public nUnderbackedCure;
    uint256 public nUnderbackedDepeg; // of which the quote token was below par (depeg-driven underbacking) // terminal: a stuck underbacked position closed after a top-up deposit
    uint256 public nStrandedClaim;
    uint256 public nBurnDust;
    uint256 public nProfitHaircut;
    uint256 public nHoleCovered;
    uint256 internal constant RAY_ = 1e27;
    bool[3] internal trendUp;
    bytes internal lastCloseErr;

    // failures
    uint256 public failCount;
    string public firstFailure;
    string[] internal failures;

    // revert histogram
    mapping(bytes4 => uint256) public revCount;
    bytes4[] internal revSeen;

    uint256 internal nonceCtr;
    bool internal inTerminal;
    /// @dev Diagnosis switch (env INV_STRICT_LEDGER=true): no per-fill tolerance in SOLV-2.
    bool internal strictLedger;

    // ---------------------------------------------------------------- snapshot
    struct Snap {
        uint256[2] T;
        uint256[2] L;
        uint256[2] idx;
        uint256[2] epoch;
        int256[2] E;
        uint256[2] stat;
        uint256[2] hole;
        uint256[2] fPaid;
        uint256[2] fRecv;
        uint256 badDebt;
        uint256[3] index;
        int128[2] rawHole;
        uint256[2] preDeficit;
        uint256[12][2] bal;
        uint256[12][2] sh;
        uint256[9][3] claim;
    }

    Snap internal s0;

    struct Ctx {
        uint256 fills;
        uint256[2] fi;
        uint256[2] fundToVault;
        uint256[2] fundIn;
        uint256[2] holeCover;
        uint256[2] haircut;
        uint256[2] wipeExcess;
        bool anySC;
        bool[2] needZero;
        uint256 potPaidToTarget;
        bool targetRealizedProfit;
        // last LossSocialized seen (for the pro-rata replay)
        bool lsSeen;
        uint256 lsAmount;
        uint256 lsLeft;
        address lsToken;
        // HaircutCreditUsed emitted in Step 2.5 before current ShortfallCovered
        uint256 lastCreditUsed;
        bool[2] sawToPotCredit;
    }

    constructor(Sys memory s) {
        ch = s.ch;
        vault = s.vault;
        reg = s.reg;
        qOracle = s.qOracle;
        cu = s.cu;
        admin = s.admin;
        publisher = s.publisher;
        keeper = s.keeper;
        arb = s.arb;
        depositor = s.depositor;
        tok = s.tok;
        ids = s.ids;
        vamms = s.vamms;
        adapters = s.adapters;
        assets = s.assets;
        mTok = s.mTok;
        funds = s.funds;
        routers = s.routers;
        traders = s.traders;
        funded = s.funded;
        noGap = s.noGap;
        capped = s.capped;
        strictLedger = vm.envOr("INV_STRICT_LEDGER", false);
        sym[0] = "USDC";
        sym[1] = "QT2";
        for (uint256 i = 0; i < 6; i++) actors.push(traders[i]);
        actors.push(depositor);
        actors.push(keeper);
        actors.push(arb);
        for (uint256 i = 0; i < actors.length; i++) holders.push(actors[i]);
        holders.push(address(routers[0]));
        holders.push(address(routers[1]));
        holders.push(address(ch));
        for (uint256 t = 0; t < 2; t++) {
            unit[t] = 10 ** tok[t].decimals();
            gT0[t] = tok[t].balanceOf(address(vault));
            // setUp deposits are attributed to the actors
            for (uint256 i = 0; i < actors.length; i++) {
                gDeposited[actors[i]][t] = vault.balanceOf(actors[i], address(tok[t]));
            }
        }
        for (uint256 m = 0; m < 3; m++) {
            (, y0[m]) = vamms[m].getReserves();
            initIndex[m] = adapters[m].getPrice();
        }
    }

    // =====================================================================================
    //                                       ACTIONS
    // =====================================================================================

    function deposit(uint256 aSeed, uint256 tSeed, uint256 amtSeed) external {
        _count(0);
        address a = aSeed % 7 == 6 ? depositor : traders[aSeed % 6];
        uint256 t = tSeed % 2;
        uint256 amount = _bound(amtSeed, unit[t], 100_000 * unit[t]);
        tok[t].mint(a, amount);
        if (inTerminal) nTerminalTopUps++;
        vm.prank(a);
        tok[t].approve(address(vault), amount);
        _reopenDepositsIfClosed(t);
        _pre();
        vm.prank(a);
        try ch.deposit(address(tok[t]), amount) {
            _ok(0);
        } catch (bytes memory err) {
            _rev(0, err);
            // change 3: a wipe-out pauses the token's deposits; that revert is expected, any other is not
            bool paused = vault.getConfig(address(tok[t])).depositPaused;
            if (keccak256(err) == keccak256(abi.encodeWithSignature("Error(string)", "CV: deposits paused")) && paused) {
                nDepositPausedRevert++;
            } else {
                _fail(string.concat("LIVENESS: deposit reverted ", _hex(err)));
            }
        }
        _post(K_DEP, a, address(0));
        _afterAction();
    }

    /// @dev Shared wipe-out reopen helper: covers any remaining wipeout hole when open interest exists,
    ///      covers any recognized custody deficit (via coverWipeoutHole so custody is accounted), and
    ///      unpauses deposits.
    function _reopenWipedVault(uint256 t) internal {
        address tk = address(tok[t]);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(tk);
        if (!cfg.depositPaused) return;
        uint256 hole = ch.wipeoutHole(tk);
        bool anyOI = ch.hasOpenInterest(tk);
        (uint256 P, uint256 S) = _potsSurplus(t);
        uint256 claims = vault.totalBalances(tk) + P + S;
        uint256 T = tok[t].balanceOf(address(vault));
        uint256 acc = vault.accounted(tk);
        uint256 held = T < acc ? T : acc;
        uint256 deficit = claims > held ? claims - held : 0;
        if (!anyOI && deficit > hole + dustTolUnits(t)) {
            _fail(string.concat("REOPEN-1: custody deficit exceeds dust tol on reopen, gap ", vm.toString(deficit)));
            return;
        }
        uint256 needed = anyOI ? deficit + hole : deficit;
        if (needed != 0) {
            tok[t].mint(admin, needed);
            vm.prank(admin);
            tok[t].approve(address(ch), needed);
            _pre();
            vm.prank(admin);
            ch.coverWipeoutHole(tk, needed);
            _post(K_OTHER, address(0), address(0));
        }
        uint256 claimsBefore = vault.totalBalances(tk) + P + S;
        _pre();
        vm.prank(admin);
        vault.setPause(tk, false, cfg.withdrawPaused);
        // Adjust E baseline for zero-OI excess booked into fundingSurplus[ids[0]] on reopen.
        (uint256 P2, uint256 S2) = _potsSurplus(t);
        uint256 claimsAfter = vault.totalBalances(tk) + P2 + S2;
        if (claimsAfter > claimsBefore) {
            s0.E[t] -= int256(claimsAfter - claimsBefore) * int256(1e36 / unit[t]);
        }
        _post(K_OTHER, address(0), address(0));
        nDepositReopen++;
    }

    /// @dev The admin reopens a token's deposits (paused by a wipe-out) once no position is open on
    ///      any of its markets, as the vault's documentation prescribes.
    function _reopenDepositsIfClosed(uint256 t) internal {
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(tok[t]));
        if (!cfg.depositPaused) return;
        for (uint256 m = 0; m < 3; m++) {
            if (mTok[m] != t) continue;
            for (uint256 i = 0; i < actors.length; i++) {
                if (_absSize(actors[i], m) != 0) return;
            }
        }
        _reopenWipedVault(t);
    }

    function burnDust(uint256 aSeed, uint256 tSeed) external {
        _count(24);
        address a = actors[aSeed % actors.length];
        uint256 t = tSeed % 2;
        address tk = address(tok[t]);
        if (vault.balanceOf(a, tk) != 0 || vault.sharesOf(a, tk) == 0) return;
        _pre();
        vm.prank(a);
        try vault.burnDust(a, tk) {
            _ok(24);
            nBurnDust++;
            if (vault.sharesOf(a, tk) != 0 || vault.balanceOf(a, tk) != 0) {
                _fail("VAULT-3: burnDust left nonzero shares or balance");
            }
        } catch (bytes memory err) {
            _rev(24, err);
        }
        _post(K_OTHER, a, address(0));
        _afterAction();
    }

    function withdraw(uint256 aSeed, uint256 tSeed, uint256 amtSeed, bool all) external {
        _count(1);
        uint256 r = aSeed % 8;
        address a = r == 6 ? depositor : (r == 7 ? keeper : traders[r]);
        uint256 t = tSeed % 2;
        uint256 bal = vault.balanceOf(a, address(tok[t]));
        if (bal == 0) return;
        uint256 amount = all ? bal : _bound(amtSeed, 1, bal);
        _pre();
        vm.prank(a);
        try ch.withdraw(address(tok[t]), amount) {
            _ok(1);
        } catch (bytes memory err) {
            _rev(1, err);
        }
        _post(K_WD, a, address(0));
        _afterAction();
    }

    function open(uint256 aSeed, uint256 mSeed, bool isLong, uint256 levSeed, uint256 resSeed) external {
        _count(2);
        address a = traders[aSeed % 6];
        uint256 m = mSeed % 3;
        uint256 size = _sizeFor(a, m, levSeed, resSeed);
        if (size == 0) return;
        if (capped) {
            (uint128 maxGross, uint128 maxNet) = ch.openInterestCaps(ids[m]);
            if (maxNet != 0) {
                uint256 lOI = ch.totalLongOI(ids[m]);
                uint256 sOI = ch.totalShortOI(ids[m]);
                int256 curPos = ch.getPosition(a, ids[m]).size;
                uint256 opp = isLong
                    ? (curPos < 0 ? uint256(-curPos) : 0)
                    : (curPos > 0 ? uint256(curPos) : 0);
                uint256 netRoom = isLong
                    ? (sOI + uint256(maxNet) > lOI ? sOI + uint256(maxNet) - lOI : 0)
                    : (lOI + uint256(maxNet) > sOI ? lOI + uint256(maxNet) - sOI : 0);
                uint256 room = netRoom;
                if (maxGross != 0) {
                    uint256 mark = vamms[m].getMarkPrice();
                    uint256 idx = adapters[m].getPrice();
                    bool toward = isLong ? mark < idx : mark > idx;
                    uint256 normalSide = uint256(maxGross) / 2 > uint256(maxNet) ? uint256(maxGross) / 2 : uint256(maxNet);
                    uint256 maxSide = toward ? (uint256(maxGross) + uint256(maxNet)) / 2 : normalSide;
                    uint256 sideRoom = opp
                        + (isLong ? (maxSide > lOI ? maxSide - lOI : 0) : (maxSide > sOI ? maxSide - sOI : 0));
                    uint256 grossNormalRoom =
                        uint256(maxGross) + 2 * opp > lOI + sOI ? uint256(maxGross) + 2 * opp - lOI - sOI : 0;
                    if (toward) {
                        // Also prevent crossing index when trading into the above-normal reserve
                        (uint256 rx, uint256 ry) = vamms[m].getReserves();
                        uint256 xT = isLong
                            ? Calculations.sqrtRatio(rx, ry * 1e18, idx, true) + Calculations.mulDivRoundingUp(1e18, 1, idx) + 2
                            : _sqrt(rx * ry / idx * 1e18);
                        uint256 toIdx = isLong ? (rx > xT ? rx - xT : 0) : (xT > rx ? xT - rx : 0);
                        uint256 normalRoom = opp
                            + (isLong ? (normalSide > lOI ? normalSide - lOI : 0) : (normalSide > sOI ? normalSide - sOI : 0));
                        if (grossNormalRoom < normalRoom) normalRoom = grossNormalRoom;
                        uint256 capWithIdx = toIdx > normalRoom ? toIdx : normalRoom;
                        if (capWithIdx < sideRoom) sideRoom = capWithIdx;
                    } else if (grossNormalRoom < sideRoom) {
                        sideRoom = grossNormalRoom;
                    }
                    if (sideRoom < room) room = sideRoom;
                }
                if (room < opp) room = opp;
                if (room == 0) {
                    _afterAction();
                    return;
                }
                if (size > room) size = room;
            }
        }
        if (_trade(a, m, isLong, size)) _ok(2);
        _afterAction();
    }

    function close(uint256 aSeed, uint256 mSeed, uint256 fracSeed) external {
        _count(3);
        address a = traders[aSeed % 6];
        uint256 m = mSeed % 3;
        uint256 abs = _absSize(a, m);
        if (abs == 0) return;
        uint256 frac = fracSeed % 3 == 0 ? 10_000 : _bound(fracSeed, 1, 10_000);
        uint256 size = abs * frac / 10_000;
        if (size == 0) size = abs;
        _pre();
        vm.prank(a);
        try ch.closePosition(ids[m], uint128(size), 0, block.timestamp) {
            _ok(3);
        } catch (bytes memory err) {
            _rev(3, err);
        }
        _post(K_TRADE, a, address(0));
        _afterAction();
    }

    function flip(uint256 aSeed, uint256 mSeed, uint256 extraSeed) external {
        _count(4);
        address a = traders[aSeed % 6];
        uint256 m = mSeed % 3;
        int256 s = ch.getPosition(a, ids[m]).size;
        if (s == 0) return;
        uint256 abs = uint256(s > 0 ? s : -s);
        uint256 size = abs + abs * _bound(extraSeed, 1, 20_000) / 10_000;
        if (_trade(a, m, s < 0, size)) _ok(4);
        _afterAction();
    }

    function addMargin(uint256 aSeed, uint256 mSeed, uint256 amtSeed) external {
        _count(5);
        address a = traders[aSeed % 6];
        uint256 m = mSeed % 3;
        if (_absSize(a, m) == 0) return;
        uint256 free = _freeValue(a, mTok[m]);
        if (free == 0) return;
        uint256 amount = _bound(amtSeed, 1, free);
        _pre();
        vm.prank(a);
        try ch.addMargin(ids[m], amount) {
            _ok(5);
        } catch (bytes memory err) {
            _rev(5, err);
        }
        _post(K_MARGIN, a, address(0));
        _afterAction();
    }

    function removeMargin(uint256 aSeed, uint256 mSeed, uint256 amtSeed) external {
        _count(6);
        address a = traders[aSeed % 6];
        uint256 m = mSeed % 3;
        uint256 margin = ch.getPosition(a, ids[m]).margin;
        if (margin == 0) return;
        uint256 amount = _bound(amtSeed, 1, margin);
        _pre();
        vm.prank(a);
        try ch.removeMargin(ids[m], amount) {
            _ok(6);
        } catch (bytes memory err) {
            _rev(6, err);
        }
        _post(K_MARGIN, a, address(0));
        _afterAction();
    }

    function depositMargin(uint256 aSeed, uint256 mSeed, uint256 amtSeed) external {
        _count(7);
        address a = traders[aSeed % 6];
        uint256 m = mSeed % 3;
        if (_absSize(a, m) == 0) return;
        uint256 t = mTok[m];
        uint256 amount = _bound(amtSeed, unit[t], 20_000 * unit[t]);
        tok[t].mint(a, amount);
        if (inTerminal) nTerminalTopUps++;
        vm.prank(a);
        tok[t].approve(address(vault), amount);
        _pre();
        vm.prank(a);
        try ch.depositMargin(ids[m], amount) {
            _ok(7);
        } catch (bytes memory err) {
            _rev(7, err);
        }
        _post(K_DEP, a, address(0));
        _afterAction();
    }

    /// @dev Any actor settles any actor. Also checks that isLiquidatable read before the settlement
    ///      (which replays it, F6) agrees with the state after it (FUND-4/FUND-5 and the view mirror).
    function settleFunding(uint256 cSeed, uint256 aSeed, uint256 mSeed) external {
        _count(8);
        address caller = actors[cSeed % actors.length];
        address a = actors[aSeed % actors.length];
        uint256 m = mSeed % 3;
        _settle(caller, a, m, true);
        _afterAction();
    }

    function liquidate(uint256 aSeed, uint256 mSeed, uint256 fracSeed, bool restoreFirst) external {
        _count(9);
        address a = aSeed % 7 == 6 ? arb : traders[aSeed % 6];
        uint256 m = mSeed % 3;
        if (!_isLiq(a, m)) return;
        if (restoreFirst) {
            _restore(m);
            vm.roll(vm.getBlockNumber() + 1);
        }
        if (!_isLiq(a, m)) return;
        uint256 abs = _absSize(a, m);
        bool full = fracSeed % 2 == 0;
        uint256 size = full ? abs : abs * _bound(fracSeed, 100, 10_000) / 10_000;
        if (size == 0) size = abs;
        if (_liqOnce(a, m, size, restoreFirst && full)) _ok(9);
        _afterAction();
    }

    /// @dev Keeper pass: every liquidatable position, mark restored before each call.
    function liquidateAll() external {
        _count(10);
        _keeperPass();
        _ok(10);
        _afterAction();
    }

    /// @dev Publisher-bounded index step (CuOracle maxPriceMoveBps; NOGAP mode: <= min(short-side bound, maxPriceMoveBps)).
    function indexStep(uint256 mSeed, uint256 bpsSeed, bool up) external {
        _count(11);
        uint256 m = mSeed % 3;
        uint256 cuMax = cu.maxPriceMoveBps();
        uint256 shortBound = (PEN * 10_000) / (10_000 + MMR - PEN);
        uint256 maxBps = noGap ? (cuMax < shortBound ? cuMax : shortBound) : cuMax;
        uint256 bps = _bound(bpsSeed, 1, maxBps);
        if (_moveIndex(m, bps, up, false)) {
            _ok(11);
            nIndexStep++;
        }
        _afterAction();
    }

    /// @dev Owner reveal: an index gap of up to 40% (NOGAP mode: <= exact L-4 short-side bound).
    function indexGap(uint256 mSeed, uint256 bpsSeed, bool up) external {
        _count(12);
        uint256 m = mSeed % 3;
        uint256 shortBound = (PEN * 10_000) / (10_000 + MMR - PEN);
        uint256 maxBps = noGap ? shortBound : 4000;
        uint256 bps = _bound(bpsSeed, 1, maxBps);
        if (_moveIndex(m, bps, up, true)) {
            _ok(12);
            nIndexGap++;
        }
        _afterAction();
    }

    function quotePrice(uint256 tSeed, uint256 pSeed) external {
        _count(13);
        uint256 t = tSeed % 2;
        uint256 p = _bound(pSeed, 0.8e18, 1.2e18);
        _pre();
        qOracle.setSymbolPrice(sym[t], p);
        _post(K_OTHER, address(0), address(0));
        _ok(13);
        _afterAction();
    }

    function warp(uint256 sSeed) external {
        _count(14);
        uint256 s = _bound(sSeed, 60, noGap ? 3600 : 7200);
        _pre();
        vm.warp(vm.getBlockTimestamp() + s);
        vm.roll(vm.getBlockNumber() + 1);
        _post(K_OTHER, address(0), address(0));
        _ok(14);
        _afterAction();
    }

    function restoreMark(uint256 mSeed) external {
        _count(15);
        if (_restore(mSeed % 3)) _ok(15);
        _afterAction();
    }

    function sweepFees(uint256 rSeed, uint256 cSeed) external {
        _count(16);
        uint256 r = rSeed % 2;
        address caller = actors[cSeed % actors.length];
        _pre();
        vm.prank(caller);
        try ch.sweepFees(address(routers[r]), address(tok[r])) {
            _ok(16);
        } catch (bytes memory err) {
            _rev(16, err);
        }
        _post(K_OTHER, address(0), address(0));
        _afterAction();
    }

    function sweepSurplus(uint256 mSeed, uint256 cSeed) external {
        _count(17);
        if (!funded) return; // empty-fund mode: the fund never receives anything
        uint256 m = mSeed % 3;
        if (ch.fundingSurplus(ids[m]) == 0) return;
        address caller = actors[cSeed % actors.length];
        _pre();
        vm.prank(caller);
        try ch.sweepFundingSurplus(ids[m]) {
            _ok(17);
        } catch (bytes memory err) {
            _rev(17, err);
            _sweepReverted(m, err);
        }
        _post(K_OTHER, address(0), address(0));
        _afterAction();
    }

    function donate(uint256 fSeed, uint256 amtSeed) external {
        _count(18);
        if (!funded) return;
        uint256 f = fSeed % 2;
        uint256 amount = _bound(amtSeed, unit[f], 5_000 * unit[f]);
        tok[f].mint(admin, amount);
        vm.prank(admin);
        tok[f].approve(address(funds[f]), amount);
        _pre();
        vm.prank(admin);
        try funds[f].donate(amount) {
            _ok(18);
        } catch (bytes memory err) {
            _rev(18, err);
        }
        _post(K_OTHER, address(0), address(0));
        _afterAction();
    }

    function pause(uint256 mSeed, bool paused) external {
        _count(19);
        if (noGap) return;
        uint256 m = mSeed % 3;
        _pre();
        vm.prank(admin);
        try reg.pauseMarket(ids[m], paused) {
            _ok(19);
        } catch (bytes memory err) {
            _rev(19, err);
        }
        _post(K_OTHER, address(0), address(0));
        _afterAction();
    }

    /// @dev The colluding pair: trader 4 pushes the mark, trader 5 takes the other side at the pushed
    ///      price, then trader 4 unwinds (or holds, leaving the mark pushed).
    function collude(uint256 mSeed, bool pushUp, uint256 bpsSeed, bool hold) external {
        _count(20);
        uint256 m = mSeed % 3;
        (uint256 x,) = vamms[m].getReserves();
        uint256 size = x * _bound(bpsSeed, 20, 600) / 10_000;
        bool ok4 = _trade(traders[4], m, pushUp, size);
        bool ok5 = _trade(traders[5], m, !pushUp, size);
        if (!hold && ok4) {
            uint256 abs = _absSize(traders[4], m);
            if (abs != 0) {
                _pre();
                vm.prank(traders[4]);
                try ch.closePosition(ids[m], uint128(abs), 0, block.timestamp) {} catch (bytes memory err) {
                    _rev(20, err);
                }
                _post(K_TRADE, traders[4], address(0));
            }
        }
        if (ok4 || ok5) _ok(20);
        _afterAction();
    }

    // =====================================================================================
    //                                  TERMINAL (SOLV-6)
    // =====================================================================================

    /// @notice Unwinds everything (restore marks, liquidate every liquidatable position, close every
    ///         other one, the arbitrageur last), settles all funding, sweeps, then every actor
    ///         withdraws its whole balance in a seed-dependent order. Every withdrawal must succeed.
    function terminal(uint256 seed) external {
        inTerminal = true;
        for (uint256 m = 0; m < 3; m++) {
            if (reg.isPaused(ids[m])) {
                _pre();
                vm.prank(admin);
                reg.pauseMarket(ids[m], false);
                _post(K_OTHER, address(0), address(0));
            }
        }
        // traders: liquidate or close, mark restored between steps
        for (uint256 round = 0; round < 8; round++) {
            bool any;
            for (uint256 m = 0; m < 3; m++) {
                for (uint256 i = 0; i < 6; i++) {
                    if (_absSize(traders[i], m) == 0) continue;
                    any = true;
                    if (_isLiq(traders[i], m)) {
                        _liqFull(traders[i], m);
                    }
                }
            }
            vm.roll(vm.getBlockNumber() + 1);
            for (uint256 m = 0; m < 3; m++) {
                for (uint256 i = 0; i < 6; i++) {
                    if (_absSize(traders[i], m) == 0 || _isLiq(traders[i], m)) continue;
                    _closeChunked(traders[i], m, true);
                }
            }
            if (!any) break;
        }
        // positions left only because their account is underbacked (finding, see _cureUnderbacked)
        for (uint256 m = 0; m < 3; m++) {
            for (uint256 i = 0; i < 6; i++) {
                if (_absSize(traders[i], m) != 0 && !_isLiq(traders[i], m)) _cureUnderbacked(traders[i], m);
            }
        }
        // one more unwind round: a cure on one market also backs the account's other positions
        vm.roll(vm.getBlockNumber() + 1);
        for (uint256 m = 0; m < 3; m++) {
            for (uint256 i = 0; i < 6; i++) {
                if (_absSize(traders[i], m) == 0) continue;
                if (_isLiq(traders[i], m)) _liqFull(traders[i], m);
                else _closeChunked(traders[i], m, true);
            }
        }
        for (uint256 m = 0; m < 3; m++) {
            for (uint256 i = 0; i < 6; i++) {
                uint256 abs = _absSize(traders[i], m);
                if (abs != 0) {
                    _fail(
                        string.concat(
                            "SOLV-6: unwind stuck, trader ", vm.toString(i), " market ", vm.toString(m), _stuckInfo(traders[i], m)
                        )
                    );
                }
            }
        }
        // the arbitrageur closes last, without restoring. It is the only mark restorer, so a position
        // of its own that became liquidatable is cured with a margin top-up first (addMargin is allowed
        // on a liquidatable position), as no one else would restore the mark for its liquidation.
        for (uint256 m = 0; m < 3; m++) {
            if (_absSize(arb, m) != 0 && _isLiq(arb, m)) _arbTopUp(m);
        }
        for (uint256 m = 0; m < 3; m++) {
            if (_isLiq(arb, m)) _liqFull(arb, m);
            vm.roll(vm.getBlockNumber() + 1);
            _closeChunked(arb, m, false);
            if (_absSize(arb, m) != 0) {
                _fail(string.concat("SOLV-6: arb unwind stuck, market ", vm.toString(m), _stuckInfo(arb, m)));
            }
        }
        // settle every account in every market twice (claims paid from pots)
        for (uint256 k = 0; k < 2; k++) {
            for (uint256 m = 0; m < 3; m++) {
                for (uint256 i = 0; i < actors.length; i++) {
                    _settle(actors[i], actors[i], m, false);
                }
            }
        }
        // sweeps
        for (uint256 r = 0; r < 2; r++) {
            _pre();
            try ch.sweepFees(address(routers[r]), address(tok[r])) {} catch (bytes memory err) {
                _dropLogs();
                _fail(string.concat("SOLV-6: sweepFees reverted ", _hex(err)));
            }
            _post(K_OTHER, address(0), address(0));
        }
        if (funded) {
            for (uint256 m = 0; m < 3; m++) {
                if (ch.fundingSurplus(ids[m]) == 0) continue;
                _pre();
                try ch.sweepFundingSurplus(ids[m]) {} catch (bytes memory err) {
                    _sweepReverted(m, err);
                }
                _post(K_OTHER, address(0), address(0));
            }
        }
        // every actor withdraws its whole balance in a fuzzed order
        uint256 n = actors.length * 2;
        uint256[] memory order = new uint256[](n);
        for (uint256 i = 0; i < n; i++) order[i] = i;
        for (uint256 i = n - 1; i > 0; i--) {
            uint256 j = uint256(keccak256(abi.encode(seed, i))) % (i + 1);
            (order[i], order[j]) = (order[j], order[i]);
        }
        for (uint256 k = 0; k < n; k++) {
            address a = actors[order[k] / 2];
            uint256 t = order[k] % 2;
            uint256 bal = vault.balanceOf(a, address(tok[t]));
            if (bal == 0) continue;
            _count(23);
            _pre();
            uint256 T0 = tok[t].balanceOf(address(vault));
            if (bal > T0 && bal - T0 <= dustTolUnits(t)) {
                // Known dust shortfall (trader-favouring price rounding on an 18-decimal quote token,
                // see test/invariant/regressions): recorded, and the actor withdraws what is there.
                nDustShort++;
                nTerminalShortened++;
                dustShortUnits[t] += bal - T0;
                bal = T0;
                if (bal == 0) {
                    _post(K_WD, a, address(0));
                    continue;
                }
            }
            vm.prank(a);
            try ch.withdraw(address(tok[t]), bal) {
                _ok(23);
            } catch (bytes memory err) {
                _dropLogs();
                _fail(
                    string.concat(
                        "SOLV-6: final withdrawal failed, actor ",
                        vm.toString(order[k] / 2),
                        " token ",
                        vm.toString(t),
                        " bal ",
                        vm.toString(bal),
                        " err ",
                        _hex(err)
                    )
                );
            }
            _post(K_WD, a, address(0));
        }
        // nothing recorded as a pot, claim or surplus exceeds the vault's tokens
        for (uint256 t = 0; t < 2; t++) {
            uint256 T = tok[t].balanceOf(address(vault));
            (uint256 P, uint256 S) = _potsSurplus(t);
            uint256 L = vault.totalBalances(address(tok[t]));
            if (P + S + L > T) {
                // the same dust (trader-favouring rounding) can leave pots short of tokens
                if (P + S + L - T > maxTerminalShortUnits[t]) maxTerminalShortUnits[t] = P + S + L - T;
                if (P + S + L - T <= dustTolUnits(t)) nDustShort++;
            }
            if (P + S + L > T + dustTolUnits(t)) {
                _fail(
                    string.concat(
                        "SOLV-6: pots+surplus+balances exceed tokens after all withdrawals, token ",
                        vm.toString(t),
                        " T ",
                        vm.toString(T),
                        " P ",
                        vm.toString(P),
                        " S ",
                        vm.toString(S),
                        " L ",
                        vm.toString(L)
                    )
                );
            }
            // what stays booked to nobody after every withdrawal: rounding only
            if (L > 4 * gOps + 16 + dustShortUnits[t]) {
                _fail(string.concat("SOLV-6: totalBalances left after all withdrawals ", vm.toString(L)));
            }
            for (uint256 m = 0; m < 3; m++) {
                if (mTok[m] != t) continue;
                uint256 claimSum;
                for (uint256 i = 0; i < actors.length; i++) claimSum += ch.fundingClaims(actors[i], ids[m]) * unit[t] / 1e18;
                if (claimSum > T) nStrandedClaim++;
                // A claim beyond the vault's tokens is the accepted residual only when the pot it is
                // paid from was written down by the waterfall or a payer's debt went unfunded.
                if (claimSum > ch.fundingPot(ids[m]) + gCut[m] + gUnfunded[m] + gOps + 1) {
                    uint256 claimUnits = claimSum;
                    {
                        _fail(
                            string.concat(
                                "SOLV-6/FUND-2: unpaid claims exceed pot + waterfall cuts + unfunded debt, market ",
                                vm.toString(m),
                                " claimUnits ",
                                vm.toString(claimUnits),
                                " T ",
                                vm.toString(T),
                                " pot ",
                                vm.toString(ch.fundingPot(ids[m])),
                                " cut ",
                                vm.toString(gCut[m]),
                                " unfunded ",
                                vm.toString(gUnfunded[m]),
                                " potFill ",
                                vm.toString(gPotFill[m])
                            )
                        );
                    }
                }
            }
        }
    }

    function _arbTopUp(uint256 m) internal {
        IClearingHouse.PositionView memory p = ch.getPosition(arb, ids[m]);
        uint256 abs = _absSize(arb, m);
        uint256 index = adapters[m].getPrice();
        uint256 want = abs * index / 1e18 * 2 + abs * p.entryPriceX18 / 1e18;
        uint256 amount = want > p.margin ? want - p.margin : 0;
        uint256 free = _freeValue(arb, mTok[m]);
        if (amount > free) amount = free;
        if (amount == 0) return;
        _pre();
        vm.prank(arb);
        try ch.addMargin(ids[m], amount) {} catch (bytes memory err) {
            _rev(22, err);
        }
        _post(K_MARGIN, arb, address(0));
    }

    /// @dev State of a view/settlement mismatch: the view's margin ratio and liquidatable flag before
    ///      and after an explicit settleFunding (state restored afterwards).
    function _mirrorInfo(address a, uint256 m) internal returns (string memory info) {
        uint256 t = mTok[m];
        info = string.concat(
            " | m",
            vm.toString(m),
            " ratioBefore ",
            vm.toString(ch.getMarginRatio(a, ids[m])),
            " balBefore ",
            vm.toString(vault.balanceOf(a, address(tok[t]))),
            " quotePx ",
            vm.toString(qOracle.getPrice(t == 0 ? "USDC" : "QT2")),
            " index ",
            vm.toString(adapters[m].getPrice())
        );
        for (uint256 j = 0; j < 3; j++) {
            IClearingHouse.PositionView memory p = ch.getPosition(a, ids[j]);
            if (p.size == 0) continue;
            info = string.concat(
                info,
                " | m",
                vm.toString(j),
                " size ",
                vm.toString(p.size),
                " margin ",
                vm.toString(p.margin),
                " debt ",
                vm.toString(p.fundingDebt),
                " claim ",
                vm.toString(ch.fundingClaims(a, ids[j])),
                " pot ",
                vm.toString(ch.fundingPot(ids[j])),
                " liqView ",
                _isLiq(a, j) ? "y" : "n"
            );
        }
        uint256 snap = vm.snapshotState();
        try ch.settleFunding(ids[m], a) {
            info = string.concat(
                info,
                " | after settle: ratio ",
                vm.toString(ch.getMarginRatio(a, ids[m])),
                " bal ",
                vm.toString(vault.balanceOf(a, address(tok[t]))),
                " debt ",
                vm.toString(ch.getPosition(a, ids[m]).fundingDebt),
                " margin ",
                vm.toString(ch.getPosition(a, ids[m]).margin),
                " liqView ",
                _isLiq(a, m) ? "y" : "n"
            );
        } catch (bytes memory err) {
            info = string.concat(info, " | settle err ", _hex(err));
        }
        vm.revertToState(snap);
    }

    function _stuckInfo(address a, uint256 m) internal returns (string memory info) {
        uint256 t = mTok[m];
        info = string.concat(
            " bal ",
            vm.toString(vault.balanceOf(a, address(tok[t]))),
            " liq ",
            _isLiq(a, m) ? "y" : "n",
            " index ",
            vm.toString(adapters[m].getPrice()),
            " mark ",
            vm.toString(vamms[m].getMarkPrice()),
            " lastErr ",
            _hex(lastCloseErr)
        );
        for (uint256 j = 0; j < 3; j++) {
            IClearingHouse.PositionView memory p = ch.getPosition(a, ids[j]);
            if (p.size == 0) continue;
            info = string.concat(
                info,
                " | m",
                vm.toString(j),
                " size ",
                vm.toString(p.size),
                " entry ",
                vm.toString(p.entryPriceX18),
                " margin ",
                vm.toString(p.margin),
                " debt ",
                vm.toString(p.fundingDebt),
                " penOwed ",
                vm.toString(ch.liquidationPenaltyOwedUnits(a, ids[j])),
                " penCharged ",
                vm.toString(p.liquidationPenaltyCharged)
            );
        }
        // what a full close does now (state restored afterwards)
        uint256 snap = vm.snapshotState();
        uint256 full = _absSize(a, m);
        vm.prank(a);
        try ch.closePosition(ids[m], uint128(full), 0, block.timestamp) {
            info = string.concat(info, " | fullClose ok");
        } catch (bytes memory err) {
            info = string.concat(info, " | fullClose err ", _hex(err));
        }
        vm.revertToState(snap);
    }

    /// @dev FINDING (test/invariant/regressions/UnderbackedReductionBlocked.t.sol): an account whose
    ///      balance a socialization cut below its reserved margin cannot reduce a position on a fee
    ///      market (the fee check needs balance value >= reserved + fee), and a full close whose own
    ///      slippage realizes a loss reverts too; nor is the position liquidatable. Its owner's only cure
    ///      is a deposit: in the terminal unwind the owner tops its balance up to twice the reserved
    ///      margin (the admin reopening deposits a wipe-out paused) and closes. Applied only to an
    ///      underbacked account, so any other stuck position still fails SOLV-6.
    function _cureUnderbacked(address a, uint256 m) internal {
        uint256 t = mTok[m];
        address tk = address(tok[t]);
        uint256 reserved;
        for (uint256 j = 0; j < 3; j++) {
            if (mTok[j] == t) reserved += ch.getPosition(a, ids[j]).margin;
        }
        // valued as the margin checks value it: the oracle price, capped at par, less the haircut (a
        // quote-token depeg underbacks an account just as a socialization does)
        uint256 bal = vault.balanceOf(a, tk);
        uint256 owed;
        for (uint256 j = 0; j < 3; j++) {
            if (mTok[j] == t) owed += ch.liquidationPenaltyOwedUnits(a, ids[j]);
        }
        uint256 unowed = bal > owed ? bal - owed : 0;
        uint256 value;
        if (unowed != 0) {
            value = vault.getTokenValueX18(tk, unowed);
            uint256 par = unowed * 1e18 / unit[t] * (10_000 - vault.getConfig(tk).haircutBps) / 10_000;
            if (value > par) value = par;
        }
        if (value >= reserved) return;
        if (qOracle.getPrice(t == 0 ? "USDC" : "QT2") < 1e18) nUnderbackedDepeg++;
        _reopenWipedVault(t);
        uint256 deficit = owed > bal ? owed - bal : 0;
        uint256 amount = deficit + (reserved * 2 * unit[t] + 1e18 - 1) / 1e18 + 10 * unit[t];
        tok[t].mint(a, amount);
        if (inTerminal) nTerminalTopUps++;
        vm.prank(a);
        tok[t].approve(address(vault), amount);
        _pre();
        vm.prank(a);
        try ch.deposit(tk, amount) {} catch (bytes memory err) {
            _dropLogs();
            _fail(string.concat("LIVENESS: cure deposit reverted ", _hex(err)));
        }
        _post(K_DEP, a, address(0));
        _closeChunked(a, m, true);
        if (_absSize(a, m) == 0) nUnderbackedCure++;
    }

    // =====================================================================================
    //                                   INTERNAL ACTIONS
    // =====================================================================================

    function _trade(address a, uint256 m, bool isLong, uint256 size) internal returns (bool ok) {
        if (size == 0 || size > type(uint128).max) return false;
        int256 sizeBefore = capped ? ch.getPosition(a, ids[m]).size : int256(0);
        uint256 longBefore = capped ? ch.totalLongOI(ids[m]) : 0;
        uint256 shortBefore = capped ? ch.totalShortOI(ids[m]) : 0;
        _pre();
        vm.prank(a);
        try ch.openPosition(ids[m], isLong, uint128(size), 0, block.timestamp) {
            ok = true;
        } catch (bytes memory err) {
            _rev(a == arb ? 22 : 2, err);
        }
        _post(K_TRADE, a, address(0));
        if (ok && capped) {
            int256 sizeAfter = ch.getPosition(a, ids[m]).size;
            bool pureReduction = (sizeBefore > 0 && sizeAfter >= 0 && sizeAfter <= sizeBefore)
                || (sizeBefore < 0 && sizeAfter <= 0 && sizeAfter >= sizeBefore);
            if (!pureReduction) {
                (uint128 maxGross, uint128 maxNet) = ch.openInterestCaps(ids[m]);
                uint256 longAfter = ch.totalLongOI(ids[m]);
                uint256 shortAfter = ch.totalShortOI(ids[m]);
                uint256 netBefore = longBefore > shortBefore ? longBefore - shortBefore : shortBefore - longBefore;
                uint256 netAfter = longAfter > shortAfter ? longAfter - shortAfter : shortAfter - longAfter;
                bool sideChanged = (longAfter > shortAfter) != (longBefore > shortBefore);
                if (maxNet != 0 && netAfter > maxNet && (netAfter > netBefore || sideChanged)) {
                    _fail("H1-CAP: non-reduction open exceeded maxNetOI");
                }
                uint256 sideAfter = longAfter > shortAfter ? longAfter : shortAfter;
                if (
                    maxGross != 0 && maxNet != 0 && 2 * sideAfter > uint256(maxGross) + uint256(maxNet)
                        && sideAfter > longBefore && sideAfter > shortBefore
                ) {
                    _fail("H1-CAP: non-reduction open exceeded per-side OI cap");
                }
            }
        }
    }

    function _settle(address caller, address a, uint256 m, bool countIt) internal {
        uint256 t = mTok[m];
        bool isClosed = _absSize(a, m) == 0;
        bool[3] memory liqPre;
        bool[3] memory checkable;
        bool anyLiqPre;
        uint256 firstLiqActive = 3;
        for (uint256 j = 0; j < 3; j++) {
            if (mTok[j] != t || _absSize(a, j) == 0 || reg.isPaused(ids[j])) continue;
            try ch.isLiquidatable(a, ids[j]) returns (bool l) {
                liqPre[j] = l;
                checkable[j] = true;
                if (l && !anyLiqPre) {
                    anyLiqPre = true;
                    firstLiqActive = j;
                }
            } catch {}
        }
        uint256 claimPreM = isClosed ? ch.fundingClaims(a, ids[m]) : 0;
        // R5-S-7: When settling a closed market that holds a nonzero claim for `a` while an active
        // sibling market is liquidatable, probe the active-only settlement on a snapshot first so we
        // know the exact post-free-collateral residual debt and margin ratio without closed market `m`.
        bool probedClosedCure;
        bool[3] memory stillLiqWithoutClosed;
        uint256[3] memory residualDebtPre;
        uint256[3] memory mrPreSettled;
        bool[3] memory mrPreOk;
        if (isClosed && anyLiqPre && claimPreM != 0) {
            uint256 probeSnap = vm.snapshotState();
            vm.prank(caller);
            try ch.settleFunding(ids[firstLiqActive], a) {
                probedClosedCure = true;
                for (uint256 j = 0; j < 3; j++) {
                    if (!checkable[j] || _absSize(a, j) == 0) continue;
                    try ch.isLiquidatable(a, ids[j]) returns (bool l) {
                        stillLiqWithoutClosed[j] = l;
                    } catch {}
                    residualDebtPre[j] = ch.getPosition(a, ids[j]).fundingDebt;
                    try ch.getMarginRatio(a, ids[j]) returns (uint256 mr) {
                        mrPreSettled[j] = mr;
                        mrPreOk[j] = true;
                    } catch {}
                }
            } catch {}
            vm.revertToState(probeSnap);
            _dropLogs();
        }
        uint256 balBefore = vault.balanceOf(a, address(tok[t]));
        _pre();
        Ctx memory c;
        bool ok;
        vm.prank(caller);
        try ch.settleFunding(ids[m], a) {
            ok = true;
            if (countIt) _ok(8);
        } catch (bytes memory err) {
            _dropLogs();
            if (countIt) _rev(8, err);
            else _fail(string.concat("SOLV-6: settleFunding reverted ", _hex(err)));
        }
        c = _post(K_SETTLE, a, address(0));
        if (!ok) return;
        // FUND-5: a funding credit never raises a balance by more than the pot paid out to it
        uint256 balAfter = vault.balanceOf(a, address(tok[t]));
        if (balAfter > balBefore && balAfter - balBefore > c.potPaidToTarget) {
            _fail(
                string.concat(
                    "FUND-5: settlement raised a balance by more than the pot paid: +",
                    vm.toString(balAfter - balBefore),
                    " paid ",
                    vm.toString(c.potPaidToTarget)
                )
            );
        }
        uint256 claimPostM = isClosed ? ch.fundingClaims(a, ids[m]) : 0;
        // Exact WAD receiver payout from closed market `m` to `a` (immune to protocol surplus FundingPotMoved)
        uint256 closedClaimPaidX18 = claimPreM > claimPostM ? claimPreM - claimPostM : 0;
        uint256 totalCuredResidualDebt;
        for (uint256 j = 0; j < 3; j++) {
            if (!checkable[j] || _absSize(a, j) == 0) continue;
            bool liqPost = ch.isLiquidatable(a, ids[j]);
            // F6 + R5-S-7: the view replays the settlement exactly. Exception: calling settleFunding on a
            // closed market that actually pays out `a`'s funding claim injects external pot funds into
            // the vault (like a deposit) and can cure an active market's residual fundingDebt or margin
            // deficit (true -> false); isLiquidatable(a, ids[j]) intentionally replays only
            // _userActiveMarkets[a] to match liquidate(a, ids[j]). Verify against the active-only
            // snapshot probe: `a` remained liquidatable without closed market `m`, `m` actually paid a
            // nonzero claim (`claimPreM - claimPostM`), and that payout covers `residualDebtPre[j]`
            // (if nonzero) or strictly raised `getMarginRatio` (when curing a collateral/margin deficit).
            bool validClosedPotCure = false;
            if (probedClosedCure && closedClaimPaidX18 != 0 && liqPre[j] && !liqPost && stillLiqWithoutClosed[j]) {
                if (residualDebtPre[j] != 0) {
                    totalCuredResidualDebt += residualDebtPre[j];
                    validClosedPotCure = closedClaimPaidX18 >= totalCuredResidualDebt;
                } else if (mrPreOk[j]) {
                    try ch.getMarginRatio(a, ids[j]) returns (uint256 mrPost) {
                        validClosedPotCure = mrPost > mrPreSettled[j];
                    } catch {}
                }
            }
            if (liqPre[j] != liqPost && !validClosedPotCure) {
                _fail(
                    string.concat(
                        "VIEW-MIRROR: isLiquidatable before settlement ",
                        liqPre[j] ? "true" : "false",
                        " after ",
                        liqPost ? "true" : "false",
                        " market ",
                        vm.toString(j)
                    )
                );
            }
            // FUND-4: a position left with funding debt is liquidatable
            if (ch.getPosition(a, ids[j]).fundingDebt != 0 && !liqPost) {
                _fail(string.concat("FUND-4: funding debt left but not liquidatable, market ", vm.toString(j)));
            }
            // FUND-6: unified net funding never leaves both claim and debt nonzero after settlement
            if (ch.fundingClaims(a, ids[j]) != 0 && ch.getPosition(a, ids[j]).fundingDebt != 0) {
                _fail(string.concat("FUND-6: simultaneous claim and debt after settlement, market ", vm.toString(j)));
            }
        }
    }

    /// @dev One liquidation call. `mustSucceed`: full size with the mark restored inside the band
    ///      (LIQ-4 liveness), so any revert is a failure.
    function _liqOnce(address a, uint256 m, uint256 size, bool mustSucceed) internal returns (bool ok) {
        bool viewLiq = _isLiq(a, m);
        bool inBand = _markInBand(a, m);
        bool active = !reg.isPaused(ids[m]);
        nLiq++;
        _pre();
        vm.prank(keeper);
        try ch.liquidate(a, ids[m], uint128(size), 0) {
            ok = true;
        } catch (bytes memory err) {
            if (!inTerminal) _rev(9, err);
            if (viewLiq && active && bytes4(err) == ClearingHouse.NotLiquidatable.selector) {
                _fail(string.concat("VIEW-MIRROR: isLiquidatable true but liquidate reverted NotLiquidatable", _mirrorInfo(a, m)));
            } else if (mustSucceed && viewLiq && active && inBand) {
                _fail(string.concat("LIQ-4: full liquidation with the mark in band reverted ", _hex(err)));
            }
            _dropLogs(); // also those of _mirrorInfo's settlement, undone by revertToState
        }
        _post(K_LIQ, keeper, a);
        if (ok && inTerminal) nLiqTerminal++;
    }

    function _liqFull(address a, uint256 m) internal {
        for (uint256 k = 0; k < 12; k++) {
            if (_absSize(a, m) == 0 || !_isLiq(a, m)) return;
            _restore(m);
            vm.roll(vm.getBlockNumber() + 1);
            if (!_isLiq(a, m)) return;
            _count(21);
            if (!_liqOnce(a, m, _absSize(a, m), true)) return;
            _ok(21);
        }
    }

    function _keeperPass() internal {
        for (uint256 m = 0; m < 3; m++) {
            if (reg.isPaused(ids[m])) continue;
            for (uint256 i = 0; i < 6; i++) {
                if (_absSize(traders[i], m) != 0 && _isLiq(traders[i], m)) _liqFull(traders[i], m);
            }
            if (_absSize(arb, m) != 0 && _isLiq(arb, m)) _liqFull(arb, m);
        }
    }

    function _afterAction() internal {
        if (noGap) _keeperPass();
    }

    function _closeChunked(address a, uint256 m, bool restore) internal {
        uint256 failures_;
        for (uint256 k = 0; k < 60 && failures_ < 7; k++) {
            uint256 abs = _absSize(a, m);
            if (abs == 0) return;
            if (_isLiq(a, m)) {
                _liqFull(a, m);
                continue;
            }
            (uint256 x,) = vamms[m].getReserves();
            // 2% of the base reserve; after a failure try the whole position (an account whose balance
            // no longer backs its margin can only close in full), then halve.
            uint256 chunk = failures_ == 1 ? abs : x / (50 << (failures_ > 1 ? failures_ - 1 : 0));
            if (chunk == 0) chunk = 1;
            if (chunk > abs || (a == arb && failures_ == 0)) chunk = abs;
            if (a == arb && failures_ > 0) chunk = abs >> failures_;
            if (chunk == 0) chunk = abs;
            _pre();
            vm.prank(a);
            try ch.closePosition(ids[m], uint128(chunk), 0, block.timestamp) {} catch (bytes memory err) {
                _dropLogs();
                failures_++;
                lastCloseErr = err;
                if (bytes4(err) == ClearingHouse.HasLiquidatablePosition.selector) {
                    _post(K_TRADE, a, address(0));
                    _keeperPass();
                    continue;
                }
            }
            _post(K_TRADE, a, address(0));
            if (restore) _restore(m);
        }
    }

    /// @dev The arbitrageur trades the mark back to the index and keeps its position fully margined.
    function _restore(uint256 m) internal returns (bool ok) {
        if (reg.isPaused(ids[m])) return false;
        (uint256 x, uint256 y) = vamms[m].getReserves();
        uint256 index = adapters[m].getPrice();
        uint256 xT = _sqrt(x * y / index * 1e18);
        bool isBuy = xT < x;
        if (capped && isBuy) {
            // Exact ceiling target so markAfter <= index (avoids ExceedsMaxGrossOI rounding rejects).
            xT = Calculations.sqrtRatio(x, y * 1e18, index, true) + Calculations.mulDivRoundingUp(1e18, 1, index) + 2;
            if (xT >= x) return true;
        }
        uint256 diff = xT > x ? xT - x : x - xT;
        if (diff * 1e7 < x) return true;
        if (capped) {
            (uint128 maxGross, uint128 maxNet) = ch.openInterestCaps(ids[m]);
            if (maxNet != 0) {
                uint256 lOI = ch.totalLongOI(ids[m]);
                uint256 sOI = ch.totalShortOI(ids[m]);
                int256 arbPos = ch.getPosition(arb, ids[m]).size;
                uint256 opp = isBuy
                    ? (arbPos < 0 ? uint256(-arbPos) : 0)
                    : (arbPos > 0 ? uint256(arbPos) : 0);
                uint256 netRoom = isBuy
                    ? (sOI + uint256(maxNet) > lOI ? sOI + uint256(maxNet) - lOI : 0)
                    : (lOI + uint256(maxNet) > sOI ? lOI + uint256(maxNet) - sOI : 0);
                uint256 room = netRoom;
                if (maxGross != 0) {
                    uint256 maxSide = (uint256(maxGross) + uint256(maxNet)) / 2;
                    uint256 sideRoom = opp
                        + (isBuy ? (maxSide > lOI ? maxSide - lOI : 0) : (maxSide > sOI ? maxSide - sOI : 0));
                    if (sideRoom < room) room = sideRoom;
                }
                if (room < opp) room = opp;
                if (diff > room) diff = room;
                if (diff == 0) return true;
            }
        }
        vm.roll(vm.getBlockNumber() + 1);
        _count(22);
        ok = _trade(arb, m, isBuy, diff);
        if (ok) _ok(22);
        IClearingHouse.PositionView memory p = ch.getPosition(arb, ids[m]);
        if (p.size != 0) {
            uint256 abs = uint256(p.size > 0 ? p.size : -p.size);
            uint256 notional = abs * index / 1e18;
            // margined at 100% of notional plus its unrealized loss at the index, so a later index move
            // does not leave the only mark restorer liquidatable
            uint256 entryNotional = abs * p.entryPriceX18 / 1e18;
            if (p.size > 0 && entryNotional > notional) notional += entryNotional - notional;
            if (p.size < 0 && notional > entryNotional) notional += notional - entryNotional;
            if (p.margin < notional) {
                uint256 amount = notional - p.margin;
                uint256 free = _freeValue(arb, mTok[m]);
                if (amount > free) amount = free;
                if (amount != 0) {
                    _pre();
                    vm.prank(arb);
                    try ch.addMargin(ids[m], amount) {} catch (bytes memory err) {
                        _rev(22, err);
                    }
                    _post(K_MARGIN, arb, address(0));
                }
            }
        }
    }

    function _moveIndex(uint256 m, uint256 bps, bool up, bool asOwner) internal returns (bool ok) {
        uint256 cur = adapters[m].getPrice();
        // NOGAP mode: small steps follow a per-market trend (flipped at the price bounds) so positions
        // actually reach maintenance; three in four steps follow it.
        if (noGap && bps % 4 != 0) up = trendUp[m];
        uint256 next = up ? cur + cur * bps / 10_000 : cur - cur * bps / 10_000;
        // NOGAP (including CAPPED): trend reverses at [50%, 200%] with [30%, 300%] hard limits.
        // Narrowing CAPPED to [94%, 107%] starves the 15% liquidation vacuity floor under halved sqrt caps;
        // keeping the full NOGAP range exercises liquidations and proves custody even beyond the cap band.
        if (noGap && (next < initIndex[m] / 2 || next > initIndex[m] * 2)) trendUp[m] = !trendUp[m];
        if (next < initIndex[m] * 3 / 10 || next > initIndex[m] * 3) return false;
        if (next == cur) return false;
        address signer = asOwner ? admin : publisher;
        _pre();
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.roll(vm.getBlockNumber() + 1);
        bytes32 nonce = keccak256(abi.encode(m, next, ++nonceCtr));
        vm.prank(signer);
        try cu.commitPrice(assets[m], keccak256(abi.encodePacked(next, nonce)), block.timestamp) {
            vm.warp(vm.getBlockTimestamp() + 1);
            vm.prank(signer);
            try cu.updatePrices(assets[m], next, nonce) {
                ok = true;
            } catch (bytes memory err) {
                _rev(asOwner ? 12 : 11, err);
            }
        } catch (bytes memory err) {
            _rev(asOwner ? 12 : 11, err);
        }
        _post(K_OTHER, address(0), address(0));
    }

    // =====================================================================================
    //                                 PER-CALL CHECKS
    // =====================================================================================

    function _pre() internal {
        for (uint256 t = 0; t < 2; t++) {
            address tk = address(tok[t]);
            s0.T[t] = tok[t].balanceOf(address(vault));
            s0.L[t] = vault.totalBalances(tk);
            s0.idx[t] = vault.lossIndex(tk);
            s0.epoch[t] = vault.lossEpoch(tk);
            s0.E[t] = E36(t);
            s0.stat[t] = _statSum(t);
            s0.hole[t] = ch.wipeoutHole(tk);
            s0.rawHole[t] = _rawHole(tk);
            uint256 acct = vault.accounted(tk);
            uint256 held = s0.T[t] < acct ? s0.T[t] : acct;
            uint256 claims = s0.L[t];
            for (uint256 k = 0; k < 3; k++) {
                if (mTok[k] == t) claims += ch.fundingPot(ids[k]) + ch.fundingSurplus(ids[k]);
            }
            s0.preDeficit[t] = claims > held ? claims - held : 0;
            s0.fPaid[t] = funds[t].totalPaid();
            s0.fRecv[t] = funds[t].totalReceived();
            for (uint256 h = 0; h < holders.length; h++) {
                s0.bal[t][h] = vault.balanceOf(holders[h], tk);
                s0.sh[t][h] = vault.sharesOf(holders[h], tk);
            }
        }
        s0.badDebt = ch.totalBadDebt();
        for (uint256 m = 0; m < 3; m++) {
            s0.index[m] = adapters[m].getPrice();
            for (uint256 i = 0; i < actors.length; i++) {
                s0.claim[m][i] = ch.fundingClaims(actors[i], ids[m]);
            }
        }
        vm.recordLogs();
    }

    function _post(uint8 kind, address a1, address a2) internal returns (Ctx memory c) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        gOps++;
        for (uint256 i = 0; i < logs.length; i++) {
            _onLog(logs[i], kind, a1, a2, c);
        }
        _checkCall(kind, a1, a2, c);
    }

    function _onLog(Vm.Log memory lg, uint8 kind, address a1, address a2, Ctx memory c) internal {
        if (lg.topics.length == 0) return;
        bytes32 sig = lg.topics[0];
        if (lg.emitter == address(ch)) {
            if (sig == IClearingHouse.TradeExecuted.selector) {
                _onTrade(lg, kind, a2, c);
            } else if (sig == IClearingHouse.ShortfallCovered.selector) {
                _onShortfall(lg, kind, c);
            } else if (sig == IClearingHouse.FundingPotMoved.selector) {
                uint256 m = _mIdx(lg.topics[1]);
                address acct = address(uint160(uint256(lg.topics[2])));
                (int256 units,) = abi.decode(lg.data, (int256, uint256));
                gPot[m] += units;
                if (units > 0) nPotIn++;
                if (units < 0) {
                    nPotPay++;
                    if (acct == (kind == K_LIQ ? a2 : a1)) {
                        c.potPaidToTarget += uint256(-units);
                    }
                    uint256 ai = _actorIdx(acct);
                    if (ai < actors.length && s0.claim[m][ai] != 0) nClaimPaid++;
                }
            } else if (sig == IClearingHouse.WipeoutHoleCovered.selector) {
                address q = address(uint160(uint256(lg.topics[1])));
                uint256 t = q == address(tok[0]) ? 0 : 1;
                (uint256 applied,) = abi.decode(lg.data, (uint256, uint256));
                c.holeCover[t] += applied;
                nHoleCovered++;
            } else if (sig == IClearingHouse.HaircutCreditUsed.selector) {
                c.lastCreditUsed += abi.decode(lg.data, (uint256));
            } else if (sig == IClearingHouse.ProfitHaircut.selector) {
                address q = address(uint160(uint256(lg.topics[3])));
                uint256 t = q == address(tok[0]) ? 0 : 1;
                uint256 hAmt = abi.decode(lg.data, (uint256));
                c.haircut[t] += hAmt;
                nProfitHaircut++;
            }
        } else if (lg.emitter == address(vault) && sig == ICollateralVault.LossSocialized.selector) {
            (uint256 amount,, uint256 left) = abi.decode(lg.data, (uint256, uint256, uint256));
            c.lsSeen = true;
            c.lsAmount = amount;
            c.lsLeft = left;
            c.lsToken = address(uint160(uint256(lg.topics[1])));
        } else if ((lg.emitter == address(tok[0]) || lg.emitter == address(tok[1])) && sig == keccak256("Transfer(address,address,uint256)")) {
            _onTransfer(lg, c);
        }
    }

    function _onTrade(Vm.Log memory lg, uint8 kind, address liqAccount, Ctx memory c) internal {
        uint256 m = _mIdx(lg.topics[2]);
        address user = address(uint160(uint256(lg.topics[1])));
        (int256 baseDelta, int256 quoteDelta, uint256 execPx,,, int256 realized,) =
            abi.decode(lg.data, (int256, int256, uint256, int256, uint256, int256, uint256));
        gY[m] -= quoteDelta;
        gFills++;
        c.fills++;
        if (kind == K_LIQ && user == liqAccount) {
            if (realized > 0) c.targetRealizedProfit = true;
            // LIQ-2: the average fill is within mmr - penalty of the pre-trade index, adverse side
            uint256 index = s0.index[m];
            if (baseDelta < 0 && execPx + 1 < index * (10_000 - D) / 10_000) {
                _fail(string.concat("LIQ-2: long liquidated below the fill bound, px ", vm.toString(execPx), " index ", vm.toString(index)));
            }
            if (baseDelta > 0 && execPx > index * (10_000 + D) / 10_000 + 1) {
                _fail(string.concat("LIQ-2: short liquidated above the fill bound, px ", vm.toString(execPx), " index ", vm.toString(index)));
            }
        }
    }

    function _onShortfall(Vm.Log memory lg, uint8 kind, Ctx memory c) internal {
        uint256 m = _mIdx(lg.topics[1]);
        uint256 t = mTok[m];
        (uint256 units, uint256 fi, uint256 fs, uint256 soc, uint256 unc, bool toPot) =
            abi.decode(lg.data, (uint256, uint256, uint256, uint256, uint256, bool));
        c.anySC = true;
        nShortfall++;
        if (units > maxShortfallUnits) maxShortfallUnits = units;
        if (kind != K_LIQ) _fail("SOLV-4: shortfall waterfall ran outside a liquidation");
        // SOLV-3: the waterfall covers exactly the shortfall
        if (units != fi + fs + soc + unc) _fail("SOLV-3: shortfall != insurance + surplus + socialized + uncovered");
        c.fi[t] += fi;
        gFromInsurance[t] += fi;
        if (fi > 0) nFundDraw++;
        if (fs > 0) nSurplusDraw++;
        if (c.lastCreditUsed > soc) {
            _fail("SOLV-3: HaircutCreditUsed exceeded socialized");
        }
        if (toPot && c.lastCreditUsed != 0) {
            c.sawToPotCredit[t] = true;
        }
        if (soc > 0) {
            nSocialized++;
            gSocialized[t] += soc;
            uint256 replaySoc = soc > c.lastCreditUsed ? soc - c.lastCreditUsed : 0;
            if (replaySoc > 0) _replayPotCuts(m, t, replaySoc, unc, toPot, c);
        }
        c.lsSeen = false;
        c.lastCreditUsed = 0;
        if (toPot) {
            nToPot++;
            // Note: coverShortfall routes `units - unc` via _bookPot, which already emits FundingPotMoved
            // with the exact net pot change (after flushing any fundingSurplusCarryX18).
            gPotFill[m] += units - unc;
            gUnfunded[m] += unc;
        } else if (unc > 0) {
            nUncovered++;
            gUncovered[t] += unc;
            c.needZero[t] = true;
        }
    }

    /// @dev Waterfall at 1dbb6cc (change 1): what insurance and the unswept surplus leave is socialized
    ///      over the token's vault balances first (CollateralVault.socializeLoss; a cut that would leave
    ///      under one unit in 1e18 wipes every balance and books what it removed beyond the ask as the
    ///      market's surplus); only once every balance is gone are the token's pots taken, in market
    ///      registration order. No ratio is shared between pots and balances. Replayed on the ghost
    ///      pots, which must end equal to the contract's pots (FUND-1).
    ///      A funding shortfall (toPot) skips its own market's pot, as the waterfall does (a cut of
    ///      it would only be credited straight back).
    function _replayPotCuts(uint256 m, uint256 t, uint256 soc, uint256 unc, bool toPot, Ctx memory c) internal {
        uint256 rest = soc + unc;
        uint256 fromBal;
        if (c.lsSeen) {
            if (c.lsToken != address(tok[t])) _fail("SOLV-3: LossSocialized for another token");
            fromBal = c.lsAmount < rest ? c.lsAmount : rest;
            if (c.lsAmount > rest) {
                // removed beyond the ask: only a wipe-out of a sub-unit remainder may do that
                nWipeExcess++;
                c.wipeExcess[t] += c.lsAmount - rest;
                if (c.lsLeft != 0) _fail("SOLV-3: vault removed more than asked while balances remain");
            } else if (c.lsAmount < rest && c.lsLeft != 0) {
                _fail("SOLV-3: vault removed less than asked while balances remain");
            }
        }
        if (fromBal > soc) _fail("SOLV-3: waterfall reports less socialized than the vault removed");
        uint256 fromPots = soc > fromBal ? soc - fromBal : 0;
        if (fromPots > 0 && c.lsSeen && c.lsLeft != 0) _fail("SOLV-3: pots cut while vault balances remain");
        uint256 extra = fromPots;
        for (uint256 j = 0; j < 3 && extra != 0; j++) {
            if (mTok[j] != t || gPot[j] <= 0 || (toPot && j == m)) continue;
            uint256 cut = extra < uint256(gPot[j]) ? extra : uint256(gPot[j]);
            gPot[j] -= int256(cut);
            gCut[j] += cut;
            extra -= cut;
            nPotCut++;
        }
        if (extra != 0) _fail("SOLV-3: pots cut by more than they held");
    }

    function _onTransfer(Vm.Log memory lg, Ctx memory c) internal {
        uint256 t = lg.emitter == address(tok[0]) ? 0 : 1;
        address from = address(uint160(uint256(lg.topics[1])));
        address to = address(uint160(uint256(lg.topics[2])));
        uint256 v = abi.decode(lg.data, (uint256));
        address fund = address(funds[t]);
        address router = address(routers[t]);
        if (from == address(vault)) {
            if (_actorIdx(to) < actors.length) {
                gWdOut[t] += v;
                gWithdrawn[to][t] += v;
            } else if (to == router || to == fund) {
                gProtoOut[t] += v;
            } else {
                _fail("ECON-1: tokens left the vault to an unexpected address");
            }
        }
        if (to == address(vault)) {
            if (_actorIdx(from) < actors.length) {
                gDepIn[t] += v;
                gDeposited[from][t] += v;
            } else if (from == fund) {
                gFundIn[t] += v;
                c.fundToVault[t] += v;
            } else if (from == admin) {
                gHoleIn[t] += v;
            } else {
                _fail("ECON-1: tokens entered the vault from an unexpected address");
            }
        }
        // INS-1: a fund pays only into the vault
        if ((from == address(funds[0]) || from == address(funds[1])) && to != address(vault)) {
            _fail("INS-1: insurance fund tokens went somewhere other than the vault");
        }
        if (to == fund) c.fundIn[t] += v;
    }

    function _checkCall(uint8 kind, address a1, address a2, Ctx memory c) internal {
        for (uint256 t = 0; t < 2; t++) {
            address tk = address(tok[t]);
            uint256 T = tok[t].balanceOf(address(vault));
            // ECON-1: the vault's tokens are exactly what the ghost flows say
            if (T != gT0[t] + gDepIn[t] + gFundIn[t] + gHoleIn[t] - gWdOut[t] - gProtoOut[t]) {
                _fail(string.concat("ECON-1: vault tokens differ from the ghost flows, token ", vm.toString(t)));
            }
            uint256 idx = vault.lossIndex(tk);
            uint256 epoch = vault.lossEpoch(tk);
            uint256 stat = _statSum(t);
            // SOLV-4 / VAULT-1: index, shortfall statistics, bad debt and fund payouts move only in a liquidation
            // (coverWipeoutHole & ProfitHaircut move uncovered -> socialized, keeping _statSum unchanged).
            if (kind != K_LIQ) {
                if (idx != s0.idx[t] || epoch != s0.epoch[t]) _fail("VAULT-1: share index moved outside a liquidation");
                if (stat != s0.stat[t]) _fail("SOLV-4: shortfall statistics moved outside a liquidation");
                if (funds[t].totalPaid() != s0.fPaid[t]) _fail("SOLV-4: insurance paid outside a liquidation");
            } else {
                if (epoch == s0.epoch[t] && idx > s0.idx[t]) _fail("VAULT-1: share index rose");
                if (epoch < s0.epoch[t]) _fail("VAULT-1: epoch fell");
                // change 3: a new epoch either carries every balance over (index fell below MIN_INDEX)
                // or, with a carry of 0, is a wipe-out
                for (uint256 ep = s0.epoch[t]; ep < epoch; ep++) {
                    if (vault.epochCarry(tk, ep) == 0) nWipeout++;
                    else nEpochCarry++;
                }
            }
            // ECON-1 (change 2): the clearing house never holds a vault balance
            if (vault.balanceOf(address(ch), tk) != 0) _fail("ECON-1: the clearing house holds a vault balance");
            // SOLV-3 / INS-1: the waterfall's insurance equals the fund's payout and the vault's inflow from it
            uint256 paidDelta;
            unchecked {
                paidDelta = funds[t].totalPaid() - s0.fPaid[t];
            }
            if (c.fi[t] != c.fundToVault[t] || c.fi[t] != paidDelta) {
                _fail(
                    string.concat(
                        "SOLV-3: fromInsurance ",
                        vm.toString(c.fi[t]),
                        " vs fund->vault ",
                        vm.toString(c.fundToVault[t]),
                        " vs fund totalPaid delta ",
                        vm.toString(paidDelta)
                    )
                );
            }
            // INS-2: a payout only in a liquidation that took the account's whole balance
            if (c.fi[t] > 0 && vault.balanceOf(a2, tk) != 0) {
                _fail("INS-2: insurance paid while the liquidated account still has a balance");
            }
            // INS-3: a fund's books never run ahead of its tokens or its real inflows
            {
                uint256 tracked;
                uint256 recvDelta;
                unchecked {
                    tracked = funds[t].totalReceived() - funds[t].totalPaid();
                    recvDelta = funds[t].totalReceived() - s0.fRecv[t];
                }
                if (tok[t].balanceOf(address(funds[t])) < tracked) _fail("INS-3: fund tracks more than it holds");
                if (recvDelta > c.fundIn[t]) _fail("INS-3: fund booked more than it received");
            }
            // uncovered only after every balance in the token is gone
            if (c.needZero[t] && vault.totalBalances(tk) != 0) {
                _fail("SOLV-3: uncovered shortfall recorded while balances remain");
            }
            // SOLV-5: an account not touched keeps its shares; its balance moves only by the index.
            // Across new epochs (change 3) a balance is carried at epochCarry / RAY per epoch, so the
            // effective index after the call is idx * prod(carry_e / RAY); a carry of 0 is a wipe-out.
            uint256 effIdx = idx;
            for (uint256 ep = s0.epoch[t]; ep < epoch; ep++) {
                effIdx = effIdx * vault.epochCarry(tk, ep) / RAY_;
            }
            for (uint256 h = 0; h < holders.length; h++) {
                address who = holders[h];
                if (who == a1 || who == a2 || h >= actors.length) continue;
                if (kind == K_LIQ && who == keeper) continue;
                uint256 balB = s0.bal[t][h];
                uint256 balA = vault.balanceOf(who, tk);
                if (kind != K_LIQ) {
                    if (vault.sharesOf(who, tk) != s0.sh[t][h]) {
                        _fail(string.concat("SOLV-5: untouched holder's shares changed, holder ", vm.toString(h)));
                    }
                    if (balA != balB) {
                        _fail(string.concat("SOLV-5: untouched holder's balance changed, holder ", vm.toString(h)));
                    }
                    continue;
                }
                if (epoch == s0.epoch[t] && vault.sharesOf(who, tk) != s0.sh[t][h]) {
                    _fail(string.concat("SOLV-5: untouched holder's shares changed, holder ", vm.toString(h)));
                }
                if (effIdx == 0) {
                    if (balA != 0) _fail("SOLV-5: balance survived a wipe-out");
                } else if (balA > balB || balA * s0.idx[t] + 2 * s0.idx[t] < balB * effIdx) {
                    _fail(string.concat("SOLV-5: holder cut by more than the index ratio, holder ", vm.toString(h)));
                }
            }
            // SOLV-1 / SOLV-2: the ledger never goes negative and no call lowers it beyond fill rounding
            // (or Step 2.5 negative wipe-out hole credit consumed on a liquidation waterfall)
            int256 e = E36(t);
            int128 curRawHole = _rawHole(tk);
            uint256 negCreditUsed = (kind == K_LIQ && s0.rawHole[t] < 0 && curRawHole > s0.rawHole[t])
                ? uint256(int256(curRawHole < 0 ? curRawHole : int128(0)) - int256(s0.rawHole[t]))
                : 0;
            int256 baseTol = strictLedger ? int256(0) : int256(c.fills) * FILL_TOL36 + 1e18;
            int256 tolDown = baseTol + int256(negCreditUsed * (1e36 / unit[t]));
            if (e < s0.E[t] - tolDown) {
                _fail(
                    string.concat(
                        "SOLV-2: E fell, token ",
                        vm.toString(t),
                        " kind ",
                        vm.toString(kind),
                        " before ",
                        vm.toString(s0.E[t]),
                        " after ",
                        vm.toString(e),
                        " fills ",
                        vm.toString(c.fills)
                    )
                );
            }
            if (c.sawToPotCredit[t]) {
                uint256 physAfter = tok[t].balanceOf(address(vault));
                uint256 acctAfter = vault.accounted(tk);
                uint256 heldAfter = physAfter < acctAfter ? physAfter : acctAfter;
                uint256 claimsAfter = vault.totalBalances(tk);
                for (uint256 k = 0; k < 3; k++) {
                    if (mTok[k] == t) claimsAfter += ch.fundingPot(ids[k]) + ch.fundingSurplus(ids[k]);
                }
                uint256 postDeficit = claimsAfter > heldAfter ? claimsAfter - heldAfter : 0;
                if (postDeficit > s0.preDeficit[t]) {
                    _fail("SOLV-3: toPot HaircutCreditUsed created unbacked claims");
                }
            }
            // E grows only by rounding in the vault's favour, dust-wipeout excess (held until zero-OI reopen),
            // or beyond-hole recapitalization/profit haircuts (no value silently destroyed)
            uint256 curHole = ch.wipeoutHole(tk);
            uint256 holeDrop = s0.hole[t] > curHole ? s0.hole[t] - curHole : 0;
            uint256 extraUnits = c.wipeExcess[t];
            if (c.holeCover[t] > holeDrop) extraUnits += c.holeCover[t] - holeDrop;
            if (c.haircut[t] > holeDrop) extraUnits += c.haircut[t] - holeDrop;
            if (e > s0.E[t] + baseTol + int256((64 + extraUnits) * (1e36 / unit[t]))) {
                _fail(
                    string.concat(
                        "SOLV-2: E jumped up (value destroyed), token ",
                        vm.toString(t),
                        " before ",
                        vm.toString(s0.E[t]),
                        " after ",
                        vm.toString(e)
                    )
                );
            }
            if (e < -int256(gFills) * FILL_TOL36 - 1e18) _fail("SOLV-1: ledger E negative");
        }
        if (kind != K_LIQ && ch.totalBadDebt() != s0.badDebt) _fail("SOLV-4: totalBadDebt moved outside a liquidation");
        // LIQ-1: a liquidation that reached the waterfall pays the keeper nothing
        if (kind == K_LIQ && c.anySC) {
            for (uint256 t = 0; t < 2; t++) {
                // the keeper's existing balance may be cut by the index; it must not grow
                if (vault.balanceOf(keeper, address(tok[t])) > s0.bal[t][7]) {
                    _fail("LIQ-1: keeper paid in a liquidation that reached the waterfall");
                }
            }
        }
        // LIQ-3: a liquidation raises the account's balance only by its own realized profit or a pot payment
        if (kind == K_LIQ) {
            uint256 ai = _actorIdx(a2);
            for (uint256 t = 0; t < 2; t++) {
                uint256 after_ = vault.balanceOf(a2, address(tok[t]));
                if (after_ > s0.bal[t][ai] && !c.targetRealizedProfit && c.potPaidToTarget == 0) {
                    _fail("LIQ-3: liquidation raised the liquidated account's balance");
                }
            }
        }
        // FUND-1: pots equal collected - paid + waterfall fills - waterfall cuts (ghost replay)
        for (uint256 m = 0; m < 3; m++) {
            uint256 pot = ch.fundingPot(ids[m]);
            if (gPot[m] < 0 || uint256(gPot[m]) != pot) {
                _fail(
                    string.concat(
                        "FUND-1: pot ", vm.toString(m), " is ", vm.toString(pot), " ghost ", vm.toString(gPot[m])
                    )
                );
                gPot[m] = int256(pot); // resync so one discrepancy is reported once
            }
            for (uint256 i = 0; i < actors.length; i++) {
                if (ch.fundingClaims(actors[i], ids[m]) > s0.claim[m][i]) nClaimCreated++;
            }
            // I-9: unconditional per-side OI bound & CH/vAMM OI parity after every action on capped markets
            // (all capped invariant markets start at zero OI and never lower caps).
            if (capped) {
                uint256 chL = ch.totalLongOI(ids[m]);
                uint256 chS = ch.totalShortOI(ids[m]);
                if (chL != vamms[m].totalLongOI() || chS != vamms[m].totalShortOI()) {
                    _fail(string.concat("H1-PARITY: CH/vAMM OI mismatch on market ", vm.toString(m)));
                }
                (uint128 maxGross, uint128 maxNet) = ch.openInterestCaps(ids[m]);
                if (maxGross != 0 && maxNet != 0) {
                    uint256 larger = chL > chS ? chL : chS;
                    if (2 * larger > uint256(maxGross) + uint256(maxNet)) {
                        _fail(string.concat("H1-CAP: per-side OI exceeded (G+C)/2 on market ", vm.toString(m)));
                    }
                }
            }
        }
    }

    // =====================================================================================
    //                                       VIEWS
    // =====================================================================================

    /// @notice Solvency ledger of token t in 1e36 (value-wei * 1e18):
    ///         E = T - L - P - S - U + X, U = sum over its markets of (Y_m - C_m).
    function E36(uint256 t) public view returns (int256) {
        address tk = address(tok[t]);
        uint256 phys = tok[t].balanceOf(address(vault));
        uint256 acc = vault.accounted(tk);
        uint256 T = phys < acc ? phys : acc;
        uint256 L = vault.totalBalances(tk);
        (uint256 P, uint256 S) = _potsSurplus(t);
        (,,, uint256 X,) = ch.shortfallStats(tk);
        int256 U36;
        for (uint256 m = 0; m < 3; m++) {
            if (mTok[m] != t) continue;
            U36 += gY[m] * 1e18 - C36(m);
        }
        int256 scale = int256(1e36 / unit[t]);
        return (int256(T) - int256(L) - int256(P) - int256(S) + int256(X)) * scale - U36;
    }

    /// @notice Signed entry notional of every open position on market m (1e36).
    function C36(uint256 m) public view returns (int256 c) {
        for (uint256 i = 0; i < actors.length; i++) {
            IClearingHouse.PositionView memory p = ch.getPosition(actors[i], ids[m]);
            if (p.size != 0) c += p.size * int256(p.entryPriceX18);
        }
    }

    /// @notice Token units the per-fill rounding tolerance of the ledger amounts to (at least 1).
    function dustTolUnits(uint256 t) public view returns (uint256) {
        return uint256(int256(gFills) * FILL_TOL36 / 1e18) * unit[t] / 1e18 + 1;
    }

    function ledgerTolerance() external view returns (int256) {
        return int256(gFills) * FILL_TOL36 + 1e18;
    }

    /// @notice FUND-2 for market m, in quote value (1e18): what the pot owes (claims + pending net
    ///         credits, net of debts) and what backs it (pot + waterfall cuts + unfunded).
    function fundingBook(uint256 m) external view returns (int256 owed, int256 backing) {
        vAMM v = vamms[m];
        uint256 u = unit[mTok[m]];
        for (uint256 i = 0; i < actors.length; i++) {
            IClearingHouse.PositionView memory p = ch.getPosition(actors[i], ids[m]);
            owed += int256(ch.fundingClaims(actors[i], ids[m]));
            if (p.size == 0) continue;
            owed -= int256(p.fundingDebt) - int256(p.fundingDebtSurplus);
            uint256 abs = uint256(p.size > 0 ? p.size : -p.size);
            uint256 pay;
            uint256 recv;
            uint256 sur;
            if (p.size > 0) {
                pay = v.currentCumulativeLongPayPerUnitX18();
                recv = v.currentCumulativeLongReceivePerUnitX18();
                sur = v.currentCumulativeLongSurplusPerUnitX18();
            } else {
                pay = v.currentCumulativeShortPayPerUnitX18();
                recv = v.currentCumulativeShortReceivePerUnitX18();
                sur = v.currentCumulativeShortSurplusPerUnitX18();
            }
            uint256 payD = pay - p.lastFundingPayIndex;
            uint256 recvD = recv - p.lastFundingReceiveIndex;
            int256 pf = recvD >= payD
                ? int256((recvD - payD) * abs / 1e18)
                : -int256(((payD - recvD) * abs + 1e18 - 1) / 1e18);
            pf += int256((sur - p.lastFundingSurplusIndex) * abs / 1e18);
            owed += pf;
        }
        backing = int256((ch.fundingPot(ids[m]) + gCut[m] + gUnfunded[m]) * 1e18 / u);
    }

    function failureList() external view returns (string[] memory) {
        return failures;
    }

    function holderList() external view returns (address[] memory) {
        return holders;
    }

    function tokenAt(uint256 t) external view returns (address) {
        return address(tok[t]);
    }

    function fundAt(uint256 t) external view returns (address) {
        return address(funds[t]);
    }

    function marketId(uint256 m) external view returns (bytes32) {
        return ids[m];
    }

    function marketTok(uint256 m) external view returns (uint256) {
        return mTok[m];
    }

    function curveDrift(uint256 m) external view returns (int256) {
        (, uint256 y) = vamms[m].getReserves();
        return int256(y) - int256(y0[m]) - gY[m];
    }

    function revertSelectors() external view returns (bytes4[] memory sel, uint256[] memory cnt) {
        sel = revSeen;
        cnt = new uint256[](sel.length);
        for (uint256 i = 0; i < sel.length; i++) cnt[i] = revCount[sel[i]];
    }

    function actionLabel(uint256 i) external view returns (string memory) {
        return actionName[i];
    }

    // =====================================================================================
    //                                       HELPERS
    // =====================================================================================

    function _statSum(uint256 t) internal view returns (uint256) {
        (uint256 a, uint256 b, uint256 c, uint256 d, uint256 e) = ch.shortfallStats(address(tok[t]));
        return a + b + c + d + e;
    }

    function _potsSurplus(uint256 t) internal view returns (uint256 P, uint256 S) {
        for (uint256 m = 0; m < 3; m++) {
            if (mTok[m] != t) continue;
            P += ch.fundingPot(ids[m]);
            S += ch.fundingSurplus(ids[m]);
        }
    }

    function _isLiq(address a, uint256 m) internal view returns (bool) {
        if (_absSize(a, m) == 0) return false;
        try ch.isLiquidatable(a, ids[m]) returns (bool l) {
            return l;
        } catch {
            return false;
        }
    }

    function _markInBand(address a, uint256 m) internal view returns (bool) {
        int256 s = ch.getPosition(a, ids[m]).size;
        uint256 mark = vamms[m].getMarkPrice();
        uint256 index = adapters[m].getPrice();
        if (s > 0) return mark >= index * (10_000 - BAND) / 10_000;
        return mark <= index * (10_000 + BAND) / 10_000;
    }

    function _absSize(address a, uint256 m) internal view returns (uint256) {
        int256 s = ch.getPosition(a, ids[m]).size;
        return uint256(s > 0 ? s : -s);
    }

    /// @dev Value of the actor's balance in token t above the margin reserved on it (1e18).
    function _freeValue(address a, uint256 t) internal view returns (uint256) {
        uint256 bal = vault.balanceOf(a, address(tok[t]));
        if (bal == 0) return 0;
        uint256 v = vault.getTokenValueX18(address(tok[t]), bal);
        uint256 par = bal * 1e18 / unit[t];
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(tok[t]));
        par = par * (10_000 - cfg.haircutBps) / 10_000;
        if (v > par) v = par;
        uint256 reserved;
        for (uint256 m = 0; m < 3; m++) {
            if (mTok[m] == t) reserved += ch.getPosition(a, ids[m]).margin;
        }
        return v > reserved ? v - reserved : 0;
    }

    function _sizeFor(address a, uint256 m, uint256 levSeed, uint256 resSeed) internal view returns (uint256 size) {
        uint256 free = _freeValue(a, mTok[m]);
        if (free < 1e18) return 0;
        // 0.1x .. 9.5x of free collateral, biased towards high leverage
        uint256 lev = levSeed % 2 == 0 ? _bound(levSeed, 60, 95) : _bound(levSeed, 1, 95);
        uint256 notional = free * lev / 10;
        size = notional * 1e18 / adapters[m].getPrice();
        (uint256 x,) = vamms[m].getReserves();
        uint256 cap = x * _bound(resSeed, 1, 500) / 10_000;
        if (size > cap) size = cap;
    }

    function _mIdx(bytes32 id) internal view returns (uint256) {
        for (uint256 m = 0; m < 3; m++) {
            if (ids[m] == id) return m;
        }
        revert("unknown market");
    }

    function _actorIdx(address a) internal view returns (uint256) {
        for (uint256 i = 0; i < actors.length; i++) {
            if (actors[i] == a) return i;
        }
        return type(uint256).max;
    }

    function _count(uint256 i) internal {
        calls[i]++;
    }

    function _ok(uint256 i) internal {
        oks[i]++;
    }

    /// @dev Forge's recordLogs keeps the logs a reverted call emitted (and those of a call undone by
    ///      revertToState). Every catch of a protocol call drops them before its _post, which must
    ///      book only what the chain kept.
    function _dropLogs() internal {
        vm.getRecordedLogs();
    }

    function _rev(uint256, bytes memory err) internal {
        _dropLogs();
        bytes4 sel = err.length >= 4 ? bytes4(err) : bytes4(0);
        if (revCount[sel] == 0) revSeen.push(sel);
        revCount[sel]++;
        // A panic (arithmetic, division by zero, array bounds) is never an expected outcome
        if (sel == 0x4e487b71) _fail(string.concat("PANIC in protocol call ", _hex(err)));
    }

    function _fail(string memory s) internal {
        if (failCount == 0) firstFailure = s;
        failCount++;
        if (failures.length < 20) failures.push(s);
    }

    /// @dev LIVENESS: a booked funding surplus must be sweepable while withdrawals are open. Known
    ///      finding (test/invariant/regressions/SweepSurplusAfterSocialization.t.sol): once the share
    ///      index is below RAY, the clearing house is credited `amount` (shares rounded down) and then
    ///      debited `amount`, so the sweep reverts "CV: insufficient balance". Counted, not failed, so
    ///      the campaign keeps looking for other failures; any other revert is a failure.
    /// @dev At 1dbb6cc (change 2) the sweep sends the surplus with withdrawWithin(address(0), ...): no
    ///      balance is credited or checked, so it must not revert (it reverted at f9551fb once the
    ///      index fell below RAY; test/invariant/regressions/SweepSurplusAfterSocialization.t.sol).
    function _sweepReverted(uint256, bytes memory err) internal {
        _dropLogs();
        _fail(string.concat("LIVENESS: sweepFundingSurplus reverted ", _hex(err)));
    }

    function _sqrt(uint256 a) internal pure returns (uint256 r) {
        if (a == 0) return 0;
        r = a;
        uint256 k = a / 2 + 1;
        while (k < r) {
            r = k;
            k = (a / k + k) / 2;
        }
    }

    function _hex(bytes memory b) internal pure returns (string memory) {
        if (b.length > 68) {
            bytes memory head = new bytes(68);
            for (uint256 i = 0; i < 68; i++) head[i] = b[i];
            return vm.toString(head);
        }
        return vm.toString(b);
    }

    function _rawHole(address tk) internal view returns (int128) {
        bytes32 slot = keccak256(abi.encode(tk, uint256(32)));
        return int128(uint128(uint256(vm.load(address(ch), slot)) >> 128));
    }
}
