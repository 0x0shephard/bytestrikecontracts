// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IOracle} from "../Interfaces/IOracle.sol";
import {IndexHistoryAdapter} from "./IndexHistoryAdapter.sol";
import {CuOracle} from "./CuOracle.sol";

/// @title CuOracleAdapter
/// @notice Wraps the commit/reveal CuOracle so it can be plugged anywhere an `IOracle` is required.
/// @dev Performs basic sanity checks (asset support, non-zero price, optional staleness guard).
contract CuOracleAdapter is IOracle, IndexHistoryAdapter {
    error CuOracleAdapter_OracleZeroAddress();
    error CuOracleAdapter_AssetIdZero();
    error CuOracleAdapter_PriceZero();
    error CuOracleAdapter_PriceStale();

    /// @notice Underlying commit/reveal oracle.
    CuOracle public immutable cuOracle;

    /// @notice Asset identifier understood by the cuOracle instance.
    bytes32 public immutable assetId;

    /// @notice Maximum allowed age of price data in seconds. `0` disables the staleness check.
    uint256 public immutable maxAge;

    constructor(address _cuOracle, bytes32 _assetId, uint256 _maxAge) {
        if (_cuOracle == address(0)) revert CuOracleAdapter_OracleZeroAddress();
        if (_assetId == bytes32(0)) revert CuOracleAdapter_AssetIdZero();

        cuOracle = CuOracle(_cuOracle);
        assetId = _assetId;
        maxAge = _maxAge;
    }

    /// @inheritdoc IOracle
    function getPrice() public view override returns (uint256) {
        CuOracle.PriceData memory data = cuOracle.getLatestPrice(assetId);
        if (data.price == 0) revert CuOracleAdapter_PriceZero();
        if (maxAge != 0 && block.timestamp - data.lastUpdatedAt > maxAge) revert CuOracleAdapter_PriceStale();
        return data.price;
    }

    /// @inheritdoc IOracle
    function getPrice(string memory) external view override returns (uint256) {
        return getPrice();
    }

    /// @dev Outage and history reporting (IndexHistoryAdapter) read CuOracle's reveal list: a price
    ///      reaches readers at its reveal and is stamped with its commit time, so one revealed more
    ///      than maxAge after its commit was never readable.
    function _staleAfter() internal view override returns (uint256) {
        return maxAge;
    }

    function _totalsSource() internal view override returns (address, bytes32) {
        return (address(cuOracle), assetId);
    }

    function _historyCount() internal view override returns (uint256) {
        return cuOracle.priceUpdateCount(assetId);
    }

    function _historyAt(uint256 i) internal view override returns (uint256 at, uint256 price, uint256 stampedAt) {
        return cuOracle.priceUpdateAt(assetId, i);
    }
}
