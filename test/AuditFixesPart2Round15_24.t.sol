// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";

/// @notice Finding 24, round 15: the depositMargin lock follows the position down. Each reduction
///         scales the stored lock with the size that stays open, so the share of a top-up that a
///         partial close released is not locked again when the position grows back, and a flip,
///         which closes the topped-up position, ends the lock.
contract AuditFixesPart2Round15_24Test is BaseTest {
    uint128 internal constant SIZE = 100e18;
    uint128 internal constant HALF = 50e18;
    uint256 internal constant TOP_UP = 200e18;
    uint256 internal constant ADDED = 300e18;
    uint256 internal constant REMOVED = 250e18;

    // alice opens a 100 base long, the index falls 2% and she tops the long up by 200, which is locked
    function _openAndTopUp() internal {
        fundAndDeposit(alice, 40_000e18);
        fundUser(alice, 1_000e18);
        vm.prank(alice);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, block.timestamp);
        setOraclePrice(INITIAL_ETH_PRICE * 98 / 100);
        vm.prank(alice);
        clearingHouse.depositMargin(ETH_PERP, TOP_UP);
        (uint256 locked, uint256 lockedSize) = clearingHouse.marginLocks(alice, ETH_PERP);
        assertEq(locked, TOP_UP);
        assertEq(lockedSize, SIZE);
        setOraclePrice(INITIAL_ETH_PRICE);
    }

    function test_LockShrinksWithAPartialCloseAndDoesNotReviveOnReopen() public {
        _openAndTopUp();

        // alice halves the long: half of the margin, the top-up's half included, is released
        uint256 marginBefore = clearingHouse.getPosition(alice, ETH_PERP).margin;
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, HALF, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).margin, marginBefore - marginBefore * HALF / SIZE);
        (uint256 locked, uint256 lockedSize) = clearingHouse.marginLocks(alice, ETH_PERP);
        assertEq(locked, TOP_UP / 2, "lock not scaled with the close");
        assertEq(lockedSize, HALF);

        // she buys the half back, reserving its initial margin from her own free balance: the lock
        // stays at the half of the top-up that is still in the margin
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, HALF, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, int256(uint256(SIZE)));
        (locked,) = clearingHouse.marginLocks(alice, ETH_PERP);
        assertEq(locked, TOP_UP / 2, "released share locked again");

        // alice adds 300 of her free balance as ordinary margin; removing 250 of it leaves the position
        // above its initial margin by more than the locked half and goes through
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, ADDED);
        int256 equityAfter = _imrEquityAfter(REMOVED);
        int256 required = int256(_requiredMargin());
        assertGe(equityAfter - required, int256(TOP_UP / 2), "removal would also exceed the lock");
        assertLt(equityAfter - required, int256(TOP_UP), "removal fits the whole top-up");
        uint256 margin = clearingHouse.getPosition(alice, ETH_PERP).margin;
        vm.prank(alice);
        clearingHouse.removeMargin(ETH_PERP, REMOVED);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).margin, margin - REMOVED);

        // the half of the top-up still in the position stays locked: margin can leave only down to
        // the initial margin plus that half
        uint256 spare = uint256(_imrEquityAfter(0) - required);
        assertGe(spare, TOP_UP / 2);
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.MarginTopUpLocked.selector);
        clearingHouse.removeMargin(ETH_PERP, spare - TOP_UP / 2 + 1);
        if (spare > TOP_UP / 2) {
            vm.prank(alice);
            clearingHouse.removeMargin(ETH_PERP, spare - TOP_UP / 2);
        }
    }

    function test_LockShrinksWithAReductionThroughOpenPosition() public {
        _openAndTopUp();
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, SIZE / 4, 0, block.timestamp);
        (uint256 locked, uint256 lockedSize) = clearingHouse.marginLocks(alice, ETH_PERP);
        assertEq(locked, TOP_UP * 3 / 4);
        assertEq(lockedSize, SIZE * 3 / 4);
    }

    function test_LockScalesFromTheSizeBeforeTheReductionAfterAnIncrease() public {
        _openAndTopUp();
        // the long grows by half on fresh margin, then half of the grown position is closed: half of
        // the whole margin, and so half of the top-up, is released
        fundAndDeposit(alice, 400_000e18);
        vm.startPrank(alice);
        clearingHouse.addMargin(ETH_PERP, 20_000e18);
        clearingHouse.openPosition(ETH_PERP, true, HALF, 0, block.timestamp);
        vm.stopPrank();
        (uint256 locked,) = clearingHouse.marginLocks(alice, ETH_PERP);
        assertEq(locked, TOP_UP, "an increase changed the lock");
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, (SIZE + HALF) / 2, 0, block.timestamp);
        uint256 lockedSize;
        (locked, lockedSize) = clearingHouse.marginLocks(alice, ETH_PERP);
        assertEq(locked, TOP_UP / 2, "lock not scaled from the grown size");
        assertEq(lockedSize, (SIZE + HALF) / 2);
    }

    function test_FlipEndsTheLock() public {
        _openAndTopUp();
        // the flip closes the topped-up long; the short it opens is a new position
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, SIZE + HALF, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, -int256(uint256(HALF)));
        (uint256 locked, uint256 lockedSize) = clearingHouse.marginLocks(alice, ETH_PERP);
        assertEq(locked, 0, "lock survived the flip");
        assertEq(lockedSize, 0);

        // flipping back and growing does not bring it back
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE + HALF, 0, block.timestamp);
        (locked,) = clearingHouse.marginLocks(alice, ETH_PERP);
        assertEq(locked, 0, "lock revived after the flip");
    }

    function test_CloseEndsTheLock() public {
        _openAndTopUp();
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, SIZE, 0, block.timestamp);
        (uint256 locked, uint256 lockedSize) = clearingHouse.marginLocks(alice, ETH_PERP);
        assertEq(locked + lockedSize, 0);
    }

    function test_LockShrinksWithAPartialLiquidation() public {
        _openAndTopUp();

        // the index falls on, the mark follows and a keeper liquidates a part of the long
        setOraclePrice(INITIAL_ETH_PRICE * 90 / 100);
        fundAndDeposit(bob, 1_000_000e18);
        (uint256 x, uint256 y) = getReserves();
        uint256 xTarget = _sqrtBase((x * y / oracle.getPrice()) * 1e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, uint128(xTarget - x), 0, block.timestamp);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "long not liquidatable");
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, SIZE, 0);

        uint256 left = uint256(clearingHouse.getPosition(alice, ETH_PERP).size);
        (uint256 locked, uint256 lockedSize) = clearingHouse.marginLocks(alice, ETH_PERP);
        if (left == 0) {
            assertEq(locked + lockedSize, 0);
        } else {
            assertLt(left, SIZE, "nothing liquidated");
            assertEq(lockedSize, left);
            // Scaled with the size left, then spent by the margin the remainder lost beyond its share
            // (the realized loss over the slice's margin, the penalty cut): never above either.
            assertLe(locked, TOP_UP * left / SIZE + 1, "lock not scaled with the liquidation");
            assertLe(locked, clearingHouse.getPosition(alice, ETH_PERP).margin, "lock above the margin left");
        }
    }

    // margin left after removing `amount` plus min(unrealized PnL at the index, 0), as removeMargin values it
    // while the vault balance backs every reserved unit
    function _imrEquityAfter(uint256 amount) internal view returns (int256) {
        uint256 reserved = clearingHouse._totalReservedMargin(alice) - amount;
        assertGe(vault.balanceOf(alice, address(usdc)), reserved, "balance does not back the margin");
        int256 size = clearingHouse.getPosition(alice, ETH_PERP).size;
        uint256 entry = clearingHouse.getPosition(alice, ETH_PERP).entryPriceX18;
        int256 pnl = (int256(oracle.getPrice()) - int256(entry)) * size / 1e18;
        int256 margin = int256(clearingHouse.getPosition(alice, ETH_PERP).margin - amount);
        return margin + (pnl < 0 ? pnl : int256(0));
    }

    // initial margin of the whole position at the higher of mark and index
    function _requiredMargin() internal view returns (uint256) {
        uint256 mark = vamm.getMarkPrice();
        uint256 index = oracle.getPrice();
        uint256 price = mark > index ? mark : index;
        return uint256(SIZE) * price / 1e18 * IMR_BPS / 10_000;
    }
}
