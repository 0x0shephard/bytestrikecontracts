// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {Oracle} from "../src/Oracle/Oracle.sol";
import {Round15RoundFeed} from "./AuditFixesPart2Round15_45.t.sol";

/// @dev A Chainlink EACAggregatorProxy model: round ids are (phase << 64) | aggregatorRound, and
///      upgradePhase starts a new aggregator at any round. With `exposePhases` it answers
///      phaseAggregators like the real proxy (each phase's aggregator reports its latestRound).
contract Round38PhaseProxyFeed {
    struct Round {
        int256 answer;
        uint256 updatedAt;
    }

    mapping(uint80 => Round) internal rounds;
    mapping(uint16 => uint64) public phaseLatest;
    mapping(uint16 => address) internal aggs;
    uint16 public currentPhase = 1;
    uint80 public latestId;
    bool public exposePhases;
    int192 public constant minAnswer = 1e6;
    int192 public constant maxAnswer = 1e10;

    constructor(bool exposePhases_) {
        exposePhases = exposePhases_;
        aggs[1] = address(new Round38PhaseAggregator(this, 1));
    }

    function pushAt(int256 answer, uint256 at) public {
        uint64 r = phaseLatest[currentPhase] + 1;
        phaseLatest[currentPhase] = r;
        latestId = (uint80(currentPhase) << 64) | uint80(r);
        rounds[latestId] = Round(answer, at);
    }

    function push(int256 answer) external {
        pushAt(answer, block.timestamp);
    }

    /// @dev Confirms a new aggregator whose first round on the proxy is `firstRound`
    function upgradePhase(uint64 firstRound) external {
        currentPhase += 1;
        aggs[currentPhase] = address(new Round38PhaseAggregator(this, currentPhase));
        phaseLatest[currentPhase] = firstRound - 1;
    }

    function phaseAggregators(uint16 phase) external view returns (address) {
        require(exposePhases, "no phases");
        return aggs[phase];
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function aggregator() external view returns (address) {
        return address(this);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        Round memory r = rounds[latestId];
        return (latestId, r.answer, r.updatedAt, r.updatedAt, latestId);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        Round memory r = rounds[id];
        return (id, r.answer, r.updatedAt, r.updatedAt, id);
    }
}

contract Round38PhaseAggregator {
    Round38PhaseProxyFeed internal proxy;
    uint16 internal phase;

    constructor(Round38PhaseProxyFeed proxy_, uint16 phase_) {
        proxy = proxy_;
        phase = phase_;
    }

    function latestRound() external view returns (uint256) {
        return proxy.phaseLatest(phase);
    }
}

/// @notice Risk-increasing actions wait for the liquidation reaction window, liquidations need a live
///         quote price, and the reaction window survives Chainlink aggregator phase upgrades.
contract Round38Finding25Test is BaseTest {
    uint256 internal constant WINDOW = 30 minutes;

    Oracle internal quoteOracle;
    Round15RoundFeed internal feed;
    address internal carol = makeAddr("carol");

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

        fundAndDeposit(carol, 4_000e18);
        vm.startPrank(carol);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, vm.getBlockTimestamp());
        clearingHouse.addMargin(ETH_PERP, 500e18);
        vm.stopPrank();
        fundAndDeposit(bob, 2_000e18);
    }

    /// @dev The USDC feed goes stale, then a round makes it readable again at the returned time
    function _staleThenResume() internal returns (uint256 resumedAt) {
        vm.warp(vm.getBlockTimestamp() + 20 minutes);
        feed.push(1e8);
        vm.warp(vm.getBlockTimestamp() + 1 hours + 10 minutes);
        feed.push(1e8);
        resumedAt = vm.getBlockTimestamp();
    }

    /// @notice The reported sequence: inside the window an open, an increase, a flip, removeMargin and a
    ///         withdrawal from an account with a position all revert; a pure reduction still goes through;
    ///         after the window the open works.
    function test_RiskIncreasingActionsWaitForTheReactionWindow() public {
        uint256 resumedAt = _staleThenResume();
        vm.warp(resumedAt + 1);

        vm.prank(bob);
        vm.expectRevert(ClearingHouse.LiquidationReactionWindow.selector);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, vm.getBlockTimestamp());

        vm.startPrank(carol);
        vm.expectRevert(ClearingHouse.LiquidationReactionWindow.selector);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, vm.getBlockTimestamp());
        vm.expectRevert(ClearingHouse.LiquidationReactionWindow.selector);
        clearingHouse.openPosition(ETH_PERP, false, 2e18, 0, vm.getBlockTimestamp());
        vm.expectRevert(ClearingHouse.LiquidationReactionWindow.selector);
        clearingHouse.removeMargin(ETH_PERP, 400e18);
        vm.expectRevert(ClearingHouse.LiquidationReactionWindow.selector);
        clearingHouse.withdraw(address(usdc), 100e18);
        // A pure reduction lowers risk: allowed
        clearingHouse.openPosition(ETH_PERP, false, 0.5e18, 0, vm.getBlockTimestamp());
        vm.stopPrank();
        assertEq(clearingHouse.getPosition(carol, ETH_PERP).size, int256(0.5e18));

        // A wallet with no position can still take its collateral out
        vm.prank(bob);
        clearingHouse.withdraw(address(usdc), 100e18);

        vm.warp(resumedAt + WINDOW);
        feed.push(1e8);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, vm.getBlockTimestamp());
        vm.prank(carol);
        clearingHouse.removeMargin(ETH_PERP, 100e18);
    }

    /// @notice While the quote price is unreadable a liquidation reverts with QuoteOracleUnavailable before
    ///         anything else, so no liquidation (or shortfall cover) runs on an unpriced quote token.
    function test_LiquidationNeedsALiveQuotePrice() public {
        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);
        vm.expectRevert();
        quoteOracle.getPrice("USDC");
        oracle.setPrice((INITIAL_ETH_PRICE * 50) / 100);
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.QuoteOracleUnavailable.selector);
        clearingHouse.liquidate(carol, ETH_PERP, 1e18, 0);
    }
}

