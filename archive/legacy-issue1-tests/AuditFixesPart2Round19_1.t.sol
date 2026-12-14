// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Round17DebtorCloseBase} from "./AuditFixesPart2Round17_1.t.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {stdStorage, StdStorage} from "forge-std/Test.sol";

/// @dev The round 17 fixture with a debt whose size is set by the gap of A's index, a second account
///      (dave), a funded backstop account and a keeper with no role
abstract contract Round19DebtSettlementBase is Round17DebtorCloseBase {
    bytes4 internal constant DEBT_OUTSTANDING = bytes4(keccak256("LiquidationDebtOutstanding()"));
    uint256 internal constant WINDOW = 15 minutes;
    address internal dave;
    address internal backstop;
    address internal keeper;

    function setUp() public virtual override {
        super.setUp();
        dave = makeAddr("dave");
        backstop = makeAddr("backstop");
        keeper = makeAddr("keeper");
        _fundAndDeposit(dave, 50_000e6);
        _fundAndDeposit(backstop, 100_000e6);
        vm.prank(admin);
        clearingHouse.setBackstopAccount(backstop);
    }

    // A's index gaps to `gapA` and alice's A long is liquidated: the lower the gap, the larger her debt
    function _createDebtAt(uint256 gapA) internal returns (uint256 debt) {
        _liquidateAAt(alice, gapA);
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B liquidatable");
        debt = _debt();
        assertGt(debt, 0, "no debt");
    }

    function _liquidateAAt(address who, uint256 gapA) internal {
        vm.startPrank(admin);
        _commitReveal(cuA, MARKET_A, gapA, bytes32(gapA));
        vm.stopPrank();
        _moveMark(MARKET_A, gapA);
        for (uint256 calls; calls < 100; ++calls) {
            int256 size = clearingHouse.getPosition(who, MARKET_A).size;
            if (size == 0) break;
            vm.prank(liquidator);
            clearingHouse.liquidate(who, MARKET_A, uint128(uint256(size)), 0);
            _moveMark(MARKET_A, gapA);
        }
        assertEq(clearingHouse.getPosition(who, MARKET_A).size, 0, "A not closed");
    }

    // dave trades against alice's exit: he sells before a long closes, buys before a short does
    function _davePushes(uint128 size) internal {
        vm.prank(dave);
        clearingHouse.openPosition(MARKET_B, !_aliceLong(), size, 0, block.timestamp);
    }

    function _daveCloses() internal {
        int256 size = clearingHouse.getPosition(dave, MARKET_B).size;
        vm.prank(dave);
        clearingHouse.closePosition(MARKET_B, uint128(uint256(size >= 0 ? size : -size)), 0, block.timestamp);
    }

    // B's mark `bps` better for alice than the index (positive) or worse (negative)
    function _markOff(int256 bps) internal pure returns (uint256) {
        return _indexB() * uint256(10_000 + (_aliceLong() ? bps : -bps)) / 10_000;
    }

    function _settle() internal {
        vm.prank(alice);
        clearingHouse.settleDebtFromPosition(MARKET_B);
    }

    // The settlement prices the position at the index, so with the mark far better than the index
    // a close on the pool that repays the debt leaves the debtor more. Nobody else can settle for
    // the debtor and move that premium to the backstop: the call only ever acts on its caller
    function test_NobodyElseCanSettleForTheDebtor() public {
        _createDebtAt(1_000e18);
        _moveMark(MARKET_B, _markOff(2_000));
        uint256 snap = vm.snapshotState();
        _aliceCloses(SIZE_B);
        assertEq(_debt(), 0, "direct close left debt");
        uint256 direct = _balance(alice);
        vm.revertToState(snap);

        uint256 debt = _debt();
        address[3] memory callers = [keeper, dave, backstop];
        for (uint256 i; i < 3; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes4(keccak256(bytes(i == 2 ? "InvalidBackstop()" : "NoLiquidationDebt()"))));
            clearingHouse.settleDebtFromPosition(MARKET_B);
        }
        assertEq(_debt(), debt, "debt changed");
        assertEq(_sizeB(), SIZE_B, "position moved");
        assertEq(clearingHouse.getPosition(backstop, MARKET_B).size, 0, "backstop received a position");

        // her close on the pool is untouched and pays what it paid before
        _aliceCloses(SIZE_B);
        assertEq(_debt(), 0);
        assertEq(_balance(alice), direct, "debtor's proceeds changed");

        // the recovery path is still hers when she chooses it
        vm.revertToState(snap);
        _settle();
        assertEq(_debt(), 0, "own settlement left debt");
    }

    function _signedSize(address who) internal view returns (int256) {
        return clearingHouse.getPosition(who, MARKET_B).size;
    }

    // what alice may withdraw: the balance above what her reserved margin needs at the 1% haircut
    function _free(address who) internal view returns (uint256) {
        uint256 reservedUnits = (clearingHouse.getPosition(who, MARKET_B).margin * 10_000 / 9_900 + 1e12 - 1) / 1e12;
        uint256 balance = _balance(who);
        return balance > reservedUnits ? balance - reservedUnits : 0;
    }

    // alice's B profit at the index, in token units (rounded down as a credit is)
    function _profitAtIndex() internal view returns (uint256) {
        IClearingHouse.PositionView memory p = clearingHouse.getPosition(alice, MARKET_B);
        uint256 size = uint256(p.size > 0 ? p.size : -p.size);
        uint256 perUnit = _aliceLong() ? _indexB() - p.entryPriceX18 : p.entryPriceX18 - _indexB();
        return perUnit * size / 1e18 / 1e12;
    }

    struct Outcome {
        uint256 debtLeft;
        uint256 aliceBalance;
        int256 aliceSize;
        int256 backstopSize;
        uint256 fundAndRouter;
    }

    function _outcome() internal view returns (Outcome memory o) {
        o.debtLeft = _debt();
        o.aliceBalance = _balance(alice);
        o.aliceSize = _signedSize(alice);
        o.backstopSize = _signedSize(backstop);
        o.fundAndRouter = _balance(address(insuranceFund)) + _balance(address(feeRouter));
    }

    function _assertSame(Outcome memory a, Outcome memory b, string memory what) internal pure {
        assertEq(a.debtLeft, b.debtLeft, string.concat(what, ": debt left"));
        assertEq(a.aliceBalance, b.aliceBalance, string.concat(what, ": debtor balance"));
        assertEq(a.aliceSize, b.aliceSize, string.concat(what, ": debtor size"));
        assertEq(a.backstopSize, b.backstopSize, string.concat(what, ": backstop size"));
        assertEq(a.fundAndRouter, b.fundAndRouter, string.concat(what, ": recovered"));
    }

    // alice's on-curve close of her whole position: refused for the debt it would leave, or repays all
    function _onCurveCloseRevertsOrRepays() internal returns (bool closed) {
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        try clearingHouse.closePosition(MARKET_B, SIZE_B, 0, block.timestamp) {
            assertEq(_debt(), 0, "on-curve close went through and left debt");
            closed = true;
        } catch (bytes memory err) {
            assertTrue(
                bytes4(err) == DEBT_OUTSTANDING || bytes4(err) == bytes4(keccak256("InsufficientQuoteCollateral()")),
                "close failed for another reason"
            );
        }
        vm.revertToState(snap);
    }

    // From one state (a debt of the given size, B's mark as given): the settlement through the
    // backstop recovers the same with and without dave's sale before it, to the unit; with dave
    // holding his position for two windows it recovers no less than after the same wait without him;
    // and dave, closing afterwards, has gained nothing. No on-curve close leaves debt in any of them.
    function _checkHeldMark(uint256 gapA, int256 markBps, uint128 daveSize) internal {
        uint256 snap = vm.snapshotState();
        _createDebtAt(gapA);
        // alice backs the margin of her position, so the funding of the wait does not make it
        // liquidatable; the backing is not collected for the debt
        _backMargin();
        uint256 debt = _debt();
        assertGt(debt, 0, "backing repaid the debt");
        _moveMark(MARKET_B, _markOff(markBps));
        _onCurveCloseRevertsOrRepays();

        uint256 state = vm.snapshotState();
        uint256 recipientsBefore = _balance(address(insuranceFund)) + _balance(address(feeRouter));
        _settle();
        Outcome memory plain = _outcome();
        assertLt(plain.debtLeft, debt, "nothing recovered");
        vm.revertToState(state);

        // dave sells first, same block
        uint256 daveBefore = _balance(dave);
        _davePushes(daveSize);
        _onCurveCloseRevertsOrRepays();
        uint256 pushed = vm.snapshotState();
        _settle();
        _assertSame(_outcome(), plain, "same block");
        _daveCloses();
        assertLe(_balance(dave), daveBefore, "second account gained");
        vm.revertToState(pushed);

        // dave holds for two windows
        vm.warp((vm.getBlockTimestamp() / WINDOW + 2) * WINDOW + 1);
        _onCurveCloseRevertsOrRepays();
        _settle();
        uint256 heldRecovered = _balance(address(insuranceFund)) + _balance(address(feeRouter)) - recipientsBefore;
        _daveCloses();
        assertLe(_balance(dave), daveBefore, "second account gained after holding");
        vm.revertToState(state);

        // the same wait without dave: funding over the wait is all that differs from `plain`
        vm.warp((vm.getBlockTimestamp() / WINDOW + 2) * WINDOW + 1);
        _settle();
        uint256 waitedRecovered = _balance(address(insuranceFund)) + _balance(address(feeRouter)) - recipientsBefore;
        assertGe(heldRecovered, waitedRecovered, "holding the mark lowered the recovery");
        vm.revertToState(snap);
    }
}

