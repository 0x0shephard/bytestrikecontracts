// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MultiAssetOracle} from "../src/Oracle/MultiAssetOracle.sol";
import {MultiAssetOracleAdapter} from "../src/Oracle/MultiAssetOracleAdapter.sol";
import {UpdatableETHOracle} from "../src/Oracle/UpdatableETHOracle.sol";

/// @notice Finding 83: funding prices every stretch since the last accrual at the index that was
///         current in it (through the time-weighted average of the index over the interval's readable
///         seconds, read from the oracle's running totals), so an index update, including the price
///         that ends an outage, takes effect from the moment it was published instead of from the
///         next poke.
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
        clearingHouse.openPosition(ETH_PERP, true, 10 ether, 0);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 10 ether, 0);
    }

    /// @dev Shorts-pay funding for `secs` seconds at a premium of index - mark
    function _shortsPay(uint256 mark, uint256 index, uint256 secs) internal pure returns (uint256) {
        return (index - mark) * FUNDING_K * secs / (1 days * 1e18);
    }

    /// @dev Inverted first PoC: the window containing an index update accrues from the update on
    function test_OrdinaryIndexUpdateTakesEffectWhenPublished() public {
        oracle.enableHistory();
        vm.warp(vm.getBlockTimestamp() + 1); // the next accrual stores the first totals reading
        _balanced();
        uint256 mark = getMarkPrice();
        setOraclePrice(mark);
        _poke();
        uint256 t0 = vm.getBlockTimestamp();
        uint256 shortPay0 = vamm.cumulativeShortPayPerUnitX18();

        vm.warp(t0 + 5 minutes);
        uint256 newIndex = (mark * 110) / 100;
        setOraclePrice(newIndex);

        vm.warp(t0 + 25 minutes);
        uint256 pending = vamm.currentCumulativeShortPayPerUnitX18();
        _poke();
        uint256 shortPay1 = vamm.cumulativeShortPayPerUnitX18();
        // 5 minutes at the mark (no premium) and 20 at the new index, through their time-weighted average
        uint256 average = (mark * 5 minutes + newIndex * 20 minutes) / 25 minutes;
        assertEq(shortPay1 - shortPay0, _shortsPay(mark, average, 25 minutes), "20 minutes at the new index");
        assertApproxEqAbs(shortPay1 - shortPay0, _shortsPay(mark, newIndex, 20 minutes), 1e3, "same as 20 minutes");
        assertEq(pending, shortPay1, "views match the poke");

        // the next equal window charges the full 25 minutes at the same index
        vm.warp(t0 + 50 minutes);
        _poke();
        assertEq(vamm.cumulativeShortPayPerUnitX18() - shortPay1, _shortsPay(mark, newIndex, 25 minutes));
    }

    /// @dev Several updates in one interval are each priced over their own stretch
    function test_EachUpdateIsPricedOverItsOwnStretch() public {
        oracle.enableHistory();
        vm.warp(vm.getBlockTimestamp() + 1); // the next accrual stores the first totals reading
        _balanced();
        uint256 mark = getMarkPrice();
        setOraclePrice(mark);
        _poke();
        uint256 t0 = vm.getBlockTimestamp();
        uint256 shortPay0 = vamm.cumulativeShortPayPerUnitX18();

        vm.warp(t0 + 10 minutes);
        setOraclePrice(mark * 102 / 100);
        vm.warp(t0 + 20 minutes);
        setOraclePrice(mark * 105 / 100);
        vm.warp(t0 + 30 minutes);
        _poke();
        uint256 average = (mark * 10 minutes + (mark * 102 / 100) * 10 minutes + (mark * 105 / 100) * 10 minutes) / 30 minutes;
        assertEq(vamm.cumulativeShortPayPerUnitX18() - shortPay0, _shortsPay(mark, average, 30 minutes));
        uint256 perStretch = _shortsPay(mark, mark * 105 / 100, 10 minutes) + _shortsPay(mark, mark * 102 / 100, 10 minutes);
        assertApproxEqAbs(vamm.cumulativeShortPayPerUnitX18() - shortPay0, perStretch, 1e3);
    }

    /// @dev Inverted second PoC: for an oracle without a list, the seconds after an outage its latest
    ///      price ended are priced at that price
    function test_PostOutageSecondsUseTheRestoredIndex() public {
        _balanced();
        uint256 mark = getMarkPrice();
        setOraclePrice(mark);
        _poke();
        uint256 t0 = vm.getBlockTimestamp();
        uint256 since = t0 + 30 minutes;
        uint256 until = t0 + 7 hours;

        vm.mockCallRevert(address(oracle), abi.encodeWithSignature("getPrice()"), "stale");
        vm.mockCall(address(oracle), abi.encodeWithSignature("lastPriceOutage()"), abi.encode(since, type(uint256).max));
        vm.warp(t0 + 6 hours);
        _poke();

        vm.warp(until);
        uint256 restored = (mark * 110) / 100;
        vm.clearMockedCalls();
        vm.mockCall(address(oracle), abi.encodeWithSignature("getPrice()"), abi.encode(restored));
        vm.mockCall(address(oracle), abi.encodeWithSignature("lastPriceOutage()"), abi.encode(since, until));

        uint256 shortPayBefore = vamm.cumulativeShortPayPerUnitX18();
        vm.warp(until + 25 minutes);
        _poke();
        assertEq(
            vamm.cumulativeShortPayPerUnitX18() - shortPayBefore,
            _shortsPay(mark, restored, 25 minutes),
            "post-recovery window charged at the restored index"
        );
        vm.clearMockedCalls();
    }

    /// @dev UpdatableETHOracle keeps running totals of its price over time
    function test_UpdatableETHOracleKeepsTotals() public {
        UpdatableETHOracle eth = new UpdatableETHOracle(5e18);
        uint256 t0 = vm.getBlockTimestamp();
        (uint256 gen, uint256 since,,, uint256 live0, uint256 ps0) = eth.indexCumulative(t0);
        assertEq(gen, 1);
        assertEq(since, t0);
        vm.warp(t0 + 100);
        eth.updatePrice(6e18);
        eth.updatePrice(7e18); // same second: replaces the previous price, adds nothing
        (,,,, uint256 live1, uint256 ps1) = eth.indexCumulative(t0 + 150);
        assertEq(live1 - live0, 150);
        assertEq(ps1 - ps0, 100 * 5e18 + 50 * 7e18);
    }

    /// @dev The adapters and UpdatableETHOracle forward their price lists
    function test_OraclesListTheirPrices() public {
        MultiAssetOracle multi = new MultiAssetOracle();
        bytes32 id = keccak256("A");
        multi.registerAsset(id, 1e18);
        vm.warp(vm.getBlockTimestamp() + 1);
        multi.updatePrice(id, 2e18);
        multi.updatePrice(id, 3e18); // same second: replaces the previous entry
        MultiAssetOracleAdapter adapter = new MultiAssetOracleAdapter(address(multi), id, 0);
        assertEq(adapter.priceUpdateCount(), 2);
        (uint256 at, uint256 price, uint256 readableUntil) = adapter.priceUpdateAt(1);
        assertEq(at, vm.getBlockTimestamp());
        assertEq(price, 3e18);
        assertEq(readableUntil, type(uint256).max);

        UpdatableETHOracle eth = new UpdatableETHOracle(5e18);
        vm.warp(vm.getBlockTimestamp() + 1);
        eth.updatePrice(6e18);
        assertEq(eth.priceUpdateCount(), 2);
        (, price,) = eth.priceUpdateAt(1);
        assertEq(price, 6e18);
    }
}
