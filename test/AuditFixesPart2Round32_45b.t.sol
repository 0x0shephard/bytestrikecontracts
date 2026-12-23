// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {Round15FundingClockBase, Round15RoundFeed} from "./AuditFixesPart2Round15_45.t.sol";
import {Oracle} from "../src/Oracle/Oracle.sol";
import {MultiAssetOracle} from "../src/Oracle/MultiAssetOracle.sol";
import {MultiAssetOracleAdapter} from "../src/Oracle/MultiAssetOracleAdapter.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {vAMM} from "../src/vAMM.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @dev An index oracle with only getPrice(): it lists no history and names no publisher.
contract PlainIndexOracle {
    function getPrice() external pure returns (uint256) {
        return 2000e18;
    }
}

/// @notice Finding 45, follow-up: the index publisher pokes every market reading the asset before it
///         publishes (MarketRegistry.onIndexPublish), so each accrual normally holds a single index,
///         and the vAMM reads the stretches of the interval from the oracle's price history. Every
///         outage is left out exactly, however many updates followed it, and failed pokes are walked.
contract AuditFixesPart2Round32_45PushTest is Round15FundingClockBase {
    bytes32 internal constant ASSET = keccak256("GPU_HOURLY");
    uint256 internal constant MAX_AGE = 10 minutes;

    MultiAssetOracle internal underlying;
    MultiAssetOracleAdapter internal adapter;

    function setUp() public override {
        super.setUp();
        underlying = new MultiAssetOracle();
        underlying.setMarketRegistry(address(marketRegistry));
        underlying.registerAsset(ASSET, INDEX);
        adapter = new MultiAssetOracleAdapter(address(underlying), ASSET, MAX_AGE);
        _openPositions();
        vm.startPrank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        clearingHouse.setHoldingFeeRate(ETH_PERP, FEE_RATE_BPS);
        vm.stopPrank();
    }

    function _updateAt(uint256 ts) internal {
        vm.warp(ts);
        underlying.updatePrice(ASSET, INDEX, block.timestamp);
    }

    /// @dev Long-pays funding for `secs` seconds at `index` (below the mark)
    function _longPay(uint256 index, uint256 secs) internal view returns (uint256) {
        return (vamm.getMarkPrice() - index) * FUNDING_K * secs / (1 days * 1e18);
    }

    /// @dev The reported repro: an outage followed by 40 updates is still left out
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

    /// @dev Outages anywhere in the interval are left out, across settlements between updates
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

    /// @dev A publish first accrues the market up to now at the price it replaces
    function test_PublishAccruesAtTheReplacedPriceFirst() public {
        uint256 t = vm.getBlockTimestamp() + 1 hours;
        _updateAt(t);
        settleFunding(address(0));
        uint256 pay0 = vamm.cumulativeLongPayPerUnitX18();
        uint256 live0 = vamm.liveFundingSeconds();

        vm.warp(t + 5 minutes);
        uint256 lower = INDEX * 98 / 100;
        underlying.updatePrice(ASSET, lower, block.timestamp);
        assertEq(vamm.lastFundingTimestamp(), t + 5 minutes, "publish did not poke the market");
        assertEq(vamm.liveFundingSeconds() - live0, 5 minutes);
        assertApproxEqAbs(
            vamm.cumulativeLongPayPerUnitX18() - pay0, _longPay(INDEX, 5 minutes), fundingTolerance, "not at the replaced price"
        );

        vm.warp(t + 8 minutes);
        settleFunding(address(0));
        assertApproxEqAbs(
            vamm.cumulativeLongPayPerUnitX18() - pay0,
            _longPay(INDEX, 5 minutes) + _longPay(lower, 3 minutes),
            fundingTolerance,
            "new price not current from its publish"
        );
    }

    /// @dev Publishes whose pokes failed are walked at the next accrual: each stretch at its own price
    function test_MissedPokesAreWalked() public {
        uint256 t = vm.getBlockTimestamp() + 1 hours;
        _updateAt(t);
        settleFunding(address(0));
        uint256 pay0 = vamm.cumulativeLongPayPerUnitX18();
        uint256 live0 = vamm.liveFundingSeconds();

        vm.mockCallRevert(address(vamm), abi.encodeWithSignature("onIndexPublish()"), "down");
        vm.warp(t + 2 minutes);
        vm.expectEmit(true, true, true, false, address(marketRegistry));
        emit MarketRegistry.IndexPokeFailed(address(underlying), ASSET, address(vamm));
        underlying.updatePrice(ASSET, INDEX * 99 / 100, block.timestamp);
        vm.warp(t + 5 minutes);
        underlying.updatePrice(ASSET, INDEX * 97 / 100, block.timestamp);
        vm.warp(t + 20 minutes); // stale from t + 15m
        underlying.updatePrice(ASSET, INDEX * 96 / 100, block.timestamp);
        vm.clearMockedCalls();
        assertEq(vamm.lastFundingTimestamp(), t, "a failed poke moved the clock");

        vm.warp(t + 24 minutes);
        uint256 expected = _longPay(INDEX, 2 minutes) + _longPay(INDEX * 99 / 100, 3 minutes)
            + _longPay(INDEX * 97 / 100, 10 minutes) + _longPay(INDEX * 96 / 100, 4 minutes);
        uint256 pending = vamm.currentCumulativeLongPayPerUnitX18();
        assertApproxEqAbs(pending - pay0, expected, fundingTolerance, "view");
        settleFunding(address(0));
        assertEq(vamm.cumulativeLongPayPerUnitX18(), pending, "view and settlement differ");
        assertApproxEqAbs(
            vamm.cumulativeLongPayPerUnitX18() - pay0, expected, fundingTolerance, "stretches not priced at their index"
        );
        assertEq(vamm.liveFundingSeconds() - live0, 19 minutes, "outage charged");
    }

    /// @dev More missed publishes than one accrual reads: the older stretches are not charged
    function test_UpdatesBeyondTheWalkAreNotCharged() public {
        uint256 t = vm.getBlockTimestamp() + 1 hours;
        _updateAt(t);
        settleFunding(address(0));
        _snap();

        vm.mockCallRevert(address(vamm), abi.encodeWithSignature("onIndexPublish()"), "down");
        uint256 n = vamm.MAX_INDEX_UPDATES_PER_ACCRUAL() + 2;
        for (uint256 i = 1; i <= n; i++) {
            _updateAt(t + i * 30);
        }
        vm.clearMockedCalls();
        vm.warp(t + n * 30 + 60);
        // only the stretches of the newest MAX_INDEX_UPDATES_PER_ACCRUAL updates count
        uint256 expected = (vamm.MAX_INDEX_UPDATES_PER_ACCRUAL() - 1) * 30 + 60;
        _assertPending(expected);
        settleFunding(address(0));
        _assertAccrued(expected);
    }

    /// @dev A publish must forward enough gas for every poke: it cannot skip them through its limit
    function test_PublishNeedsGasForEveryPoke() public {
        vm.warp(vm.getBlockTimestamp() + 1 minutes);
        vm.expectRevert(bytes("Index poke gas"));
        underlying.updatePrice{gas: 300_000}(ASSET, INDEX, block.timestamp);
        underlying.updatePrice{gas: 1_000_000}(ASSET, INDEX, block.timestamp);
        assertEq(vamm.lastFundingTimestamp(), vm.getBlockTimestamp());
    }

    /// @dev Only the registry pokes a vAMM, and the registry only answers a publisher for its own pairs
    function test_PokesAreRegistryOnly() public {
        vm.expectRevert(bytes("Not registry"));
        vamm.onIndexPublish();
        uint256 last = vamm.lastFundingTimestamp();
        vm.warp(vm.getBlockTimestamp() + 1 minutes);
        marketRegistry.onIndexPublish(ASSET); // the caller publishes nothing a market reads
        assertEq(vamm.lastFundingTimestamp(), last);
    }

    /// @dev Settling in the same block just before a publish (front-running it) or just after it
    ///      changes nothing: every second is priced at the index current in it
    function test_SettlementAroundAPublishChangesNothing() public {
        uint256 t = vm.getBlockTimestamp() + 1 hours;
        _updateAt(t);
        settleFunding(address(0));
        uint256 pay0 = vamm.cumulativeLongPayPerUnitX18();
        uint256 lower = INDEX * 98 / 100;
        uint256 snap = vm.snapshotState();
        uint256[3] memory totals;
        for (uint256 mode = 0; mode < 3; mode++) {
            vm.revertToState(snap);
            vm.warp(t + 7 minutes);
            if (mode == 1) settleFunding(alice); // before the publish
            underlying.updatePrice(ASSET, lower, block.timestamp);
            if (mode == 2) settleFunding(alice); // after it
            vm.warp(t + 9 minutes);
            settleFunding(address(0));
            totals[mode] = vamm.cumulativeLongPayPerUnitX18() - pay0;
        }
        assertApproxEqAbs(totals[0], _longPay(INDEX, 7 minutes) + _longPay(lower, 2 minutes), fundingTolerance);
        assertEq(totals[1], totals[0]);
        assertEq(totals[2], totals[0]);
    }
}