/// @notice Finding 1, round 19: while an account owes liquidation debt, a trade of its position on the
///         pool must repay the debt in full, and what a close would leave unpaid is settled without
///         the pool: the needed part of the position moves to the protocol's backstop account at the
///         index (ClearingHouse.settleDebtFromPosition). The recovery is then the position's value at
///         the index, whatever the mark is or was.
contract AuditFixesPart2Round19_1Test is Round19DebtSettlementBase {
    using stdStorage for StdStorage;

    // the reviewer's held mark: a 250 gap, B's mark a tenth over the index, dave sells it down to no
    // lower than the index and waits two windows. Alice's close on the pool is refused before and
    // after the wait. The settlement moves her position to the backstop at the index and recovers
    // the same to the unit with and without dave's sale; after his wait it recovers no less than
    // after the same wait without him (the funding of the wait is all that differs), and dave pays
    // for his round trip
    function test_HeldMarkDoesNotLowerTheRecovery() public {
        _createDebtAt(250e18);
        _backMargin();
        _moveMark(MARKET_B, _markOff(1_000));

        uint256 state = vm.snapshotState();
        uint256 recipientsBefore = _balance(address(insuranceFund)) + _balance(address(feeRouter));
        _settle();
        Outcome memory plain = _outcome();
        assertEq(plain.aliceSize, 0, "position not moved whole");
        vm.revertToState(state);
        vm.warp((vm.getBlockTimestamp() / WINDOW + 2) * WINDOW + 1);
        _settle();
        uint256 waitedRecovered = _balance(address(insuranceFund)) + _balance(address(feeRouter)) - recipientsBefore;
        vm.revertToState(state);

        uint256 daveBefore = _balance(dave);
        _davePushes(146e18);
        assertGe(vammB.getMarkPrice(), _indexB(), "mark under the index");
        vm.expectRevert(DEBT_OUTSTANDING);
        _aliceCloses(SIZE_B);
        uint256 pushed = vm.snapshotState();
        _settle();
        _assertSame(_outcome(), plain, "after the sale");
        vm.revertToState(pushed);

        vm.warp((vm.getBlockTimestamp() / WINDOW + 2) * WINDOW + 1);
        vm.expectRevert(DEBT_OUTSTANDING);
        _aliceCloses(SIZE_B);
        _settle();
        assertGe(
            _balance(address(insuranceFund)) + _balance(address(feeRouter)) - recipientsBefore,
            waitedRecovered,
            "holding the mark lowered the recovery"
        );
        _daveCloses();
        assertLt(_balance(dave), daveBefore, "second account did not pay for its round trip");
    }

    // debts of four sizes against the same B position and B's mark over, at and under the index,
    // each independently, with dave selling a little and a lot
    function test_RecoveryIsTheSameWhateverTheMarkForEveryDebt() public {
        uint256[4] memory gaps = [uint256(1_000e18), 750e18, 500e18, 250e18];
        int256[3] memory marks = [int256(1_000), 0, -400];
        for (uint256 g; g < 4; g++) {
            for (uint256 m; m < 3; m++) {
                _checkHeldMark(gaps[g], marks[m], 146e18);
            }
            _checkHeldMark(gaps[g], 1_000, 1e15);
            _checkHeldMark(gaps[g], 0, 600e18);
        }
    }

    // the recovery itself: the same number of token units whatever the mark stands at
    function test_RecoveryDoesNotDependOnTheMark() public {
        _createDebtAt(750e18);
        Outcome memory atIndex;
        int256[4] memory marks = [int256(0), 1_000, -400, 2_500];
        for (uint256 m; m < 4; m++) {
            uint256 snap = vm.snapshotState();
            _moveMark(MARKET_B, _markOff(marks[m]));
            _settle();
            if (m == 0) {
                atIndex = _outcome();
                assertEq(atIndex.debtLeft, 0, "debt not cleared");
            }
            if (m != 0) _assertSame(_outcome(), atIndex, "mark off the index");
            vm.revertToState(snap);
        }
    }

    // the reviewer's dust round trips: nothing changes for alice before and after one, cycle after
    // cycle. The settlement goes through and moves the same amounts
    function test_DustRoundTripsChangeNothingForTheDebtor() public {
        _createDebtAt(750e18);
        for (uint256 cycle; cycle < 3; ++cycle) {
            uint256 beforeDust = vm.snapshotState();
            _settle();
            Outcome memory plain = _outcome();
            assertEq(plain.debtLeft, 0);
            vm.revertToState(beforeDust);

            vm.startPrank(dave);
            clearingHouse.openPosition(MARKET_B, true, 1e18, 0, block.timestamp);
            clearingHouse.closePosition(MARKET_B, 1e18, 0, block.timestamp);
            vm.stopPrank();
            uint256 afterDust = vm.snapshotState();
            _settle();
            _assertSame(_outcome(), plain, "after a dust round trip");
            vm.revertToState(afterDust);

            vm.warp((vm.getBlockTimestamp() / WINDOW + 2) * WINDOW + 1);
        }
    }

    // on the pool: a close that repays everything goes through, wherever the mark came from, and the
    // same close after a sale that makes it fall short is refused, as is every smaller step
    function test_OnCurveCloseMustRepayTheDebtInFull() public {
        uint256 debt = _createDebtAt(1_000e18);
        uint256 snap = vm.snapshotState();
        uint256 recipientsBefore = _balance(address(insuranceFund)) + _balance(address(feeRouter));
        _aliceCloses(SIZE_B);
        assertEq(_debt(), 0, "plain close left debt");
        assertEq(_balance(address(insuranceFund)) + _balance(address(feeRouter)) - recipientsBefore, debt);
        vm.revertToState(snap);

        _davePushes(400e18);
        vm.expectRevert(DEBT_OUTSTANDING);
        _aliceCloses(SIZE_B);
        vm.prank(alice);
        vm.expectRevert(DEBT_OUTSTANDING);
        clearingHouse.openPosition(MARKET_B, false, SIZE_B, 0, block.timestamp);
        _backMargin();
        assertGt(_debt(), 0, "backing repaid the debt");
        vm.expectRevert(DEBT_OUTSTANDING);
        _aliceCloses(SIZE_B / 80);
        vm.prank(alice);
        vm.expectRevert(DEBT_OUTSTANDING);
        clearingHouse.openPosition(MARKET_B, false, SIZE_B / 80, 0, block.timestamp);
        assertEq(_sizeB(), SIZE_B);

        // dave gets nothing for his sale, and the debt is settled without the pool
        _settle();
        assertEq(_debt(), 0);
    }

    // only the needed part moves: the debt is exactly cleared, alice keeps the rest of her position
    // with its margin backed, and what she can withdraw afterwards is rounding: the settlement pays
    // her at most 2 token units (0.000002 USDC) over her debt
    function test_OnlyTheNeededPartMoves() public {
        uint256 debt = _createDebtAt(1_300e18);
        uint256 recipientsBefore = _balance(address(insuranceFund)) + _balance(address(feeRouter));
        uint256 profit = _profitAtIndex();
        IClearingHouse.PositionView memory before = clearingHouse.getPosition(alice, MARKET_B);
        uint256 balanceBefore = _balance(alice);

        vm.expectEmit(true, true, true, false, address(clearingHouse));
        emit IClearingHouse.DebtSettledFromPosition(alice, MARKET_B, backstop, 0, 0);
        _settle();

        assertEq(_debt(), 0, "debt not cleared");
        assertEq(_balance(address(insuranceFund)) + _balance(address(feeRouter)) - recipientsBefore, debt);
        uint256 moved = SIZE_B - _sizeB();
        assertGt(moved, 0);
        assertLt(moved, SIZE_B, "whole position moved");
        assertEq(_signedSize(backstop), int256(moved), "backstop did not receive the moved size");
        assertLe(_free(alice), 2, "settlement left the debtor more than rounding");

        // conservation: alice's balance moved by her realized profit on the moved size less the debt,
        // and that profit is the moved share of her profit at the index
        IClearingHouse.PositionView memory left = clearingHouse.getPosition(alice, MARKET_B);
        uint256 realized = uint256(left.realizedPnL - before.realizedPnL) / 1e12;
        assertEq(_balance(alice), balanceBefore + realized - debt, "balance does not add up");
        assertApproxEqAbs(realized, profit * moved / SIZE_B, 1, "realized is not the index profit of the moved size");
        assertEq(left.entryPriceX18, before.entryPriceX18, "entry of the remainder changed");
        assertApproxEqAbs(left.margin, before.margin * (SIZE_B - moved) / SIZE_B, 1, "margin of the remainder");
        // the backstop holds the moved size from the index, so it has neither gained nor lost there
        IClearingHouse.PositionView memory taken = clearingHouse.getPosition(backstop, MARKET_B);
        assertApproxEqAbs(taken.entryPriceX18, _indexB(), 1, "backstop entry is not the index");
        assertLe(taken.entryPriceX18, _indexB(), "debtor was paid over the index");
        assertEq(_balance(backstop), 100_000e6, "backstop balance changed");

        // the remainder is alice's: she reduces and closes it on the pool like any account
        vm.startPrank(alice);
        clearingHouse.closePosition(MARKET_B, uint128(_sizeB() / 2), 0, block.timestamp);
        clearingHouse.closePosition(MARKET_B, uint128(_sizeB()), 0, block.timestamp);
        vm.stopPrank();
        assertEq(_sizeB(), 0);
    }

    // whatever the debt, a partial settlement clears it exactly and leaves the debtor only rounding
    function testFuzz_PartialSettlementClearsTheDebtExactly(uint256 gapA, uint256 extra) public {
        gapA = bound(gapA, 760e18, 1_415e18);
        extra = bound(extra, 0, 20e6);
        _createDebtAt(gapA);
        // a deposit short of the debt is collected first and lowers what the position must give
        if (extra != 0) _fundAndDeposit(alice, extra);
        _settle();
        assertEq(_debt(), 0, "debt not cleared");
        assertGt(_sizeB(), 0, "whole position moved");
        assertLe(_free(alice), 2, "settlement left the debtor more than rounding");
    }

    // The settlement gives the debtor nothing at the index: balance plus profit at the index less
    // debt is the same before and after, to the unit. Against the pool it can be worth more to her:
    // with the mark under the index she is paid the index for the moved size. That is bounded by the
    // size moved, which is the smallest that clears the debt and backs the margin that stays open
    // (here, with the margin backed, under a fifth of the position for a debt of 136 USDC), or, in
    // the forced cases, at most the market's minimum size more.
    function test_DebtorGainsNothingAtTheIndex() public {
        _createDebtAt(1_300e18);
        _backMargin();
        uint256 debt = _debt();
        assertGt(debt, 0, "backing repaid the debt");
        _moveMark(MARKET_B, _markOff(-400));
        uint256 equityBefore = _balance(alice) + _profitAtIndex();
        _settle();
        assertApproxEqAbs(_balance(alice) + _profitAtIndex(), equityBefore - debt, 2, "equity at the index changed");
        assertLt(SIZE_B - _sizeB(), SIZE_B / 5, "more than the needed part moved");
    }

    // the reviewer's minimum size case: alice holds exactly the market's minimum, so on the pool she
    // can only close whole, and that close would leave debt. The settlement is her exit: the part
    // that clears the debt moves to the backstop at the index and the rest stays hers
    // (test/AuditFixesPart2Round20_1.t.sol has the remainder under the minimum)
    function test_PositionAtTheMinimumSizeHasAnExit() public {
        vm.prank(admin);
        clearingHouse.setRiskParams(MARKET_B, IMR_BPS, MMR_BPS, PENALTY_BPS, PENALTY_CAP, 0, SIZE_B);
        _createDebtAt(750e18);
        vm.expectPartialRevert(bytes4(keccak256("RemainingBelowMinCloseFull()")));
        _aliceCloses(1e18);
        vm.expectRevert(DEBT_OUTSTANDING);
        _aliceCloses(SIZE_B);

        _settle();
        assertEq(_debt(), 0);
        assertEq(_signedSize(backstop), _aliceLong() ? int256(SIZE_B - _sizeB()) : -int256(SIZE_B - _sizeB()));
        assertLe(_free(alice), 2, "settlement left the debtor more than rounding");
    }

    // a position that cannot clear the debt moves whole and repays what it is worth at the index
    function test_PositionThatCannotClearTheDebtMovesWhole() public {
        uint256 debt = _createDebtAt(250e18);
        uint256 profit = _profitAtIndex();
        _settle();
        assertEq(_sizeB(), 0);
        assertEq(_balance(alice), 0, "debtor kept something while debt is left");
        assertApproxEqAbs(_debt(), debt - profit, 1, "recovered is not the profit at the index");
        // nothing more to settle from
        vm.expectRevert(bytes4(keccak256("NoProfitAtIndex()")));
        _settle();
    }

    // no swap: the pool, its funding indexes and the market's open interest are as they were
    function test_PoolFundingAndOpenInterestAreUntouched() public {
        _createDebtAt(1_000e18);
        clearingHouse.settleFunding(MARKET_B, alice);
        clearingHouse.settleFunding(MARKET_B, backstop);
        (uint256 x, uint256 y) = vammB.getReserves();
        uint256 longOI = clearingHouse.totalLongOI(MARKET_B);
        uint256 shortOI = clearingHouse.totalShortOI(MARKET_B);
        uint256[4] memory indexes = [
            vammB.cumulativeLongPayPerUnitX18(),
            vammB.cumulativeLongReceivePerUnitX18(),
            vammB.cumulativeShortPayPerUnitX18(),
            vammB.cumulativeShortReceivePerUnitX18()
        ];
        uint256 routerBefore = _balance(address(feeRouter));
        uint256 debtPenalty;
        (, debtPenalty,) = clearingHouse.liquidationDebts(alice, address(usdc));

        _settle();

        (uint256 x1, uint256 y1) = vammB.getReserves();
        assertEq(x1, x);
        assertEq(y1, y);
        assertEq(clearingHouse.totalLongOI(MARKET_B), longOI, "long OI changed");
        assertEq(clearingHouse.totalShortOI(MARKET_B), shortOI, "short OI changed");
        assertEq(vammB.cumulativeLongPayPerUnitX18(), indexes[0]);
        assertEq(vammB.cumulativeLongReceivePerUnitX18(), indexes[1]);
        assertEq(vammB.cumulativeShortPayPerUnitX18(), indexes[2]);
        assertEq(vammB.cumulativeShortReceivePerUnitX18(), indexes[3]);
        // no trade fee: the router received only the penalty share alice owed it
        assertEq(_balance(address(feeRouter)) - routerBefore, debtPenalty, "a trade fee was charged");
    }

    // the backstop is an ordinary account: it reserved initial margin for what it received, and
    // unwinds it on the pool like any trader, with its own limit
    function test_BackstopHoldsMarginAndUnwindsOnThePool() public {
        _createDebtAt(1_000e18);
        _settle();
        IClearingHouse.PositionView memory taken = clearingHouse.getPosition(backstop, MARKET_B);
        uint256 size = uint256(taken.size);
        assertGe(taken.margin, size * _indexB() / 1e18 * IMR_BPS / 10_000, "no initial margin reserved");
        assertFalse(clearingHouse.isLiquidatable(backstop, MARKET_B));

        vm.startPrank(backstop);
        vm.expectRevert();
        clearingHouse.closePosition(MARKET_B, uint128(size), size * _indexB() / 1e18, block.timestamp);
        clearingHouse.closePosition(MARKET_B, uint128(size), size * _indexB() / 1e18 * 85 / 100, block.timestamp);
        vm.stopPrank();
        assertEq(_signedSize(backstop), 0);
        // what the backstop carries: the difference between the index and what the pool pays
        assertLt(_balance(backstop), 100_000e6);
        assertGt(_balance(backstop), 100_000e6 - size * _indexB() / 1e18 / 1e12 * 15 / 100);
    }

    // a position the backstop holds on the other side is netted first, then the rest opens
    function test_BackstopNetsAnOppositePosition() public {
        _createDebtAt(1_000e18);
        uint256 snap = vm.snapshotState();
        _settle();
        uint256 moved = SIZE_B - _sizeB();
        Outcome memory plain = _outcome();
        vm.revertToState(snap);

        vm.prank(backstop);
        clearingHouse.openPosition(MARKET_B, false, 100e18, 0, block.timestamp);
        _moveMark(MARKET_B, _indexB());
        _settle();
        assertEq(_debt(), 0);
        assertEq(plain.debtLeft, 0);
        assertEq(SIZE_B - _sizeB(), moved, "moved size differs");
        assertEq(_signedSize(backstop), int256(moved) - 100e18, "backstop not netted");
    }

    function test_RefusedWithoutAUsableBackstop() public {
        _createDebtAt(1_000e18);
        bytes4 invalid = bytes4(keccak256("InvalidBackstop()"));

        vm.prank(alice);
        vm.expectRevert(ClearingHouse.NotAdmin.selector);
        clearingHouse.setBackstopAccount(alice);

        uint256 snap = vm.snapshotState();
        vm.prank(admin);
        clearingHouse.setBackstopAccount(address(0));
        vm.expectRevert(invalid);
        _settle();
        vm.prank(admin);
        clearingHouse.setBackstopAccount(alice);
        vm.expectRevert(invalid);
        _settle();
        vm.revertToState(snap);

        // a backstop that owes liquidation debt itself
        stdstore.target(address(clearingHouse)).sig("liquidationDebts(address,address)").with_key(backstop).with_key(
            address(usdc)
        ).depth(0).checked_write(uint256(1));
        vm.expectRevert(invalid);
        _settle();
        vm.revertToState(snap);

        // a backstop without the collateral for the initial margin of what it would receive
        address poor = makeAddr("poor");
        _fundAndDeposit(poor, 1e6);
        vm.prank(admin);
        clearingHouse.setBackstopAccount(poor);
        vm.expectRevert(bytes4(keccak256("InsufficientQuoteCollateral()")));
        _settle();
    }

    function test_RefusedWhenThereIsNothingToSettle() public {
        // an account with a profitable position and no debt
        vm.prank(charlie);
        vm.expectRevert(bytes4(keccak256("NoLiquidationDebt()")));
        clearingHouse.settleDebtFromPosition(MARKET_B);
        vm.expectRevert(bytes4(keccak256("NoLiquidationDebt()")));
        _settle();

        _createDebtAt(1_000e18);
        _backMargin();
        assertGt(_debt(), 0, "backing repaid the debt");
        // a debtor with no position in the market named
        vm.prank(alice);
        vm.expectRevert(bytes4(keccak256("NoProfitAtIndex()")));
        clearingHouse.settleDebtFromPosition(MARKET_A);

    }

    // a debtor whose position is at a loss at the index has nothing to settle from. Erin buys B over
    // the index, is liquidated on A into debt, and backs her B margin so that B is not liquidatable
    function test_RefusedForAPositionAtALossAtTheIndex() public {
        address erin = makeAddr("erin");
        _fundAndDeposit(erin, 600e6);
        _moveMark(MARKET_B, _indexB() * 108 / 100);
        vm.startPrank(erin);
        clearingHouse.openPosition(MARKET_A, true, SIZE_A, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 100e18, 0, block.timestamp);
        vm.stopPrank();
        _liquidateAAt(erin, 1_000e18);
        (uint256 insurance, uint256 penalty,) = clearingHouse.liquidationDebts(erin, address(usdc));
        assertGt(insurance + penalty, 0, "no debt");

        // (B is liquidatable while its margin is unbacked; that state of the settled position does
        // not decide anything here)
        vm.prank(erin);
        vm.expectRevert(bytes4(keccak256("NoProfitAtIndex()")));
        clearingHouse.settleDebtFromPosition(MARKET_B);

        _fundAndDeposit(erin, 80e6);
        assertFalse(clearingHouse.isLiquidatable(erin, MARKET_B), "B still liquidatable");
        (insurance, penalty,) = clearingHouse.liquidationDebts(erin, address(usdc));
        assertGt(insurance + penalty, 0, "deposit repaid the debt");
        vm.prank(erin);
        vm.expectRevert(bytes4(keccak256("NoProfitAtIndex()")));
        clearingHouse.settleDebtFromPosition(MARKET_B);
    }

    function test_RefusedWhileTheMarketIsPausedOrItsIndexUnreadable() public {
        _createDebtAt(1_000e18);
        uint256 snap = vm.snapshotState();
        vm.prank(admin);
        marketRegistry.pauseMarket(MARKET_B, true);
        vm.expectRevert(bytes4(keccak256("MarketNotActive()")));
        _settle();
        vm.revertToState(snap);

        // B's index goes stale
        vm.warp(vm.getBlockTimestamp() + 13 hours);
        vm.expectRevert();
        _settle();
        assertEq(_sizeB(), SIZE_B);
    }
}

