// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";

/// @notice Finding 72, second review: a CuOracle holds one pending commitment per asset, so the next
/// commitment can only be made once the current one is revealed. The cadence that must fit inside an
/// adapter's maxAge is therefore max(minTimeInterval, minCommitRevealDelay) + minCommitRevealDelay,
/// not minTimeInterval + minCommitRevealDelay: with a reveal delay longer than the interval the
/// earliest next price lands at commit + 2 * delay.
contract AuditFixesPart2Round15_72Test is BaseTest {
    bytes32 internal constant ASSET = keccak256("CADENCE_ASSET");
    uint256 internal constant MAX_AGE = 12 hours;
    uint256 internal constant INTERVAL = 1 hours;
    uint256 internal constant PRICE = 2_000e18;

    CuOracle internal cuOracle;
    CuOracleAdapter internal adapter;

    function setUp() public override {
        super.setUp();
        vm.warp(block.timestamp + 2 days);
        cuOracle = _newCuOracle();
        adapter = new CuOracleAdapter(address(cuOracle), ASSET, MAX_AGE);
    }

    function _newCuOracle() internal returns (CuOracle cu) {
        vm.startPrank(admin);
        cu = new CuOracle(admin, 1);
        cu.registerAsset(ASSET);
        bytes32 nonce = bytes32(uint256(1));
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(PRICE, nonce)), block.timestamp);
        vm.warp(vm.getBlockTimestamp() + 1);
        cu.updatePrices(ASSET, PRICE, nonce);
        cu.updateMinTimeInterval(INTERVAL);
        // Reveal delays of several hours need commits that live that long
        cu.updateMaxCommitAge(MAX_AGE);
        vm.stopPrank();
    }

    /// @dev Activation as the README describes it: the oracle names the registry, then the bounded
    ///      adapter is listed for the market.
    function _activate() internal {
        vm.startPrank(admin);
        cuOracle.setMarketRegistry(address(marketRegistry));
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        vm.stopPrank();
    }

    function _commit(uint256 n) internal returns (bytes32 nonce) {
        nonce = bytes32(n);
        vm.prank(admin);
        cuOracle.commitPrice(ASSET, keccak256(abi.encodePacked(PRICE, nonce)), block.timestamp);
    }

    /// @notice The reviewer's case: a one hour interval, an eleven hour reveal delay and a twelve hour
    ///         maxAge satisfy interval + delay <= maxAge but leave the index unreadable for ten hours
    ///         of every cycle. The delay setter now refuses it.
    function test_RevealDelaySetterCountsTheDelayTwice() public {
        _activate();
        assertEq(marketRegistry.minActiveMaxAge(address(cuOracle)), MAX_AGE);

        vm.startPrank(admin);
        vm.expectRevert(abi.encodeWithSelector(CuOracle.CadenceExceedsFreshness.selector, 22 hours, MAX_AGE));
        cuOracle.updateCommitRevealDelay(11 hours);

        // One second past half the bound is refused by the cadence rule
        vm.expectRevert(
            abi.encodeWithSelector(CuOracle.CadenceExceedsFreshness.selector, MAX_AGE + 2, MAX_AGE)
        );
        cuOracle.updateCommitRevealDelay(MAX_AGE / 2 + 1);
        // Half the bound meets the cadence rule but leaves no handover reveal window below
        // handoverPriceBound() (one hour here), which twice the delay must stay under
        vm.expectRevert(abi.encodeWithSelector(CuOracle.RevealWindowTooShort.selector, MAX_AGE / 2, 1 hours));
        cuOracle.updateCommitRevealDelay(MAX_AGE / 2);
        cuOracle.updateCommitRevealDelay(30 minutes - 1);
        vm.stopPrank();
        assertEq(cuOracle.minCommitRevealDelay(), 30 minutes - 1);
    }

    /// @notice The interval setter enforces the same bound: with the interval above the delay it is
    ///         interval + delay, as before.
    function test_IntervalSetterUsesTheLongerOfIntervalAndDelay() public {
        _activate();
        vm.startPrank(admin);
        cuOracle.updateCommitRevealDelay(20 minutes);
        // max(11h40m, 20m) + 20m == maxAge
        cuOracle.updateMinTimeInterval(MAX_AGE - 20 minutes);
        vm.expectRevert(
            abi.encodeWithSelector(CuOracle.CadenceExceedsFreshness.selector, MAX_AGE + 1, MAX_AGE)
        );
        cuOracle.updateMinTimeInterval(MAX_AGE - 20 minutes + 1);
        // Below the delay the interval no longer matters: max(1, 20m) + 20m
        cuOracle.updateMinTimeInterval(1);
        // ... and the delay is then bounded by half the maxAge whatever the interval
        vm.expectRevert(
            abi.encodeWithSelector(CuOracle.CadenceExceedsFreshness.selector, MAX_AGE + 2, MAX_AGE)
        );
        cuOracle.updateCommitRevealDelay(MAX_AGE / 2 + 1);
        vm.stopPrank();
    }

    /// @notice The registry refuses to activate a bounded adapter (setOracle and addMarket share the
    ///         check) for an oracle whose cadence already exceeds the adapter's maxAge.
    function test_ActivationRejectsALongRevealDelay() public {
        vm.startPrank(admin);
        // Without a registry the delay is still bounded by the one-hour handover reveal bound
        vm.expectRevert(abi.encodeWithSelector(CuOracle.RevealWindowTooShort.selector, 11 hours, 1 hours));
        cuOracle.updateCommitRevealDelay(11 hours);
        // ... but the interval is not: max(12h, 1) + 1 exceeds the maxAge by a second
        cuOracle.updateMinTimeInterval(MAX_AGE);
        cuOracle.setMarketRegistry(address(marketRegistry));
        vm.expectRevert(bytes("Oracle cadence exceeds maxAge"));
        marketRegistry.setOracle(ETH_PERP, address(adapter));

        // At max(12h - 1, 1) + 1 == maxAge the adapter is accepted
        cuOracle.updateMinTimeInterval(MAX_AGE - 1);
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        vm.stopPrank();
        assertEq(marketRegistry.getMarket(ETH_PERP).oracle, address(adapter));
    }

    /// @notice Naming a registry re-checks the cadence against the adapters it already lists.
    function test_NamingTheRegistryAgainRechecksTheCadence() public {
        _activate();
        vm.prank(admin);
        cuOracle.setMarketRegistry(address(marketRegistry));
        assertEq(cuOracle.marketRegistry(), address(marketRegistry));
    }

    /// @notice At the largest accepted cadence, prompt publishing through the single pending slot never
    ///         leaves the index unreadable: each next price can be revealed in the last second the
    ///         current one is readable. (The handover reveal window keeps twice the delay below a quarter
    ///         of the maxAge, so the bound is reached through the interval.)
    function test_PromptPublishingStaysReadableAtTheBound() public {
        uint256 delay = 20 minutes;
        uint256 interval = MAX_AGE - delay;
        _activate();
        vm.startPrank(admin);
        cuOracle.updateCommitRevealDelay(delay);
        cuOracle.updateMinTimeInterval(interval);
        vm.stopPrank();

        vm.warp(vm.getBlockTimestamp() + interval);
        uint256 commitAt = vm.getBlockTimestamp();
        bytes32 nonce = _commit(11);

        for (uint256 i = 0; i < 3; i++) {
            // Reveal as soon as allowed; the price is stamped with its commit time
            vm.warp(commitAt + delay);
            vm.prank(admin);
            cuOracle.updatePrices(ASSET, PRICE, nonce);
            assertEq(cuOracle.getLatestPrice(ASSET).lastUpdatedAt, commitAt);

            // Commit the next price as soon as the interval allows
            vm.warp(commitAt + interval);
            uint256 nextCommitAt = vm.getBlockTimestamp();
            bytes32 nextNonce = _commit(12 + i);

            // One second before the next reveal is possible the current price is still readable ...
            vm.warp(nextCommitAt + delay - 1);
            assertEq(adapter.getPrice(), PRICE);
            // ... and so it is in the block the next reveal lands, which is its last readable second
            vm.warp(nextCommitAt + delay);
            assertEq(vm.getBlockTimestamp(), commitAt + MAX_AGE);
            assertEq(adapter.getPrice(), PRICE);

            commitAt = nextCommitAt;
            nonce = nextNonce;
        }
    }
}
