// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";

/// @notice Audit finding 101, round 38: getAccountValue reports the account's equity: balances at
///         par less the haircut (disabled tokens too), plus unrealized PnL and pending funding, less
///         funding debt and owed penalty shares, without subtracting the margin reserved in them.
contract Round38Finding101Test is BaseTest {
    function _pnl(address account) internal view returns (int256) {
        IClearingHouse.PositionView memory p = clearingHouse.getPosition(account, ETH_PERP);
        return (int256(oracle.getPrice()) - int256(p.entryPriceX18)) * p.size / 1e18;
    }

    /// A fully allocated, solvent account reports its balance plus its PnL, not 0.
    function test_FullyAllocatedAccountReportsEquity() public {
        fundAndDeposit(alice, 1_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        clearingHouse.withdraw(address(usdc), getCollateralBalance(alice) - clearingHouse._totalReservedMargin(alice));
        vm.stopPrank();
        uint256 balance = getCollateralBalance(alice);
        assertGt(balance, 0);
        assertEq(clearingHouse.getAccountValue(alice), int256(balance) + _pnl(alice));

        setOraclePrice(2_100e18);
        assertEq(clearingHouse.getAccountValue(alice), int256(balance) + _pnl(alice));
        assertGt(_pnl(alice), 0);
    }

    /// A balance in a disabled quote token still counts.
    function test_DisabledTokenStillCounts() public {
        fundAndDeposit(alice, 1_000e18);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.enabled = false;
        vm.prank(admin);
        vault.setCollateralParams(address(usdc), cfg);
        assertEq(clearingHouse.getAccountValue(alice), int256(1_000e18));
    }

    /// Pending funding is counted before it is settled: settling it moves the balance, not the value.
    function test_PendingFundingCounted() public {
        fundAndDeposit(alice, 10_000e18);
        fundAndDeposit(bob, 10_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 20e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);
        skipTime(8 hours);
        oracle.setPrice(INITIAL_ETH_PRICE);
        int256 before = clearingHouse.getAccountValue(alice);
        uint256 balanceBefore = getCollateralBalance(alice);
        settleFunding(alice);
        assertLt(getCollateralBalance(alice), balanceBefore, "no funding paid");
        assertApproxEqAbs(clearingHouse.getAccountValue(alice), before, 2);
    }
}
