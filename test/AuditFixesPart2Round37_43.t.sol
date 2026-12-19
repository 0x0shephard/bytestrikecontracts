// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";

/// @notice Finding 43 (closes): a reserve parked on its floor with the mark at the index must not trap
///         a position. A reduction crosses the floor within the market's price band around the index;
///         trades that add exposure still stop at the floor.
contract Round37Finding43CloseFloorTest is BaseTest {
    // The market's price band: min(500, MMR_BPS - LIQUIDATION_PENALTY_BPS) = 100 bps.
    uint256 internal constant BAND_BPS = MMR_BPS - LIQUIDATION_PENALTY_BPS;

    function setUp() public override {
        super.setUp();
        fundAndDeposit(alice, 100_000 * USDC_UNIT);
        fundAndDeposit(bob, 100_000 * USDC_UNIT);
    }

    function _mark() internal view returns (uint256) {
        return vamm.getMarkPrice();
    }

    /// @dev Bob's long parks the base reserve on a floor `room` below it; the index then follows the
    ///      mark, so no arbitrage refills the room.
    function _parkBaseFloor(uint256 room) internal {
        (uint256 x,) = getReserves();
        forceMinReserves(x - room, 0);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, uint128(room + 3 ether), 0, block.timestamp);
        (x,) = getReserves();
        assertEq(x, vamm.minReserveBase(), "base reserve not on its floor");
        setOraclePrice(_mark());
    }

    /// @dev Bob's short parks the quote reserve on a floor about `room` quote below it; the index then
    ///      follows the mark.
    function _parkQuoteFloor(uint256 room) internal {
        (, uint256 y) = getReserves();
        forceMinReserves(0, y - room);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 10 ether, 0, block.timestamp);
        (, y) = getReserves();
        assertLt(y - vamm.minReserveQuote(), 2_000, "quote reserve not on its floor");
        setOraclePrice(_mark());
    }

    function _avg(int256 base, int256 quote) internal pure returns (uint256) {
        uint256 b = uint256(base >= 0 ? base : -base);
        uint256 q = uint256(quote >= 0 ? quote : -quote);
        return q * 1e18 / b;
    }

    /// @notice The auditor's case: a short beside a parked base floor closes in full, inside the band.
    function test_Finding43_shortClosesThroughParkedBaseFloor() public {
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 1 ether, 0, block.timestamp);
        _parkBaseFloor(2 ether);
        uint256 index = _mark();
        (uint256 x0, uint256 y0) = getReserves();

        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 1 ether, 0, block.timestamp);
        assertEq(getPosition(alice).size, 0, "short trapped by the base floor");

        (uint256 x1, uint256 y1) = getReserves();
        assertEq(x0 - x1, 1 ether, "close did not fill in full");
        assertLt(x1, vamm.minReserveBase(), "close did not cross the floor");
        assertLe(_avg(int256(x0 - x1), int256(y1 - y0)), index * (10_000 + BAND_BPS) / 10_000, "fill outside band");
    }

    /// @notice A long beside a parked quote floor closes in full, inside the band.
    function test_Finding43_longClosesThroughParkedQuoteFloor() public {
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1 ether, 0, block.timestamp);
        _parkQuoteFloor(4_000 ether);
        uint256 index = _mark();
        (uint256 x0, uint256 y0) = getReserves();

        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 1 ether, 0, block.timestamp);
        assertEq(getPosition(alice).size, 0, "long trapped by the quote floor");

        (uint256 x1, uint256 y1) = getReserves();
        assertEq(x1 - x0, 1 ether, "close did not fill in full");
        assertLt(y1, vamm.minReserveQuote(), "close did not cross the floor");
        assertGe(_avg(int256(x1 - x0), int256(y0 - y1)), index * (10_000 - BAND_BPS) / 10_000, "fill outside band");
    }

    /// @notice An opposite-side openPosition that only reduces the position also crosses the floor.
    function test_Finding43_reductionThroughOpenPositionCrossesFloor() public {
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 1 ether, 0, block.timestamp);
        _parkBaseFloor(2 ether);

        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1 ether, 0, block.timestamp);
        assertEq(getPosition(alice).size, 0, "reduction trapped by the base floor");
    }

    /// @notice Trades that add exposure still stop at the floor, before and after a close crossed it.
    function test_Finding43_addingTradesStillStopAtFloor() public {
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 1 ether, 0, block.timestamp);
        _parkBaseFloor(2 ether);

        vm.prank(bob);
        vm.expectRevert(bytes("Reserve base depleted"));
        clearingHouse.openPosition(ETH_PERP, true, 1 ether, 0, block.timestamp);

        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 1 ether, 0, block.timestamp);

        vm.prank(bob);
        vm.expectRevert(bytes("Reserve base depleted"));
        clearingHouse.openPosition(ETH_PERP, true, 1 ether, 0, block.timestamp);
    }

    /// @notice A close larger than the band allows is cut where the mark reaches the band edge: the
    ///      mark and the fill stay inside the band and the rest of the position stays open. Once
    ///      arbitrage brings the mark back, the rest closes in further parts.
    function test_Finding43_closeThroughFloorIsCappedToBand() public {
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 30 ether, 0, block.timestamp);
        _parkBaseFloor(2 ether);
        uint256 index = _mark();
        uint256 hi = index * (10_000 + BAND_BPS) / 10_000;
        (uint256 x0, uint256 y0) = getReserves();

        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 30 ether, 0, block.timestamp);

        (uint256 x1, uint256 y1) = getReserves();
        uint256 filled = x0 - x1;
        assertGt(filled, 2 ether, "fill no larger than the floored swap");
        assertLt(filled, 30 ether, "fill not capped to the band");
        assertEq(getPosition(alice).size, -int256(30 ether - filled), "remainder not kept open");
        assertLe(_mark(), hi, "mark left the band");
        assertGt(_mark(), index * (10_000 + BAND_BPS - 1) / 10_000, "cap well short of the band edge");
        assertLe(_avg(int256(filled), int256(y1 - y0)), hi, "fill outside band");

        // Arbitrage shorts the mark back to the index; the rest of the position closes.
        address carol = makeAddr("carol");
        fundAndDeposit(carol, 100_000 * USDC_UNIT);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, uint128(filled), 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, uint128(30 ether - filled), 0, block.timestamp);
        assertLt(-getPosition(alice).size, int256(30 ether - filled), "rest did not close further");
        assertLe(_mark(), hi, "mark left the band");
    }

    /// @notice From a mark far on the position's good side, the close stops where the mark reaches
    ///         the band edge: it cannot carry the mark (and the reserves) past it.
    function test_Finding43_closeFromFarSideStopsAtBandEdge() public {
        address carol = makeAddr("carol");
        fundAndDeposit(alice, 1_000_000 * USDC_UNIT);
        fundAndDeposit(carol, 1_000_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 400 ether, 0, block.timestamp);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, true, 200 ether, 0, block.timestamp);
        (uint256 x0,) = getReserves();
        forceMinReserves(x0 - 50 ether, 0);
        setOraclePrice(2_000 ether);
        assertLt(_mark(), 1_500 ether, "mark not far below the index");

        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 400 ether, 0, block.timestamp);
        assertLt(getPosition(alice).size, 0, "close not capped");
        assertLe(_mark(), 2_000 ether * (10_000 + BAND_BPS) / 10_000, "mark carried past the band");
    }

    /// @notice A close through the floor leaves the mark inside the band, so another short beside it
    ///         can still be liquidated (the liquidation's mark check passes after it).
    function test_Finding43_closeThroughFloorKeepsLiquidationsOpen() public {
        address carol = makeAddr("carol");
        fundAndDeposit(carol, 110 * USDC_UNIT);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 1 ether, 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 30 ether, 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, 20_000 * USDC_UNIT);
        _parkBaseFloor(2 ether);

        // The index rises 6% above carol's entry: she falls under maintenance, and alice's close has
        // room up to the band.
        uint256 index = getPosition(carol).entryPriceX18 * 10_600 / 10_000;
        setOraclePrice(index);
        assertTrue(isLiquidatable(carol), "carol not liquidatable");

        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 30 ether, 0, block.timestamp);
        (uint256 x,) = getReserves();
        assertLt(x, vamm.minReserveBase(), "close did not cross the floor");
        assertLe(_mark(), index * (10_000 + BAND_BPS) / 10_000, "mark left the band");

        vm.prank(liquidator);
        clearingHouse.liquidate(carol, ETH_PERP, 1 ether, 0);
        assertEq(getPosition(carol).size, 0, "liquidation held up by the close");
    }

    /// @notice A flip whose closing swap crosses the floor ends at the close: the opening swap (new
    ///         exposure, which the floor stops) is skipped instead of reverting the trade.
    function test_Finding43_flipEndsAtACrossingClose() public {
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 1 ether, 0, block.timestamp);
        _parkBaseFloor(2 ether);

        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 2 ether, 0, block.timestamp);
        assertEq(getPosition(alice).size, 0, "flip did not end at the close");
        (uint256 x,) = getReserves();
        assertLt(x, vamm.minReserveBase(), "closing swap did not cross");
    }

    /// @notice With the mark already past the band against the position, the close does not cross the
    ///         floor: arbitrage at that price refills the room.
    function test_Finding43_markPastBandKeepsFloor() public {
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 1 ether, 0, block.timestamp);
        uint256 indexBefore = _mark();
        (uint256 x,) = getReserves();
        forceMinReserves(x - 6 ether, 0);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 10 ether, 0, block.timestamp);
        setOraclePrice(indexBefore);
        assertGt(_mark(), indexBefore * (10_000 + BAND_BPS) / 10_000, "mark not past the band");

        vm.prank(alice);
        vm.expectRevert(bytes("Reserve base depleted"));
        clearingHouse.closePosition(ETH_PERP, 1 ether, 0, block.timestamp);
    }

    /// @notice Without floors the close takes the ordinary floored swap.
    function test_Finding43_noFloorClosesAsBefore() public {
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 1 ether, 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 1 ether, 0, block.timestamp);
        assertEq(getPosition(alice).size, 0);
    }
}
