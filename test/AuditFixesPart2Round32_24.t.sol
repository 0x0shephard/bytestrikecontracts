// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";

// Finding 24, round 32: margin a position loses without a size change spends its depositMargin
// lock first, so the lock never holds back margin the trader adds later.

contract Round32Finding24Test is BaseTest {
    uint128 internal constant SIZE = 10e18;
    uint256 internal constant TOP_UP = 50e18;
    uint256 internal constant ADDED = 1_000e18;
    uint256 internal constant LOW_INDEX = 1_990e18;

    function _openFullyAllocated() internal {
        fundAndDeposit(alice, 2_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, block.timestamp);
        fundAndDeposit(bob, 5_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);
        uint256 free = getCollateralBalance(alice) - clearingHouse._totalReservedMargin(alice);
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), free);
    }

    function _topUpAfterIndexDrop() internal {
        setOraclePrice(LOW_INDEX);
        fundUser(alice, TOP_UP);
        vm.startPrank(alice);
        usdc.approve(address(vault), type(uint256).max);
        clearingHouse.depositMargin(ETH_PERP, TOP_UP);
        vm.stopPrank();
    }

    function _fundingRuns(uint256 n) internal {
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i; i < n; i++) {
            t += 1 hours;
            vm.warp(t);
            setOraclePrice(LOW_INDEX);
            clearingHouse.settleFunding(ETH_PERP, alice);
        }
    }

    function _locked() internal view returns (uint256 locked) {
        (locked,) = clearingHouse.marginLocks(alice, ETH_PERP);
    }

    // equity above the initial margin removeMargin measures: margin + min(pnl at the index, 0) - requirement
    function _room() internal view returns (int256) {
        IClearingHouse.PositionView memory p = clearingHouse.getPosition(alice, ETH_PERP);
        uint256 index = oracle.getPrice();
        int256 pnl = (int256(index) - int256(p.entryPriceX18)) * p.size / 1e18;
        int256 equity = int256(p.margin) + (pnl < 0 ? pnl : int256(0));
        uint256 mark = vamm.getMarkPrice();
        uint256 price = mark > index ? mark : index;
        return equity - int256(uint256(SIZE) * price / 1e18 * IMR_BPS / 10_000);
    }

    /// @dev The review's scenario: funding spends the top-up, so margin added later can be removed.
    function test_FundingSpendsLockSoAddedMarginIsRemovable() public {
        _openFullyAllocated();
        uint256 marginBeforeTopUp = clearingHouse.getPosition(alice, ETH_PERP).margin;
        _topUpAfterIndexDrop();
        assertEq(_locked(), TOP_UP, "lock not set");

        _fundingRuns(10);
        assertLe(clearingHouse.getPosition(alice, ETH_PERP).margin, marginBeforeTopUp, "top-up not spent");
        assertEq(_locked(), 0, "spent top-up still locked");

        setOraclePrice(INITIAL_ETH_PRICE);
        fundAndDeposit(alice, ADDED);
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, ADDED);

        int256 room = _room();
        assertGt(room, int256(TOP_UP) + 2);
        vm.prank(alice);
        clearingHouse.removeMargin(ETH_PERP, uint256(room) - 2);
    }

    /// @dev Each funding debit lowers the lock by exactly the margin it removed.
    function test_LockFallsByMarginSpent() public {
        _openFullyAllocated();
        _topUpAfterIndexDrop();
        uint256 marginBefore = clearingHouse.getPosition(alice, ETH_PERP).margin;
        _fundingRuns(1);
        uint256 spent = marginBefore - clearingHouse.getPosition(alice, ETH_PERP).margin;
        assertGt(spent, 0, "no funding charged");
        assertLt(spent, TOP_UP, "one run spent the whole top-up");
        assertEq(_locked(), TOP_UP - spent, "lock not lowered by the margin spent");
    }

    /// @dev A liquidation penalty cut on the remainder spends the lock as well.
    function test_PenaltyCutSpendsLock() public {
        _openFullyAllocated();
        _topUpAfterIndexDrop();
        // the index falls until the position is liquidatable
        uint256 p = LOW_INDEX;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            p -= 5e18;
            setOraclePrice(p);
        }
        uint256 lockBefore = _locked();
        IClearingHouse.PositionView memory before = clearingHouse.getPosition(alice, ETH_PERP);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 2e18, 0);
        IClearingHouse.PositionView memory a = clearingHouse.getPosition(alice, ETH_PERP);
        // the lock is scaled to the size left, then spent by any margin cut beyond the slice
        uint256 scaled = (lockBefore * uint256(a.size) + uint256(before.size) - 1) / uint256(before.size);
        uint256 sliceKept = before.margin * uint256(a.size) / uint256(before.size);
        uint256 cut = sliceKept > a.margin ? sliceKept - a.margin : 0;
        assertLe(_locked(), scaled > cut ? scaled - cut + 1 : 1, "penalty cut did not spend the lock");
        assertLe(_locked(), a.margin, "lock above the margin left");
    }
}
