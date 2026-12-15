// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "test/BaseTest.sol";
import {ClearingHouse} from "src/ClearingHouse.sol";
import {Oracle, PriceIsStale, SequencerDown, GracePeriodNotOver} from "src/Oracle/Oracle.sol";

/// @dev Chainlink-style feed with a round history and aggregator bounds; each pushed round is stamped
///      with the current time.
contract Rescan25Feed {
    struct Round {
        int256 answer;
        uint256 at;
    }

    mapping(uint80 => Round) internal rounds;
    uint80 public latestId;
    int192 public constant minAnswer = 1e6;
    int192 public constant maxAnswer = 1e10;

    function push(int256 answer) external {
        latestId++;
        rounds[latestId] = Round(answer, block.timestamp);
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function aggregator() external view returns (address) {
        return address(this);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        Round memory r = rounds[latestId];
        return (latestId, r.answer, r.at, r.at, latestId);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        require(id > 0 && id <= latestId, "no round");
        Round memory r = rounds[id];
        return (id, r.answer, r.at, r.at, id);
    }
}

/// @dev A long left liquidatable by an index move during a stale USDC period that a new round ended at
///      `resumedAt`.
abstract contract Rescan25Fixture is BaseTest {
    uint256 internal constant STALE_PERIOD = 1 hours;
    uint256 internal constant WINDOW = 30 minutes;
    Oracle internal quoteOracle;
    Rescan25Feed internal usdcFeed;
    uint256 internal resumedAt;

    function setUp() public virtual override {
        super.setUp();
        vm.warp(100_000);
        vm.startPrank(admin);
        quoteOracle = new Oracle();
        usdcFeed = new Rescan25Feed();
        usdcFeed.push(1e8);
        quoteOracle.setPriceFeed("USDC", address(usdcFeed));
        quoteOracle.setPriceStalePeriodForToken("USDC", STALE_PERIOD);
        vault.setOracle(address(quoteOracle));
        vm.stopPrank();

        fundAndDeposit(alice, 650e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 5e18, 0, block.timestamp);
        vm.warp(block.timestamp + 20 minutes);
        usdcFeed.push(1e8);

        // the USDC feed goes stale; while it is, the index falls and alice cannot top up
        vm.warp(block.timestamp + STALE_PERIOD + 10 minutes);
        oracle.setPrice(INITIAL_ETH_PRICE * 97 / 100);
        vm.prank(alice);
        vm.expectRevert(PriceIsStale.selector);
        clearingHouse.addMargin(ETH_PERP, 10e18);

        // the next round lands: the price is readable again and the long is liquidatable
        vm.warp(block.timestamp + 30 minutes);
        usdcFeed.push(1e8);
        resumedAt = block.timestamp;
        assertTrue(isLiquidatable(alice), "not liquidatable");
    }

    function _expectWindowClosed() internal {
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.LiquidationReactionWindow.selector);
        clearingHouse.liquidate(alice, ETH_PERP, 5e18, 0);
    }

    function _liquidates() internal {
        assertTrue(isLiquidatable(alice));
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 5e18, 0);
        assertLt(getPosition(alice).size, int256(5e18));
    }
}

