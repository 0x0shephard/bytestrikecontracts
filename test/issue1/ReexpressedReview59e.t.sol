// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";

/// @notice Regression for finding 59 (mitigation review): a position that is owed funding and pays no
/// holding fee. The settlement books the credit as margin at its haircut value, capped at par, so with the
/// quote token below par the credit backs less margin than its nominal amount. The health check replays
/// that credit the same way, so `isLiquidatable` and `getMarginRatio` read the same before and after the
/// position is settled.
/// Re-expression of archive/legacy-issue1-tests/AuditFixesPart2Review59e.t.sol under the issue 1
/// redesign (pending credits are paid only from the market's funding pot).
contract ReexpressedReview59eTest is BaseTest {
    uint128 internal constant ALICE_SIZE = 10e18;

    address internal keeper;

    function setUp() public override {
        super.setUp();
        keeper = makeAddr("funding keeper");

        fundAndDeposit(bob, 2_000_000e18);
        fundAndDeposit(alice, 2_000e18);

        // bob's long puts the mark above the index, so alice's short is owed funding
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 100e18, 0, block.timestamp);
        _topUpMargin(bob, ETH_PERP, 100_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, ALICE_SIZE, 0, block.timestamp);

        (uint256 feeRate,,) = clearingHouse.holdingFees(ETH_PERP);
        assertEq(feeRate, 0, "holding fee set");

        uint256 t = vm.getBlockTimestamp();
        for (uint256 i = 0; i < 48; i++) {
            t += 1 hours;
            vm.warp(t);
            setOraclePrice(INITIAL_ETH_PRICE);
            clearingHouse.settleFunding(ETH_PERP, keeper);
        }
    }

    function _settledState() internal returns (uint256 ratio, bool liquidatable, uint256 credit) {
        // Issue 1 redesign: a receiver is paid only from the pot, so the payer (bob) settles first.
        clearingHouse.settleFunding(ETH_PERP, bob);
        return _settledStateNoPayer();
    }

    function _settledStateNoPayer() internal returns (uint256 ratio, bool liquidatable, uint256 credit) {
        uint256 snap = vm.snapshotState();
        uint256 balance = getCollateralBalance(alice);
        clearingHouse.settleFunding(ETH_PERP, alice);
        credit = getCollateralBalance(alice) - balance;
        ratio = clearingHouse.getMarginRatio(alice, ETH_PERP);
        liquidatable = clearingHouse.isLiquidatable(alice, ETH_PERP);
        vm.revertToState(snap);
    }

    function test_PendingCreditReadsAtItsSettledValue() public {
        // the quote token backs margin at 0.90 (a 10% haircut): a funding credit backs 10% less margin
        // than its amount
        setQuoteMarginValue(0.9e18);

        // the index rises against the short until the settled position is liquidatable
        uint256 index = INITIAL_ETH_PRICE;
        bool flagged;
        for (uint256 i = 0; i < 400; i++) {
            setOraclePrice(index);
            (uint256 ratio, bool liquidatable, uint256 credit) = _settledState();
            assertGt(credit, 0, "short is not owed funding");
            assertEq(getPosition(alice).fundingDebt, 0, "debt carried");

            // unsettled, the view reads what the settlement would leave
            assertEq(clearingHouse.getMarginRatio(alice, ETH_PERP), ratio, "margin ratio differs from the settled one");
            assertEq(clearingHouse.isLiquidatable(alice, ETH_PERP), liquidatable, "health differs from the settled one");

            if (liquidatable) {
                flagged = true;
                break;
            }
            index += 5e18;
        }
        assertTrue(flagged, "short never became liquidatable");

        // a keeper can liquidate it without anyone settling it first
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
    }

    function test_PendingCreditAtParIsUnchanged() public {
        (uint256 ratio, bool liquidatable, uint256 credit) = _settledState();
        assertGt(credit, 0, "short is not owed funding");
        assertEq(clearingHouse.getMarginRatio(alice, ETH_PERP), ratio, "margin ratio differs from the settled one");
        assertEq(clearingHouse.isLiquidatable(alice, ETH_PERP), liquidatable, "health differs from the settled one");
    }

    /// @dev Issue 1 redesign: with the payer unsettled the pot is empty; the settlement pays nothing and
    ///      keeps the credit as a claim, and the views read exactly that.
    function test_UnfundedPendingCreditReadsAsSettled() public {
        assertEq(clearingHouse.fundingPot(ETH_PERP), 0, "pot funded");
        (uint256 ratio, bool liquidatable, uint256 credit) = _settledStateNoPayer();
        assertEq(credit, 0, "credit paid from an empty pot");
        assertEq(clearingHouse.getMarginRatio(alice, ETH_PERP), ratio, "margin ratio differs from the settled one");
        assertEq(clearingHouse.isLiquidatable(alice, ETH_PERP), liquidatable, "health differs from the settled one");

        // a partly funded pot: bob settles, then part of the pot is taken by a first claim read
        clearingHouse.settleFunding(ETH_PERP, bob);
        assertGt(clearingHouse.fundingPot(ETH_PERP), 0, "payer paid nothing into the pot");
        (ratio, liquidatable, credit) = _settledStateNoPayer();
        assertGt(credit, 0, "funded credit not paid");
        assertEq(clearingHouse.getMarginRatio(alice, ETH_PERP), ratio, "funded: margin ratio differs");
        assertEq(clearingHouse.isLiquidatable(alice, ETH_PERP), liquidatable, "funded: health differs");
    }
}
