// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IOracleHistory, IIndexSource, IIndexPublisher} from "../src/Interfaces/IOracle.sol";

/// @dev The registry's listener roster (MarketRegistry.indexListeners / MAX_INDEX_LISTENERS).
interface IIndexListenerRoster {
    function indexListeners(address publisher, bytes32 assetId) external view returns (address[] memory);
    function MAX_INDEX_LISTENERS() external view returns (uint256);
}

/// @dev The vAMM getters requireWired reads.
interface IWiredVamm {
    function registry() external view returns (address);
    function oracle() external view returns (address);
}

/// @notice Pre-flight check that listing and oracle-update scripts run before
///         `MarketRegistry.addMarket` or `setOracle` with an index oracle. Funding prices each stretch
///         at the index current in it only because the oracle lists its price history and its publisher
///         pokes the market registry before every publish; MarketRegistry refuses any other index
///         oracle. Calling this check stops a misconfigured run with a message naming the missing
///         wiring step before the `addMarket`/`setOracle` call (or before any broadcast when run in a
///         pre-broadcast preflight). Note: `requireListable` checks `IIndexSource`, non-empty
///         `IOracleHistory`, `publisher.marketRegistry() == registry`, and a strictly free listener
///         slot (`indexListeners.length < MAX_INDEX_LISTENERS`, which also rejects same-index
///         `setOracle` replacements when the roster is already full); it does not check live
///         `getPrice() > 0` or `CuOracle` cadence bounds, which `MarketRegistry` enforces on-chain.
library IndexWiring {
    /// @notice Requires `indexOracle` to list its history (IOracleHistory), name its publisher
    ///         (IIndexSource), that publisher to notify `registry` (marketRegistry(); set it with the
    ///         publisher's setMarketRegistry as its owner), and a free slot among the markets the
    ///         registry pokes for that publisher's asset.
    function requireListable(address indexOracle, address registry) internal view {
        (address publisher, bytes32 assetId) = _requireWiredIndex(indexOracle, registry);
        IIndexListenerRoster roster = IIndexListenerRoster(registry);
        require(
            roster.indexListeners(publisher, assetId).length < roster.MAX_INDEX_LISTENERS(),
            "IndexWiring: the registry already lists the most markets on this index"
        );
    }

    /// @notice Check every script runs before upgrading a listed market's vAMM in place. Requires the
    ///         vAMM to name `registry`, its index oracle to pass the listing checks above, and
    ///         `registry` to poke this vAMM on every publish of that index (indexListeners). A market
    ///         listed before index histories existed reads a getPrice-only index, and a registry from
    ///         then has no onIndexPublish; an upgraded vAMM would accrue no funding and no holding fee
    ///         there (vAMM.IndexHistoryMissing). On an already-current registry (one with
    ///         onIndexPublish), switch a getPrice-only market to a listable index via
    ///         MarketRegistry.setOracle before upgrading. However, a live ClearingHouse's `vault` and
    ///         `marketRegistry` are fixed at `initialize` and cannot be changed in place; migrating
    ///         off a pre-onIndexPublish registry (or to a new vault) requires a full redeployment and
    ///         cutover rather than an in-place upgrade.
    function requireWired(address vamm, address registry) internal view {
        require(IWiredVamm(vamm).registry() == registry, "IndexWiring: the vAMM must name the registry (setRegistry)");
        (address publisher, bytes32 assetId) = _requireWiredIndex(IWiredVamm(vamm).oracle(), registry);
        (bool ok, bytes memory ret) =
            registry.staticcall(abi.encodeCall(IIndexListenerRoster.indexListeners, (publisher, assetId)));
        // Note: a live ClearingHouse's `marketRegistry` (and `vault`) are fixed at `initialize` and
        // cannot be swapped in place. If this check reverts, migrating to a current registry requires
        // a full redeployment and cutover rather than moving the market on the live ClearingHouse.
        require(
            ok && ret.length >= 64,
            "IndexWiring: the registry predates onIndexPublish; full redeployment and cutover required"
        );
        address[] memory listeners = abi.decode(ret, (address[]));
        bool found;
        for (uint256 i = 0; i < listeners.length; i++) {
            if (listeners[i] == vamm) found = true;
        }
        require(found, "IndexWiring: the registry does not poke this vAMM on publish: re-list its index (setOracle)");
    }

    /// @dev The listing checks shared by both entry points; returns the (publisher, asset) read.
    function _requireWiredIndex(address indexOracle, address registry)
        private
        view
        returns (address publisher, bytes32 assetId)
    {
        (bool ok, bytes memory ret) = indexOracle.staticcall(abi.encodeCall(IIndexSource.indexSource, ()));
        require(ok && ret.length == 64, "IndexWiring: index oracle names no publisher (IIndexSource)");
        (publisher, assetId) = abi.decode(ret, (address, bytes32));
        (ok, ret) = indexOracle.staticcall(abi.encodeCall(IOracleHistory.priceUpdateCount, ()));
        require(ok && ret.length == 32, "IndexWiring: index oracle lists no price history (IOracleHistory)");
        uint256 count = abi.decode(ret, (uint256));
        require(count != 0, "IndexWiring: index oracle has empty price history (reveal initial price first)");
        (ok, ret) = indexOracle.staticcall(abi.encodeCall(IOracleHistory.priceUpdateAt, (count - 1)));
        require(ok && ret.length == 96, "IndexWiring: index oracle priceUpdateAt malformed");
        require(
            IIndexPublisher(publisher).marketRegistry() == registry,
            "IndexWiring: the index publisher must name the registry first (setMarketRegistry)"
        );
    }
}
