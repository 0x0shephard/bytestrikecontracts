// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IOracle, IOracleHistory, IIndexSource, IIndexPublishListener} from "../../src/Interfaces/IOracle.sol";

/// @notice Simple mock oracle that returns a configurable price.
/// @dev Returns prices in 1e18 format for testing purposes. As an index oracle it lists its prices
///      (IOracleHistory, no staleness bound; a zero price is never readable) and publishes itself
///      (IIndexSource, asset bytes32(0)). Once a registry is named (setMarketRegistry), setPrice
///      calls its publish hook first, as the production oracles do. Until then marketRegistry()
///      answers whoever asks, so any registry lists it, and its updates reach the vAMMs through
///      their history walk at the next accrual instead.
contract MockOracle is IOracle, IOracleHistory, IIndexSource {
    uint256 private _price;
    uint8 private _decimals;
    string private _symbol;
    mapping(string => uint256) private _symbolPrices;
    address private _registry;

    struct PriceUpdate {
        uint256 price;
        uint64 at;
    }

    PriceUpdate[] private _updates;

    event PriceUpdated(uint256 oldPrice, uint256 newPrice);

    constructor(uint256 initialPrice, uint8 decimals_) {
        _price = initialPrice;
        _decimals = decimals_;
        _updates.push(PriceUpdate(initialPrice, uint64(block.timestamp)));
    }

    function setMarketRegistry(address registry) external {
        _registry = registry;
    }

    function marketRegistry() external view returns (address) {
        return _registry == address(0) ? msg.sender : _registry;
    }

    function setPrice(uint256 newPrice) external {
        uint256 oldPrice = _price;
        if (_registry != address(0)) IIndexPublishListener(_registry).onIndexPublish(bytes32(0));
        _price = newPrice;
        uint256 n = _updates.length;
        if (n > 0 && _updates[n - 1].at == block.timestamp) {
            _updates[n - 1].price = newPrice;
        } else {
            _updates.push(PriceUpdate(newPrice, uint64(block.timestamp)));
        }
        emit PriceUpdated(oldPrice, newPrice);
    }

    function indexSource() external view returns (address, bytes32) {
        return (address(this), bytes32(0));
    }

    function priceUpdateCount() external view returns (uint256) {
        return _updates.length;
    }

    function priceUpdateAt(uint256 i) external view returns (uint256 at, uint256 price, uint256 readableUntil) {
        PriceUpdate storage u = _updates[i];
        return (u.at, u.price, u.price == 0 ? 0 : type(uint256).max);
    }

    function setSymbolPrice(string memory sym, uint256 price) external {
        _symbolPrices[sym] = price;
    }

    function getPrice() external view override returns (uint256) {
        return _price;
    }

    function getPrice(string memory sym) external view override returns (uint256) {
        uint256 p = _symbolPrices[sym];
        if (p != 0) return p;
        return _price;
    }

    function decimals() external view returns (uint8) {
        return _decimals;
    }

    function setSymbol(string memory symbol_) external {
        _symbol = symbol_;
    }

    function symbol() external view returns (string memory) {
        return _symbol;
    }
}
