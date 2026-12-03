// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IOracle, IOracleAvailability, IOracleOutage} from "../Interfaces/IOracle.sol";
import {CuOracle} from "./CuOracle.sol";

/// @title CuOracleAdapter
/// @notice Wraps the commit/reveal CuOracle so it can be plugged anywhere an `IOracle` is required.
/// @dev Performs basic sanity checks (asset support, non-zero price, optional staleness guard).
contract CuOracleAdapter is IOracle, IOracleAvailability, IOracleOutage {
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

    /// @notice When getPrice stopped being readable: lastUpdatedAt + maxAge once the price is stale,
    ///         0 while it is readable, without a staleness bound, or when no price was ever set.
    /// @dev Lets funding settlement accrue the live time before an index outage and skip only the
    ///      outage itself. The symbol is ignored, as in getPrice(string).
    function priceUnavailableSince(string memory) external view override returns (uint256) {
        if (maxAge == 0) return 0;
        CuOracle.PriceData memory data = cuOracle.getLatestPrice(assetId);
        if (data.price == 0) return 0;
        uint256 staleFrom = data.lastUpdatedAt + maxAge;
        return staleFrom < block.timestamp ? staleFrom : 0;
    }

    /// @notice The latest period in which getPrice was unreadable.
    /// @dev Lets funding settlement leave out an index outage that a new price has already ended:
    ///      the previous price went stale at its lastUpdatedAt + maxAge and the current one arrived
    ///      at its reveal (CuOracle.revealedAt), not at the commit time it is stamped with. A price
    ///      revealed more than maxAge after its commit was never readable, so the outage it arrived
    ///      in continues. Reverts on a CuOracle that does not record reveal times; callers then fall
    ///      back to priceUnavailableSince.
    /// @return since Start of the period (0 when unknown, or when no price was readable before it).
    /// @return until When the price became readable again, type(uint256).max while it is unreadable,
    ///         0 when no outage is known (also without a staleness bound).
    function lastPriceOutage() external view override returns (uint256 since, uint256 until) {
        if (maxAge == 0) return (0, 0);
        CuOracle.PriceData memory data = cuOracle.getLatestPrice(assetId);
        if (data.price == 0) return (0, type(uint256).max);
        uint256 revealed = cuOracle.revealedAt(assetId);
        uint256 previous = cuOracle.previousUpdatedAt(assetId);
        // Since when no price was readable at the reveal: the previous price's stale moment, the
        // reveal itself when it still was fresh, or unknown (0) when there was no previous price
        uint256 gapFrom = previous == 0 ? 0 : (previous + maxAge < revealed ? previous + maxAge : revealed);
        uint256 staleFrom = data.lastUpdatedAt + maxAge;
        if (staleFrom < block.timestamp) return (revealed > staleFrom ? gapFrom : staleFrom, type(uint256).max);
        if (gapFrom < revealed) return (gapFrom, revealed);
        return (0, 0);
    }
}
