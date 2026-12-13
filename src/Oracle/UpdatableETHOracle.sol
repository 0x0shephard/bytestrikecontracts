// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IOracle, IOracleHistory, IIndexSource, IIndexPublishListener} from "../Interfaces/IOracle.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {HandoverOwnable} from "../Libraries/HandoverOwnable.sol";

/// @dev The registry's view of whether one of its markets reads this oracle.
interface IMarketRegistryIndexUse {
    function isOracleAssetRead(address source, bytes32 assetId) external view returns (bool);
}

/**
 * @title UpdatableETHOracle
 * @notice Simple oracle that returns ETH index price with owner update capability
 * @dev Ownership moves in two steps (Ownable2Step) and cannot be renounced: the owner is the only
 *      price writer. It publishes its own price (IIndexSource, asset bytes32(0)) and notifies its
 *      market registry before every update, so the markets reading it accrue funding at the price
 *      being replaced. While a transfer is pending the outgoing owner can neither publish nor change
 *      anything (HandoverOwnable).
 */
contract UpdatableETHOracle is IOracle, IOracleHistory, IIndexSource, HandoverOwnable {
    error InvalidPrice();
    error InvalidAddress();
    error MarketRegistryInUse();

    uint256 public ethPrice; // Price in 1e18 format

    /// @notice The MarketRegistry whose markets read this oracle. MarketRegistry only lists it when this
    ///         names that registry, and updatePrice calls the registry's publish hook first.
    address public marketRegistry;

    /// @dev One price the oracle was set to, and when.
    struct PriceUpdate {
        uint256 price;
        uint64 at;
    }
    /// @dev Every price the oracle was set to, oldest first, so funding settlement can price each
    ///      stretch since its last accrual at the price that was current in it.
    PriceUpdate[] internal _priceUpdates;

    event PriceUpdated(uint256 indexed newPrice, uint256 timestamp);
    event MarketRegistrySet(address indexed marketRegistry);

    constructor(uint256 _initialPrice) Ownable(msg.sender) {
        if (_initialPrice == 0) revert InvalidPrice();
        ethPrice = _initialPrice;
        _recordPriceUpdate(_initialPrice);
        emit PriceUpdated(_initialPrice, block.timestamp);
    }

    /// @inheritdoc IOracle
    function getPrice() external view override returns (uint256) {
        return ethPrice;
    }

    /// @inheritdoc IOracle
    function getPrice(string memory) external view override returns (uint256) {
        return ethPrice;
    }

    /// @notice Names the MarketRegistry whose markets read this oracle. It cannot be replaced while one
    ///         of the current registry's markets reads it: that market would stop being notified.
    function setMarketRegistry(address _marketRegistry) external onlyActiveOwner {
        if (_marketRegistry == address(0)) revert InvalidAddress();
        address current = marketRegistry;
        if (
            current != address(0) && current != _marketRegistry
                && IMarketRegistryIndexUse(current).isOracleAssetRead(address(this), bytes32(0))
        ) revert MarketRegistryInUse();
        marketRegistry = _marketRegistry;
        emit MarketRegistrySet(_marketRegistry);
    }

    /// @notice Update the ETH price (owner only)
    /// @param _newPrice New price in 1e18 format (e.g., 3.79e18 for $3.79)
    function updatePrice(uint256 _newPrice) external onlyActiveOwner {
        if (_newPrice == 0) revert InvalidPrice();
        // The markets reading this oracle accrue funding up to now at the price being replaced
        address registry = marketRegistry;
        if (registry != address(0)) IIndexPublishListener(registry).onIndexPublish(bytes32(0));
        ethPrice = _newPrice;
        _recordPriceUpdate(_newPrice);
        emit PriceUpdated(_newPrice, block.timestamp);
    }

    /// @inheritdoc IIndexSource
    function indexSource() external view override returns (address publisher, bytes32 assetId) {
        return (address(this), bytes32(0));
    }

    /// @inheritdoc IOracleHistory
    function priceUpdateCount() external view override returns (uint256) {
        return _priceUpdates.length;
    }

    /// @inheritdoc IOracleHistory
    /// @dev The price has no staleness bound, so it stays readable until the next update.
    function priceUpdateAt(uint256 i) external view override returns (uint256 at, uint256 price, uint256 readableUntil) {
        PriceUpdate storage u = _priceUpdates[i];
        return (u.at, u.price, type(uint256).max);
    }

    /// @dev Lists a price. A second one in the same second replaces the first, which no reader could
    ///      see, so each listed price was current from its own second on.
    function _recordPriceUpdate(uint256 price) internal {
        uint256 n = _priceUpdates.length;
        if (n > 0 && _priceUpdates[n - 1].at == block.timestamp) {
            _priceUpdates[n - 1].price = price;
        } else {
            _priceUpdates.push(PriceUpdate(price, uint64(block.timestamp)));
        }
    }

    /// @notice Disabled: renouncing would permanently remove the oracle's only price writer.
    function renounceOwnership() public pure override {
        revert("Oracle: renounce disabled");
    }
}
