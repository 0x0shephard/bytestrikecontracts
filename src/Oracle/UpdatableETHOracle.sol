// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IOracle, IOracleHistory, IOracleIndexCumulative} from "../Interfaces/IOracle.sol";
import {IndexCumulative} from "../Libraries/IndexCumulative.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/**
 * @title UpdatableETHOracle
 * @notice Simple oracle that returns ETH index price with owner update capability
 * @dev Ownership moves in two steps (Ownable2Step) and cannot be renounced: the owner is the only
 *      price writer.
 */
contract UpdatableETHOracle is IOracle, IOracleHistory, IOracleIndexCumulative, Ownable2Step {
    using IndexCumulative for IndexCumulative.Accumulator;

    error InvalidPrice();

    uint256 public ethPrice; // Price in 1e18 format

    /// @dev One price the oracle was set to, and when.
    struct PriceUpdate {
        uint256 price;
        uint64 at;
    }
    /// @dev Every price the oracle was set to, oldest first, so funding settlement can price each
    ///      stretch since its last accrual at the price that was current in it.
    PriceUpdate[] internal _priceUpdates;
    /// @dev Running totals of the price over time (no staleness bound: it is always readable), so funding
    ///      settlement reads the average index of any interval in two reads.
    IndexCumulative.Accumulator internal _totals;

    event PriceUpdated(uint256 indexed newPrice, uint256 timestamp);

    constructor(uint256 _initialPrice) Ownable(msg.sender) {
        if (_initialPrice == 0) revert InvalidPrice();
        ethPrice = _initialPrice;
        _totals.restart(1, block.timestamp, _initialPrice, type(uint64).max);
        _recordPriceUpdate(_initialPrice);
        emit PriceUpdated(_initialPrice, block.timestamp);
    }

    /// @inheritdoc IOracle
    function getPrice() external view override returns (uint256) {
        return ethPrice;
    }

    /// @inheritdoc IOracle
    function getPrice(string memory) external view override returns (uint256) {
        return ethPrice;
    }

    /// @notice Update the ETH price (owner only)
    /// @param _newPrice New price in 1e18 format (e.g., 3.79e18 for $3.79)
    function updatePrice(uint256 _newPrice) external onlyOwner {
        if (_newPrice == 0) revert InvalidPrice();
        ethPrice = _newPrice;
        _totals.publish(_newPrice, type(uint64).max);
        _recordPriceUpdate(_newPrice);
        emit PriceUpdated(_newPrice, block.timestamp);
    }

    /// @inheritdoc IOracleHistory
    function priceUpdateCount() external view override returns (uint256) {
        return _priceUpdates.length;
    }

    /// @inheritdoc IOracleHistory
    /// @dev The price has no staleness bound, so it stays readable until the next update.
    function priceUpdateAt(uint256 i) external view override returns (uint256 at, uint256 price, uint256 readableUntil) {
        PriceUpdate storage u = _priceUpdates[i];
        return (u.at, u.price, type(uint256).max);
    }

    /// @inheritdoc IOracleIndexCumulative
    function indexCumulative(uint256 t)
        external
        view
        override
        returns (uint256, uint256, uint256, uint256, uint256, uint256)
    {
        return _totals.read(t);
    }

    /// @dev Lists a price. A second one in the same second replaces the first, which no reader could
    ///      see, so each listed price was current from its own second on.
    function _recordPriceUpdate(uint256 price) internal {
        uint256 n = _priceUpdates.length;
        if (n > 0 && _priceUpdates[n - 1].at == block.timestamp) {
            _priceUpdates[n - 1].price = price;
        } else {
            _priceUpdates.push(PriceUpdate(price, uint64(block.timestamp)));
        }
    }

    /// @notice Disabled: renouncing would permanently remove the oracle's only price writer.
    function renounceOwnership() public pure override {
        revert("Oracle: renounce disabled");
    }
}
