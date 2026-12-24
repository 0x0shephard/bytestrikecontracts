// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IOracle, IOracleHistory, IIndexSource, IIndexPublishListener} from "../Interfaces/IOracle.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {HandoverOwnable} from "../Libraries/HandoverOwnable.sol";

/// @dev The registry's view of whether one of its markets reads this oracle.
interface IMarketRegistryIndexUse {
    function isOracleAssetRead(address source, bytes32 assetId) external view returns (bool);
}

/**
 * @title UpdatableETHOracle
 * @notice Simple oracle that returns ETH index price with owner update capability
 * @dev Ownership moves in two steps (Ownable2Step) and cannot be renounced. The price is written by
 *      the publisher (and by the owner while its levers are live). It publishes its own price
 *      (IIndexSource, asset bytes32(0)) and notifies its market registry before every update, so the
 *      markets reading it accrue funding at the price being replaced. A transfer starts only once a
 *      publisher other than the owner is named (PublisherIsOwner), and the publisher cannot be changed
 *      while it is pending or cooling down, so in that window the outgoing owner can neither publish nor
 *      change anything (HandoverOwnable), and the publisher keeps publishing.
 *      Every price stays readable for maxAge after it is published (fixed when it is published, so a
 *      later setMaxAge never reclassifies the past): getPrice reverts (PriceStale) once the latest price
 *      is older, and the history (priceUpdateAt) reports the same bound, so funding settlement never
 *      charges the time after a price went stale and liquidations never run on a frozen index.
 */