/// @notice The reviewed quote-outage case: half an hour with the index at the mark and the quote price
///         readable, then half an hour with the index 10% above the mark and the quote price stale.
///         One settlement at the end books 1,800 live seconds at the mark and no funding.
contract AuditFixesPart2Round32_45QuoteOutageTest is BaseTest {
    bytes32 internal constant ASSET = keccak256("ETH_INDEX");

    MultiAssetOracle internal underlying;
    Round15RoundFeed internal feed;
    address internal carol;

    function setUp() public override {
        super.setUp();
        carol = makeAddr("carol");
        fundAndDeposit(alice, 100_000 * USDC_UNIT);
        fundAndDeposit(carol, 100_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10 ether, 0, block.timestamp);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 10 ether, 0, block.timestamp);

        underlying = new MultiAssetOracle();
        underlying.setMarketRegistry(address(marketRegistry));
        underlying.registerAsset(ASSET, getMarkPrice());
        MultiAssetOracleAdapter adapter = new MultiAssetOracleAdapter(address(underlying), ASSET, 1 days);

        feed = new Round15RoundFeed();
        feed.push(1e8);
        vm.startPrank(admin);
        Oracle quoteOracle = new Oracle();
        quoteOracle.setPriceFeed("USDC", address(feed));
        quoteOracle.setPriceStalePeriodForToken("USDC", 30 minutes);
        vault.setOracle(address(quoteOracle));
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        clearingHouse.setHoldingFeeRate(ETH_PERP, 1000);
        vm.stopPrank();
        settleFunding(address(0));
    }

    function _run(bool pokesFail) internal {
        uint256 t0 = vm.getBlockTimestamp();
        uint256 mark = getMarkPrice();
        uint256 shortPay0 = vamm.cumulativeShortPayPerUnitX18();
        uint256 longPay0 = vamm.cumulativeLongPayPerUnitX18();
        uint256 live0 = vamm.liveFundingSeconds();
        uint256 indexSeconds0 = vamm.liveIndexSeconds();

        if (pokesFail) vm.mockCallRevert(address(vamm), abi.encodeWithSignature("onIndexPublish()"), "down");
        vm.warp(t0 + 30 minutes); // the quote round goes stale from here
        underlying.updatePrice(ASSET, mark * 110 / 100, block.timestamp);
        vm.clearMockedCalls();
        vm.warp(t0 + 60 minutes);
        settleFunding(address(0));

        assertEq(vamm.cumulativeShortPayPerUnitX18(), shortPay0, "shorts charged for the quote outage");
        assertEq(vamm.cumulativeLongPayPerUnitX18(), longPay0);
        assertEq(vamm.liveFundingSeconds() - live0, 30 minutes, "live seconds");
        assertEq(vamm.liveIndexSeconds() - indexSeconds0, 30 minutes * mark, "index seconds");
        assertApproxEqRel(vamm.liveIndexSeconds() - indexSeconds0, 3.6e24, 1e15);
    }

    function test_QuoteOutageStretchUsesItsOwnIndex() public {
        _run(false);
    }

    function test_QuoteOutageStretchUsesItsOwnIndexWhenThePokeFailed() public {
        _run(true);
    }
}

