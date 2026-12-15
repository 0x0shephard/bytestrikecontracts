// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RegressionBase} from "./RegressionBase.sol";

/// @notice Found by the invariant campaign (handler action sweepSurplus): once a shortfall had been
///         socialized over the vault (the token's loss index below RAY), sweepFundingSurplus reverted
///         "CV: insufficient balance" for most surplus amounts, so the market's booked funding surplus
///         could no longer reach the insurance fund.
///
/// FAILED at f9551fb (surplus 62,002,710 units; the clearing house's balance after the credit
/// read 62,002,709). Root cause there: src/ClearingHouseViews.sol:615-617 (f9551fb) credited the
/// clearing house `amount` (settlePnL -> CollateralVault._credit, which mints
/// floor(amount * RAY / index) shares) and then withdrew exactly `amount` with
/// withdrawWithin(address(this), ...), which requires _balanceOf >= budget. The balance reads
/// floor(shares * index / RAY), one unit short whenever the two floors lose a unit.
/// Classification: real bug, liveness (no loss of funds; the surplus stayed booked and was still drawn by
/// the shortfall waterfall).
///
/// Status: fails at f9551fb; passes from 1dbb6cc (change 2: the sweep sends the surplus with
/// withdrawWithin(address(0), ...), so no balance is credited, checked or rounded).
contract SweepSurplusAfterSocializationTest is RegressionBase {
    uint256 internal constant RAY = 1e27;

    function test_sweepFundingSurplus_succeedsAfterSocialization() public {
        address usdc = address(sys.tok[0]);

        // 1. A 10x long on m1 (BTC, USDC) is made bankrupt by an owner index gap of -40% and liquidated
        //    in full with the mark restored: the fund is empty, so the loss is socialized over the vault.
        address loser = sys.traders[0];
        vm.prank(loser);
        sys.ch.openPosition(sys.ids[1], true, 5e18, 0, block.timestamp);
        _restore(1);
        _setIndex(1, 18_000e18);
        _restore(1);
        assertTrue(sys.ch.isLiquidatable(loser, sys.ids[1]), "loser liquidatable");
        uint256 size = _size(loser, 1);
        vm.prank(sys.keeper);
        sys.ch.liquidate(loser, sys.ids[1], uint128(size), 0);
        uint256 idx = sys.vault.lossIndex(usdc);
        assertLt(idx, RAY, "loss socialized: index below RAY");

        // 2. On m0 (ETH, USDC) a long larger than the short side pays funding that no short receives
        //    (the OI excess): that share is booked as the market's funding surplus when the long settles.
        vm.prank(sys.traders[2]);
        sys.ch.openPosition(sys.ids[0], false, 10e18, 0, block.timestamp);
        address payer = sys.traders[1];
        vm.prank(payer);
        sys.ch.openPosition(sys.ids[0], true, 37e18 + 123_456_789, 0, block.timestamp);
        vm.warp(vm.getBlockTimestamp() + 13 hours + 17 minutes);
        sys.ch.settleFunding(sys.ids[0], payer);
        uint256 amount = sys.ch.fundingSurplus(sys.ids[0]);
        assertGt(amount, 0, "funding surplus booked");

        // At f9551fb the clearing house would have held floor(floor(amount * RAY / idx) * idx / RAY) after the credit.
        uint256 shares = amount * RAY / idx;
        uint256 readBack = shares * idx / RAY;
        emit log_named_uint("surplus units", amount);
        emit log_named_uint("loss index", idx);
        emit log_named_uint("CH balance a credit would leave (f9551fb path)", readBack);

        // 3. Anyone may sweep the surplus to the insurance fund; it must not revert.
        uint256 fundBefore = sys.tok[0].balanceOf(address(sys.funds[0]));
        sys.ch.sweepFundingSurplus(sys.ids[0]);
        assertEq(sys.tok[0].balanceOf(address(sys.funds[0])) - fundBefore, amount, "surplus reached the fund");
        assertEq(sys.ch.fundingSurplus(sys.ids[0]), 0, "surplus cleared");
    }
}
