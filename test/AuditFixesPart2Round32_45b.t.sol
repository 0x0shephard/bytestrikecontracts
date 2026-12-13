// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {Round15FundingClockBase, Round15RoundFeed} from "./AuditFixesPart2Round15_45.t.sol";
import {Oracle} from "../src/Oracle/Oracle.sol";
import {MultiAssetOracle} from "../src/Oracle/MultiAssetOracle.sol";
import {MultiAssetOracleAdapter} from "../src/Oracle/MultiAssetOracleAdapter.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";
import {IndexTotals} from "../src/Oracle/IndexTotals.sol";

/// @notice Finding 45, follow-up: funding reads the index oracle's running totals of readable
///         seconds and price-seconds, so every outage in an interval is left out however many updates
///         followed it, and the cost of an accrual does not depend on the number of updates.
contract AuditFixesPart2Round32_45TotalsTest is Round15FundingClockBase {
    bytes32 internal constant ASSET = keccak256("GPU_HOURLY");
    uint256 internal constant MAX_AGE = 10 minutes;

    MultiAssetOracle internal underlying;
    MultiAssetOracleAdapter internal adapter;

    function setUp() public override {
        super.setUp();
        underlying = new MultiAssetOracle();
        underlying.setMarketRegistry(address(marketRegistry));
        underlying.registerAsset(ASSET, INDEX);
        underlying.trackStaleBound(ASSET, MAX_AGE);
        adapter = new MultiAssetOracleAdapter(address(underlying), ASSET, MAX_AGE);
        _openPositions();
        vm.startPrank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        clearingHouse.setHoldingFeeRate(ETH_PERP, FEE_RATE_BPS);
        vm.stopPrank();
    }

    function _updateAt(uint256 ts) internal {
        vm.warp(ts);
        underlying.updatePrice(ASSET, INDEX);
    }

    /// @dev The reported repro: an outage followed by more than 32 updates is still left out. The
    ///      previous walk stretched the 33rd newest update back to the last settlement and charged
    ///      3,200 seconds here.
    function test_OutageBeforeManyUpdatesIsNotCharged() public {
        uint256 t = vm.getBlockTimestamp() + 1 hours;
        _updateAt(t);
        settleFunding(address(0));
        _snap();

        // stale from t + 10m; 40 updates 20 seconds apart from t + 40m
        for (uint256 i = 0; i < 40; i++) {
            _updateAt(t + 40 minutes + i * 20);
        }
        vm.warp(t + 40 minutes + 40 * 20);

        uint256 expected = 10 minutes + 40 * 20;
        _assertPending(expected);
        settleFunding(address(0));
        _assertAccrued(expected);
        assertEq(expected, 1400);
    }

    /// @dev Outages anywhere in the interval are left out, and the readings stay exact across
    ///      settlements that fall between updates
    function test_EveryOutageLeftOutAcrossSettlements() public {
        uint256 t = vm.getBlockTimestamp() + 1 hours;
        _updateAt(t);
        settleFunding(address(0));
        _snap();

        _updateAt(t + 5 minutes); // readable to t + 15m
        _updateAt(t + 20 minutes); // outage t + 15m .. t + 20m, readable to t + 30m
        vm.warp(t + 25 minutes);
        _assertPending(20 minutes);
        settleFunding(address(0));
        _assertAccrued(20 minutes);
        _snap();
        _updateAt(t + 33 minutes); // outage t + 30m .. t + 33m
        vm.warp(t + 40 minutes);
        // 5 minutes to t + 30m and 7 from t + 33m: 40 minutes less both outages in all
        _assertPending(12 minutes);
        settleFunding(address(0));
        _assertAccrued(12 minutes);
    }

    /// @dev A bound the oracle keeps no totals for only counts the seconds after the latest price's
    ///      arrival, so it can under-charge but never charges an outage
    function test_UntrackedBoundCountsOnlyTheCurrentPrice() public {
        underlying.untrackStaleBound(ASSET, MAX_AGE);
        uint256 t = vm.getBlockTimestamp() + 1 hours;
        _updateAt(t);
        settleFunding(address(0));
        _snap();

        _updateAt(t + 5 minutes);
        _updateAt(t + 30 minutes); // outage t + 15m .. t + 30m
        vm.warp(t + 35 minutes);
        _assertPending(5 minutes);
        settleFunding(address(0));
        _assertAccrued(5 minutes);

        (uint256 gen,,,,,) = adapter.indexCumulative(block.timestamp);
        assertEq(gen, 0, "untracked bound reports no totals");
    }

    /// @dev Tracking is owner-only, bounded, and restarts on asset removal
    function test_TrackingRules() public {
        vm.prank(alice);
        vm.expectRevert();
        underlying.trackStaleBound(ASSET, 1 hours);

        vm.expectRevert(IndexTotals.BoundAlreadyTracked.selector);
        underlying.trackStaleBound(ASSET, MAX_AGE);
        underlying.trackStaleBound(ASSET, 0);
        underlying.trackStaleBound(ASSET, 1 hours);
        underlying.trackStaleBound(ASSET, 2 hours);
        vm.expectRevert(IndexTotals.TooManyBounds.selector);
        underlying.trackStaleBound(ASSET, 3 hours);
        assertEq(underlying.trackedStaleBounds(ASSET).length, 4);

        // an unbounded adapter's totals grow by every second
        uint256 t0 = vm.getBlockTimestamp();
        (,,,, uint256 live0, uint256 ps0) = underlying.indexCumulative(ASSET, 0, t0);
        (,,,, uint256 live1, uint256 ps1) = underlying.indexCumulative(ASSET, 0, t0 + 3 days);
        assertEq(live1 - live0, 3 days);
        assertEq(ps1 - ps0, 3 days * INDEX);

        vm.expectRevert(IndexTotals.BoundNotTracked.selector);
        underlying.untrackStaleBound(ASSET, 5 hours);
    }
}

