// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {HandoverOwnable} from "../Libraries/HandoverOwnable.sol";
import {Calculations} from "../Libraries/Calculations.sol";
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
 * @dev A simple price oracle that uses a commit-reveal scheme enforcing a minimum commit-to-reveal delay
 * and commit-timestamp ordering. Commit-reveal does NOT prevent front-running of the reveal transaction
 * itself: the price is a plaintext argument in `updatePrices` and takes effect in that same transaction.
 * A publisher first commits a hash of the price and a nonce, then reveals the price and nonce in a separate transaction.
 * Publishers can only move a price within maxPriceMoveBps of its last value and within maxPriceMoveBps of the
 * asset's current anchor (`ownerAnchorPrices`, written by any anchor setter — the active owner or the
 * confirmed anchor publisher outside a handover window, or the anchor publisher via bounded handover steps
 * inside a window, including non-reverting superseded cross-slot steps), so chained publisher reveals cannot
 * compound.
 * Publishers cannot set an asset's first price. Only an anchor setter (the active owner, and the anchor
 * publisher it names and that accepted the role) can set it or reveal outside those bounds, which also
 * re-centres the anchor. A commitment can only be revealed by its maker or an anchor setter, so a publisher
 * cannot consume an anchor setter's commitment and leave the anchor behind.
 * While an ownership transfer is pending or cooling down the outgoing owner has none of these rights
 * (HandoverOwnable): it cannot commit, reveal, change a parameter, grant or revoke publishers, name the
 * anchor publisher, or register or remove an asset, so the new owner accepts the oracle as it was handed
 * over. The owner can never hold the publisher role either (grantRole refuses it, and a transfer cannot
 * start while the owner holds it), so the outgoing owner keeps no price right at all in the window.
 * Price reporting is not frozen: the publishers keep revealing within the band, and the anchor publisher
 * keeps moving the anchor, but in that window it is bounded (_checkHandoverAnchorStep):
 * - it commits and reveals in a slot of its own (`_anchorCommits`), and only there, so it can
 *   neither replace nor reveal a publisher's commitment, and a publisher cannot overwrite the anchor's
 *   slot (on the shared publisher slot, a publisher may overwrite its own slot or replace another
 *   publisher's slot once its eviction shield expires—bounded by `_suspendedCommitHold()` for
 *   re-admitted suspended makers and for non-anchor-setter makers (`!_setsAnchor(maker)`, including
 *   ordinary publishers and an unconfirmed inherited `anchorPublisher` publishing via ordinary
 *   `allowedRoles` outside handover) on bounded adapters where `minActiveMaxAge != 0`, or cleared
 *   immediately against other publishers on bounded adapters when the same maker recommits within
 *   `hold` of its latest recorded reveal (`maker == _latestRevealer[_assetId] && n >
 *   _priceUpdatesFrom[_assetId] && slotTs < revealedAt + hold`, across both `makerSuspendedInWindow`
 *   and `!_setsAnchor(maker)` branches), provided `recovery = max(block.timestamp + hold,
 *   _lastCommitByPublisher[_assetId][gen][maker] + minTimeInterval) + minCommitRevealDelay`
 *   satisfies `recovery >= updatedAt && recovery - updatedAt <= cachedMinAge`—and outside a handover
 *   window an anchor setter may replace any publisher slot). If the other slot publishes a newer commit first, a cross-slot reveal with
 *   `commitTime < prevTime` is superseded (`PriceRevealSuperseded`): it clears its commitment and
 *   advances its slot watermark without mutating the live price or calling the publish hook—except
 *   in three cases where it reverts `CommitExpired` instead: (1) a pre-window commit superseded
 *   during the handover window (`inWindow && commitTime < _handoverWindowStartedAt && commitTime <
 *   prevTime`), (2) a commit expired under its snapshotted `commitExpiresAt` / `a.expiresAt`, the
 *   live `maxCommitAge` (`block.timestamp > commitTime + maxCommitAge`), or the monotonic
 *   `_commitExpiredBefore` cutoff (`commitTime < _commitExpiredBefore`), or (3) a superseded
 *   cross-slot commit older than `handoverPriceBound()` at reveal time. On the anchor slot,
 *   a non-reverting superseded reveal still attempts the handover anchor step non-revertingly
 *   (`_tryHandoverAnchorStep`) so a publisher cannot suppress an eligible anchor move, provided the
 *   new anchor keeps a non-empty dual-band overlap with `latestPrices[_assetId].price` (though the
 *   overlap can narrow to a single valid price; operational timely-refresh sizing requires the
 *   eviction-hold margin `2 * max(minTimeInterval, minCommitRevealDelay) + hold +
 *   minCommitRevealDelay <= minAge`, enforced by `SafeOiCaps.requireSafeOracleCadence`, where
 *   `hold = min(2 * minCommitRevealDelay + 60s, handoverPriceBound() - minCommitRevealDelay)`);
 * - each of its reveals must stay within maxPriceMoveBps of the current anchor, of `_referencePrices`
 *   when `_boundsAnchorStep(ref.revealer)` holds (`p != anchorPublisher && allowedRoles[p] &&
 *   !_suspendedInWindow(p)`), and independently of `latestPrices[_assetId].price` when
 *   `_boundsAnchorStep(_latestRevealer[_assetId])` holds; and, while an active non-suspended
 *   non-anchor publisher (`_boundsAnchorStep(pp.publisher)`) published a non-superseded reveal within
 *   HANDOVER_PUBLISHER_PRICE_TTL (1 hour), within half of maxPriceMoveBps of that latest published
 *   publisher price. This half-band rule does NOT keep the anchor continuously within half a band of
 *   the publisher price—an ordinary publisher reveal can immediately establish up to a full band
 *   (`maxPriceMoveBps`) of separation from the current anchor—rather, it constrains subsequent
 *   eligible reveals of `anchorPublisher` while that fresh non-suspended publisher reference remains
 *   active (within HANDOVER_PUBLISHER_PRICE_TTL and satisfying `_boundsAnchorStep`), so against a
 *   publisher consistently publishing the real price the anchor publisher cannot pull the anchor
 *   more than half a band away on any subsequent anchor reveal (note: a single publisher cannot
 *   maintain this bound if `minTimeInterval > HANDOVER_PUBLISHER_PRICE_TTL`);
 * - the anchor moves at most once per HANDOVER_ANCHOR_STEP_INTERVAL (its slot is exempt from
 *   minTimeInterval, so that is its only cadence limit besides the commit-reveal delay); a reveal at
 *   exactly the current anchor (a refresh) does not move it and is not limited by the interval, so the
 *   anchor publisher keeps the index fresh between steps whatever the markets' maxAge;
 * - the anchor stays within maxHandoverDriftBps of where it stood when the window started.
 * A hostile or stuck publisher (no one can revoke it in the window) could otherwise use the half-band rule
 * to pin the anchor near a stale price for the whole window. So in a window the accepted anchor publisher
 * may suspend a publisher (suspendPublisher; suspend only, never grant): the suspension lasts until the
 * window ends, its price bounds the anchor publisher in no way (neither as the last price nor for the
 * half-band rule), and it cannot commit or reveal while the anchor publisher has revealed in the open
 * window (whether published or superseded) with a commit timestamp younger than handoverPriceBound()
 * (see publisherSuspended), a bound that leaves it time to publish before any market's index goes stale. This gives a hostile anchor
 * publisher nothing new: suspending a publisher only puts it where it already was with a silent or
 * colluding publisher, bounded by the band, the step interval and maxHandoverDriftBps.
 * A real move beyond the band is therefore followed in steps of maxPriceMoveBps per interval (the index
 * reaches it some intervals late; see HANDOVER_ANCHOR_STEP_INTERVAL), and a real move beyond
 * maxHandoverDriftBps within one window is followed only up to that cap. A transfer cannot start without
 * a publisher other than the anchor publisher and an accepted anchor publisher other than the owner.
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
    /// @dev Twice the commit-reveal delay must stay below handoverPriceBound(), so an anchor publisher
    ///      reveal in a handover window always has a window longer than the delay itself
    error RevealWindowTooShort(uint256 delay, uint256 bound);
    error MarketRegistryInUse();
    error MarketRegistryNotSet();
    error AssetInUse();

    // --- Constants ---
    uint256 public constant BPS_DENOMINATOR = 10_000;
    /// @notice Largest maxCommitAge the owner can set. A commit's expiry is commitTime + maxCommitAge,
    ///         so the age must stay far below what would overflow that sum.
    uint256 public constant MAX_COMMIT_AGE = 30 days;
    uint256 public constant DEFAULT_MAX_PRICE_MOVE_BPS = 190; // 1.9%, <= short-side bound 194 bps at 5% MMR / 2% penalty
    /// @notice Largest publishable price (1e18 scale), keeping downstream funding and notional products overflow-safe.
    uint256 public constant MAX_PRICE = type(uint128).max;

    // --- State Variables ---
    uint256 public maxPriceMoveBps; // Largest move a publisher can make from the last price and the asset's anchor (`ownerAnchorPrices`), and the handover anchor step bound
    uint256 public minTimeInterval; // Per-publisher, per-asset-generation minimum time between commits (`_lastCommitByPublisher`) and between price-moving reveals (`_lastRevealByPublisher`; same-price refreshes and handover anchor slot exempt)
    uint256 public minCommitRevealDelay; // Minimum time between commit and reveal
    uint256 public maxCommitAge; // Maximum time a commit is valid
    /// @notice Number of addresses currently holding the publisher role (the owner is not counted).
    ///         allowedRoles cannot be enumerated, so a key cutover checks this to prove no publisher
    ///         outside its roster is left.
    uint256 public publisherCount;
    /// @notice MarketRegistry whose markets read this oracle through CuOracleAdapters. Every
    ///         non-superseded reveal first calls its publish hook, so those markets accrue funding at
    ///         the price being replaced (superseded cross-slot reveals emit PriceRevealSuperseded
    ///         without calling the hook). The cadence setters keep max(minTimeInterval,
    ///         minCommitRevealDelay) + minCommitRevealDelay within its minActiveMaxAge, and 2 *
    ///         minCommitRevealDelay below handoverPriceBound().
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
    mapping(bytes32 => uint256) public lastCommitTimestamp; // Last publisher-slot commit time for the asset (excludes handover anchor-slot commits and suspended self-renewals; `minTimeInterval` is enforced per-publisher, per-generation via `_lastCommitByPublisher` / `_lastRevealByPublisher`)
    mapping(bytes32 => PriceData) public latestPrices;
    mapping(address => bool) public allowedRoles;
    mapping(bytes32 => address) public commitOwners; // Who made each asset's pending commit
    mapping(bytes32 => uint256) public ownerAnchorPrices; // Asset's anchor price (last set by active owner or anchor publisher, incl. handover steps)
    mapping(bytes32 => uint256) public slotTimestamps; // When each asset's pending commit slot was first taken by its maker (also moves when the owner or confirmed anchor publisher commits again in the shared slot outside a handover, and may be extended to the end of a handover lockout, `lockoutEnd`, on a suspended publisher's first post-lockout self-renewal)
    /// @dev One revealed price: when it reached readers (its reveal) and the commit time it is stamped with.
    struct PriceUpdate {
        uint256 price;
        uint64 revealedAt;
        uint64 stampedAt;
    }
    /// @dev Retained non-superseded reveals of an asset, oldest first (superseded reveals are omitted,
    ///      and only the last reveal within a given timestamp second is retained). Funding settlement
    ///      reads the index history from it through the adapters (IOracleHistory).
    mapping(bytes32 => PriceUpdate[]) internal _priceUpdates;
    /// @dev Where the list of an asset's current registration starts: a removed asset's reveals are skipped.
    mapping(bytes32 => uint256) internal _priceUpdatesFrom;
    /// @notice Besides the active owner, the one address that may set an asset's first price, reveal
    ///         outside the publishers' band and so re-centre an asset's anchor (zero: the owner alone).
    ///         Naming it takes two steps (setAnchorPublisher, then acceptAnchorPublisher by the nominee),
    ///         so only an address that proved it can sign ever holds the role. Its right is not an owner
    ///         lever: it keeps it while an ownership transfer is pending or cooling down, when the owner's
    ///         own price rights are frozen, so the anchor can follow the market through any handover; but
    ///         in that window it is bounded (see _checkHandoverAnchorStep). After ownership acceptance,
    ///         an inherited anchor publisher's unrestricted rights stay inactive once the handover window
    ///         ends (`anchorInherited`) until the new active owner confirms, replaces, or removes it.
    ///         Naming, accepting and removing it are frozen in a handover window. It must not be the
    ///         owner when a transfer starts, so the outgoing owner keeps no price right through the handover.
    address public anchorPublisher;
    /// @notice The address the owner nominated as anchor publisher, until it accepts (zero: none). Cleared
    ///         when removeAnchorPublisher() is called or when a transfer starts or is taken back, so a
    ///         nomination never outlives a removal or the owner that made it.
    address public pendingAnchorPublisher;
    /// @notice True when `anchorPublisher` was inherited across an ownership transfer (or carried across a
    ///         cancelled handover) and has not yet been confirmed (`confirmAnchorPublisher`), replaced
    ///         (`acceptAnchorPublisher`), or removed (`removeAnchorPublisher`) by the active owner.
    bool public anchorInherited;
    /// @dev True only when `anchorInherited` was set by cancelling a pending handover; allows the outgoing
    ///      owner to restart a transfer during the 7-day cooldown while still deactivating anchor rights once
    ///      the cooldown expires until confirmed/replaced/removed.
    bool private _anchorFromCancel;
    /// @notice When each asset's anchor was last written: updates on any owner or confirmed-anchor reveal
    ///         outside a handover window even when the price is unchanged, whereas inside a handover window
    ///         a refresh at the exact current anchor leaves `anchorMovedAt` unchanged.
    mapping(bytes32 => uint256) public anchorMovedAt;

    /// @notice While an ownership transfer is pending or cooling down, the anchor moves at most once per
    ///         this interval, and by at most maxPriceMoveBps of its current value. A real move of X beyond
    ///         the band therefore takes n = ceil(ln(1 - X) / ln(1 - maxPriceMoveBps)) steps down (with
    ///         ln(1 + X) and ln(1 + maxPriceMoveBps) up), and the index reaches the new price n - 1
    ///         intervals after the first step: with the default 1.9% band (190 bps), a 40% fall takes 27 steps
    ///         (0.981^27 = 0.596), reached 4 h 20 min after the first, and a 40% rise 18 steps
    ///         (1.019^18 = 1.403), reached after 2 h 50 min (36 full downward steps fit inside the 50%
    ///         default drift cap; a clipped 37th step reaches 50%). Until then the index (the ClearingHouse risk
    ///         price) trails the real price by up to the remaining gap, so a position underwater only at
    ///         the real price becomes liquidatable that much later. The anchor publisher's slot is exempt
    ///         from minTimeInterval in a window and a suspended publisher's price does not bound it, so this
    ///         is one step per interval whatever minTimeInterval, the markets' maxAge or a suspended
    ///         publisher does (it commits at least minCommitRevealDelay before each step). A reveal at exactly
    ///         the current anchor (a refresh) is not a step: it is exempt from this interval and does not
    ///         restart it, so between steps the anchor publisher keeps the index fresh by refreshing at least
    ///         once per maxAge - minCommitRevealDelay of the shortest adapter (a refresh is still bounded by
    ///         the half-band rule: a publisher that last revealed more than half a band from the anchor and
    ///         then fell silent is suspended first, after which nothing it revealed bounds the refresh).
    uint256 public constant HANDOVER_ANCHOR_STEP_INTERVAL = 10 minutes;
    /// @notice Default maxHandoverDriftBps: 50% either way over one handover window, far beyond a realistic
    ///         weekly move of GPU rental rates. A window runs while a transfer is pending or a
    ///         cancellation cooldown is active (7 days from the latest cancellation; acceptance itself
    ///         starts no cooldown, and acceptance by the solely cancelled recipient clears an active
    ///         cooldown early). An owner in a cooldown can start and cancel another transfer, which
    ///         extends the cooldown, but the window keeps its index, so the cap still counts from the
    ///         original window-start anchor and the extension never widens the anchor publisher's
    ///         range. Both ownership acceptance and cancelling a pending transfer mark a distinct
    ///         anchor publisher `anchorInherited`, deactivating its unrestricted rights once the window
    ///         ends until the active owner confirms (`confirmAnchorPublisher`), replaces, or removes it
    ///         (during a cancellation cooldown, `_anchorFromCancel` still lets the outgoing owner
    ///         restart a transfer).
    uint256 public constant DEFAULT_MAX_HANDOVER_DRIFT_BPS = 5_000;

    /// @notice How far the anchor publisher can move an asset's anchor, in total, within one handover
    ///         window, in bps of the anchor at the window's start. Set by the active owner, so frozen
    ///         in a window, and recorded in the key cutover snapshot.
    uint256 public maxHandoverDriftBps;
    /// @notice Counts handover windows: incremented when a transfer starts while none is pending or
    ///         cooling down
    uint256 public handoverWindow;
    /// @dev Timestamp when the current continuous handover window started (preserved across cancel/restart).
    uint256 private _handoverWindowStartedAt;
    /// @dev An asset's anchor at the start of a handover window, recorded at the window's first anchor
    ///      move (the anchor cannot move before then within the window)
    struct WindowAnchor {
        uint256 price;
        uint256 window;
    }

    mapping(bytes32 => WindowAnchor) internal _windowAnchors;
    /// @dev The asset's latest published (non-superseded) publisher reveal (not an anchor setter's): its
    ///      price and when it landed. Superseded publisher reveals do not refresh this entry.
    struct PublisherPrice {
        uint256 price;
        uint256 revealedAt;
        address publisher;
    }

    mapping(bytes32 => PublisherPrice) internal _lastPublisherPrices;
    /// @notice In a handover window, an anchor publisher reveal must stay within half of maxPriceMoveBps
    ///         of the latest non-superseded, non-suspended, non-anchor publisher reveal while
    ///         `block.timestamp - revealedAt <= HANDOVER_PUBLISHER_PRICE_TTL` (measured from reveal
    ///         time, not commit timestamp) and `_boundsAnchorStep(pp.publisher)` holds (`publisher !=
    ///         anchorPublisher && allowedRoles[publisher] && !_suspendedInWindow(publisher)`). Once that
    ///         TTL elapses, the half-band check drops out; `_referencePrices` and, independently,
    ///         `latestPrices[_assetId]` (via `_latestRevealer`) still bound the anchor within
    ///         `maxPriceMoveBps` with no TTL whenever their writers satisfy `_boundsAnchorStep`, until
    ///         overwritten by an anchor publisher reveal (even if `anchorPublisher` also holds
    ///         `allowedRoles`) or the publisher is suspended/revoked, leaving the anchor bounded by the
    ///         anchor band, step interval, and `maxHandoverDriftBps`.
    uint256 public constant HANDOVER_PUBLISHER_PRICE_TTL = 1 hours;
    /// @dev The anchor publisher's own commitment slot in a handover window, apart from the publishers'
    struct AnchorCommit {
        bytes32 commit;
        uint256 committedAt;
        uint256 expiresAt;
    }

    mapping(bytes32 => AnchorCommit) internal _anchorCommits;
    /// @notice Snapshotted expiry timestamps for the publisher slot's active commit and slot shield.
    mapping(bytes32 => uint256) public commitExpiresAt;
    mapping(bytes32 => uint256) public slotExpiresAt;
    /// @dev Monotonic commit-timestamp cutoff updated on every `updateMaxCommitAge`, preventing
    ///      decrease-expire-increase resurrection of already-expired commitments.
    uint256 private _commitExpiredBefore;
    /// @dev Incremented on `removeAsset` so per-publisher cadence clocks reset cleanly on re-registration.
    mapping(bytes32 => uint256) private _assetGeneration;
    mapping(bytes32 => mapping(uint256 => mapping(address => uint256))) private _lastCommitByPublisher;
    mapping(bytes32 => mapping(uint256 => mapping(address => uint256))) private _lastRevealByPublisher;
    /// @dev Address that published `latestPrices[_assetId]`; checked via `_boundsAnchorStep` in handover
    ///      so a publisher suspended in an earlier window still bounds the anchor within `maxPriceMoveBps`
    ///      in a later window once unsuspended, without letting a suspended publisher overwrite an honest
    ///      publisher's `_referencePrices` mid-window.
    mapping(bytes32 => address) private _latestRevealer;
    /// @notice The handover window in which each publisher was suspended (0: never). A suspension only
    ///         counts while that window is still open, so it ends with the window, and a later window starts
    ///         with no publisher suspended.
    mapping(address => uint256) public suspendedInWindow;
    /// @dev Handover window in which the anchor publisher last revealed for `_assetId` (published or superseded).
    mapping(bytes32 => uint256) internal _lastAnchorRevealWindow;
    /// @dev The last price published (non-superseded) by anyone not suspended in the open window when
    ///      revealing, and who revealed it. Superseded reveals do not update `_referencePrices`.
    struct ReferencePrice {
        uint256 price;
        address revealer;
    }

    /// @dev Single stored reference price overwritten by every published (non-superseded) non-suspended
    ///      revealer (including the anchor publisher and owner), and who revealed it. Superseded reveals do
    ///      not overwrite `_referencePrices`. `_checkHandoverAnchorStep` / `_tryHandoverAnchorStep` checks
    ///      an anchor reveal against it (and independently against `latestPrices[_assetId]` via
    ///      `_latestRevealer`) only when `_boundsAnchorStep` holds (`revealer != anchorPublisher &&
    ///      allowedRoles[revealer] && !_suspendedInWindow(revealer)`): an anchor publisher also holding
    ///      `allowedRoles`, a revoked publisher, or a currently suspended publisher does not bind the anchor.
    mapping(bytes32 => ReferencePrice) internal _referencePrices;
    /// @dev Latest revealed commit timestamp per slot so a cross-slot handover refresh cannot expire
    ///      the other slot's pending commit while same-slot and non-handover rewinds stay blocked.
    mapping(bytes32 => uint256) private _lastPublisherCommitTime;
    mapping(bytes32 => uint256) private _lastAnchorCommitTime;

    event PublisherSuspended(address indexed publisher, uint256 indexed window);
    event PriceRevealSuperseded(
        bytes32 indexed assetId, address indexed revealer, uint256 price, uint256 commitTime, bool anchorMoved
    );
    error NotAnchorPublisherInWindow();
    error PublisherIsSuspended();
    error DeadlineExpired();
    event AnchorPublisherNominated(address indexed nominee);
    event AnchorPublisherSet(address indexed anchorPublisher);
    event AnchorPublisherConfirmed(address indexed anchorPublisher);
    event MaxHandoverDriftBpsUpdated(uint256 indexed newMaxHandoverDriftBps);
    error AnchorPublisherRequired();
    error NotPendingAnchorPublisher();
    error AnchorStepTooSoon(uint256 nextStepAt);
    error HandoverDriftTooLarge(uint256 windowStartAnchor, uint256 newPrice);
    error OwnerIsPublisher();

    /// @dev A handover freezes the owner's own commit and reveal rights, so a granted publisher other than
    ///      the anchor publisher must exist first, to keep prices flowing within the band, and an accepted
    ///      anchor publisher other than the outgoing owner, to move the anchor in steps when the price moves
    ///      beyond the band while the owner levers are frozen (otherwise every publisher reveal would revert
    ///      with PriceMoveTooLarge). The owner must not hold the publisher role, so it keeps no price right.
    ///      A suspended publisher (suspendPublisher) still counts: suspension does not revoke the role, a new
    ///      window starts with no suspension, and within a window a suspended publisher is locked out only while
    ///      the anchor publisher has revealed in the current `handoverWindow` (`_lastAnchorRevealWindow[_assetId]`)
    ///      and `block.timestamp - _lastAnchorCommitTime[_assetId] < handoverPriceBound()`, so prices keep flowing either way.
    ///      Twice the commit-reveal delay must be below handoverPriceBound(), so the anchor publisher's
    ///      reveals in the window have a window longer than the delay.
    function _requireHandoverReady() internal view override {
        address currentOwner = owner();
        if (allowedRoles[currentOwner]) revert OwnerIsPublisher();
        address anchor = anchorPublisher;
        if (publisherCount == (allowedRoles[anchor] ? 1 : 0)) revert OnlyAllowedRole();
        if (anchor == address(0) || anchor == currentOwner || (anchorInherited && !(_anchorFromCancel && _handoverFrozen()))) {
            revert AnchorPublisherRequired();
        }
        // The anchor publisher must be able to reveal within handoverPriceBound() (updatePrices), which
        // the setters and MarketRegistry already keep above twice the delay; re-checked as the window opens
        uint256 delay = minCommitRevealDelay;
        uint256 bound = handoverPriceBound();
        if (2 * delay >= bound) revert RevealWindowTooShort(delay, bound);
    }

    /// @notice In a handover window, the accepted anchor publisher suspends a publisher for the rest of the
    ///         window. Without it a hostile or stuck publisher (revokeRole is frozen in the window) could
    ///         re-reveal a stale price within HANDOVER_PUBLISHER_PRICE_TTL and, through the half-band rule,
    ///         keep the anchor publisher from following a real move for the whole window. A suspended
    ///         publisher's price no longer bounds the anchor publisher, and it cannot commit or reveal an
    ///         asset while the anchor publisher has revealed in the open window (published or superseded)
    ///         with a commit timestamp younger than handoverPriceBound() (publisherSuspended). Suspension
    ///         grants nothing: the anchor publisher stays bounded by the band, the step interval and
    ///         maxHandoverDriftBps, its worst case with a silent or colluding publisher. It cannot be lifted
    ///         by anyone (the suspended publisher included) and ends with the window; outside a window the
    ///         owner manages the publisher set as usual. The publisher keeps its role and stays counted in
    ///         publisherCount.
    function suspendPublisher(address _publisher) external {
        address anchor = anchorPublisher;
        if (msg.sender != anchor || anchor == address(0) || !_handoverFrozen()) revert NotAnchorPublisherInWindow();
        if (!allowedRoles[_publisher] || _publisher == anchor) revert RoleNotGranted();
        uint256 window = handoverWindow;
        suspendedInWindow[_publisher] = window;
        emit PublisherSuspended(_publisher, window);
    }

    /// @dev Whether `account` was suspended in the handover window that is open now
    function _suspendedInWindow(address account) internal view returns (bool) {
        uint256 w = suspendedInWindow[account];
        return w != 0 && w == handoverWindow && _handoverFrozen();
    }

    /// @notice Whether `account` is kept from committing and revealing `_assetId`: suspended in the open
    ///         window, while the anchor publisher has revealed in this window (whether published or
    ///         superseded) and `_lastAnchorCommitTime[_assetId]` is younger than handoverPriceBound().
    ///         Because `_lastAnchorCommitTime[_assetId] <= latestPrices[_assetId].lastUpdatedAt`, the
    ///         lockout never outlives the freshness clock the adapters read: as soon as the anchor's
    ///         latest commit timestamp is handoverPriceBound() old, the suspended publisher may commit
    ///         and reveal within the band again, but its price still does not bound the anchor publisher:
    ///         an anchor publisher reveal is checked against `_referencePrices` (overwritten by every
    ///         published, non-superseded, non-suspended revealer, including the anchor) and independently
    ///         against `latestPrices[_assetId]` (via `_latestRevealer`) only when `_boundsAnchorStep`
    ///         holds (`revealer != anchorPublisher && allowedRoles[revealer] &&
    ///         !_suspendedInWindow(revealer)`), as well as against the anchor, and the half-band rule
    ///         likewise requires `_boundsAnchorStep` (_checkHandoverAnchorStep). A re-admitted suspended
    ///         publisher's commit cannot advance another publisher's `minTimeInterval` clock (its
    ///         bounded eviction shield lasts at most `_suspendedCommitHold()`, and is cleared
    ///         immediately against other publishers on bounded adapters (`minActiveMaxAge != 0`) when
    ///         `maker == _latestRevealer[_assetId]`, `n > _priceUpdatesFrom[_assetId]`, and
    ///         `slotTs < revealedAt + hold`, provided `recovery = max(block.timestamp + hold,
    ///         _lastCommitByPublisher[_assetId][gen][maker] + minTimeInterval) + minCommitRevealDelay`
    ///         satisfies `recovery >= updatedAt && recovery - updatedAt <= cachedMinAge`).
    ///         The anchor publisher cannot land a price already older than that bound in a window
    ///         (updatePrices), so it cannot hold the lockout with pre-aged prices.
    function publisherSuspended(address account, bytes32 _assetId) public view returns (bool) {
        if (!_suspendedInWindow(account) || _lastAnchorRevealWindow[_assetId] != handoverWindow) return false;
        uint256 stamp = _lastAnchorCommitTime[_assetId];
        return stamp != 0 && block.timestamp < stamp + handoverPriceBound();
    }

    function _publisherSuspendedWithBound(address account, bytes32 _assetId, uint256 bound) internal view returns (bool) {
        uint256 stamp = _lastAnchorCommitTime[_assetId];
        return _suspendedInWindow(account) && _lastAnchorRevealWindow[_assetId] == handoverWindow && stamp != 0
            && block.timestamp < stamp + bound;
    }

    function _handoverPriceBoundAndMinAge() internal view returns (uint256 bound, uint256 minAge) {
        bound = HANDOVER_PUBLISHER_PRICE_TTL;
        address registry = marketRegistry;
        if (registry != address(0)) {
            minAge = ICuOracleFreshness(registry).minActiveMaxAge(address(this));
            // Zero means no market with a staleness bound reads this oracle
            if (minAge != 0 && minAge / 2 < bound) bound = minAge / 2;
        }
    }

    /// @notice Maximum commit age accepted for anchor-slot reveals and superseded cross-slot reveals
    ///         during a handover window, and upper bound on the suspended-publisher lockout:
    ///         `min(HANDOVER_PUBLISHER_PRICE_TTL, minActiveMaxAge / 2)` (or
    ///         `HANDOVER_PUBLISHER_PRICE_TTL` when no bounded adapter reads this oracle). Although the
    ///         anchor publisher's reveal starts the lockout, its expiry is measured from the anchor's
    ///         commit timestamp (`_lastAnchorCommitTime[assetId] + bound`), so after a late reveal the
    ///         remaining lockout duration is shorter than `handoverPriceBound()`.
    function handoverPriceBound() public view returns (uint256 bound) {
        (bound,) = _handoverPriceBoundAndMinAge();
    }

    /// @notice The asset's anchor at the start of the current handover window (its current anchor when no
    ///         window is open or the anchor has not moved in it yet)
    function handoverWindowAnchor(bytes32 _assetId) public view returns (uint256) {
        WindowAnchor storage w = _windowAnchors[_assetId];
        if (_handoverFrozen() && w.window == handoverWindow) return w.price;
        return ownerAnchorPrices[_assetId];
    }

    /// @notice The anchor publisher's pending commitment in a handover window, and when it was made
    function anchorCommitOf(bytes32 _assetId) external view returns (bytes32 commit, uint256 committedAt) {
        AnchorCommit storage a = _anchorCommits[_assetId];
        return (a.commit, a.committedAt);
    }

    /// @dev Whether `account` commits and reveals in the anchor publisher's own slot: the anchor publisher,
    ///      only in a handover window
    function _usesAnchorSlot(address account) internal view returns (bool) {
        return account == anchorPublisher && account != address(0) && _handoverFrozen();
    }

    /// @dev Whether `account` may reveal outside the band and move the anchor: the owner while its levers
    ///      are live, and the anchor publisher while confirmed (`!anchorInherited`) or bounded inside a
    ///      handover window (`_handoverFrozen()`).
    function _setsAnchor(address account) internal view returns (bool) {
        return account != address(0)
            && (account == _activeOwner() || (account == anchorPublisher && (!anchorInherited || _handoverFrozen())));
    }

    /// @dev Short eviction-protection window:
    ///      `min(2 * minCommitRevealDelay + 60s, handoverPriceBound() - minCommitRevealDelay, (maxCommitAge + 1) / 2)`
    ///      (always > `minCommitRevealDelay` because `2 * minCommitRevealDelay < handoverPriceBound()`
    ///      and `2 * minCommitRevealDelay < maxCommitAge`). Caps the eviction shield for re-admitted
    ///      suspended makers (`makerSuspendedInWindow`) and for non-anchor-setter makers
    ///      (`!_setsAnchor(maker)`, including ordinary publishers and an unconfirmed inherited
    ///      `anchorPublisher` publishing via ordinary `allowedRoles` outside handover) on bounded
    ///      adapters (`cachedMinAge != 0`); on bounded adapters, if `maker == _latestRevealer[_assetId]`
    ///      and `n > _priceUpdatesFrom[_assetId]` and `slotTs < revealedAt + hold`, `shielded` is
    ///      cleared to `false` immediately against other publishers across both branches only when the
    ///      freshness check holds (`recovery = max(block.timestamp + hold, lastCommit + minTimeInterval)
    ///      + minCommitRevealDelay` satisfies `recovery >= updatedAt && recovery - updatedAt <= cachedMinAge`).
    ///      Owner and active anchor-setter commits (`_setsAnchor(maker)` and not suspended) retain the
    ///      full `maxCommitAge` shield (subject to `slotExpiresAt` and `_commitExpiredBefore`).
    function _suspendedCommitHoldFrom(uint256 bound) internal view returns (uint256) {
        uint256 d = minCommitRevealDelay;
        uint256 want = 2 * d + 60;
        uint256 cap = bound > d ? bound - d : 0;
        uint256 ageCap = (maxCommitAge + 1) / 2;
        if (ageCap < cap) cap = ageCap;
        return want < cap ? want : cap;
    }

    function _suspendedCommitHold() internal view returns (uint256) {
        return _suspendedCommitHoldFrom(handoverPriceBound());
    }

    // --- Modifiers ---
    modifier onlyAllowedRole() {
        if (!_setsAnchor(msg.sender) && !allowedRoles[msg.sender]) revert OnlyAllowedRole();
        _;
    }

    /**
     * @dev Sets the owner of the contract upon deployment.
     * @param _owner The address of the owner.
     * @param _minTimeInterval Per-publisher, per-asset-generation minimum time between commits and
     *        between price-moving reveals (same-price refreshes and handover anchor slot exempt).
     */
    constructor(address _owner, uint256 _minTimeInterval) Ownable(_owner) {
        if (_minTimeInterval == 0 || _minTimeInterval > MAX_COMMIT_AGE) revert InvalidInterval();

        maxPriceMoveBps = DEFAULT_MAX_PRICE_MOVE_BPS;
        maxHandoverDriftBps = DEFAULT_MAX_HANDOVER_DRIFT_BPS;
        minTimeInterval = _minTimeInterval;
        minCommitRevealDelay = 1; // Default: at least 1 second between commit and reveal
        maxCommitAge = 1 hours; // Default: commits expire after 1 hour
        emit MaxPriceMoveBpsUpdated(DEFAULT_MAX_PRICE_MOVE_BPS);
        emit MaxHandoverDriftBpsUpdated(DEFAULT_MAX_HANDOVER_DRIFT_BPS);
        emit MinTimeIntervalSet(_minTimeInterval);
        emit MaxCommitAgeSet(maxCommitAge);
        emit MinCommitRevealDelaySet(minCommitRevealDelay);
    }

    /**
     * @dev Commits a hash for a future price update. This is the first step of the commit-reveal scheme.
     * @param _assetId The identifier of the asset for which the price is being committed.
     * @param _commit The keccak256 hash of the price and a secret nonce.
     * @param _deadline Latest block.timestamp at which the commitment may be mined.
     */
    function commitPrice(bytes32 _assetId, bytes32 _commit, uint256 _deadline) external onlyAllowedRole {
        if (block.timestamp > _deadline) revert DeadlineExpired();
        if (_commit == 0) revert InvalidCommit();
        if (!supportedAssets[_assetId]) revert AssetNotSupported();

        // In a handover window the anchor publisher commits in its own slot: it cannot replace or block a
        // publisher's commitment, and a publisher cannot block its own. minTimeInterval does not apply to
        // that slot: its reveals are already limited to one band per HANDOVER_ANCHOR_STEP_INTERVAL and by
        // maxHandoverDriftBps, and its commitments reach no one else, so the anchor publisher follows a
        // move in one step per interval whatever minTimeInterval is (commit-reveal delay still applies)
        if (_usesAnchorSlot(msg.sender)) {
            AnchorCommit storage a = _anchorCommits[_assetId];
            a.commit = _commit;
            a.committedAt = block.timestamp;
            a.expiresAt = block.timestamp + maxCommitAge;
            emit PriceCommitted(_assetId, block.timestamp);
            return;
        }

        bool boundLoaded;
        uint256 cachedBound;
        uint256 cachedMinAge;
        bool suspendedSender = _suspendedInWindow(msg.sender);
        if (suspendedSender && _lastAnchorRevealWindow[_assetId] == handoverWindow) {
            (cachedBound, cachedMinAge) = _handoverPriceBoundAndMinAge();
            boundLoaded = true;
            if (_publisherSuspendedWithBound(msg.sender, _assetId, cachedBound)) revert PublisherIsSuspended();
        }

        // Per-asset-generation, per-publisher commit clock: a suspended or abusive publisher's commit
        // cannot advance another publisher's `minTimeInterval` clock (its bounded eviction shield lasts
        // at most `_suspendedCommitHold()`, and is cleared immediately on bounded adapters when the
        // back-to-back recommit guard below triggers), and suspended self-renewals still obey
        // `minTimeInterval`.
        uint256 gen = _assetGeneration[_assetId];
        uint256 pubLastCommit = _lastCommitByPublisher[_assetId][gen][msg.sender];
        if (pubLastCommit != 0 && pubLastCommit + minTimeInterval > block.timestamp) {
            revert MinTimeIntervalNotMet();
        }

        address maker = commitOwners[_assetId];
        bool senderSetsAnchor = _setsAnchor(msg.sender);
        bool inWindow = _handoverFrozen();
        bool makerSuspendedInWindow = _suspendedInWindow(maker);
        bool makerLockedOut;
        if (inWindow && makerSuspendedInWindow && _lastAnchorRevealWindow[_assetId] == handoverWindow) {
            if (!boundLoaded) {
                (cachedBound, cachedMinAge) = _handoverPriceBoundAndMinAge();
                boundLoaded = true;
            }
            makerLockedOut = _publisherSuspendedWithBound(maker, _assetId, cachedBound);
        }
        bool makerAuthorized = inWindow
            ? allowedRoles[maker] && maker != anchorPublisher && !makerLockedOut
            : _setsAnchor(maker) || allowedRoles[maker];
        // A pending slot is live only while authorized, not superseded by a newer publish, and not
        // expired under its snapshotted `slotExpiresAt`, the live `maxCommitAge`, or the monotonic
        // `_commitExpiredBefore` cutoff (preventing decrease-expire-increase resurrection).
        uint256 slotTs = slotTimestamps[_assetId];
        bool live = priceCommits[_assetId] != 0 && slotTs >= _commitExpiredBefore
            && block.timestamp <= slotExpiresAt[_assetId] && block.timestamp <= slotTs + maxCommitAge
            && commitTimestamps[_assetId] >= latestPrices[_assetId].lastUpdatedAt && makerAuthorized;
        // Exclusive slot shield against other non-anchor publishers:
        // - suspended maker (`makerSuspendedInWindow`) or non-anchor-setter maker (`!_setsAnchor(maker)`,
        //   including ordinary publishers and an unconfirmed inherited `anchorPublisher` publishing via
        //   ordinary `allowedRoles` outside handover) on a bounded adapter (`cachedMinAge != 0`): capped
        //   at `hold = _suspendedCommitHoldFrom(cachedBound)` from `slotTs`, AND on bounded adapters
        //   (`cachedMinAge != 0`) cleared immediately (`shielded = false`) across both branches whenever
        //   `maker == _latestRevealer[_assetId]`, `n > _priceUpdatesFrom[_assetId]`,
        //   `slotTs < revealedAt + hold`, AND freshness holds (`recovery = max(block.timestamp + hold,
        //   _lastCommitByPublisher[_assetId][gen][maker] + minTimeInterval) + minCommitRevealDelay`
        //   satisfies `recovery >= updatedAt && recovery - updatedAt <= cachedMinAge`, freshness-
        //   conditional back-to-back recommit guard);
        // - owner or active anchor-setter maker (`_setsAnchor(maker)` and not suspended): keeps the
        //   full live shield.
        bool shielded = live;
        if (shielded && msg.sender != maker && !senderSetsAnchor) {
            if (makerSuspendedInWindow || !_setsAnchor(maker)) {
                if (!boundLoaded) {
                    (cachedBound, cachedMinAge) = _handoverPriceBoundAndMinAge();
                    boundLoaded = true;
                }
                if (makerSuspendedInWindow || cachedMinAge != 0) {
                    uint256 hold = _suspendedCommitHoldFrom(cachedBound);
                    shielded = block.timestamp < slotTs + hold;
                    if (shielded && cachedMinAge != 0 && maker == _latestRevealer[_assetId]) {
                        uint256 n = _priceUpdates[_assetId].length;
                        if (
                            n > _priceUpdatesFrom[_assetId]
                                && slotTs < uint256(_priceUpdates[_assetId][n - 1].revealedAt) + hold
                        ) {
                            uint256 next = block.timestamp + hold;
                            uint256 clock = _lastCommitByPublisher[_assetId][gen][maker] + minTimeInterval;
                            if (clock > next) next = clock;
                            uint256 updatedAt = latestPrices[_assetId].lastUpdatedAt;
                            uint256 recovery = next + minCommitRevealDelay;
                            if (recovery >= updatedAt && recovery - updatedAt <= cachedMinAge) {
                                shielded = false;
                            }
                        }
                    }
                }
            }
        }
        if (shielded && msg.sender != maker && !senderSetsAnchor) {
            revert CommitPendingFromAnotherPublisher();
        }

        // Preserve `slotTimestamps`/`slotExpiresAt` on self-renewal so a publisher cannot extend its
        // eviction shield indefinitely; on a suspended publisher's first self-renewal after lockout
        // expiry (`postLockoutReset`), advance both to `lockoutEnd` / `lockoutEnd + maxCommitAge`.
        bool selfRenew = live && msg.sender == maker && !senderSetsAnchor;
        if (!selfRenew) {
            slotTimestamps[_assetId] = block.timestamp;
            slotExpiresAt[_assetId] = block.timestamp + maxCommitAge;
        } else if (suspendedSender && _lastAnchorRevealWindow[_assetId] == handoverWindow) {
            if (!boundLoaded) {
                (cachedBound, cachedMinAge) = _handoverPriceBoundAndMinAge();
                boundLoaded = true;
            }
            uint256 lockoutEnd = _lastAnchorCommitTime[_assetId] + cachedBound;
            if (slotTimestamps[_assetId] < lockoutEnd) {
                slotTimestamps[_assetId] = lockoutEnd;
                slotExpiresAt[_assetId] = lockoutEnd + maxCommitAge;
            }
        }

        priceCommits[_assetId] = _commit;
        commitOwners[_assetId] = msg.sender;
        commitTimestamps[_assetId] = block.timestamp;
        commitExpiresAt[_assetId] = block.timestamp + maxCommitAge;
        _lastCommitByPublisher[_assetId][gen][msg.sender] = block.timestamp;
        if (!(selfRenew && suspendedSender)) {
            lastCommitTimestamp[_assetId] = block.timestamp;
        }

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
        if (_price == 0 || _price > MAX_PRICE) revert InvalidPrice();

        // In a handover window the anchor publisher reveals only its own slot's commitment
        bool anchorSlot = _usesAnchorSlot(msg.sender);
        bool senderSetsAnchor = _setsAnchor(msg.sender);
        bytes32 commit;
        uint256 commitTime;
        uint256 commitExp;
        if (anchorSlot) {
            commit = _anchorCommits[_assetId].commit;
            commitTime = _anchorCommits[_assetId].committedAt;
            commitExp = _anchorCommits[_assetId].expiresAt;
        } else {
            commit = priceCommits[_assetId];
            commitTime = commitTimestamps[_assetId];
            commitExp = commitExpiresAt[_assetId];
            // Only the commitment's maker or an anchor setter can reveal it, so a publisher that learns
            // another party's nonce (for example the owner's, from a pending multisig proposal) cannot
            // consume it. In a handover window no one but the maker can. Note: the commit deadline does
            // NOT stop an ordinary publisher from re-committing an expired or replaced commitment hash as
            // fresh (because the hash binds only `(price, nonce)` without maker, asset, or time), so
            // outside a handover an unexecuted signed owner/anchor reveal can still be executed against a
            // re-committed hash (`L-2`); operators must invalidate stale signed reveals.
            if (commit != 0 && msg.sender != commitOwners[_assetId] && !senderSetsAnchor) revert NotCommitOwner();
            if (publisherSuspended(msg.sender, _assetId)) revert PublisherIsSuspended();
        }
        if (commit == 0) revert NoPriceCommitted();

        // Ensure minimum delay between commit and reveal
        if (block.timestamp < commitTime + minCommitRevealDelay) {
            revert CommitRevealDelayNotMet();
        }

        // Ensure commit hasn't expired and cannot rewind its own slot (or asset-wide outside handover).
        uint256 prevTime = latestPrices[_assetId].lastUpdatedAt;
        bool inWindow = _handoverFrozen();
        uint256 minCommitTime = inWindow
            ? (anchorSlot ? _lastAnchorCommitTime[_assetId] : _lastPublisherCommitTime[_assetId])
            : prevTime;
        if (inWindow && commitTime < _handoverWindowStartedAt && commitTime < prevTime) {
            revert CommitExpired();
        }
        if (
            commitTime < _commitExpiredBefore || block.timestamp > commitExp
                || block.timestamp > commitTime + maxCommitAge || commitTime < minCommitTime
        ) {
            revert CommitExpired();
        }
        // In a handover window, anchor-slot reveals and superseded cross-slot reveals (`commitTime < prevTime`)
        // must be at most `handoverPriceBound()` old when they land, so neither slot can land pre-aged
        // prices or inherit the other slot's fresher timestamp. A non-superseded publisher-slot reveal
        // (`!anchorSlot && commitTime >= prevTime`) is NOT subject to `handoverPriceBound()` and can
        // still land a price up to `maxCommitAge` old (subject to `commitExpiresAt` / `_commitExpiredBefore`).
        if ((anchorSlot || (inWindow && commitTime < prevTime)) && block.timestamp > commitTime + handoverPriceBound()) {
            revert CommitExpired();
        }

        // Verify the commitment
        if (keccak256(abi.encodePacked(_price, _nonce)) != commit) {
            revert InvalidPrice();
        }

        // Only publish if this commit is at least as recent as the latest published commit; a stale
        // cross-slot reveal (commitTime < prevTime) clears its commitment slot and advances its slot
        // watermark without mutating live price or history. On the anchor slot, a superseded reveal
        // still attempts the handover anchor step non-revertingly and records `_lastAnchorRevealWindow`
        // / `_lastAnchorCommitTime` (so a timely publisher commit cannot suppress an eligible anchor
        // move or bypass the suspended-publisher lockout); dropped publisher-slot reveals do not
        // mutate live price, history, lockout, or the half-band reference.
        bool publish = commitTime >= prevTime;
        bool anchorMoved;
        if (anchorSlot) {
            if (publish) _checkHandoverAnchorStep(_assetId, _price);
            else anchorMoved = _tryHandoverAnchorStep(_assetId, _price);
            delete _anchorCommits[_assetId];
            _lastAnchorRevealWindow[_assetId] = handoverWindow;
            if (commitTime > _lastAnchorCommitTime[_assetId]) _lastAnchorCommitTime[_assetId] = commitTime;
        } else {
            if (publish) {
                if (senderSetsAnchor) {
                    ownerAnchorPrices[_assetId] = _price;
                    anchorMovedAt[_assetId] = block.timestamp;
                    delete _lastPublisherPrices[_assetId];
                } else {
                    // Per-publisher reveal spacing for price-moving reveals (same-price freshness
                    // refreshes and other publishers' reveals are unaffected).
                    if (_price != latestPrices[_assetId].price) {
                        uint256 gen = _assetGeneration[_assetId];
                        uint256 lastRev = _lastRevealByPublisher[_assetId][gen][msg.sender];
                        if (lastRev != 0 && block.timestamp < lastRev + minTimeInterval) {
                            revert MinTimeIntervalNotMet();
                        }
                        _lastRevealByPublisher[_assetId][gen][msg.sender] = block.timestamp;
                    }
                    _checkPriceMove(latestPrices[_assetId].price, _price, maxPriceMoveBps);
                    _checkPriceMove(ownerAnchorPrices[_assetId], _price, maxPriceMoveBps);
                    // A suspended publisher's reveal (once its lockout lapsed) leaves the half-band reference alone
                    if (!_suspendedInWindow(msg.sender)) {
                        _lastPublisherPrices[_assetId] = PublisherPrice(_price, block.timestamp, msg.sender);
                    }
                }
            }
            delete priceCommits[_assetId];
            delete commitOwners[_assetId];
            delete commitTimestamps[_assetId];
            delete commitExpiresAt[_assetId];
            delete slotTimestamps[_assetId];
            delete slotExpiresAt[_assetId];
            if (commitTime > _lastPublisherCommitTime[_assetId]) _lastPublisherCommitTime[_assetId] = commitTime;
        }

        if (!publish) {
            emit PriceRevealSuperseded(_assetId, msg.sender, _price, commitTime, anchorMoved);
            return;
        }

        // The markets reading the asset accrue funding up to now at the price being replaced, before
        // the new one becomes visible.
        _notifyPublish(_assetId);
        _recordPriceUpdate(_assetId, _price, commitTime);
        if (!_suspendedInWindow(msg.sender)) _referencePrices[_assetId] = ReferencePrice(_price, msg.sender);
        _latestRevealer[_assetId] = msg.sender;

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
        // The owner's price rights end with its levers in a handover window; as a publisher it would keep some
        if (_role == owner()) revert OwnerIsPublisher();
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
        anchorInherited = false;
        _anchorFromCancel = false;
        emit AnchorPublisherSet(msg.sender);
    }

    /**
     * @dev Confirms an inherited anchor publisher so its unrestricted anchor-setting rights resume
     *      after the handover window has ended, and allows a subsequent ownership handover. Reverts
     *      unless `expected` matches the current nonzero `anchorPublisher`.
     */
    function confirmAnchorPublisher(address expected) external onlyActiveOwner {
        address current = anchorPublisher;
        if (current == address(0) || current != expected) revert AnchorPublisherRequired();
        anchorInherited = false;
        _anchorFromCancel = false;
        emit AnchorPublisherConfirmed(current);
    }

    /**
     * @dev Removes the anchor publisher and clears any pending nomination at once (the owner alone
     * moves the anchor afterwards, and no transfer can start until another one accepts).
     */
    function removeAnchorPublisher() external onlyActiveOwner {
        delete anchorPublisher;
        delete pendingAnchorPublisher;
        anchorInherited = false;
        _anchorFromCancel = false;
        emit AnchorPublisherSet(address(0));
    }

    /**
     * @dev Starting or taking back a transfer also withdraws any anchor publisher nomination, so a
     * nominee of the outgoing owner can never accept after the handover. Cancelling a pending transfer
     * marks a distinct anchorPublisher as `anchorInherited` (`_anchorFromCancel = true`) so its
     * unrestricted post-window rights stay inactive at cooldown expiry until confirmed/replaced, while
     * still permitting the outgoing owner to restart the transfer during the 7-day cooldown.
     */
    function transferOwnership(address newOwner) public override {
        // The owner never holds the publisher role (grantRole refuses it), so neither may the next one
        if (allowedRoles[newOwner]) revert OwnerIsPublisher();
        bool wasFrozen = _handoverFrozen();
        bool wasPending = pendingOwner() != address(0);
        super.transferOwnership(newOwner);
        if (pendingAnchorPublisher != address(0)) delete pendingAnchorPublisher;
        if (wasPending && pendingOwner() == address(0) && anchorPublisher != address(0) && anchorPublisher != owner()) {
            anchorInherited = true;
            _anchorFromCancel = true;
        }
        // A new handover window starts: the anchor drift cap and pre-window commit floor count from now
        if (!wasFrozen && _handoverFrozen()) {
            handoverWindow += 1;
            _handoverWindowStartedAt = block.timestamp;
        }
    }

    /// @dev A publisher cannot become the owner (grantRole is frozen while a transfer is pending, so this
    ///      only backs up the check when the transfer starts). Marks any distinct inherited anchorPublisher
    ///      as `anchorInherited` so its unrestricted rights stay inactive post-window until confirmed.
    function acceptOwnership() public override {
        if (allowedRoles[msg.sender]) revert OwnerIsPublisher();
        super.acceptOwnership();
        anchorInherited = (anchorPublisher != address(0) && anchorPublisher != msg.sender);
        _anchorFromCancel = false;
    }

    /**
     * @dev Sets how far the anchor publisher can move an asset's anchor in total within one handover
     * window, in bps of the anchor at the window's start (frozen in a window, like every parameter).
     * @param _newMaxHandoverDriftBps The new cap, at most BPS_DENOMINATOR.
     */
    function updateMaxHandoverDriftBps(uint256 _newMaxHandoverDriftBps) external onlyActiveOwner {
        if (_newMaxHandoverDriftBps == 0 || _newMaxHandoverDriftBps > BPS_DENOMINATOR) revert InvalidPriceMoveLimit();
        maxHandoverDriftBps = _newMaxHandoverDriftBps;
        emit MaxHandoverDriftBpsUpdated(_newMaxHandoverDriftBps);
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
        if (_newMinTimeInterval == 0 || _newMinTimeInterval > MAX_COMMIT_AGE) revert InvalidInterval();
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
        if (_newDelay == 0 || _newDelay > MAX_COMMIT_AGE) revert InvalidInterval();
        _checkCadence(minTimeInterval, _newDelay);
        // A commit is revealable from the delay until maxCommitAge: that window must be longer than the
        // delay itself, as it must below handoverPriceBound() (_checkCadence)
        if (2 * _newDelay >= maxCommitAge) revert InvalidInterval();
        minCommitRevealDelay = _newDelay;
        emit CommitRevealDelayUpdated(_newDelay);
    }

    /**
     * @dev Names the MarketRegistry whose markets read this oracle; every non-superseded reveal calls
     * its publish hook first (superseded cross-slot reveals do not). MarketRegistry only lists a
     * CuOracleAdapter whose CuOracle names it, and from then on
     * updateMinTimeInterval and updateCommitRevealDelay keep the uncontended single-publisher floor
     * max(minTimeInterval, minCommitRevealDelay) + minCommitRevealDelay <= the smallest staleness bound.
     * Note that this on-chain floor is not the worst case across handover lockouts, bounded-adapter
     * eviction holds, or multi-publisher contention and does not alone guarantee a timely refresh
     * (operators must budget additional margin, e.g. via `SafeOiCaps.requireSafeOracleCadence`). The registry
     * cannot be replaced while one of its markets still reads this oracle through any adapter, and
     * removeAsset refuses an asset one of its markets reads. Probes the read-only
     * `isOracleAssetRead(address(this), bytes32(0))` view on the current (when replacing) and new
     * registry (not state-changing `onIndexPublish`).
     * @param _marketRegistry The registry; its current freshness limit must already hold.
     */
    function setMarketRegistry(address _marketRegistry) external onlyActiveOwner {
        if (_marketRegistry == address(0)) revert InvalidAddress();
        address current = marketRegistry;
        if (
            current != address(0) && current != _marketRegistry
                && ICuOracleFreshness(current).isOracleAssetRead(address(this), bytes32(0))
        ) revert MarketRegistryInUse();
        ICuOracleFreshness(_marketRegistry).isOracleAssetRead(address(this), bytes32(0));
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
        if (_newMaxAge <= 2 * minCommitRevealDelay) revert InvalidInterval();
        if (_newMaxAge > MAX_COMMIT_AGE) revert InvalidInterval();
        uint256 cutoff = block.timestamp > maxCommitAge ? block.timestamp - maxCommitAge : 0;
        if (cutoff > _commitExpiredBefore) _commitExpiredBefore = cutoff;
        maxCommitAge = _newMaxAge;
        emit MaxCommitAgeUpdated(_newMaxAge);
    }

    /**
     * @dev Allows owner to update the largest price move a publisher can make (and the handover anchor step bound).
     * @param _newMaxPriceMoveBps The new limit in basis points of the last price and of the asset's anchor (`ownerAnchorPrices`).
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
        delete commitExpiresAt[_assetId];
        delete slotTimestamps[_assetId];
        delete slotExpiresAt[_assetId];
        delete lastCommitTimestamp[_assetId];
        delete latestPrices[_assetId];
        delete ownerAnchorPrices[_assetId];
        delete _lastPublisherPrices[_assetId];
        delete _anchorCommits[_assetId];
        delete _lastAnchorRevealWindow[_assetId];
        delete _lastAnchorCommitTime[_assetId];
        delete _lastPublisherCommitTime[_assetId];
        delete _referencePrices[_assetId];
        delete _latestRevealer[_assetId];
        _assetGeneration[_assetId] += 1;
        _priceUpdatesFrom[_assetId] = _priceUpdates[_assetId].length;

        emit AssetRemoved(_assetId);
    }

    /**
     * @notice How many retained price updates the asset's current registration has in history
     *         (superseded reveals are omitted, and only the last reveal within a given timestamp
     *         second is retained).
     */
    function priceUpdateCount(bytes32 _assetId) external view returns (uint256) {
        return _priceUpdates[_assetId].length - _priceUpdatesFrom[_assetId];
    }

    /**
     * @notice The retained reveal at position `_i` of the asset's current registration (0 is the
     *         oldest; superseded reveals are omitted, and only the last reveal within a given
     *         timestamp second is retained).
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
     * @dev Lists a reveal. A second reveal in the same second replaces the history entry for subsequent
     *      funding intervals (live `getPrice()` serves whichever price was current for each tx).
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
     * @dev Rejects a commit cadence longer than the smallest staleness bound of all registered-market
     * adapters reading this oracle (including paused markets; `minActiveMaxAge` scans every
     * registered market with a non-zero `maxAge`): the price would go stale before the next one could be revealed.
     * Each publisher has per-generation commit and price-moving reveal spacing (`_lastCommitByPublisher`,
     * `_lastRevealByPublisher` with same-price refreshes exempt) on the shared publisher slot (which
     * permits self-overwrite, replacement once the prior maker's shield expires or is cleared by the
     * bounded-adapter back-to-back recommit guard, or replacement by an anchor setter outside handover),
     * alongside a separate handover anchor slot (`_anchorCommits`, exempt from
     * `minTimeInterval`). For a single uncontended publisher refreshing sequentially, its next commit
     * follows its current one by at least `max(interval, delay)` (so it does not overwrite its
     * unrevealed commit) and its reveal follows by `delay`, giving an uncontended single-publisher floor
     * of `max(interval, delay) + delay` from the commit that stamps the current price. Note that this
     * floor is not the worst case across handover lockouts, bounded-adapter eviction holds, or
     * multi-publisher contention and does not alone guarantee a timely refresh (operators must budget
     * additional margin, e.g. via `SafeOiCaps.requireSafeOracleCadence`). Adapters without a bound do not count.
     * In a handover window an anchor publisher reveal must also land at most handoverPriceBound() after
     * its commit (updatePrices), so twice the delay must stay below that bound, with or without a
     * registry: the reveal window is then longer than the delay. MarketRegistry checks the same when it
     * lists an adapter and minActiveMaxAge reads the maxAge it validated then; setMarketRegistry, the
     * other way the bound can shrink, runs this check, so it holds whatever is listed later.
     */
    function _checkCadence(uint256 _interval, uint256 _delay) internal view {
        address registry = marketRegistry;
        if (registry != address(0)) {
            uint256 smallestMaxAge = ICuOracleFreshness(registry).minActiveMaxAge(address(this));
            uint256 cadence = (_interval > _delay ? _interval : _delay) + _delay;
            if (smallestMaxAge != 0 && cadence > smallestMaxAge) {
                revert CadenceExceedsFreshness(cadence, smallestMaxAge);
            }
        }
        uint256 bound = handoverPriceBound();
        if (2 * _delay >= bound) revert RevealWindowTooShort(_delay, bound);
    }

    /// @dev Whether `p` currently holds `allowedRoles`, is not `anchorPublisher` (I-2: an anchor
    ///      publisher also holding `allowedRoles` cannot bind itself), and is not suspended in the open
    ///      handover window.
    function _boundsAnchorStep(address p) internal view returns (bool) {
        return p != anchorPublisher && allowedRoles[p] && !_suspendedInWindow(p);
    }

    /**
     * @dev Bounds an anchor publisher reveal in a handover window, then moves the anchor:
     * - within maxPriceMoveBps of the current anchor, of `_referencePrices` when `_boundsAnchorStep(ref.revealer)`
     *   holds, and of `latestPrices[_assetId].price` when `_boundsAnchorStep(_latestRevealer[_assetId])` holds
     *   (I-1: a publisher suspended in an earlier window still bounds the anchor once unsuspended in a later
     *   window, without allowing a suspended publisher to overwrite an honest publisher's `_referencePrices`
     *   mid-window). `_referencePrices` is a single entry overwritten by every published (non-superseded)
     *   non-suspended revealer (including the anchor publisher itself), so each last-price check is skipped
     *   whenever its writer equals `anchorPublisher` (I-2), lacks `allowedRoles`, or is suspended;
     * - while a publisher published (non-superseded) a reveal within HANDOVER_PUBLISHER_PRICE_TTL, within
     *   half of maxPriceMoveBps of the latest publisher price (when `_boundsAnchorStep(pp.publisher)` holds).
     *   Superseded publisher reveals do not refresh `_lastPublisherPrices`, so a publisher whose reveals are
     *   continuously superseded stops imposing the half-band constraint after HANDOVER_PUBLISHER_PRICE_TTL;
     *   `_referencePrices` and `_latestRevealer` continue imposing the full-band constraint while their
     *   writers satisfy `_boundsAnchorStep`. The half-band rule limits ONLY subsequent eligible reveals
     *   of `anchorPublisher` while that fresh non-suspended publisher reference remains active (within
     *   HANDOVER_PUBLISHER_PRICE_TTL and satisfying `_boundsAnchorStep`); it does NOT keep the anchor
     *   continuously within half a band of the publisher price, since an ordinary publisher reveal can
     *   immediately establish up to a full band (`maxPriceMoveBps`) of separation from the current
     *   anchor. A publisher reveals within the anchor band, so the anchor publisher can follow the
     *   publishers' price in full maxPriceMoveBps steps (one per publisher reveal); against a publisher
     *   publishing the real price R, any subsequent eligible anchor reveal while that non-suspended
     *   publisher reference remains active must land within b / 2 of R (with b = maxPriceMoveBps),
     *   which the publisher can reveal again ((1 - b/2)(1 + b) >= 1) instead of being drifted away.
     *   Without the half-band rule
     *   each step could compound a (1 - b)(1 + b) = 1 - b^2 drift, and steps between two reveals would compound fully;
     * - at most once per HANDOVER_ANCHOR_STEP_INTERVAL. A reveal at exactly the current anchor (a refresh)
     *   does not move it, so it is not a step: it is exempt from the interval and does not restart it (only
     *   reveals that change the anchor count), so it keeps the index fresh between steps whatever the
     *   markets' maxAge and never lets a move come sooner. A refresh is still subject to the commit-reveal
     *   delay, the handoverPriceBound() commitment age, the last-price band (when applicable) and the
     *   half-band rule above;
     * - within maxHandoverDriftBps of the anchor at the start of the window, which caps what the anchor
     *   publisher can do with no publisher revealing at all.
     * A price revealed by an account that is suspended in the window (suspendPublisher), equals
     * `anchorPublisher` (I-2), or lacks `allowedRoles` (`!allowedRoles[p]`) counts neither as a last-price
     * reference nor for the half-band rule: the anchor publisher is then bounded as with a silent publisher,
     * so it can step a full band per interval.
     */
    function _checkHandoverAnchorStep(bytes32 _assetId, uint256 _price) internal {
        uint256 band = maxPriceMoveBps;
        uint256 anchor = ownerAnchorPrices[_assetId];
        ReferencePrice storage ref = _referencePrices[_assetId];
        if (_boundsAnchorStep(ref.revealer)) _checkPriceMove(ref.price, _price, band);
        if (_boundsAnchorStep(_latestRevealer[_assetId])) _checkPriceMove(latestPrices[_assetId].price, _price, band);
        _checkPriceMove(anchor, _price, band);
        PublisherPrice storage pp = _lastPublisherPrices[_assetId];
        if (
            pp.price != 0 && block.timestamp <= pp.revealedAt + HANDOVER_PUBLISHER_PRICE_TTL
                && _boundsAnchorStep(pp.publisher)
        ) {
            _checkPriceMove(pp.price, _price, band / 2);
        }
        // A refresh at the current anchor does not move it: it keeps the index fresh between steps, is not
        // a step, and leaves the step clock (anchorMovedAt) alone, so it never lets the next move come sooner
        if (_price == anchor) return;
        uint256 nextStepAt = anchorMovedAt[_assetId] + HANDOVER_ANCHOR_STEP_INTERVAL;
        if (block.timestamp < nextStepAt) revert AnchorStepTooSoon(nextStepAt);

        WindowAnchor storage w = _windowAnchors[_assetId];
        uint256 window = handoverWindow;
        if (w.window != window) {
            w.window = window;
            w.price = anchor;
        }
        uint256 start = w.price;
        uint256 drift = _price > start ? _price - start : start - _price;
        if (drift > Calculations.mulDiv(start, maxHandoverDriftBps, BPS_DENOMINATOR)) {
            revert HandoverDriftTooLarge(start, _price);
        }

        ownerAnchorPrices[_assetId] = _price;
        anchorMovedAt[_assetId] = block.timestamp;
    }

    /**
     * @dev Non-reverting handover anchor step for superseded cross-slot anchor reveals: applies the
     *      same bounds as _checkHandoverAnchorStep, plus a dual-band overlap guard ensuring at least one
     *      price remains simultaneously within `maxPriceMoveBps` of both `latestPrices[_assetId].price`
     *      and the new anchor (so a superseded reveal followed by anchor silence cannot leave regular
     *      publishers without a valid overlap price to refresh; operational timely-refresh sizing
     *      requires the eviction-hold margin `2 * max(minTimeInterval, minCommitRevealDelay) + hold +
     *      minCommitRevealDelay <= minAge`, enforced by `SafeOiCaps.requireSafeOracleCadence`, where
     *      `hold = min(2 * minCommitRevealDelay + 60s, handoverPriceBound() - minCommitRevealDelay)`).
     *      Commits writes only after every check passes.
     */
    function _tryHandoverAnchorStep(bytes32 _assetId, uint256 _price) internal returns (bool) {
        uint256 band = maxPriceMoveBps;
        uint256 anchor = ownerAnchorPrices[_assetId];
        ReferencePrice storage ref = _referencePrices[_assetId];
        if (_boundsAnchorStep(ref.revealer) && !_withinPriceMove(ref.price, _price, band)) return false;
        if (_boundsAnchorStep(_latestRevealer[_assetId]) && !_withinPriceMove(latestPrices[_assetId].price, _price, band)) {
            return false;
        }
        if (!_withinPriceMove(anchor, _price, band)) return false;
        // R5-L-8: A superseded reveal does not update `latestPrices[_assetId].price`. Reject moving the
        // anchor if the closed intervals [live ± floor(live*band/10000)] and [_price ± floor(_price*band/10000)]
        // would become disjoint, leaving no valid price for regular publishers.
        uint256 live = latestPrices[_assetId].price;
        if (live != 0) {
            uint256 lo = live < _price ? live : _price;
            uint256 hi = live < _price ? _price : live;
            uint256 dLo = Calculations.mulDiv(lo, band, BPS_DENOMINATOR);
            uint256 dHi = Calculations.mulDiv(hi, band, BPS_DENOMINATOR);
            if (hi - lo > dLo && hi - lo - dLo > dHi) return false;
        }
        PublisherPrice storage pp = _lastPublisherPrices[_assetId];
        if (
            pp.price != 0 && block.timestamp <= pp.revealedAt + HANDOVER_PUBLISHER_PRICE_TTL
                && _boundsAnchorStep(pp.publisher) && !_withinPriceMove(pp.price, _price, band / 2)
        ) {
            return false;
        }
        if (_price == anchor) return false;
        if (block.timestamp < anchorMovedAt[_assetId] + HANDOVER_ANCHOR_STEP_INTERVAL) return false;

        WindowAnchor storage w = _windowAnchors[_assetId];
        uint256 window = handoverWindow;
        uint256 start = w.window == window ? w.price : anchor;
        uint256 drift = _price > start ? _price - start : start - _price;
        if (drift > Calculations.mulDiv(start, maxHandoverDriftBps, BPS_DENOMINATOR)) return false;

        if (w.window != window) {
            w.window = window;
            w.price = anchor;
        }
        ownerAnchorPrices[_assetId] = _price;
        anchorMovedAt[_assetId] = block.timestamp;
        return true;
    }

    function _withinPriceMove(uint256 _previousPrice, uint256 _newPrice, uint256 _bps) internal pure returns (bool) {
        if (_previousPrice == 0) return false;
        uint256 move = _newPrice > _previousPrice ? _newPrice - _previousPrice : _previousPrice - _newPrice;
        return move <= Calculations.mulDiv(_previousPrice, _bps, BPS_DENOMINATOR);
    }

    /**
     * @dev Rejects a price when there is no reference price and any move above `_bps` of it.
     * Applied against the asset's last price and against the asset's anchor (`ownerAnchorPrices`), however old that is.
     * @param _previousPrice The reference price (last price or asset anchor), or zero if there is none.
     * @param _newPrice The price being revealed.
     * @param _bps The largest move, in bps of the reference price.
     */
    function _checkPriceMove(uint256 _previousPrice, uint256 _newPrice, uint256 _bps) internal pure {
        if (!_withinPriceMove(_previousPrice, _newPrice, _bps)) {
            revert PriceMoveTooLarge(_previousPrice, _newPrice);
        }
    }
}
