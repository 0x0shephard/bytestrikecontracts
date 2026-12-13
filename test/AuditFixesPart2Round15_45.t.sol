// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {Oracle, PriceIsStale, Oracle_StalePeriodNotSet, SequencerDown} from "../src/Oracle/Oracle.sol";
import {AggregatorV3Interface} from "../src/Oracle/Interfaces/AggregatorV3Interface.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";
import {MultiAssetOracle} from "../src/Oracle/MultiAssetOracle.sol";
import {MultiAssetOracleAdapter} from "../src/Oracle/MultiAssetOracleAdapter.sol";

/// @dev Chainlink-style feed with a round history that is its own aggregator; each round is stamped
///      with the current time.
contract Round15RoundFeed {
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

/// @dev Sequencer uptime feed with a status history: answer 0 is up, 1 is down, startedAt is when
///      the status began.
contract Round15UptimeFeed {
    struct Status {
        int256 answer;
        uint256 startedAt;
    }

    mapping(uint80 => Status) internal statuses;
    uint80 public latestId;

    function push(int256 answer, uint256 startedAt) external {
        latestId++;
        statuses[latestId] = Status(answer, startedAt);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        Status memory s = statuses[latestId];
        return (latestId, s.answer, s.startedAt, s.startedAt, latestId);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        require(id > 0 && id <= latestId, "no round");
        Status memory s = statuses[id];
        return (id, s.answer, s.startedAt, s.startedAt, id);
    }
}

/// @dev A feed that names an aggregator whose answer bounds cannot be read, which makes getPrice revert.
contract Round15BrokenBoundsFeed {
    function decimals() external pure returns (uint8) {
        return 8;
    }

    function aggregator() external view returns (address) {
        return address(this);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, 1e8, block.timestamp, block.timestamp, 1);
    }

    function getRoundData(uint80) external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, 1e8, block.timestamp, block.timestamp, 1);
    }
}

/// @dev Shared set-up: a 10 ETH long that pays funding to a 1 ETH short (the index sits below the
///      mark), a 10% a year holding fee, and helpers that compare what a settlement accrued with a
///      number of live seconds.
abstract contract Round15FundingClockBase is BaseTest {
    uint256 internal constant INDEX = 1960e18;
    uint256 internal constant FEE_RATE_BPS = 1000;

    uint256 internal liveBefore;
    uint256 internal longPayBefore;
    uint256 internal shortPayBefore;
    uint256 internal feeBefore;

    function _openPositions() internal {
        fundAndDeposit(alice, 100_000e18);
        fundAndDeposit(bob, 100_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0);
    }

    function _snap() internal {
        liveBefore = vamm.liveFundingSeconds();
        longPayBefore = vamm.cumulativeLongPayPerUnitX18();
        shortPayBefore = vamm.cumulativeShortPayPerUnitX18();
        (, feeBefore,) = clearingHouse.holdingFees(ETH_PERP);
    }

    /// @dev What the vAMM's views say the next settlement will accrue: `secs` live seconds
    function _assertPending(uint256 secs) internal view {
        assertEq(vamm.currentLiveFundingSeconds() - liveBefore, secs, "pending live seconds");
        assertEq(
            vamm.currentCumulativeLongPayPerUnitX18() - longPayBefore,
            (vamm.getMarkPrice() - INDEX) * FUNDING_K * secs / (1 days * 1e18),
            "pending long funding"
        );
    }

    /// @dev The settlements since _snap accrued exactly `secs` seconds of long-pays funding and of
    ///      the holding fee
    function _assertAccrued(uint256 secs) internal view {
        assertEq(vamm.liveFundingSeconds() - liveBefore, secs, "live seconds");
        assertEq(
            vamm.cumulativeLongPayPerUnitX18() - longPayBefore,
            (vamm.getMarkPrice() - INDEX) * FUNDING_K * secs / (1 days * 1e18),
            "long funding"
        );
        assertEq(vamm.cumulativeShortPayPerUnitX18(), shortPayBefore, "short funding");
        (, uint256 fee,) = clearingHouse.holdingFees(ETH_PERP);
        // The fee index grows by the rate times the index over the time (finding 26), up to a wei of
        // rounding per accrual
        assertApproxEqAbs(fee - feeBefore, FEE_RATE_BPS * 1e14 * (INDEX * secs) / (365 days * 1e18), 3, "holding fee");
    }
}