/// @notice The liquidation and settlement gas on a market whose index keeps running totals, with a
///         real quote Oracle, does not grow with the number of index updates since the last settlement,
///         and stays within a few thousand gas of the same market on an index without totals.
contract AuditFixesPart2Round32_45GasTest is BaseTest {
    bytes32 internal constant ASSET = keccak256("ETH_INDEX");
    uint256 internal constant MAX_AGE = 1 hours;

    MultiAssetOracle internal underlying;
    MultiAssetOracleAdapter internal adapter;

    function setUp() public override {
        super.setUp();
        Round15RoundFeed feed = new Round15RoundFeed();
        feed.push(1e8);
        underlying = new MultiAssetOracle();
        underlying.setMarketRegistry(address(marketRegistry));
        underlying.registerAsset(ASSET, INITIAL_ETH_PRICE);
        underlying.trackStaleBound(ASSET, MAX_AGE);
        adapter = new MultiAssetOracleAdapter(address(underlying), ASSET, MAX_AGE);

        vm.startPrank(admin);
        Oracle quoteOracle = new Oracle();
        quoteOracle.setPriceFeed("USDC", address(feed));
        quoteOracle.setPriceStalePeriodForToken("USDC", 30 days);
        vault.setOracle(address(quoteOracle));
        vm.stopPrank();

        fundAndDeposit(alice, 5000 * USDC_UNIT);
        openLongPosition(alice, ethQty(2), 0);
        fundAndDeposit(bob, 50000 * USDC_UNIT);
        openShortPosition(bob, ethQty(20), 0);
        // accruals in both directions first, so the measured ones update storage that is already set
        setOraclePrice(1800 * PRICE_PRECISION);
        vm.warp(vm.getBlockTimestamp() + 1 minutes);
        settleFunding(address(0));
        setOraclePrice(INITIAL_ETH_PRICE);
        vm.warp(vm.getBlockTimestamp() + 1 minutes);
        settleFunding(address(0));
    }

    /// @dev Every touched account and slot cold again, as at the start of a transaction, so the
    ///      measurements do not depend on what the test touched before
    function _coolAll() internal {
        vm.cool(address(clearingHouse));
        vm.cool(address(vamm));
        vm.cool(address(vault));
        vm.cool(address(marketRegistry));
        vm.cool(address(adapter));
        vm.cool(address(underlying));
        vm.cool(address(oracle));
        vm.cool(vault.oracle());
        vm.cool(address(usdc));
        vm.cool(address(feeRouter));
        vm.cool(address(insuranceFund));
    }

    function _useTotalsIndex() internal {
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        vm.warp(vm.getBlockTimestamp() + 1 minutes);
        settleFunding(address(0));
    }

    /// @dev `updates` index updates 20 seconds apart, the last one moving the index so alice can be
    ///      liquidated, then the gas of a settlement and (from the same state) of a liquidation
    function _gasAfter(uint256 updates, bool totals) internal returns (uint256 settleGas, uint256 liquidationGas) {
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i = 1; i < updates; i++) {
            vm.warp(t + i * 20);
            // below the mark throughout, so every case books funding in the same direction
            if (totals) underlying.updatePrice(ASSET, 1800 * PRICE_PRECISION);
            else setOraclePrice(1800 * PRICE_PRECISION);
        }
        vm.warp(t + updates * 20);
        if (totals) underlying.updatePrice(ASSET, 1200 * PRICE_PRECISION);
        else setOraclePrice(1200 * PRICE_PRECISION);
        vm.warp(t + updates * 20 + 10);
        assertTrue(isLiquidatable(alice), "alice liquidatable");

        uint256 snap = vm.snapshotState();
        _coolAll();
        uint256 g = gasleft();
        clearingHouse.settleFunding(ETH_PERP, address(0));
        settleGas = g - gasleft();
        vm.revertToState(snap);

        _coolAll();
        vm.prank(liquidator);
        g = gasleft();
        clearingHouse.liquidate(alice, ETH_PERP, ethQty(2), 0);
        liquidationGas = g - gasleft();
    }

    function test_GasDoesNotGrowWithIndexUpdates() public {
        uint256 snap = vm.snapshotState();
        (uint256 settleBase, uint256 liqBase) = _gasAfter(1, false);
        vm.revertToState(snap);
        _useTotalsIndex();
        uint256 snap2 = vm.snapshotState();
        (uint256 settle1, uint256 liq1) = _gasAfter(1, true);
        vm.revertToState(snap2);
        (uint256 settle100, uint256 liq100) = _gasAfter(100, true);

        emit log_named_uint("settleFunding gas, index without totals", settleBase);
        emit log_named_uint("settleFunding gas, totals, 1 update", settle1);
        emit log_named_uint("settleFunding gas, totals, 100 updates", settle100);
        emit log_named_uint("liquidation gas, index without totals", liqBase);
        emit log_named_uint("liquidation gas, totals, 1 update", liq1);
        emit log_named_uint("liquidation gas, totals, 100 updates", liq100);

        // Independent of the update count (a few hundred gas of storage warmth aside)
        assertApproxEqAbs(settle100, settle1, 2_000, "settlement gas grows with updates");
        assertApproxEqAbs(liq100, liq1, 2_000, "liquidation gas grows with updates");
        // The totals cost little over an index without them
        assertLt(settle100, settleBase + 15_000, "settlement overhead of the totals");
        assertLt(liq100, liqBase + 15_000, "liquidation overhead of the totals");
    }
}

