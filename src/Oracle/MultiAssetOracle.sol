// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IndexTotals} from "./IndexTotals.sol";

/// @dev MarketRegistry's view of which oracle assets its markets read.
interface IMarketRegistryAssetUse {
    function isOracleAssetRead(address source, bytes32 assetId) external view returns (bool);
}

/**
 * @title MultiAssetOracle
 * @notice Simple oracle that stores index prices for multiple assets with owner update capability
 * @dev Each asset is identified by a bytes32 assetId. Prices are stored in 1e18 format.
 *      Ownership moves in two steps (Ownable2Step) and cannot be renounced: the owner is the only
 *      price writer.
 */
contract MultiAssetOracle is Ownable2Step, IndexTotals {
    // --- Errors ---
    error InvalidPrice();
    error InvalidAssetId();
    error AssetNotRegistered();
    error AssetAlreadyRegistered();
    error InvalidAddress();
    error MarketRegistryNotSet();
    error MarketRegistryInUse();
    error AssetInUse();

    // --- State Variables ---
    /// @notice Mapping from assetId to price in 1e18 format
    mapping(bytes32 => uint256) public prices;

    /// @notice Mapping from assetId to last update timestamp
    mapping(bytes32 => uint256) public lastUpdated;
    /// @dev One price an asset was registered or updated with, and when.
    struct PriceUpdate {
        uint256 price;
        uint64 at;
    }
    /// @dev Every price of an asset, oldest first. The adapters read their outage history and funding
    ///      settlement its index history from it.
    mapping(bytes32 => PriceUpdate[]) internal _priceUpdates;
    /// @dev Where the list of an asset's current registration starts: a removed asset's prices are skipped.
    mapping(bytes32 => uint256) internal _priceUpdatesFrom;

    /// @notice Mapping to track registered assets
    mapping(bytes32 => bool) public registeredAssets;

    /// @notice The MarketRegistry whose markets read this oracle through MultiAssetOracleAdapters.
    ///         MarketRegistry only lists such an adapter when this names it.
    address public marketRegistry;

    // --- Events ---
    event PriceUpdated(bytes32 indexed assetId, uint256 indexed newPrice, uint256 timestamp);
    event AssetRegistered(bytes32 indexed assetId, uint256 initialPrice);
    event AssetRemoved(bytes32 indexed assetId);
    event MarketRegistrySet(address indexed marketRegistry);

    // --- Modifiers ---
    modifier assetExists(bytes32 assetId) {
        if (!registeredAssets[assetId]) revert AssetNotRegistered();
        _;
    }

    // --- Constructor ---
    constructor() Ownable(msg.sender) {}

    // --- Asset Management ---

    /// @notice Register a new asset with an initial price
    /// @param assetId The unique identifier for the asset (e.g., keccak256("H100_HOURLY"))
    /// @param initialPrice The initial price in 1e18 format
    function registerAsset(bytes32 assetId, uint256 initialPrice) external onlyOwner {
        if (assetId == bytes32(0)) revert InvalidAssetId();
        if (registeredAssets[assetId]) revert AssetAlreadyRegistered();
        if (initialPrice == 0) revert InvalidPrice();

        registeredAssets[assetId] = true;
        prices[assetId] = initialPrice;
        lastUpdated[assetId] = block.timestamp;
        _recordPriceUpdate(assetId, initialPrice);
        _publishTotals(assetId, initialPrice, block.timestamp);

        emit AssetRegistered(assetId, initialPrice);
        emit PriceUpdated(assetId, initialPrice, block.timestamp);
    }

    /// @notice Names the MarketRegistry whose markets read this oracle. It cannot be replaced while
    ///         one of its markets still reads this oracle through an adapter, so a swap cannot hide a
    ///         read from removeAsset.
    /// @param _marketRegistry The registry
    function setMarketRegistry(address _marketRegistry) external onlyOwner {
        if (_marketRegistry == address(0)) revert InvalidAddress();
        address current = marketRegistry;
        if (
            current != address(0) && current != _marketRegistry
                && IMarketRegistryAssetUse(current).isOracleAssetRead(address(this), bytes32(0))
        ) revert MarketRegistryInUse();
        marketRegistry = _marketRegistry;
        emit MarketRegistrySet(_marketRegistry);
    }

    /// @notice Remove an asset from the oracle. Reverts while the market registry is not set, or while
    ///         one of its markets' adapters reads the asset: its closes and liquidations would revert
    ///         until the asset was restored.
    /// @param assetId The asset identifier to remove
    function removeAsset(bytes32 assetId) external onlyOwner assetExists(assetId) {
        address registry = marketRegistry;
        if (registry == address(0)) revert MarketRegistryNotSet();
        if (IMarketRegistryAssetUse(registry).isOracleAssetRead(address(this), assetId)) revert AssetInUse();
        delete registeredAssets[assetId];
        delete prices[assetId];
        delete lastUpdated[assetId];
        _priceUpdatesFrom[assetId] = _priceUpdates[assetId].length;
        _restartTotals(assetId);

        emit AssetRemoved(assetId);
    }

    // --- Price Updates ---

    /// @notice Update the price for a registered asset (owner only)
    /// @param assetId The asset identifier
    /// @param newPrice New price in 1e18 format (e.g., 3.79e18 for $3.79)
    function updatePrice(bytes32 assetId, uint256 newPrice) external onlyOwner assetExists(assetId) {
        if (newPrice == 0) revert InvalidPrice();

        prices[assetId] = newPrice;
        lastUpdated[assetId] = block.timestamp;
        _recordPriceUpdate(assetId, newPrice);
        _publishTotals(assetId, newPrice, block.timestamp);

        emit PriceUpdated(assetId, newPrice, block.timestamp);
    }

    /// @notice Batch update prices for multiple assets
    /// @param assetIds Array of asset identifiers
    /// @param newPrices Array of new prices in 1e18 format
    function batchUpdatePrices(bytes32[] calldata assetIds, uint256[] calldata newPrices) external onlyOwner {
        require(assetIds.length == newPrices.length, "Length mismatch");

        for (uint256 i = 0; i < assetIds.length; i++) {
            bytes32 assetId = assetIds[i];
            uint256 newPrice = newPrices[i];

            if (!registeredAssets[assetId]) revert AssetNotRegistered();
            if (newPrice == 0) revert InvalidPrice();

            prices[assetId] = newPrice;
            lastUpdated[assetId] = block.timestamp;
            _recordPriceUpdate(assetId, newPrice);
            _publishTotals(assetId, newPrice, block.timestamp);

            emit PriceUpdated(assetId, newPrice, block.timestamp);
        }
    }

    /// @dev Lists a price. A second one in the same second (also within one batch) replaces the
    ///      first, which no reader could see, so each listed price was current from its own second on.
    function _recordPriceUpdate(bytes32 assetId, uint256 price) internal {
        PriceUpdate[] storage list = _priceUpdates[assetId];
        uint256 n = list.length;
        if (n > _priceUpdatesFrom[assetId] && list[n - 1].at == block.timestamp) {
            list[n - 1].price = price;
        } else {
            list.push(PriceUpdate(price, uint64(block.timestamp)));
        }
    }

    /// @dev IndexTotals: the asset's latest price (reaches readers and is stamped when it is set).
    function _latestPrice(bytes32 assetId)
        internal
        view
        override
        returns (bool registered, uint256 at, uint256 price, uint256 stampedAt)
    {
        registered = registeredAssets[assetId];
        PriceUpdate[] storage list = _priceUpdates[assetId];
        uint256 n = list.length;
        if (registered && n > _priceUpdatesFrom[assetId]) {
            PriceUpdate storage u = list[n - 1];
            return (true, u.at, u.price, u.at);
        }
    }

    /// @dev IndexTotals: only the owner names the staleness bounds to keep totals for.
    function _authorizeTotals() internal view override {
        _checkOwner();
    }

    // --- View Functions ---

    /// @notice How many prices the asset's current registration has been set to.
    function priceUpdateCount(bytes32 assetId) external view returns (uint256) {
        return _priceUpdates[assetId].length - _priceUpdatesFrom[assetId];
    }

    /// @notice The price at position `i` of the asset's current registration (0 is the oldest).
    /// @return at When it was set.
    /// @return price The price.
    function priceUpdateAt(bytes32 assetId, uint256 i) external view returns (uint256 at, uint256 price) {
        PriceUpdate storage u = _priceUpdates[assetId][_priceUpdatesFrom[assetId] + i];
        return (u.at, u.price);
    }

    /// @notice Get the price for a registered asset
    /// @param assetId The asset identifier
    /// @return The price in 1e18 format
    function getPrice(bytes32 assetId) external view assetExists(assetId) returns (uint256) {
        return prices[assetId];
    }

    /// @notice Get price data for a registered asset
    /// @param assetId The asset identifier
    /// @return price The price in 1e18 format
    /// @return updatedAt The timestamp of the last update
    function getPriceData(bytes32 assetId) external view assetExists(assetId) returns (uint256 price, uint256 updatedAt) {
        return (prices[assetId], lastUpdated[assetId]);
    }

    /// @notice Check if an asset is registered
    /// @param assetId The asset identifier
    /// @return True if the asset is registered
    function isAssetRegistered(bytes32 assetId) external view returns (bool) {
        return registeredAssets[assetId];
    }

    // --- Ownership ---

    /// @notice Disabled: renouncing would permanently remove the oracle's only price writer.
    function renounceOwnership() public pure override {
        revert("Oracle: renounce disabled");
    }
}
