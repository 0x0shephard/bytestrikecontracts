// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {Oracle} from "../src/Oracle/Oracle.sol";
import {Round15RoundFeed, Round15UptimeFeed} from "./AuditFixesPart2Round15_45.t.sol";
import {MockOracle} from "./mocks/MockOracle.sol";

/// @notice Funding accruals stop reading quote history once their one-hour budget is spent, the quote
///         oracle walks the uptime feed once per call, a retired feed is walked from where its epoch ended,
///         and voluntary reductions need a live quote price.
contract Round38Finding45Test is BaseTest {
    Oracle internal quoteOracle;
    Round15RoundFeed internal feed;

    function setUp() public override {
        super.setUp();
        vm.warp(100_000);
        vm.startPrank(admin);
        quoteOracle = new Oracle();
        feed = new Round15RoundFeed();
        feed.push(1e8);
        quoteOracle.setPriceFeed("USDC", address(feed));
        quoteOracle.setPriceStalePeriodForToken("USDC", 1 hours);
        vault.setOracle(address(quoteOracle));
        vm.stopPrank();

        fundAndDeposit(alice, 10_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, vm.getBlockTimestamp());
        fundAndDeposit(bob, 10_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, vm.getBlockTimestamp());
    }

    /// @notice Eight unaccrued index updates 20 minutes apart: the accrual books one hour, the newest, so it
    ///         reads the quote history of the four newest stretches only (10 + 20 + 20 minutes, then the
    ///         stretch that crosses the hour) instead of all eight.
    function test_SegmentWalkStopsAtTheFundingBudget() public {
        // An index that names no registry, so its publishes do not poke the market (a failed poke)
        MockOracle idx = new MockOracle(INITIAL_ETH_PRICE, 18);
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(idx));
        clearingHouse.settleFunding(ETH_PERP, address(0));
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i = 1; i <= 9; i++) {
            vm.warp(t + i * 20 minutes);
            feed.push(1e8);
            idx.setPrice(INITIAL_ETH_PRICE - i * 1e18);
        }
        vm.warp(t + 9 * 20 minutes + 10 minutes);
        feed.push(1e8);

        vm.expectCall(address(quoteOracle), abi.encodeWithSelector(Oracle.priceLiveSeconds.selector), 4);
        clearingHouse.settleFunding(ETH_PERP, address(0));
    }

    /// @notice A volatile hour on an L2: 200 quote rounds and 100 uptime statuses before them. Counting the
    ///         hour walks the uptime history once, not once per round.
    function test_UptimeFeedWalkedOncePerCall() public {
        Round15UptimeFeed up = new Round15UptimeFeed();
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i = 0; i < 100; i++) {
            up.push(0, t - 1 days + i);
        }
        vm.prank(admin);
        quoteOracle.setSequencerUptimeFeed(address(up));
        vm.warp(t + 1);
        for (uint256 i = 0; i < 200; i++) {
            vm.warp(vm.getBlockTimestamp() + 18);
            feed.push(1e8);
        }
        uint256 g = gasleft();
        uint256 live = quoteOracle.priceLiveSeconds("USDC", t, vm.getBlockTimestamp(), 1 hours);
        uint256 used = g - gasleft();
        assertEq(live, vm.getBlockTimestamp() - t);
        assertLt(used, 3_000_000, "uptime history rescanned per round");
    }

    /// @notice A retired feed that kept publishing 300 rounds after it was replaced: its epoch is walked from
    ///         the round it ended on, so the epoch's live seconds still count.
    function test_RetiredFeedWalkedFromItsEpochEnd() public {
        uint256 t0 = vm.getBlockTimestamp();
        for (uint256 i = 1; i <= 6; i++) {
            vm.warp(t0 + i * 5 minutes);
            feed.push(1e8);
        }
        uint256 t1 = vm.getBlockTimestamp();
        Round15RoundFeed next = new Round15RoundFeed();
        next.push(1e8);
        vm.prank(admin);
        quoteOracle.setPriceFeed("USDC", address(next));
        assertEq(quoteOracle.feedEpochEndRound("USDC", 0), feed.latestId());

        vm.warp(t1 + 1);
        for (uint256 i = 0; i < 300; i++) {
            feed.push(1e8);
        }
        vm.warp(t1 + 10 minutes);
        next.push(1e8);
        assertEq(quoteOracle.priceLiveSeconds("USDC", t0 + 5 minutes, vm.getBlockTimestamp(), 1 days), vm.getBlockTimestamp() - (t0 + 5 minutes));
    }

    /// @notice With the quote price unreadable a close and a pure reduction revert, so the funding and holding
    ///         fees they would settle are never skipped.
    function test_ReductionsNeedALiveQuotePrice() public {
        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);
        oracle.setPrice(INITIAL_ETH_PRICE);
        vm.startPrank(alice);
        vm.expectRevert(ClearingHouse.QuoteOracleUnavailable.selector);
        clearingHouse.closePosition(ETH_PERP, 2e18, 0, vm.getBlockTimestamp());
        vm.expectRevert(ClearingHouse.QuoteOracleUnavailable.selector);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, vm.getBlockTimestamp());
        vm.stopPrank();

        feed.push(1e8);
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 2e18, 0, vm.getBlockTimestamp());
    }
}
