// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {HandoverOwnable} from "../Libraries/HandoverOwnable.sol";
import {IIndexPublishListener} from "../Interfaces/IOracle.sol";

/// @dev MarketRegistry's freshness limit for a CuOracle: the smallest positive maxAge among the
///      registered markets' adapters that read it (0 when there is none).
interface ICuOracleFreshness {
    function minActiveMaxAge(address cuOracle) external view returns (uint256);

    function isOracleAssetRead(address source, bytes32 assetId) external view returns (bool);
}

/**
 * @title CuOracle
 * @author Sheep
 * @dev A simple price oracle that uses a commit-reveal scheme to prevent front-running (sandwich attacks).
 * A publisher first commits a hash of the price and a nonce, then reveals the price and nonce in a separate transaction.
 * Publishers can only move a price within maxPriceMoveBps of its last value and within maxPriceMoveBps of the
 * price the owner last revealed for the asset (its anchor), so chained publisher reveals cannot compound.
 * Publishers cannot set an asset's first price. Only an anchor setter (the active owner, and the anchor
 * publisher it names and that accepted the role) can set it or reveal outside those bounds, which also
 * re-centres the anchor. A commitment can only be revealed by its maker or an anchor setter, so a publisher
 * cannot consume an anchor setter's commitment and leave the anchor behind.
 * While an ownership transfer is pending or cooling down the outgoing owner has none of these rights
 * (HandoverOwnable): it cannot commit, reveal, change a parameter, grant or revoke publishers, name the
 * anchor publisher, or register or remove an asset, so the new owner accepts the oracle as it was handed
 * over. Price reporting is not frozen: the publishers keep revealing within the band, and the anchor
 * publisher keeps moving the anchor, but in that window only in steps: each of its reveals must stay
 * within maxPriceMoveBps of the current anchor and of the last price, and the anchor moves at most once
 * per HANDOVER_ANCHOR_STEP_INTERVAL. The anchor can therefore trail a real price move of any size (so the
 * index never stalls), but no key, the anchor publisher included, can jump it in the window. A transfer
 * cannot start without a publisher and an accepted anchor publisher other than the owner.
 */
