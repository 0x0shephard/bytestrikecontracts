// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Round17DebtorCloseBase} from "./AuditFixesPart2Round17_1.t.sol";
import {vAMM} from "../src/vAMM.sol";
import {stdStorage, StdStorage} from "forge-std/Test.sol";

/// @dev The round 17 fixture with a debt whose size is set by the gap of A's index, a second account
///      (dave) and the two outcomes a sandwiched close may have
abstract contract Round18DebtorMarkBase is Round17DebtorCloseBase {
    bytes4 internal constant MARK_MOVED = bytes4(keccak256("MarkMovedAgainstDebtor(uint256,uint256)"));
    uint256 internal constant WINDOW = 15 minutes;
    address internal dave;

    function setUp() public virtual override {
        super.setUp();
        dave = makeAddr("dave");
        _fundAndDeposit(dave, 50_000e6);
    }

    // A's index gaps to `gapA` and alice's A long is liquidated: the lower the gap, the larger her debt
    function _createDebtAt(uint256 gapA) internal returns (uint256 debt) {
        vm.startPrank(admin);
        _commitReveal(cuA, MARKET_A, gapA, bytes32(gapA));
        vm.stopPrank();
        _moveMark(MARKET_A, gapA);
        for (uint256 calls; calls < 100; ++calls) {
            int256 size = clearingHouse.getPosition(alice, MARKET_A).size;
            if (size == 0) break;
            vm.prank(liquidator);
            clearingHouse.liquidate(alice, MARKET_A, uint128(uint256(size)), 0);
            _moveMark(MARKET_A, gapA);
        }
        assertEq(clearingHouse.getPosition(alice, MARKET_A).size, 0, "A not closed");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B liquidatable");
        debt = _debt();
        assertGt(debt, 0, "no debt");
    }

    // dave trades against alice's exit: he sells before a long closes, buys before a short does
    function _davePushes(uint128 size) internal {
        vm.prank(dave);
        clearingHouse.openPosition(MARKET_B, !_aliceLong(), size, 0);
    }

    function _daveCloses() internal {
        int256 size = clearingHouse.getPosition(dave, MARKET_B).size;
        vm.prank(dave);
        clearingHouse.closePosition(MARKET_B, uint128(uint256(size >= 0 ? size : -size)), 0);
    }

    // alice closes her whole B position; returns false if the close was refused: for the moved
    // mark, or, where the mark was moved so far that the close would lose more than her balance,
    // for that loss
    function _aliceTriesFullClose() internal returns (bool closed) {
        vm.prank(alice);
        try clearingHouse.closePosition(MARKET_B, SIZE_B, 0) {
            return true;
        } catch (bytes memory err) {
            assertTrue(
                bytes4(err) == MARK_MOVED || bytes4(err) == bytes4(keccak256("InsufficientQuoteCollateral()")),
                "close failed for another reason"
            );
        }
    }

    // B's mark a tenth better for alice than the index (`premiumBps` = 1_000), or at the index (0)
    function _markWithPremium(uint256 premiumBps) internal pure returns (uint256) {
        return _aliceLong() ? _indexB() * (10_000 + premiumBps) / 10_000 : _indexB() * (10_000 - premiumBps) / 10_000;
    }

    // From one state (a debt of the given size, B's mark as the market left it) the two endings of a
    // sandwich: alice's close is refused and dave, closing again, has gained nothing; or her close
    // goes through and has repaid the whole debt. The close without dave's trade does as it did.
    function _checkSandwich(uint256 gapA, uint256 premiumBps, uint128 daveSize) internal {
        uint256 snap = vm.snapshotState();
        _createDebtAt(gapA);
        _moveMark(MARKET_B, _markWithPremium(premiumBps));

        // no second account: the close goes through, debt left or not
        uint256 plain = vm.snapshotState();
        assertTrue(_aliceTriesFullClose(), "plain close refused");
        uint256 plainLeft = _debt();
        vm.revertToState(plain);

        uint256 daveBefore = _balance(dave);
        _davePushes(daveSize);
        if (_aliceTriesFullClose()) {
            assertEq(_debt(), 0, "sandwiched close went through and left debt");
        } else {
            assertEq(_sizeB(), SIZE_B, "position changed");
            _daveCloses();
            assertLe(_balance(dave), daveBefore, "second account gained from a refused close");
            // with dave gone and the mark traded back, alice closes as she would have
            _moveMark(MARKET_B, _markWithPremium(premiumBps));
            assertTrue(_aliceTriesFullClose(), "close refused with the mark back");
            assertApproxEqAbs(_debt(), plainLeft, 2e6, "debt left differs from the plain close");
        }
        vm.revertToState(snap);
    }
}

