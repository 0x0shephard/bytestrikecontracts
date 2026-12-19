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

    /// @notice A close larger than the band allows is cut to the band: the fill stays inside it and
    ///         the rest of the position stays open.
    function test_Finding43_closeThroughFloorIsCappedToBand() public {
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 10 ether, 0, block.timestamp);
        _parkBaseFloor(2 ether);
        uint256 index = _mark();
        (uint256 x0, uint256 y0) = getReserves();

        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 10 ether, 0, block.timestamp);

        (uint256 x1, uint256 y1) = getReserves();
        uint256 filled = x0 - x1;
        assertGt(filled, 2 ether, "fill no larger than the floored swap");
        assertLt(filled, 10 ether, "fill not capped to the band");
        assertEq(getPosition(alice).size, -int256(10 ether - filled), "remainder not kept open");
        assertLe(_avg(int256(filled), int256(y1 - y0)), index * (10_000 + BAND_BPS) / 10_000, "fill outside band");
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
