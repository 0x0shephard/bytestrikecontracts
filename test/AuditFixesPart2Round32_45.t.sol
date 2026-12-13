// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Round15FundingClockBase} from "./AuditFixesPart2Round15_45.t.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";
import {MultiAssetOracle} from "../src/Oracle/MultiAssetOracle.sol";
import {MultiAssetOracleAdapter} from "../src/Oracle/MultiAssetOracleAdapter.sol";

/// @notice Finding 45, round 32: index outages are read from the oracles' update lists (reporting)
///         and running totals (funding), so later updates never erase one, a price stale on arrival
///         never counts as readable, and every outage since the last settlement is left out of
///         funding and the holding fee.
contract AuditFixesPart2Round32_45MultiTest is Round15FundingClockBase {
    bytes32 internal constant ASSET = keccak256("GPU_HOURLY");
    uint256 internal constant MAX_AGE = 1 days;

    MultiAssetOracle internal underlying;
    MultiAssetOracleAdapter internal adapter;
    uint256 internal u0;

    function setUp() public override {
        super.setUp();
        underlying = new MultiAssetOracle();
        underlying.setMarketRegistry(address(marketRegistry));
        underlying.registerAsset(ASSET, INDEX);
        underlying.trackStaleBound(ASSET, MAX_AGE);
        adapter = new MultiAssetOracleAdapter(address(underlying), ASSET, MAX_AGE);
        u0 = underlying.lastUpdated(ASSET);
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

    /// @dev Inverted PoC: a second update after the one that ended the outage keeps the outage
    function test_SecondIndexUpdateKeepsTheOutage() public {
        vm.warp(u0 + MAX_AGE - 25 minutes);
        settleFunding(address(0));
        _snap();

        uint256 u1 = u0 + MAX_AGE + 20 minutes;
        _updateAt(u1);
        _updateAt(u1 + 1 minutes);
        (uint256 since, uint256 until) = adapter.lastPriceOutage();
        assertEq(since, u0 + MAX_AGE, "outage start kept");
        assertEq(until, u1, "outage end kept");

        vm.warp(u1 + 2 minutes);
        _assertPending(27 minutes);
        settleFunding(address(0));
        _assertAccrued(27 minutes);
    }

    /// @dev Two outages in one interval, each followed by more updates, are both left out
    function test_TwoOutagesInOneIntervalAreBothSkipped() public {
        MultiAssetOracleAdapter tight = new MultiAssetOracleAdapter(address(underlying), ASSET, 10 minutes);
        underlying.trackStaleBound(ASSET, 10 minutes);
        uint256 t = u0 + 1 hours;
        _updateAt(t);
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(tight));
        settleFunding(address(0));
        _snap();

        // stale from t + 10m, restored at t + 15m; stale from t + 30m, restored at t + 35m
        _updateAt(t + 15 minutes);
        _updateAt(t + 20 minutes);
        _updateAt(t + 35 minutes);
        _updateAt(t + 40 minutes);
        vm.warp(t + 42 minutes);
        (uint256 since, uint256 until) = tight.lastPriceOutage();
        assertEq(since, t + 30 minutes);
        assertEq(until, t + 35 minutes);

        uint256 expected = 10 minutes + 15 minutes + 7 minutes;
        _assertPending(expected);
        settleFunding(address(0));
        _assertAccrued(expected);
    }

    /// @dev An adapter reports the current outage from the last price readable on arrival
    function test_UnavailableSinceFollowsTheList() public {
        vm.warp(u0 + MAX_AGE + 1 hours);
        assertEq(adapter.priceUnavailableSince(""), u0 + MAX_AGE);
        _updateAt(u0 + MAX_AGE + 2 hours);
        assertEq(adapter.priceUnavailableSince(""), 0);
        assertEq(adapter.priceUpdateCount(), 2);
        (uint256 at, uint256 price, uint256 readableUntil) = adapter.priceUpdateAt(1);
        assertEq(at, u0 + MAX_AGE + 2 hours);
        assertEq(price, INDEX);
        assertEq(readableUntil, at + MAX_AGE);
    }
}

contract AuditFixesPart2Round32_45CuTest is Round15FundingClockBase {
    bytes32 internal constant ASSET = keccak256("GPU_HOURLY");
    uint256 internal constant MAX_AGE = 30 minutes;

    CuOracle internal cuOracle;
    CuOracleAdapter internal adapter;
    uint256 internal c0;
    uint256 internal nonceCounter;

    function setUp() public override {
        super.setUp();
        _openPositions();
        vm.startPrank(admin);
        cuOracle = new CuOracle(admin, 1);
        cuOracle.registerAsset(ASSET);
        cuOracle.trackStaleBound(ASSET, MAX_AGE);
        cuOracle.setMarketRegistry(address(marketRegistry));
        vm.stopPrank();
        adapter = new CuOracleAdapter(address(cuOracle), ASSET, MAX_AGE);
        c0 = vm.getBlockTimestamp() + 1 hours;
        _commit(c0);
        _reveal(c0 + 1);
        vm.startPrank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        clearingHouse.setHoldingFeeRate(ETH_PERP, FEE_RATE_BPS);
        vm.stopPrank();
    }

    function _commit(uint256 at) internal {
        vm.warp(at);
        vm.prank(admin);
        cuOracle.commitPrice(ASSET, keccak256(abi.encodePacked(INDEX, bytes32(nonceCounter + 1))));
    }

    function _reveal(uint256 at) internal {
        vm.warp(at);
        nonceCounter++;
        vm.prank(admin);
        cuOracle.updatePrices(ASSET, INDEX, bytes32(nonceCounter));
    }

    /// @dev Inverted PoC: a reveal stale on arrival does not move the outage start
    function test_LateRevealKeepsTheOutageStart() public {
        _commit(c0 + 10 minutes);
        vm.warp(c0 + 25 minutes);
        settleFunding(address(0));
        _snap();

        _reveal(c0 + 50 minutes);
        vm.expectRevert(CuOracleAdapter.CuOracleAdapter_PriceStale.selector);
        adapter.getPrice();
        (uint256 since, uint256 until) = adapter.lastPriceOutage();
        assertEq(since, c0 + 30 minutes);
        assertEq(until, type(uint256).max);
        assertEq(adapter.priceUnavailableSince(""), c0 + 30 minutes);

        _commit(c0 + 55 minutes);
        _reveal(c0 + 60 minutes);
        assertEq(adapter.getPrice(), INDEX);

        vm.warp(c0 + 65 minutes);
        (since, until) = adapter.lastPriceOutage();
        assertEq(since, c0 + 30 minutes, "outage starts when the last readable price went stale");
        assertEq(until, c0 + 60 minutes);

        _assertPending(10 minutes);
        settleFunding(address(0));
        _assertAccrued(10 minutes);
    }

    /// @dev The reveal list keeps when each price reached readers and the commit time it is stamped with
    function test_RevealListRecordsRevealAndStamp() public {
        assertEq(cuOracle.priceUpdateCount(ASSET), 1);
        (uint256 revealedAt, uint256 price, uint256 stampedAt) = cuOracle.priceUpdateAt(ASSET, 0);
        assertEq(revealedAt, c0 + 1);
        assertEq(price, INDEX);
        assertEq(stampedAt, c0);
    }
}
