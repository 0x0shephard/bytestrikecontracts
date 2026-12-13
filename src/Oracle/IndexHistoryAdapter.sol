// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IOracleAvailability, IOracleOutage, IOracleHistory, IOracleIndexCumulative} from "../Interfaces/IOracle.sol";

/// @dev The running totals a CuOracle or MultiAssetOracle keeps per asset and staleness bound (IndexTotals).
interface IIndexTotals {
    function indexCumulative(bytes32 assetId, uint256 bound, uint256 t)
        external
        view
        returns (uint256, uint256, uint256, uint256, uint256, uint256);
}

/// @title IndexHistoryAdapter
/// @notice Shared outage and history reporting of the index adapters (CuOracleAdapter,
///         MultiAssetOracleAdapter). The underlying oracle lists every price it published with the
///         moment it reached readers and the moment it is stamped with; the adapter's staleness bound
///         turns each into the span in which getPrice() returned it.
/// @dev Outages are read from that list, not from the last two price stamps, so later updates never
///      erase an outage and a price that was already stale when it arrived never counts as readable.
abstract contract IndexHistoryAdapter is IOracleAvailability, IOracleOutage, IOracleHistory, IOracleIndexCumulative {
    /// @notice Most updates lastPriceOutage walks back through. Funding settlement does not read the
    ///         list: it reads the running totals the oracle keeps for this adapter's bound
    ///         (IOracleIndexCumulative), so it does not depend on it.
    uint256 public constant OUTAGE_LOOKBACK = 32;

    /// @dev The adapter's staleness bound (0: none).
    function _staleAfter() internal view virtual returns (uint256);

    /// @dev How many updates the underlying oracle lists for the adapter's asset.
    function _historyCount() internal view virtual returns (uint256);

    /// @dev Update `i` of the adapter's asset: when it reached readers, its price and its stamp.
    function _historyAt(uint256 i) internal view virtual returns (uint256 at, uint256 price, uint256 stampedAt);

    /// @dev The underlying oracle and the adapter's asset, whose totals indexCumulative reads.
    function _totalsSource() internal view virtual returns (address source, bytes32 asset);

    /// @inheritdoc IOracleIndexCumulative
    /// @dev The underlying oracle's totals for this adapter's asset under its maxAge. gen is 0 until the
    ///      oracle's owner tracks that bound (IndexTotals.trackStaleBound).
    function indexCumulative(uint256 t)
        external
        view
        override
        returns (uint256, uint256, uint256, uint256, uint256, uint256)
    {
        (address source, bytes32 asset) = _totalsSource();
        return IIndexTotals(source).indexCumulative(asset, _staleAfter(), t);
    }

    /// @inheritdoc IOracleHistory
    function priceUpdateCount() external view override returns (uint256) {
        return _historyCount();
    }

    /// @inheritdoc IOracleHistory
    function priceUpdateAt(uint256 i) public view override returns (uint256 at, uint256 price, uint256 readableUntil) {
        uint256 stampedAt;
        (at, price, stampedAt) = _historyAt(i);
        uint256 bound = _staleAfter();
        readableUntil = bound == 0 || bound > type(uint256).max - stampedAt ? type(uint256).max : stampedAt + bound;
    }

    /// @notice The latest period in which getPrice was unreadable, read from the update list.
    /// @dev An update ends an outage when it was readable on arrival and no price was readable just
    ///      before it; the outage started at the last moment a price was readable: the readable end of
    ///      the latest update before it that was readable on arrival (a price that was stale when it
    ///      arrived never was). Every later update is walked past, so it cannot erase the outage.
    /// @return since Start of the period (0 when no price was readable before it within the walk).
    /// @return until When the price became readable again, type(uint256).max while it is unreadable
    ///         (also before the first price), 0 when no outage is found within OUTAGE_LOOKBACK updates
    ///         or without a staleness bound.
    function lastPriceOutage() public view override returns (uint256 since, uint256 until) {
        if (_staleAfter() == 0) return (0, 0);
        uint256 n = _historyCount();
        if (n == 0) return (0, type(uint256).max);
        uint256 stop = n > OUTAGE_LOOKBACK ? n - OUTAGE_LOOKBACK : 0;
        (uint256 at,, uint256 readableUntil) = priceUpdateAt(n - 1);
        if (readableUntil < block.timestamp) {
            return (_lastReadable(n - 1, type(uint256).max, stop), type(uint256).max);
        }
        for (uint256 k = n - 1; k > stop; k--) {
            (uint256 prevAt,, uint256 prevReadableUntil) = priceUpdateAt(k - 1);
            if (readableUntil >= at && prevReadableUntil < at) return (_lastReadable(k - 1, at, stop), at);
            (at, readableUntil) = (prevAt, prevReadableUntil);
        }
        return (0, 0);
    }

    /// @notice When getPrice stopped being readable: the start of the current outage, 0 while the
    ///         price is readable, without a staleness bound, or when no price was readable before.
    /// @dev The symbol is ignored, as in getPrice(string).
    function priceUnavailableSince(string memory) external view override returns (uint256) {
        (uint256 since, uint256 until) = lastPriceOutage();
        return until == type(uint256).max ? since : 0;
    }

    /// @dev The last moment a price was readable at or before update `j`'s span: its readable end,
    ///      capped at `nextAt` (when the next update replaced it), or, when it was stale on arrival,
    ///      that of the update before it. 0 when no update back to `stop` was readable on arrival.
    function _lastReadable(uint256 j, uint256 nextAt, uint256 stop) internal view returns (uint256) {
        while (true) {
            (uint256 at,, uint256 readableUntil) = priceUpdateAt(j);
            if (readableUntil >= at) return readableUntil < nextAt ? readableUntil : nextAt;
            if (j == stop) return 0;
            nextAt = at;
            j--;
        }
        return 0;
    }
}