/// @notice Finding 1, round 18: a reduction by an account that still owes liquidation debt must start
///         from a mark that was not moved against it. A long's must be at or above the index and the
///         vAMM's highest mark of the last 15 to 30 minutes. The reduction's own price impact is not
///         bounded.
contract AuditFixesPart2Round18_1Test is Round18DebtorMarkBase {
    using stdStorage for StdStorage;

    uint256 internal constant DEEPER_GAP_A = 750e18;
    uint256 internal constant LARGE_GAP_A = 250e18;

    // the reviewer's size: just enough for alice's full sale to fill a hair above index * 0.97
    function _bandEdgeSize() internal view returns (uint128) {
        (uint256 x, uint256 y) = vammB.getReserves();
        uint256 targetFill = RAISED_B * 9700 / 10_000 + 1e14;
        uint256 c = x * y / targetFill * 1e18;
        uint256 xTarget = (_sqrt(uint256(SIZE_B) * SIZE_B + 4 * c) - SIZE_B) / 2;
        return xTarget > x ? uint128(xTarget - x) : 146e18;
    }

    // the reviewer's first case: B's mark stands a tenth over the index, dave sells so that alice's
    // close fills at the old band's floor. Her close is refused, and dave buys back at a loss
    function test_CloseAfterASaleFromAPremiumMarkReverts() public {
        uint256 debt = _createDebtAt(DEEPER_GAP_A);
        _moveMark(MARKET_B, RAISED_B * 110 / 100);
        uint256 snap = vm.snapshotState();
        _aliceCloses(SIZE_B);
        assertEq(_debt(), 0, "unsandwiched close did not repay");
        vm.revertToState(snap);

        uint256 daveBefore = _balance(dave);
        _davePushes(_bandEdgeSize());
        _expectMarkMoved();
        _aliceCloses(SIZE_B);
        vm.prank(alice);
        _expectMarkMoved();
        clearingHouse.openPosition(MARKET_B, false, SIZE_B, 0);
        assertEq(_debt(), debt, "debt changed");

        _daveCloses();
        assertLt(_balance(dave), daveBefore, "second account did not pay for its round trip");
        // his buy-back leaves the mark a rounding unit from where it stood: alice's close goes through
        _aliceCloses(SIZE_B);
        assertEq(_debt(), 0, "close after the round trip left debt");
    }

    // debts of three sizes against the same B position, the mark at a premium and at the index, and
    // a second account selling a little, the reviewer's size, and a lot
    function test_SandwichRevertsOrRepaysForEveryDebtAndSize() public {
        uint256[3] memory gaps = [uint256(1_000e18), 750e18, 500e18];
        uint256[2] memory premiums = [uint256(1_000), 0];
        uint128[3] memory sizes = [uint128(1e15), 146e18, 1_200e18];
        for (uint256 g; g < 3; g++) {
            for (uint256 p; p < 2; p++) {
                for (uint256 s; s < 3; s++) _checkSandwich(gaps[g], premiums[p], sizes[s]);
            }
        }
    }

    function test_SandwichAtTheBandEdgeRevertsOrRepaysForEveryDebt() public {
        uint256[3] memory gaps = [uint256(1_000e18), 750e18, 500e18];
        for (uint256 g; g < 3; g++) {
            uint256 snap = vm.snapshotState();
            _createDebtAt(gaps[g]);
            _moveMark(MARKET_B, RAISED_B * 110 / 100);
            uint128 size = _bandEdgeSize();
            vm.revertToState(snap);
            _checkSandwich(gaps[g], 1_000, size);
        }
    }

    // dave sells in an earlier block and waits. Inside the window his sale still counts. (Alice has
    // backed her margin, so the funding of the wait does not make her long liquidatable.)
    function test_SaleEarlierInTheWindowStillCounts() public {
        _createDebtAt(LARGE_GAP_A);
        _backMargin();
        _moveMark(MARKET_B, RAISED_B * 110 / 100);
        _davePushes(_bandEdgeSize());

        // ten minutes on, in the same bucket
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        _expectMarkMoved();
        _aliceCloses(SIZE_B);
        // and in the next bucket, which still looks back at the one of the sale
        vm.warp((vm.getBlockTimestamp() / WINDOW + 1) * WINDOW + 1);
        _expectMarkMoved();
        _aliceCloses(SIZE_B);
    }

    // The rule's limit. Once the mark has stood for a whole window without a trade it is taken as the
    // market's own. If it is then still at or above the index, the close goes through from it and
    // leaves the debt the lower mark leaves: only a premium over the index that the market did not
    // hold for the window is not protected. Dave carries his short, and the market's response to
    // it, for those 15 to 30 minutes.
    function test_AfterTheWindowAMarkAtOrAboveTheIndexIsTheMarkets() public {
        _createDebtAt(LARGE_GAP_A);
        _backMargin();
        _moveMark(MARKET_B, RAISED_B * 110 / 100);
        _davePushes(_bandEdgeSize());
        assertGe(vammB.getMarkPrice(), RAISED_B, "mark under the index");

        vm.warp((vm.getBlockTimestamp() / WINDOW + 2) * WINDOW + 1);
        (uint256 low, uint256 high) = vammB.markRange();
        assertEq(low, vammB.getMarkPrice(), "range not collapsed to the standing mark");
        assertEq(high, low);
        _aliceCloses(SIZE_B);
        assertEq(_sizeB(), 0);
        assertGt(_debt(), 0, "close repaid everything, the limit is not shown");
    }

    // under the index time does not help: a mark below the index is never one a debtor reduces from
    function test_AfterTheWindowAMarkUnderTheIndexStillReverts() public {
        _createDebtAt(LARGE_GAP_A);
        _backMargin();
        _davePushes(146e18);
        assertLt(vammB.getMarkPrice(), RAISED_B, "mark not under the index");
        vm.warp((vm.getBlockTimestamp() / WINDOW + 2) * WINDOW + 1);
        _expectMarkMoved();
        _aliceCloses(SIZE_B);
    }

    // the reviewer's second case: alice holds exactly the market's minimum size, so she can only
    // close whole. From the mark at the index the close goes through though its own impact is more
    // than the old band and debt is left, and it is paid exactly what the pool at the index pays
    function test_FullCloseAtTheMinimumSizeGoesThroughFromTheIndex() public {
        vm.prank(admin);
        clearingHouse.setRiskParams(MARKET_B, IMR_BPS, MMR_BPS, PENALTY_BPS, PENALTY_CAP, 0, SIZE_B);
        uint256 debt = _createDebtAt(DEEPER_GAP_A);
        vm.expectPartialRevert(bytes4(keccak256("RemainingBelowMinCloseFull()")));
        _aliceCloses(1e18);

        (uint256 x, uint256 y) = vammB.getReserves();
        assertApproxEqRel(y * 1e18 / x, RAISED_B, 1e9, "mark not at the index");
        uint256 atIndex = y * SIZE_B / (x + SIZE_B);
        _aliceCloses(SIZE_B);
        (, uint256 yAfter) = vammB.getReserves();
        assertEq(y - yAfter, atIndex, "fill differs from the pool's at the index");
        assertLt(atIndex * 1e18 / SIZE_B, RAISED_B * 9700 / 10_000, "own impact inside the old band");
        assertEq(_sizeB(), 0);
        assertGt(_debt(), 0, "close repaid everything, nothing was checked");
        assertLt(_debt(), debt, "close repaid nothing");
    }

    // after one step the mark stands under the index: the next waits until it is traded back
    function test_NextStepWaitsForTheMarkToComeBack() public {
        _createDebtAt(DEEPER_GAP_A);
        _backMargin();
        uint256 debt = _debt();
        uint256 step = SIZE_B / 8;
        _aliceCloses(step);
        assertLt(_debt(), debt, "step repaid nothing");
        assertGt(_debt(), 0, "one step repaid everything");
        _expectMarkMoved();
        _aliceCloses(step);
        _moveMark(MARKET_B, RAISED_B);
        _aliceCloses(step);
        assertEq(_sizeB(), SIZE_B - 2 * step);
    }

    // A third party's round trip of a dust size leaves the window's high a hair over the standing
    // mark, and a debtor's reduction that leaves debt waits. It costs the third party two trade fees,
    // lasts at most the window, and anyone can end it by trading the mark back up to that high.
    function test_DustRoundTripDelaysTheDebtorUntilTheMarkIsTradedBack() public {
        _createDebtAt(DEEPER_GAP_A);
        (, uint256 high0) = vammB.markRange();
        vm.startPrank(dave);
        clearingHouse.openPosition(MARKET_B, true, 1e18, 0);
        clearingHouse.closePosition(MARKET_B, 1e18, 0);
        vm.stopPrank();
        (, uint256 high) = vammB.markRange();
        assertGt(high, high0, "round trip left no high");
        _expectMarkMoved();
        _aliceCloses(SIZE_B);

        _tradeMarkTo(dave, MARKET_B, high);
        _aliceCloses(SIZE_B);
        assertEq(_sizeB(), 0);
    }

    // the vAMM's range: every mark a swap started from or ended at in the current bucket and the one
    // before, collapsing to the standing mark once two bucket ends have passed without a swap
    function test_MarkRangeFollowsTheSwapsOfTwoBuckets() public {
        uint256 mark0 = vammB.getMarkPrice();
        (uint256 low, uint256 high) = vammB.markRange();
        assertLe(low, mark0);
        assertGe(high, mark0);

        _tradeMarkTo(bob, MARKET_B, mark0 * 105 / 100);
        uint256 up = vammB.getMarkPrice();
        _tradeMarkTo(bob, MARKET_B, mark0 * 98 / 100);
        uint256 down = vammB.getMarkPrice();
        (low, high) = vammB.markRange();
        assertGe(high, up, "high missed");
        assertLe(low, down, "low missed");

        // next bucket, no swap yet: the last bucket is still looked back at
        vm.warp((vm.getBlockTimestamp() / WINDOW + 1) * WINDOW);
        (low, high) = vammB.markRange();
        assertGe(high, up, "high dropped after one bucket");
        assertLe(low, down);
        // a swap in it keeps the last bucket's range
        _tradeMarkTo(bob, MARKET_B, mark0);
        (low, high) = vammB.markRange();
        assertGe(high, up, "high dropped by the first swap of a bucket");
        assertLe(low, down);

        // the bucket after: the range is what that last swap covered, from `down` up to the mark
        vm.warp((vm.getBlockTimestamp() / WINDOW + 1) * WINDOW);
        (low, high) = vammB.markRange();
        assertEq(low, down, "low is not the mark the last bucket's swap started from");
        assertEq(high, vammB.getMarkPrice(), "high is not the standing mark");

        // two bucket ends without a swap: only the standing mark
        vm.warp((vm.getBlockTimestamp() / WINDOW + 1) * WINDOW);
        (low, high) = vammB.markRange();
        assertEq(low, vammB.getMarkPrice());
        assertEq(high, low);
        // and the first swap after a long quiet starts both buckets from the mark it found
        vm.warp(vm.getBlockTimestamp() + 3 days);
        vm.startPrank(publisher);
        _commitReveal(cuB, ASSET_B, RAISED_B, bytes32(uint256(55)));
        vm.stopPrank();
        uint256 standing = vammB.getMarkPrice();
        _tradeMarkTo(bob, MARKET_B, mark0 * 101 / 100);
        (low, high) = vammB.markRange();
        assertEq(low, standing);
        assertEq(high, vammB.getMarkPrice());
    }

    // A vAMM upgraded to this storage mid-life has the range slots empty. It reads as the standing
    // mark, a debtor's close from the index goes through, and the first swap seeds the range.
    function test_UpgradedVammWithEmptyRangeSlotsStartsFromTheStandingMark() public {
        _createDebtAt(DEEPER_GAP_A);
        // the two range slots follow liveFundingSeconds, the last variable of the earlier layout
        uint256 slot = stdstore.target(address(vammB)).sig("liveFundingSeconds()").find();
        assertTrue(vm.load(address(vammB), bytes32(slot + 1)) != 0, "current range slot not found");
        assertTrue(vm.load(address(vammB), bytes32(slot + 2)) != 0, "previous range slot not found");
        vm.store(address(vammB), bytes32(slot + 1), 0);
        vm.store(address(vammB), bytes32(slot + 2), 0);
        vm.warp(vm.getBlockTimestamp() + 400 days);
        // the index is republished after the gap in time
        vm.startPrank(publisher);
        _commitReveal(cuB, ASSET_B, RAISED_B, bytes32(uint256(77)));
        vm.stopPrank();
        vm.startPrank(admin);
        _commitReveal(cuA, MARKET_A, DEEPER_GAP_A, bytes32(uint256(78)));
        vm.stopPrank();

        uint256 mark = vammB.getMarkPrice();
        (uint256 low, uint256 high) = vammB.markRange();
        assertEq(low, mark, "empty range does not read as the standing mark");
        assertEq(high, mark);

        // funding over the gap may have moved balances; the mark is where it stood, so if it is still
        // at or above the index the close is not refused for it
        if (mark + mark / 1e9 >= RAISED_B && !clearingHouse.isLiquidatable(alice, MARKET_B)) {
            assertTrue(_aliceTriesFullClose(), "close from the standing mark refused");
            (low, high) = vammB.markRange();
            assertEq(high, mark, "first swap did not seed the high from the mark it found");
            assertEq(low, vammB.getMarkPrice(), "first swap did not record the mark it left");
        } else {
            _tradeMarkTo(bob, MARKET_B, mark * 101 / 100);
            (low, high) = vammB.markRange();
            assertEq(low, mark, "first swap did not seed the low from the mark it found");
            assertEq(high, vammB.getMarkPrice());
        }
    }

    // liquidating the debtor's remaining position is not subject to the check: with the mark sold
    // down by a second account, inside the liquidation price band, the keeper's call goes through
    function test_DebtorsPositionIsStillLiquidated() public {
        _createDebtAt(DEEPER_GAP_A);
        _davePushes(100e18);
        _expectMarkMoved();
        _aliceCloses(SIZE_B);
        // B's maintenance margin is raised over what alice's long holds
        vm.prank(admin);
        clearingHouse.setRiskParams(MARKET_B, 5000, 4000, PENALTY_BPS, PENALTY_CAP, 0, 0);
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B not liquidatable");
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_B, SIZE_B, 0);
        assertLt(_sizeB(), SIZE_B, "liquidation did not reduce the position");
    }
}

