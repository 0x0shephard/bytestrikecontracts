// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";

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
