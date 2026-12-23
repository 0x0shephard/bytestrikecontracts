// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";

/// @dev A whitelisted liquidator contract that trades around its own liquidation.
contract Round38Finding105Liquidator {
    ClearingHouse public immutable ch;

    constructor(ClearingHouse _ch) {
        ch = _ch;
    }

    function liquidate(bytes32 marketId, address account, uint128 size) external {
        ch.liquidate(account, marketId, size, 0);
    }

    function open(bytes32 marketId, bool isLong, uint128 size) external {
        ch.openPosition(marketId, isLong, size, 0, block.timestamp);
    }

    function close(bytes32 marketId, uint128 size) external {
        ch.closePosition(marketId, size, 0, block.timestamp);
    }

    function sandwich(bytes32 marketId, address account, uint128 shortSize, uint128 liqSize) external {
        ch.openPosition(marketId, false, shortSize, 0, block.timestamp);
        ch.liquidate(account, marketId, liqSize, 0);
        ch.closePosition(marketId, shortSize, 0, block.timestamp);
    }

    function sandwichUnwindByOpen(bytes32 marketId, address account, uint128 shortSize, uint128 liqSize) external {
        ch.openPosition(marketId, false, shortSize, 0, block.timestamp);
        ch.liquidate(account, marketId, liqSize, 0);
        ch.openPosition(marketId, true, shortSize, 0, block.timestamp);
    }
}

/// @notice No trade can sandwich a liquidation on the zero-fee vAMM within one block.
contract Round38Finding105Test is BaseTest {
    Round38Finding105Liquidator internal keeperA;
    Round38Finding105Liquidator internal keeperB;
    address internal carol;

    function setUp() public override {
        super.setUp();
        carol = makeAddr("carol");
        vm.startPrank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 800, 500, 200, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE);
        keeperA = new Round38Finding105Liquidator(clearingHouse);
        keeperB = new Round38Finding105Liquidator(clearingHouse);
        clearingHouse.setWhitelistedLiquidator(address(keeperA), true);
        clearingHouse.setWhitelistedLiquidator(address(keeperB), true);
        vm.stopPrank();
    }

    function _liquidatableAlice() internal {
        fundAndDeposit(alice, 3_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 15e18, 0, block.timestamp);
        fundAndDeposit(bob, 50_000 * USDC_UNIT);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 35e18, 0, block.timestamp);
        fundAndDeposit(address(keeperA), 20_000 * USDC_UNIT);
        fundAndDeposit(address(keeperB), 20_000 * USDC_UNIT);
        fundAndDeposit(carol, 20_000 * USDC_UNIT);
        vm.prank(admin);
        oracle.setPrice(1_923e18);
        vm.roll(vm.getBlockNumber() + 1);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP));
    }

    /// @dev Open, liquidate, close in one transaction: the unwinding close reverts.
    function test_AtomicSandwichReverts() public {
        _liquidatableAlice();
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        keeperA.sandwich(ETH_PERP, alice, 8e18, 15e18);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        keeperA.sandwichUnwindByOpen(ETH_PERP, alice, 8e18, 15e18);
    }

    /// @dev The front-run leg and the liquidation in one block, the unwind from the same or another
    ///      account in the same block: refused until the next block.
    function test_SameBlockUnwindRefused() public {
        _liquidatableAlice();
        keeperA.open(ETH_PERP, false, 8e18);
        keeperA.liquidate(ETH_PERP, alice, 15e18);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0);

        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        keeperA.close(ETH_PERP, 8e18);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        keeperB.open(ETH_PERP, true, 8e18);
        vm.prank(carol);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);

        // No close on the market either, even of a position held from an earlier block
        vm.prank(bob);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);

        // From the next block every trade goes through again
        vm.roll(vm.getBlockNumber() + 1);
        keeperA.close(ETH_PERP, 8e18);
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
    }

    /// @dev Several liquidations still run in one block.
    function test_SeveralLiquidationsInOneBlock() public {
        fundAndDeposit(alice, 3_000 * USDC_UNIT);
        fundAndDeposit(carol, 3_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 5e18, 0, block.timestamp);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, true, 5e18, 0, block.timestamp);
        fundAndDeposit(bob, 50_000 * USDC_UNIT);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 25e18, 0, block.timestamp);
        vm.prank(admin);
        oracle.setPrice(vamm.getMarkPrice());
        vm.roll(vm.getBlockNumber() + 1);
        if (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            vm.prank(admin);
            oracle.setPrice(vamm.getMarkPrice() * 97 / 100);
        }
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP));
        assertTrue(clearingHouse.isLiquidatable(carol, ETH_PERP));
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 5e18, 0);
        vm.prank(liquidator);
        clearingHouse.liquidate(carol, ETH_PERP, 5e18, 0);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0);
        assertEq(clearingHouse.getPosition(carol, ETH_PERP).size, 0);
    }
}