/// @notice Finding 45, round 15: the funding and holding-fee clock counts every second in which the
/// quote price could be read and no other, across a second stale period on a restored round, a zero
/// stale period, a recovery by a new round and a lowering while stale.
contract AuditFixesPart2Round15_45Test is Round15FundingClockBase {
    Oracle internal quoteOracle;
    Round15RoundFeed internal feed;
    uint256 internal t0;

    function setUp() public override {
        super.setUp();
        vm.warp(100_000);
        _openPositions();
        setOraclePrice(INDEX);

        // one USDC round at t0, readable for 600 seconds
        feed = new Round15RoundFeed();
        t0 = 100_000 + 1 hours;
        vm.warp(t0);
        feed.push(1e8);
        vm.startPrank(admin);
        quoteOracle = new Oracle();
        quoteOracle.setPriceFeed("USDC", address(feed));
        quoteOracle.setPriceStalePeriodForToken("USDC", 600);
        vault.setOracle(address(quoteOracle));
        clearingHouse.setHoldingFeeRate(ETH_PERP, FEE_RATE_BPS);
        vm.stopPrank();
        settleFunding(address(0));
        assertEq(vamm.lastFundingTimestamp(), t0);
        _snap();
    }

    function _setStalePeriod(uint256 period) internal {
        vm.prank(admin);
        quoteOracle.setPriceStalePeriodForToken("USDC", period);
    }

    // ---- Path 1: a restored round goes stale again ----

    function test_RestaleAfterRestoringChangeKeepsTheLiveTime() public {
        // stale from t0 + 600; at t0 + 900 the owner restores the round by raising the period
        vm.warp(t0 + 900);
        vm.expectRevert(PriceIsStale.selector);
        quoteOracle.getPrice("USDC");
        assertEq(quoteOracle.priceUnavailableSince("USDC"), t0 + 600);
        _setStalePeriod(1200);
        assertEq(quoteOracle.getPrice("USDC"), 1e18);
        // a keeper settles in the same block: the 600 readable seconds accrue, the 300 stale ones do not
        settleFunding(address(0));
        _assertAccrued(600);
        _snap();

        // the round stays readable for 300 more seconds, then goes stale a second time
        vm.warp(t0 + 1200);
        assertEq(quoteOracle.getPrice("USDC"), 1e18);
        vm.warp(t0 + 1300);
        vm.expectRevert(PriceIsStale.selector);
        quoteOracle.getPrice("USDC");
        // the second outage starts where the round went stale again, not where the first one did
        assertEq(quoteOracle.priceUnavailableSince("USDC"), t0 + 1200, "outage backdated");
        _assertPending(300);

        settleFunding(address(0));
        assertEq(vamm.lastFundingTimestamp(), t0 + 1300);
        _assertAccrued(300);
    }

    function test_RestaleAfterAnUnsettledRestoringChange() public {
        // the same, with no settlement at the change: 600 live, 300 stale, 300 live, 100 stale
        vm.warp(t0 + 900);
        _setStalePeriod(1200);
        vm.warp(t0 + 1300);
        assertEq(quoteOracle.priceUnavailableSince("USDC"), t0 + 1200);
        assertEq(quoteOracle.priceLiveSeconds("USDC", t0, t0 + 1300, type(uint256).max), 900);
        _assertPending(900);
        settleFunding(address(0));
        _assertAccrued(900);
    }

    // ---- Path 4: lowering the stale period while already stale ----

    function test_LoweringWhileStaleKeepsTheOutageStart() public {
        // stale from t0 + 600 under the 600 second period
        vm.warp(t0 + 700);
        assertEq(quoteOracle.priceUnavailableSince("USDC"), t0 + 600);

        // the owner lowers the period while the round is already stale: the price was readable
        // through t0 + 600 under the period of that time, and still counts as such
        _setStalePeriod(300);
        assertEq(quoteOracle.priceUnavailableSince("USDC"), t0 + 600, "outage start moved back");
        settleFunding(address(0));
        assertEq(vamm.lastFundingTimestamp(), t0 + 700);
        _assertAccrued(600);
    }

    function test_RepeatedLoweringWithoutASettlementKeepsTheOutageStart() public {
        vm.warp(t0 + 400);
        _setStalePeriod(500);
        vm.warp(t0 + 700);
        _setStalePeriod(300);
        vm.warp(t0 + 800);
        _setStalePeriod(100);
        // readable through t0 + 500: under 600 until the first change, then under 500
        assertEq(quoteOracle.priceUnavailableSince("USDC"), t0 + 500);
        settleFunding(address(0));
        _assertAccrued(500);
    }

    function test_LoweringThatMakesALivePriceStaleKeepsTheTimeBeforeIt() public {
        // readable at t0 + 500 under 600; lowering to 300 makes it unreadable from the change
        vm.warp(t0 + 500);
        _setStalePeriod(300);
        vm.expectRevert(PriceIsStale.selector);
        quoteOracle.getPrice("USDC");
        assertEq(quoteOracle.priceUnavailableSince("USDC"), t0 + 500);
        vm.warp(t0 + 800);
        settleFunding(address(0));
        _assertAccrued(500);
    }

    // ---- Path 2: a zero stale period ----

    function test_DisablingStalePeriodKeepsTheLiveTime() public {
        vm.warp(t0 + 300);
        assertEq(quoteOracle.getPrice("USDC"), 1e18);

        // the owner disables the price; a keeper settles in the same block
        _setStalePeriod(0);
        vm.expectRevert(Oracle_StalePeriodNotSet.selector);
        quoteOracle.getPrice("USDC");
        assertEq(quoteOracle.priceUnavailableSince("USDC"), t0 + 300, "outage start unknown");
        settleFunding(address(0));

        // the 300 readable seconds before the change accrue
        assertEq(vamm.lastFundingTimestamp(), t0 + 300);
        _assertAccrued(300);
    }

    function test_ReenablingStalePeriodSkipsTheDisabledTime() public {
        vm.warp(t0 + 300);
        _setStalePeriod(0);

        // a keeper settles while the price cannot be read, and alice cannot top up
        vm.warp(t0 + 600);
        settleFunding(address(0));
        assertEq(vamm.lastFundingTimestamp(), t0 + 600);
        _assertAccrued(300);
        _snap();
        vm.prank(alice);
        vm.expectRevert();
        clearingHouse.addMargin(ETH_PERP, 1e18);

        // the owner re-enables the price 400 seconds later and a keeper settles in the same block
        vm.warp(t0 + 1000);
        _setStalePeriod(1200);
        assertEq(quoteOracle.getPrice("USDC"), 1e18);
        // re-enabling is a recovery: the liquidation reaction window starts from it
        assertEq(quoteOracle.priceRestoredAt("USDC"), t0 + 1000);
        settleFunding(address(0));

        // none of the 400 seconds in which the price could not be read are charged
        _assertAccrued(0);

        // and the time after the change is
        vm.warp(t0 + 1100);
        settleFunding(address(0));
        _assertAccrued(100);
    }

    function test_DisabledPeriodBetweenTwoSettlementsIsSkipped() public {
        // disabled from t0 + 300 to t0 + 1000 with no settlement in between
        vm.warp(t0 + 300);
        _setStalePeriod(0);
        vm.warp(t0 + 1000);
        _setStalePeriod(1200);
        vm.warp(t0 + 1100);
        _assertPending(400);
        settleFunding(address(0));
        _assertAccrued(400);
    }

    // ---- Path 3: a new round ends the outage ----

    function test_NaturalRecoverySkipsTheRestOfTheOutage() public {
        // stale from t0 + 600; a keeper settlement at t0 + 900 skips the outage so far
        vm.warp(t0 + 900);
        settleFunding(address(0));
        assertEq(vamm.lastFundingTimestamp(), t0 + 900);
        _assertAccrued(600);
        _snap();

        // the outage continues and alice still cannot top up
        vm.warp(t0 + 1400);
        vm.expectRevert(PriceIsStale.selector);
        quoteOracle.getPrice("USDC");
        vm.prank(alice);
        vm.expectRevert();
        clearingHouse.addMargin(ETH_PERP, 1e18);

        // a new round ends the outage at t0 + 1500
        vm.warp(t0 + 1500);
        feed.push(1e8);
        assertEq(quoteOracle.priceResumedAt("USDC", 30 minutes), t0 + 1500);

        // the next keeper settlement accrues the 100 seconds since the recovery, not the 600 of the
        // outage that no settlement saw
        vm.warp(t0 + 1600);
        _assertPending(100);
        settleFunding(address(0));
        _assertAccrued(100);
    }

    function test_OutageWhollyBetweenTwoSettlementsIsSkipped() public {
        // stale from t0 + 600 to the round at t0 + 900; no settlement until t0 + 1000
        vm.warp(t0 + 900);
        feed.push(1e8);
        vm.warp(t0 + 1000);
        assertEq(quoteOracle.priceLiveSeconds("USDC", t0, t0 + 1000, type(uint256).max), 700);
        _assertPending(700);
        // alice's own settlement books the same time as a keeper's would
        settleFunding(alice);
        _assertAccrued(700);
    }

    function test_TwoOutagesInOneIntervalAreBothSkipped() public {
        // stale t0 + 600 .. t0 + 800, then again from t0 + 1400
        vm.warp(t0 + 800);
        feed.push(1e8);
        vm.warp(t0 + 1500);
        vm.expectRevert(PriceIsStale.selector);
        quoteOracle.getPrice("USDC");
        assertEq(quoteOracle.priceUnavailableSince("USDC"), t0 + 1400);
        settleFunding(address(0));
        _assertAccrued(1200);
    }

    function test_UnreadableRoundsAreSkippedUntilAReadableOne() public {
        // a zero answer at t0 + 200 and one at the aggregator's lower bound at t0 + 400 cannot be
        // read; the round at t0 + 700 can
        vm.warp(t0 + 200);
        feed.push(0);
        assertEq(quoteOracle.priceUnavailableSince("USDC"), t0 + 200);
        vm.warp(t0 + 400);
        feed.push(1e6);
        assertEq(quoteOracle.priceUnavailableSince("USDC"), t0 + 200);
        vm.warp(t0 + 700);
        feed.push(1e8);
        vm.warp(t0 + 750);
        settleFunding(address(0));
        _assertAccrued(250);
    }

    function test_ShortsPayOnlyTheLiveTimeAfterANaturalRecovery() public {
        // the index moves above the mark, so the short side pays
        uint256 index = 2100e18;
        setOraclePrice(index);
        settleFunding(address(0));
        _snap();
        uint256 mark = vamm.getMarkPrice();
        assertLt(mark, index);

        vm.warp(t0 + 900);
        settleFunding(address(0));
        vm.warp(t0 + 1500);
        feed.push(1e8);
        vm.warp(t0 + 1600);
        settleFunding(address(0));

        // 600 seconds before the outage and 100 after the recovery
        assertEq(vamm.liveFundingSeconds() - liveBefore, 700);
        assertEq(vamm.cumulativeLongPayPerUnitX18(), longPayBefore);
        uint256 perSettlement = (index - mark) * FUNDING_K * 600 / (1 days * 1e18)
            + (index - mark) * FUNDING_K * 100 / (1 days * 1e18);
        assertEq(vamm.cumulativeShortPayPerUnitX18() - shortPayBefore, perSettlement);
    }

    // ---- Owner changes without a settlement in the same transaction ----

    function test_RestoringChangeKeepsTheLiveTimeAfterIt() public {
        // stale from t0 + 600; a keeper settlement at t0 + 900 skips the outage
        vm.warp(t0 + 900);
        settleFunding(address(0));
        _snap();

        // the owner restores the price at t0 + 1000 by raising the period, without settling
        vm.warp(t0 + 1000);
        _setStalePeriod(1 hours);
        assertEq(quoteOracle.getPrice("USDC"), 1e18);

        // the next keeper settlement, 500 seconds later, accrues those 500 seconds only
        vm.warp(t0 + 1500);
        _assertPending(500);
        settleFunding(address(0));
        assertEq(vamm.lastFundingTimestamp(), t0 + 1500);
        _assertAccrued(500);
    }

    function test_FeedReplacementKeepsTheOutageBeforeIt() public {
        // stale from t0 + 600; at t0 + 900 the owner points the symbol at a feed with a fresh round
        vm.warp(t0 + 900);
        Round15RoundFeed fresh = new Round15RoundFeed();
        fresh.push(1e8);
        vm.prank(admin);
        quoteOracle.setPriceFeed("USDC", address(fresh));
        assertEq(quoteOracle.getPrice("USDC"), 1e18);

        vm.warp(t0 + 1000);
        settleFunding(address(0));
        _assertAccrued(700);
    }

    function test_ChangesInOneBlockLeaveOneSetting() public {
        vm.warp(t0 + 100);
        _setStalePeriod(900);
        _setStalePeriod(700);
        (, uint64 from, uint256 period) = quoteOracle.feedEpochs("USDC", 1);
        assertEq(from, t0 + 100);
        assertEq(period, 700);
        vm.expectRevert();
        quoteOracle.feedEpochs("USDC", 2);

        // readable through t0 + 700
        vm.warp(t0 + 1000);
        settleFunding(address(0));
        _assertAccrued(700);
    }

    // ---- Sequencer uptime feed ----

    function _useUptimeFeed() internal returns (Round15UptimeFeed uptime) {
        uptime = new Round15UptimeFeed();
        uptime.push(0, 1);
        vm.startPrank(admin);
        quoteOracle.setSequencerUptimeFeed(address(uptime));
        // the USDC round stays fresh throughout these tests
        quoteOracle.setPriceStalePeriodForToken("USDC", 1 days);
        vm.stopPrank();
        assertEq(quoteOracle.getPrice("USDC"), 1e18);
    }

    function test_SequencerOutageThatEndedIsSkipped() public {
        Round15UptimeFeed uptime = _useUptimeFeed();

        // down from t0 + 300, back up at t0 + 500, readable again once the grace period is over
        vm.warp(t0 + 400);
        uptime.push(1, t0 + 300);
        vm.expectRevert(SequencerDown.selector);
        quoteOracle.getPrice("USDC");
        assertEq(quoteOracle.priceUnavailableSince("USDC"), t0 + 300);
        vm.warp(t0 + 500);
        uptime.push(0, t0 + 500);

        // a keeper settles inside the grace period: the 300 seconds before the outage accrue
        vm.warp(t0 + 1000);
        assertEq(quoteOracle.priceUnavailableSince("USDC"), t0 + 300);
        settleFunding(address(0));
        _assertAccrued(300);
        _snap();

        // 300 seconds after the grace period ended: only those accrue
        vm.warp(t0 + 500 + 3600 + 300);
        assertEq(quoteOracle.getPrice("USDC"), 1e18);
        _assertPending(300);
        settleFunding(address(0));
        _assertAccrued(300);
    }

    function test_SequencerOutageWhollyBetweenTwoSettlementsIsSkipped() public {
        Round15UptimeFeed uptime = _useUptimeFeed();
        vm.warp(t0 + 400);
        uptime.push(1, t0 + 300);
        vm.warp(t0 + 500);
        uptime.push(0, t0 + 500);
        vm.warp(t0 + 500 + 3600 + 300);
        // 300 seconds before the outage and 300 after its grace period
        assertEq(
            quoteOracle.priceLiveSeconds("USDC", t0, t0 + 500 + 3600 + 300, type(uint256).max), 600
        );
        settleFunding(address(0));
        _assertAccrued(600);
    }

    function test_RemovingTheUptimeFeedKeepsTheOutageBeforeIt() public {
        Round15UptimeFeed uptime = _useUptimeFeed();
        vm.warp(t0 + 400);
        uptime.push(1, t0 + 300);

        // the owner removes the uptime feed at t0 + 800, which makes prices readable again
        vm.warp(t0 + 800);
        vm.prank(admin);
        quoteOracle.setSequencerUptimeFeed(address(0));
        assertEq(quoteOracle.getPrice("USDC"), 1e18);

        // 300 seconds before the sequencer went down and 200 after the change
        vm.warp(t0 + 1000);
        settleFunding(address(0));
        _assertAccrued(500);
    }

    // ---- The count itself ----

    function test_LiveSecondsStopsAtTheCapAndIgnoresTheFuture() public {
        vm.warp(t0 + 900);
        feed.push(1e8);
        vm.warp(t0 + 1000);
        // all of it: 600 + 100
        assertEq(quoteOracle.priceLiveSeconds("USDC", t0, t0 + 5000, type(uint256).max), 700);
        // the count runs back from the end and may stop once the cap is reached
        assertEq(quoteOracle.priceLiveSeconds("USDC", t0, t0 + 1000, 50), 100);
        // an interval that ends inside the outage, and one that lies before the token was set up
        assertEq(quoteOracle.priceLiveSeconds("USDC", t0 + 100, t0 + 850, type(uint256).max), 500);
        assertEq(quoteOracle.priceLiveSeconds("USDC", t0 - 500, t0, type(uint256).max), 0);
        assertEq(quoteOracle.priceLiveSeconds("WETH", t0, t0 + 1000, type(uint256).max), 0);
    }

    function test_GasLimitCannotChangeTheClassification() public {
        // the natural recovery: 600 unreadable seconds no settlement saw, then 100 readable ones
        vm.warp(t0 + 900);
        settleFunding(address(0));
        vm.warp(t0 + 1500);
        feed.push(1e8);
        vm.warp(t0 + 1600);
        _snap();

        uint256 snap = vm.snapshotState();
        uint256 settled;
        for (uint256 gasLimit = 100_000; gasLimit <= 1_500_000; gasLimit += 10_000) {
            (bool ok,) = address(clearingHouse).call{gas: gasLimit}(
                abi.encodeCall(clearingHouse.settleFunding, (ETH_PERP, address(0)))
            );
            if (ok) {
                // whenever the call goes through it accrued the 100 live seconds: never the outage
                // as well, and never nothing
                assertEq(vamm.liveFundingSeconds() - liveBefore, 100, "gas limit changed the count");
                assertEq(vamm.lastFundingTimestamp(), t0 + 1600);
                settled++;
            }
            vm.revertToState(snap);
            snap = vm.snapshotState();
        }
        assertGt(settled, 0, "no settlement went through");
    }

    function test_FeedWithUnreadableBoundsCanBeReplaced() public {
        // a symbol whose feed names an aggregator that does not answer its bounds cannot be read
        Round15BrokenBoundsFeed broken = new Round15BrokenBoundsFeed();
        vm.startPrank(admin);
        quoteOracle.setPriceFeed("EURC", address(broken));
        quoteOracle.setPriceStalePeriodForToken("EURC", 600);
        vm.stopPrank();
        vm.expectRevert();
        quoteOracle.getPrice("EURC");

        // the owner can still change its settings and replace the feed
        vm.warp(t0 + 300);
        Round15RoundFeed good = new Round15RoundFeed();
        good.push(1e8);
        vm.startPrank(admin);
        quoteOracle.setPriceStalePeriodForToken("EURC", 900);
        quoteOracle.setPriceFeed("EURC", address(good));
        vm.stopPrank();
        assertEq(quoteOracle.getPrice("EURC"), 1e18);
        assertEq(quoteOracle.priceRestoredAt("EURC"), t0 + 300);

        // nothing under the broken feed counts as readable; the time under the new one does
        vm.warp(t0 + 500);
        assertEq(quoteOracle.priceLiveSeconds("EURC", t0, t0 + 500, type(uint256).max), 200);
    }

    function test_TimeBeyondTheRoundLimitIsNotCharged() public {
        // a round every second for 300 seconds: the walk reads 256 rounds back from the latest,
        // which reaches t0 + 45, and does not vouch for the time before that
        for (uint256 i = 1; i <= 300; i++) {
            vm.warp(t0 + i);
            feed.push(1e8);
        }
        assertEq(quoteOracle.RESUME_LOOKBACK_ROUNDS(), 256);
        assertEq(quoteOracle.priceLiveSeconds("USDC", t0, t0 + 300, type(uint256).max), 255);
        settleFunding(address(0));
        _assertAccrued(255);
    }

    function test_AccruedTimeStaysWithinTheHourlyCap() public {
        // a market left alone for three hours with a one hour outage in the middle
        _setStalePeriod(1 hours);
        vm.warp(t0 + 2 hours);
        feed.push(1e8);
        vm.warp(t0 + 3 hours);
        settleFunding(address(0));
        _assertAccrued(1 hours);
    }
}

