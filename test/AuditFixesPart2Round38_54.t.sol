// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {SixDecimalQuoteBase} from "./SixDecimalQuoteBase.sol";

/// @notice Audit finding 54, round 38: a flip by a fully allocated trader pays its fee from the margin
///         the old position leaves above the new position's initial margin.
contract Round38Finding54Test is BaseTest {
    function _free(address user) internal view returns (uint256) {
        uint256 bal = vault.balanceOf(user, address(usdc));
        uint256 reserved = clearingHouse._totalReservedMargin(user);
        return bal > reserved ? bal - reserved : 0;
    }

    /// @dev Alice holds a 10 ETH long with no free collateral.
    function _fullyAllocatedLong() internal {
        fundAndDeposit(alice, 5_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, vm.getBlockTimestamp());
        clearingHouse.withdraw(address(usdc), _free(alice));
        vm.stopPrank();
        assertEq(_free(alice), 0);
    }

    /// A profitable flip to a smaller short releases the realized profit beyond the new position's
    /// requirement, so the fee is paid and the flip goes through in one call.
    function test_ProfitableFlipByFullyAllocatedTrader() public {
        _fullyAllocatedLong();
        // The mark and the index rise ~10%
        fundAndDeposit(bob, 100_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 50e18, 0, vm.getBlockTimestamp());
        setOraclePrice(getMarkPrice());

        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 11e18, 0, vm.getBlockTimestamp());
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, -1e18);
        assertGt(_free(alice), 0);
    }

    /// A flip to a smaller short at an unchanged price pays its fee from the margin the old position
    /// leaves above the new position's requirement.
    function test_DownsizingFlipByFullyAllocatedTrader() public {
        _fullyAllocatedLong();
        uint256 marginBefore = clearingHouse.getPosition(alice, ETH_PERP).margin;
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 11e18, 0, vm.getBlockTimestamp());
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, -1e18);
        // Only the fee left the margin
        assertLt(clearingHouse.getPosition(alice, ETH_PERP).margin, marginBefore);
        assertGt(clearingHouse.getPosition(alice, ETH_PERP).margin, marginBefore - 30e18);
    }
}

/// @notice Audit finding 54, round 38, on a 6-decimal quote token: the flip's release counts the fee
///         in the whole token units it collects, so a fully allocated trader's flip with no realized
///         profit frees enough units for its fee.
contract Round38Finding54SixDecimalTest is SixDecimalQuoteBase {
    /// @dev Alice opens a 1 ETH long and keeps only the units backing her reserved margin; with
    ///      `exact`, a top-up first makes the reserved margin a whole number of units (e = 0).
    function _allocatedLong(bool exact) internal {
        _deposit6(alice, 1_000 * U6);
        vm.prank(alice);
        clearingHouse.openPosition(M6, true, 1e18, 0, vm.getBlockTimestamp());
        index6.setPrice(vamm6.getMarkPrice());
        if (exact) {
            uint256 add = (UNIT6_X18 - clearingHouse._totalReservedMargin(alice) % UNIT6_X18) % UNIT6_X18;
            if (add != 0) {
                vm.prank(alice);
                clearingHouse.addMargin(M6, add);
            }
            assertEq(clearingHouse._totalReservedMargin(alice) % UNIT6_X18, 0);
        }
        _withdrawFree6(alice);
    }

    function _flipToSmallShort() internal {
        vm.prank(alice);
        clearingHouse.openPosition(M6, false, 1.1e18, 0, vm.getBlockTimestamp());
        assertEq(clearingHouse.getPosition(alice, M6).size, -0.1e18);
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        assertGe(vault.balanceOf(alice, address(usdc6)) * UNIT6_X18, reserved, "reserved margin unbacked");
    }

    /// Reserved margin a whole number of units: a fee of a fraction of a unit beyond whole units
    /// used to free one unit less than the fee took.
    function test_SixDecimalDownsizingFlipWholeUnitReserve() public {
        _allocatedLong(true);
        _flipToSmallShort();
    }

    /// Reserved margin as the position left it (any fraction of a unit), at several flip sizes.
    function test_SixDecimalDownsizingFlipAnyReserve() public {
        _allocatedLong(false);
        uint128[3] memory sizes = [uint128(1.1e18), 1.37e18 + 12_345, 1.6e18 + 1];
        for (uint256 i = 0; i < sizes.length; i++) {
            uint256 snap = vm.snapshotState();
            vm.prank(alice);
            clearingHouse.openPosition(M6, false, sizes[i], 0, vm.getBlockTimestamp());
            assertEq(clearingHouse.getPosition(alice, M6).size, 1e18 - int256(uint256(sizes[i])));
            vm.revertToState(snap);
        }
    }
}
