// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title IndexCumulative
/// @notice Running totals an index oracle keeps for one staleness bound, updated on every publish: the
///         seconds in which its price was readable under that bound, and the sum of the price over those
///         seconds. A reader takes the difference of two readings, so the readable time and the average
///         price of any interval cost two reads, however many updates fell inside it.
/// @dev A price is readable from the moment it reaches readers (`at`) until the next one replaces it or
///      its stamp plus the bound passes (`readableUntil`), whichever comes first. A price that was already
///      stale when it arrived adds nothing. A second price in the same second replaces the first, which
///      no reader could see, and adds nothing either.
library IndexCumulative {
    struct Accumulator {
        /// @dev When the current price reached readers (0 before the first price).
        uint64 at;
        /// @dev The last moment the current price is readable under the bound.
        uint64 readableUntil;
        /// @dev Nonzero while the bound is tracked; a reading is only comparable with another of the
        ///      same generation.
        uint64 gen;
        /// @dev The current price.
        uint256 price;
        /// @dev Readable seconds up to `at`.
        uint256 liveSeconds;
        /// @dev Sum of the price over those seconds.
        uint256 priceSeconds;
    }

    /// @dev The last moment a price stamped at `stampedAt` is readable under `bound` (0: no bound).
    function readableEnd(uint256 stampedAt, uint256 bound) internal pure returns (uint256) {
        if (bound == 0 || bound >= type(uint64).max - stampedAt) return type(uint64).max;
        return stampedAt + bound;
    }

    /// @dev Books the seconds the current price was readable up to now, then makes `price` current.
    function publish(Accumulator storage a, uint256 price, uint256 readableUntil) internal {
        uint256 at = a.at;
        if (at != 0) {
            uint256 live = _live(at, a.readableUntil, block.timestamp);
            if (live != 0) {
                a.liveSeconds += live;
                a.priceSeconds += a.price * live;
            }
        }
        a.at = uint64(block.timestamp);
        a.readableUntil = uint64(readableUntil);
        a.price = price;
    }

    /// @dev Restarts the totals under a new generation, from the current price on (none when `at` is 0).
    function restart(Accumulator storage a, uint64 gen, uint256 at, uint256 price, uint256 readableUntil) internal {
        a.at = uint64(at);
        a.readableUntil = uint64(readableUntil);
        a.gen = gen;
        a.price = price;
        a.liveSeconds = 0;
        a.priceSeconds = 0;
    }

    /// @dev The totals at `t`, which must not be before `at` (the readings are only valid from the current
    ///      price on). See IOracleIndexCumulative.indexCumulative.
    function read(Accumulator storage a, uint256 t)
        internal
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
        since = a.at;
        readableUntil = a.readableUntil;
        gen = a.gen;
        price = a.price;
        liveSeconds = a.liveSeconds;
        priceSeconds = a.priceSeconds;
        if (since != 0 && t > since) {
            uint256 live = _live(since, readableUntil, t);
            liveSeconds += live;
            priceSeconds += price * live;
        }
    }

    /// @dev Seconds of (at, t] up to readableUntil.
    function _live(uint256 at, uint256 readableUntil, uint256 t) private pure returns (uint256) {
        uint256 end = readableUntil < t ? readableUntil : t;
        return end > at ? end - at : 0;
    }
}
