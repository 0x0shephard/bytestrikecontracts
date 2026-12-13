// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IOracleHistory, IIndexSource, IIndexPublisher} from "../src/Interfaces/IOracle.sol";

/// @dev The registry's listener roster (MarketRegistry.indexListeners / MAX_INDEX_LISTENERS).
interface IIndexListenerRoster {
    function indexListeners(address publisher, bytes32 assetId) external view returns (address[] memory);
    function MAX_INDEX_LISTENERS() external view returns (uint256);
}

/// @notice Pre-flight check every script runs before MarketRegistry.addMarket or setOracle with an
///         index oracle. Funding prices each stretch at the index current in it only because the
///         oracle lists its price history and its publisher pokes the market registry before every
///         publish; MarketRegistry refuses any other index oracle. Checking here first makes a
///         misconfigured run stop with a message naming the missing step, before anything is
///         broadcast for the market.
library IndexWiring {
    /// @notice Requires `indexOracle` to list its history (IOracleHistory), name its publisher
    ///         (IIndexSource), that publisher to notify `registry` (marketRegistry(); set it with the
    ///         publisher's setMarketRegistry as its owner), and a free slot among the markets the
    ///         registry pokes for that publisher's asset.
    function requireListable(address indexOracle, address registry) internal view {
        (bool ok, bytes memory ret) = indexOracle.staticcall(abi.encodeCall(IIndexSource.indexSource, ()));
        require(ok && ret.length == 64, "IndexWiring: index oracle names no publisher (IIndexSource)");
        (address publisher, bytes32 assetId) = abi.decode(ret, (address, bytes32));
        (ok,) = indexOracle.staticcall(abi.encodeCall(IOracleHistory.priceUpdateCount, ()));
        require(ok, "IndexWiring: index oracle lists no price history (IOracleHistory)");
        require(
            IIndexPublisher(publisher).marketRegistry() == registry,
            "IndexWiring: the index publisher must name the registry first (setMarketRegistry)"
        );
        IIndexListenerRoster roster = IIndexListenerRoster(registry);
        require(
            roster.indexListeners(publisher, assetId).length < roster.MAX_INDEX_LISTENERS(),
            "IndexWiring: the registry already lists the most markets on this index"
        );
    }
}
