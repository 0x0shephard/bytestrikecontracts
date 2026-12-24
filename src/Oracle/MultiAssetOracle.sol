// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {HandoverOwnable} from "../Libraries/HandoverOwnable.sol";
import {IIndexPublishListener} from "../Interfaces/IOracle.sol";

/// @dev MarketRegistry's view of which oracle assets its markets read.
interface IMarketRegistryAssetUse {
    function isOracleAssetRead(address source, bytes32 assetId) external view returns (bool);
}

/**
 * @title MultiAssetOracle
 * @notice Simple oracle that stores index prices for multiple assets with owner update capability
 * @dev Each asset is identified by a bytes32 assetId. Prices are stored in 1e18 format.
 *      Ownership moves in two steps (Ownable2Step) and cannot be renounced. Prices are written by the
 *      publisher (and by the owner while its levers are live). A transfer starts only once a publisher
 *      other than the owner is named (PublisherIsOwner), and the publisher cannot be changed while it is
 *      pending or cooling down, so in that window the outgoing owner can neither publish nor change
 *      anything (HandoverOwnable), and the publisher keeps publishing, so a handover never leaves the
 *      index stale.
 */
contract MultiAssetOracle is HandoverOwnable {
    // --- Errors ---
    error InvalidPrice();
    error InvalidAssetId();
    error AssetNotRegistered();
    error AssetAlreadyRegistered();
    error InvalidAddress();
    error MarketRegistryNotSet();
    error MarketRegistryInUse();
    error AssetInUse();
    error DeadlineExpired();

    /// @notice Largest publishable price (1e18 scale), keeping downstream funding and notional products overflow-safe.
    uint256 public constant MAX_PRICE = type(uint128).max;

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
    /// @dev Retained price history of an asset, oldest first — retaining only the last price within
    ///      each timestamp second (same-second updates overwrite the current-second entry), so vAMM's
    ///      8-entry accrual cap counts distinct timestamp seconds with an update rather than raw update
    ///      calls. Funding settlement reads the index history from it through the adapters
    ///      (IOracleHistory).
    mapping(bytes32 => PriceUpdate[]) internal _priceUpdates;
    /// @dev Where the list of an asset's current registration starts: a removed asset's prices are skipped.
    mapping(bytes32 => uint256) internal _priceUpdatesFrom;

    /// @notice Mapping to track registered assets
    mapping(bytes32 => bool) public registeredAssets;

    /// @notice The MarketRegistry whose markets read this oracle through MultiAssetOracleAdapters.
    ///         MarketRegistry only lists such an adapter when this names it, and every price update
    ///         first calls its publish hook, so those markets accrue funding at the price being replaced.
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
    constructor() Ownable(msg.sender) {
        publisher = msg.sender;
        emit PublisherSet(msg.sender);
    }

    /// @notice The price publisher, besides the owner. Its rights are not owner levers: it keeps
    ///         publishing while an ownership transfer is pending or cooling down, so a handover (or a
    ///         mistyped one) never stops prices, while the outgoing owner cannot publish in that window:
    ///         its own owner right to publish is frozen, and a transfer cannot start while the owner is
    ///         also the publisher (PublisherIsOwner). Starts as the deployer; the owner replaces it with
    ///         setPublisher before handing over.
    address public publisher;

    event PublisherSet(address indexed publisher);
    error NotPublisher();
    error PublisherIsOwner();

    /// @dev The publisher, or the owner while its levers are live
    modifier onlyPublisher() {
        if (msg.sender != publisher && msg.sender != _activeOwner()) revert NotPublisher();
        _;
    }

    /// @dev A handover freezes the owner's own publishing, so a publisher other than the owner must be
    ///      named first. An owner that is also the publisher (the deployer default) would keep publishing
    ///      through the window as the publisher, so a transfer from it is refused too (PublisherIsOwner),
    ///      as CuOracle refuses to transfer from an owner holding the publisher role. Unlike CuOracle, the
    ///      publisher may accept ownership; it then cannot hand the oracle on until it names another
    ///      publisher, which it can do only once no transfer is pending or cooling down.
    function _requireHandoverReady() internal view override {
        address p = publisher;
        if (p == address(0)) revert NotPublisher();
        if (p == owner()) revert PublisherIsOwner();
    }

    /// @notice Names the price publisher (zero: the owner alone)
    function setPublisher(address _publisher) external onlyActiveOwner {
        publisher = _publisher;
        emit PublisherSet(_publisher);
    }


    // --- Asset Management ---

    /// @notice Register a new asset with an initial price
    /// @param assetId The unique identifier for the asset (e.g., keccak256("H100_HOURLY"))
    /// @param initialPrice The initial price in 1e18 format
    function registerAsset(bytes32 assetId, uint256 initialPrice) external onlyActiveOwner {
        if (assetId == bytes32(0)) revert InvalidAssetId();
        if (registeredAssets[assetId]) revert AssetAlreadyRegistered();
        if (initialPrice == 0 || initialPrice > MAX_PRICE) revert InvalidPrice();

        registeredAssets[assetId] = true;
        prices[assetId] = initialPrice;
        lastUpdated[assetId] = block.timestamp;
        _recordPriceUpdate(assetId, initialPrice);

        emit AssetRegistered(assetId, initialPrice);
        emit PriceUpdated(assetId, initialPrice, block.timestamp);
    }

    /// @notice Names the MarketRegistry whose markets read this oracle. It cannot be replaced while
    ///         one of its markets still reads this oracle through an adapter, so a swap cannot hide a
    ///         read from removeAsset.
    /// @param _marketRegistry The registry
    function setMarketRegistry(address _marketRegistry) external onlyActiveOwner {
        if (_marketRegistry == address(0)) revert InvalidAddress();
        address current = marketRegistry;
        if (
            current != address(0) && current != _marketRegistry
                && IMarketRegistryAssetUse(current).isOracleAssetRead(address(this), bytes32(0))
        ) revert MarketRegistryInUse();
        // I-4: verify the new address implements the MarketRegistry interface before binding
        IMarketRegistryAssetUse(_marketRegistry).isOracleAssetRead(address(this), bytes32(0));
        marketRegistry = _marketRegistry;
        emit MarketRegistrySet(_marketRegistry);
    }

    /// @notice Remove an asset from the oracle. Reverts while the market registry is not set, or while
    ///         one of its markets' adapters reads the asset: its closes and liquidations would revert
    ///         until the asset was restored.
    /// @param assetId The asset identifier to remove
    function removeAsset(bytes32 assetId) external onlyActiveOwner assetExists(assetId) {
        address registry = marketRegistry;
        if (registry == address(0)) revert MarketRegistryNotSet();
        if (IMarketRegistryAssetUse(registry).isOracleAssetRead(address(this), assetId)) revert AssetInUse();
        delete registeredAssets[assetId];
        delete prices[assetId];
        delete lastUpdated[assetId];
        _priceUpdatesFrom[assetId] = _priceUpdates[assetId].length;

        emit AssetRemoved(assetId);
    }

    // --- Price Updates ---

    /// @notice Update the price for a registered asset (publisher, or the owner while its levers are live)
    /// @param assetId The asset identifier
    /// @param newPrice New price in 1e18 format (e.g., 3.79e18 for $3.79)
    /// @param deadline Latest block.timestamp at which this publication may land
    function updatePrice(bytes32 assetId, uint256 newPrice, uint256 deadline)
        external
        onlyPublisher
        assetExists(assetId)
    {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (newPrice == 0 || newPrice > MAX_PRICE) revert InvalidPrice();

        _notifyPublish(assetId);
        prices[assetId] = newPrice;
        lastUpdated[assetId] = block.timestamp;
        _recordPriceUpdate(assetId, newPrice);

        emit PriceUpdated(assetId, newPrice, block.timestamp);
    }

    /// @notice Batch update prices for multiple assets
    /// @param assetIds Array of asset identifiers
    /// @param newPrices Array of new prices in 1e18 format
    /// @param deadline Latest block.timestamp at which this publication may land
    function batchUpdatePrices(bytes32[] calldata assetIds, uint256[] calldata newPrices, uint256 deadline)
        external
        onlyPublisher
    {
        if (block.timestamp > deadline) revert DeadlineExpired();
        require(assetIds.length == newPrices.length, "Length mismatch");

        for (uint256 i = 0; i < assetIds.length; i++) {
            bytes32 assetId = assetIds[i];
            uint256 newPrice = newPrices[i];

            if (!registeredAssets[assetId]) revert AssetNotRegistered();
            if (newPrice == 0 || newPrice > MAX_PRICE) revert InvalidPrice();

            _notifyPublish(assetId);
            prices[assetId] = newPrice;
            lastUpdated[assetId] = block.timestamp;
            _recordPriceUpdate(assetId, newPrice);

            emit PriceUpdated(assetId, newPrice, block.timestamp);
        }
    }

    /// @dev Lists a price. A second update in the same second (also within one batch) replaces the
    ///      history entry for subsequent funding intervals (live `getPrice()` serves whichever price was
    ///      current for each tx).
    function _recordPriceUpdate(bytes32 assetId, uint256 price) internal {
        PriceUpdate[] storage list = _priceUpdates[assetId];
        uint256 n = list.length;
        if (n > _priceUpdatesFrom[assetId] && list[n - 1].at == block.timestamp) {
            list[n - 1].price = price;
        } else {
            list.push(PriceUpdate(price, uint64(block.timestamp)));
        }
    }

    /// @dev Calls the market registry's publish hook (IIndexPublishListener) before a price of `assetId`
    ///      changes, so every vAMM reading it accrues funding at the price being replaced. A market is
    ///      only listed with an adapter whose oracle names its registry.
    function _notifyPublish(bytes32 assetId) internal {
        address registry = marketRegistry;
        if (registry != address(0)) IIndexPublishListener(registry).onIndexPublish(assetId);
    }

    // --- View Functions ---

    /// @notice How many retained history entries (distinct timestamp seconds with an update; same-second
    ///         updates overwrite the current-second entry, so vAMM's 8-entry accrual cap counts distinct
    ///         timestamp seconds rather than raw update calls) the asset's current registration has.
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

    /// @notice Disabled: renouncing would permanently remove the oracle's administrator.
    function renounceOwnership() public pure override {
        revert("Oracle: renounce disabled");
    }
}