/// @notice test_LiquidationGas (LiquidationTest) on an index that keeps running totals, measured the
///         same way, after 1 and after 100 index updates since the last settlement.
contract AuditFixesPart2Round32_45LiquidationGasTest is BaseTest {
    bytes32 internal constant ASSET = keccak256("ETH_INDEX");

    MultiAssetOracle internal underlying;

    function setUp() public override {
        super.setUp();
        underlying = new MultiAssetOracle();
        underlying.setMarketRegistry(address(marketRegistry));
        underlying.registerAsset(ASSET, INITIAL_ETH_PRICE);
        underlying.trackStaleBound(ASSET, 1 hours);
        MultiAssetOracleAdapter adapter = new MultiAssetOracleAdapter(address(underlying), ASSET, 1 hours);
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));
    }

    function _setIndex(bool totals, uint256 price) internal {
        if (totals) underlying.updatePrice(ASSET, price);
        else setOraclePrice(price);
    }

    function _liquidationGas(uint256 updates, bool totals) internal returns (uint256 gasUsed) {
        if (!totals) {
            vm.prank(admin);
            marketRegistry.setOracle(ETH_PERP, address(oracle));
        }
        uint128 size = ethQty(2);
        fundAndDeposit(alice, 5000 * USDC_UNIT);
        openLongPosition(alice, size, 0);
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i = 1; i < updates; i++) {
            vm.warp(t + i * 20);
            _setIndex(totals, INITIAL_ETH_PRICE);
        }
        vm.warp(t + updates * 20);
        _setIndex(totals, 1200 * PRICE_PRECISION);
        fundAndDeposit(bob, 50000 * USDC_UNIT);
        openShortPosition(bob, ethQty(20), 0);
        vm.warp(t + updates * 20 + 10);

        uint256 gasBefore = gasleft();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, size, 0);
        gasUsed = gasBefore - gasleft();
    }

    function test_LiquidationGasWithTotals() public {
        uint256 snap = vm.snapshotState();
        uint256 gasBase = _liquidationGas(1, false);
        vm.revertToState(snap);
        uint256 gas1 = _liquidationGas(1, true);
        vm.revertToState(snap);
        uint256 gas100 = _liquidationGas(100, true);
        emit log_named_uint("liquidation gas, index without totals", gasBase);
        emit log_named_uint("liquidation gas, totals, 1 update", gas1);
        emit log_named_uint("liquidation gas, totals, 100 updates", gas100);
        assertApproxEqAbs(gas100, gas1, 2_000, "liquidation gas grows with updates");
        assertLt(gas100, gasBase + 15_000, "liquidation overhead of the totals");
    }
}