/// @notice MarketRegistry lists a market only on an index oracle funding can price exactly: one that
///         lists its history and names a publisher that notifies this registry. Any staleness bound
///         works, and the number of markets per publisher asset is bounded.
contract AuditFixesPart2Round32_45RegistryTest is BaseTest {
    bytes32 internal constant ASSET = keccak256("ETH_INDEX");

    MultiAssetOracle internal underlying;

    function setUp() public override {
        super.setUp();
        underlying = new MultiAssetOracle();
        underlying.setMarketRegistry(address(marketRegistry));
        underlying.registerAsset(ASSET, INITIAL_ETH_PRICE);
    }

    function _newMarket(bytes32 marketId, address index) internal returns (vAMM v) {
        v = _newVamm(index);
        vm.prank(admin);
        marketRegistry.addMarket(_config(marketId, address(v), index));
    }

    function _config(bytes32 marketId, address v, address index)
        internal
        view
        returns (IMarketRegistry.AddMarketConfig memory)
    {
        return IMarketRegistry.AddMarketConfig({
            marketId: marketId,
            vamm: v,
            oracle: index,
            baseAsset: address(weth),
            quoteToken: address(usdc),
            baseUnit: 1e18,
            feeBps: TRADE_FEE_BPS,
            feeRouter: address(feeRouter),
            insuranceFund: address(insuranceFund)
        });
    }

    function _newVamm(address index) internal returns (vAMM v) {
        vm.startPrank(admin);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                index,
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        v = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        v.setRegistry(address(marketRegistry));
        vm.stopPrank();
    }

    function test_IndexWithoutHistoryOrPublisherRefused() public {
        PlainIndexOracle plain = new PlainIndexOracle();
        vm.prank(admin);
        vm.expectRevert(bytes("Index oracle unsupported"));
        marketRegistry.setOracle(ETH_PERP, address(plain));
    }

    function test_PublisherThatDoesNotNotifyThisRegistryRefused() public {
        MultiAssetOracle other = new MultiAssetOracle();
        other.registerAsset(ASSET, INITIAL_ETH_PRICE);
        MultiAssetOracleAdapter a = new MultiAssetOracleAdapter(address(other), ASSET, 1 hours);
        vm.prank(admin);
        vm.expectRevert(bytes("Oracle registry mismatch"));
        marketRegistry.setOracle(ETH_PERP, address(a));
    }

    /// @dev Any staleness bound is supported (no per-bound tracking), up to MAX_INDEX_LISTENERS
    ///      markets per publisher asset
    function test_AnyStalenessBoundUpToTheListenerCap() public {
        uint256 cap = marketRegistry.MAX_INDEX_LISTENERS();
        for (uint256 i = 0; i < cap; i++) {
            MultiAssetOracleAdapter a = new MultiAssetOracleAdapter(address(underlying), ASSET, (i + 1) * 1 hours);
            _newMarket(keccak256(abi.encode("M", i)), address(a));
        }
        assertEq(marketRegistry.indexListeners(address(underlying), ASSET).length, cap);
        MultiAssetOracleAdapter extra = new MultiAssetOracleAdapter(address(underlying), ASSET, 99 hours);
        vAMM v = _newVamm(address(extra));
        IMarketRegistry.AddMarketConfig memory cfg = _config(keccak256("EXTRA"), address(v), address(extra));
        vm.prank(admin);
        vm.expectRevert(bytes("Too many markets on index"));
        marketRegistry.addMarket(cfg);

        // one publish pokes them all
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        underlying.updatePrice(ASSET, INITIAL_ETH_PRICE, block.timestamp);
        address[] memory list = marketRegistry.indexListeners(address(underlying), ASSET);
        for (uint256 i = 0; i < list.length; i++) {
            assertEq(vAMM(list[i]).lastFundingTimestamp(), vm.getBlockTimestamp());
        }
    }

    /// @dev setOracle moves the vAMM between publishers, and the publisher refuses to remove an asset
    ///      a market reads
    function test_SetOracleMovesTheListener() public {
        MultiAssetOracleAdapter a = new MultiAssetOracleAdapter(address(underlying), ASSET, 1 hours);
        assertTrue(marketRegistry.isOracleAssetRead(address(oracle), bytes32(0)));
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(a));
        assertFalse(marketRegistry.isOracleAssetRead(address(oracle), bytes32(0)));
        assertEq(marketRegistry.indexListeners(address(oracle), bytes32(0)).length, 0);
        assertEq(marketRegistry.indexListeners(address(underlying), ASSET)[0], address(vamm));
        assertTrue(marketRegistry.isOracleAssetRead(address(underlying), ASSET));
        assertTrue(marketRegistry.isOracleAssetRead(address(underlying), bytes32(0)));
        vm.expectRevert(MultiAssetOracle.AssetInUse.selector);
        underlying.removeAsset(ASSET);
        vm.expectRevert(MultiAssetOracle.MarketRegistryInUse.selector);
        underlying.setMarketRegistry(address(0xBEEF));

        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(oracle));
        assertFalse(marketRegistry.isOracleAssetRead(address(underlying), ASSET));
        underlying.removeAsset(ASSET);
    }
}