/// @notice priceResumedAt and priceLiveSeconds across Chainlink aggregator phase upgrades.
contract Round38Finding25PhaseTest is BaseTest {
    uint256 internal constant WINDOW = 30 minutes;

    function setUp() public override {
        super.setUp();
        vm.warp(1_000_000);
    }

    function _oracleFor(Round38PhaseProxyFeed f) internal returns (Oracle o) {
        o = new Oracle();
        o.setPriceFeed("USDC", address(f));
        o.setPriceStalePeriodForToken("USDC", 10 minutes);
    }

    /// @notice The reported model (no phaseAggregators lookup): a stale phase recovered by an upgrade, and an
    ///         upgrade inside an open window, both keep a window open instead of returning 0, and the window
    ///         an unrecorded upgrade holds open is recorded by anyone and then runs its 30 minutes.
    function test_PhaseUpgradeKeepsTheWindow() public {
        Round38PhaseProxyFeed f = new Round38PhaseProxyFeed(false);
        f.push(1e8);
        Oracle o = _oracleFor(f);

        vm.warp(vm.getBlockTimestamp() + 20 minutes);
        f.upgradePhase(1);
        f.push(1e8);
        uint256 recoveryTs = vm.getBlockTimestamp();
        assertEq(o.priceResumedAt("USDC", WINDOW), recoveryTs);
        o.recordPriceResume("USDC");
        assertEq(o.lastSeenPhase("USDC"), 2);
        assertEq(o.priceResumedAt("USDC", WINDOW), recoveryTs);

        // A stale gap on the new phase, then an upgrade five minutes into that window
        vm.warp(recoveryTs + 20 minutes);
        f.push(1e8);
        uint256 recovery2Ts = vm.getBlockTimestamp();
        vm.warp(recovery2Ts + 5 minutes);
        assertEq(o.priceResumedAt("USDC", WINDOW), recovery2Ts);
        f.upgradePhase(1);
        f.push(1e8);
        assertEq(o.priceResumedAt("USDC", WINDOW), vm.getBlockTimestamp(), "upgrade cut the window short");

        // Unrecorded, the upgrade keeps reporting a recovery now; recorded, it runs its window and ends
        vm.warp(vm.getBlockTimestamp() + 40 minutes);
        f.push(1e8);
        assertEq(o.priceResumedAt("USDC", WINDOW), vm.getBlockTimestamp());
        o.recordPriceResume("USDC");
        uint256 recordedAt = vm.getBlockTimestamp();
        for (uint256 i = 0; i < 7; i++) {
            vm.warp(vm.getBlockTimestamp() + 5 minutes);
            f.push(1e8);
        }
        assertEq(recordedAt + WINDOW < vm.getBlockTimestamp(), true);
        assertEq(o.priceResumedAt("USDC", WINDOW), 0);
    }

    /// @notice An aggregator confirmed with rounds it collected long before (older than the scan window)
    ///         still opens the window: the phase change is reported until recorded
    function test_PreAccumulatedAggregatorOpensTheWindow() public {
        Round38PhaseProxyFeed f = new Round38PhaseProxyFeed(true);
        f.push(1e8);
        Oracle o = _oracleFor(f);
        vm.warp(vm.getBlockTimestamp() + 3 hours);
        // the old aggregator went stale; the new one printed gap-free rounds for the last two hours
        f.upgradePhase(1);
        for (uint256 i = 24; i > 0; i--) {
            f.pushAt(1e8, vm.getBlockTimestamp() - i * 5 minutes);
        }
        f.push(1e8);
        assertEq(o.priceResumedAt("USDC", WINDOW), vm.getBlockTimestamp());
        o.recordPriceResume("USDC");
        assertEq(o.priceResumedAt("USDC", WINDOW), vm.getBlockTimestamp());
    }

    /// @notice With the proxy's phaseAggregators the history walk crosses into the previous phase: a gap-free
    ///         upgrade (to an aggregator whose first proxy round is round 40) leaves every second readable,
    ///         and a stale gap across an upgrade is left out.
    function test_LiveSecondsCrossPhases() public {
        Round38PhaseProxyFeed f = new Round38PhaseProxyFeed(true);
        f.push(1e8);
        Oracle o = _oracleFor(f);
        uint256 t0 = vm.getBlockTimestamp();

        vm.warp(t0 + 5 minutes);
        f.upgradePhase(40);
        f.push(1e8);
        vm.warp(t0 + 10 minutes);
        assertEq(o.priceLiveSeconds("USDC", t0, vm.getBlockTimestamp(), 1 days), 10 minutes);

        // stale from t0 + 15m to the upgrade at t0 + 30m
        vm.warp(t0 + 30 minutes);
        f.upgradePhase(1);
        f.push(1e8);
        vm.warp(t0 + 35 minutes);
        assertEq(o.priceLiveSeconds("USDC", t0, vm.getBlockTimestamp(), 1 days), 20 minutes);
    }
}
