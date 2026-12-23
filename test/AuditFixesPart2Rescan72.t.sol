// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";

/// @notice Finding 72: a CuOracle's commit cadence (minTimeInterval + minCommitRevealDelay) cannot
/// exceed the staleness bound of a live market's adapter, neither when the adapter is activated nor
/// when the oracle owner later changes the cadence.
contract AuditFixesPart2Rescan72Test is BaseTest {
    bytes32 internal constant ASSET = keccak256("H100_HOURLY");
    uint256 internal constant MAX_AGE = 12 hours;
    uint256 internal constant PRICE = 2_000e18;

    CuOracle internal cuOracle;
    CuOracleAdapter internal adapter;

    function setUp() public override {
        super.setUp();
        vm.warp(block.timestamp + 2 days);
        cuOracle = _newCuOracle(1 hours);
        adapter = new CuOracleAdapter(address(cuOracle), ASSET, MAX_AGE);
    }

    function _newCuOracle(uint256 interval) internal returns (CuOracle cu) {
        vm.startPrank(admin);
        cu = new CuOracle(admin, 1);
        cu.registerAsset(ASSET);
        bytes32 nonce = bytes32(uint256(1));
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(PRICE, nonce)), block.timestamp);
        vm.warp(block.timestamp + 1);
        cu.updatePrices(ASSET, PRICE, nonce);
        if (interval != 1) cu.updateMinTimeInterval(interval);
        vm.stopPrank();
    }

    function _activate() internal {
        vm.startPrank(admin);
        cuOracle.setMarketRegistry(address(marketRegistry));
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        vm.stopPrank();
    }

    function test_BoundedAdapterNeedsItsOracleToReadTheRegistry() public {
        vm.startPrank(admin);
        vm.expectRevert(bytes("Oracle registry mismatch"));
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        vm.stopPrank();

        _activate();
        assertEq(marketRegistry.getMarket(ETH_PERP).oracle, address(adapter));
        assertEq(marketRegistry.minActiveMaxAge(address(cuOracle)), MAX_AGE);
    }

    function test_ActivationRejectsACadenceLongerThanTheBound() public {
        CuOracle slow = _newCuOracle(13 hours);
        CuOracleAdapter slowAdapter = new CuOracleAdapter(address(slow), ASSET, MAX_AGE);
        vm.startPrank(admin);
        slow.setMarketRegistry(address(marketRegistry));
        vm.expectRevert(bytes("Oracle cadence exceeds maxAge"));
        marketRegistry.setOracle(ETH_PERP, address(slowAdapter));
        vm.stopPrank();
    }

    function test_CadenceCannotBeRaisedPastALiveAdaptersBound() public {
        _activate();
        vm.startPrank(admin);
        // 13 hours between commits against a 12 hour bound: the index would be unreadable every cycle
        vm.expectRevert(
            abi.encodeWithSelector(CuOracle.CadenceExceedsFreshness.selector, 13 hours + 1, MAX_AGE)
        );
        cuOracle.updateMinTimeInterval(13 hours);

        // Interval plus reveal delay may reach the bound exactly, not pass it
        cuOracle.updateMinTimeInterval(MAX_AGE - 1);
        vm.expectRevert(abi.encodeWithSelector(CuOracle.CadenceExceedsFreshness.selector, MAX_AGE + 1, MAX_AGE));
        cuOracle.updateCommitRevealDelay(2);
        vm.expectRevert(abi.encodeWithSelector(CuOracle.CadenceExceedsFreshness.selector, MAX_AGE + 1, MAX_AGE));
        cuOracle.updateMinTimeInterval(MAX_AGE);
        vm.stopPrank();
    }

    function test_BoundLiftsOnceTheMarketUsesACompatibleAdapter() public {
        _activate();
        // An adapter without a staleness bound does not limit the cadence
        CuOracleAdapter unbounded = new CuOracleAdapter(address(cuOracle), ASSET, 0);
        vm.startPrank(admin);
        marketRegistry.setOracle(ETH_PERP, address(unbounded));
        assertEq(marketRegistry.minActiveMaxAge(address(cuOracle)), 0);
        cuOracle.updateMinTimeInterval(13 hours);

        // ... and the 12 hour adapter can no longer be activated against the slower cadence
        vm.expectRevert(bytes("Oracle cadence exceeds maxAge"));
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        vm.stopPrank();
    }

    function test_RegistryCannotBeSwappedWhileItsMarketsReadTheOracle() public {
        _activate();
        vm.startPrank(admin);
        MarketRegistry other = new MarketRegistry();
        vm.expectRevert(CuOracle.MarketRegistryInUse.selector);
        cuOracle.setMarketRegistry(address(other));
        vm.expectRevert(CuOracle.InvalidAddress.selector);
        cuOracle.setMarketRegistry(address(0));
        vm.stopPrank();

        vm.prank(alice);
        vm.expectRevert();
        cuOracle.setMarketRegistry(address(marketRegistry));
    }
}
