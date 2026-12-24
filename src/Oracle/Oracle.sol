//SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

//@dev - a price is stale after its own per-symbol period (priceStalePeriods); after a sequencer
//        restart prices are refused for the fixed SEQUENCER_GRACE_PERIOD

import {Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {HandoverOwnable} from "../Libraries/HandoverOwnable.sol";
import {AggregatorV3Interface, AggregatorInterface, AggregatorPhaseInterface} from "./Interfaces/AggregatorV3Interface.sol";
import {Calculations} from "../Libraries/Calculations.sol";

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
error Oracle_InvalidBaseUnit();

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
    /// @notice How far back a recovery is still looked for when it is recorded in storage (by
    ///         recordPriceResume and by the owner setters). Callers of priceResumedAt may ask for any
    ///         window up to this.
    uint256 public constant RESUME_RETENTION = 1 hours;

    /// @notice Latest recorded time at which a token's price became readable again: found on the feed
    ///         by recordPriceResume or before an owner change, or the time of an owner change (new
    ///         feed, longer stale period) that itself made the price readable.
    mapping(string => uint256) public priceRestoredAt;
    /// @notice Latest recorded end of a sequencer grace period that the current uptime feed no longer
    ///         shows: the grace end the replaced feed reported, or the time of an uptime feed change
    ///         that itself made prices readable.
    uint256 public sequencerRestoredAt;

    /// @dev The feed and stale period a token's price was read with from `from` until the next entry.
    struct FeedEpoch {
        AggregatorV3Interface feed;
        uint64 from;
        uint256 stalePeriod;
    }

    /// @dev The sequencer uptime feed (zero: none) prices were read with from `from` until the next entry.
    struct UptimeEpoch {
        AggregatorV3Interface feed;
        uint64 from;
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
    /// @notice The aggregator phase (the top bits of a Chainlink proxy round id) of the token's feed when
    ///         recordPriceResume or an owner change last looked. recordPriceResume records a recovery
    ///         now when the feed moved to a later phase since, so an aggregator upgrade whose boundary the
    ///         round walk cannot reach still opens the liquidation reaction window.
    mapping(string => uint16) public lastSeenPhase;
    /// @notice Per token and feedEpochs index: the id of the feed's latest round when that setting was
    ///         replaced (0 while it is the current one, or if the feed could not be read then). The walk
    ///         through a closed setting starts there, so rounds its feed printed afterwards never use up
    ///         its RESUME_LOOKBACK_ROUNDS.
    mapping(string => mapping(uint256 => uint80)) public feedEpochEndRound;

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
     * @return The end of the grace period, or 0 when no uptime feed is or was set.
     */
    function sequencerGraceEndsAt() external view returns (uint256) {
        uint256 endsAt = sequencerRestoredAt;
        if (address(sequencerUptimeFeed) != address(0)) {
            (, , uint256 sequencerStartedAt, , ) = sequencerUptimeFeed.latestRoundData();
            if (sequencerStartedAt + SEQUENCER_GRACE_PERIOD > endsAt) endsAt = sequencerStartedAt + SEQUENCER_GRACE_PERIOD;
        }
        return endsAt;
    }

    /**
     * @notice Time at which the token's price became readable again after it was last unreadable,
     *         when that was less than `_within` seconds ago.
     * @dev ClearingHouse keeps liquidations closed for a reaction window after it, as after the
     *      sequencer grace period, so traders can top up positions the index moved while getPrice
     *      reverted. The later of the recovery found on the current feed (_scanResume) and
     *      priceRestoredAt, which keeps a recovery across feed and stale period changes and past the
     *      scan's round limit. A feed on a later aggregator phase than recordPriceResume last saw
     *      reports a recovery now until anyone calls recordPriceResume, which then records it.
     * @param _tokenSymbol The symbol of the token (e.g., "USDC").
     * @param _within How far back, in seconds, a recovery is still reported.
     * @return The time of the latest recovery within `_within`, or 0.
     */
    function priceResumedAt(string memory _tokenSymbol, uint256 _within) external view returns (uint256) {
        // An aggregator phase change not yet recorded (recordPriceResume) may have ended an outage at a
        // time the rounds cannot show (an aggregator confirmed with rounds it collected before): until
        // anyone records it, it counts as a recovery now
        uint16 seen = lastSeenPhase[_tokenSymbol];
        if (seen != 0 && _feedPhase(priceFeeds[_tokenSymbol]) > seen && _priceReadable(_tokenSymbol)) {
            return block.timestamp;
        }
        uint256 resumed = _scanResume(_tokenSymbol, _within);
        uint256 recorded = priceRestoredAt[_tokenSymbol];
        if (recorded > resumed && recorded <= block.timestamp && block.timestamp - recorded < _within) {
            resumed = recorded;
        }
        return resumed;
    }

    /**
     * @notice Records the recovery _scanResume finds for a token now, so it stays reported after the
     *         feed prints more than RESUME_LOOKBACK_ROUNDS later rounds. Callable by anyone.
     * @param _tokenSymbol The symbol of the token (e.g., "USDC").
     */
    function recordPriceResume(string memory _tokenSymbol) external {
        uint256 restoredAt = _scanResume(_tokenSymbol, RESUME_RETENTION);
        // A feed now on a later aggregator phase than last seen changed aggregator since: when that change
        // ended an outage cannot be read from the rounds, so it counts as a recovery now
        uint16 phase = _feedPhase(priceFeeds[_tokenSymbol]);
        uint16 seen = lastSeenPhase[_tokenSymbol];
        // an unreadable phase (0) is never stored, so a momentarily reverting feed cannot erase it
        if (phase != 0 && phase != seen) {
            if (seen != 0 && phase > seen && _priceReadable(_tokenSymbol)) restoredAt = block.timestamp;
            lastSeenPhase[_tokenSymbol] = phase;
        }
        _recordRestored(_tokenSymbol, restoredAt);
    }

    /// @dev The id of the feed's latest round (0 when it cannot be read)
    function _latestRoundId(AggregatorV3Interface feed) internal view returns (uint80) {
        if (address(feed) == address(0)) return 0;
        uint256 g = gasleft();
        try feed.latestRoundData() returns (uint80 id, int256, uint256, uint256, uint80) {
            return id;
        } catch {
            _requireGas(g);
            return 0;
        }
    }

    /// @dev The aggregator phase of the feed's latest round (0 when it cannot be read)
    function _feedPhase(AggregatorV3Interface feed) internal view returns (uint16) {
        if (address(feed) == address(0)) return 0;
        uint256 g = gasleft();
        try feed.latestRoundData() returns (uint80 id, int256, uint256, uint256, uint80) {
            return uint16(id >> 64);
        } catch {
            _requireGas(g);
            return 0;
        }
    }

    /// @dev The id of the round before `id` on a feed. A Chainlink proxy round id is
    ///      (phaseId << 64) | aggregatorRoundId, and the aggregator behind a new phase may start at any
    ///      round: before the first round of a phase (aggregatorRoundId 1, or one getRoundData cannot
    ///      return) comes the latest round of the previous phase's aggregator, looked up through
    ///      phaseAggregators. `ok` is false when that round cannot be found; ids without a phase
    ///      (phaseId 0) step back by one as before.
    function _previousRoundId(AggregatorV3Interface feed, uint80 id) internal view returns (bool ok, uint80 prev) {
        uint16 phase = uint16(id >> 64);
        if (phase == 0 || uint64(id) > 1) {
            if (id == 0) return (false, 0);
            return (true, id - 1);
        }
        if (phase == 1) return (false, 0);
        uint256 g = gasleft();
        try AggregatorPhaseInterface(address(feed)).phaseAggregators(phase - 1) returns (address agg) {
            if (agg == address(0) || agg.code.length == 0) return (false, 0);
            uint256 g2 = gasleft();
            try AggregatorPhaseInterface(agg).latestRound() returns (uint256 r) {
                if (r == 0 || r > type(uint64).max) return (false, 0);
                return (true, (uint80(phase - 1) << 64) | uint80(r));
            } catch {
                _requireGas(g2);
            }
        } catch {
            _requireGas(g);
        }
        return (false, 0);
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
     *      unreadable never starts the clock. The walk crosses Chainlink aggregator phases
     *      (_previousRoundId): the first round of a phase is compared with the previous phase's latest
     *      round. Where that cannot be shown to be gap-free (the previous round cannot be fetched, or
     *      the previous phase's aggregator printed after the round being checked, as an aggregator
     *      that collected rounds before it was confirmed does), the phase change counts as a
     *      recovery at the later of the two rounds, so an aggregator upgrade within the window never
     *      ends it early. Returns 0 when no such round is found, when the latest round does not pass
     *      _roundReadable (the answer bounds are applied only when they could be read, and the
     *      latest round's own staleness is not checked here: priceResumedAt can be nonzero while
     *      getPrice reverts), when no feed or stale period is set, or when the first round the feed ever
     *      printed is reached. An upgrade whose boundary lies beyond the walk is recorded by
     *      recordPriceResume (lastSeenPhase).
     */
    function _scanResume(string memory _tokenSymbol, uint256 _within) internal view returns (uint256) {
        AggregatorV3Interface priceFeed = priceFeeds[_tokenSymbol];
        if (priceStalePeriods[_tokenSymbol] == 0 || address(priceFeed) == address(0)) return 0;
        FeedEpoch[] storage epochs = feedEpochs[_tokenSymbol];
        // Cursor into the settings: the walk goes back in time, so it only moves back
        uint256 k = epochs.length;
        (bool bounded, int256 minAnswer, int256 maxAnswer, ) = _answerBounds(priceFeed);
        uint80 roundId;
        uint256 updatedAt;
        uint256 g1 = gasleft();
        try priceFeed.latestRoundData() returns (
            uint80 latestId, int256 answer, uint256 startedAt, uint256 latestUpdatedAt, uint80 answeredInRound
        ) {
            if (!_roundReadable(latestId, answer, startedAt, answeredInRound, bounded, minAnswer, maxAnswer)) return 0;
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
            // The previous round, across an aggregator phase change (`boundary`)
            (bool found, bool boundary, Round memory prev) = _fetchPrevious(priceFeed, roundId);
            // The round before a phase's first one cannot be read: the phase change is the recovery
            if (!found) return boundary ? updatedAt : 0;
            // The previous phase's aggregator printed after this round: when the proxy switched is not
            // shown, so the switch counts as a recovery at the later round
            if (prev.updatedAt > updatedAt) return boundary ? prev.updatedAt : 0;
            // The settings the price was read with just before this round landed
            while (k > 0 && epochs[k - 1].from >= updatedAt) k--;
            if (k == 0 || epochs[k - 1].feed != priceFeed) return 0;
            uint256 stalePeriod = epochs[k - 1].stalePeriod;
            if (stalePeriod != 0) {
                if (!_roundReadable(prev.id, prev.answer, prev.startedAt, prev.answeredInRound, bounded, minAnswer, maxAnswer)) {
                    return updatedAt;
                }
                if (updatedAt - prev.updatedAt > stalePeriod) return updatedAt;
            }
            updatedAt = prev.updatedAt;
            roundId = prev.id;
        }
        return 0;
    }

    /// @dev The round before `id`, read through _previousRoundId. Where a phase's own predecessor cannot be
    ///      read (an aggregator whose first round on the proxy is not its round 1), the previous phase's
    ///      latest round is used. `found` is false when no earlier round can be read; `boundary` tells
    ///      that the round returned (or looked for) belongs to an earlier phase than `id`.
    function _fetchPrevious(AggregatorV3Interface feed, uint80 id)
        internal
        view
        returns (bool found, bool boundary, Round memory prev)
    {
        uint80 phase = id >> 64;
        (bool ok, uint80 prevId) = _previousRoundId(feed, id);
        if (ok) {
            (found, prev) = _tryRound(feed, prevId);
            boundary = phase != 0 && (prevId >> 64) != phase;
            if (found || boundary || phase <= 1) return (found, boundary, prev);
        } else {
            // No earlier phase (phase 1, or no phases at all): the feed's first round
            if (phase <= 1) return (false, false, prev);
            if (uint64(id) <= 1) return (false, true, prev);
        }
        // The phase's own earlier rounds cannot be read: it starts at `id`, so the previous phase is next
        boundary = true;
        (ok, prevId) = _previousRoundId(feed, uint80((phase << 64) | 1));
        if (ok) (found, prev) = _tryRound(feed, prevId);
    }

    /// @dev getRoundData(id), `found` when it returns a round with a timestamp
    function _tryRound(AggregatorV3Interface feed, uint80 id) internal view returns (bool found, Round memory r) {
        uint256 g = gasleft();
        try feed.getRoundData(id) returns (
            uint80, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound
        ) {
            r = Round(id, answer, startedAt, updatedAt, answeredInRound);
            found = updatedAt != 0;
        } catch {
            _requireGas(g);
        }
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

    /// @dev The feed's aggregator answer bounds, when it exposes them (as _getLatestPrice reads them).
    ///      `broken` tells that the feed names an aggregator whose bounds cannot be read, which makes
    ///      getPrice revert.
    function _answerBounds(AggregatorV3Interface priceFeed)
        internal
        view
        returns (bool bounded, int256 minAnswer, int256 maxAnswer, bool broken)
    {
        uint256 g3 = gasleft();
        try priceFeed.aggregator() returns (address aggregatorAddr) {
            if (aggregatorAddr != address(0)) {
                broken = true;
                uint256 g4 = gasleft();
                try AggregatorInterface(aggregatorAddr).minAnswer() returns (int192 lo) {
                    uint256 g5 = gasleft();
                    try AggregatorInterface(aggregatorAddr).maxAnswer() returns (int192 hi) {
                        return (true, int256(lo), int256(hi), false);
                    } catch { _requireGas(g5); }
                } catch { _requireGas(g4); }
            }
        } catch { _requireGas(g3); }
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
        uint256 restoredAt = _scanResume(_tokenSymbol, RESUME_RETENTION);
        bool readableBefore = _priceReadable(_tokenSymbol);
        _;
        if (!readableBefore && priceConfigured[_tokenSymbol] && _priceReadable(_tokenSymbol)) {
            restoredAt = block.timestamp;
        }
        AggregatorV3Interface feed = priceFeeds[_tokenSymbol];
        uint256 stalePeriod = priceStalePeriods[_tokenSymbol];
        if (stalePeriod != 0 && address(feed) != address(0)) priceConfigured[_tokenSymbol] = true;
        // The new feed's phase is the one recordPriceResume compares later phases with
        lastSeenPhase[_tokenSymbol] = _feedPhase(feed);
        FeedEpoch[] storage epochs = feedEpochs[_tokenSymbol];
        uint256 n = epochs.length;
        // Several changes in one block leave one entry: only the last settings are ever read with
        if (n != 0 && epochs[n - 1].from == block.timestamp) {
            epochs[n - 1].feed = feed;
            epochs[n - 1].stalePeriod = stalePeriod;
        } else {
            // The setting being replaced ends with its feed's current round
            if (n != 0) feedEpochEndRound[_tokenSymbol][n - 1] = _latestRoundId(epochs[n - 1].feed);
            epochs.push(FeedEpoch(feed, uint64(block.timestamp), stalePeriod));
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
        uint256 underlying = Calculations.mulDiv(normalizedPrice, 1e18, baseUnit);
        if (underlying == 0) revert ChainlinkOracle_ZeroPrice();
        return underlying;
    }

    /**
     * @notice Returns the moment from which getPrice(symbol) has been unreadable: the last moment at
     *         which it could be read.
     * @dev Read from the same history as priceLiveSeconds, so it is the start of the current
     *      unreadable period only: a round that went stale, was restored by a longer stale period and
     *      went stale again is unreadable since the second time, and a price disabled by a zero stale
     *      period is unreadable since it was disabled (or since it went stale before that). Returns 0
     *      when the price is readable, or when no readable moment is found (never set up, or the
     *      rounds that would show one cannot be fetched).
     * @param _tokenSymbol The symbol of the token (e.g., "USDC").
     * @return since Timestamp from which the price has been unreadable, or 0.
     */
    function priceUnavailableSince(string memory _tokenSymbol) public view returns (uint256 since) {
        if (_priceReadable(_tokenSymbol)) return 0;
        (, since) = _liveBetween(_tokenSymbol, 0, block.timestamp, 1);
    }

    /**
     * @notice Seconds of (`_from`, `_to`] in which getPrice(symbol) could be read.
     * @dev ClearingHouse markets accrue funding and the holding fee over these seconds only, so every
     *      readable interval since a market's last accrual is charged and every unreadable one is
     *      left out, however many of each there were and whether the price is readable now or not.
     *      Each moment is classified under the settings it was read with (feedEpochs, uptimeEpochs):
     *      - the token's feed round current at that moment had a positive answer inside the
     *        aggregator's bounds, was complete, and was at most the stale period old;
     *      - the sequencer uptime feed, when one was set, reported the sequencer up for more than
     *        the grace period.
     *      Rounds are walked back from the latest one, at most RESUME_LOOKBACK_ROUNDS per setting;
     *      time the walk does not reach within that limit counts as unreadable. The walk crosses
     *      Chainlink aggregator phases: before a phase's first round comes the previous phase's latest
     *      round (_fetchPrevious). Where no previous round can be fetched, the time before
     *      the oldest round seen counts as readable when that round is readable and as unreadable
     *      otherwise; for the uptime feed, the time before a "down" round whose predecessor cannot
     *      be fetched counts as up. The count stops once it reaches `_cap`, so a caller that uses at
     *      most `_cap` seconds does not pay for a longer walk; the result can exceed `_cap`.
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
        (live, ) = _liveBetween(_tokenSymbol, _from, _to, _cap);
    }

    /// @dev Readable seconds of (`from`, `to`] and the last readable moment in it (0 if none), going
    ///      back through the token's settings from the latest. Stops once `cap` seconds are found, and
    ///      at a setting whose walk ran out of RESUME_LOOKBACK_ROUNDS before reaching its start: the time
    ///      before that counts as unreadable, and is not looked for in earlier settings. One sequencer
    ///      uptime walk is shared by every setting and round (UptimeCursor): the intervals are visited
    ///      newest first, so it only moves back.
    function _liveBetween(string memory _tokenSymbol, uint256 from, uint256 to, uint256 cap)
        internal
        view
        returns (uint256 live, uint256 lastLive)
    {
        FeedEpoch[] storage epochs = feedEpochs[_tokenSymbol];
        UptimeCursor memory up;
        up.k = uptimeEpochs.length;
        for (uint256 k = epochs.length; k > 0 && to > from && live < cap; k--) {
            FeedEpoch memory epoch = epochs[k - 1];
            if (epoch.from >= to) continue;
            uint256 lo = epoch.from > from ? epoch.from : from;
            (uint256 found, uint256 last, bool exhausted) =
                _feedLive(epoch, feedEpochEndRound[_tokenSymbol][k - 1], lo, to, cap - live, up);
            live += found;
            if (lastLive == 0) lastLive = last;
            if (exhausted) break;
            to = lo;
        }
    }

    /// @dev A feed round as latestRoundData and getRoundData return it.
    struct Round {
        uint80 id;
        int256 answer;
        uint256 startedAt;
        uint256 updatedAt;
        uint80 answeredInRound;
    }

    /// @dev Where the shared walk back through the sequencer uptime feeds stands: `k` uptimeEpochs are
    ///      not yet passed (uptimeEpochs[k - 1] is the current one), and within its feed the walk is at
    ///      round `roundId` (status `status`, started at `since`) after `steps` rounds. `loaded` tells
    ///      that the current feed's walk has started, `failed` that its latest round could not be read,
    ///      `stopped` that the round before the current one cannot be had, and `noEarlier` that the walk
    ///      stopped for that reason (rather than at the round limit).
    struct UptimeCursor {
        uint256 k;
        bool loaded;
        bool failed;
        bool stopped;
        bool noEarlier;
        bool down;
        uint80 roundId;
        int256 status;
        uint256 since;
        uint256 steps;
    }

    /// @dev _liveBetween for (`lo`, `hi`] inside one FeedEpoch. A round is current from its updatedAt
    ///      until the next round's, and readable for the stale period at most. A closed setting is
    ///      walked from `endRound`, its feed's latest round when it was replaced, not from the feed's
    ///      latest round now. `exhausted` tells that RESUME_LOOKBACK_ROUNDS ran out before `lo`.
    function _feedLive(
        FeedEpoch memory epoch,
        uint80 endRound,
        uint256 lo,
        uint256 hi,
        uint256 cap,
        UptimeCursor memory up
    ) internal view returns (uint256 live, uint256 lastLive, bool exhausted) {
        AggregatorV3Interface feed = epoch.feed;
        if (epoch.stalePeriod == 0 || address(feed) == address(0)) return (0, 0, false);
        // getPrice also needs the feed's decimals and, when the feed names an aggregator, its bounds
        uint256 g18 = gasleft();
        try feed.decimals() returns (uint8) {} catch {
            _requireGas(g18);
            return (0, 0, false);
        }
        (bool bounded, int256 minAnswer, int256 maxAnswer, bool broken) = _answerBounds(feed);
        if (broken) return (0, 0, false);

        Round memory round;
        if (endRound != 0) {
            bool found;
            (found, round) = _tryRound(feed, endRound);
            if (!found) return (0, 0, false);
        } else {
            uint256 g19 = gasleft();
            try feed.latestRoundData() returns (
                uint80 id, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound
            ) {
                round = Round(id, answer, startedAt, updatedAt, answeredInRound);
            } catch {
                _requireGas(g19);
                return (0, 0, false);
            }
        }

        // (cursor, hi] is classified; `readable` is the readability of the oldest round seen and
        // `noEarlier` tells that the walk ended because the round before it cannot be had
        uint256 cursor = hi;
        bool readable;
        bool noEarlier = true;
        for (uint256 i = 0; ; i++) {
            if (i == RESUME_LOOKBACK_ROUNDS) {
                noEarlier = false;
                break;
            }
            if (round.updatedAt == 0 || round.updatedAt > block.timestamp) break;
            readable = _roundReadable(
                round.id, round.answer, round.startedAt, round.answeredInRound, bounded, minAnswer, maxAnswer
            );
            if (round.updatedAt < cursor) {
                if (readable) {
                    (uint256 got, uint256 last) = _roundLive(round, lo, cursor, epoch.stalePeriod, up);
                    live += got;
                    if (lastLive == 0) lastLive = last;
                    if (live >= cap) return (live, lastLive, false);
                }
                cursor = round.updatedAt;
            }
            if (cursor <= lo) return (live, lastLive, false);
            if (round.id == 0) break;
            // The previous round, across an aggregator phase change
            (bool found,, Round memory prev) = _fetchPrevious(feed, round.id);
            if (!found) break;
            round = prev;
        }
        // No round shows what was read in (lo, cursor]
        if (noEarlier && readable && cursor > lo) {
            (uint256 found, uint256 last) = _uptimeLive(lo, cursor, up);
            live += found;
            if (lastLive == 0) lastLive = last;
        }
        exhausted = !noEarlier && cursor > lo;
    }

    /// @dev Live seconds of a readable `round` that is current until `cursor`: from its updatedAt (or
    ///      startedAt, or `lo`, whichever is latest) for the stale period at most.
    function _roundLive(Round memory round, uint256 lo, uint256 cursor, uint256 stalePeriod, UptimeCursor memory up)
        internal
        view
        returns (uint256 found, uint256 last)
    {
        uint256 segLo = round.updatedAt > lo ? round.updatedAt : lo;
        if (round.startedAt > segLo) segLo = round.startedAt;
        uint256 segHi =
            stalePeriod > type(uint256).max - round.updatedAt ? type(uint256).max : round.updatedAt + stalePeriod;
        if (segHi > cursor) segHi = cursor;
        if (segHi > segLo) (found, last) = _uptimeLive(segLo, segHi, up);
    }

    /// @dev Seconds of (`lo`, `hi`] in which no sequencer uptime feed blocked getPrice, and the last
    ///      such moment (0 if none), going back through the uptime feed settings from where `up` stands.
    ///      Successive calls must ask for intervals that only move back in time.
    function _uptimeLive(uint256 lo, uint256 hi, UptimeCursor memory up)
        internal
        view
        returns (uint256 live, uint256 lastLive)
    {
        while (up.k > 0 && hi > lo) {
            UptimeEpoch memory epoch = uptimeEpochs[up.k - 1];
            if (epoch.from >= hi) {
                up.k--;
                up.loaded = false;
                continue;
            }
            uint256 from = epoch.from > lo ? epoch.from : lo;
            if (address(epoch.feed) == address(0)) {
                live += hi - from;
                if (lastLive == 0) lastLive = hi;
            } else {
                (uint256 found, uint256 last) = _uptimeFeedLive(epoch.feed, from, hi, up);
                live += found;
                if (lastLive == 0) lastLive = last;
            }
            hi = from;
            // The interval reaches back past this setting's start: the next one is older
            if (from == epoch.from) {
                up.k--;
                up.loaded = false;
            }
        }
        // Before the first setting there was no uptime feed
        if (up.k == 0 && hi > lo) {
            live += hi - lo;
            if (lastLive == 0) lastLive = hi;
        }
    }

    /// @dev _uptimeLive for (`lo`, `hi`] under one uptime feed, continuing the walk `up` holds for it. A
    ///      status round holds from its startedAt until the next round's: "down" blocks getPrice
    ///      throughout, "up" for the grace period after it started.
    function _uptimeFeedLive(AggregatorV3Interface feed, uint256 lo, uint256 hi, UptimeCursor memory up)
        internal
        view
        returns (uint256 live, uint256 lastLive)
    {
        if (!up.loaded) {
            up.loaded = true;
            up.failed = false;
            up.stopped = false;
            up.noEarlier = true;
            up.down = false;
            up.steps = 0;
            uint256 g21 = gasleft();
            try feed.latestRoundData() returns (uint80 id, int256 answer, uint256 startedAt, uint256, uint80) {
                (up.roundId, up.status, up.since) = (id, answer, startedAt);
            } catch {
                _requireGas(g21);
                up.failed = true;
            }
        }
        if (up.failed) return (0, 0);

        // (cursor, hi] is classified; up.down is the status of the oldest round seen
        uint256 cursor = hi;
        while (true) {
            if (up.steps == RESUME_LOOKBACK_ROUNDS) {
                up.noEarlier = false;
                break;
            }
            if (up.since == 0 || up.since > block.timestamp) break;
            up.down = up.status != 0;
            if (up.since < cursor) {
                if (!up.down) {
                    uint256 upFrom = up.since + SEQUENCER_GRACE_PERIOD;
                    if (upFrom < lo) upFrom = lo;
                    if (upFrom < cursor) {
                        live += cursor - upFrom;
                        if (lastLive == 0) lastLive = cursor;
                    }
                }
                cursor = up.since;
            }
            if (cursor <= lo) return (live, lastLive);
            if (up.roundId == 0 || up.stopped) break;
            // The previous status round, across an aggregator phase change
            (bool found,, Round memory prev) = _fetchPrevious(feed, up.roundId);
            if (!found) {
                up.stopped = true;
                break;
            }
            (up.roundId, up.status, up.since) = (prev.id, prev.answer, prev.startedAt);
            up.steps++;
        }
        // No round shows the status in (lo, cursor]: the sequencer was up before it went down
        if (up.noEarlier && up.down && cursor > lo) {
            live += cursor - lo;
            if (lastLive == 0) lastLive = cursor;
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
        try AggregatorV3Interface(_priceFeedAddress).decimals() returns (uint8) {} catch {
            _requireGas(g12);
            revert Oracle_IncompatibleFeed();
        }
        uint256 g13 = gasleft();
        try AggregatorV3Interface(_priceFeedAddress).latestRoundData() returns (
            uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound
        ) {
            uint256 stalePeriod = priceStalePeriods[_tokenSymbol];
            if (
                stalePeriod != 0
                    && (
                        answer <= 0 || startedAt == 0 || startedAt > block.timestamp || answeredInRound < roundId
                            || updatedAt > block.timestamp || block.timestamp - updatedAt > stalePeriod
                    )
            ) revert Oracle_IncompatibleFeed();
        } catch {
            _requireGas(g13);
            revert Oracle_IncompatibleFeed();
        }
        priceFeeds[_tokenSymbol] = AggregatorV3Interface(_priceFeedAddress);
        emit PriceFeedSet(_tokenSymbol, _priceFeedAddress);
    }

    /**
     * @notice Sets the base unit for a token, used in price calculations.
     * @dev The base unit is the token's value with its native decimals (e.g., 1e18 for ETH, 1e6 for USDC).
     * @param _tokenSymbol The symbol of the token (e.g., "ETH").
     * @param _baseUnit The base unit of the token: a power of ten, at most 1e36.
     */
    function setBaseUnit(string memory _tokenSymbol, uint256 _baseUnit) external onlyActiveOwner {
        if (_baseUnit == 0 || _baseUnit > 1e36) revert Oracle_InvalidBaseUnit();
        baseUnits[_tokenSymbol] = _baseUnit;
        emit BaseUnitSet(_tokenSymbol, _baseUnit);
    }

    /**
     * @notice Sets the address for the L2 sequencer uptime feed.
     * @dev Find addresses in the Chainlink documentation. Set to address(0) to disable.
     * @param _uptimeFeedAddress The address of the uptime feed contract.
     */
    function setSequencerUptimeFeed(address _uptimeFeedAddress) external onlyActiveOwner {
        // Zero disables the check; any other address must be a contract that answers latestRoundData.
        if (_uptimeFeedAddress != address(0)) {
            if (_uptimeFeedAddress.code.length == 0) revert Oracle_InvalidAddress();
            uint256 g14 = gasleft();
            try AggregatorV3Interface(_uptimeFeedAddress).latestRoundData() returns (
                uint80, int256, uint256, uint256, uint80
            ) {} catch {
                _requireGas(g14);
                revert Oracle_IncompatibleFeed();
            }
        }
        // The grace end the replaced feed shows is kept; if the old feed blocked prices and the new
        // one does not, prices are restored by this change and the reaction window starts now.
        (bool blockedBefore, uint256 restoredAt) = _sequencerState();
        sequencerUptimeFeed = AggregatorV3Interface(_uptimeFeedAddress);
        if (blockedBefore) {
            (bool blockedAfter, ) = _sequencerState();
            if (!blockedAfter) restoredAt = block.timestamp;
        }
        // The time before the change stays classified under the uptime feed it was read with
        uint256 n = uptimeEpochs.length;
        if (n != 0 && uptimeEpochs[n - 1].from == block.timestamp) {
            uptimeEpochs[n - 1].feed = AggregatorV3Interface(_uptimeFeedAddress);
        } else {
            uptimeEpochs.push(UptimeEpoch(AggregatorV3Interface(_uptimeFeedAddress), uint64(block.timestamp)));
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
                if (sequencerStartedAt == 0) revert PriceIsStale();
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
        if (feedDecimals == 18) {
            return price;
        }
        if (feedDecimals < 18) {
            return price * (10**(18 - feedDecimals));
        }
        uint256 divisor = 10**(feedDecimals - 18);
        require(divisor != 0, "Oracle: invalid decimals");
        // A positive answer below one 1e18 unit would read as a zero price
        uint256 normalized = price / divisor;
        if (normalized == 0) revert ChainlinkOracle_ZeroPrice();
        return normalized;
    }
}