contract UpdatableETHOracle is IOracle, IOracleHistory, IIndexSource, HandoverOwnable {
    error InvalidPrice();
    error InvalidAddress();
    error MarketRegistryInUse();
    error InvalidMaxAge();
    error PriceStale();
    /// @dev updatePrice landed after its deadline
    error DeadlineExpired();

    /// @notice Largest price that can be published (1e18 scale): 1e18 quote units per base unit. Keeps
    ///         price * size products in ClearingHouse's PnL and margin maths far inside 256 bits.
    uint256 public constant MAX_PRICE = 1e36;

    /// @notice maxAge an oracle starts with
    uint256 public constant DEFAULT_MAX_AGE = 1 hours;

    uint256 public ethPrice; // Price in 1e18 format
    /// @notice How long a price stays readable after it is published. Applies to prices published after
    ///         it is set; each listed price keeps the bound it was published with.
    uint256 public maxAge;

    /// @notice The MarketRegistry whose markets read this oracle. MarketRegistry only lists it when this
    ///         names that registry, and updatePrice calls the registry's publish hook first.
    address public marketRegistry;

    /// @dev One price the oracle was set to, when, and until when it stays readable.
    struct PriceUpdate {
        uint256 price;
        uint64 at;
        uint256 readableUntil;
    }
    /// @dev Every price the oracle was set to, oldest first, so funding settlement can price each
    ///      stretch since its last accrual at the price that was current in it.
    PriceUpdate[] internal _priceUpdates;

    event PriceUpdated(uint256 indexed newPrice, uint256 timestamp);
    event MarketRegistrySet(address indexed marketRegistry);
    event MaxAgeSet(uint256 maxAge);

    constructor(uint256 _initialPrice) Ownable(msg.sender) {
        if (_initialPrice == 0 || _initialPrice > MAX_PRICE) revert InvalidPrice();
        publisher = msg.sender;
        emit PublisherSet(msg.sender);
        maxAge = DEFAULT_MAX_AGE;
        emit MaxAgeSet(DEFAULT_MAX_AGE);
        ethPrice = _initialPrice;
        _recordPriceUpdate(_initialPrice);
        emit PriceUpdated(_initialPrice, block.timestamp);
    }

    /// @notice The price publisher, besides the owner. Its rights are not owner levers: it keeps
    ///         publishing while an ownership transfer is pending or cooling down, so a handover (or a
    ///         mistyped one) never stops prices, while the outgoing owner cannot publish in that window:
    ///         its own owner right to publish is frozen, and a transfer cannot start while the owner is
    ///         also the publisher (PublisherIsOwner). Starts as the deployer; the owner replaces it with
    ///         setPublisher before handing over.
    address public publisher;

    event PublisherSet(address indexed publisher);
    error NotPublisher();
    error PublisherIsOwner();

    /// @dev The publisher, or the owner while its levers are live
    modifier onlyPublisher() {
        if (msg.sender != publisher && msg.sender != _activeOwner()) revert NotPublisher();
        _;
    }

    /// @dev A handover freezes the owner's own publishing, so a publisher other than the owner must be
    ///      named first. An owner that is also the publisher (the deployer default) would keep publishing
    ///      through the window as the publisher, so a transfer from it is refused too (PublisherIsOwner),
    ///      as CuOracle refuses to transfer from an owner holding the publisher role. Unlike CuOracle, the
    ///      publisher may accept ownership; it then cannot hand the oracle on until it names another
    ///      publisher, which it can do only once no transfer is pending or cooling down.
    function _requirePublishingSurvivesHandover() internal view override {
        address p = publisher;
        if (p == address(0)) revert NotPublisher();
        if (p == owner()) revert PublisherIsOwner();
    }

    /// @notice Names the price publisher (zero: the owner alone)
    function setPublisher(address _publisher) external onlyActiveOwner {
        publisher = _publisher;
        emit PublisherSet(_publisher);
    }

    /// @notice Sets how long prices published from now on stay readable. Prices already listed keep their
    ///         bound; publish a fresh price to apply the new one.
    function setMaxAge(uint256 _maxAge) external onlyActiveOwner {
        if (_maxAge == 0) revert InvalidMaxAge();
        maxAge = _maxAge;
        emit MaxAgeSet(_maxAge);
    }

    /// @inheritdoc IOracle
    /// @dev Reverts with PriceStale once the latest price is past its readableUntil
    function getPrice() public view override returns (uint256) {
        if (block.timestamp > _priceUpdates[_priceUpdates.length - 1].readableUntil) revert PriceStale();
        return ethPrice;
    }

    /// @inheritdoc IOracle
    function getPrice(string memory) external view override returns (uint256) {
        return getPrice();
    }

    /// @notice Names the MarketRegistry whose markets read this oracle. It cannot be replaced while one
    ///         of the current registry's markets reads it: that market would stop being notified.
    function setMarketRegistry(address _marketRegistry) external onlyActiveOwner {
        if (_marketRegistry == address(0)) revert InvalidAddress();
        address current = marketRegistry;
        if (
            current != address(0) && current != _marketRegistry
                && IMarketRegistryIndexUse(current).isOracleAssetRead(address(this), bytes32(0))
        ) revert MarketRegistryInUse();
        marketRegistry = _marketRegistry;
        emit MarketRegistrySet(_marketRegistry);
    }

    /// @notice Update the ETH price (publisher, or the owner while its levers are live)
    /// @dev The price is stamped with the block it lands in, so a transaction held back (mempool
    ///      congestion, a sequencer outage) would publish an old observation as fresh: it reverts once
    ///      `deadline` has passed. Set it a short time after the observation.
    /// @param _newPrice New price in 1e18 format (e.g., 3.79e18 for $3.79)
    /// @param deadline Last timestamp at which the update may land
    function updatePrice(uint256 _newPrice, uint256 deadline) external onlyPublisher {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (_newPrice == 0 || _newPrice > MAX_PRICE) revert InvalidPrice();
        // The markets reading this oracle accrue funding up to now at the price being replaced
        address registry = marketRegistry;
        if (registry != address(0)) IIndexPublishListener(registry).onIndexPublish(bytes32(0));
        ethPrice = _newPrice;
        _recordPriceUpdate(_newPrice);
        emit PriceUpdated(_newPrice, block.timestamp);
    }

    /// @inheritdoc IIndexSource
    function indexSource() external view override returns (address source, bytes32 assetId) {
        return (address(this), bytes32(0));
    }

    /// @inheritdoc IOracleHistory
    function priceUpdateCount() external view override returns (uint256) {
        return _priceUpdates.length;
    }

    /// @inheritdoc IOracleHistory
    /// @dev Each price stays readable until maxAge after it was published (as maxAge stood then)
    function priceUpdateAt(uint256 i) external view override returns (uint256 at, uint256 price, uint256 readableUntil) {
        PriceUpdate storage u = _priceUpdates[i];
        return (u.at, u.price, u.readableUntil);
    }

    /// @dev Lists a price with the bound it stays readable until (now + maxAge). A second one in the same
    ///      second replaces the first, which no reader could see, so each listed price was current from
    ///      its own second on.
    function _recordPriceUpdate(uint256 price) internal {
        uint256 bound = maxAge;
        uint256 readableUntil = bound > type(uint256).max - block.timestamp ? type(uint256).max : block.timestamp + bound;
        uint256 n = _priceUpdates.length;
        if (n > 0 && _priceUpdates[n - 1].at == block.timestamp) {
            _priceUpdates[n - 1].price = price;
            _priceUpdates[n - 1].readableUntil = readableUntil;
        } else {
            _priceUpdates.push(PriceUpdate(price, uint64(block.timestamp), readableUntil));
        }
    }

    /// @notice Disabled: renouncing would permanently remove the oracle's administrator.
    function renounceOwnership() public pure override {
        revert("Oracle: renounce disabled");
    }
}
