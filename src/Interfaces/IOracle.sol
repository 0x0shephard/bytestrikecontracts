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