contract CuOracle is HandoverOwnable {
    // --- Custom Errors ---
    error OnlyAllowedRole();
    error InvalidAddress();
    error InvalidAssetId();
    error InvalidCommit();
    error InvalidNonce();
    error InvalidPrice();
    error InvalidInterval();
    error AssetNotSupported();
    error AssetAlreadyRegistered();
    error AssetNotRegistered();
    error MinTimeIntervalNotMet();
    error NoPriceCommitted();
    error CommitRevealDelayNotMet();
    error CommitExpired();
    error CommitPendingFromAnotherPublisher();
    error NotCommitOwner();
    error RoleAlreadyGranted();
    error RoleNotGranted();
    error InvalidPriceMoveLimit();
    error PriceMoveTooLarge(uint256 previousPrice, uint256 newPrice);
    error RenounceOwnershipDisabled();
    error CadenceExceedsFreshness(uint256 cadence, uint256 smallestMaxAge);
    error MarketRegistryInUse();
    error MarketRegistryNotSet();
    error AssetInUse();

    // --- Constants ---
    uint256 public constant BPS_DENOMINATOR = 10_000;
    /// @notice Largest maxCommitAge the owner can set. A commit's expiry is commitTime + maxCommitAge,
    ///         so the age must stay far below what would overflow that sum.
    uint256 public constant MAX_COMMIT_AGE = 30 days;
    uint256 public constant DEFAULT_MAX_PRICE_MOVE_BPS = 300; // 3%, well inside the IMR - MMR gap

    // --- State Variables ---
    uint256 public maxPriceMoveBps; // Largest move a publisher can make from the last and the owner's price
    uint256 public minTimeInterval; // Minimum time between commits for same asset
    uint256 public minCommitRevealDelay; // Minimum time between commit and reveal
    uint256 public maxCommitAge; // Maximum time a commit is valid
    /// @notice Number of addresses currently holding the publisher role (the owner is not counted).
    ///         allowedRoles cannot be enumerated, so a key cutover checks this to prove no publisher
    ///         outside its roster is left.
    uint256 public publisherCount;
    /// @notice MarketRegistry whose markets read this oracle through CuOracleAdapters. Every reveal
    ///         first calls its publish hook, so those markets accrue funding at the price being
    ///         replaced. The cadence setters keep max(minTimeInterval, minCommitRevealDelay) +
    ///         minCommitRevealDelay within its minActiveMaxAge.
    address public marketRegistry;

    // --- Events ---
    event AssetRegistered(bytes32 indexed assetId);
    event AssetRemoved(bytes32 indexed assetId);
    event PriceUpdated(bytes32 indexed assetId, uint256 indexed price, uint256 timestamp);
    event PriceCommitted(bytes32 indexed assetId, uint256 commitTimestamp);
    event TimeIntervalUpdated(uint256 indexed newMinTimeInterval);
    event CommitRevealDelayUpdated(uint256 indexed newDelay);
    event MaxCommitAgeUpdated(uint256 indexed newMaxAge);
    event RoleGranted(address indexed role);
    event RoleRevoked(address indexed role);
    event MaxPriceMoveBpsUpdated(uint256 indexed newMaxPriceMoveBps);
    event MinTimeIntervalSet(uint256 indexed minTimeInterval);
    event MaxCommitAgeSet(uint256 indexed maxCommitAge);
    event MinCommitRevealDelaySet(uint256 indexed minCommitRevealDelay);
    event MarketRegistrySet(address indexed marketRegistry);
    


    struct PriceData {
        uint256 price; // Price scaled by 1e18
        uint256 lastUpdatedAt;
    }

    // --- Mappings ---
    mapping(bytes32 => bool) public supportedAssets;
    mapping(bytes32 => bytes32) public priceCommits;
    mapping(bytes32 => uint256) public commitTimestamps; // Track when each commit was made
    mapping(bytes32 => uint256) public lastCommitTimestamp; // Per-asset last commit time
    mapping(bytes32 => PriceData) public latestPrices;
    mapping(address => bool) public allowedRoles;
    mapping(bytes32 => address) public commitOwners; // Who made each asset's pending commit
    mapping(bytes32 => uint256) public ownerAnchorPrices; // Owner's last revealed price per asset
    mapping(bytes32 => uint256) public slotTimestamps; // When each asset's pending commit slot was first taken by its maker
    /// @dev One revealed price: when it reached readers (its reveal) and the commit time it is stamped with.
    struct PriceUpdate {
        uint256 price;
        uint64 revealedAt;
        uint64 stampedAt;
    }
    /// @dev Every reveal of an asset, oldest first. Funding settlement reads the index history from it
    ///      through the adapters (IOracleHistory).
    mapping(bytes32 => PriceUpdate[]) internal _priceUpdates;
    /// @dev Where the list of an asset's current registration starts: a removed asset's reveals are skipped.
    mapping(bytes32 => uint256) internal _priceUpdatesFrom;
    /// @notice Besides the active owner, the one address that may set an asset's first price, reveal
    ///         outside the publishers' band and so re-centre an asset's anchor (zero: the owner alone).
    ///         Naming it takes two steps (setAnchorPublisher, then acceptAnchorPublisher by the nominee),
    ///         so only an address that proved it can sign ever holds the role. Its right is not an owner
    ///         lever: it keeps it while an ownership transfer is pending or cooling down, when the owner's
    ///         own price rights are frozen, so the anchor can follow the market through any handover; but
    ///         in that window it is bounded (see _checkHandoverAnchorStep). Naming, accepting and removing
    ///         it are frozen in that window. It must not be the owner when a transfer starts, so the
    ///         outgoing owner keeps no price right through the handover.
    address public anchorPublisher;
    /// @notice The address the owner nominated as anchor publisher, until it accepts (zero: none). Cleared
    ///         when a transfer starts or is taken back, so a nomination never outlives the owner that made it.
    address public pendingAnchorPublisher;
    /// @notice When each asset's anchor last moved
    mapping(bytes32 => uint256) public anchorMovedAt;

    /// @notice While an ownership transfer is pending or cooling down, the anchor moves at most once per
    ///         this interval, and by at most maxPriceMoveBps of its current value. With the default 3%
    ///         band, a 40% fall takes 17 steps (0.97^17 = 0.596) and a 40% rise 12 (1.03^12 = 1.426), so
    ///         the anchor reaches the new price within 16 * 10 min = 2 h 40 min (11 * 10 min = 1 h 50 min)
    ///         of its first step, while the publishers keep the index fresh within the band of the anchor.
    uint256 public constant HANDOVER_ANCHOR_STEP_INTERVAL = 10 minutes;

    event AnchorPublisherNominated(address indexed nominee);
    event AnchorPublisherSet(address indexed anchorPublisher);
    error AnchorPublisherRequired();
    error NotPendingAnchorPublisher();
    error AnchorStepTooSoon(uint256 nextStepAt);

    /// @dev A handover freezes the owner's own commit and reveal rights, so a granted publisher must
    ///      exist first, to keep prices flowing within the band, and an accepted anchor publisher other
    ///      than the outgoing owner, to move the anchor in steps when the price moves beyond the band while
    ///      the owner levers are frozen (otherwise every publisher reveal would revert with PriceMoveTooLarge)
    function _requirePublishingSurvivesHandover() internal view override {
        if (publisherCount == 0) revert OnlyAllowedRole();
        address anchor = anchorPublisher;
        if (anchor == address(0) || anchor == owner()) revert AnchorPublisherRequired();
    }

    /// @dev Whether `account` may reveal outside the band and move the anchor: the owner while its levers
    ///      are live, and the anchor publisher at any time (bounded in a handover window)
    function _setsAnchor(address account) internal view returns (bool) {
        return account != address(0) && (account == _activeOwner() || account == anchorPublisher);
    }

    // --- Modifiers ---
    modifier onlyAllowedRole() {
        if (!_setsAnchor(msg.sender) && !allowedRoles[msg.sender]) revert OnlyAllowedRole();
        _;
    }

    /**
     * @dev Sets the owner of the contract upon deployment.
     * @param _owner The address of the owner.
     * @param _minTimeInterval Minimum time between commits for same asset.
     */
    constructor(address _owner, uint256 _minTimeInterval) Ownable(_owner) {
        if (_minTimeInterval == 0) revert InvalidInterval();

        maxPriceMoveBps = DEFAULT_MAX_PRICE_MOVE_BPS;
        minTimeInterval = _minTimeInterval;
        minCommitRevealDelay = 1; // Default: at least 1 second between commit and reveal
        maxCommitAge = 1 hours; // Default: commits expire after 1 hour
        emit MaxPriceMoveBpsUpdated(DEFAULT_MAX_PRICE_MOVE_BPS);
        emit MinTimeIntervalSet(_minTimeInterval);
        emit MaxCommitAgeSet(maxCommitAge);
        emit MinCommitRevealDelaySet(minCommitRevealDelay);
    }

    /**
     * @dev Commits a hash for a future price update. This is the first step of the commit-reveal scheme.
     * @param _assetId The identifier of the asset for which the price is being committed.
     * @param _commit The keccak256 hash of the price and a secret nonce.
     */
    function commitPrice(bytes32 _assetId, bytes32 _commit) external onlyAllowedRole {
        if (_commit == 0) revert InvalidCommit();
        if (!supportedAssets[_assetId]) revert AssetNotSupported();
        if (lastCommitTimestamp[_assetId] + minTimeInterval > block.timestamp) {
            revert MinTimeIntervalNotMet();
        }

        // A live commit can only be replaced by its maker or an anchor setter, so one publisher cannot
        // keep blocking another's (or an anchor setter's) reveal. An expired commit, or one whose maker
        // is no longer authorized, can be replaced by anyone.
        address maker = commitOwners[_assetId];
        bool senderSetsAnchor = _setsAnchor(msg.sender);
        bool live = priceCommits[_assetId] != 0 && block.timestamp <= slotTimestamps[_assetId] + maxCommitAge
            && (_setsAnchor(maker) || allowedRoles[maker]);
        if (live && msg.sender != maker && !senderSetsAnchor) {
            revert CommitPendingFromAnotherPublisher();
        }

        // A publisher renewing its own live commit keeps the slot's original start, so the slot still
        // expires maxCommitAge after the first commit however often it renews; an anchor setter's
        // renewals restart it as before.
        if (!(live && msg.sender == maker && !senderSetsAnchor)) {
            slotTimestamps[_assetId] = block.timestamp;
        }

        priceCommits[_assetId] = _commit;
        commitOwners[_assetId] = msg.sender;
        commitTimestamps[_assetId] = block.timestamp;
        lastCommitTimestamp[_assetId] = block.timestamp;

        emit PriceCommitted(_assetId, block.timestamp);
    }

    /**
     * @dev Reveals the price and updates it. This is the second step of the commit-reveal scheme.
     * @param _assetId The identifier of the asset for which the price is being updated.
     * @param _price The actual price to be set, scaled by 1e18.
     * @param _nonce The secret nonce used to generate the commit hash.
     */
    function updatePrices(bytes32 _assetId, uint256 _price, bytes32 _nonce) external onlyAllowedRole {
        if (!supportedAssets[_assetId]) revert AssetNotSupported();
        if (_nonce == 0) revert InvalidNonce();
        if (_price == 0) revert InvalidPrice();

        bytes32 commit = priceCommits[_assetId];
        if (commit == 0) revert NoPriceCommitted();

        // Only the commitment's maker or an anchor setter can reveal it, so a publisher that learns
        // another party's nonce (for example the owner's, from a pending multisig proposal) cannot
        // consume it
        address maker = commitOwners[_assetId];
        bool senderSetsAnchor = _setsAnchor(msg.sender);
        if (msg.sender != maker && !senderSetsAnchor) revert NotCommitOwner();

        uint256 commitTime = commitTimestamps[_assetId];

        // Ensure minimum delay between commit and reveal
        if (block.timestamp < commitTime + minCommitRevealDelay) {
            revert CommitRevealDelayNotMet();
        }

        // Ensure commit hasn't expired
        if (block.timestamp > commitTime + maxCommitAge) {
            revert CommitExpired();
        }

        // Verify the commitment
        if (keccak256(abi.encodePacked(_price, _nonce)) != commit) {
            revert InvalidPrice();
        }

        // A publisher can only reach this point with its own commitment, so the anchor moves only on a
        // price an anchor setter itself chose to publish (its own commitment, or a publisher's it reveals).
        // In a handover window the anchor setter is the anchor publisher alone, and it is held to the
        // publishers' band and to one anchor step per HANDOVER_ANCHOR_STEP_INTERVAL.
        if (!senderSetsAnchor || _handoverFrozen()) {
            _checkPriceMove(latestPrices[_assetId].price, _price);
            _checkPriceMove(ownerAnchorPrices[_assetId], _price);
        }
        if (senderSetsAnchor) {
            if (_handoverFrozen()) {
                uint256 nextStepAt = anchorMovedAt[_assetId] + HANDOVER_ANCHOR_STEP_INTERVAL;
                if (block.timestamp < nextStepAt) revert AnchorStepTooSoon(nextStepAt);
            }
            ownerAnchorPrices[_assetId] = _price;
            anchorMovedAt[_assetId] = block.timestamp;
        }

        // Clear the commit
        delete priceCommits[_assetId];
        delete commitOwners[_assetId];
        delete commitTimestamps[_assetId];
        delete slotTimestamps[_assetId];

        // The markets reading the asset accrue funding up to now at the price being replaced, before
        // the new one becomes visible
        _notifyPublish(_assetId);
        _recordPriceUpdate(_assetId, _price, commitTime);

        // Update the price using commit time (when price was observed, not reveal time)
        latestPrices[_assetId] = PriceData({
            price: _price,
            lastUpdatedAt: commitTime
        });

        emit PriceUpdated(_assetId, _price, commitTime);
    }

    /**
     * @dev Allows owner to grant addresses permission to commit and reveal prices.
     * @param _role The address to be granted publisher permissions.
     */
    function grantRole(address _role) external onlyActiveOwner {
        if (_role == address(0)) revert InvalidAddress();
        if (allowedRoles[_role]) revert RoleAlreadyGranted();

        allowedRoles[_role] = true;
        publisherCount += 1;
        emit RoleGranted(_role);
    }

    /**
     * @dev Nominates the anchor publisher: the address that, besides the owner, may reveal outside the
     * publishers' band and re-centre the anchor, and keeps that right (bounded to steps) through an
     * ownership handover. It takes the role only once it calls acceptAnchorPublisher, so a mistyped or
     * unusable address never holds it. Zero withdraws a nomination.
     * @param _nominee The nominee.
     */
    function setAnchorPublisher(address _nominee) external onlyActiveOwner {
        pendingAnchorPublisher = _nominee;
        emit AnchorPublisherNominated(_nominee);
    }

    /**
     * @dev The nominee takes the anchor publisher role, replacing the current one. Refused while an
     * ownership transfer is pending or cooling down, like every other change of the oracle's settings.
     */
    function acceptAnchorPublisher() external {
        if (msg.sender != pendingAnchorPublisher) revert NotPendingAnchorPublisher();
        if (_handoverFrozen()) revert OwnershipHandoverPending();
        delete pendingAnchorPublisher;
        anchorPublisher = msg.sender;
        emit AnchorPublisherSet(msg.sender);
    }

    /**
     * @dev Removes the anchor publisher at once (the owner alone moves the anchor afterwards, and no
     * transfer can start until another one accepts).
     */
    function removeAnchorPublisher() external onlyActiveOwner {
        delete anchorPublisher;
        emit AnchorPublisherSet(address(0));
    }

    /**
     * @dev Starting or taking back a transfer also withdraws any anchor publisher nomination, so a
     * nominee of the outgoing owner can never accept after the handover.
     */
    function transferOwnership(address newOwner) public override {
        super.transferOwnership(newOwner);
        if (pendingAnchorPublisher != address(0)) delete pendingAnchorPublisher;
    }

    /**
     * @dev Allows owner to revoke publisher permissions from an address.
     * @param _role The address to have permissions revoked.
     */
    function revokeRole(address _role) external onlyActiveOwner {
        if (!allowedRoles[_role]) revert RoleNotGranted();

        allowedRoles[_role] = false;
        publisherCount -= 1;
        emit RoleRevoked(_role);
    }

    /**
     * @dev Allows owner to update the minimum time interval between commits.
     * @param _newMinTimeInterval The new minimum time interval in seconds.
     */
    function updateMinTimeInterval(uint256 _newMinTimeInterval) external onlyActiveOwner {
        if (_newMinTimeInterval == 0) revert InvalidInterval();
        if (_newMinTimeInterval == minTimeInterval) revert InvalidInterval();
        _checkCadence(_newMinTimeInterval, minCommitRevealDelay);

        minTimeInterval = _newMinTimeInterval;
        emit TimeIntervalUpdated(_newMinTimeInterval);
    }

    /**
     * @dev Allows owner to update the minimum delay between commit and reveal.
     * @param _newDelay The new minimum delay in seconds.
     */
    function updateCommitRevealDelay(uint256 _newDelay) external onlyActiveOwner {
        // The delay must stay below the maximum commit age, or no commit could ever be revealed
        if (_newDelay >= maxCommitAge) revert InvalidInterval();
        _checkCadence(minTimeInterval, _newDelay);
        minCommitRevealDelay = _newDelay;
        emit CommitRevealDelayUpdated(_newDelay);
    }

    /**
     * @dev Names the MarketRegistry whose markets read this oracle; every reveal calls its publish
     * hook first. MarketRegistry only lists a CuOracleAdapter whose CuOracle names it, and from then on
     * updateMinTimeInterval and updateCommitRevealDelay keep
     * max(minTimeInterval, minCommitRevealDelay) + minCommitRevealDelay <= the smallest staleness bound,
     * so the earliest next reveal can always land before the current price goes stale. The registry
     * cannot be replaced while one of its markets still reads this oracle through any adapter, and
     * removeAsset refuses an asset one of its markets reads.
     * @param _marketRegistry The registry; its current freshness limit must already hold.
     */
    function setMarketRegistry(address _marketRegistry) external onlyActiveOwner {
        if (_marketRegistry == address(0)) revert InvalidAddress();
        address current = marketRegistry;
        if (
            current != address(0) && current != _marketRegistry
                && ICuOracleFreshness(current).isOracleAssetRead(address(this), bytes32(0))
        ) revert MarketRegistryInUse();
        marketRegistry = _marketRegistry;
        _checkCadence(minTimeInterval, minCommitRevealDelay);
        emit MarketRegistrySet(_marketRegistry);
    }

    /**
     * @dev Allows owner to update the maximum age of commits before expiration.
     * @param _newMaxAge The new maximum age in seconds.
     */
    function updateMaxCommitAge(uint256 _newMaxAge) external onlyActiveOwner {
        if (_newMaxAge == 0) revert InvalidInterval();
        if (_newMaxAge <= minCommitRevealDelay) revert InvalidInterval();
        if (_newMaxAge > MAX_COMMIT_AGE) revert InvalidInterval();
        maxCommitAge = _newMaxAge;
        emit MaxCommitAgeUpdated(_newMaxAge);
    }

    /**
     * @dev Allows owner to update the largest price move a publisher can make.
     * @param _newMaxPriceMoveBps The new limit in basis points of the last price and of the owner's anchor.
     */
    function updateMaxPriceMoveBps(uint256 _newMaxPriceMoveBps) external onlyActiveOwner {
        if (_newMaxPriceMoveBps == 0 || _newMaxPriceMoveBps > BPS_DENOMINATOR) revert InvalidPriceMoveLimit();

        maxPriceMoveBps = _newMaxPriceMoveBps;
        emit MaxPriceMoveBpsUpdated(_newMaxPriceMoveBps);
    }

    /**
     * @dev Disabled because renouncing would permanently remove the oracle's admin.
     */
    function renounceOwnership() public pure override {
        revert RenounceOwnershipDisabled();
    }

    /**
     * @dev Reads the latest price data for a given asset.
     * @param _assetId The identifier of the asset to query.
     * @return The latest price data struct.
     */
    function getLatestPrice(bytes32 _assetId) external view returns (PriceData memory) {
        if (!supportedAssets[_assetId]) revert AssetNotSupported();
        return latestPrices[_assetId];
    }

    /**
     * @dev Registers a new asset id so that prices can be committed and updated.
     * @param _assetId The identifier used to represent the asset (e.g., keccak256 hash of a symbol).
     */
    function registerAsset(bytes32 _assetId) external onlyActiveOwner {
        if (_assetId == 0) revert InvalidAssetId();
        if (supportedAssets[_assetId]) revert AssetAlreadyRegistered();

        supportedAssets[_assetId] = true;
        emit AssetRegistered(_assetId);
    }

    /**
     * @dev Removes an asset from the oracle and clears its pending data. Reverts while the market
     * registry is not set, or while one of its markets' adapters reads the asset: its closes and
     * liquidations would revert until the asset was restored.
     * @param _assetId The identifier of the asset to remove.
     */
    function removeAsset(bytes32 _assetId) external onlyActiveOwner {
        if (!supportedAssets[_assetId]) revert AssetNotRegistered();
        address registry = marketRegistry;
        if (registry == address(0)) revert MarketRegistryNotSet();
        if (ICuOracleFreshness(registry).isOracleAssetRead(address(this), _assetId)) revert AssetInUse();

        delete supportedAssets[_assetId];
        delete priceCommits[_assetId];
        delete commitOwners[_assetId];
        delete commitTimestamps[_assetId];
        delete slotTimestamps[_assetId];
        delete lastCommitTimestamp[_assetId];
        delete latestPrices[_assetId];
        delete ownerAnchorPrices[_assetId];
        _priceUpdatesFrom[_assetId] = _priceUpdates[_assetId].length;

        emit AssetRemoved(_assetId);
    }

    /**
     * @notice How many prices the asset's current registration has had revealed.
     */
    function priceUpdateCount(bytes32 _assetId) external view returns (uint256) {
        return _priceUpdates[_assetId].length - _priceUpdatesFrom[_assetId];
    }

    /**
     * @notice The reveal at position `_i` of the asset's current registration (0 is the oldest).
     * @return revealedAt When the price reached readers.
     * @return price The price.
     * @return stampedAt The commit time the price is stamped with (lastUpdatedAt).
     */
    function priceUpdateAt(bytes32 _assetId, uint256 _i)
        external
        view
        returns (uint256 revealedAt, uint256 price, uint256 stampedAt)
    {
        PriceUpdate storage u = _priceUpdates[_assetId][_priceUpdatesFrom[_assetId] + _i];
        return (u.revealedAt, u.price, u.stampedAt);
    }

    // --- Internal Functions ---

    /// @dev Calls the market registry's publish hook (IIndexPublishListener), which accrues the funding
    ///      of every vAMM reading the asset at the current price before it is replaced. Every listed
    ///      market's adapter reads an oracle that names its registry, so no listed market is missed.
    function _notifyPublish(bytes32 _assetId) internal {
        address registry = marketRegistry;
        if (registry != address(0)) IIndexPublishListener(registry).onIndexPublish(_assetId);
    }

    /**
     * @dev Lists a reveal. A second reveal in the same second replaces the first, which no reader
     * could see, so each listed price was current for readers from its own second on.
     */
    function _recordPriceUpdate(bytes32 _assetId, uint256 _price, uint256 _stampedAt) internal {
        PriceUpdate[] storage list = _priceUpdates[_assetId];
        uint256 n = list.length;
        if (n > _priceUpdatesFrom[_assetId] && list[n - 1].revealedAt == block.timestamp) {
            list[n - 1] = PriceUpdate(_price, uint64(block.timestamp), uint64(_stampedAt));
        } else {
            list.push(PriceUpdate(_price, uint64(block.timestamp), uint64(_stampedAt)));
        }
    }

    /**
     * @dev Rejects a commit cadence longer than the smallest staleness bound of the live-market
     * adapters reading this oracle: the price would go stale before the next one could be revealed.
     * An asset has one pending commitment, and committing again before it is revealed overwrites it,
     * so the next commit follows the current one by the longer of the interval and the commit-reveal
     * delay, and its reveal follows it by the delay: the cadence is max(interval, delay) + delay from
     * the commit that stamps the current price. Adapters without a bound do not count.
     */
    function _checkCadence(uint256 _interval, uint256 _delay) internal view {
        address registry = marketRegistry;
        if (registry == address(0)) return;
        uint256 smallestMaxAge = ICuOracleFreshness(registry).minActiveMaxAge(address(this));
        uint256 cadence = (_interval > _delay ? _interval : _delay) + _delay;
        if (smallestMaxAge != 0 && cadence > smallestMaxAge) {
            revert CadenceExceedsFreshness(cadence, smallestMaxAge);
        }
    }

    /**
     * @dev Rejects a publisher price when there is no reference price and any move above maxPriceMoveBps.
     * Applied against the asset's last price and against the owner's anchor, however old that is.
     * @param _previousPrice The reference price (last price or owner anchor), or zero if there is none.
     * @param _newPrice The price being revealed.
     */
    function _checkPriceMove(uint256 _previousPrice, uint256 _newPrice) internal view {
        if (_previousPrice == 0) revert PriceMoveTooLarge(_previousPrice, _newPrice);

        uint256 move = _newPrice > _previousPrice ? _newPrice - _previousPrice : _previousPrice - _newPrice;
        if (move * BPS_DENOMINATOR > _previousPrice * maxPriceMoveBps) {
            revert PriceMoveTooLarge(_previousPrice, _newPrice);
        }
    }
}
