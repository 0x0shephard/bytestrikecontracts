// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {Vm} from "forge-std/Vm.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";

/// @notice Finding 4 (penalty episode accounting):
///         - penaltyCap is shared out over the size the position had at its first liquidation since
///           its owner last traded it, so a position that recovers and relapses unobserved still pays
///           the share of the cap left for its size, and no settlement timing changes a penalty;
///         - the keeper's share is never taken from free collateral that backs protocol shares
///           earlier calls left owed;
///         - an owed share is held as its token units, which every backing check keeps out of the
///           balance it values (haircut and par cap included).
contract AuditFixesPart2Round32_4Test is BaseTest {
    uint256 internal constant CAP = 5e18;
    uint256 internal constant LOW_INDEX = 1_930e18;
    uint128 internal constant SIZE = 10e18;

    function _setCap(uint256 cap) internal {
        vm.prank(admin);
        clearingHouse.setRiskParams(
            ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, cap, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
    }

    function _liquidate(address account, uint128 size) internal returns (uint256 penalty) {
        vm.recordLogs();
        vm.prank(liquidator);
        clearingHouse.liquidate(account, ETH_PERP, size, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(clearingHouse) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IClearingHouse.LiquidationExecuted.selector) continue;
            (,, penalty,,,) = abi.decode(logs[i].data, (uint128, uint256, uint256, uint256, uint256, uint256));
        }
    }

    function _firstCall() internal returns (uint256 first) {
        _setCap(CAP);
        fundAndDeposit(alice, 2_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, block.timestamp);
        setOraclePrice(LOW_INDEX);
        assertTrue(isLiquidatable(alice), "long not liquidatable");
        first = _liquidate(alice, SIZE / 2);
        assertTrue(isLiquidatable(alice), "remainder healthy");
        assertEq(getPosition(alice).liquidationSizeRef, SIZE, "reference size");
    }

    function _relapse(bool touchWhileHealthy) internal returns (uint256 first, uint256 second) {
        first = _firstCall();
        setOraclePrice(INITIAL_ETH_PRICE);
        assertFalse(isLiquidatable(alice), "remainder not healthy");
        if (touchWhileHealthy) clearingHouse.settleFunding(ETH_PERP, alice);
        setOraclePrice(LOW_INDEX);
        assertTrue(isLiquidatable(alice), "remainder not liquidatable again");
        second = _liquidate(alice, SIZE / 2);
        assertEq(getPosition(alice).size, 0);
    }

    /// @dev The relapse of a position no one touched while it was healthy pays the half of the cap
    ///      its remaining half of the size carries (previously nothing: the stale episode total had
    ///      used up the cap).
    function test_RelapseUntouchedPaysTheCapShareOfItsSize() public {
        (uint256 first, uint256 second) = _relapse(false);
        assertEq(first, CAP / 2, "first call");
        assertEq(second, CAP / 2, "relapse unpaid");
        assertEq(first + second, CAP, "whole position pays the cap");
    }

    /// @dev Settling the healthy position in between changes nothing: no caller can move a penalty
    ///      by choosing when to settle.
    function test_RelapseTouchedPaysTheSame() public {
        (uint256 first, uint256 second) = _relapse(true);
        assertEq(first, CAP / 2);
        assertEq(second, CAP / 2);
    }

    /// @dev Splitting a liquidation into many calls pays no more than penaltyCap in total.
    function test_SplitLiquidationPaysAtMostTheCap() public {
        _setCap(CAP);
        fundAndDeposit(alice, 2_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, block.timestamp);
        setOraclePrice(LOW_INDEX);
        uint256 total;
        for (uint256 i = 0; i < 10; i++) {
            total += _liquidate(alice, SIZE / 10);
        }
        assertEq(getPosition(alice).size, 0);
        assertLe(total, CAP);
        assertApproxEqAbs(total, CAP, 10);
    }

    /// @dev The owner's next trade starts a new reference size.
    function test_OwnerTradeResetsTheReferenceSize() public {
        _firstCall();
        vm.roll(block.number + 1);
        setOraclePrice(INITIAL_ETH_PRICE);
        fundAndDeposit(alice, 2_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        assertEq(getPosition(alice).liquidationSizeRef, 0, "reference kept");
    }

    // ---------------------------------------------------------------------
    // Keeper share and owed protocol shares
    // ---------------------------------------------------------------------

    function _routerTotal() internal view returns (uint256) {
        return usdc.balanceOf(treasury) + usdc.balanceOf(address(insuranceFund))
            + vault.balanceOf(address(feeRouter), address(usdc));
    }

    /// @dev Alice's long, with every free unit withdrawn, is liquidated in two calls. The first leaves
    ///      a protocol share owed; the second closes the position. The keeper's share of the second
    ///      call comes only from free collateral above the earlier owed share, so the earlier share
    ///      is collected in full at the episode end whenever the account still holds it.
    function test_KeeperDoesNotTakeEarlierOwedShare() public {
        fundAndDeposit(alice, 1_400e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, block.timestamp);
        setOraclePrice(1_930e18);
        assertTrue(isLiquidatable(alice));

        _liquidate(alice, SIZE / 2);
        uint256 owed1 = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(owed1, 0, "no owed share");
        uint256 routerBefore = _routerTotal();
        uint256 keeperBefore = vault.balanceOf(liquidator, address(usdc));

        _liquidate(alice, SIZE / 2);
        assertEq(getPosition(alice).size, 0);
        uint256 toRouter = _routerTotal() - routerBefore;
        uint256 toKeeper = vault.balanceOf(liquidator, address(usdc)) - keeperBefore;
        // The earlier owed share (18-decimal quote token at par: units == value) is paid first.
        uint256 paidOut = toRouter + toKeeper;
        uint256 expectedRouter = paidOut < owed1 ? paidOut : owed1;
        assertGe(toRouter, expectedRouter, "keeper took the earlier owed share");
    }

    /// @dev Under a haircut the owed share is still exactly the protocol's units of the penalty
    ///      (units / 2 against the keeper's units - units / 2), and the free value a top-up may use is
    ///      the haircut value of the balance without those units above the reserved margin.
    function test_OwedShareHeldInUnitsUnderHaircut() public {
        vm.startPrank(admin);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = 100;
        vault.setCollateralParams(address(usdc), cfg);
        vm.stopPrank();

        fundAndDeposit(alice, 3_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, block.timestamp);
        setOraclePrice(1_930e18);
        assertTrue(isLiquidatable(alice));
        uint256 keeperBefore = vault.balanceOf(liquidator, address(usdc));
        _liquidate(alice, SIZE / 2);
        uint256 keeperUnits = vault.balanceOf(liquidator, address(usdc)) - keeperBefore;
        IClearingHouse.PositionView memory p = getPosition(alice);
        assertGt(p.size, 0);
        uint256 owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertTrue(owed == keeperUnits || owed + 1 == keeperUnits, "owed not the protocol's units");
        // A top-up may use the haircut value of the balance without the owed units above the margin
        uint256 rest = vault.balanceOf(alice, address(usdc)) - owed;
        uint256 free = vault.getTokenValueX18(address(usdc), rest) - clearingHouse._totalReservedMargin(alice);
        setOraclePrice(INITIAL_ETH_PRICE);
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        vm.expectRevert();
        clearingHouse.addMargin(ETH_PERP, free + 1);
        vm.revertToState(snap);
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, free);
    }

    /// @dev If the quote price falls after an owed share was booked, the episode end collects at most
    ///      the units the share was booked from: the fewest units worth its value at the lower price
    ///      would be more, and the keeper's and protocol's shares would then take more than the units
    ///      the penalty was converted to.
    function test_FallingQuotePriceDoesNotOverCollectOwedShare() public {
        fundAndDeposit(alice, 3_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, block.timestamp);
        setOraclePrice(1_930e18);
        assertTrue(isLiquidatable(alice));
        uint256 keeperBefore = vault.balanceOf(liquidator, address(usdc));
        _liquidate(alice, SIZE / 2);
        uint256 keeperUnits = vault.balanceOf(liquidator, address(usdc)) - keeperBefore;
        uint256 owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(owed, 0, "no owed share");

        // The quote token backs margin at 0.8 (a 20% haircut) and the position recovers
        setQuoteMarginValue(0.8e18);
        setOraclePrice(INITIAL_ETH_PRICE);
        assertFalse(isLiquidatable(alice), "still liquidatable");
        uint256 before = vault.balanceOf(alice, address(usdc));
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "episode not ended");
        uint256 collected = before - vault.balanceOf(alice, address(usdc));
        assertGt(collected, 0, "nothing collected");
        // The protocol's units are units / 2, at most the keeper's units - units / 2
        assertLe(collected, keeperUnits, "collected more than the protocol's units");
        // The fewest units worth the share at 0.8 would be about owed / 0.8
        assertLt(collected, owed * 10 / 9, "collected at the lower price");
    }
}