/// @notice Settlement and liquidation gas, with a real quote Oracle and an index backed by the
///         publisher's price history, is the same after 1 and after 100 index publishes since the last
///         keeper settlement.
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
        adapter = new MultiAssetOracleAdapter(address(underlying), ASSET, MAX_AGE);

        vm.startPrank(admin);
        Oracle quoteOracle = new Oracle();
        quoteOracle.setPriceFeed("USDC", address(feed));
        quoteOracle.setPriceStalePeriodForToken("USDC", 30 days);
        vault.setOracle(address(quoteOracle));
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        vm.stopPrank();

        fundAndDeposit(alice, 5000 * USDC_UNIT);
        openLongPosition(alice, ethQty(2), 0);
        fundAndDeposit(bob, 50000 * USDC_UNIT);
        openShortPosition(bob, ethQty(20), 0);
        // accruals in both directions first, so the measured ones update storage that is already set
        underlying.updatePrice(ASSET, 1800 * PRICE_PRECISION, block.timestamp);
        vm.warp(vm.getBlockTimestamp() + 1 minutes);
        settleFunding(address(0));
        underlying.updatePrice(ASSET, INITIAL_ETH_PRICE, block.timestamp);
        vm.warp(vm.getBlockTimestamp() + 1 minutes);
        settleFunding(address(0));
    }

    /// @dev Every touched account and slot cold again, as at the start of a transaction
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

    /// @dev `updates` index publishes 20 seconds apart, the last one moving the index so alice can be
    ///      liquidated, then the gas of a settlement and (from the same state) of a liquidation
    function _gasAfter(uint256 updates) internal returns (uint256 settleGas, uint256 liquidationGas) {
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i = 1; i < updates; i++) {
            vm.warp(t + i * 20);
            underlying.updatePrice(ASSET, 1800 * PRICE_PRECISION, block.timestamp);
        }
        vm.warp(t + updates * 20);
        underlying.updatePrice(ASSET, 1200 * PRICE_PRECISION, block.timestamp);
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
        (uint256 settle1, uint256 liq1) = _gasAfter(1);
        vm.revertToState(snap);
        (uint256 settle100, uint256 liq100) = _gasAfter(100);

        emit log_named_uint("settleFunding gas, 1 publish", settle1);
        emit log_named_uint("settleFunding gas, 100 publishes", settle100);
        emit log_named_uint("liquidation gas, 1 publish", liq1);
        emit log_named_uint("liquidation gas, 100 publishes", liq100);

        // Both read one update; the storage writes differ only with which indices the stretch moves
        assertLe(settle100, settle1 + 500, "settlement gas grows with publishes");
        assertLe(liq100, liq1 + 500, "liquidation gas grows with publishes");
    }
}