/// @notice Finding 45, round 15: the same holds for the index. An index outage that a new price has
/// already ended is left out of the funding clock, whether or not a settlement saw it.
contract AuditFixesPart2Round15_45IndexTest is Round15FundingClockBase {
    bytes32 internal constant ASSET = keccak256("GPU_HOURLY");
    uint256 internal constant MAX_AGE = 30 minutes;

    CuOracle internal cuOracle;
    CuOracleAdapter internal adapter;
    /// @dev Commit time of the index price the market starts with: readable until c0 + MAX_AGE
    uint256 internal c0;
    uint256 internal nonceCounter;

    function setUp() public override {
        super.setUp();
        vm.warp(100_000);
        _openPositions();

        vm.startPrank(admin);
        cuOracle = new CuOracle(admin, 1);
        cuOracle.registerAsset(ASSET);
        cuOracle.trackStaleBound(ASSET, MAX_AGE);
        cuOracle.setMarketRegistry(address(marketRegistry));
        vm.stopPrank();
        adapter = new CuOracleAdapter(address(cuOracle), ASSET, MAX_AGE);

        c0 = 100_000 + 1 hours;
        _publish(c0, c0 + 1);
        vm.startPrank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        clearingHouse.setHoldingFeeRate(ETH_PERP, FEE_RATE_BPS);
        vm.stopPrank();
        settleFunding(address(0));
        assertEq(vamm.lastFundingTimestamp(), c0 + 1);
        _snap();
    }

    /// @dev Commits the index price at `commitAt` and reveals it at `revealAt`
    function _publish(uint256 commitAt, uint256 revealAt) internal {
        bytes32 nonce = bytes32(++nonceCounter);
        vm.warp(commitAt);
        vm.prank(admin);
        cuOracle.commitPrice(ASSET, keccak256(abi.encodePacked(INDEX, nonce)));
        vm.warp(revealAt);
        vm.prank(admin);
        cuOracle.updatePrices(ASSET, INDEX, nonce);
    }

    function test_IndexRecoverySkipsTheRestOfTheOutage() public {
        uint256 staleFrom = c0 + MAX_AGE;
        // a keeper settles 300 seconds into the index outage: the live time before it accrues
        vm.warp(staleFrom + 300);
        vm.expectRevert(CuOracleAdapter.CuOracleAdapter_PriceStale.selector);
        adapter.getPrice();
        (uint256 since, uint256 until) = adapter.lastPriceOutage();
        assertEq(since, staleFrom);
        assertEq(until, type(uint256).max);
        settleFunding(address(0));
        _assertAccrued(MAX_AGE - 1);
        _snap();

        // the next price is committed at +500 and revealed at +600, which ends the outage
        _publish(staleFrom + 500, staleFrom + 600);
        assertEq(adapter.getPrice(), INDEX);
        (since, until) = adapter.lastPriceOutage();
        assertEq(since, staleFrom);
        assertEq(until, staleFrom + 600);

        // 200 seconds later a settlement accrues those 200 seconds, not the 300 of the outage that
        // no settlement saw
        vm.warp(staleFrom + 800);
        _assertPending(200);
        settleFunding(address(0));
        _assertAccrued(200);
    }

    function test_IndexOutageWhollyBetweenTwoSettlementsIsSkipped() public {
        uint256 staleFrom = c0 + MAX_AGE;
        _publish(staleFrom + 500, staleFrom + 600);
        vm.warp(staleFrom + 800);
        // live up to the stale moment and from the reveal on
        _assertPending(MAX_AGE - 1 + 200);
        settleFunding(alice);
        _assertAccrued(MAX_AGE - 1 + 200);
    }

    function test_PriceRevealedPastItsMaxAgeDoesNotEndTheOutage() public {
        uint256 staleFrom = c0 + MAX_AGE;
        // committed at +100 but only revealed 40 minutes later: stale on arrival
        _publish(staleFrom + 100, staleFrom + 100 + 40 minutes);
        vm.expectRevert(CuOracleAdapter.CuOracleAdapter_PriceStale.selector);
        adapter.getPrice();
        (uint256 since, uint256 until) = adapter.lastPriceOutage();
        assertEq(since, staleFrom, "outage restarted at the new price's stamp");
        assertEq(until, type(uint256).max);
        settleFunding(address(0));
        _assertAccrued(MAX_AGE - 1);
    }

    function test_NoOutageWhilePricesArriveInTime() public {
        _publish(c0 + 10 minutes, c0 + 20 minutes);
        (uint256 since, uint256 until) = adapter.lastPriceOutage();
        assertEq(since, 0);
        assertEq(until, 0);
        vm.warp(c0 + 25 minutes);
        settleFunding(address(0));
        _assertAccrued(25 minutes - 1);

        CuOracleAdapter unbounded = new CuOracleAdapter(address(cuOracle), ASSET, 0);
        vm.warp(c0 + 30 days);
        (since, until) = unbounded.lastPriceOutage();
        assertEq(since, 0);
        assertEq(until, 0);
    }

    function test_IndexAndQuoteOutagesInOneIntervalAreBothSkipped() public {
        // the quote price comes from a Chainlink-style feed, stale after 600 seconds
        Round15RoundFeed feed = new Round15RoundFeed();
        feed.push(1e8);
        vm.startPrank(admin);
        Oracle quoteOracle = new Oracle();
        quoteOracle.setPriceFeed("USDC", address(feed));
        quoteOracle.setPriceStalePeriodForToken("USDC", 600);
        vault.setOracle(address(quoteOracle));
        vm.stopPrank();
        settleFunding(address(0));
        uint256 start = c0 + 1;
        _snap();

        // quote: stale from start + 600 until a round at start + 900
        vm.warp(start + 900);
        feed.push(1e8);
        // index: stale from c0 + 30 minutes until the reveal 300 seconds later; the quote feed keeps
        // printing rounds meanwhile
        uint256 staleFrom = c0 + MAX_AGE;
        vm.warp(start + 1400);
        feed.push(1e8);
        vm.warp(staleFrom + 100);
        feed.push(1e8);
        _publish(staleFrom + 200, staleFrom + 300);
        feed.push(1e8);

        vm.warp(staleFrom + 500);
        // 600 before the quote outage, start + 900 .. staleFrom between the two, 200 after the reveal
        uint256 expected = 600 + (staleFrom - (start + 900)) + 200;
        _assertPending(expected);
        settleFunding(address(0));
        _assertAccrued(expected);
    }

    function test_MultiAssetIndexRecoverySkipsTheRestOfTheOutage() public {
        MultiAssetOracle underlying = new MultiAssetOracle();
        underlying.setMarketRegistry(address(marketRegistry));
        underlying.registerAsset(ASSET, INDEX);
        underlying.trackStaleBound(ASSET, MAX_AGE);
        MultiAssetOracleAdapter multi = new MultiAssetOracleAdapter(address(underlying), ASSET, MAX_AGE);
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(multi));
        uint256 start = c0 + 1;
        _snap();

        // stale from start + 30 minutes; a keeper settles 300 seconds into the outage
        uint256 staleFrom = start + MAX_AGE;
        vm.warp(staleFrom + 300);
        (uint256 since, uint256 until) = multi.lastPriceOutage();
        assertEq(since, staleFrom);
        assertEq(until, type(uint256).max);
        settleFunding(address(0));
        _assertAccrued(MAX_AGE);
        _snap();

        // the owner updates the price at +600; a settlement 200 seconds later accrues 200 seconds
        vm.warp(staleFrom + 600);
        underlying.updatePrice(ASSET, INDEX);
        (since, until) = multi.lastPriceOutage();
        assertEq(since, staleFrom);
        assertEq(until, staleFrom + 600);
        vm.warp(staleFrom + 800);
        settleFunding(address(0));
        _assertAccrued(200);

        // an update that arrives in time does not erase the outage before it
        underlying.updatePrice(ASSET, INDEX);
        (since, until) = multi.lastPriceOutage();
        assertEq(since, staleFrom);
        assertEq(until, staleFrom + 600);
    }
}
