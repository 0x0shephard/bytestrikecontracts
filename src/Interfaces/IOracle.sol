// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IOracle {
    function getPrice() external view returns (uint256);
    function getPrice(string memory symbol) external view returns (uint256);
}

/// @notice Optional extension of a symbol oracle: when a symbol's price stopped being readable.
interface IOracleAvailability {
    /// @notice Timestamp from which getPrice(symbol) has been unreadable (stale round, sequencer down
    ///         or in its grace period), or 0 when the price is readable or that moment is unknown.
    function priceUnavailableSince(string memory symbol) external view returns (uint256);
}

/// @notice Optional extension of a symbol oracle that can tell, from its feeds' round history and the
///         history of its own settings, when a price was readable in the past.
interface IOracleLiveTime {
    /// @notice Seconds of (`from`, `to`] in which getPrice(symbol) could be read. The count may stop
    ///         once it reaches `cap`.
    function priceLiveSeconds(string memory symbol, uint256 from, uint256 to, uint256 cap)
        external
        view
        returns (uint256);
}

/// @notice Optional extension of an index oracle: the latest period in which getPrice() was unreadable.
interface IOracleOutage {
    /// @return since Start of the period (0 when unknown, or when the price was never readable before).
    /// @return until End of the period: the moment the price became readable again,
    ///         type(uint256).max while it still is unreadable, or 0 when no such period is known.
    function lastPriceOutage() external view returns (uint256 since, uint256 until);
}

/// @notice Optional extension of an index oracle: every price it published, oldest first. Funding
///         settlement uses it to price each stretch since the last settlement at the index that was
///         current in it, and to leave out every stretch in which the index could not be read.
interface IOracleHistory {
    /// @return How many updates the oracle lists for its price (0 for none).
    function priceUpdateCount() external view returns (uint256);

    /// @notice The update at position `i` (0 is the oldest). It is current from `at` until the next
    ///         update's `at`, and getPrice() returns it while block.timestamp <= `readableUntil`.
    /// @return at When the price became current for readers.
    /// @return price The price from then on.
    /// @return readableUntil The last moment getPrice() could return it (type(uint256).max without a
    ///         staleness bound); it may be earlier than `at` when the price was stale on arrival.
    function priceUpdateAt(uint256 i) external view returns (uint256 at, uint256 price, uint256 readableUntil);
}

/// @notice Optional extension of an index oracle: running totals of the seconds in which getPrice() was
///         readable and of the price over them, kept up to date on every publish. Funding settlement
///         reads them once per accrual and takes the difference from its last reading, so its cost does
///         not depend on how many updates the interval holds, and no second in which the index could
///         not be read is ever counted.
interface IOracleIndexCumulative {
    /// @notice The totals at time max(`t`, `since`).
    /// @return gen Identifies the run of totals; two readings are only comparable when their gen is the
    ///         same. 0 when the oracle keeps no totals for this price: only the current price is known.
    /// @return since When the current price became current for readers (0 before the first price).
    ///         The totals cannot be read for a moment before it.
    /// @return readableUntil The last moment getPrice() can return the current price (it may be before
    ///         `since` when the price was stale on arrival).
    /// @return price The current price.
    /// @return liveSeconds Readable seconds since the totals started (0 when gen is 0).
    /// @return priceSeconds Sum of the price (1e18) over those seconds (0 when gen is 0).
    function indexCumulative(uint256 t)
        external
        view
        returns (
            uint256 gen,
            uint256 since,
            uint256 readableUntil,
            uint256 price,
            uint256 liveSeconds,
            uint256 priceSeconds
        );
}
