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
    ///         During an unacknowledged Chainlink phase upgrade, this can be earlier than the first
    ///         unreadable instant (solo seconds on the unacknowledged phase are not credited).
    function priceUnavailableSince(string memory symbol) external view returns (uint256);
}

/// @notice Optional extension of a symbol oracle that can tell, from its feeds' round history and the
///         history of its own settings, when a price was readable in the past.
interface IOracleLiveTime {
    /// @notice Seconds of (`from`, `to`] in which getPrice(symbol) could be read. The count may stop
    ///         once it reaches `cap`. During an unacknowledged Chainlink phase upgrade, counts only
    ///         seconds in which BOTH phases were readable — which can be strictly fewer seconds than
    ///         `getPrice` was readable.
    function priceLiveSeconds(string memory symbol, uint256 from, uint256 to, uint256 cap)
        external
        view
        returns (uint256);
}

/// @notice Optional batch extension of IOracleLiveTime evaluating multiple non-overlapping intervals
///         under explicit price-round and uptime-round read budgets.
/// @dev Intervals MUST be strictly descending and non-overlapping: `starts[i] <= ends[i]` for every
///      `i`, and `ends[i] <= starts[i - 1]` for every `i > 0` (validated before clamping `ends[i]` to
///      `block.timestamp`).
interface IOracleLiveTimeBatch {
    function priceLiveSecondsBatch(
        string calldata symbol,
        uint256[] calldata starts,
        uint256[] calldata ends,
        uint256 cap,
        uint256 maxPriceReads,
        uint256 maxUptimeReads
    ) external view returns (uint256[] memory lives, bool exhausted);
}

/// @notice Index oracle extension a market's index oracle must implement (MarketRegistry refuses any
///         other): its retained published price history, oldest first (e.g. CuOracle omits superseded
///         reveals and retains only the last price published within a given timestamp second). Funding
///         prices each stretch since its last accrual at the index that was current in it and leaves
///         out every stretch in which the index could not be read. Because the publisher notifies the
///         vAMMs before each publish (IIndexSource), an accrual normally reads only the newest update.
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

/// @notice Index oracle extension a market's index oracle must implement (MarketRegistry refuses any
///         other): the contract that publishes its prices and the asset it publishes them under. Before
///         it makes a new price visible, that publisher calls IIndexPublishListener.onIndexPublish on
///         the market registry it names (`marketRegistry()`), which accrues the funding of every vAMM
///         reading the asset up to that moment at the price being replaced.
interface IIndexSource {
    /// @return publisher The contract whose publishes change getPrice() (the oracle itself when it
    ///         publishes directly).
    /// @return assetId The asset key it publishes under (bytes32(0) for a single-price oracle).
    function indexSource() external view returns (address publisher, bytes32 assetId);
}

/// @notice The market registry hook an index publisher calls before each publish.
interface IIndexPublishListener {
    /// @notice `msg.sender` is about to publish a new price of `assetId`: every vAMM reading it accrues
    ///         funding up to now at the current price first (or defers accrual, emitting
    ///         `FundingPublishDeferred`, if the quote-oracle read budget is exhausted).
    function onIndexPublish(bytes32 assetId) external;
}

/// @notice The market registry an index publisher notifies.
interface IIndexPublisher {
    function marketRegistry() external view returns (address);
}
