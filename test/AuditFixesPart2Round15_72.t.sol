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
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(PRICE, nonce)));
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
        cuOracle.commitPrice(ASSET, keccak256(abi.encodePacked(PRICE, nonce)));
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

        // One second past half the bound is refused, half the bound is the longest delay accepted
        vm.expectRevert(
            abi.encodeWithSelector(CuOracle.CadenceExceedsFreshness.selector, MAX_AGE + 2, MAX_AGE)
        );
        cuOracle.updateCommitRevealDelay(MAX_AGE / 2 + 1);
        cuOracle.updateCommitRevealDelay(MAX_AGE / 2);
        vm.stopPrank();
        assertEq(cuOracle.minCommitRevealDelay(), MAX_AGE / 2);
    }

    /// @notice The interval setter enforces the same bound: with the interval above the delay it is
    ///         interval + delay, as before.
    function test_IntervalSetterUsesTheLongerOfIntervalAndDelay() public {
        _activate();
        vm.startPrank(admin);
        cuOracle.updateCommitRevealDelay(4 hours);
        // max(8h, 4h) + 4h == maxAge
        cuOracle.updateMinTimeInterval(8 hours);
        vm.expectRevert(
            abi.encodeWithSelector(CuOracle.CadenceExceedsFreshness.selector, MAX_AGE + 1, MAX_AGE)
        );
        cuOracle.updateMinTimeInterval(8 hours + 1);
        // Below the delay the interval no longer matters: max(1, 4h) + 4h
        cuOracle.updateMinTimeInterval(1);
        // ... and the delay is then bounded by half the maxAge whatever the interval
        vm.expectRevert(
            abi.encodeWithSelector(CuOracle.CadenceExceedsFreshness.selector, MAX_AGE + 2, MAX_AGE)
        );
        cuOracle.updateCommitRevealDelay(MAX_AGE / 2 + 1);
        vm.stopPrank();
    }

    /// @notice The registry refuses to activate a bounded adapter (setOracle and addMarket share the
    ///         check) for an oracle whose reveal delay already exceeds half the adapter's maxAge.
    function test_ActivationRejectsALongRevealDelay() public {
        vm.startPrank(admin);
        // No registry named yet, so the oracle's own setters are not bounded
        cuOracle.updateCommitRevealDelay(11 hours);
        assertEq(cuOracle.minTimeInterval() + cuOracle.minCommitRevealDelay(), MAX_AGE);
        cuOracle.setMarketRegistry(address(marketRegistry));
        vm.expectRevert(bytes("Oracle cadence exceeds maxAge"));
        marketRegistry.setOracle(ETH_PERP, address(adapter));

        // At half the maxAge the adapter is accepted
        cuOracle.updateCommitRevealDelay(MAX_AGE / 2);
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

    /// @notice At the largest accepted delay, prompt publishing through the single pending slot never
    ///         leaves the index unreadable: each next price can be revealed in the last second the
    ///         current one is readable.
    function test_PromptPublishingStaysReadableAtTheBound() public {
        uint256 delay = MAX_AGE / 2;
        _activate();
        vm.prank(admin);
        cuOracle.updateCommitRevealDelay(delay);

        vm.warp(vm.getBlockTimestamp() + INTERVAL);
        uint256 commitAt = vm.getBlockTimestamp();
        bytes32 nonce = _commit(11);

        for (uint256 i = 0; i < 3; i++) {
            // Reveal as soon as allowed; the price is stamped with its commit time
            vm.warp(commitAt + delay);
            vm.prank(admin);
            cuOracle.updatePrices(ASSET, PRICE, nonce);
            assertEq(cuOracle.getLatestPrice(ASSET).lastUpdatedAt, commitAt);

            // The slot is free again: commit the next price in the same block
            uint256 nextCommitAt = vm.getBlockTimestamp();
            bytes32 nextNonce = _commit(12 + i);

            // One second before the next reveal is possible the current price is still readable ...
            vm.warp(nextCommitAt + delay - 1);
            assertEq(adapter.getPrice(), PRICE);
            assertEq(adapter.priceUnavailableSince(""), 0);
            // ... and so it is in the block the next reveal lands, which is its last readable second
            vm.warp(nextCommitAt + delay);
            assertEq(vm.getBlockTimestamp(), commitAt + MAX_AGE);
            assertEq(adapter.getPrice(), PRICE);

            commitAt = nextCommitAt;
            nonce = nextNonce;
        }
    }
}
