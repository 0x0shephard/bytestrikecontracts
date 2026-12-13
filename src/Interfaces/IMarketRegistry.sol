// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title IMarketRegistry
/// @notice Registers and configures perpetual markets with vAMM (Oracle + params) addressable by marketId.
interface IMarketRegistry {
    /// @dev Optimized struct layout for perpetual markets only
    /// Slot 0: vamm(20) + feeBps(2) + paused(1) = 23 bytes
    /// Slot 1: oracle(20)
    /// Slot 2: feeRouter(20)
    /// Slot 3: insuranceFund(20)
    /// Slot 4: baseAsset(20)
    /// Slot 5: quoteToken(20)
    /// Slot 6: baseUnit(32)
    struct Market {
        address vamm;                  // 20 bytes
        uint16 feeBps;                 // 2 bytes - trade fee in bps
        bool paused;                   // 1 byte - whether market is paused
        address oracle;                // 20 bytes (new slot)
        address feeRouter;             // 20 bytes (new slot)
        address insuranceFund;         // 20 bytes (new slot)
        address baseAsset;             // 20 bytes (new slot)
        address quoteToken;            // 20 bytes (new slot, e.g USDC, WETH)
        uint256 baseUnit;              // 32 bytes (new slot)
    }

    struct AddMarketConfig {
        bytes32 marketId;
        address vamm;
        address oracle;
        address baseAsset;
        address quoteToken;
        uint256 baseUnit;
        uint16 feeBps;
        address feeRouter;
        address insuranceFund;
    }

    event MarketAdded(
        bytes32 indexed marketId,
        address indexed vamm
    );
    event MarketPaused(bytes32 indexed marketId, bool paused);
    event MarketParamsUpdated(bytes32 indexed marketId, uint16 feeBps, address feeRouter, address insuranceFund);
    event OracleUpdated(bytes32 indexed marketId, address indexed oldOracle, address indexed newOracle);

    event ClearingHouseSet(address indexed clearingHouse);

    /// @notice The ClearingHouse proxy that trades this registry's markets (zero until set).
    function clearingHouse() external view returns (address);

    /// @notice Number of registered markets whose insurance fund is `fund`. While it is non-zero the
    ///         fund keeps the ClearingHouse authorized for payouts.
    function fundMarketCount(address fund) external view returns (uint256);

    /// @notice Number of registered markets that pair `fund` with fee router `router`.
    function fundRouterMarketCount(address fund, address router) external view returns (uint256);

    /// @notice Number of registered markets that route their fees through `router`. While it is
    ///         non-zero the router's insurance fund cannot be changed (FeeRouter.setInsuranceFund).
    function routerMarketCount(address router) external view returns (uint256);

    /// @notice Smallest positive maxAge among the registered markets' CuOracleAdapter oracles that
    ///         read `cuOracle`, or 0 when there is none. CuOracle keeps its commit cadence within it.
    function minActiveMaxAge(address cuOracle) external view returns (uint256);

    /// @notice Whether a registered market's index oracle reads `assetId` of the publisher `source`
    ///         (IIndexSource: a CuOracle or MultiAssetOracle behind an adapter, or an oracle that
    ///         publishes itself). `assetId` zero matches any asset of `source`. The publishers refuse to
    ///         remove an asset, and to change their registry, while this is true.
    function isOracleAssetRead(address source, bytes32 assetId) external view returns (bool);

    function addMarket(AddMarketConfig calldata config) external;

    function setMarketParams(
        bytes32 marketId,
        uint16 feeBps,
        address feeRouter,
        address insuranceFund
    ) external;

    /// @notice Update the oracle for a market. Takes effect immediately — may impact liquidation status of open positions.
    function setOracle(bytes32 marketId, address newOracle) external;

    function pauseMarket(bytes32 marketId, bool paused) external;

    function getMarket(bytes32 marketId) external view returns (Market memory);
    /// @notice Number of markets ever added (the length of marketIds).
    function marketCount() external view returns (uint256);
    /// @notice The id of the `index`-th market added.
    function marketIds(uint256 index) external view returns (bytes32);
    /// @notice The ids of every market quoted in `quoteToken`, in registration order.
    function marketIdsForQuote(address quoteToken) external view returns (bytes32[] memory);
    function isActive(bytes32 marketId) external view returns (bool);
}