/// @notice Finding 25: the liquidation reaction window survives a quote feed replacement, more later
///         rounds than the scan walks, a raised stale period, and starts only at a readable round.
contract AuditFixesPart2Rescan25Test is Rescan25Fixture {
    function test_FeedReplacementAfterStaleFeedStartsTheWindow() public {
        // the feed goes stale again and the owner repairs the price with a healthy replacement
        vm.warp(resumedAt + STALE_PERIOD + 1);
        vm.expectRevert(PriceIsStale.selector);
        quoteOracle.getPrice("USDC");

        Rescan25Feed replacement = new Rescan25Feed();
        replacement.push(1e8);
        vm.warp(block.timestamp + 1 minutes);
        replacement.push(1e8);
        vm.warp(block.timestamp + 1 minutes);
        replacement.push(1e8);
        vm.prank(admin);
        quoteOracle.setPriceFeed("USDC", address(replacement));
        uint256 replacedAt = block.timestamp;

        // the replacement restored the price: the window runs from it
        assertEq(quoteOracle.getPrice("USDC"), 1e18);
        assertEq(quoteOracle.priceResumedAt("USDC", WINDOW), replacedAt);
        _expectWindowClosed();
        vm.warp(replacedAt + WINDOW - 1);
        replacement.push(1e8);
        _expectWindowClosed();
        vm.warp(replacedAt + WINDOW);
        _liquidates();
    }

    function test_FeedReplacementKeepsARunningWindow() public {
        // ten minutes into the window the owner moves to another healthy feed
        vm.warp(resumedAt + 10 minutes);
        Rescan25Feed replacement = new Rescan25Feed();
        replacement.push(1e8);
        vm.prank(admin);
        quoteOracle.setPriceFeed("USDC", address(replacement));
        assertEq(quoteOracle.priceResumedAt("USDC", WINDOW), resumedAt);
        _expectWindowClosed();
        vm.warp(resumedAt + WINDOW);
        _liquidates();
    }

    function test_LaterRoundsDoNotEraseTheWindow() public {
        assertEq(quoteOracle.priceResumedAt("USDC", WINDOW), resumedAt);
        // a round a minute: the sixteenth and later rounds leave the recovery in reach of the scan
        for (uint256 i = 1; i <= 29; ++i) {
            vm.warp(resumedAt + i * 1 minutes);
            usdcFeed.push(1e8);
            assertEq(quoteOracle.priceResumedAt("USDC", WINDOW), resumedAt);
        }
        _expectWindowClosed();
        vm.warp(resumedAt + WINDOW);
        _liquidates();
    }

    function test_RecordedRecoveryOutlivesTheScanLimit() public {
        // anyone records the recovery; the feed then prints more rounds than the scan walks
        quoteOracle.recordPriceResume("USDC");
        assertEq(quoteOracle.priceRestoredAt("USDC"), resumedAt);
        uint256 rounds = quoteOracle.RESUME_LOOKBACK_ROUNDS() + 44;
        for (uint256 i = 1; i <= rounds; ++i) {
            vm.warp(resumedAt + i * 5);
            usdcFeed.push(1e8);
        }
        assertLt(block.timestamp, resumedAt + WINDOW);
        assertEq(quoteOracle.priceResumedAt("USDC", WINDOW), resumedAt);
        _expectWindowClosed();
        vm.warp(resumedAt + WINDOW);
        _liquidates();
    }

    function test_RaisedStalePeriodStartsTheWindow() public {
        vm.warp(resumedAt + STALE_PERIOD + 5 minutes);
        vm.expectRevert(PriceIsStale.selector);
        quoteOracle.getPrice("USDC");
        vm.prank(admin);
        quoteOracle.setPriceStalePeriodForToken("USDC", 2 hours);
        uint256 raisedAt = block.timestamp;

        // the same old round is readable again: that is a recovery
        assertEq(quoteOracle.getPrice("USDC"), 1e18);
        assertEq(quoteOracle.priceResumedAt("USDC", WINDOW), raisedAt);
        _expectWindowClosed();
        // the trader can top up at once
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, 1e18);
        vm.warp(raisedAt + WINDOW - 1);
        _expectWindowClosed();
    }

    function _unreadableRoundDoesNotStartTheClock(int256 badAnswer) internal {
        uint256 invalidAt = resumedAt + STALE_PERIOD + 1;
        vm.warp(invalidAt);
        usdcFeed.push(badAnswer);
        vm.expectRevert();
        quoteOracle.getPrice("USDC");
        vm.prank(alice);
        vm.expectRevert();
        clearingHouse.addMargin(ETH_PERP, 10e18);

        uint256 readableAt = invalidAt + 20 minutes;
        vm.warp(readableAt);
        usdcFeed.push(1e8);
        assertEq(quoteOracle.getPrice("USDC"), 1e18);
        // the clock starts at the round the price can be read from
        assertEq(quoteOracle.priceResumedAt("USDC", WINDOW), readableAt);
        vm.warp(invalidAt + WINDOW);
        _expectWindowClosed();
        vm.warp(readableAt + WINDOW);
        _liquidates();
    }

    function test_MinBoundRoundDoesNotStartTheClock() public {
        _unreadableRoundDoesNotStartTheClock(1e6);
    }

    function test_ZeroRoundDoesNotStartTheClock() public {
        _unreadableRoundDoesNotStartTheClock(0);
    }

    function test_NegativeRoundDoesNotStartTheClock() public {
        _unreadableRoundDoesNotStartTheClock(-1);
    }
}

