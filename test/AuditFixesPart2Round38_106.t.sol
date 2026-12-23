// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {UpdatableETHOracle} from "../src/Oracle/UpdatableETHOracle.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";

/// @notice UpdatableETHOracle prices go stale maxAge after they are published: getPrice reverts and the
///         history stops counting the price as readable, so funding, margin checks and withdrawals do not
///         run on a frozen index while the publisher is down (an ownership handover included).
contract Round38Finding106Test is BaseTest {
    UpdatableETHOracle internal ethOracle;
    address internal publisher = makeAddr("publisher");
    address internal nextOwner = makeAddr("nextOwner");

    function setUp() public override {
        super.setUp();
        vm.warp(1_000_000);
        vm.startPrank(admin);
        ethOracle = new UpdatableETHOracle(INITIAL_ETH_PRICE);
        ethOracle.setMarketRegistry(address(marketRegistry));
        ethOracle.setPublisher(publisher);
        marketRegistry.setOracle(ETH_PERP, address(ethOracle));
        clearingHouse.setHoldingFeeRate(ETH_PERP, 1000);
        vm.stopPrank();

        fundAndDeposit(alice, 10_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, vm.getBlockTimestamp());
        clearingHouse.addMargin(ETH_PERP, 4_000e18);
        vm.stopPrank();
        fundAndDeposit(bob, 50_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 20e18, 0, vm.getBlockTimestamp());
    }

    /// @notice The bound defaults to an hour, is stored with each price and only changes for later prices
    function test_PricesCarryTheirReadableBound() public {
        assertEq(ethOracle.maxAge(), 1 hours);
        uint256 n = ethOracle.priceUpdateCount();
        (uint256 at,, uint256 readableUntil) = ethOracle.priceUpdateAt(n - 1);
        assertEq(readableUntil, at + 1 hours);

        vm.prank(admin);
        ethOracle.setMaxAge(2 hours);
        (,, uint256 unchanged) = ethOracle.priceUpdateAt(n - 1);
        assertEq(unchanged, readableUntil, "an earlier price was reclassified");

        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);
        vm.expectRevert(UpdatableETHOracle.PriceStale.selector);
        ethOracle.getPrice();

        vm.prank(publisher);
        ethOracle.updatePrice(INITIAL_ETH_PRICE, vm.getBlockTimestamp());
        (,, uint256 fresh) = ethOracle.priceUpdateAt(ethOracle.priceUpdateCount() - 1);
        assertEq(fresh, vm.getBlockTimestamp() + 2 hours);

        vm.prank(admin);
        vm.expectRevert(UpdatableETHOracle.InvalidMaxAge.selector);
        ethOracle.setMaxAge(0);
    }

    /// @notice The reported sequence: a handover, then 24 hours without a price. No funding accrues past the
    ///         bound, and removeMargin and withdraw at the frozen price revert.
    function test_PublisherDowntimeFreezesNothing() public {
        vm.prank(admin);
        ethOracle.transferOwnership(nextOwner);
        clearingHouse.settleFunding(ETH_PERP, address(0));

        skipTime(24 hours);
        vm.expectRevert(UpdatableETHOracle.PriceStale.selector);
        ethOracle.getPrice();

        clearingHouse.settleFunding(ETH_PERP, address(0));
        uint256 shortPay = vamm.cumulativeShortPayPerUnitX18();
        uint256 indexSecs = vamm.liveIndexSeconds();
        skipTime(1 hours);
        clearingHouse.settleFunding(ETH_PERP, address(0));
        assertEq(vamm.cumulativeShortPayPerUnitX18(), shortPay, "funding accrued on a stale index");
        assertEq(vamm.liveIndexSeconds(), indexSecs, "stale index time counted");

        vm.startPrank(alice);
        vm.expectRevert();
        clearingHouse.removeMargin(ETH_PERP, 3_000e18);
        vm.expectRevert();
        clearingHouse.withdraw(address(usdc), 1_000e18);
        vm.stopPrank();

        vm.prank(publisher);
        ethOracle.updatePrice(1_400e18, vm.getBlockTimestamp());
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP));
    }
}