/// @notice The same for a debtor short: its position moves to the backstop as a short at the index.
contract AuditFixesPart2Round19_1ShortTest is Round19DebtSettlementBase {
    function _aliceLong() internal pure override returns (bool) {
        return false;
    }

    function _aliceDeposit() internal pure override returns (uint256) {
        return 720e6;
    }

    function test_ShortRecoveryIsTheSameWhateverTheMarkForEveryDebt() public {
        uint256[4] memory gaps = [uint256(1_000e18), 750e18, 500e18, 250e18];
        int256[3] memory marks = [int256(1_000), 0, -400];
        for (uint256 g; g < 4; g++) {
            for (uint256 m; m < 3; m++) {
                _checkHeldMark(gaps[g], marks[m], 146e18);
            }
        }
    }

    function test_OnlyTheNeededPartOfAShortMoves() public {
        uint256 debt = _createDebtAt(1_300e18);
        uint256 recipientsBefore = _balance(address(insuranceFund)) + _balance(address(feeRouter));
        _settle();
        assertEq(_debt(), 0, "debt not cleared");
        assertEq(_balance(address(insuranceFund)) + _balance(address(feeRouter)) - recipientsBefore, debt);
        uint256 moved = SIZE_B - _sizeB();
        assertGt(moved, 0);
        assertLt(moved, SIZE_B, "whole position moved");
        assertEq(_signedSize(backstop), -int256(moved), "backstop did not receive the short");
        assertLe(_free(alice), 2, "settlement left the debtor more than rounding");
        IClearingHouse.PositionView memory taken = clearingHouse.getPosition(backstop, MARKET_B);
        assertApproxEqAbs(taken.entryPriceX18, _indexB(), 1, "backstop entry is not the index");
        assertGe(taken.entryPriceX18, _indexB(), "debtor was paid better than the index");
    }

    function testFuzz_PartialSettlementOfAShortClearsTheDebtExactly(uint256 gapA) public {
        gapA = bound(gapA, 900e18, 1_300e18);
        _createDebtAt(gapA);
        _settle();
        assertEq(_debt(), 0, "debt not cleared");
        assertLe(_free(alice), 2, "settlement left the debtor more than rounding");
    }

    function test_OnCurveCloseOfAShortMustRepayTheDebtInFull() public {
        _createDebtAt(1_000e18);
        _davePushes(800e18);
        vm.expectRevert(DEBT_OUTSTANDING);
        _aliceCloses(SIZE_B);
        _settle();
        assertEq(_debt(), 0);
    }
}
