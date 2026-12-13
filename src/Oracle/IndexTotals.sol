// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IndexCumulative} from "../Libraries/IndexCumulative.sol";

/// @title IndexTotals
/// @notice Running totals of readable seconds and price-seconds that a multi-asset index oracle
///         (CuOracle, MultiAssetOracle) keeps per asset for each staleness bound its adapters use.
/// @dev Whether a price is readable depends on the adapter's maxAge, which the oracle does not know when
///      it publishes. The owner therefore names the bounds to keep totals for (trackStaleBound); each
///      publish then updates the totals of every tracked bound of its asset, at most MAX_TRACKED_BOUNDS
///      of them. An adapter whose bound is not tracked only reports its current price, and funding
///      settlement then counts no second before that price's arrival, so a missing bound can only
///      under-charge funding, never charge an outage.
abstract contract IndexTotals {
    using IndexCumulative for IndexCumulative.Accumulator;

    /// @notice Most staleness bounds tracked per asset (bounds the publish cost).
    uint256 public constant MAX_TRACKED_BOUNDS = 4;

    error BoundAlreadyTracked();
    error BoundNotTracked();
    error TooManyBounds();
    error AssetNotTracked();

    event StaleBoundTracked(bytes32 indexed assetId, uint256 bound, uint256 gen);
    event StaleBoundUntracked(bytes32 indexed assetId, uint256 bound);

    /// @dev The tracked bounds of each asset.
    mapping(bytes32 => uint256[]) internal _trackedBounds;
    /// @dev The totals of each asset under each tracked bound.
    mapping(bytes32 => mapping(uint256 => IndexCumulative.Accumulator)) internal _totals;
    /// @dev Last generation handed out; every (re)start of totals takes a new one.
    uint64 internal _totalsGen;

    /// @dev Whether `assetId` is registered, and its current price: when it reached readers (0 when it
    ///      has none yet), the price and the moment it is stamped with.
    function _latestPrice(bytes32 assetId)
        internal
        view
        virtual
        returns (bool registered, uint256 at, uint256 price, uint256 stampedAt);

    /// @dev Reverts unless the caller may change the tracked bounds.
    function _authorizeTotals() internal view virtual;

    /// @notice Starts keeping totals for `assetId` under the staleness bound `bound` (an adapter's
    ///         maxAge; 0 for an adapter without one), from the asset's current price on.
    function trackStaleBound(bytes32 assetId, uint256 bound) external {
        _authorizeTotals();
        (bool registered, uint256 at, uint256 price, uint256 stampedAt) = _latestPrice(assetId);
        if (!registered) revert AssetNotTracked();
        IndexCumulative.Accumulator storage a = _totals[assetId][bound];
        if (a.gen != 0) revert BoundAlreadyTracked();
        uint256[] storage bounds = _trackedBounds[assetId];
        if (bounds.length >= MAX_TRACKED_BOUNDS) revert TooManyBounds();
        bounds.push(bound);
        uint64 gen = ++_totalsGen;
        a.restart(gen, at, price, at == 0 ? 0 : IndexCumulative.readableEnd(stampedAt, bound));
        emit StaleBoundTracked(assetId, bound, gen);
    }

    /// @notice Stops keeping totals for `assetId` under `bound`. Funding settlement of a market reading
    ///         it then only counts the seconds after the latest price's arrival.
    function untrackStaleBound(bytes32 assetId, uint256 bound) external {
        _authorizeTotals();
        uint256[] storage bounds = _trackedBounds[assetId];
        uint256 n = bounds.length;
        for (uint256 i = 0; i < n; i++) {
            if (bounds[i] == bound) {
                bounds[i] = bounds[n - 1];
                bounds.pop();
                delete _totals[assetId][bound];
                emit StaleBoundUntracked(assetId, bound);
                return;
            }
        }
        revert BoundNotTracked();
    }

    /// @notice The staleness bounds `assetId` keeps totals for.
    function trackedStaleBounds(bytes32 assetId) external view returns (uint256[] memory) {
        return _trackedBounds[assetId];
    }

    /// @notice The totals of `assetId` under `bound` at max(`t`, the current price's arrival); see
    ///         IOracleIndexCumulative. For an untracked bound, gen is 0 and only the current price is
    ///         reported.
    function indexCumulative(bytes32 assetId, uint256 bound, uint256 t)
        external
        view
        returns (
            uint256 gen,
            uint256 since,
            uint256 readableUntil,
            uint256 price,
            uint256 liveSeconds,
            uint256 priceSeconds
        )
    {
        IndexCumulative.Accumulator storage a = _totals[assetId][bound];
        if (a.gen != 0) return a.read(t);
        (bool registered, uint256 at, uint256 p, uint256 stampedAt) = _latestPrice(assetId);
        if (registered && at != 0) return (0, at, IndexCumulative.readableEnd(stampedAt, bound), p, 0, 0);
    }

    /// @dev Books a new price of `assetId`, stamped at `stampedAt`, into every tracked bound's totals.
    function _publishTotals(bytes32 assetId, uint256 price, uint256 stampedAt) internal {
        uint256[] storage bounds = _trackedBounds[assetId];
        uint256 n = bounds.length;
        for (uint256 i = 0; i < n; i++) {
            uint256 bound = bounds[i];
            _totals[assetId][bound].publish(price, IndexCumulative.readableEnd(stampedAt, bound));
        }
    }

    /// @dev Restarts every tracked bound's totals of `assetId` with no price (asset removed): readings
    ///         taken before are no longer comparable.
    function _restartTotals(bytes32 assetId) internal {
        uint256[] storage bounds = _trackedBounds[assetId];
        uint256 n = bounds.length;
        for (uint256 i = 0; i < n; i++) {
            _totals[assetId][bounds[i]].restart(++_totalsGen, 0, 0, 0);
        }
    }
}
