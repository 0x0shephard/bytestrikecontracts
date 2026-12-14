// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "test/BaseTest.sol";
import {ClearingHouse} from "src/ClearingHouse.sol";
import {ICollateralVault} from "src/Interfaces/ICollateralVault.sol";

/// @notice Finding 24: depositMargin is bounded by the shortfall at the index, which a pushed mark
///         cannot enlarge, and the amount stays locked against removeMargin.
contract AuditFixesPart2Rescan24Test is BaseTest {
    uint128 internal constant ALICE_SIZE = 100e18;
    uint128 internal constant BOB_SIZE = 10e18;
    uint256 internal constant TOP_UP = 200e18;

    function _openFullyAllocated() internal {
        fundAndDeposit(alice, 36_000e18);
        fundAndDeposit(bob, 10_000e18);
        fundUser(alice, 1_000e18);
        vm.prank(alice);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, ALICE_SIZE, 0, block.timestamp);
        uint256 initialFree = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), initialFree);

        // The operator fixes both caps at their current levels and pauses ordinary deposits.
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.accountCap = vault.balanceOf(alice, address(usdc));
        cfg.cap = usdc.balanceOf(address(vault));
        vm.startPrank(admin);
        vault.setCollateralParams(address(usdc), cfg);
        // only setPause changes a registered token's pause flags
        vault.setPause(address(usdc), true, cfg.withdrawPaused);
        vm.stopPrank();
    }

    function test_RaisedMarkDoesNotEnlargeTheTopUp() public {
        _openFullyAllocated();
        uint256 oldMark = vamm.getMarkPrice();
        uint256 balanceBefore = vault.balanceOf(alice, address(usdc));

        // A second account pushes the mark up; the index and Alice's equity are unchanged.
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, BOB_SIZE, 0, block.timestamp);
        assertGt(vamm.getMarkPrice(), oldMark, "mark did not rise");

        vm.prank(alice);
        vm.expectRevert(ClearingHouse.ExceedsMarginTopUp.selector);
        clearingHouse.depositMargin(ETH_PERP, TOP_UP);
        assertEq(vault.balanceOf(alice, address(usdc)), balanceBefore, "deposit went past the caps");
    }

    function test_TopUpStaysLockedUntilThePositionIsReduced() public {
        _openFullyAllocated();
        IClearingHousePosition memory before_ = _pos();

        // The index falls: the long is short of its initial margin at the index and may be topped up.
        setOraclePrice(INITIAL_ETH_PRICE * 98 / 100);
        vm.prank(alice);
        clearingHouse.depositMargin(ETH_PERP, TOP_UP);
        (uint256 locked, uint256 lockedSize) = clearingHouse.marginLocks(alice, ETH_PERP);
        assertEq(locked, TOP_UP, "top-up not locked");
        assertEq(lockedSize, ALICE_SIZE);
        assertEq(_pos().margin, before_.margin + TOP_UP);

        // The index recovers. The top-up may not leave through removeMargin as free collateral
        // above the caps.
        setOraclePrice(INITIAL_ETH_PRICE);
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.MarginTopUpLocked.selector);
        clearingHouse.removeMargin(ETH_PERP, TOP_UP);
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.MarginTopUpLocked.selector);
        clearingHouse.removeMargin(ETH_PERP, 1e18);

        // Closing the position ends the lock and releases its margin.
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, ALICE_SIZE, 0, block.timestamp);
        (locked, lockedSize) = clearingHouse.marginLocks(alice, ETH_PERP);
        assertEq(locked, 0, "lock outlived the position");
        assertEq(lockedSize, 0);
        assertEq(clearingHouse._totalReservedMargin(alice), 0);
    }

    struct IClearingHousePosition {
        uint256 margin;
    }

    function _pos() internal view returns (IClearingHousePosition memory p) {
        p.margin = clearingHouse.getPosition(alice, ETH_PERP).margin;
    }
}
