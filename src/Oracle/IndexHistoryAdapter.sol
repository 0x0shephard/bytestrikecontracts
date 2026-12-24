// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IOracleHistory, IIndexSource} from "../Interfaces/IOracle.sol";

/// @title IndexHistoryAdapter
/// @notice Shared history reporting of the index adapters (CuOracleAdapter, MultiAssetOracleAdapter).
///         The underlying oracle lists its retained published price history (e.g. CuOracle omits
///         superseded reveals and retains only the last price published within a given timestamp
///         second) with the moment each reached readers and the moment it is stamped with; the
///         adapter's staleness bound turns each into the span in which getPrice() returned it. The
///         underlying oracle is the publisher (IIndexSource): it notifies its market registry before
///         every non-superseded publish, so funding accrues up to that moment at the price being
///         replaced.
abstract contract IndexHistoryAdapter is IOracleHistory, IIndexSource {
    /// @dev The adapter's staleness bound (0: none).
    function _staleAfter() internal view virtual returns (uint256);

    /// @dev How many updates the underlying oracle lists for the adapter's asset.
    function _historyCount() internal view virtual returns (uint256);

    /// @dev Update `i` of the adapter's asset: when it reached readers, its price and its stamp.
    function _historyAt(uint256 i) internal view virtual returns (uint256 at, uint256 price, uint256 stampedAt);

    /// @dev The underlying oracle and the adapter's asset.
    function _source() internal view virtual returns (address publisher, bytes32 asset);

    /// @inheritdoc IIndexSource
    function indexSource() external view override returns (address publisher, bytes32 assetId) {
        return _source();
    }

    /// @inheritdoc IOracleHistory
    function priceUpdateCount() external view override returns (uint256) {
        return _historyCount();
    }

    /// @inheritdoc IOracleHistory
    /// @dev A price stamped more than the bound before it arrived (a late CuOracle reveal) has a
    ///      readableUntil before its arrival: it was never readable.
    function priceUpdateAt(uint256 i) public view override returns (uint256 at, uint256 price, uint256 readableUntil) {
        uint256 stampedAt;
        (at, price, stampedAt) = _historyAt(i);
        uint256 bound = _staleAfter();
        readableUntil = bound == 0 || bound > type(uint256).max - stampedAt ? type(uint256).max : stampedAt + bound;
    }
}
