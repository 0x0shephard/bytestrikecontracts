// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Round19DebtSettlementBase} from "./AuditFixesPart2Round19_1.t.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";
import {vAMM} from "../src/vAMM.sol";

/// @notice Finding 1, hardening around a debtor's exits. Funding that the empty balance of an account
///         in liquidation debt cannot pay does not make its position liquidatable while it is
///         within a grace amount (a tenth of maintenance margin), so dust or a block at a premium
///         takes neither its close on the pool nor its settlement at the index from it. Above the
///         grace a keeper acts: its liquidation settles the position at the index unless the
///         pool's fill, less the penalty, pays more than the index, and then it runs on the pool.
///         Nobody else can start the settlement. A close that clears the debt pays the funding debt of the
///         account's other positions first. The settlement goes through with funding debt on one
///         or several positions and a larger sibling; the backstop's side does not fail for what
///         its position lost, paid or is marked at; the settlement waits for a pending index
///         commit; it never moves more than the debt needs; and a reduction on a zero-fee market
///         keeps owed penalty shares covered.
///         Every test runs for a debtor long and a debtor short (the two contracts at the end).
abstract contract Round20SettlementHardening is Round19DebtSettlementBase {
    uint128 internal constant NUDGE = 1e18;
    uint256 internal constant RECOVERED_OFFSET = 1e30;
    address internal arb;
    address internal arbTwo;
    address internal erin;
    address internal frank;

    function setUp() public virtual override {
        super.setUp();
        // an arbitrageur with no earlier position, who trades B's mark to the index
        arb = makeAddr("arb");
        _fundAndDeposit(arb, 500_000e6);
        arbTwo = makeAddr("arbTwo");
        _fundAndDeposit(arbTwo, 500_000e6);
    }

    /// @dev What the fund and the router have recovered of liquidation debt. Since the fund also
    ///      advances unpaid funding into the vault (ClearingHouse.fundingAdvances) and is repaid it into
    ///      the same vault balance, the advances still outstanding are counted and everything the fund
    ///      has paid out is taken off: an advance and its repayment then leave the sum unchanged. The
    ///      tests read it around steps in which the fund pays out nothing but such advances.
    function _recovered() internal view returns (uint256) {
        address[5] memory who = [alice, erin, frank, vm.addr(uint256(keccak256(abi.encodePacked("gina")))), backstop];
        bytes32[3] memory markets = [MARKET_A, MARKET_B, MARKET_C];
        uint256 outstanding;
        for (uint256 i; i < who.length; i++) {
            for (uint256 j; j < markets.length; j++) {
                (uint256 units,) = clearingHouse.fundingAdvances(who[i], markets[j]);
                outstanding += units;
            }
        }
        return _balance(address(insuranceFund)) + _balance(address(feeRouter)) + outstanding
            + RECOVERED_OFFSET - insuranceFund.totalPaid();
    }

    function _debtOf(address who) internal view returns (uint256) {
        (uint256 insurance, uint256 penalty,) = clearingHouse.liquidationDebts(who, address(usdc));
        return insurance + penalty;
    }

    function _absSize(address who) internal view returns (uint256) {
        int256 size = _signedSize(who);
        return uint256(size >= 0 ? size : -size);
    }

    // B's index `bps` against alice's side (lower for a long, higher for a short), mark traded to it
    function _priceAgainst(uint256 bps) internal pure returns (uint256) {
        return _aliceLong() ? _indexB() * (10_000 - bps) / 10_000 : _indexB() * (10_000 + bps) / 10_000;
    }

    function _setIndexB(uint256 price, uint256 nonce, bool byOwner) internal {
        vm.startPrank(byOwner ? admin : publisher);
        _commitReveal(cuB, ASSET_B, price, bytes32(nonce));
        vm.stopPrank();
        _tradeMarkTo(arb, MARKET_B, price);
    }

    // a second account trades one base against alice's side for one block and closes it again: the
    // mark stands 2 bps on the paying side of the index for 12 seconds
    function _nudgeAndWait() internal {
        vm.prank(dave);
        clearingHouse.openPosition(MARKET_B, _aliceLong(), NUDGE, 0, block.timestamp);
        vm.warp(vm.getBlockTimestamp() + 12);
        vm.prank(dave);
        clearingHouse.closePosition(MARKET_B, NUDGE, 0, block.timestamp);
    }

    // another account like alice: an A long and a B position entered better than the index
    function _newDebtor(string memory name) internal returns (address who) {
        who = makeAddr(name);
        _fundAndDeposit(who, 700e6);
        _moveMark(MARKET_B, _markOff(-1_000));
        vm.startPrank(who);
        clearingHouse.openPosition(MARKET_A, true, SIZE_A, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, _aliceLong(), 300e18, 0, block.timestamp);
        vm.stopPrank();
        _moveMark(MARKET_B, _indexB());
    }

    function _settleAs(address who) internal {
        vm.prank(who);
        clearingHouse.settleDebtFromPosition(MARKET_B);
    }

    // the backstop's B position holds at least its initial margin at `index` and cannot be liquidated
    function _assertBackstopSound(uint256 index) internal view {
        IClearingHouse.PositionView memory held = clearingHouse.getPosition(backstop, MARKET_B);
        uint256 size = uint256(held.size >= 0 ? held.size : -held.size);
        int256 loss = (int256(index) - int256(held.entryPriceX18)) * held.size / 1e18;
        if (loss > 0) loss = 0;
        assertGe(int256(held.margin) + loss, int256(size * index / 1e18 * IMR_BPS / 10_000), "backstop under initial margin");
        assertFalse(clearingHouse.isLiquidatable(backstop, MARKET_B), "backstop liquidatable");
    }

    // ---------------------------------------------------------------- funding against the debtor

    bytes32 internal constant MARKET_C = keccak256("C-PERP");
    uint256 internal constant INDEX_C = 112e18;
    bytes4 internal constant NOT_LIQUIDATABLE = bytes4(keccak256("NotLiquidatable()"));
    vAMM internal vammC;

    // market C (index 100, 10,000 base reserve, 10 bps fee, same quote token, fund and router) with
    // a margined short on the other side; alice deposits `deposit`, opens a C long of `size`, and
    // C's index then rises 12% with its mark traded to `markBps` of it
    function _openC(uint128 size, uint256 deposit, uint256 markBps) internal {
        vm.startPrank(admin);
        CuOracle cuC = new CuOracle(admin, 1);
        cuC.registerAsset(MARKET_C);
        _commitReveal(cuC, MARKET_C, 100e18, bytes32(uint256(1)));
        CuOracleAdapter oracleC = new CuOracleAdapter(address(cuC), MARKET_C, 0);
        vammC = _newVamm(address(oracleC), 100e18, 10_000e18);
        _list(MARKET_C, vammC, address(oracleC), 10);
        vm.stopPrank();
        address fred = makeAddr("fred");
        _fundAndDeposit(fred, 10_000e6);
        vm.startPrank(fred);
        clearingHouse.openPosition(MARKET_C, false, 20e18, 0, block.timestamp);
        clearingHouse.addMargin(MARKET_C, 1_000e18);
        vm.stopPrank();
        _fundAndDeposit(alice, deposit);
        vm.prank(alice);
        clearingHouse.openPosition(MARKET_C, true, size, 0, block.timestamp);
        vm.startPrank(admin);
        _commitReveal(cuC, MARKET_C, INDEX_C, bytes32(uint256(2)));
        vm.stopPrank();
        (uint256 x, uint256 y) = vammC.getReserves();
        uint256 xTarget = _sqrt((x * y / (INDEX_C * markBps / 10_000)) * 1e18);
        vm.prank(arb);
        clearingHouse.openPosition(MARKET_C, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0, block.timestamp);
    }

    function _fundingDebt(bytes32 marketId) internal view returns (uint256) {
        return clearingHouse.getPosition(alice, marketId).fundingDebt;
    }

    // time passes with funding accrued and settled for alice's B position every hour at most
    function _hold(uint256 secs) internal {
        while (secs != 0) {
            uint256 step = secs > 1 hours ? 1 hours : secs;
            vm.warp(vm.getBlockTimestamp() + step);
            clearingHouse.settleFunding(MARKET_B, alice);
            secs -= step;
        }
    }

    // with an empty balance alice's B margin has nothing behind it: her equity is the position's
    // profit at the index less the funding debt it carries
    function _coversMaintenance() internal view returns (bool) {
        IClearingHouse.PositionView memory p = clearingHouse.getPosition(alice, MARKET_B);
        uint256 size = uint256(p.size > 0 ? p.size : -p.size);
        int256 pnl = (int256(_indexB()) - int256(p.entryPriceX18)) * p.size / 1e18;
        uint256 notional = (size * _indexB() + 1e18 - 1) / 1e18;
        uint256 maintenance = (notional * MMR_BPS + 9_999) / 10_000;
        return pnl - int256(p.fundingDebt) >= int256(maintenance);
    }

    // the funding debt alice's B position may carry before it makes the position liquidatable: a
    // tenth of its maintenance margin
    function _grace() internal view returns (uint256) {
        uint256 notional = (_sizeB() * _indexB() + 1e18 - 1) / 1e18;
        return (notional * MMR_BPS + 9_999) / 10_000 / clearingHouse.DEBTOR_FUNDING_GRACE_DIVISOR();
    }

    function _keeperHolds() internal view returns (uint256) {
        return _balance(liquidator) + usdc.balanceOf(liquidator);
    }

    // the keeper liquidates alice's B position; returns whether the pool traded
    function _keeperLiquidates() internal returns (bool traded) {
        (uint256 x,) = vammB.getReserves();
        uint128 left = uint128(_sizeB());
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_B, left, 0);
        (uint256 x1,) = vammB.getReserves();
        traded = x1 != x;
    }

    // alice's position in `marketId` is not liquidatable, the keeper's liquidation of it reverts,
    // and nobody but alice can settle her debt out of it
    function _assertOnlyTheDebtorActs(bytes32 marketId) internal {
        assertFalse(clearingHouse.isLiquidatable(alice, marketId), "debtor's position liquidatable");
        int256 size = clearingHouse.getPosition(alice, marketId).size;
        vm.prank(liquidator);
        vm.expectRevert(NOT_LIQUIDATABLE);
        clearingHouse.liquidate(alice, marketId, uint128(uint256(size > 0 ? size : -size)), 0);
        address[4] memory callers = [liquidator, keeper, dave, backstop];
        for (uint256 i; i < 4; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes4(keccak256(bytes(i == 3 ? "InvalidBackstop()" : "NoLiquidationDebt()"))));
            clearingHouse.settleDebtFromPosition(marketId);
        }
    }

    // The liquidation that left alice in debt took her whole balance, so the first funding her B
    // position owes cannot be paid. That alone no longer makes the position liquidatable: a second
    // account's one-base trade for one block leaves a funding debt, and the keeper has nothing to
    // liquidate, her close on the pool still repays the debt in full, and so does her settlement.
    function test_FundingDebtAloneDoesNotMakeADebtorsPositionLiquidatable() public {
        uint256 debt = _createDebtAt(_aliceLong() ? 1_300e18 : 700e18);
        uint256 recoveredBefore = _recovered();
        uint256 snap = vm.snapshotState();
        vm.warp(vm.getBlockTimestamp() + 12);
        _settle();
        uint256 keptPlain = _sizeB();
        vm.revertToState(snap);

        _nudgeAndWait();
        clearingHouse.settleFunding(MARKET_B, alice);
        uint256 fundingDebt = _fundingDebt(MARKET_B);
        assertGt(fundingDebt, 0, "no funding debt");
        assertEq(_balance(alice), 0, "debtor has a balance");
        _assertOnlyTheDebtorActs(MARKET_B);

        snap = vm.snapshotState();
        _aliceCloses(SIZE_B);
        assertEq(_debt(), 0, "close left debt");
        assertEq(_recovered() - recoveredBefore, debt, "close did not recover the debt");
        vm.revertToState(snap);

        _settle();
        assertEq(_debt(), 0, "settlement left debt");
        assertEq(_recovered() - recoveredBefore, debt, "debt not recovered in full");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "remainder liquidatable");
        assertEq(_fundingDebt(MARKET_B), 0, "funding debt left");
        assertGt(_sizeB(), 0);
        assertApproxEqRel(_sizeB(), keptPlain, 0.02e18, "kept much less than without the funding");
        assertLe(_free(alice), 4 + fundingDebt / 1e12 * 10_000 / 9_900, "settlement left the debtor more than that");
    }

    // alice's B profit at the index in token units, 0 once the position is gone
    function _worthAtIndex() internal view returns (uint256) {
        return _sizeB() == 0 ? 0 : _profitAtIndex();
    }

    // B's mark stands `premiumBps` better than the index for alice, so her position pays funding
    // from the first second. Within the grace amount (a block and twenty minutes later) the position
    // is not liquidatable and only she can act on it; while `closeRepaysFor` has not passed her
    // close on the pool, with no deposit, repays the debt in full and leaves her the premium; and
    // her settlement at the index goes through. Past the grace (`late` later) the position is
    // liquidatable like anyone's with unpaid funding: her settlement still works, and the keeper's
    // liquidation runs on the pool if its fill pays more than the index (`onPool`) and settles at
    // the index if not. Either way the fund is left no less than the index settlement recovers.
    function _standingPremium(uint256 gapA, int256 premiumBps, uint256 closeRepaysFor, uint256 late, bool onPool)
        internal
    {
        uint256 debt = _createDebtAt(gapA);
        _moveMark(MARKET_B, _markOff(premiumBps));
        uint256 recoveredBefore = _recovered();
        uint256[3] memory waits = [uint256(12), 20 minutes, late];
        for (uint256 i; i < 3; i++) {
            uint256 snap = vm.snapshotState();
            _hold(waits[i]);
            uint256 fundingDebt = _fundingDebt(MARKET_B);
            assertGt(fundingDebt, 0, "no funding debt");
            assertEq(_balance(alice), 0, "debtor has a balance");
            assertTrue(_coversMaintenance(), "fixture: equity under maintenance");
            uint256 worth = _profitAtIndex();
            if (i < 2) {
                assertLe(fundingDebt, _grace(), "fixture: funding debt over the grace");
                _assertOnlyTheDebtorActs(MARKET_B);
            } else {
                assertGt(fundingDebt, _grace(), "fixture: funding debt within the grace");
                assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "not liquidatable past the grace");
                vm.prank(alice);
                vm.expectRevert(bytes4(keccak256("PositionLiquidatable()")));
                clearingHouse.closePosition(MARKET_B, SIZE_B, 0, block.timestamp);
                vm.prank(dave);
                vm.expectRevert(bytes4(keccak256("NoLiquidationDebt()")));
                clearingHouse.settleDebtFromPosition(MARKET_B);
                uint256 inner = vm.snapshotState();
                uint256 keeperBefore = _keeperHolds();
                assertEq(_keeperLiquidates(), onPool, "keeper's liquidation took the other branch");
                if (onPool) {
                    assertEq(_signedSize(backstop), 0, "settled at the index though the pool pays more");
                    assertGt(_keeperHolds(), keeperBefore, "keeper not paid");
                } else {
                    assertEq(_keeperHolds(), keeperBefore, "keeper was paid");
                }
                clearingHouse.recoupLiquidationDebt(alice, address(usdc));
                uint256 got = _recovered() - recoveredBefore + _worthAtIndex();
                emit log_named_uint("keeper's call: recovered and still held at the index, units", got);
                assertGe(
                    got + fundingDebt / 1e12 + 4,
                    worth < debt ? worth : debt,
                    "keeper's call left the fund less than the index"
                );
                vm.revertToState(inner);
            }

            if (waits[i] <= closeRepaysFor) {
                uint256 inner = vm.snapshotState();
                _aliceCloses(SIZE_B);
                assertEq(_debt(), 0, "close left debt");
                assertEq(_recovered() - recoveredBefore, debt, "close did not recover the debt");
                emit log_named_uint("close on the pool leaves the debtor, units", _balance(alice));
                vm.revertToState(inner);
            }

            _settle();
            uint256 recovered = _recovered() - recoveredBefore;
            if (_debt() == 0) {
                assertEq(recovered, debt, "settlement did not recover the debt");
            } else {
                assertEq(_sizeB(), 0, "debt left with a position still held");
                assertGe(recovered + fundingDebt / 1e12 + 4, worth, "settlement recovered less than the position's worth");
            }
            if (_sizeB() != 0) {
                assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "remainder liquidatable");
                assertEq(_fundingDebt(MARKET_B), 0, "funding debt left");
            }
            vm.revertToState(snap);
        }
    }

    // the three states of the review: A gapped to 250 and to 500 with B a quarter over the index,
    // where the pool pays more than the index even for the whole position, and A gapped to 650
    // with B a tenth over it, where selling a long of this size into the pool does not and buying
    // a short back still does (for the long her close leaves her little over the debt, and twenty
    // minutes of funding use that up: the settlement is then her exit, and the keeper's call past
    // the grace settles at the index too)
    function test_DebtorKeepsHerExitsAtAQuarterPremium() public {
        _standingPremium(250e18, 2_500, 20 minutes, 1 hours, true);
    }

    function test_DebtorKeepsHerExitsAtAQuarterPremiumWithASmallerDebt() public {
        _standingPremium(500e18, 2_500, 20 minutes, 1 hours, true);
    }

    function test_DebtorKeepsHerExitsAtATenthPremium() public {
        _standingPremium(650e18, 1_000, 12, 2 hours, !_aliceLong());
    }

    // The grace is exact. With the mark a quarter over the index the funding debt grows every five
    // minutes; the position is liquidatable from the first step it exceeds a tenth of maintenance
    // margin, with its profit at the index still covering maintenance many times. From then:
    // at that premium the pool pays more than the index and the keeper's liquidation trades on it,
    // commit pending or not; with the mark back near the index, a little under it or a little over
    // it, the same call settles at the index, with no trade on the pool, no penalty and nothing for
    // the keeper, and reverts while a commit waits for its reveal. A second account trading ahead
    // of the keeper's call in either direction pays for its round trip.
    function test_PastTheGraceAKeeperSettlesAtTheIndexOrLiquidatesOnThePool() public {
        _createDebtAt(1_000e18);
        _moveMark(MARKET_B, _markOff(2_500));
        bool reached;
        for (uint256 step; step < 24 && !reached; step++) {
            _hold(5 minutes);
            assertTrue(_coversMaintenance(), "fixture: equity under maintenance");
            reached = _fundingDebt(MARKET_B) > _grace();
            assertEq(clearingHouse.isLiquidatable(alice, MARKET_B), reached, "liquidatable state is not the grace bound");
            if (!reached) _assertOnlyTheDebtorActs(MARKET_B);
        }
        assertTrue(reached, "fixture: funding debt never passed the grace");
        bytes32 commit = keccak256(abi.encodePacked(_indexB(), bytes32(uint256(77))));

        // the pool pays more than the index: the pool, also during a commit window
        uint256 snap = vm.snapshotState();
        uint256 keeperBefore = _keeperHolds();
        assertTrue(_keeperLiquidates(), "liquidation did not trade on the pool");
        assertGt(_keeperHolds(), keeperBefore, "keeper not paid");
        assertEq(_signedSize(backstop), 0, "settled at the index though the pool pays more");
        vm.revertToState(snap);
        vm.prank(publisher);
        cuB.commitPrice(ASSET_B, commit);
        assertTrue(_keeperLiquidates(), "liquidation did not trade on the pool during a commit window");
        vm.revertToState(snap);

        // the market comes back to just under the index
        _tradeMarkTo(arbTwo, MARKET_B, _markOff(-1));
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "no longer liquidatable");
        snap = vm.snapshotState();
        vm.prank(publisher);
        cuB.commitPrice(ASSET_B, commit);
        vm.prank(liquidator);
        vm.expectRevert(bytes4(keccak256("IndexUpdatePending()")));
        clearingHouse.liquidate(alice, MARKET_B, SIZE_B, 0);
        vm.revertToState(snap);

        // with the mark a little over the index the fill would still pay no more than the index:
        // the call settles
        uint256 daveBefore = _balance(dave);
        _tradeMarkTo(arb, MARKET_B, _markOff(100));
        assertFalse(_keeperLiquidates(), "liquidation traded on the pool at a small premium");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "still liquidatable");
        vm.revertToState(snap);

        // a second account buys the mark up ahead of the keeper: the fill of a position this size
        // still averages under the index plus the penalty, the call settles, and the buyer sells
        // back into its own impact
        vm.prank(dave);
        clearingHouse.openPosition(MARKET_B, _aliceLong(), 200e18, 0, block.timestamp);
        assertFalse(_keeperLiquidates(), "second account sent the liquidation to the pool");
        _daveCloses();
        assertLt(_balance(dave), daveBefore, "second account gained by buying ahead");
        vm.revertToState(snap);

        // a second account sells ahead of the keeper, as it would around a liquidation's fill: the
        // call settles at the index and there is no fill
        uint256 debt = _debt();
        uint256 recoveredBefore = _recovered();
        _davePushes(74e18);
        keeperBefore = _keeperHolds();
        vm.expectEmit(true, true, true, false, address(clearingHouse));
        emit IClearingHouse.DebtSettledFromPosition(alice, MARKET_B, backstop, 0, 0);
        assertFalse(_keeperLiquidates(), "liquidation traded on the pool");
        assertEq(_keeperHolds(), keeperBefore, "keeper was paid");
        assertEq(_debt(), 0, "debt left");
        assertEq(_recovered() - recoveredBefore, debt, "recovery is not the debt");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "still liquidatable");
        assertEq(_fundingDebt(MARKET_B), 0, "funding debt left");
        assertEq(clearingHouse.getPosition(alice, MARKET_B).liquidationPenaltyCharged, 0, "penalty charged");
        assertGt(_sizeB(), 0, "debtor kept nothing");
        uint128 left = uint128(_sizeB());
        vm.prank(liquidator);
        vm.expectRevert(NOT_LIQUIDATABLE);
        clearingHouse.liquidate(alice, MARKET_B, left, 0);
        _daveCloses();
        assertLt(_balance(dave), daveBefore, "second account did not pay for its trades");
    }

    // A debtor whose debt is larger than all her position gives has no reason to come back. The
    // mark stands `premiumBps` over the index and she does nothing. The keeper acts within ten
    // minutes of her funding debt passing the grace, on the pool where it pays more than the index
    // (`onPool`) and at the index otherwise: what the fund recovers, with what the position still
    // held is worth at the index, is short of what her settlement would have recovered on the first
    // day by no more than the grace and those ten minutes of funding.
    function _inactiveDebtor(int256 premiumBps, uint256 hrs, bool onPool) internal {
        _createDebtAt(250e18);
        _tradeMarkTo(arb, MARKET_B, _markOff(premiumBps));
        uint256 recoveredBefore = _recovered();
        vm.warp(vm.getBlockTimestamp() + 12);
        uint256 snap = vm.snapshotState();
        _settle();
        uint256 dayOne = _recovered() - recoveredBefore;
        vm.revertToState(snap);

        uint256 keeperBefore = _keeperHolds();
        uint256 grace = _grace() / 1e12;
        uint256 calls;
        for (uint256 i; i < hrs * 6 && _sizeB() != 0; i++) {
            if (i % 36 == 35) {
                // the publisher's heartbeat: the same price again
                vm.startPrank(publisher);
                _commitReveal(cuB, ASSET_B, _indexB(), bytes32(1_000 + i));
                vm.stopPrank();
            }
            _hold(10 minutes);
            if (clearingHouse.isLiquidatable(alice, MARKET_B)) {
                assertEq(_keeperLiquidates(), onPool, "keeper's liquidation took the other branch");
                clearingHouse.recoupLiquidationDebt(alice, address(usdc));
                calls++;
            }
        }
        uint256 late = _recovered() - recoveredBefore;
        emit log_named_uint("day one, her settlement: recovered units", dayOne);
        emit log_named_uint("keeper calls", calls);
        emit log_named_uint("keeper incentive units", _keeperHolds() - keeperBefore);
        emit log_named_uint("after the wait: recovered units", late);
        emit log_named_uint("after the wait: base still held", _sizeB());
        emit log_named_uint("after the wait: its profit at the index, units", _worthAtIndex());
        emit log_named_uint("grace, units", grace);
        assertGt(calls, 0, "keeper never acted");
        assertGe(late + _worthAtIndex() + grace * 3 / 2, dayOne, "recovery fell short of day one by more than the grace");
    }

    function test_InactiveDebtorAtAQuarterPremiumIsRecoveredByTheKeeper() public {
        _inactiveDebtor(2_500, 20, true);
    }

    function test_InactiveDebtorAtAFivePercentPremiumIsRecoveredByTheKeeper() public {
        _inactiveDebtor(500, 80, false);
    }

    // the same debtor after forty minutes at a premium, the mark then back at `backBps` under the
    // index: the keeper's call settles at the index and the fund recovers day one's amount less at
    // most the funding the position was allowed to run up before the keeper could act
    function _inactiveDebtorMarkBack(int256 backBps) internal {
        _createDebtAt(250e18);
        _tradeMarkTo(arb, MARKET_B, _markOff(2_500));
        uint256 recoveredBefore = _recovered();
        vm.warp(vm.getBlockTimestamp() + 12);
        uint256 snap = vm.snapshotState();
        _settle();
        uint256 dayOne = _recovered() - recoveredBefore;
        vm.revertToState(snap);

        for (uint256 i; i < 4; i++) _hold(10 minutes);
        uint256 fundingDebt = _fundingDebt(MARKET_B) / 1e12;
        _tradeMarkTo(arbTwo, MARKET_B, _markOff(-backBps));
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "not liquidatable");
        uint256 keeperBefore = _keeperHolds();
        assertFalse(_keeperLiquidates(), "liquidation traded on the pool");
        assertEq(_keeperHolds(), keeperBefore, "keeper was paid");
        assertEq(_sizeB(), 0, "position worth less than the debt did not move whole");
        uint256 late = _recovered() - recoveredBefore;
        emit log_named_uint("day one, her settlement: recovered units", dayOne);
        emit log_named_uint("funding debt when the keeper acted, units", fundingDebt);
        emit log_named_uint("keeper's settlement: recovered units", late);
        assertGe(late + fundingDebt + 4, dayOne, "recovery fell short of day one by more than the funding debt");
        assertLe(fundingDebt, 2 * _graceAtFullSize() / 1e12, "fixture: keeper acted long after the grace");
    }

    function _graceAtFullSize() internal view returns (uint256) {
        uint256 notional = (uint256(SIZE_B) * _indexB() + 1e18 - 1) / 1e18;
        return (notional * MMR_BPS + 9_999) / 10_000 / clearingHouse.DEBTOR_FUNDING_GRACE_DIVISOR();
    }

    function test_InactiveDebtorIsSettledAtTheIndexOnceTheMarkIsBackAtIt() public {
        _inactiveDebtorMarkBack(1);
    }

    function test_InactiveDebtorIsSettledAtTheIndexWithTheMarkUnderIt() public {
        _inactiveDebtorMarkBack(200);
    }

    // ---------------------------------------------------------------- the keeper's size and limit

    // alice in debt at `gapA`, B's mark `premiumBps` over the index until her funding debt is past
    // the grace
    function _pastTheGrace(uint256 gapA, int256 premiumBps) internal returns (uint256 debt) {
        debt = _createDebtAt(gapA);
        _tradeMarkTo(arb, MARKET_B, _markOff(premiumBps));
        for (uint256 i; i < 200 && !clearingHouse.isLiquidatable(alice, MARKET_B); i++) _hold(10 minutes);
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "not liquidatable");
    }

    function _keeperCall(uint128 size, uint256 limit) internal returns (bool traded) {
        (uint256 x,) = vammB.getReserves();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_B, size, limit);
        (uint256 x1,) = vammB.getReserves();
        traded = x1 != x;
        clearingHouse.recoupLiquidationDebt(alice, address(usdc));
    }

    // The size a keeper asks for does not choose the branch. The debt is larger than the position
    // gives, the mark stands at a premium at which the pool's fill of the whole position pays no
    // more than the index (or, for the short at a tenth, does). Where it pays no more, a call for a
    // fortieth of the position settles exactly as a call for all of it does, unpaid, and there is
    // nothing left to call for; where it pays more, a call for a part is refused and only the whole
    // position can go to the pool. A keeper cannot take paid small fills that cure the position
    // and repay nothing.
    function _smallKeeperCalls(int256 premiumBps) internal {
        _pastTheGrace(250e18, premiumBps);
        uint256 recoveredBefore = _recovered();
        uint256 keeperBefore = _keeperHolds();
        uint256 snap = vm.snapshotState();
        bool onPool = _keeperCall(SIZE_B, 0);
        uint256 whole = _recovered() - recoveredBefore;
        emit log_named_uint("whole call: recovered units", whole);
        emit log_named_uint("whole call: keeper paid units", _keeperHolds() - keeperBefore);
        vm.revertToState(snap);

        if (onPool) {
            vm.prank(liquidator);
            vm.expectRevert(bytes4(keccak256("InvalidSize()")));
            clearingHouse.liquidate(alice, MARKET_B, 20e18, 0);
            return;
        }
        assertFalse(_keeperCall(20e18, 0), "small call traded on the pool");
        assertEq(_recovered() - recoveredBefore, whole, "small call recovered something else");
        assertEq(_keeperHolds(), keeperBefore, "keeper was paid");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "still liquidatable");
        if (_sizeB() != 0) {
            vm.prank(liquidator);
            vm.expectRevert(NOT_LIQUIDATABLE);
            clearingHouse.liquidate(alice, MARKET_B, uint128(_sizeB()), 0);
        }
    }

    function test_KeepersSizeDoesNotChooseTheBranchAtAFivePercentPremium() public {
        _smallKeeperCalls(500);
    }

    function test_KeepersSizeDoesNotChooseTheBranchAtATenthPremium() public {
        _smallKeeperCalls(1_000);
    }

    // where the pool pays more a debtor's position goes to it whole or not at all
    function test_DebtorsPositionIsLiquidatedOnThePoolOnlyWhole() public {
        _pastTheGrace(250e18, 2_500);
        vm.prank(liquidator);
        vm.expectRevert(bytes4(keccak256("InvalidSize()")));
        clearingHouse.liquidate(alice, MARKET_B, 20e18, 0);
        assertTrue(_keeperCall(SIZE_B, 0), "whole call did not trade on the pool");
        assertEq(_sizeB(), 0, "pool branch left a part");
    }

    // A debtor's position with no profit at the index has nothing a settlement would collect: it
    // is liquidated on the pool as any account's is, in parts too.
    function test_DebtorsPositionAtALossIsLiquidatedInParts() public {
        _createDebtAt(700e18);
        uint256 price;
        IClearingHouse.PositionView memory p = clearingHouse.getPosition(alice, MARKET_B);
        for (uint256 bps = 1_000; bps <= 6_000; bps += 250) {
            price = _aliceLong() ? RAISED_B * (10_000 - bps) / 10_000 : LOWERED_B * (10_000 + bps) / 10_000;
            vm.startPrank(admin);
            _commitReveal(cuB, ASSET_B, price, bytes32(bps));
            vm.stopPrank();
            if (clearingHouse.isLiquidatable(alice, MARKET_B) && (int256(price) - int256(p.entryPriceX18)) * p.size < 0) break;
        }
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B not liquidatable");
        assertLt((int256(price) - int256(p.entryPriceX18)) * p.size, 0, "B still in profit at the index");
        _tradeMarkTo(arbTwo, MARKET_B, price);

        uint256 keeperBefore = _keeperHolds();
        assertTrue(_keeperCall(SIZE_B / 8, 0), "part did not trade on the pool");
        assertGt(_keeperHolds(), keeperBefore, "keeper not paid");
        assertEq(_signedSize(backstop), 0, "liquidation settled at the index");
        assertGt(_sizeB(), 0, "nothing left of the position");
    }

    // runs on the pool, which pays more than the index: with the smaller debt it is repaid in full
    // and she keeps a surplus. A second account that sells in front of the keeper's transaction
    // lowers the pool's price until the whole fill would pay no more than the index. A keeper that
    // passed an amountLimit, as one that quoted the pool does, is not switched to the index: the
    // call reverts, the seller buys back at its own cost, and the next call collects on the pool
    // what the first would have. Only a call with no limit takes whichever branch the pool gives.
    function _sellingAhead(uint256 gapA, bool repaysInFull) internal {
        uint256 debt = _pastTheGrace(gapA, 2_000);
        uint256 recoveredBefore = _recovered();
        // the keeper's quote: no worse than the index plus the penalty
        uint256 limit = uint256(SIZE_B) * _indexB() / 1e18 * (_aliceLong() ? 10_200 : 9_800) / 10_000;
        uint256 snap = vm.snapshotState();

        assertTrue(_keeperCall(SIZE_B, 0), "keeper alone, no limit: no trade on the pool");
        uint256 onPool = _recovered() - recoveredBefore;
        vm.revertToState(snap);
        assertTrue(_keeperCall(SIZE_B, limit), "keeper alone: no trade on the pool");
        assertEq(_recovered() - recoveredBefore, onPool, "the limit changed the recovery");
        emit log_named_uint("keeper alone: recovered units", onPool);
        emit log_named_uint("keeper alone: alice balance, units", _balance(alice));
        assertEq(_sizeB(), 0);
        if (repaysInFull) {
            assertEq(_debt(), 0, "pool did not repay the debt");
            assertEq(onPool, debt);
            assertGt(_balance(alice), 100e6, "debtor kept no surplus");
        }
        vm.revertToState(snap);

        // the smallest sale ahead that turns a call with no limit into a settlement
        uint128 daveSize;
        for (uint128 size = 25e18; size <= 1_000e18 && daveSize == 0; size += 25e18) {
            uint256 inner = vm.snapshotState();
            _davePushes(size);
            if (!_keeperCall(SIZE_B, 0)) daveSize = size;
            vm.revertToState(inner);
        }
        assertGt(daveSize, 0, "fixture: no sale selects the settlement");
        emit log_named_uint("second account sells ahead, base", daveSize / 1e18);

        uint256 daveBefore = _balance(dave);
        _davePushes(daveSize);
        vm.prank(liquidator);
        vm.expectRevert(bytes4(keccak256("PoolExpected()")));
        clearingHouse.liquidate(alice, MARKET_B, SIZE_B, limit);
        assertEq(_signedSize(backstop), 0, "settled at the index");
        _daveCloses();
        assertLt(_balance(dave), daveBefore, "second account did not pay for its trades");
        assertTrue(_keeperCall(SIZE_B, limit), "retry: no trade on the pool");
        assertApproxEqAbs(_recovered() - recoveredBefore, onPool, 1e4, "retry recovered something else");
        vm.revertToState(snap);

        // with no limit the same sale makes the call settle: the fund gets the position's value at
        // the index, and what the pool would have paid over it stays in the position the backstop
        // account, the protocol's own, now holds
        _davePushes(daveSize);
        assertFalse(_keeperCall(SIZE_B, 0), "no limit: traded on the pool");
        emit log_named_uint("no limit, sale ahead: recovered units", _recovered() - recoveredBefore);
        assertEq(_signedSize(backstop), _aliceLong() ? int256(uint256(SIZE_B)) - int256(_sizeB()) : int256(_sizeB()) - int256(uint256(SIZE_B)));
    }

    function test_SaleAheadCannotSwitchAKeeperWithALimitToTheIndex() public {
        _sellingAhead(250e18, false);
    }

    function test_SaleAheadCannotSwitchAKeeperWithALimitToTheIndexDebtRepaidInFull() public {
        _sellingAhead(700e18, true);
    }

    // a debtor with two positions through the keeper's call: B is past the grace with the mark back
    // just under the index, the call settles the needed part of B, the debt is cleared, and neither
    // position is liquidatable or changed beyond that part
    function test_KeeperSettlesADebtorWithTwoPositions() public {
        _openC(5e18, 60e6, 10_000);
        uint256 debt = _pastTheGrace(1_000e18, 2_500);
        uint256 recoveredBefore = _recovered();
        _tradeMarkTo(arbTwo, MARKET_B, _markOff(-1));
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "no longer liquidatable");
        assertFalse(_keeperCall(SIZE_B, 0), "liquidation traded on the pool");
        assertEq(_debt(), 0, "debt left");
        assertEq(_recovered() - recoveredBefore, debt, "recovery is not the debt");
        assertGt(_sizeB(), 0, "B moved whole");
        assertEq(clearingHouse.getPosition(alice, MARKET_C).size, 5e18, "C changed");
        assertEq(_fundingDebt(MARKET_B) + _fundingDebt(MARKET_C), 0, "funding debt left");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B liquidatable");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_C), "C liquidatable");
    }

    // A debtor with two positions repays her debt by closing one of them on the pool. The funding
    // debt the other carries is paid out of the same proceeds, before the debt is collected, so
    // the close that ends her time as a debtor does not leave the other position liquidatable for
    // funding debt the grace had let it carry. First with the funding debt on B and C closed.
    function test_CloseThatClearsTheDebtPaysTheOtherPositionsFundingDebt() public {
        _openC(60e18, 700e6, 10_000);
        uint256 debt = _createDebtAt(500e18);
        uint256 recoveredBefore = _recovered();
        _tradeMarkTo(arb, MARKET_B, _markOff(2_500));
        _hold(20 minutes);
        _tradeMarkTo(arbTwo, MARKET_B, _indexB());
        clearingHouse.settleFunding(MARKET_B, alice);
        assertGt(_fundingDebt(MARKET_B), 1e18, "no funding debt on B");
        _assertOnlyTheDebtorActs(MARKET_B);

        vm.prank(alice);
        clearingHouse.closePosition(MARKET_C, 60e18, 0, block.timestamp);
        assertEq(_debt(), 0, "close left debt");
        assertEq(_recovered() - recoveredBefore, debt, "debt not recovered in full");
        assertEq(_fundingDebt(MARKET_B), 0, "B's funding debt not paid");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B liquidatable after the close");
        vm.prank(liquidator);
        vm.expectRevert(NOT_LIQUIDATABLE);
        clearingHouse.liquidate(alice, MARKET_B, SIZE_B, 0);
        _aliceCloses(SIZE_B);
        assertEq(_sizeB(), 0);
    }

    // then with the funding debt on C and B closed
    function test_CloseThatClearsTheDebtPaysTheOtherPositionsFundingDebtOtherOrder() public {
        _openC(5e18, 60e6, 10_100);
        uint256 debt = _createDebtAt(_aliceLong() ? 1_300e18 : 700e18);
        uint256 recoveredBefore = _recovered();
        _hold(20 minutes);
        assertGt(_fundingDebt(MARKET_C), 1e12, "no funding debt on C");
        _assertOnlyTheDebtorActs(MARKET_C);

        _aliceCloses(SIZE_B);
        assertEq(_debt(), 0, "close left debt");
        assertEq(_recovered() - recoveredBefore, debt, "debt not recovered in full");
        assertEq(_fundingDebt(MARKET_C), 0, "C's funding debt not paid");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_C), "C liquidatable after the close");
        vm.prank(alice);
        clearingHouse.closePosition(MARKET_C, 5e18, 0, block.timestamp);
    }

    // The state of the review: thirteen hours a quarter over the index leave B a funding debt
    // larger than its margin. That is past the grace, so B is liquidatable while she is still a
    // debtor, and her settlement out of C clears the debt and pays B's funding debt from the same
    // proceeds: B stays whole and is not liquidatable afterwards.
    function test_SettlementFromOnePositionPaysTheOthersFundingDebtPastTheGrace() public {
        _openC(60e18, 700e6, 10_000);
        _createDebtAt(500e18);
        _tradeMarkTo(arb, MARKET_B, _markOff(2_500));
        for (uint256 h; h < 13; h++) {
            if (h % 6 == 5) {
                vm.startPrank(publisher);
                _commitReveal(cuB, ASSET_B, _indexB(), bytes32(1_000 + h));
                vm.stopPrank();
            }
            _hold(1 hours);
        }
        _tradeMarkTo(arbTwo, MARKET_B, _indexB());
        clearingHouse.settleFunding(MARKET_B, alice);
        assertGt(_fundingDebt(MARKET_B), clearingHouse.getPosition(alice, MARKET_B).margin, "fixture: small funding debt");
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B not liquidatable past the grace");

        vm.prank(alice);
        clearingHouse.settleDebtFromPosition(MARKET_C);
        assertEq(_debt(), 0, "settlement left debt");
        assertEq(_fundingDebt(MARKET_B), 0, "B's funding debt not paid");
        assertEq(_sizeB(), SIZE_B, "B changed");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B liquidatable after the settlement");
    }

    // A debtor whose position falls under maintenance at the index is liquidatable as before. The
    // oracle's owner steps B's index against alice until it is, and the mark follows to just on
    // the worse side of the index. While the position still has a profit at the index, her own
    // settlement and the keeper's call both settle it at the index; once it has none, the
    // keeper's liquidation runs on the pool.
    function test_DebtorUnderMaintenanceAtTheIndex() public {
        _createDebtAt(700e18);
        uint256 recoveredBefore = _recovered();
        uint256 price;
        for (uint256 bps = 1_000; bps <= 4_000 && !clearingHouse.isLiquidatable(alice, MARKET_B); bps += 250) {
            price = _aliceLong() ? RAISED_B * (10_000 - bps) / 10_000 : LOWERED_B * (10_000 + bps) / 10_000;
            vm.startPrank(admin);
            _commitReveal(cuB, ASSET_B, price, bytes32(bps));
            vm.stopPrank();
        }
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B not liquidatable");
        _tradeMarkTo(arbTwo, MARKET_B, _aliceLong() ? price * 9_999 / 10_000 : price * 10_001 / 10_000);

        vm.prank(alice);
        vm.expectRevert(bytes4(keccak256("PositionLiquidatable()")));
        clearingHouse.closePosition(MARKET_B, SIZE_B, 0, block.timestamp);
        IClearingHouse.PositionView memory p = clearingHouse.getPosition(alice, MARKET_B);
        uint256 keeperBefore = _keeperHolds();
        if ((int256(price) - int256(p.entryPriceX18)) * p.size > 0) {
            uint256 snap = vm.snapshotState();
            _settle();
            uint256 own = _recovered() - recoveredBefore;
            assertGt(own, 0, "settlement recovered nothing");
            vm.revertToState(snap);
            assertFalse(_keeperLiquidates(), "liquidation traded on the pool");
            assertEq(_recovered() - recoveredBefore, own, "keeper's call recovered something else");
            assertEq(_keeperHolds(), keeperBefore, "keeper was paid");
            assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "still liquidatable");
        } else {
            vm.prank(alice);
            vm.expectRevert(bytes4(keccak256("NoProfitAtIndex()")));
            clearingHouse.settleDebtFromPosition(MARKET_B);
            assertTrue(_keeperLiquidates(), "liquidation did not trade on the pool");
            assertGt(_keeperHolds(), keeperBefore, "keeper not paid");
            assertEq(_signedSize(backstop), 0, "liquidation settled at the index");
        }
    }

    // Nothing changes for an account that owes no liquidation debt. A's index gaps less, alice's A
    // long is liquidated out of her own balance and no debt arises. Funding at the same premium
    // then uses up what she has left, and from the first funding debt her B position is
    // liquidatable, though its profit at the index covers maintenance many times: the rule every
    // other account is under.
    function test_AccountWithoutLiquidationDebtIsLiquidatableForUnpaidFundingAsBefore() public {
        _liquidateAAt(alice, 1_500e18);
        assertEq(_debt(), 0, "fixture: alice is in debt");
        assertGt(_balance(alice), 0, "fixture: nothing left");
        _moveMark(MARKET_B, _markOff(2_500));
        for (uint256 hour = 1; hour <= 11 && _fundingDebt(MARKET_B) == 0; hour++) {
            assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "liquidatable before any funding debt");
            _hold(1 hours);
        }
        assertGt(_fundingDebt(MARKET_B), 0, "fixture: no funding debt");
        assertTrue(_coversMaintenance(), "fixture: equity under maintenance");
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "not liquidatable for unpaid funding");
        (uint256 x,) = vammB.getReserves();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_B, SIZE_B, 0);
        (uint256 x1,) = vammB.getReserves();
        assertTrue(x1 != x, "liquidation did not trade on the pool");
    }

    // A debtor with two profitable positions, each left a funding debt of less than a token unit by
    // a second account's dust trades for one block. Neither is liquidatable, and her settlement
    // counts every funding debt in the whole unit it is paid in: the debt is cleared, both
    // funding debts are paid and nothing is liquidatable afterwards, when she is no longer a debtor.
    function test_DustFundingDebtsOnTwoPositionsDoNotStopTheSettlement() public {
        _openC(5e18, 60e6, 10_000);
        uint256 debt = _createDebtAt(1_000e18);
        uint256 recoveredBefore = _recovered();
        vm.startPrank(dave);
        clearingHouse.openPosition(MARKET_B, _aliceLong(), 1e15, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_C, true, 5e13, 0, block.timestamp);
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 12);
        vm.startPrank(dave);
        clearingHouse.closePosition(MARKET_B, 1e15, 0, block.timestamp);
        clearingHouse.closePosition(MARKET_C, 5e13, 0, block.timestamp);
        vm.stopPrank();
        clearingHouse.settleFunding(MARKET_B, alice);
        assertGt(_fundingDebt(MARKET_B), 0, "no funding debt on B");
        assertGt(_fundingDebt(MARKET_C), 0, "no funding debt on C");
        assertLt(_fundingDebt(MARKET_B) + _fundingDebt(MARKET_C), 1e12, "funding debts reach a token unit");
        _assertOnlyTheDebtorActs(MARKET_B);
        _assertOnlyTheDebtorActs(MARKET_C);

        _settle();
        assertEq(_debt(), 0, "settlement left debt");
        assertEq(_recovered() - recoveredBefore, debt, "debt not recovered in full");
        assertGt(_sizeB(), 0, "B moved whole");
        assertEq(_fundingDebt(MARKET_B) + _fundingDebt(MARKET_C), 0, "funding debt left");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B liquidatable");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_C), "C liquidatable");
        assertEq(clearingHouse.getPosition(alice, MARKET_C).size, 5e18, "C changed");
    }

    // the same with real funding: both marks stand over their index for twenty minutes
    function test_FundingDebtsOnTwoPositionsDoNotStopTheSettlement() public {
        _openC(5e18, 60e6, 10_100);
        _tradeMarkTo(arb, MARKET_B, _markOff(10));
        uint256 debt = _createDebtAt(1_000e18);
        uint256 recoveredBefore = _recovered();
        _hold(20 minutes);
        assertGt(_fundingDebt(MARKET_B), 1e12, "no funding debt on B");
        assertGt(_fundingDebt(MARKET_C), 1e12, "no funding debt on C");
        _assertOnlyTheDebtorActs(MARKET_B);
        _assertOnlyTheDebtorActs(MARKET_C);

        _settle();
        assertEq(_debt(), 0, "settlement left debt");
        assertEq(_recovered() - recoveredBefore, debt, "debt not recovered in full");
        assertEq(_fundingDebt(MARKET_B) + _fundingDebt(MARKET_C), 0, "funding debt left");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B liquidatable");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_C), "C liquidatable");
    }

    // A debtor whose other position, C, is larger than B: with her balance empty C's margin has
    // nothing behind it, and B is worth less at the index than the debt plus that margin, so a
    // settlement of B moves it whole. A funding debt on B, a second account's dust or twenty minutes at a
    // premium, does not make that move revert: the profit it realizes pays the debt first. B is
    // not liquidatable meanwhile, and the debt that is left is settled out of C.
    function _largerSibling(bool realFunding) internal {
        _openC(100e18, 1_150e6, 9_999);
        uint256 debt = _createDebtAt(100e18);
        uint256 recoveredBefore = _recovered();
        if (realFunding) {
            _tradeMarkTo(arb, MARKET_B, _markOff(100));
            _hold(20 minutes);
        } else {
            _nudgeAndWait();
            clearingHouse.settleFunding(MARKET_B, alice);
        }
        uint256 fundingDebt = _fundingDebt(MARKET_B);
        assertGt(fundingDebt, 0, "no funding debt on B");
        _assertOnlyTheDebtorActs(MARKET_B);
        _assertOnlyTheDebtorActs(MARKET_C);

        _settle();
        assertEq(_sizeB(), 0, "B not moved whole");
        assertEq(_fundingDebt(MARKET_B), 0, "funding debt left");
        assertEq(clearingHouse.getPosition(alice, MARKET_C).size, 100e18, "C changed");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_C), "C liquidatable");
        if (_debt() != 0) {
            vm.prank(alice);
            clearingHouse.settleDebtFromPosition(MARKET_C);
        }
        assertEq(_debt(), 0, "debt left");
        assertEq(_recovered() - recoveredBefore, debt, "debt not recovered in full");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_C), "C liquidatable after the settlement");
    }

    function test_LargerSiblingDoesNotStopAWholeMoveWithDustFundingDebt() public {
        _largerSibling(false);
    }

    function test_LargerSiblingDoesNotStopAWholeMoveWithFundingDebt() public {
        _largerSibling(true);
    }

    // ---------------------------------------------------------------- the backstop's side

    function _twoDebtors() internal {
        erin = _newDebtor("erin");
        _createDebtAt(750e18);
        _liquidateAAt(erin, 750e18);
        assertGt(_debtOf(erin), 0, "erin has no debt");
        // erin's whole position moves (it is worth less than her debt at the index)
        _settleAs(erin);
        assertEq(_absSize(backstop), 300e18, "backstop did not receive erin's position");
    }

    // after the backstop holds a position, the next debtor settles whatever moved in between: the
    // index against the backstop, in its favour, a mark pushed over the index, funding it paid
    function test_NextDebtorSettlesAfterTheIndexMovedAgainstTheBackstop() public {
        _twoDebtors();
        uint256 price = _priceAgainst(100);
        _setIndexB(price, 77, false);
        _settle();
        assertEq(_debt(), 0, "settlement left debt");
        _assertBackstopSound(price);
    }

    function test_NextDebtorSettlesAfterTheIndexMovedInTheBackstopsFavour() public {
        _twoDebtors();
        uint256 price = _aliceLong() ? _indexB() * 101 / 100 : _indexB() * 99 / 100;
        _setIndexB(price, 78, true);
        _settle();
        assertEq(_debt(), 0, "settlement left debt");
        _assertBackstopSound(price);
    }

    // the mark does not enter what the backstop reserves: a second account lifting it for the block
    // changes neither whether the settlement goes through nor the margin the backstop ends with
    function test_PushedMarkDoesNotChangeTheBackstopsSide() public {
        _twoDebtors();
        uint256 snap = vm.snapshotState();
        _settle();
        uint256 margin = clearingHouse.getPosition(backstop, MARKET_B).margin;
        uint256 backstopBalance = _balance(backstop);
        vm.revertToState(snap);

        vm.prank(dave);
        clearingHouse.openPosition(MARKET_B, _aliceLong(), 400e18, 0, block.timestamp);
        _settle();
        assertEq(_debt(), 0, "settlement left debt");
        assertEq(clearingHouse.getPosition(backstop, MARKET_B).margin, margin, "pushed mark changed the reserve");
        assertEq(_balance(backstop), backstopBalance);
    }

    function test_NextDebtorSettlesAfterTheBackstopPaidFunding() public {
        _twoDebtors();
        _backMargin();
        assertGt(_debt(), 0, "backing repaid the debt");
        _tradeMarkTo(arb, MARKET_B, _markOff(10));
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _tradeMarkTo(arb, MARKET_B, _indexB());
        _settle();
        assertEq(_debt(), 0, "settlement left debt");
        _assertBackstopSound(_indexB());
    }

    // three debtors in a row, with the index, the mark and funding moving between them
    function test_ThreeDebtorsSettleInARow() public {
        frank = _newDebtor("frank");
        _twoDebtors();
        _liquidateAAt(frank, 750e18);
        assertGt(_debtOf(frank), 0, "frank has no debt");

        uint256 price = _priceAgainst(100);
        _setIndexB(price, 77, false);
        _settle();
        assertEq(_debt(), 0, "second settlement left debt");
        _assertBackstopSound(price);

        _tradeMarkTo(arb, MARKET_B, price * (_aliceLong() ? 1_002 : 998) / 1_000);
        vm.warp(vm.getBlockTimestamp() + 30 minutes);
        vm.prank(dave);
        clearingHouse.openPosition(MARKET_B, _aliceLong(), 200e18, 0, block.timestamp);
        uint256 frankDebt = _debtOf(frank);
        _settleAs(frank);
        assertLt(_debtOf(frank), frankDebt, "third settlement recovered nothing");
        _assertBackstopSound(price);
        assertEq(
            _absSize(backstop),
            SIZE_B - _sizeB() + 600e18 - _absSize(erin) - _absSize(frank),
            "backstop does not hold what the three gave up"
        );
    }

    // Two publisher steps against the backstop's position make it liquidatable while 100,000 USDC
    // sit free in its account. That does not strand the next debtor: the settlement's leg tops the
    // position up to initial margin from the free collateral, which also ends its liquidatable state.
    function test_NextDebtorSettlesThoughTheBackstopsPositionWasLiquidatable() public {
        _twoDebtors();
        uint256 price = _priceAgainst(300);
        _setIndexB(price, 77, false);
        price = _aliceLong() ? 40935e14 : price * 103 / 100;
        // (a second arbitrageur: the first holds the position it took at the first step)
        arb = makeAddr("arb2");
        _fundAndDeposit(arb, 500_000e6);
        _setIndexB(price, 78, false);
        assertTrue(clearingHouse.isLiquidatable(backstop, MARKET_B), "backstop not liquidatable");
        assertGt(_balance(backstop), 90_000e6);

        uint256 debt = _debt();
        _settle();
        assertLt(_debt(), debt, "settlement recovered nothing");
        _assertBackstopSound(price);
    }

    // a position of the backstop, or of the debtor, in another market whose index cannot be read
    // does not stop a settlement in a market whose index can
    function test_UnreadableIndexOfAnotherMarketDoesNotStopTheSettlement() public {
        _createDebtAt(1_000e18);
        vm.prank(backstop);
        clearingHouse.openPosition(MARKET_A, true, 1e17, 0, block.timestamp);
        _fundAndDeposit(alice, 30e6);
        address oracleA = marketRegistry.getMarket(MARKET_A).oracle;
        vm.mockCallRevert(oracleA, abi.encodeWithSignature("getPrice()"), "down");
        _settle();
        assertEq(_debt(), 0, "settlement left debt");
    }

    // ---------------------------------------------------------------- index update pending

    // The index is about to move once its publisher has committed a price, and whoever can see the
    // reveal would settle at the price it replaces and leave the step to the backstop. While the
    // commit can still be revealed the settlement is refused; it goes through at the new index once
    // the reveal has landed, and the backstop then holds its position at that index.
    function test_SettlementWaitsForAPendingIndexUpdate() public {
        _createDebtAt(1_000e18);
        uint256 price = _priceAgainst(300);
        bytes32 nonce = bytes32(uint256(77));
        vm.prank(publisher);
        cuB.commitPrice(ASSET_B, keccak256(abi.encodePacked(price, nonce)));

        vm.prank(alice);
        vm.expectRevert(bytes4(keccak256("IndexUpdatePending()")));
        clearingHouse.settleDebtFromPosition(MARKET_B);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(alice);
        vm.expectRevert(bytes4(keccak256("IndexUpdatePending()")));
        clearingHouse.settleDebtFromPosition(MARKET_B);
        // an account with nothing to settle is told so, commit or not
        vm.prank(dave);
        vm.expectRevert(bytes4(keccak256("NoLiquidationDebt()")));
        clearingHouse.settleDebtFromPosition(MARKET_B);

        vm.prank(publisher);
        cuB.updatePrices(ASSET_B, price, nonce);
        _tradeMarkTo(arb, MARKET_B, price);
        _settle();
        assertEq(_debt(), 0, "settlement after the reveal left debt");
        IClearingHouse.PositionView memory held = clearingHouse.getPosition(backstop, MARKET_B);
        assertApproxEqAbs(held.entryPriceX18, price, 1, "backstop did not enter at the new index");
    }

    // The wait costs the debtor nothing but time. The publisher commits (here the price the index
    // already has) and a second account leaves her position a funding debt in the same block. Until
    // the reveal her settlement is refused, but the position is not liquidatable, the keeper's call
    // reverts and her close on the pool is open; after the reveal she settles and the debt is
    // repaid in full.
    function test_PendingIndexUpdateDoesNotExposeTheDebtor() public {
        uint256 debt = _createDebtAt(_aliceLong() ? 1_300e18 : 700e18);
        uint256 recoveredBefore = _recovered();
        bytes32 nonce = bytes32(uint256(77));
        vm.prank(publisher);
        cuB.commitPrice(ASSET_B, keccak256(abi.encodePacked(_indexB(), nonce)));
        _nudgeAndWait();
        clearingHouse.settleFunding(MARKET_B, alice);
        assertGt(_fundingDebt(MARKET_B), 0, "no funding debt");

        vm.prank(alice);
        vm.expectRevert(bytes4(keccak256("IndexUpdatePending()")));
        clearingHouse.settleDebtFromPosition(MARKET_B);
        _assertOnlyTheDebtorActs(MARKET_B);
        uint256 snap = vm.snapshotState();
        _aliceCloses(SIZE_B);
        assertEq(_debt(), 0, "close left debt");
        vm.revertToState(snap);

        // a second account that sells ahead of a liquidation waits for one that does not come
        vm.prank(dave);
        clearingHouse.openPosition(MARKET_B, !_aliceLong(), 74e18, 0, block.timestamp);
        vm.prank(liquidator);
        vm.expectRevert(NOT_LIQUIDATABLE);
        clearingHouse.liquidate(alice, MARKET_B, SIZE_B, 0);
        _daveCloses();

        vm.prank(publisher);
        cuB.updatePrices(ASSET_B, _indexB(), nonce);
        _settle();
        assertEq(_debt(), 0, "settlement after the reveal left debt");
        assertEq(_recovered() - recoveredBefore, debt, "debt not recovered in full");
        assertGt(_sizeB(), 0, "debtor kept nothing");
    }

    // a publisher that commits and never reveals holds the settlement up only until its commit can
    // no longer be revealed; the debtor's position is not liquidatable for the funding debt it
    // carries through that time
    function test_ExpiredCommitDoesNotHoldTheSettlement() public {
        _createDebtAt(1_000e18);
        _nudgeAndWait();
        vm.prank(publisher);
        cuB.commitPrice(ASSET_B, keccak256(abi.encodePacked(_priceAgainst(300), bytes32(uint256(77)))));
        vm.warp(vm.getBlockTimestamp() + cuB.maxCommitAge());
        vm.prank(alice);
        vm.expectRevert(bytes4(keccak256("IndexUpdatePending()")));
        clearingHouse.settleDebtFromPosition(MARKET_B);
        _assertOnlyTheDebtorActs(MARKET_B);

        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(publisher);
        vm.expectRevert();
        cuB.updatePrices(ASSET_B, _priceAgainst(300), bytes32(uint256(77)));
        _settle();
        assertEq(_debt(), 0, "settlement after the commit expired left debt");
    }

    // ---------------------------------------------------------------- remainder under the minimum

    // A debtor whose position is the market's minimum size no longer gives all of it up for a small
    // debt: the needed part moves and the remainder, under the minimum, stays hers to close whole.
    function test_SmallDebtDoesNotMoveAPositionAtTheMinimumSizeWhole() public {
        vm.prank(admin);
        clearingHouse.setRiskParams(MARKET_B, IMR_BPS, MMR_BPS, PENALTY_BPS, PENALTY_CAP, 0, SIZE_B);
        _createDebtAt(1_300e18);
        _backMargin();
        uint256 debt = _debt();
        assertGt(debt, 0, "backing repaid the debt");
        _settle();
        assertEq(_debt(), 0, "settlement left debt");
        assertGt(_sizeB(), SIZE_B * 3 / 4, "more than the debt needs moved");
        assertLt(_sizeB(), SIZE_B);
        assertLe(_free(alice), 2, "settlement left the debtor more than rounding");

        vm.prank(alice);
        vm.expectRevert(bytes4(keccak256("RemainingBelowMinCloseFull()")));
        clearingHouse.closePosition(MARKET_B, 1e18, 0, block.timestamp);
        _aliceCloses(_sizeB());
        assertEq(_sizeB(), 0);
    }

    // ---------------------------------------------------------------- owed penalty share

    // An account partly liquidated on A owes the protocol's share of that penalty until the episode
    // ends (PositionView.liquidationPenaltyOwed); it is not liquidation debt yet. On a market with a
    // trade fee a reduction must leave that share covered. On a zero-fee market nothing checked a
    // reduction in profit, so a close of B at a fill a second account had pushed gave the share's
    // backing away. It now reverts, and the same close at the market's price goes through and
    // leaves the share collectable.
    function test_ReductionOnAZeroFeeMarketKeepsTheOwedPenaltyShareCovered() public {
        address gina = makeAddr("gina");
        _fundAndDeposit(gina, 366e6);
        _moveMark(MARKET_B, _markOff(-1_000));
        vm.startPrank(gina);
        clearingHouse.openPosition(MARKET_A, true, SIZE_A, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, _aliceLong(), 300e18, 0, block.timestamp);
        vm.stopPrank();
        _moveMark(MARKET_B, _indexB());

        // A gaps down and gina's long is liquidated with A's mark near the edge of the price band,
        // so the fill is capped at about half of it. A's index comes back before any call touches
        // the rest: the episode stays open with the protocol's share owed
        vm.startPrank(admin);
        _commitReveal(cuA, MARKET_A, 1_500e18, bytes32(uint256(1_500)));
        vm.stopPrank();
        _moveMark(MARKET_A, 1_455.7275e18);
        vm.prank(liquidator);
        clearingHouse.liquidate(gina, MARKET_A, SIZE_A, 0);
        {
            int256 leftA = clearingHouse.getPosition(gina, MARKET_A).size;
            assertGt(leftA, 0.3e18, "fixture: A liquidated almost whole");
            assertLt(leftA, 0.7e18, "fixture: A hardly liquidated");
        }
        vm.startPrank(admin);
        _commitReveal(cuA, MARKET_A, 2_300e18, bytes32(uint256(2_300)));
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(MARKET_B, 0, address(feeRouter), address(insuranceFund));
        vm.stopPrank();
        _tradeMarkTo(arb, MARKET_A, 2_300e18);
        uint256 owed = clearingHouse.getPosition(gina, MARKET_A).liquidationPenaltyOwed;
        assertGt(owed, 0, "no penalty share owed");
        assertEq(_debtOf(gina), 0, "fixture: gina is already in debt");
        assertFalse(clearingHouse.isLiquidatable(gina, MARKET_A), "A still liquidatable");
        assertFalse(clearingHouse.isLiquidatable(gina, MARKET_B), "B liquidatable");

        // at the market's price the close goes through and the share is collected when the episode ends
        uint256 snap = vm.snapshotState();
        uint256 paidOut = usdc.balanceOf(treasury) + usdc.balanceOf(address(insuranceFund)) + usdc.balanceOf(address(feeRouter));
        uint256 badDebt = clearingHouse.totalBadDebt();
        vm.prank(gina);
        clearingHouse.closePosition(MARKET_B, 300e18, 0, block.timestamp);
        clearingHouse.settleFunding(MARKET_A, gina);
        clearingHouse.recoupLiquidationDebt(gina, address(usdc));
        assertEq(clearingHouse.getPosition(gina, MARKET_A).liquidationPenaltyOwed, 0, "episode not ended");
        assertEq(_debtOf(gina), 0, "share became debt after a close at the market's price");
        assertEq(clearingHouse.totalBadDebt(), badDebt, "share became bad debt");
        assertGe(
            usdc.balanceOf(treasury) + usdc.balanceOf(address(insuranceFund)) + usdc.balanceOf(address(feeRouter)) - paidOut,
            owed / 1e12 * 99 / 100,
            "share not collected"
        );
        vm.revertToState(snap);

        // a second account pushes B so that gina's close fills near her entry
        vm.prank(dave);
        clearingHouse.openPosition(MARKET_B, !_aliceLong(), _aliceLong() ? 330e18 : 290e18, 0, block.timestamp);
        vm.prank(gina);
        vm.expectRevert(bytes4(keccak256("InsufficientQuoteCollateral()")));
        clearingHouse.closePosition(MARKET_B, 300e18, 0, block.timestamp);
    }
}

contract AuditFixesPart2Round20_1LongTest is Round20SettlementHardening {}

contract AuditFixesPart2Round20_1ShortTest is Round20SettlementHardening {
    function _aliceLong() internal pure override returns (bool) {
        return false;
    }

    function _aliceDeposit() internal pure override returns (uint256) {
        return 720e6;
    }
}
