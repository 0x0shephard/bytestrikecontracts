// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "test/BaseTest.sol";
import {IOracle} from "src/Interfaces/IOracle.sol";
import {Oracle} from "src/Oracle/Oracle.sol";
import {AggregatorV3Interface} from "src/Oracle/Interfaces/AggregatorV3Interface.sol";
import {MultiAssetOracle} from "src/Oracle/MultiAssetOracle.sol";
import {MultiAssetOracleAdapter} from "src/Oracle/MultiAssetOracleAdapter.sol";

contract Rescan45RoundFeed {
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

/// @notice Finding 45: a stale-period change does not reclassify time that already elapsed.
contract AuditFixesPart2Rescan45Test is BaseTest {
    Oracle internal quoteOracle;
    Rescan45RoundFeed internal feed;
    uint256 internal t0;

    function setUp() public override {
        super.setUp();
        vm.warp(100_000);
        fundAndDeposit(alice, 100_000e18);
        fundAndDeposit(bob, 100_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);
        setOraclePrice(1960e18);

        feed = new Rescan45RoundFeed();
        t0 = block.timestamp + 1 hours;
        vm.warp(t0);
        feed.push(1e8);
        vm.startPrank(admin);
        quoteOracle = new Oracle();
        quoteOracle.setPriceFeed("USDC", address(feed));
        quoteOracle.setPriceStalePeriodForToken("USDC", 1200);
        vault.setOracle(address(quoteOracle));
        clearingHouse.setHoldingFeeRate(ETH_PERP, 1000);
        vm.stopPrank();
        settleFunding(address(0));
        assertEq(vamm.lastFundingTimestamp(), t0);
    }

    function test_RaisedPeriodDoesNotChargeTheStaleTime() public {
        vm.prank(admin);
        quoteOracle.setPriceStalePeriodForToken("USDC", 600);
        uint256 liveBefore = vamm.liveFundingSeconds();
        uint256 payBefore = vamm.cumulativeLongPayPerUnitX18();
        (, uint256 feeBefore,) = clearingHouse.holdingFees(ETH_PERP);
        vm.warp(t0 + 600);
        uint256 earnedBeforeOutage = vamm.currentCumulativeLongPayPerUnitX18();
        assertGt(earnedBeforeOutage, payBefore);
        vm.warp(t0 + 601);
        vm.expectRevert();
        quoteOracle.getPrice("USDC");

        // the owner raises the period: the same round is readable again
        vm.warp(t0 + 900);
        vm.prank(admin);
        quoteOracle.setPriceStalePeriodForToken("USDC", 1200);
        assertEq(quoteOracle.getPrice("USDC"), 1e18);
        settleFunding(address(0));

        // the 300 seconds in which the price could not be read are not charged
        assertEq(vamm.liveFundingSeconds() - liveBefore, 600);
        assertEq(vamm.cumulativeLongPayPerUnitX18(), earnedBeforeOutage);
        (, uint256 feeAfter,) = clearingHouse.holdingFees(ETH_PERP);
        // the rate times the index over the time (finding 26)
        assertApproxEqAbs(feeAfter - feeBefore, uint256(1000) * 1e14 * (1960e18 * 600) / (365 days * 1e18), 3);

        // a payer is settled as usual once the price is back
        vm.warp(t0 + 950);
        uint256 balance = getCollateralBalance(alice);
        settleFunding(alice);
        assertLt(getCollateralBalance(alice), balance, "payer not settled after the recovery");

        // and the time after the change accrues again
        vm.warp(t0 + 1000);
        settleFunding(address(0));
        assertEq(vamm.liveFundingSeconds() - liveBefore, 700);
    }

    function test_LoweredPeriodKeepsTheLiveTime() public {
        uint256 liveBefore = vamm.liveFundingSeconds();
        (, uint256 feeBefore,) = clearingHouse.holdingFees(ETH_PERP);
        vm.warp(t0 + 900);
        assertEq(quoteOracle.getPrice("USDC"), 1e18);
        uint256 earnedPay = vamm.currentCumulativeLongPayPerUnitX18();

        // the owner lowers the period: the round is stale from now, not from 300 seconds ago
        vm.prank(admin);
        quoteOracle.setPriceStalePeriodForToken("USDC", 600);
        vm.expectRevert();
        quoteOracle.getPrice("USDC");
        assertEq(quoteOracle.priceUnavailableSince("USDC"), t0 + 900);

        vm.warp(t0 + 1000);
        settleFunding(address(0));
        assertEq(vamm.liveFundingSeconds() - liveBefore, 900);
        assertEq(vamm.cumulativeLongPayPerUnitX18(), earnedPay);
        (, uint256 feeAfter,) = clearingHouse.holdingFees(ETH_PERP);
        assertApproxEqAbs(feeAfter - feeBefore, uint256(1000) * 1e14 * (1960e18 * 900) / (365 days * 1e18), 3);
    }
}

/// @dev A live quote oracle whose read is costly. Its answer is 1e18 when given enough gas.
contract Rescan45CostlyQuoteOracle is IOracle {
    uint256 public work;

    function setWork(uint256 n) external {
        work = n;
    }

    function getPrice() external pure returns (uint256) {
        return 2_000e18;
    }

    function getPrice(string memory) external view returns (uint256) {
        uint256 x = 1;
        for (uint256 i; i < work; ++i) {
            x = uint256(keccak256(abi.encodePacked(x, i)));
        }
        require(x != 0);
        return 1e18;
    }
}

/// @dev A feed with a costly decimals() and a fresh, valid round.
contract Rescan45CostlyDecimalsFeed is AggregatorV3Interface {
    uint256 public work;

    function setWork(uint256 n) external {
        work = n;
    }

    function decimals() external view override returns (uint8) {
        uint256 x = 1;
        for (uint256 i; i < work; ++i) {
            x = uint256(keccak256(abi.encodePacked(x, i)));
        }
        require(x != 0);
        return 8;
    }

    function latestRoundData() external view override returns (uint80, int256, uint256, uint256, uint80) {
        return (1, 1e8, block.timestamp, block.timestamp, 1);
    }

    function getRoundData(uint80 roundId) external view override returns (uint80, int256, uint256, uint256, uint80) {
        require(roundId == 1);
        return (1, 1e8, block.timestamp, block.timestamp, 1);
    }

    function description() external pure override returns (string memory) {
        return "USDC/USD test feed";
    }

    function version() external pure override returns (uint256) {
        return 1;
    }

    function aggregator() external pure override returns (address) {
        return address(0);
    }
}

/// @notice Finding 45: a quote read that runs out of the caller's gas is not taken for an outage.
contract AuditFixesPart2Rescan45GasTest is BaseTest {
    address internal keeper;
    uint256 internal beforePay;
    uint256 internal beforeLive;
    uint256 internal targetTime;

    function setUp() public override {
        super.setUp();
        keeper = makeAddr("keeper");
        fundAndDeposit(alice, 100_000e18);
        fundAndDeposit(bob, 100_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);
        oracle.setPrice(1_960e18);

        uint256 t0 = block.timestamp + 1 hours;
        vm.warp(t0);
        clearingHouse.settleFunding(ETH_PERP, keeper);
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 1_000);
        targetTime = t0 + 30 minutes;
    }

    function _start() internal {
        vm.warp(targetTime);
        beforePay = vamm.cumulativeLongPayPerUnitX18();
        beforeLive = vamm.liveFundingSeconds();
    }

    /// @dev Tries settleFunding at rising gas limits. No successful call may skip the live half hour;
    ///      the first that succeeds accrues it.
    function _sweep() internal {
        uint256 snap = vm.snapshotState();
        bool settled;
        for (uint256 gasLimit = 300_000; gasLimit <= 30_000_000; gasLimit += 100_000) {
            (bool success,) = address(clearingHouse).call{gas: gasLimit}(
                abi.encodeCall(clearingHouse.settleFunding, (ETH_PERP, keeper))
            );
            if (success) {
                assertGt(vamm.cumulativeLongPayPerUnitX18(), beforePay, "live funding time was skipped");
                assertEq(vamm.liveFundingSeconds(), beforeLive + 30 minutes, "live seconds were skipped");
                settled = true;
                break;
            }
            assertEq(vamm.lastFundingTimestamp(), targetTime - 30 minutes, "failed call moved the clock");
            vm.revertToState(snap);
            snap = vm.snapshotState();
        }
        assertTrue(settled, "no gas limit settled");
    }

    function test_GasStarvedQuoteReadDoesNotSkipFunding() public {
        Rescan45CostlyQuoteOracle costly = new Rescan45CostlyQuoteOracle();
        vm.prank(admin);
        vault.setOracle(address(costly));
        costly.setWork(10_000);
        _start();
        _sweep();
    }

    function test_GasStarvedFeedReadDoesNotSkipFunding() public {
        Rescan45CostlyDecimalsFeed feed = new Rescan45CostlyDecimalsFeed();
        Oracle chainlink = new Oracle();
        chainlink.setPriceFeed("USDC", address(feed));
        chainlink.setPriceStalePeriodForToken("USDC", 1 hours);
        vm.prank(admin);
        vault.setOracle(address(chainlink));
        feed.setWork(7_000);
        _start();
        _sweep();
    }

    function test_RealOutageStillSkips() public {
        // a quote oracle that reverts cheaply is an outage at any gas limit that completes
        _start();
        vm.mockCallRevert(address(oracle), abi.encodeWithSignature("getPrice(string)", "USDC"), "down");
        clearingHouse.settleFunding(ETH_PERP, keeper);
        assertEq(vamm.cumulativeLongPayPerUnitX18(), beforePay);
        assertEq(vamm.lastFundingTimestamp(), targetTime);
    }
}