/// @notice The same for a debtor short, whose close buys: the mark it starts from must be at or below
///         the index and the vAMM's lowest mark of the window.
contract AuditFixesPart2Round18_1ShortTest is Round18DebtorMarkBase {
    function _aliceLong() internal pure override returns (bool) {
        return false;
    }

    function _aliceDeposit() internal pure override returns (uint256) {
        return 720e6;
    }

    function test_ShortSandwichRevertsOrRepaysForEveryDebtAndSize() public {
        uint256[3] memory gaps = [uint256(1_000e18), 750e18, 500e18];
        uint256[2] memory premiums = [uint256(1_000), 0];
        uint128[3] memory sizes = [uint128(1e15), 146e18, 1_200e18];
        for (uint256 g; g < 3; g++) {
            for (uint256 p; p < 2; p++) {
                for (uint256 s; s < 3; s++) _checkSandwich(gaps[g], premiums[p], sizes[s]);
            }
        }
    }

    // a buy that lifts the mark off a discount to the index blocks the short's close while debt
    // would be left, in the same block and later in the window
    function test_CloseOfAShortAfterABuyFromADiscountMarkReverts() public {
        uint256 debt = _createDebtAt(500e18);
        _backMargin();
        debt = _debt();
        assertGt(debt, 0, "backing repaid the debt");
        _moveMark(MARKET_B, LOWERED_B * 90 / 100);
        uint256 step = SIZE_B / 80;
        _davePushes(100e18);
        _expectMarkMoved();
        _aliceCloses(step);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        _expectMarkMoved();
        _aliceCloses(step);
        vm.prank(alice);
        _expectMarkMoved();
        clearingHouse.openPosition(MARKET_B, true, uint128(step), 0);
        assertEq(_debt(), debt, "debt changed");

        // traded back to the window's low, the step goes through
        (uint256 low,) = vammB.markRange();
        _tradeMarkTo(bob, MARKET_B, low);
        _aliceCloses(step);
        assertLt(_debt(), debt, "step repaid nothing");
    }

    // above the index a debtor's short is never reduced while debt would be left
    function test_CloseOfAShortFromAMarkOverTheIndexReverts() public {
        _createDebtAt(500e18);
        _backMargin();
        assertGt(_debt(), 0, "backing repaid the debt");
        _davePushes(146e18);
        assertGt(vammB.getMarkPrice(), LOWERED_B, "mark not over the index");
        vm.warp((vm.getBlockTimestamp() / WINDOW + 2) * WINDOW + 1);
        _expectMarkMoved();
        _aliceCloses(SIZE_B / 80);
    }
}
