// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "test/BaseTest.sol";
import {MarketRegistry} from "src/MarketRegistry.sol";
import {MultiAssetOracle} from "src/Oracle/MultiAssetOracle.sol";
import {MultiAssetOracleAdapter} from "src/Oracle/MultiAssetOracleAdapter.sol";
import {CuOracle} from "src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "src/Oracle/CuOracleAdapter.sol";

/// @notice Finding 84: an oracle cannot remove an asset that a listed market's adapter reads, cannot
///         remove any asset before it names the registry it answers to, and cannot swap that registry
///         while its markets read the oracle; the registry only lists adapters whose oracle names it.
contract AuditFixesPart2Round32_84Test is BaseTest {
    bytes32 internal constant ASSET_ID = keccak256("GPU_HOURLY");
    bytes32 internal constant OTHER_ID = keccak256("OTHER_HOURLY");
    uint256 internal constant MAX_AGE = 1 days;
    uint256 internal constant INDEX_PRICE = 1960e18;

    MultiAssetOracle internal underlying;
    MultiAssetOracleAdapter internal adapter;

    function setUp() public override {
        super.setUp();
        underlying = new MultiAssetOracle();
        underlying.registerAsset(ASSET_ID, INDEX_PRICE);
        underlying.registerAsset(OTHER_ID, INDEX_PRICE);
        adapter = new MultiAssetOracleAdapter(address(underlying), ASSET_ID, MAX_AGE);
    }

    function test_ListingRequiresTheOracleToNameThisRegistry() public {
        vm.prank(admin);
        vm.expectRevert(bytes("Oracle registry mismatch"));
        marketRegistry.setOracle(ETH_PERP, address(adapter));

        underlying.setMarketRegistry(address(marketRegistry));
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        assertTrue(marketRegistry.isOracleAssetRead(address(underlying), ASSET_ID));
        assertFalse(marketRegistry.isOracleAssetRead(address(underlying), OTHER_ID));
        assertTrue(marketRegistry.isOracleAssetRead(address(underlying), bytes32(0)));
    }

    /// @dev Inverted PoC: the asset a market reads cannot be removed, so closes keep working
    function test_ReadAssetCannotBeRemoved() public {
        underlying.setMarketRegistry(address(marketRegistry));
        fundAndDeposit(alice, 100_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));

        vm.expectRevert(MultiAssetOracle.AssetInUse.selector);
        underlying.removeAsset(ASSET_ID);

        // an asset no market reads can still be retired
        underlying.removeAsset(OTHER_ID);

        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 10e18, 0, block.timestamp);
    }

    function test_RemovalNeedsARegistry() public {
        vm.expectRevert(MultiAssetOracle.MarketRegistryNotSet.selector);
        underlying.removeAsset(OTHER_ID);
    }

    function test_RegistryCannotBeSwappedWhileRead() public {
        underlying.setMarketRegistry(address(marketRegistry));
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        MarketRegistry other = new MarketRegistry();
        vm.expectRevert(MultiAssetOracle.MarketRegistryInUse.selector);
        underlying.setMarketRegistry(address(other));
    }

    /// @dev The same for CuOracle, including adapters without a staleness bound
    function test_CuOracleReadAssetCannotBeRemoved() public {
        vm.startPrank(admin);
        CuOracle cu = new CuOracle(admin, 1);
        cu.registerAsset(ASSET_ID);
        cu.commitPrice(ASSET_ID, keccak256(abi.encodePacked(INDEX_PRICE, bytes32(uint256(1)))), block.timestamp);
        vm.warp(vm.getBlockTimestamp() + 1);
        cu.updatePrices(ASSET_ID, INDEX_PRICE, bytes32(uint256(1)));
        CuOracleAdapter unbounded = new CuOracleAdapter(address(cu), ASSET_ID, 0);

        vm.expectRevert(bytes("Oracle registry mismatch"));
        marketRegistry.setOracle(ETH_PERP, address(unbounded));

        vm.expectRevert(CuOracle.MarketRegistryNotSet.selector);
        cu.removeAsset(ASSET_ID);

        cu.setMarketRegistry(address(marketRegistry));
        marketRegistry.setOracle(ETH_PERP, address(unbounded));
        vm.expectRevert(CuOracle.AssetInUse.selector);
        cu.removeAsset(ASSET_ID);

        MarketRegistry other = new MarketRegistry();
        vm.expectRevert(CuOracle.MarketRegistryInUse.selector);
        cu.setMarketRegistry(address(other));
        vm.stopPrank();
    }
}