/// @notice test_LiquidationGas (LiquidationTest) on a history-backed index, measured the same way,
///         after 1 and after 100 index publishes since the position was opened.
contract AuditFixesPart2Round32_45LiquidationGasTest is BaseTest {
    bytes32 internal constant ASSET = keccak256("ETH_INDEX");

    MultiAssetOracle internal underlying;

    function setUp() public override {
        super.setUp();
        underlying = new MultiAssetOracle();
        underlying.setMarketRegistry(address(marketRegistry));
        underlying.registerAsset(ASSET, INITIAL_ETH_PRICE);
        MultiAssetOracleAdapter adapter = new MultiAssetOracleAdapter(address(underlying), ASSET, 1 hours);
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));
    }

    function _liquidationGas(uint256 updates) internal returns (uint256 gasUsed) {
        uint128 size = ethQty(2);
        fundAndDeposit(alice, 5000 * USDC_UNIT);
        openLongPosition(alice, size, 0);
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i = 1; i < updates; i++) {
            vm.warp(t + i * 20);
            underlying.updatePrice(ASSET, INITIAL_ETH_PRICE, block.timestamp);
        }
        vm.warp(t + updates * 20);
        underlying.updatePrice(ASSET, 1200 * PRICE_PRECISION, block.timestamp);
        fundAndDeposit(bob, 50000 * USDC_UNIT);
        openShortPosition(bob, ethQty(20), 0);
        vm.warp(t + updates * 20 + 10);

        uint256 gasBefore = gasleft();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, size, 0);
        gasUsed = gasBefore - gasleft();
    }

    function test_LiquidationGasAfterManyPublishes() public {
        uint256 snap = vm.snapshotState();
        uint256 gas1 = _liquidationGas(1);
        vm.revertToState(snap);
        uint256 gas100 = _liquidationGas(100);
        emit log_named_uint("liquidation gas, 1 publish", gas1);
        emit log_named_uint("liquidation gas, 100 publishes", gas100);
        assertApproxEqAbs(gas100, gas1, 500, "liquidation gas grows with publishes");
    }
}