/// @notice Finding 45: MultiAssetOracleAdapter reports when its price went stale, so the first
/// settlement after the index turns stale accrues the live time before that moment and skips only
/// the outage.
contract AuditFixesPart2Rescan45AdapterTest is BaseTest {
    bytes32 internal constant ASSET_ID = keccak256("GPU_HOURLY");
    uint256 internal constant MAX_AGE = 1 days;
    uint256 internal constant LIVE_GAP = 25 minutes;
    uint256 internal constant INDEX_PRICE = 1960e18;

    MultiAssetOracle internal underlying;
    MultiAssetOracleAdapter internal adapter;

    function setUp() public override {
        super.setUp();
        underlying = new MultiAssetOracle();
        underlying.setMarketRegistry(address(marketRegistry));
        underlying.registerAsset(ASSET_ID, INDEX_PRICE);
        adapter = new MultiAssetOracleAdapter(address(underlying), ASSET_ID, MAX_AGE);
    }

    function test_StaleMultiAssetIndexKeepsKnownLiveTime() public {
        fundAndDeposit(alice, 100_000e18);
        fundAndDeposit(bob, 100_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);

        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 1_000);

        uint256 updatedAt = underlying.lastUpdated(ASSET_ID);
        vm.warp(updatedAt + MAX_AGE - LIVE_GAP);
        uint256 staleSettleAt = updatedAt + MAX_AGE + 1 minutes;
        clearingHouse.settleFunding(ETH_PERP, address(0));
        uint256 liveBefore = vamm.liveFundingSeconds();
        uint256 payBefore = vamm.cumulativeLongPayPerUnitX18();
        (, uint256 feeBefore,) = clearingHouse.holdingFees(ETH_PERP);
        uint256 mark = vamm.getMarkPrice();
        assertGt(mark, INDEX_PRICE);

        vm.warp(updatedAt + MAX_AGE);
        assertEq(adapter.getPrice(), INDEX_PRICE, "price is readable at the exact boundary");
        vm.warp(staleSettleAt);
        vm.expectRevert(MultiAssetOracleAdapter.MultiAssetOracleAdapter_PriceStale.selector);
        adapter.getPrice();
        (,, uint256 readableUntil) = adapter.priceUpdateAt(0);
        assertEq(readableUntil, updatedAt + MAX_AGE, "stale boundary not listed");

        // The 25 live minutes since the last settlement are below the one-hour cap and unclamped
        uint256 expectedFunding = (mark - INDEX_PRICE) * FUNDING_K * LIVE_GAP / (1 days * 1e18);
        // the rate times the index over the time (finding 26)
        uint256 expectedHolding = 1_000 * 1e14 * (INDEX_PRICE * LIVE_GAP) / (365 days * 1e18);
        assertGt(expectedFunding, 0);
        assertLt(expectedFunding, FUNDING_MAX_BPS_PER_HOUR * LIVE_GAP * INDEX_PRICE / (1 hours * 10_000));
        assertGt(expectedHolding, 0);

        clearingHouse.settleFunding(ETH_PERP, address(0));
        (, uint256 feeAfter,) = clearingHouse.holdingFees(ETH_PERP);
        assertEq(uint256(vamm.lastFundingTimestamp()), staleSettleAt);
        assertEq(vamm.liveFundingSeconds(), liveBefore + LIVE_GAP, "known live seconds dropped");
        // a funding run that started before payBefore books its total less what it booked before,
        // which can add the wei a one-off rounding of this stretch drops (finding 83)
        assertApproxEqAbs(vamm.cumulativeLongPayPerUnitX18(), payBefore + expectedFunding, 1, "known live funding dropped");
        assertEq(feeAfter, feeBefore + expectedHolding, "known live holding fee dropped");
    }

    function test_NoBoundWithoutAStalenessBoundAndNoPriceAfterRemoval() public {
        MultiAssetOracleAdapter unbounded = new MultiAssetOracleAdapter(address(underlying), ASSET_ID, 0);
        (,, uint256 readableUntil) = unbounded.priceUpdateAt(0);
        assertEq(readableUntil, type(uint256).max);

        // no market reads the asset through this registry, so the oracle may remove it
        underlying.removeAsset(ASSET_ID);
        assertEq(adapter.priceUpdateCount(), 0);
    }
}
