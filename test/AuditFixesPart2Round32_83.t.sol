// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MultiAssetOracle} from "../src/Oracle/MultiAssetOracle.sol";
import {MultiAssetOracleAdapter} from "../src/Oracle/MultiAssetOracleAdapter.sol";
import {UpdatableETHOracle} from "../src/Oracle/UpdatableETHOracle.sol";

/// @notice Finding 83: funding prices every stretch since the last accrual at the index that was
///         current in it, so an index update, including the price that ends an outage, takes effect
///         from the moment it was published instead of from the next poke. The publisher pokes the
///         markets before every publish, so each accrual normally holds a single index.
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

        // the next equal window charges the full 25 minutes at the same index
        vm.warp(t0 + 50 minutes);
        _poke();
        assertEq(vamm.cumulativeShortPayPerUnitX18() - shortPay1, _shortsPay(mark, newIndex, 25 minutes));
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
        underlying.updatePrice(asset, restored);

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
        eth.updatePrice(mark * 110 / 100);
        assertEq(vamm.lastFundingTimestamp(), t0 + 10 minutes, "update did not poke");
        assertEq(vamm.cumulativeShortPayPerUnitX18(), shortPay0, "the replaced price charged nothing");
        eth.updatePrice(mark * 120 / 100); // same second: replaces the previous price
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