/// @notice What a publish costs with several markets on the asset: one bounded poke per market.
contract AuditFixesPart2Round32_45PublisherGasTest is BaseTest {
    bytes32 internal constant ASSET = keccak256("ETH_INDEX");

    MultiAssetOracle internal underlying;

    function setUp() public override {
        super.setUp();
        underlying = new MultiAssetOracle();
        underlying.setMarketRegistry(address(marketRegistry));
        underlying.registerAsset(ASSET, INITIAL_ETH_PRICE);
        Round15RoundFeed feed = new Round15RoundFeed();
        feed.push(1e8);
        vm.startPrank(admin);
        Oracle quoteOracle = new Oracle();
        quoteOracle.setPriceFeed("USDC", address(feed));
        quoteOracle.setPriceStalePeriodForToken("USDC", 30 days);
        vault.setOracle(address(quoteOracle));
        vm.stopPrank();
        fundAndDeposit(alice, 1_000_000 * USDC_UNIT);
        fundAndDeposit(bob, 1_000_000 * USDC_UNIT);
    }

    /// @dev A market on the asset with open interest on both sides
    function _addMarket(uint256 i) internal {
        bytes32 marketId = keccak256(abi.encode("PUB", i));
        MultiAssetOracleAdapter a = new MultiAssetOracleAdapter(address(underlying), ASSET, 1 hours);
        vm.startPrank(admin);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(a),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        vAMM v = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        v.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: marketId,
                vamm: address(v),
                oracle: address(a),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(
            marketId, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
        vm.prank(alice);
        clearingHouse.openPosition(marketId, true, 2 ether, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(marketId, false, 1 ether, 0, block.timestamp);
    }

    function _publishGas() internal returns (uint256 used) {
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        address[] memory list = marketRegistry.indexListeners(address(underlying), ASSET);
        vm.cool(address(underlying));
        vm.cool(address(marketRegistry));
        vm.cool(vault.oracle());
        for (uint256 i = 0; i < list.length; i++) {
            vm.cool(list[i]);
            vm.cool(vAMM(list[i]).oracle());
        }
        uint256 g = gasleft();
        underlying.updatePrice(ASSET, INITIAL_ETH_PRICE * 99 / 100, block.timestamp);
        used = g - gasleft();
    }

    function test_PublishCostPerMarket() public {
        uint256 g0 = _publishGas();
        _addMarket(0);
        uint256 g1 = _publishGas();
        _addMarket(1);
        _addMarket(2);
        _addMarket(3);
        uint256 g4 = _publishGas();
        for (uint256 i = 4; i < marketRegistry.MAX_INDEX_LISTENERS(); i++) {
            _addMarket(i);
        }
        uint256 g8 = _publishGas();
        emit log_named_uint("publish gas, no market", g0);
        emit log_named_uint("publish gas, 1 market", g1);
        emit log_named_uint("publish gas, 4 markets", g4);
        emit log_named_uint("publish gas, 8 markets", g8);
        uint256 perMarket = (g8 - g1) / 7;
        emit log_named_uint("publish gas per extra market", perMarket);
        assertLt(perMarket, 150_000, "per-market poke cost");
        assertLt(g8, 8 * marketRegistry.INDEX_POKE_GAS(), "publish gas bounded by the pokes");
    }
}

/// @notice A CuOracle reveal pokes the markets; a commit does not, and a reveal stale on arrival
///         never counts as readable.
contract AuditFixesPart2Round32_45CuPushTest is Round15FundingClockBase {
    bytes32 internal constant ASSET = keccak256("GPU_HOURLY");
    uint256 internal constant MAX_AGE = 30 minutes;

    CuOracle internal cuOracle;
    CuOracleAdapter internal adapter;
    uint256 internal nonceCounter;

    function setUp() public override {
        super.setUp();
        _openPositions();
        vm.startPrank(admin);
        cuOracle = new CuOracle(admin, 1);
        cuOracle.registerAsset(ASSET);
        cuOracle.setMarketRegistry(address(marketRegistry));
        vm.stopPrank();
        adapter = new CuOracleAdapter(address(cuOracle), ASSET, MAX_AGE);
        uint256 c = vm.getBlockTimestamp() + 1 hours;
        _commit(c);
        _reveal(c + 1);
        vm.startPrank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        clearingHouse.setHoldingFeeRate(ETH_PERP, FEE_RATE_BPS);
        vm.stopPrank();
    }

    function _commit(uint256 at) internal {
        vm.warp(at);
        vm.prank(admin);
        cuOracle.commitPrice(ASSET, keccak256(abi.encodePacked(INDEX, bytes32(nonceCounter + 1))), block.timestamp);
    }

    function _reveal(uint256 at) internal {
        vm.warp(at);
        nonceCounter++;
        vm.prank(admin);
        cuOracle.updatePrices(ASSET, INDEX, bytes32(nonceCounter));
    }

    function test_RevealPokesAndCommitDoesNot() public {
        uint256 c = vm.getBlockTimestamp();
        settleFunding(address(0));
        _snap();
        _commit(c + 5 minutes);
        assertEq(vamm.lastFundingTimestamp(), c, "commit poked");
        _reveal(c + 6 minutes);
        assertEq(vamm.lastFundingTimestamp(), c + 6 minutes, "reveal did not poke");
        // the holding fee follows at the ClearingHouse's next settlement, here in the same second
        settleFunding(address(0));
        _assertAccrued(6 minutes);
    }

    function test_LateRevealIsNeverReadable() public {
        uint256 c = vm.getBlockTimestamp();
        settleFunding(address(0));
        _snap();
        // committed 5 minutes on, revealed 40 minutes after that: stale on arrival; the earlier price
        // goes stale 30 minutes after its commit
        _commit(c + 5 minutes);
        _reveal(c + 45 minutes);
        _commit(c + 50 minutes);
        _reveal(c + 55 minutes);
        vm.warp(c + 60 minutes);
        // readable from the last settlement to the first price's staleness, and after the last reveal
        uint256 expected = (MAX_AGE - 1) + 5 minutes;
        _assertPending(expected);
        settleFunding(address(0));
        _assertAccrued(expected);
    }
}
