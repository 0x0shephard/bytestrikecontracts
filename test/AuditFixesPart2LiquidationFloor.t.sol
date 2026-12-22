// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";

/// @notice Finding 43: a trade that parks a vAMM reserve on its floor cannot block liquidations.
contract AuditFixesPart2LiquidationFloorTest is BaseTest {
    function setUp() public override {
        super.setUp();
        fundAndDeposit(alice, 1_300 * USDC_UNIT);
        fundAndDeposit(bob, 100_000 * USDC_UNIT);
    }

    /// @notice An oversized short parks the quote reserve on its floor; the long is still liquidated.
    function test_Finding43_longLiquidationPassesParkedQuoteFloor() public {
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10 ether, 0, block.timestamp);
        setOraclePrice(1_925 ether);
        assertTrue(isLiquidatable(alice));

        // Floor 100 quote below the reserve; bob's oversized short fills to it.
        (, uint256 y) = getReserves();
        forceMinReserves(0, y - 100 ether);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 10 ether, 0, block.timestamp);
        (, y) = getReserves();
        // The clamped fill takes the largest base amount the curve prices within the capacity (audit
        // finding 75), so the reserve stops less than one base wei's worth (about 2,000 quote wei)
        // above the floor instead of exactly on it.
        assertGe(y, vamm.minReserveQuote(), "quote reserve below its floor");
        assertLt(y - vamm.minReserveQuote(), 2_000, "quote reserve parked on its floor");

        // Non-restoring trades on that side still hit the floor (mark below index); mark-restoring
        // sells through a floor-parked quote reserve are allowed (#43a / CL-34).
        uint256 snap = vm.snapshotState();
        setOraclePrice(vamm.getMarkPrice() + 1 ether);
        vm.prank(bob);
        vm.expectRevert(bytes("Reserve quote depleted"));
        clearingHouse.openPosition(ETH_PERP, false, 1 ether, 0, block.timestamp);
        vm.revertToState(snap);

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10 ether, 0);
        assertEq(getPosition(alice).size, 0, "long not liquidated");
    }

    /// @notice An oversized long parks the base reserve on its floor; the short is still liquidated.
    function test_Finding43_shortLiquidationPassesParkedBaseFloor() public {
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 10 ether, 0, block.timestamp);
        setOraclePrice(2_075 ether);
        assertTrue(isLiquidatable(alice));

        (uint256 x,) = getReserves();
        forceMinReserves(x - 0.05 ether, 0);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 10 ether, 0, block.timestamp);
        (x,) = getReserves();
        assertEq(x, vamm.minReserveBase(), "base reserve parked on its floor");

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10 ether, 0);
        assertEq(getPosition(alice).size, 0, "short not liquidated");
    }

    /// @notice Only the ClearingHouse can trade through the floors.
    function test_Finding43_liquidationSwapIsClearingHouseOnly() public {
        vm.expectRevert(bytes("Not CH"));
        vamm.liquidationSwap(true, 1 ether, 0);
    }
}
