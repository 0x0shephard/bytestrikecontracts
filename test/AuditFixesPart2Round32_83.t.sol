// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MultiAssetOracle} from "../src/Oracle/MultiAssetOracle.sol";
import {MultiAssetOracleAdapter} from "../src/Oracle/MultiAssetOracleAdapter.sol";
import {UpdatableETHOracle} from "../src/Oracle/UpdatableETHOracle.sol";

/// @notice Finding 83: funding prices every stretch since the last accrual at the index that was
///         current in it, so an index update, including the price that ends an outage, takes effect
///         from the moment it was published instead of from the next poke. The publisher pokes the
///         markets before every publish, so each accrual normally holds a single index. Each stretch
///         has its own hourly clamp, and a stretch continuing the previous one's funding run books
///         the run's total less what was booked, so no split of the accruals changes any total.
contract AuditFixesPart2Round32_83Test is BaseTest {
    address internal carol;

    function _poke() internal {
        vm.prank(address(clearingHouse));
        vamm.pokeFunding();
    }

    function _balanced() internal {
        carol = makeAddr("carol");
        fundAndDeposit(alice, 100_000 * USDC_UNIT);
        fundAndDeposit(carol, 100_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10 ether, 0, block.timestamp);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 10 ether, 0, block.timestamp);
    }

    /// @dev Shorts-pay funding for `secs` seconds at a premium of index - mark
    function _shortsPay(uint256 mark, uint256 index, uint256 secs) internal pure returns (uint256) {
        return (index - mark) * FUNDING_K * secs / (1 days * 1e18);
    }

    /// @dev Inverted first PoC: the window containing an index update accrues from the update on
    function test_OrdinaryIndexUpdateTakesEffectWhenPublished() public {
        _balanced();
        uint256 mark = getMarkPrice();
        setOraclePrice(mark);
        _poke();
        uint256 t0 = vm.getBlockTimestamp();
        uint256 shortPay0 = vamm.cumulativeShortPayPerUnitX18();

        vm.warp(t0 + 5 minutes);
        uint256 newIndex = (mark * 110) / 100;
        setOraclePrice(newIndex);
        // the publish accrued the 5 minutes at the mark (no premium) first
        assertEq(vamm.lastFundingTimestamp(), t0 + 5 minutes, "publish did not poke");
        assertEq(vamm.cumulativeShortPayPerUnitX18(), shortPay0);

        vm.warp(t0 + 25 minutes);
        uint256 pending = vamm.currentCumulativeShortPayPerUnitX18();
        _poke();
        uint256 shortPay1 = vamm.cumulativeShortPayPerUnitX18();
        assertEq(shortPay1 - shortPay0, _shortsPay(mark, newIndex, 20 minutes), "20 minutes at the new index");
        assertEq(pending, shortPay1, "views match the poke");

        // the next window continues the same funding run: the run books its whole 45 minutes
        vm.warp(t0 + 50 minutes);
        _poke();
        assertEq(vamm.cumulativeShortPayPerUnitX18() - shortPay0, _shortsPay(mark, newIndex, 45 minutes));
    }

    /// @dev Several updates in one interval are each priced over their own stretch, also when the
    ///      publishes' pokes failed and the accrual walks the updates
    function test_EachUpdateIsPricedOverItsOwnStretch() public {
        _balanced();
        uint256 mark = getMarkPrice();
        setOraclePrice(mark);
        _poke();
        uint256 t0 = vm.getBlockTimestamp();
        uint256 shortPay0 = vamm.cumulativeShortPayPerUnitX18();
        uint256 snap = vm.snapshotState();

        for (uint256 failed = 0; failed < 2; failed++) {
            if (failed == 1) {
                vm.revertToState(snap);
                vm.mockCallRevert(address(vamm), abi.encodeWithSignature("onIndexPublish()"), "down");
            }
            vm.warp(t0 + 10 minutes);
            setOraclePrice(mark * 102 / 100);
            vm.warp(t0 + 20 minutes);
            setOraclePrice(mark * 105 / 100);
            vm.clearMockedCalls();
            vm.warp(t0 + 30 minutes);
            _poke();
            uint256 perStretch =
                _shortsPay(mark, mark * 105 / 100, 10 minutes) + _shortsPay(mark, mark * 102 / 100, 10 minutes);
            assertEq(vamm.cumulativeShortPayPerUnitX18() - shortPay0, perStretch, "stretch not priced at its index");
        }
    }

    /// @dev Inverted second PoC: the seconds after an outage a new price ended are priced at that price
    function test_PostOutageSecondsUseTheRestoredIndex() public {
        _balanced();
        uint256 mark = getMarkPrice();
        bytes32 asset = keccak256("ETH_INDEX");
        MultiAssetOracle underlying = new MultiAssetOracle();
        underlying.setMarketRegistry(address(marketRegistry));
        underlying.registerAsset(asset, mark);
        MultiAssetOracleAdapter adapter = new MultiAssetOracleAdapter(address(underlying), asset, 30 minutes);
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        uint256 t0 = vm.getBlockTimestamp();

        // stale from t0 + 30 minutes; a keeper poke in the outage
        vm.warp(t0 + 6 hours);
        _poke();

        // restored at t0 + 7 hours, 10% above the mark
        vm.warp(t0 + 7 hours);
        uint256 restored = (mark * 110) / 100;
        underlying.updatePrice(asset, restored, block.timestamp);

        uint256 shortPayBefore = vamm.cumulativeShortPayPerUnitX18();
        vm.warp(t0 + 7 hours + 25 minutes);
        _poke();
        assertEq(
            vamm.cumulativeShortPayPerUnitX18() - shortPayBefore,
            _shortsPay(mark, restored, 25 minutes),
            "post-recovery window charged at the restored index"
        );
    }

    /// @dev UpdatableETHOracle notifies its market before every update, so funding accrues at the
    ///      price being replaced up to the update
    function test_UpdatableETHOracleNotifiesBeforeUpdate() public {
        _balanced();
        uint256 mark = getMarkPrice();
        UpdatableETHOracle eth = new UpdatableETHOracle(mark);
        eth.setMarketRegistry(address(marketRegistry));
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(eth));
        uint256 t0 = vm.getBlockTimestamp();
        uint256 shortPay0 = vamm.cumulativeShortPayPerUnitX18();

        vm.warp(t0 + 10 minutes);
        eth.updatePrice(mark * 110 / 100, block.timestamp);
        assertEq(vamm.lastFundingTimestamp(), t0 + 10 minutes, "update did not poke");
        assertEq(vamm.cumulativeShortPayPerUnitX18(), shortPay0, "the replaced price charged nothing");
        eth.updatePrice(mark * 120 / 100, block.timestamp); // same second: replaces the previous price
        vm.warp(t0 + 20 minutes);
        _poke();
        assertEq(vamm.cumulativeShortPayPerUnitX18() - shortPay0, _shortsPay(mark, mark * 120 / 100, 10 minutes));
    }

    /// @dev The adapters and UpdatableETHOracle forward their price lists
    function test_OraclesListTheirPrices() public {
        MultiAssetOracle multi = new MultiAssetOracle();
        bytes32 id = keccak256("A");
        multi.registerAsset(id, 1e18);
        vm.warp(vm.getBlockTimestamp() + 1);
        multi.updatePrice(id, 2e18, block.timestamp);
        multi.updatePrice(id, 3e18, block.timestamp); // same second: replaces the previous entry
        MultiAssetOracleAdapter adapter = new MultiAssetOracleAdapter(address(multi), id, 0);
        assertEq(adapter.priceUpdateCount(), 2);
        (uint256 at, uint256 price, uint256 readableUntil) = adapter.priceUpdateAt(1);
        assertEq(at, vm.getBlockTimestamp());
        assertEq(price, 3e18);
        assertEq(readableUntil, type(uint256).max);

        UpdatableETHOracle eth = new UpdatableETHOracle(5e18);
        vm.warp(vm.getBlockTimestamp() + 1);
        eth.updatePrice(6e18, block.timestamp);
        assertEq(eth.priceUpdateCount(), 2);
        (, price,) = eth.priceUpdateAt(1);
        assertEq(price, 6e18);
    }

    /// @dev Every funding index and live counter, to compare whole states
    function _state() internal view returns (uint256[8] memory s) {
        s[0] = vamm.cumulativeLongPayPerUnitX18();
        s[1] = vamm.cumulativeLongReceivePerUnitX18();
        s[2] = vamm.cumulativeShortPayPerUnitX18();
        s[3] = vamm.cumulativeShortReceivePerUnitX18();
        s[4] = vamm.cumulativeLongSurplusPerUnitX18();
        s[5] = vamm.cumulativeShortSurplusPerUnitX18();
        s[6] = vamm.liveFundingSeconds();
        s[7] = vamm.liveIndexSeconds();
    }

    /// @dev The same through the views, as the next accrual would leave them
    function _pendingState() internal view returns (uint256[8] memory s) {
        s[0] = vamm.currentCumulativeLongPayPerUnitX18();
        s[1] = vamm.currentCumulativeLongReceivePerUnitX18();
        s[2] = vamm.currentCumulativeShortPayPerUnitX18();
        s[3] = vamm.currentCumulativeShortReceivePerUnitX18();
        s[4] = vamm.currentCumulativeLongSurplusPerUnitX18();
        s[5] = vamm.currentCumulativeShortSurplusPerUnitX18();
        s[6] = vamm.currentLiveFundingSeconds();
        s[7] = vamm.currentLiveIndexSeconds();
    }

    function _assertSameState(uint256[8] memory a, uint256[8] memory b, string memory what) internal pure {
        for (uint256 i = 0; i < 8; i++) {
            assertEq(a[i], b[i], string.concat(what, ": entry ", vm.toString(i)));
        }
    }

    /// @dev Publishes `price` at `at`, its pokes failing when `failPokes`
    function _publishAt(uint256 at, uint256 price, bool failPokes) internal {
        vm.warp(at);
        if (failPokes) vm.mockCallRevert(address(vamm), abi.encodeWithSignature("onIndexPublish()"), "down");
        setOraclePrice(price);
        vm.clearMockedCalls();
    }

    /// @dev Inverted second review repro: frMax 100 bps per hour, k = 1, an index at the mark for 30
    ///      minutes and then at twice the mark for 30 minutes books the clamp of the second half, 20e18
    ///      a unit, whether the market accrues once or also at the publish
    function test_ClampedFundingDoesNotDependOnPokeTiming() public {
        _balanced();
        uint256 mark = getMarkPrice();
        setOraclePrice(mark);
        _poke();
        uint256 t0 = vm.getBlockTimestamp();
        uint256[8] memory before = _state();
        uint256 snap = vm.snapshotState();

        // one accrual: the publish's poke fails and the accrual walks the update
        _publishAt(t0 + 30 minutes, 2 * mark, true);
        assertEq(vamm.lastFundingTimestamp(), t0, "poke failed");
        vm.warp(t0 + 60 minutes);
        _poke();
        uint256[8] memory once = _state();

        // the publish pokes at 30 minutes, and keepers poke every 7 minutes after it
        vm.revertToState(snap);
        _publishAt(t0 + 30 minutes, 2 * mark, false);
        for (uint256 t = t0 + 37 minutes; t < t0 + 60 minutes; t += 7 minutes) {
            vm.warp(t);
            _poke();
        }
        vm.warp(t0 + 60 minutes);
        _poke();
        _assertSameState(_state(), once, "split accruals");

        // the second half is clamped at frMax of its own index: 2 * mark * 1% * 30 / 60
        uint256 clamp = (2 * mark) * FUNDING_MAX_BPS_PER_HOUR * 30 minutes / (1 hours * 10_000);
        assertEq(once[2] - before[2], clamp, "shorts pay the clamp of the second half");
        assertApproxEqAbs(clamp, 20e18, 1e18, "about 20e18 a unit at a mark near 2000");
        assertEq(once[0], before[0], "longs pay nothing");
        assertEq(once[7] - before[7], 30 minutes * mark + 30 minutes * 2 * mark, "index seconds");
    }

    /// @dev An index that crosses the mark inside one accrual books both directions, each at its own
    ///      premium, as separate accruals would
    function test_IndexCrossingTheMarkBooksBothDirections() public {
        _balanced();
        uint256 mark = getMarkPrice();
        setOraclePrice(mark);
        _poke();
        uint256 t0 = vm.getBlockTimestamp();
        uint256[8] memory before = _state();
        uint256 snap = vm.snapshotState();

        _publishAt(t0, mark * 98 / 100, true);
        _publishAt(t0 + 20 minutes, mark * 103 / 100, true);
        vm.warp(t0 + 40 minutes);
        uint256[8] memory pending = _pendingState();
        _poke();
        uint256[8] memory once = _state();
        _assertSameState(pending, once, "views");

        assertEq(
            once[0] - before[0], (mark - mark * 98 / 100) * FUNDING_K * 20 minutes / (1 days * 1e18), "longs pay below"
        );
        assertEq(
            once[2] - before[2], (mark * 103 / 100 - mark) * FUNDING_K * 20 minutes / (1 days * 1e18), "shorts pay above"
        );

        vm.revertToState(snap);
        _publishAt(t0, mark * 98 / 100, false);
        _publishAt(t0 + 20 minutes, mark * 103 / 100, false);
        vm.warp(t0 + 40 minutes);
        _poke();
        _assertSameState(_state(), once, "pushed");
    }

    /// @dev Splitting the accruals at any times (a keeper poke, a settlement) never changes the
    ///      funding indices, the live seconds or the index-weighted seconds the holding fee reads.
    ///      The index moves across the mark and into the hourly clamp; the reference accrues once.
    function testFuzz_SplittingAccrualsChangesNothing(uint256 seed, uint8 pokes) public {
        _balanced();
        uint256 mark = getMarkPrice();
        setOraclePrice(mark);
        _poke();
        uint256 t0 = vm.getBlockTimestamp();
        uint256[4] memory publishAt = [t0 + 7 minutes, t0 + 19 minutes, t0 + 33 minutes, t0 + 48 minutes];
        uint256[4] memory publishPrice = [mark * 103 / 100, mark * 96 / 100, mark * 3, mark * 101 / 100];
        uint256 snap = vm.snapshotState();

        // reference: every publish's poke fails; one accrual at the end of the hour
        for (uint256 i = 0; i < 4; i++) {
            _publishAt(publishAt[i], publishPrice[i], true);
        }
        vm.warp(t0 + 60 minutes);
        _poke();
        uint256[8] memory once = _state();

        // the publishes poke, and up to 6 more pokes land at random seconds of the hour
        vm.revertToState(snap);
        uint256 n = bound(pokes, 0, 6);
        uint256[] memory times = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            times[i] = t0 + 1 + uint256(keccak256(abi.encode(seed, i))) % (60 minutes - 1);
        }
        for (uint256 i = 1; i < n; i++) {
            for (uint256 j = i; j > 0 && times[j - 1] > times[j]; j--) {
                (times[j - 1], times[j]) = (times[j], times[j - 1]);
            }
        }
        uint256 p;
        for (uint256 i = 0; i < n; i++) {
            while (p < 4 && publishAt[p] <= times[i]) {
                _publishAt(publishAt[p], publishPrice[p], false);
                p++;
            }
            vm.warp(times[i]);
            _poke();
        }
        while (p < 4) {
            _publishAt(publishAt[p], publishPrice[p], false);
            p++;
        }
        vm.warp(t0 + 60 minutes);
        _assertSameState(_pendingState(), once, "views before the last accrual");
        _poke();
        _assertSameState(_state(), once, "split accruals");
    }
}