/// @notice Finding 25: replacing the sequencer uptime feed keeps the restoration time.
contract AuditFixesPart2Rescan25UptimeTest is BaseTest {
    uint256 internal constant WINDOW = 30 minutes;
    Oracle internal quoteOracle;
    Rescan25Feed internal usdcFeed;
    Rescan25Feed internal oldUptime;
    Rescan25Feed internal replacementUptime;
    uint256 internal replacedAt;

    function setUp() public override {
        super.setUp();
        vm.warp(100_000);
        vm.startPrank(admin);
        quoteOracle = new Oracle();
        usdcFeed = new Rescan25Feed();
        usdcFeed.push(1e8);
        quoteOracle.setPriceFeed("USDC", address(usdcFeed));
        quoteOracle.setPriceStalePeriodForToken("USDC", 1 hours);
        vault.setOracle(address(quoteOracle));
        vm.stopPrank();

        fundAndDeposit(alice, 650e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 5e18, 0, block.timestamp);

        // both uptime feeds report up here; the replacement's status is two hours old when installed
        oldUptime = new Rescan25Feed();
        replacementUptime = new Rescan25Feed();
        oldUptime.push(0);
        replacementUptime.push(0);
        vm.prank(admin);
        quoteOracle.setSequencerUptimeFeed(address(oldUptime));
        for (uint256 i = 0; i < 6; ++i) {
            vm.warp(block.timestamp + 20 minutes);
            usdcFeed.push(1e8);
        }
        oldUptime.push(1);
        replacedAt = block.timestamp;
        // the index keeps moving while quote valuation is unavailable
        oracle.setPrice(INITIAL_ETH_PRICE * 97 / 100);
        vm.expectRevert(SequencerDown.selector);
        quoteOracle.getPrice("USDC");
    }

    function _expectWindowClosed() internal {
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.LiquidationReactionWindow.selector);
        clearingHouse.liquidate(alice, ETH_PERP, 5e18, 0);
    }

    function _handoffStartsTheWindow() internal {
        vm.prank(admin);
        quoteOracle.setSequencerUptimeFeed(address(replacementUptime));
        assertEq(quoteOracle.getPrice("USDC"), 1e18);
        // the handoff restored the price: the grace end reported is the handoff, not the new feed's
        // old up-status
        assertEq(quoteOracle.sequencerGraceEndsAt(), replacedAt);
        assertTrue(isLiquidatable(alice));
        _expectWindowClosed();
        vm.warp(replacedAt + WINDOW - 1);
        usdcFeed.push(1e8);
        _expectWindowClosed();
        vm.warp(replacedAt + WINDOW);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 5e18, 0);
        assertLt(getPosition(alice).size, int256(5e18));
    }

    function test_HandoffFromADownFeedStartsTheWindow() public {
        _handoffStartsTheWindow();
    }

    function test_HandoffDuringTheOldFeedsGraceStartsTheWindow() public {
        oldUptime.push(0);
        vm.expectRevert(GracePeriodNotOver.selector);
        quoteOracle.getPrice("USDC");
        _handoffStartsTheWindow();
    }

    function test_HandoffRestoresTopUpInTheSameBlock() public {
        vm.prank(admin);
        quoteOracle.setSequencerUptimeFeed(address(replacementUptime));
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, 10e18);
        assertEq(block.timestamp, replacedAt);
    }

    function test_DisablingTheFeedKeepsTheWindow() public {
        vm.prank(admin);
        quoteOracle.setSequencerUptimeFeed(address(0));
        assertEq(quoteOracle.getPrice("USDC"), 1e18);
        assertEq(quoteOracle.sequencerGraceEndsAt(), replacedAt);
        _expectWindowClosed();
    }
}
