//SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// @dev Applies SEQUENCER_GRACE_PERIOD after sequencer restarts and per-symbol priceStalePeriods for price staleness.

import {Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {HandoverOwnable} from "../Libraries/HandoverOwnable.sol";
import {Calculations} from "../Libraries/Calculations.sol";
import {AggregatorV3Interface, AggregatorInterface} from "./Interfaces/AggregatorV3Interface.sol";

interface IAggregatorProxyPhase {
    function phaseAggregators(uint16 phaseId) external view returns (address);
}

// --- Errors ---
error ChainlinkOracle_NoPriceFeed();
error ChainlinkOracle_ZeroPrice();
error Oracle_InvalidAddress();
error Oracle_IncompatibleFeed();
error SequencerDown();
error PriceIsStale();
error Oracle_StalePeriodNotSet();
error GracePeriodNotOver();
error PriceOutOfBounds();
error Oracle_RenounceOwnershipDisabled();
error Oracle_ProbeOutOfGas();

/**
 * @title Oracle
 * @dev This contract retrieves asset prices using Chainlink Price Feeds.
 * It includes a check for L2 sequencer uptime to prevent stale prices.
 * Every owner function (feeds, base units, sequencer feed, stale periods) reverts while an ownership
 * transfer is pending (HandoverOwnable), so an outgoing owner cannot repoint a feed before the new
 * owner accepts.
 */
contract Oracle is HandoverOwnable {
    mapping(string => AggregatorV3Interface) public priceFeeds;
    mapping(string => uint256) public baseUnits;
    /// @notice Maximum age of a price update per feed. There is no default: a feed whose period was
    ///         never set cannot be read, so each period must be set from that feed's heartbeat.
    mapping(string => uint256) public priceStalePeriods;
    AggregatorV3Interface public sequencerUptimeFeed;

    /// @notice Grace period to wait after sequencer comes back online before trusting prices
    /// @dev Recommended by Chainlink to avoid stale prices right after sequencer restarts
    uint256 public constant SEQUENCER_GRACE_PERIOD = 3600; // 1 hour
    /// @notice Most rounds priceResumedAt walks back through to find the end of an unreadable period.
    ///         A feed that prints more rounds than this inside the caller's window needs
    ///         recordPriceResume to be called for the recovery to stay reported.
    uint256 public constant RESUME_LOOKBACK_ROUNDS = 256;
    /// @notice Maximum allowed per-symbol price staleness period (30 days).
    uint256 public constant MAX_STALE_PERIOD = 30 days;
    /// @notice How far back a recovery is still looked for when it is recorded in storage (by
    ///         recordPriceResume and by the owner setters). Callers of priceResumedAt may ask for any
    ///         window up to this.
    uint256 public constant RESUME_RETENTION = 1 hours;

    /// @notice Latest recorded time at which a token's price became readable again: found on the feed
    ///         by recordPriceResume or before an owner change, or the time of an owner change (new
    ///         feed, longer stale period) that itself made the price readable. When
    ///         `priceStalePeriods[_tokenSymbol] != 0`, on an unacknowledged aggregator phase mismatch,
    ///         `priceResumedAt` (when called with `_within != 0`; `_within == 0` returns 0) and
    ///         `recordPriceResume` report `block.timestamp` even if the price is currently unreadable —
    ///         including when a nonzero `feedPhase` was recorded and `latestRoundData()` reverts (so
    ///         `_latestPhase` returns 0, reporting a recovery "now"). When
    ///         `priceStalePeriods[_tokenSymbol] == 0`, `_resumeTime` / `_scanResume` return 0.
    mapping(string => uint256) public priceRestoredAt;
    /// @notice Latest recorded end of a sequencer grace period: the grace end a replaced uptime feed
    ///         reported, the time of an uptime feed change that itself made prices readable, or a grace
    ///         end that the current uptime feed still shows (persisted by `recordSequencerResume`). On
    ///         an unacknowledged sequencer phase mismatch, `sequencerGraceEndsAt` returns at least
    ///         `block.timestamp` even if prices are unreadable.
    uint256 public sequencerRestoredAt;

    /// @dev The feed and stale period a token's price was read with from `from` until the next entry.
    struct FeedEpoch {
        AggregatorV3Interface feed;
        uint64 from;
        uint256 stalePeriod;
        uint80 endRoundId;
    }

    /// @dev The sequencer uptime feed (zero: none) prices were read with from `from` until the next entry.
    struct UptimeEpoch {
        AggregatorV3Interface feed;
        uint64 from;
        uint80 endRoundId;
    }

    /// @notice Per token: every setting (feed, stale period) its price was read with and since when.
    ///         A past moment is classified as readable or not under the settings of that moment, so a
    ///         change never reclassifies the time before it. No entry covers the time before the token
    ///         was first set up, which counts as unreadable; so does an entry without a feed or with a
    ///         zero stale period.
    mapping(string => FeedEpoch[]) public feedEpochs;
    /// @notice Every sequencer uptime feed setting and since when. Before the first entry there was
    ///         no uptime feed.
    UptimeEpoch[] public uptimeEpochs;
    /// @notice Whether the token has had both a feed and a stale period at some point. A change that
    ///         makes the price of such a token readable is a recovery (priceRestoredAt).
    mapping(string => bool) public priceConfigured;
    /// @notice Last acknowledged Chainlink aggregator phase per token symbol. When
    ///         `priceStalePeriods[_tokenSymbol] != 0`, any proxy phase upgrade holds the reaction
    ///         window open until either permissionless `recordPriceResume(symbol)` runs while the price
    ///         is readable and the sequencer is up (calls while the price is unreadable or the
    ///         sequencer is down/in grace period have no effect on `feedPhase`) or an owner setter
    ///         (`setPriceFeed` / `setPriceStalePeriodForToken`, via `keepsPriceRecovery`) acknowledges
    ///         the phase on feed replacement or while the price is readable after the change (when
    ///         `priceStalePeriods[_tokenSymbol] == 0`, `_resumeTime` / `_scanResume` return 0).
    mapping(string => uint16) public feedPhase;
    /// @notice Highest observed Chainlink aggregator phase per feed address (initialized on setPriceFeed).
    mapping(address => uint16) public feedMaxObservedPhase;
    /// @notice Timestamp at which a same-feed phase upgrade was first observed (bounds pre-upgrade history).
    mapping(address => mapping(uint16 => uint256)) public feedPhaseObservedAt;
    /// @notice Highest known round ID per (feed, phase) used as fallback anchor across phase upgrades.
    mapping(address => mapping(uint16 => uint80)) public feedPhaseLastRound;
    /// @notice Previous observed phase before a given phase for a feed.
    mapping(address => mapping(uint16 => uint16)) public feedPrevPhase;
    /// @notice Last acknowledged Chainlink aggregator phase of the sequencer uptime feed.
    uint16 public sequencerFeedPhase;

    // --- Events ---
    event PriceFeedSet(string indexed tokenSymbol, address indexed priceFeedAddress);
    event BaseUnitSet(string indexed tokenSymbol, uint256 baseUnit);
    event SequencerUptimeFeedSet(address indexed uptimeFeedAddress);
    event PriceStalePeriodSetForToken(string indexed tokenSymbol, uint256 newStalePeriod);
    event PriceRestoredAtRecorded(string indexed tokenSymbol, uint256 restoredAt);
    event SequencerRestoredAtRecorded(uint256 restoredAt);

    constructor() Ownable(msg.sender) {}

    // --- Price Oracle Functions ---

    /**
     * @notice Gets the price of a token, normalized to 18 decimals.
     * @param _tokenSymbol The symbol of the token (e.g., "ETH").
     * @return The price normalized to 10**18.
     */
    function getPrice(string memory _tokenSymbol) external view returns (uint256) {
        AggregatorV3Interface priceFeed = priceFeeds[_tokenSymbol];
        if (address(priceFeed) == address(0)) revert ChainlinkOracle_NoPriceFeed();
        
        uint256 feedDecimals = priceFeed.decimals();
        (uint256 price, ) = _getLatestPrice(_tokenSymbol);

        // Normalize price to 18 decimals
        return _normalizeTo1e18(price, feedDecimals);
    }

    /**
     * @notice Time at which the grace period after the latest sequencer restart ends.
     * @dev ClearingHouse keeps liquidations closed for a reaction window after it, so traders can top
     *      up positions the index moved while getPrice reverted. The later of the current uptime
     *      feed's grace end and sequencerRestoredAt, which keeps the time across uptime feed changes.
     *      On an unacknowledged sequencer phase mismatch, returns at least `block.timestamp` even if
     *      the sequencer is down or the price is unreadable.
     * @return The end of the grace period, or 0 when no uptime feed is or was set.
     */
    function sequencerGraceEndsAt() external view returns (uint256) {
        uint256 endsAt = sequencerRestoredAt;
        if (address(sequencerUptimeFeed) != address(0)) {
            (uint80 roundId, , uint256 sequencerStartedAt, , ) = sequencerUptimeFeed.latestRoundData();
            if (sequencerStartedAt + SEQUENCER_GRACE_PERIOD > endsAt) endsAt = sequencerStartedAt + SEQUENCER_GRACE_PERIOD;
            if (uint16(roundId >> 64) != sequencerFeedPhase && block.timestamp > endsAt) {
                endsAt = block.timestamp;
            }
        }
        return endsAt;
    }

    /**
     * @notice Acknowledges a sequencer uptime feed phase upgrade and persists the current grace end.
     *         Callable by anyone once the sequencer is UP and past its grace period.
     */
    function recordSequencerResume() external {
        AggregatorV3Interface feed = sequencerUptimeFeed;
        if (address(feed) == address(0)) return;
        (bool blocked, uint256 graceEndsAt) = _sequencerState();
        if (blocked) return;
        (bool ok, uint80 roundId) = _tryLatestRoundId(feed);
        if (!ok) return;
        uint16 phase = uint16(roundId >> 64);
        if (phase != sequencerFeedPhase) {
            sequencerFeedPhase = phase;
            if (block.timestamp > graceEndsAt) graceEndsAt = block.timestamp;
        }
        if (graceEndsAt > sequencerRestoredAt) {
            sequencerRestoredAt = graceEndsAt;
            emit SequencerRestoredAtRecorded(graceEndsAt);
        }
    }

    /**
     * @notice Time at which the token's price became readable again after it was last unreadable,
     *         when that was less than `_within` seconds ago.
     * @dev ClearingHouse keeps liquidations closed for a reaction window after it, as after the
     *      sequencer grace period, so traders can top up positions the index moved while getPrice
     *      reverted. The later of the recovery found on the current feed (_resumeTime) and
     *      priceRestoredAt, which keeps a recovery across feed and stale period changes and past the
     *      scan's round limit. On an unacknowledged phase mismatch (`_latestPhase != feedPhase`) with
     *      a non-zero `priceStalePeriods[_tokenSymbol]`, returns `block.timestamp` (when `_within != 0`)
     *      even if the price is currently unreadable, including when a nonzero `feedPhase` was recorded
     *      and `latestRoundData()` reverts (yielding `_latestPhase == 0 != feedPhase` and reporting a
     *      recovery "now").
     * @param _tokenSymbol The symbol of the token (e.g., "USDC").
     * @param _within How far back, in seconds, a recovery is still reported.
     * @return The time of the latest recovery within `_within`, or 0.
     */
    function priceResumedAt(string memory _tokenSymbol, uint256 _within) external view returns (uint256) {
        uint256 resumed = _resumeTime(_tokenSymbol, _within);
        uint256 recorded = priceRestoredAt[_tokenSymbol];
        if (recorded > resumed && recorded <= block.timestamp && block.timestamp - recorded < _within) {
            resumed = recorded;
        }
        return resumed;
    }

    /**
     * @notice Records the recovery found for a token now (including acknowledging a Chainlink proxy
     *         phase upgrade, which opens one reaction window from this call), so it stays reported
     *         after RESUME_LOOKBACK_ROUNDS later rounds. Callable by anyone; keepers should call this
     *         whenever LiquidationReactionWindow() is observed after a Chainlink phase upgrade. Has no
     *         effect on `feedPhase` while the price is unreadable or the sequencer is down/in grace.
     *         Note: if a non-zero `feedPhase` and a non-zero `priceStalePeriods[_tokenSymbol]` are set
     *         and `latestRoundData()` reverts, `_resumeTime` returns `block.timestamp` (via
     *         `_latestPhase == 0 != feedPhase`), so `recordPriceResume` records `priceRestoredAt =
     *         block.timestamp` — starting the reaction window at the call timestamp rather than at
     *         actual recovery time (a call more than the reaction window before recovery leaves no
     *         window on recovery; when `priceStalePeriods[_tokenSymbol] == 0`, `_resumeTime` returns 0
     *         and no call-time reaction window is recorded).
     * @param _tokenSymbol The symbol of the token (e.g., "USDC").
     */
    function recordPriceResume(string memory _tokenSymbol) external {
        _recordRestored(_tokenSymbol, _resumeTime(_tokenSymbol, RESUME_RETENTION));
        if (_priceReadable(_tokenSymbol)) {
            AggregatorV3Interface feed = priceFeeds[_tokenSymbol];
            (bool ok, uint80 roundId) = _tryLatestRoundId(feed);
            if (ok) {
                feedPhase[_tokenSymbol] = uint16(roundId >> 64);
                _observeRound(address(feed), roundId);
            }
        }
    }

    function _observeRound(address feed, uint80 roundId) internal {
        if (feed == address(0) || roundId == 0) return;
        uint16 phase = uint16(roundId >> 64);
        if (phase == 0) return;
        if (roundId > feedPhaseLastRound[feed][phase]) {
            feedPhaseLastRound[feed][phase] = roundId;
        }
        uint16 maxP = feedMaxObservedPhase[feed];
        if (maxP == 0) {
            feedMaxObservedPhase[feed] = phase;
        } else if (phase > maxP) {
            feedPrevPhase[feed][phase] = maxP;
            feedMaxObservedPhase[feed] = phase;
            if (feedPhaseObservedAt[feed][phase] == 0) {
                feedPhaseObservedAt[feed][phase] = block.timestamp;
            }
        }
    }

    function _tryLatestRoundId(AggregatorV3Interface feed) internal view returns (bool ok, uint80 id) {
        if (address(feed) == address(0)) return (false, 0);
        uint256 g = gasleft();
        try feed.latestRoundData() returns (uint80 rId, int256, uint256, uint256, uint80) {
            return (true, rId);
        } catch {
            _requireGas(g);
            return (false, 0);
        }
    }

    function _latestRoundId(AggregatorV3Interface feed) internal view returns (uint80) {
        (, uint80 id) = _tryLatestRoundId(feed);
        return id;
    }

    function _latestPhase(AggregatorV3Interface feed) internal view returns (uint16) {
        return uint16(_latestRoundId(feed) >> 64);
    }

    function _resumeTime(string memory _tokenSymbol, uint256 _within) internal view returns (uint256) {
        AggregatorV3Interface feed = priceFeeds[_tokenSymbol];
        if (
            address(feed) != address(0) && priceStalePeriods[_tokenSymbol] != 0
                && _latestPhase(feed) != feedPhase[_tokenSymbol]
        ) {
            return _within != 0 ? block.timestamp : 0;
        }
        return _scanResume(_tokenSymbol, _within);
    }

    /**
     * @dev Walks back from the latest round while the rounds are younger than `_within`, through at
     *      most RESUME_LOOKBACK_ROUNDS rounds, and returns the updatedAt of the first round that ended
     *      an unreadable period: one that landed more than the stale period after the round before
     *      it, or whose previous round getPrice could not have read (non-positive answer, incomplete
     *      or carried-over round, answer at or outside the aggregator's bounds). Each gap is judged
     *      under the settings in force just before the later round landed (feedEpochs), as
     *      priceLiveSeconds judges it, so a later change of the stale period never reclassifies it:
     *      a gap read under a disabled (zero) stale period is not one this round ended, since the
     *      change re-enabling the price is the recovery (priceRestoredAt), and the walk stops at a
     *      round that landed before the current feed was in force, whose recoveries were recorded when
     *      the feed changed. Only readable rounds are walked, so a round that left the price
     *      unreadable never starts the clock. Returns 0 when no such round is found, when the latest
     *      round is itself unreadable, when no feed or stale period is set, or when a previous round
     *      cannot be fetched (e.g. the first round of a new aggregator phase).
     */
    function _scanResume(string memory _tokenSymbol, uint256 _within) internal view returns (uint256) {
        AggregatorV3Interface priceFeed = priceFeeds[_tokenSymbol];
        uint256 staleNow = priceStalePeriods[_tokenSymbol];
        if (staleNow == 0 || address(priceFeed) == address(0)) return 0;
        FeedEpoch[] storage epochs = feedEpochs[_tokenSymbol];
        // Cursor into the settings: the walk goes back in time, so it only moves back
        uint256 k = epochs.length;
        (bool bounded, int256 minAnswer, int256 maxAnswer, bool broken) = _answerBounds(priceFeed);
        if (broken) return 0;
        uint80 roundId;
        uint256 updatedAt;
        uint256 g1 = gasleft();
        try priceFeed.latestRoundData() returns (
            uint80 latestId, int256 answer, uint256 startedAt, uint256 latestUpdatedAt, uint80 answeredInRound
        ) {
            if (
                !_roundReadable(latestId, answer, startedAt, answeredInRound, bounded, minAnswer, maxAnswer)
                    || startedAt > block.timestamp || latestUpdatedAt == 0 || latestUpdatedAt > block.timestamp
                    || block.timestamp - latestUpdatedAt > staleNow
            ) return 0;
            roundId = latestId;
            updatedAt = latestUpdatedAt;
        } catch {
            _requireGas(g1);
            return 0;
        }
        for (uint256 i = 0; i < RESUME_LOOKBACK_ROUNDS; i++) {
            if (roundId == 0 || updatedAt == 0 || updatedAt > block.timestamp || block.timestamp - updatedAt >= _within) {
                return 0;
            }
            uint256 g2 = gasleft();
            try priceFeed.getRoundData(roundId - 1) returns (
                uint80, int256 prevAnswer, uint256 prevStartedAt, uint256 prevUpdatedAt, uint80 prevAnsweredInRound
            ) {
                if (prevUpdatedAt == 0 || prevUpdatedAt > updatedAt) return 0;
                // The settings the price was read with just before this round landed
                while (k > 0 && epochs[k - 1].from >= updatedAt) k--;
                if (k == 0 || epochs[k - 1].feed != priceFeed) return 0;
                uint256 stalePeriod = epochs[k - 1].stalePeriod;
                if (stalePeriod != 0) {
                    if (
                        !_roundReadable(
                            roundId - 1, prevAnswer, prevStartedAt, prevAnsweredInRound, bounded, minAnswer, maxAnswer
                        )
                    ) return updatedAt;
                    if (updatedAt - prevUpdatedAt > stalePeriod) return updatedAt;
                }
                updatedAt = prevUpdatedAt;
            } catch {
                _requireGas(g2);
                return 0;
            }
            roundId--;
        }
        return 0;
    }

    /// @dev Whether a round passes the answer, metadata and bounds conditions of _getLatestPrice.
    function _roundReadable(
        uint80 roundId,
        int256 answer,
        uint256 startedAt,
        uint80 answeredInRound,
        bool bounded,
        int256 minAnswer,
        int256 maxAnswer
    ) internal pure returns (bool) {
        if (answer <= 0 || startedAt == 0 || answeredInRound < roundId) return false;
        return !bounded || (answer > minAnswer && answer < maxAnswer);
    }

    /// @dev The feed's live aggregator answer bounds, when it exposes them (as _getLatestPrice reads them).
    ///      `broken` tells that the feed names an aggregator whose bounds cannot be read by
    ///      `_readAggBounds` / `_readAggBoundWord` in history accounting. Note that `broken` does not
    ///      always make `getPrice` revert: e.g., an aggregator returning >32 bytes for `minAnswer` /
    ///      `maxAnswer` is rejected by `_readAggBoundWord` as `broken` in history, while `getPrice`
    ///      accepts it via Solidity ABI decoding (`I-5`).
    function _answerBounds(AggregatorV3Interface priceFeed)
        internal
        view
        returns (bool bounded, int256 minAnswer, int256 maxAnswer, bool broken)
    {
        uint256 g3 = gasleft();
        try priceFeed.aggregator() returns (address aggregatorAddr) {
            if (aggregatorAddr != address(0)) {
                return _readAggBounds(aggregatorAddr);
            }
        } catch { _requireGas(g3); }
    }

    /// @dev Per-phase answer bounds for historical round replay. On proxies that expose
    ///      `phaseAggregators(phase)`, a zero address or unreadable/malformed bounds (codeless
    ///      aggregator, failed bounds call where `_requireGas` passes, non-32-byte return, or
    ///      non-`int192` value) marks that phase broken (0 credit) rather than applying the live
    ///      aggregator's bounds; failed calls that leave less than half the pre-call gas revert
    ///      with `Oracle_ProbeOutOfGas()` via `_requireGas`. Two nuances: (a) if the backward walk
    ///      reaches a broken phase immediately preceding the current phase, traversal stops there so
    ///      earlier healthy phases also receive 0 credit (whereas after a skipped phase number
    ///      traversal continues); and (b) fallback to `_answerBounds(priceFeed)` happens only when the
    ///      `phaseAggregators(phase)` call reverts (not if it returns empty/malformed data, `I-4`).
    function _answerBoundsForPhase(AggregatorV3Interface priceFeed, uint16 phase)
        internal
        view
        returns (bool bounded, int256 minAnswer, int256 maxAnswer, bool broken)
    {
        if (phase == 0) return _answerBounds(priceFeed);
        uint256 g = gasleft();
        try IAggregatorProxyPhase(address(priceFeed)).phaseAggregators(phase) returns (address agg) {
            if (agg == address(0)) return (false, 0, 0, true);
            return _readAggBounds(agg);
        } catch {
            _requireGas(g);
            return _answerBounds(priceFeed);
        }
    }

    /// @dev Reads a single `int192` bound word (`minAnswer` / `maxAnswer`) from `aggregatorAddr`.
    ///      Failed calls revert with `Oracle_ProbeOutOfGas()` via `_requireGas(g)` whenever less
    ///      than half the pre-call gas remains (regardless of failure cause); otherwise failed
    ///      calls, non-32-byte returns, and values outside `[type(int192).min, type(int192).max]`
    ///      return `(false, 0)` so `_readAggBounds` marks the aggregator broken.
    function _readAggBoundWord(address aggregatorAddr, bytes4 selector) internal view returns (bool ok, int256 val) {
        uint256 g = gasleft();
        uint256 retLen;
        assembly ("memory-safe") {
            mstore(0, selector)
            ok := staticcall(gas(), aggregatorAddr, 0, 4, 0, 32)
            retLen := returndatasize()
            if and(ok, eq(retLen, 32)) {
                val := mload(0)
            }
        }
        if (!ok) {
            _requireGas(g);
            return (false, 0);
        }
        if (retLen != 32 || val < int256(type(int192).min) || val > int256(type(int192).max)) {
            return (false, 0);
        }
        return (true, val);
    }

    /// @dev Reads `minAnswer` and `maxAnswer` from `aggregatorAddr`. Codeless aggregators
    ///      (`aggregatorAddr.code.length == 0`), failed bounds calls where `_requireGas` passes
    ///      (failed calls leaving less than half the pre-call gas revert with
    ///      `Oracle_ProbeOutOfGas()` via `_requireGas`), non-32-byte returns, and non-`int192`
    ///      bounds all return `broken = true` (zero credit).
    function _readAggBounds(address aggregatorAddr)
        internal
        view
        returns (bool bounded, int256 minAnswer, int256 maxAnswer, bool broken)
    {
        if (aggregatorAddr.code.length == 0) return (false, 0, 0, true);
        (bool okLo, int256 lo) = _readAggBoundWord(aggregatorAddr, AggregatorInterface.minAnswer.selector);
        if (!okLo) return (false, 0, 0, true);
        (bool okHi, int256 hi) = _readAggBoundWord(aggregatorAddr, AggregatorInterface.maxAnswer.selector);
        if (!okHi) return (false, 0, 0, true);
        return (true, lo, hi, false);
    }

    /// @dev Called first in every catch block with the gas left before the call. A call that fails
    ///      because the caller gave too little gas leaves almost none of it; treating that as a feed
    ///      failure would let a caller choose the oracle's answer through its gas limit.
    function _requireGas(uint256 gasBefore) internal view {
        if (gasleft() < gasBefore / 2) revert Oracle_ProbeOutOfGas();
    }

    function _recordRestored(string memory _tokenSymbol, uint256 restoredAt) internal {
        if (restoredAt > priceRestoredAt[_tokenSymbol]) {
            priceRestoredAt[_tokenSymbol] = restoredAt;
            emit PriceRestoredAtRecorded(_tokenSymbol, restoredAt);
        }
    }

    /// @dev Whether getPrice(symbol) can be read now.
    function _priceReadable(string memory _tokenSymbol) internal view returns (bool) {
        uint256 g6 = gasleft();
        try this.getPrice(_tokenSymbol) returns (uint256) {
            return true;
        } catch {
            _requireGas(g6);
            return false;
        }
    }

    /// @dev Keeps a token's recovery time and its readability history across an owner change of its
    ///      feed or stale period: the recovery the old configuration shows is recorded first, and if
    ///      the change itself makes an unreadable price readable, the change is the recovery (also
    ///      when it re-enables a token whose stale period was set to zero). A symbol being configured
    ///      for the first time has nothing to recover from. The new settings start a FeedEpoch, so the
    ///      time before the change stays classified under the settings it was read with.
    modifier keepsPriceRecovery(string memory _tokenSymbol) {
        AggregatorV3Interface oldFeed = priceFeeds[_tokenSymbol];
        (bool oldOk, uint80 oldRound) = _tryLatestRoundId(oldFeed);
        uint256 restoredAt = _resumeTime(_tokenSymbol, RESUME_RETENTION);
        bool readableBefore = _priceReadable(_tokenSymbol);
        _;
        if (oldOk && (readableBefore || uint16(oldRound >> 64) == feedPhase[_tokenSymbol])) {
            _observeRound(address(oldFeed), oldRound);
        }
        bool readableAfter = _priceReadable(_tokenSymbol);
        if (!readableBefore && priceConfigured[_tokenSymbol] && readableAfter) {
            restoredAt = block.timestamp;
        }
        AggregatorV3Interface feed = priceFeeds[_tokenSymbol];
        uint256 stalePeriod = priceStalePeriods[_tokenSymbol];
        if (stalePeriod != 0 && address(feed) != address(0)) priceConfigured[_tokenSymbol] = true;
        (bool curOk, uint80 curRound) = _tryLatestRoundId(feed);
        if (curOk && (feed != oldFeed || readableAfter)) {
            feedPhase[_tokenSymbol] = uint16(curRound >> 64);
            _observeRound(address(feed), curRound);
        } else if (!curOk && feed != oldFeed) {
            feedPhase[_tokenSymbol] = 0;
        }
        FeedEpoch[] storage epochs = feedEpochs[_tokenSymbol];
        uint256 n = epochs.length;
        // Several changes in one block leave one entry: only the last settings are ever read with
        if (n != 0 && epochs[n - 1].from == block.timestamp) {
            epochs[n - 1].feed = feed;
            epochs[n - 1].stalePeriod = stalePeriod;
        } else {
            if (n != 0) {
                epochs[n - 1].endRoundId =
                    (oldOk && epochs[n - 1].feed == oldFeed) ? oldRound : _latestRoundId(epochs[n - 1].feed);
            }
            epochs.push(FeedEpoch(feed, uint64(block.timestamp), stalePeriod, 0));
        }
        _recordRestored(_tokenSymbol, restoredAt);
    }

    /// @dev Whether the uptime feed blocks getPrice now (down, in its grace period or unreadable), and
    ///      the end of its grace period when it does not.
    function _sequencerState() internal view returns (bool blocked, uint256 graceEndsAt) {
        if (address(sequencerUptimeFeed) == address(0)) return (false, 0);
        uint256 g7 = gasleft();
        try sequencerUptimeFeed.latestRoundData() returns (uint80, int256 answer, uint256 startedAt, uint256, uint80) {
            if (answer != 0 || startedAt == 0 || startedAt > block.timestamp) return (true, 0);
            if (block.timestamp - startedAt <= SEQUENCER_GRACE_PERIOD) return (true, 0);
            return (false, startedAt + SEQUENCER_GRACE_PERIOD);
        } catch {
            _requireGas(g7);
            return (true, 0);
        }
    }

    /**
     * @notice Gets the price of an underlying asset, normalized for its base unit.
     * @param _tokenSymbol The symbol of the token (e.g., "USDC").
     * @return The normalized price.
     */
    function getUnderlyingPrice(string memory _tokenSymbol) external view returns (uint256) {
        AggregatorV3Interface priceFeed = priceFeeds[_tokenSymbol];
        if (address(priceFeed) == address(0)) revert ChainlinkOracle_NoPriceFeed();
        
        uint256 feedDecimals = priceFeed.decimals();
        (uint256 price, ) = _getLatestPrice(_tokenSymbol);

        uint256 normalizedPrice = _normalizeTo1e18(price, feedDecimals);
        uint256 baseUnit = baseUnits[_tokenSymbol];
        require(baseUnit != 0, "Oracle: base unit not set");
        uint256 value = Calculations.mulDiv(normalizedPrice, 1e18, baseUnit);
        if (value == 0) revert ChainlinkOracle_ZeroPrice();
        return value;
    }

    /**
     * @notice Returns the moment from which getPrice(symbol) has been unreadable: the last moment at
     *         which it could be read (or earlier if a Chainlink phase upgrade is not yet acknowledged).
     * @dev Read from the same history as priceLiveSeconds, so it is the start of the current
     *      unreadable period only: a round that went stale, was restored by a longer stale period and
     *      went stale again is unreadable since the second time, and a price disabled by a zero stale
     *      period is unreadable since it was disabled (or since it went stale before that). When a
     *      Chainlink phase upgrade has not yet been acknowledged, solo seconds on the unacknowledged
     *      phase are not credited (and skipped phases credit 0), so the returned `lastLive` timestamp
     *      can be earlier than the last moment `getPrice` was readable. Likewise, if the current feed
     *      call reverts or its rounds cannot be fetched, `_scan` falls back to earlier `feedEpochs`,
     *      which can date the outage to an older feed change. Returns 0 when the price is readable, or
     *      when no readable moment is found (never set up, or no readable rounds can be fetched across
     *      recorded epochs).
     * @param _tokenSymbol The symbol of the token (e.g., "USDC").
     * @return since Timestamp from which the price has been unreadable, or 0.
     */
    function priceUnavailableSince(string memory _tokenSymbol) public view returns (uint256 since) {
        if (_priceReadable(_tokenSymbol)) return 0;
        uint256[] memory starts = new uint256[](1);
        uint256[] memory ends = new uint256[](1);
        ends[0] = block.timestamp;
        Scan memory s = _scan(_tokenSymbol, starts, ends, 1, RESUME_LOOKBACK_ROUNDS, RESUME_LOOKBACK_ROUNDS);
        return s.lastLive;
    }

    /**
     * @notice Seconds of (`_from`, `_to`] in which getPrice(symbol) could be read.
     * @dev ClearingHouse markets accrue funding and the holding fee over these seconds only, capped
     *      by callers at 1 hour per settlement (`vAMM.MAX_FUNDING_ELAPSED` passed as `_cap`), so
     *      within that 1-hour cap every readable interval since a market's last accrual is charged
     *      and every unreadable one is left out, however many of each there were and whether the
     *      price is readable now or not.
     *      Each moment is classified under the settings it was read with (feedEpochs, uptimeEpochs):
     *      - the token's feed round current at that moment had a positive answer inside that phase's
     *        aggregator bounds, was complete, and was at most the stale period old;
     *      - the sequencer uptime feed, when one was set, reported the sequencer up for more than
     *        the grace period.
     *      Rounds are walked back in a single descending pass under a shared read budget (at most
     *      RESUME_LOOKBACK_ROUNDS price and uptime reads); time the walk does not reach within that
     *      limit counts as unreadable. If this `Oracle` contract has no earlier phase recorded and
     *      reachable within its bounds/budget, time before the oldest round it could read counts as
     *      readable when that oldest round is readable (`W_ALLOW_TAIL | W_NO_EARLIER |
     *      W_LAST_READABLE`) — "no earlier phase" and "oldest round" refer to what this contract has
     *      recorded and could read within its bounds/budget, not necessarily the full upstream
     *      Chainlink feed history. Across Chainlink phase upgrades (`phase == prev + 1`), the
     *      pre-acknowledgement ambiguity window `(feedPhaseObservedAt[prev], solo]` credits only
     *      seconds readable on both phases (`w ∩ o`, with `w` vouching for pre-round-1 seconds only
     *      when round 1 itself was read); skipped intermediate phases (`phase > prev + 1`) credit 0
     *      across `(both, solo]` and resume normal traversal at `both`. Historical phase ends are
     *      located strictly through the proxy (`getRoundData`) via bounded exponential + binary
     *      search (assuming standard Chainlink sequential round IDs `1..N` with monotonic
     *      `updatedAt`). Sequencer uptime history stops conservatively at round 1 of the current
     *      uptime phase (`uint64(upId) <= 1`) without traversing earlier uptime phases or fabricating
     *      earlier "up" time (so after an uptime feed upgrade, pre-round-1 time in that phase is
     *      treated conservatively as unreadable).
     * @param _tokenSymbol The symbol of the token (e.g., "USDC").
     * @param _from Start of the interval (exclusive).
     * @param _to End of the interval; taken as now when later.
     * @param _cap Seconds after which the count may stop.
     * @return live Readable seconds found in the interval.
     */
    function priceLiveSeconds(string memory _tokenSymbol, uint256 _from, uint256 _to, uint256 _cap)
        external
        view
        returns (uint256 live)
    {
        if (_to > block.timestamp) _to = block.timestamp;
        if (_to <= _from || _cap == 0) return 0;
        uint256[] memory starts = new uint256[](1);
        uint256[] memory ends = new uint256[](1);
        starts[0] = _from;
        ends[0] = _to;
        Scan memory s = _scan(_tokenSymbol, starts, ends, _cap, RESUME_LOOKBACK_ROUNDS, RESUME_LOOKBACK_ROUNDS);
        return s.lives[0];
    }

    /**
     * @notice Batch variant of priceLiveSeconds across strictly descending non-overlapping intervals
     *         (`_starts[i] <= _ends[i]` and `_ends[i] <= _starts[i - 1]`) under explicit aggregate
     *         price-round and uptime-round read budgets.
     * @dev `exhausted` is true strictly when `_maxPriceReads` or `_maxUptimeReads` is hit before
     *      traversal completes and `total < _cap` (there is no separate phase-step limit; phase
     *      transitions consume reads from `_maxPriceReads`).
     */
    function priceLiveSecondsBatch(
        string calldata _tokenSymbol,
        uint256[] calldata _starts,
        uint256[] calldata _ends,
        uint256 _cap,
        uint256 _maxPriceReads,
        uint256 _maxUptimeReads
    ) external view returns (uint256[] memory lives, bool exhausted) {
        uint256 len = _starts.length;
        require(len == _ends.length, "Oracle: length mismatch");
        uint256[] memory ends = new uint256[](len);
        uint256 ts = block.timestamp;
        for (uint256 i = 0; i < len; i++) {
            uint256 st = _starts[i];
            uint256 en = _ends[i];
            require(st <= en, "Oracle: invalid interval");
            if (i != 0) require(en <= _starts[i - 1], "Oracle: unordered");
            ends[i] = en > ts ? ts : en;
        }
        if (len == 0 || _cap == 0) return (new uint256[](len), false);
        Scan memory s = _scan(_tokenSymbol, _starts, ends, _cap, _maxPriceReads, _maxUptimeReads);
        return (s.lives, s.total < _cap && (s.flags & (FLAG_PRICE_EXH | FLAG_UPTIME_EXH)) != 0);
    }

    uint256 internal constant FLAG_PRICE_EXH = 1 << 0;
    uint256 internal constant FLAG_UPTIME_EXH = 1 << 1;
    uint256 internal constant FLAG_UP_LOADED = 1 << 2;
    uint256 internal constant FLAG_UP_PHASED = 1 << 3;
    uint256 internal constant FLAG_UP_DONE = 1 << 4;
    uint256 internal constant FLAG_UP_NO_EARLIER = 1 << 5;
    uint256 internal constant FLAG_UP_DOWN = 1 << 6;

    uint256 internal constant W_BOUNDED = 1 << 0;
    uint256 internal constant W_BROKEN = 1 << 1;
    uint256 internal constant W_OPEN = 1 << 2;
    uint256 internal constant W_ALLOW_TAIL = 1 << 3;
    uint256 internal constant W_HAS_ROUND = 1 << 4;
    uint256 internal constant W_REACHED_R1 = 1 << 5;
    uint256 internal constant W_LAST_READABLE = 1 << 6;
    uint256 internal constant W_NO_EARLIER = 1 << 7;

    /// @dev A feed round as latestRoundData and getRoundData return it.
    struct Round {
        uint80 id;
        int256 answer;
        uint256 startedAt;
        uint256 updatedAt;
        uint80 answeredInRound;
    }

    /// @dev Single-pass descending scan state + persistent sequencer uptime cursor shared across all
    ///      stretches, feed epochs, phases, and uptime epochs.
    struct Scan {
        uint256[] starts;
        uint256[] ends;
        uint256[] lives;
        uint256 i;
        uint256 total;
        uint256 cap;
        uint256 lastLive;
        uint256 priceReads;
        uint256 uptimeReads;
        uint256 flags;
        // Persistent descending uptime cursor
        uint256 upK;
        uint80 upId;
        int256 upStatus;
        uint256 upSince;
    }

    /// @dev Streaming descending cursor over one Chainlink aggregator phase.
    struct Walk {
        AggregatorV3Interface feed;
        uint256 stalePeriod;
        int256 minAnswer;
        int256 maxAnswer;
        uint256 top;
        uint256 flags;
        uint80 rId;
        int256 rAnswer;
        uint256 rStartedAt;
        uint256 rUpdatedAt;
        uint80 rAnsweredIn;
    }

    function _scan(
        string memory _tokenSymbol,
        uint256[] memory starts,
        uint256[] memory ends,
        uint256 cap,
        uint256 maxPriceReads,
        uint256 maxUptimeReads
    ) internal view returns (Scan memory s) {
        uint256 len = starts.length;
        s.starts = starts;
        s.ends = ends;
        s.lives = new uint256[](len);
        s.cap = cap;
        s.priceReads = maxPriceReads;
        s.uptimeReads = maxUptimeReads;
        s.upK = uptimeEpochs.length;

        while (s.i < len && starts[s.i] >= ends[s.i]) s.i++;
        if (s.i >= len || cap == 0) return s;

        uint256 to = ends[s.i];
        uint256 minStart = starts[s.i];
        for (uint256 j = len; j > s.i; j--) {
            if (starts[j - 1] < ends[j - 1]) {
                minStart = starts[j - 1];
                break;
            }
        }

        FeedEpoch[] storage epochs = feedEpochs[_tokenSymbol];
        for (
            uint256 k = epochs.length;
            k > 0 && to > minStart && s.total < cap && (s.flags & (FLAG_PRICE_EXH | FLAG_UPTIME_EXH)) == 0 && s.i < len;
            k--
        ) {
            FeedEpoch storage epoch = epochs[k - 1];
            uint256 epFrom = epoch.from;
            if (epFrom >= to) continue;
            uint256 lo = epFrom > minStart ? epFrom : minStart;
            _feedLive(s, epoch.feed, epoch.stalePeriod, epoch.endRoundId, lo, to);
            to = lo;
        }
    }

    /// @dev Sole price-round reader. Debits 1 from `s.priceReads` before every external call.
    ///      `roundId == type(uint80).max` reads `latestRoundData()`, otherwise `getRoundData(roundId)`.
    function _fetch(Scan memory s, AggregatorV3Interface feed, uint80 roundId)
        internal
        view
        returns (uint80 id, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound, bool ok)
    {
        if (s.priceReads == 0) {
            s.flags |= FLAG_PRICE_EXH;
            return (0, 0, 0, 0, 0, false);
        }
        s.priceReads--;
        uint256 g = gasleft();
        if (roundId == type(uint80).max) {
            try feed.latestRoundData() returns (
                uint80 rid, int256 ans, uint256 stAt, uint256 upAt, uint80 ansIn
            ) {
                if (upAt == 0 || upAt > block.timestamp) return (0, 0, 0, 0, 0, false);
                return (rid, ans, stAt, upAt, ansIn, true);
            } catch {
                _requireGas(g);
                return (0, 0, 0, 0, 0, false);
            }
        }
        try feed.getRoundData(roundId) returns (
            uint80, int256 ans, uint256 stAt, uint256 upAt, uint80 ansIn
        ) {
            if (upAt == 0 || upAt > block.timestamp) return (0, 0, 0, 0, 0, false);
            return (roundId, ans, stAt, upAt, ansIn, true);
        } catch {
            _requireGas(g);
            return (0, 0, 0, 0, 0, false);
        }
    }

    function _setWalkRound(Walk memory w, uint80 id, int256 ans, uint256 stAt, uint256 upAt, uint80 ansIn) internal pure {
        w.rId = id;
        w.rAnswer = ans;
        w.rStartedAt = stAt;
        w.rUpdatedAt = upAt;
        w.rAnsweredIn = ansIn;
        w.flags |= W_HAS_ROUND;
    }

    /// @dev Proxy-only bounded exponential + binary search for the largest aggregator round
    ///      `n in [1, 2^64 - 1]` of `phase` with `updatedAt != 0 && updatedAt < beforeTs`.
    ///      Assumes standard Chainlink sequential round IDs `1..N` with monotonic `updatedAt`.
    ///      Returns `ok = false` immediately on mid-search budget exhaustion (never walks an unproven round).
    function _findPhaseEnd(Scan memory s, AggregatorV3Interface feed, uint16 phase, uint256 beforeTs)
        internal
        view
        returns (Round memory best, bool ok)
    {
        uint256 base = uint256(phase) << 64;
        uint256 maxN = type(uint64).max;
        uint256 anchor = uint64(feedPhaseLastRound[address(feed)][phase]);
        if (anchor == 0) anchor = 1;

        uint256 loN;
        uint256 hiN;
        (uint80 id, int256 ans, uint256 stAt, uint256 upAt, uint80 ansIn, bool rOk) =
            _fetch(s, feed, uint80(base | anchor));
        if ((s.flags & FLAG_PRICE_EXH) != 0) return (best, false);
        if (rOk && upAt < beforeTs) {
            best = Round(id, ans, stAt, upAt, ansIn);
            ok = true;
            loN = anchor;
            uint256 step = 1;
            while (loN < maxN) {
                uint256 probe = loN + step;
                if (probe > maxN) probe = maxN;
                (id, ans, stAt, upAt, ansIn, rOk) = _fetch(s, feed, uint80(base | probe));
                if ((s.flags & FLAG_PRICE_EXH) != 0) return (best, false);
                if (rOk && upAt < beforeTs) {
                    best = Round(id, ans, stAt, upAt, ansIn);
                    loN = probe;
                    if (probe == maxN) return (best, true);
                    step <<= 1;
                } else {
                    hiN = probe;
                    break;
                }
            }
            if (hiN == 0) return (best, true);
        } else {
            if (anchor == 1) return (best, false);
            hiN = anchor;
            (id, ans, stAt, upAt, ansIn, rOk) = _fetch(s, feed, uint80(base | 1));
            if ((s.flags & FLAG_PRICE_EXH) != 0) return (best, false);
            if (!(rOk && upAt < beforeTs)) return (best, false);
            best = Round(id, ans, stAt, upAt, ansIn);
            ok = true;
            loN = 1;
        }

        while (loN + 1 < hiN) {
            uint256 mid = loN + ((hiN - loN) >> 1);
            (id, ans, stAt, upAt, ansIn, rOk) = _fetch(s, feed, uint80(base | mid));
            if ((s.flags & FLAG_PRICE_EXH) != 0) return (best, false);
            if (rOk && upAt < beforeTs) {
                best = Round(id, ans, stAt, upAt, ansIn);
                loN = mid;
            } else {
                hiN = mid;
            }
        }
    }

    function _stepBack(Scan memory s, Walk memory w, bool phased) internal view {
        uint80 curId = w.rId;
        if (curId == 0 || (phased && uint64(curId) <= 1)) {
            w.flags = (w.flags & ~W_HAS_ROUND) | W_NO_EARLIER;
            return;
        }
        (uint80 id, int256 ans, uint256 stAt, uint256 upAt, uint80 ansIn, bool ok) = _fetch(s, w.feed, curId - 1);
        if (!ok) {
            uint256 f = w.flags & ~W_HAS_ROUND;
            if ((s.flags & FLAG_PRICE_EXH) == 0) f |= W_NO_EARLIER;
            w.flags = f;
            return;
        }
        w.rId = id;
        w.rAnswer = ans;
        w.rStartedAt = stAt;
        w.rUpdatedAt = upAt;
        w.rAnsweredIn = ansIn;
    }

    /// @dev Emits the next strictly descending coalesced readable price segment `(segLo, segHi]` inside
    ///      `(lo, w.top]`. Retains `w`'s loaded round when `rUpdatedAt <= lo` (or when flushing before a
    ///      disjoint lower segment) so subsequent walks resume seamlessly with zero extra reads.
    function _nextSeg(Scan memory s, Walk memory w, uint256 lo)
        internal
        view
        returns (uint256 segLo, uint256 segHi, bool hasSeg)
    {
        if ((w.flags & W_BROKEN) != 0 || w.top <= lo) return (0, 0, false);
        bool phased = (w.flags & W_HAS_ROUND) != 0 && uint16(w.rId >> 64) != 0;
        while (w.top > lo) {
            uint256 wf = w.flags;
            if ((wf & W_HAS_ROUND) == 0) {
                if ((s.flags & FLAG_PRICE_EXH) == 0) {
                    if (
                        ((wf & (W_OPEN | W_REACHED_R1)) == (W_OPEN | W_REACHED_R1))
                            || ((wf & (W_ALLOW_TAIL | W_NO_EARLIER | W_LAST_READABLE))
                                == (W_ALLOW_TAIL | W_NO_EARLIER | W_LAST_READABLE))
                    ) {
                        if (!hasSeg) {
                            segLo = lo;
                            segHi = w.top;
                            hasSeg = true;
                        } else if (w.top == segLo) {
                            segLo = lo;
                        } else {
                            return (segLo, segHi, true);
                        }
                        w.top = lo;
                        return (segLo, segHi, true);
                    }
                }
                return (segLo, segHi, hasSeg);
            }

            bool readable = _roundReadable(
                w.rId, w.rAnswer, w.rStartedAt, w.rAnsweredIn, (wf & W_BOUNDED) != 0, w.minAnswer, w.maxAnswer
            );
            if (readable) wf |= W_LAST_READABLE;
            else wf &= ~W_LAST_READABLE;
            if (phased && uint64(w.rId) == 1) wf |= W_REACHED_R1;

            uint256 upAt = w.rUpdatedAt;
            if (upAt < w.top) {
                uint256 nextTop = upAt > lo ? upAt : lo;
                if (readable) {
                    uint256 rLo = nextTop;
                    if (w.rStartedAt > rLo) rLo = w.rStartedAt;
                    uint256 rHi = w.stalePeriod > type(uint256).max - upAt ? type(uint256).max : upAt + w.stalePeriod;
                    if (rHi > w.top) rHi = w.top;
                    if (rHi > rLo) {
                        if (!hasSeg) {
                            segLo = rLo;
                            segHi = rHi;
                            hasSeg = true;
                        } else if (rHi == segLo) {
                            segLo = rLo;
                        } else {
                            return (segLo, segHi, true);
                        }
                    }
                }
                w.flags = wf;
                w.top = nextTop;
                if (upAt <= lo) return (segLo, segHi, hasSeg);
                _stepBack(s, w, phased);
                if (hasSeg && (s.total + (segHi - segLo) >= s.cap || !readable)) {
                    return (segLo, segHi, true);
                }
                continue;
            }

            w.flags = wf;
            _stepBack(s, w, phased);
        }
        return (segLo, segHi, hasSeg);
    }

    function _intersect(Scan memory s, Walk memory w, Walk memory o, uint256 lo) internal view {
        (uint256 aLo, uint256 aHi, bool aOk) = _nextSeg(s, w, lo);
        (uint256 bLo, uint256 bHi, bool bOk) = _nextSeg(s, o, lo);
        uint256 len = s.starts.length;
        while (aOk && bOk && s.total < s.cap && (s.flags & FLAG_UPTIME_EXH) == 0 && s.i < len) {
            uint256 hi = aHi < bHi ? aHi : bHi;
            uint256 segLo = aLo > bLo ? aLo : bLo;
            if (hi > segLo) {
                _book(s, segLo, hi);
                if (s.total >= s.cap || (s.flags & FLAG_UPTIME_EXH) != 0 || s.i >= len) return;
            }
            if (aLo > bLo) {
                (aLo, aHi, aOk) = _nextSeg(s, w, lo);
            } else if (bLo > aLo) {
                (bLo, bHi, bOk) = _nextSeg(s, o, lo);
            } else {
                (aLo, aHi, aOk) = _nextSeg(s, w, lo);
                (bLo, bHi, bOk) = _nextSeg(s, o, lo);
            }
        }
    }

    function _initBounds(Walk memory w, AggregatorV3Interface feed, uint16 phase) internal view {
        (bool bounded, int256 minA, int256 maxA, bool broken) = _answerBoundsForPhase(feed, phase);
        w.minAnswer = minA;
        w.maxAnswer = maxA;
        uint256 wf = w.flags & ~(W_BOUNDED | W_BROKEN);
        if (bounded) wf |= W_BOUNDED;
        if (broken) wf |= W_BROKEN;
        w.flags = wf;
    }

    /// @dev Streams readable seconds of (`lo`, `hi`] inside one FeedEpoch into `s`.
    function _feedLive(
        Scan memory s,
        AggregatorV3Interface feed,
        uint256 stalePeriod,
        uint80 endRoundId,
        uint256 lo,
        uint256 hi
    ) internal view {
        if (stalePeriod == 0 || address(feed) == address(0)) return;
        uint256 g18 = gasleft();
        try feed.decimals() returns (uint8 dec) {
            if (dec > 18) return;
        } catch {
            _requireGas(g18);
            return;
        }

        uint80 id;
        int256 ans;
        uint256 stAt;
        uint256 upAt;
        uint80 ansIn;
        bool initOk;
        if (endRoundId != 0) {
            (id, ans, stAt, upAt, ansIn, initOk) = _fetch(s, feed, endRoundId);
            if (!initOk && (s.flags & FLAG_PRICE_EXH) != 0) return;
        }
        if (!initOk) {
            (id, ans, stAt, upAt, ansIn, initOk) = _fetch(s, feed, type(uint80).max);
            if (!initOk) return;
        }

        uint16 phase = uint16(id >> 64);
        (bool bounded, int256 minA, int256 maxA, bool broken) = _answerBoundsForPhase(feed, phase);
        if (phase == 0 && upAt <= lo) {
            if (!broken && _roundReadable(id, ans, stAt, ansIn, bounded, minA, maxA)) {
                uint256 segLo = stAt > lo ? stAt : lo;
                uint256 segHi = stalePeriod > type(uint256).max - upAt ? type(uint256).max : upAt + stalePeriod;
                if (segHi > hi) segHi = hi;
                if (segHi > segLo) _book(s, segLo, segHi);
            }
            return;
        }

        Walk memory w;
        w.feed = feed;
        w.stalePeriod = stalePeriod;
        w.top = hi;
        w.minAnswer = minA;
        w.maxAnswer = maxA;
        if (bounded) w.flags |= W_BOUNDED;
        if (broken) w.flags |= W_BROKEN;
        _setWalkRound(w, id, ans, stAt, upAt, ansIn);

        // Fast path for unphased feeds (phase == 0)
        uint256 len = s.starts.length;
        if (phase == 0) {
            w.flags = (w.flags & ~W_OPEN) | W_ALLOW_TAIL;
            while (s.total < s.cap && (s.flags & FLAG_UPTIME_EXH) == 0 && s.i < len) {
                (uint256 aLo, uint256 aHi, bool aOk) = _nextSeg(s, w, lo);
                if (!aOk) break;
                _book(s, aLo, aHi);
            }
            return;
        }

        address f = address(feed);
        while (hi > lo && s.total < s.cap && (s.flags & (FLAG_PRICE_EXH | FLAG_UPTIME_EXH)) == 0 && s.i < len) {
            uint16 maxObs = feedMaxObservedPhase[f];
            uint16 p = maxObs;
            while (p > phase) p = feedPrevPhase[f][p];
            bool unacked = maxObs != 0 && p != phase;
            uint16 prev = unacked ? p : feedPrevPhase[f][phase];
            uint256 obsAt = feedPhaseObservedAt[f][phase];
            uint256 solo = unacked ? hi : (obsAt <= lo ? lo : (obsAt < hi ? obsAt : hi));

            if (hi > solo) {
                w.top = hi;
                uint256 wf = w.flags & ~(W_OPEN | W_ALLOW_TAIL);
                if (prev == 0) wf |= W_ALLOW_TAIL;
                w.flags = wf;
                while (s.total < s.cap && (s.flags & FLAG_UPTIME_EXH) == 0 && s.i < len) {
                    (uint256 aLo, uint256 aHi, bool aOk) = _nextSeg(s, w, solo);
                    if (!aOk) break;
                    _book(s, aLo, aHi);
                }
            }

            if (solo <= lo || prev == 0 || s.total >= s.cap || (s.flags & (FLAG_PRICE_EXH | FLAG_UPTIME_EXH)) != 0 || s.i >= len) {
                break;
            }

            uint256 prevObs = feedPhaseObservedAt[f][prev];
            uint256 both = prevObs > lo ? prevObs : lo;
            if (both > solo) both = solo;

            if (phase > prev + 1) {
                hi = both;
                if (hi <= lo) break;
                (Round memory pr, bool pOk) = _findPhaseEnd(s, feed, prev, hi);
                if (!pOk) break;
                Walk memory nextW;
                nextW.feed = feed;
                nextW.stalePeriod = stalePeriod;
                nextW.top = hi;
                _setWalkRound(nextW, pr.id, pr.answer, pr.startedAt, pr.updatedAt, pr.answeredInRound);
                _initBounds(nextW, feed, prev);
                w = nextW;
                phase = prev;
                continue;
            }

            (Round memory oR, bool oOk) = _findPhaseEnd(s, feed, prev, solo);
            if ((s.flags & FLAG_PRICE_EXH) != 0 || !oOk) break;
            Walk memory o;
            o.feed = feed;
            o.stalePeriod = stalePeriod;
            o.top = solo;
            _setWalkRound(o, oR.id, oR.answer, oR.startedAt, oR.updatedAt, oR.answeredInRound);
            _initBounds(o, feed, prev);
            if ((o.flags & W_BROKEN) == 0) {
                w.top = solo;
                w.flags = (w.flags & ~W_ALLOW_TAIL) | W_OPEN;
                _intersect(s, w, o, both);
            }

            hi = both;
            if (hi <= lo || (o.flags & (W_BROKEN | W_HAS_ROUND)) != W_HAS_ROUND) break;
            o.top = hi;
            o.flags &= ~(W_OPEN | W_ALLOW_TAIL | W_REACHED_R1 | W_LAST_READABLE | W_NO_EARLIER);
            w = o;
            phase = prev;
        }
    }

    /// @dev Distributes a strictly descending readable price segment `(segLo, segHi]` across the
    ///      caller's descending stretches through the persistent sequencer uptime cursor.
    function _book(Scan memory s, uint256 segLo, uint256 segHi) internal view {
        uint256 len = s.starts.length;
        while (s.i < len && segHi > segLo && s.total < s.cap && (s.flags & FLAG_UPTIME_EXH) == 0) {
            uint256 st = s.starts[s.i];
            uint256 en = s.ends[s.i];
            if (st >= en || st >= segHi) {
                s.i++;
                continue;
            }
            if (en <= segLo) break;
            uint256 hi = segHi < en ? segHi : en;
            uint256 lo = segLo > st ? segLo : st;
            if (s.upK == 0) {
                uint256 d = hi - lo;
                s.lives[s.i] += d;
                s.total += d;
                if (s.lastLive == 0) s.lastLive = hi;
            } else {
                _uptimeBook(s, lo, hi, s.i);
            }
            segHi = lo;
            if (lo == st) s.i++;
        }
    }

    function _uptimeBook(Scan memory s, uint256 lo, uint256 hi, uint256 stretchIdx) internal view {
        while (hi > lo && s.total < s.cap && (s.flags & FLAG_UPTIME_EXH) == 0) {
            while (s.upK > 0 && uptimeEpochs[s.upK - 1].from >= hi) {
                s.upK--;
                s.flags &= ~FLAG_UP_LOADED;
            }
            if (s.upK == 0) {
                uint256 d = hi - lo;
                s.lives[stretchIdx] += d;
                s.total += d;
                if (s.lastLive == 0) s.lastLive = hi;
                return;
            }
            UptimeEpoch storage ep = uptimeEpochs[s.upK - 1];
            uint256 epFrom = ep.from;
            uint256 epLo = epFrom > lo ? epFrom : lo;
            AggregatorV3Interface upFeed = ep.feed;
            if (address(upFeed) == address(0)) {
                uint256 d = hi - epLo;
                s.lives[stretchIdx] += d;
                s.total += d;
                if (s.lastLive == 0) s.lastLive = hi;
            } else {
                if ((s.flags & FLAG_UP_LOADED) == 0) _loadUptimeEpoch(s, upFeed, ep.endRoundId);
                _uptimeFeedBook(s, upFeed, epLo, hi, stretchIdx);
            }
            hi = epLo;
            if (hi == epFrom) {
                s.upK--;
                s.flags &= ~FLAG_UP_LOADED;
            }
        }
    }

    function _loadUptimeEpoch(Scan memory s, AggregatorV3Interface feed, uint80 endRoundId) internal view {
        s.flags = (s.flags & ~(FLAG_UP_DONE | FLAG_UP_DOWN | FLAG_UP_PHASED)) | FLAG_UP_LOADED | FLAG_UP_NO_EARLIER;
        bool loaded;
        if (endRoundId != 0) {
            if (s.uptimeReads == 0) {
                s.flags = (s.flags & ~FLAG_UP_NO_EARLIER) | FLAG_UPTIME_EXH | FLAG_UP_DONE;
                return;
            }
            s.uptimeReads--;
            uint256 g21a = gasleft();
            try feed.getRoundData(endRoundId) returns (
                uint80, int256 answer, uint256 startedAt, uint256, uint80
            ) {
                (s.upId, s.upStatus, s.upSince, loaded) = (endRoundId, answer, startedAt, true);
            } catch {
                _requireGas(g21a);
            }
        }
        if (!loaded) {
            if (s.uptimeReads == 0) {
                s.flags = (s.flags & ~FLAG_UP_NO_EARLIER) | FLAG_UPTIME_EXH | FLAG_UP_DONE;
                return;
            }
            s.uptimeReads--;
            uint256 g21 = gasleft();
            try feed.latestRoundData() returns (
                uint80 id, int256 answer, uint256 startedAt, uint256, uint80
            ) {
                (s.upId, s.upStatus, s.upSince, loaded) = (id, answer, startedAt, true);
            } catch {
                _requireGas(g21);
                s.flags = (s.flags & ~FLAG_UP_NO_EARLIER) | FLAG_UP_DONE;
                return;
            }
        }
        if (uint16(s.upId >> 64) != 0) s.flags |= FLAG_UP_PHASED;
    }

    /// @dev Steps the sequencer uptime cursor back by one round, stopping conservatively at round 1
    ///      of the current phase (`uint64(upId) <= 1` when phased) without traversing earlier phases.
    function _prevUptime(Scan memory s, AggregatorV3Interface feed) internal view {
        bool phased = (s.flags & FLAG_UP_PHASED) != 0;
        if (s.upId == 0 || (phased && uint64(s.upId) <= 1)) {
            uint256 sf = s.flags | FLAG_UP_DONE;
            if (phased) sf &= ~FLAG_UP_NO_EARLIER;
            else sf |= FLAG_UP_NO_EARLIER;
            s.flags = sf;
            return;
        }
        if (s.uptimeReads == 0) {
            s.flags = (s.flags & ~FLAG_UP_NO_EARLIER) | FLAG_UPTIME_EXH | FLAG_UP_DONE;
            return;
        }
        s.uptimeReads--;
        uint80 prevId = s.upId - 1;
        uint256 g22 = gasleft();
        try feed.getRoundData(prevId) returns (uint80, int256 answer, uint256 startedAt, uint256, uint80) {
            (s.upId, s.upStatus, s.upSince) = (prevId, answer, startedAt);
        } catch {
            _requireGas(g22);
            uint256 sf = s.flags | FLAG_UP_DONE;
            if (phased) sf &= ~FLAG_UP_NO_EARLIER;
            else sf |= FLAG_UP_NO_EARLIER;
            s.flags = sf;
        }
    }

    function _uptimeFeedBook(Scan memory s, AggregatorV3Interface feed, uint256 lo, uint256 hi, uint256 stretchIdx)
        internal
        view
    {
        uint256 cur = hi;
        while (cur > lo && s.total < s.cap && (s.flags & FLAG_UPTIME_EXH) == 0) {
            if ((s.flags & FLAG_UP_DONE) != 0) {
                if ((s.flags & (FLAG_UP_NO_EARLIER | FLAG_UP_DOWN)) == (FLAG_UP_NO_EARLIER | FLAG_UP_DOWN)) {
                    uint256 d = cur - lo;
                    s.lives[stretchIdx] += d;
                    s.total += d;
                    if (s.lastLive == 0) s.lastLive = cur;
                }
                return;
            }
            if (s.upSince == 0 || s.upSince > block.timestamp) {
                uint256 sf = s.flags | FLAG_UP_DONE;
                if ((sf & FLAG_UP_PHASED) != 0) sf &= ~FLAG_UP_NO_EARLIER;
                s.flags = sf;
                continue;
            }
            bool down = s.upStatus != 0;
            if (down) s.flags |= FLAG_UP_DOWN;
            else s.flags &= ~FLAG_UP_DOWN;
            if (s.upSince < cur) {
                uint256 nextCur = s.upSince > lo ? s.upSince : lo;
                if (!down) {
                    uint256 upFrom = s.upSince + SEQUENCER_GRACE_PERIOD;
                    if (upFrom < nextCur) upFrom = nextCur;
                    if (upFrom < cur) {
                        uint256 d = cur - upFrom;
                        s.lives[stretchIdx] += d;
                        s.total += d;
                        if (s.lastLive == 0) s.lastLive = cur;
                    }
                }
                cur = nextCur;
                if (cur <= lo) return;
            }
            _prevUptime(s, feed);
        }
    }

    function _requireFeedReadable(AggregatorV3Interface feed, uint256 stalePeriod) internal view {
        (bool bounded, int256 minAnswer, int256 maxAnswer, bool broken) = _answerBounds(feed);
        if (broken) revert Oracle_IncompatibleFeed();
        uint256 g13 = gasleft();
        try feed.latestRoundData() returns (
            uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound
        ) {
            if (
                stalePeriod != 0
                    && (
                        !_roundReadable(roundId, answer, startedAt, answeredInRound, bounded, minAnswer, maxAnswer)
                            || startedAt > block.timestamp || updatedAt == 0 || updatedAt > block.timestamp
                            || block.timestamp - updatedAt > stalePeriod
                    )
            ) revert Oracle_IncompatibleFeed();
        } catch {
            _requireGas(g13);
            revert Oracle_IncompatibleFeed();
        }
    }

    // --- Owner Functions ---

    /**
     * @notice Sets the address of the price feed for a given token symbol.
     * @dev Reverts for an address without code or one that does not answer decimals() and
     *      latestRoundData(). When the symbol's stale period is already set, the feed's latest round
     *      must be readable now.
     * @param _tokenSymbol The symbol of the token (e.g., "ETH").
     * @param _priceFeedAddress The address of the Chainlink price feed contract.
     */
    function setPriceFeed(string memory _tokenSymbol, address _priceFeedAddress)
        external
        onlyActiveOwner
        keepsPriceRecovery(_tokenSymbol)
    {
        if (_priceFeedAddress == address(0) || _priceFeedAddress.code.length == 0) revert Oracle_InvalidAddress();
        // The feed must answer the calls getPrice makes; for a symbol already in use (its stale period
        // is set) its latest round must also be one getPrice can read now.
        uint256 g12 = gasleft();
        try AggregatorV3Interface(_priceFeedAddress).decimals() returns (uint8 dec) {
            if (dec > 18) revert Oracle_IncompatibleFeed();
        } catch {
            _requireGas(g12);
            revert Oracle_IncompatibleFeed();
        }
        _requireFeedReadable(AggregatorV3Interface(_priceFeedAddress), priceStalePeriods[_tokenSymbol]);
        priceFeeds[_tokenSymbol] = AggregatorV3Interface(_priceFeedAddress);
        emit PriceFeedSet(_tokenSymbol, _priceFeedAddress);
    }

    /**
     * @notice Sets the base unit for a token, used in price calculations.
     * @dev Must be a power of 10 in [1, 1e18] (e.g., 1e18 for ETH, 1e6 for USDC).
     * @param _tokenSymbol The symbol of the token (e.g., "ETH").
     * @param _baseUnit The base unit of the token.
     */
    function setBaseUnit(string memory _tokenSymbol, uint256 _baseUnit) external onlyActiveOwner {
        if (_baseUnit == 0 || _baseUnit > 1e18) revert Oracle_IncompatibleFeed();
        uint256 tmp = _baseUnit;
        while (tmp > 1) {
            if (tmp % 10 != 0) revert Oracle_IncompatibleFeed();
            tmp /= 10;
        }
        baseUnits[_tokenSymbol] = _baseUnit;
        emit BaseUnitSet(_tokenSymbol, _baseUnit);
    }

    /**
     * @notice Sets the address for the L2 sequencer uptime feed.
     * @dev Find addresses in the Chainlink documentation. Set to address(0) to disable.
     * @param _uptimeFeedAddress The address of the uptime feed contract.
     */
    function setSequencerUptimeFeed(address _uptimeFeedAddress) external onlyActiveOwner {
        // Zero disables the check; any other address must be a contract that answers latestRoundData
        // with a valid Chainlink sequencer status (0 = UP, 1 = DOWN) and non-future startedAt.
        uint16 newPhase;
        if (_uptimeFeedAddress != address(0)) {
            if (_uptimeFeedAddress.code.length == 0) revert Oracle_InvalidAddress();
            uint256 g14 = gasleft();
            try AggregatorV3Interface(_uptimeFeedAddress).latestRoundData() returns (
                uint80 roundId, int256 answer, uint256 startedAt, uint256, uint80
            ) {
                if ((answer != 0 && answer != 1) || startedAt == 0 || startedAt > block.timestamp) {
                    revert Oracle_IncompatibleFeed();
                }
                newPhase = uint16(roundId >> 64);
            } catch {
                _requireGas(g14);
                revert Oracle_IncompatibleFeed();
            }
        }
        // The grace end the replaced feed shows is kept; if the old feed blocked prices (or had an
        // unacknowledged phase upgrade holding the reaction window open, I-24) and the new one does not,
        // prices are restored by this change and the reaction window starts now.
        (bool blockedBefore, uint256 restoredAt) = _sequencerState();
        if (address(sequencerUptimeFeed) != address(0)) {
            (bool oldOk, uint80 oldId) = _tryLatestRoundId(sequencerUptimeFeed);
            if (oldOk && uint16(oldId >> 64) != sequencerFeedPhase && block.timestamp > restoredAt) {
                restoredAt = block.timestamp;
            }
        }
        sequencerUptimeFeed = AggregatorV3Interface(_uptimeFeedAddress);
        sequencerFeedPhase = newPhase;
        if (blockedBefore) {
            (bool blockedAfter, ) = _sequencerState();
            if (!blockedAfter) restoredAt = block.timestamp;
        }
        // The time before the change stays classified under the uptime feed it was read with
        uint256 n = uptimeEpochs.length;
        if (n != 0 && uptimeEpochs[n - 1].from == block.timestamp) {
            uptimeEpochs[n - 1].feed = AggregatorV3Interface(_uptimeFeedAddress);
        } else {
            if (n != 0) uptimeEpochs[n - 1].endRoundId = _latestRoundId(uptimeEpochs[n - 1].feed);
            uptimeEpochs.push(UptimeEpoch(AggregatorV3Interface(_uptimeFeedAddress), uint64(block.timestamp), 0));
        }
        if (restoredAt > sequencerRestoredAt) {
            sequencerRestoredAt = restoredAt;
            emit SequencerRestoredAtRecorded(restoredAt);
        }
        emit SequencerUptimeFeedSet(_uptimeFeedAddress);
    }

    /**
     * @notice Sets the maximum age for a price update for a specific token's feed.
     * @dev Set it from the feed's published heartbeat plus a small margin (e.g. 600s for the 255s
     *      Arbitrum One USDC/USD feed). Setting 0 makes the feed unreadable. Raising it while the
     *      latest round is stale makes that round readable again: that counts as a recovery
     *      (priceRestoredAt), so ClearingHouse's liquidation reaction window starts from the change.
     * @param _tokenSymbol The symbol of the token (e.g., "ETH").
     * @param _stalePeriod The new stale period in seconds.
     */
    function setPriceStalePeriodForToken(string memory _tokenSymbol, uint256 _stalePeriod)
        external
        onlyActiveOwner
        keepsPriceRecovery(_tokenSymbol)
    {
        if (_stalePeriod > MAX_STALE_PERIOD) revert Oracle_IncompatibleFeed();
        uint256 oldPeriod = priceStalePeriods[_tokenSymbol];
        AggregatorV3Interface feed = priceFeeds[_tokenSymbol];
        if (oldPeriod == 0 && _stalePeriod != 0 && address(feed) != address(0)) {
            _requireFeedReadable(feed, _stalePeriod);
        }
        priceStalePeriods[_tokenSymbol] = _stalePeriod;
        emit PriceStalePeriodSetForToken(_tokenSymbol, _stalePeriod);
    }

    /// @notice Disabled because renouncing would permanently remove the oracle's admin.
    function renounceOwnership() public pure override {
        revert Oracle_RenounceOwnershipDisabled();
    }

    // --- Internal Functions ---

    /**
     * @dev Internal function to get the latest price and timestamp from a Chainlink feed.
     * It includes checks for L2 sequencer status, grace period, price staleness, and price bounds.
     * @param symbol The token symbol to query.
     * @return uPrice The latest price as a uint256.
     * @return timeStamp The timestamp of the price update.
     */
    function _getLatestPrice(string memory symbol) internal view returns (uint256 uPrice, uint256 timeStamp) {
        // L2 Sequencer Uptime Check
        uint256 stalePeriod = priceStalePeriods[symbol];
        if (stalePeriod == 0) revert Oracle_StalePeriodNotSet();

        if (address(sequencerUptimeFeed) != address(0)) {
            uint256 g15 = gasleft();
            try sequencerUptimeFeed.latestRoundData() returns (
                uint80 /*roundID*/,
                int256 answer,
                uint256 sequencerStartedAt,
                uint256 /*sequencerUpdatedAt*/,
                uint80 /*answeredInRound*/
            ) {
                // FIX #1: Corrected sequencer check
                // answer == 0: Sequencer is UP (healthy)
                // answer == 1: Sequencer is DOWN
                if (answer != 0) revert SequencerDown();

                // FIX #2: Grace period check after sequencer comes back online
                // Prices may be stale/manipulated right after sequencer restarts
                if (sequencerStartedAt == 0 || sequencerStartedAt > block.timestamp) revert PriceIsStale();
                uint256 timeSinceUp = block.timestamp - sequencerStartedAt;
                if (timeSinceUp <= SEQUENCER_GRACE_PERIOD) {
                    revert GracePeriodNotOver();
                }
            } catch {
                _requireGas(g15);
                revert SequencerDown();
            }
        }

        AggregatorV3Interface priceFeed = priceFeeds[symbol];
        uint256 g16 = gasleft();
        try priceFeed.latestRoundData() returns (
            uint80 roundID,
            int256 price,
            uint256 startedAt,
            uint256 updatedAt,
            uint80 answeredInRound
        ) {
            if (price <= 0) revert ChainlinkOracle_ZeroPrice();
            if (startedAt == 0 || block.timestamp < startedAt) revert PriceIsStale();
            if (updatedAt == 0 || updatedAt > block.timestamp) revert PriceIsStale();
            if (answeredInRound < roundID) revert PriceIsStale();
            if (block.timestamp - updatedAt > stalePeriod) revert PriceIsStale();

            // FIX #3: Check price is within Chainlink's min/max bounds
            // During flash crashes, oracle may return minAnswer even if actual price is lower
            uint256 g17 = gasleft();
            try priceFeed.aggregator() returns (address aggregatorAddr) {
                if (aggregatorAddr != address(0)) {
                    AggregatorInterface aggregator = AggregatorInterface(aggregatorAddr);
                    int192 minAnswer = aggregator.minAnswer();
                    int192 maxAnswer = aggregator.maxAnswer();

                    if (price <= int256(int192(minAnswer)) || price >= int256(int192(maxAnswer))) {
                        revert PriceOutOfBounds();
                    }
                }
            } catch {
                _requireGas(g17);
                // If aggregator() call fails, skip bounds check (some feeds may not support it)
            }

            uPrice = uint256(price);
            timeStamp = updatedAt;
        } catch {
            _requireGas(g16);
            revert ChainlinkOracle_NoPriceFeed();
        }
    }

    function _normalizeTo1e18(uint256 price, uint256 feedDecimals) internal pure returns (uint256) {
        if (feedDecimals > 18) revert Oracle_IncompatibleFeed();
        if (feedDecimals == 18) {
            return price;
        }
        return price * (10 ** (18 - feedDecimals));
    }
}