/// @notice CuOracle keeps the same totals per tracked bound, from reveal to reveal, and a price stale
///         on arrival adds nothing.
contract AuditFixesPart2Round32_45CuTotalsTest is Round15FundingClockBase {
    bytes32 internal constant ASSET = keccak256("GPU_HOURLY");
    uint256 internal constant MAX_AGE = 30 minutes;

    CuOracle internal cuOracle;
    CuOracleAdapter internal adapter;
    uint256 internal nonceCounter;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        cuOracle = new CuOracle(admin, 1);
        cuOracle.registerAsset(ASSET);
        cuOracle.trackStaleBound(ASSET, MAX_AGE);
        vm.stopPrank();
        adapter = new CuOracleAdapter(address(cuOracle), ASSET, MAX_AGE);
    }

    function _publish(uint256 commitAt, uint256 revealAt, uint256 price) internal {
        vm.warp(commitAt);
        vm.prank(admin);
        cuOracle.commitPrice(ASSET, keccak256(abi.encodePacked(price, bytes32(nonceCounter + 1))));
        vm.warp(revealAt);
        nonceCounter++;
        vm.prank(admin);
        cuOracle.updatePrices(ASSET, price, bytes32(nonceCounter));
    }

    function test_TotalsFollowRevealsAndStamps() public {
        uint256 c = vm.getBlockTimestamp() + 1 hours;
        _publish(c, c + 1, 100e18); // readable c+1 .. c+30m
        (uint256 gen, uint256 since,,, uint256 live0, uint256 ps0) = adapter.indexCumulative(c + 1);
        assertGt(gen, 0);
        assertEq(since, c + 1);

        _publish(c + 10 minutes, c + 50 minutes, 200e18); // stale on arrival (stamp + 30m < reveal)
        _publish(c + 55 minutes, c + 60 minutes, 300e18); // readable c+60m .. c+85m
        (,,,, uint256 live1, uint256 ps1) = adapter.indexCumulative(c + 90 minutes);
        uint256 first = 30 minutes - 1;
        uint256 third = 25 minutes;
        assertEq(live1 - live0, first + third, "readable seconds");
        assertEq(ps1 - ps0, first * 100e18 + third * 300e18, "price-seconds");
    }
}
