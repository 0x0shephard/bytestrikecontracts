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
    ///         feed, longer stale period) that itself made the price readable. On an unacknowledged
    ///         aggregator phase mismatch, `priceResumedAt` (and `recordPriceResume`) reports
    ///         `block.timestamp` even if the price is currently unreadable.
    mapping(string => uint256) public priceRestoredAt;
    /// @notice Latest recorded end of a sequencer grace period that the current uptime feed no longer
    ///         shows: the grace end the replaced feed reported, or the time of an uptime feed change
    ///         that itself made prices readable. On an unacknowledged sequencer phase mismatch,
    ///         `sequencerGraceEndsAt` returns at least `block.timestamp` even if prices are unreadable.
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
    /// @notice Last acknowledged Chainlink aggregator phase per token symbol. Any proxy phase upgrade
    ///         holds the reaction window open until permissionless recordPriceResume(symbol) runs.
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

    uint256 internal constant MAX_PHASE_TRANSITIONS = 4;
    uint256 internal constant MAX_FORWARD_PROBES = 8;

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
     *      scan's round limit. On an unacknowledged phase mismatch (`_latestPhase != feedPhase`),
     *      returns `block.timestamp` (when `_within != 0`) even if the price is currently unreadable.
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
     *         whenever LiquidationReactionWindow() is observed after a Chainlink phase upgrade.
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
        Budget memory b = Budget(RESUME_LOOKBACK_ROUNDS, RESUME_LOOKBACK_ROUNDS, MAX_PHASE_TRANSITIONS, false, false);
        (, since) = _liveBetween(_tokenSymbol, 0, block.timestamp, 1, b);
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
     *      Rounds are walked back from the latest one under a shared read budget (at most
     *      RESUME_LOOKBACK_ROUNDS price and uptime reads and MAX_PHASE_TRANSITIONS phase steps); time
     *      the walk does not reach within that limit counts as unreadable. Time in an unacknowledged
     *      phase upgrade (`curPhase > feedMaxObservedPhase`) does not count as readable (contributes 0
     *      and steps back to the latest acknowledged phase bounded by the new phase's first round);
     *      historical acknowledged phases are walked via `feedPrevPhase` (`_loadPhaseEndRound`). Within
     *      a phase where no earlier round can be fetched, the remaining time before the oldest round
     *      seen counts as readable when that round is readable and as unreadable otherwise; for the
     *      uptime feed, the time before a "down" round whose predecessor cannot be fetched counts as
     *      up. The count stops once it reaches `_cap`, so a caller that uses at most `_cap` seconds
     *      does not pay for a longer walk; the result can exceed `_cap`.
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
        Budget memory b = Budget(RESUME_LOOKBACK_ROUNDS, RESUME_LOOKBACK_ROUNDS, MAX_PHASE_TRANSITIONS, false, false);
        (live, ) = _liveBetween(_tokenSymbol, _from, _to, _cap, b);
    }

    /**
     * @notice Batch variant of priceLiveSeconds across multiple non-overlapping intervals under
     *         explicit aggregate price-round and uptime-round read budgets.
     * @dev `exhausted` is true strictly when a read budget is hit before traversal completes (not when
     *      `_cap` is reached).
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
        lives = new uint256[](len);
        uint256 maxTransitions = len == 0 ? MAX_PHASE_TRANSITIONS : MAX_PHASE_TRANSITIONS * len;
        Budget memory b = Budget(_maxPriceReads, _maxUptimeReads, maxTransitions, false, false);
        uint256 remainingCap = _cap;
        for (uint256 i = 0; i < len && remainingCap != 0 && !b.priceExhausted && !b.uptimeExhausted; i++) {
            uint256 to = _ends[i] > block.timestamp ? block.timestamp : _ends[i];
            if (to <= _starts[i]) continue;
            (uint256 found, ) = _liveBetween(_tokenSymbol, _starts[i], to, remainingCap, b);
            lives[i] = found;
            remainingCap = found < remainingCap ? remainingCap - found : 0;
        }
        exhausted = remainingCap != 0 && (b.priceExhausted || b.uptimeExhausted);
    }

    /// @dev Call-wide read budgets shared across all segments, feed epochs, phases, and uptime epochs.
    struct Budget {
        uint256 priceReads;
        uint256 uptimeReads;
        uint256 phaseTransitions;
        bool priceExhausted;
        bool uptimeExhausted;
    }

    /// @dev Readable seconds of (`from`, `to`] and the last readable moment in it (0 if none), going
    ///      back through the token's settings from the latest. Stops once `cap` seconds are found.
    function _liveBetween(string memory _tokenSymbol, uint256 from, uint256 to, uint256 cap, Budget memory b)
        internal
        view
        returns (uint256 live, uint256 lastLive)
    {
        FeedEpoch[] storage epochs = feedEpochs[_tokenSymbol];
        for (uint256 k = epochs.length; k > 0 && to > from && live < cap && !b.priceExhausted && !b.uptimeExhausted; k--) {
            FeedEpoch memory epoch = epochs[k - 1];
            if (epoch.from >= to) continue;
            uint256 lo = epoch.from > from ? epoch.from : from;
            (uint256 found, uint256 last) = _feedLive(epoch, lo, to, cap - live, b);
            live += found;
            if (lastLive == 0) lastLive = last;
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

    /// @dev Coalesced contiguous readable price stretch so _uptimeLive runs once per stretch instead
    ///      of once per price round.
    struct Run {
        uint256 lo;
        uint256 hi;
        uint256 live;
        uint256 lastLive;
    }

    function _closeRun(Run memory r, Budget memory b) internal view {
        if (r.hi > r.lo && !b.uptimeExhausted) {
            (uint256 found, uint256 last) = _uptimeLive(r.lo, r.hi, b);
            r.live += found;
            if (r.lastLive == 0) r.lastLive = last;
        }
        r.hi = r.lo;
    }

    function _addToRun(Run memory r, uint256 lo, uint256 hi, uint256 cap, Budget memory b) internal view {
        if (r.hi == r.lo || hi != r.lo) {
            _closeRun(r, b);
            r.hi = hi;
        }
        r.lo = lo;
        if (r.live + (r.hi - r.lo) >= cap) _closeRun(r, b);
    }

    function _loadInitialRound(AggregatorV3Interface feed, uint80 endRoundId, Budget memory b)
        internal
        view
        returns (Round memory round, bool ok)
    {
        if (endRoundId != 0) {
            if (b.priceReads == 0) {
                b.priceExhausted = true;
                return (round, false);
            }
            b.priceReads--;
            uint256 g0 = gasleft();
            try feed.getRoundData(endRoundId) returns (
                uint80, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound
            ) {
                return (Round(endRoundId, answer, startedAt, updatedAt, answeredInRound), true);
            } catch {
                _requireGas(g0);
            }
        }
        if (b.priceReads == 0) {
            b.priceExhausted = true;
            return (round, false);
        }
        b.priceReads--;
        uint256 g19 = gasleft();
        try feed.latestRoundData() returns (
            uint80 id, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound
        ) {
            return (Round(id, answer, startedAt, updatedAt, answeredInRound), true);
        } catch {
            _requireGas(g19);
            return (round, false);
        }
    }

    function _firstRoundTimestamp(AggregatorV3Interface feed, uint16 phase, Budget memory b)
        internal
        view
        returns (uint256)
    {
        if (b.priceReads == 0) {
            b.priceExhausted = true;
            return 0;
        }
        b.priceReads--;
        uint80 firstId = (uint80(phase) << 64) | 1;
        uint256 g = gasleft();
        try feed.getRoundData(firstId) returns (uint80, int256, uint256, uint256 updatedAt, uint80) {
            if (updatedAt != 0 && updatedAt <= block.timestamp) return updatedAt;
        } catch {
            _requireGas(g);
        }
        return 0;
    }

    function _loadPhaseEndRound(AggregatorV3Interface feed, uint16 phase, Budget memory b)
        internal
        view
        returns (Round memory round, bool ok)
    {
        if (b.priceReads == 0) {
            b.priceExhausted = true;
            return (round, false);
        }
        // Preferred path on real Chainlink proxies: phaseAggregators(phase).latestRoundData()
        b.priceReads--;
        uint256 g = gasleft();
        try IAggregatorProxyPhase(address(feed)).phaseAggregators(phase) returns (address oldAgg) {
            if (oldAgg != address(0)) {
                if (b.priceReads == 0) {
                    b.priceExhausted = true;
                    return (round, false);
                }
                b.priceReads--;
                uint256 g2 = gasleft();
                try AggregatorV3Interface(oldAgg).latestRoundData() returns (
                    uint80 aggId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 ansId
                ) {
                    if (aggId != 0 && updatedAt != 0 && updatedAt <= block.timestamp) {
                        uint80 proxyId = (uint80(phase) << 64) | uint80(uint64(aggId));
                        uint80 proxyAns = (uint80(phase) << 64) | uint80(uint64(ansId));
                        return (Round(proxyId, answer, startedAt, updatedAt, proxyAns), true);
                    }
                } catch {
                    _requireGas(g2);
                }
            }
        } catch {
            _requireGas(g);
        }

        // Fallback for proxies without phaseAggregators: bounded forward discovery from feedPhaseLastRound
        uint80 knownId = feedPhaseLastRound[address(feed)][phase];
        if (knownId == 0) return (round, false);
        if (b.priceReads == 0) {
            b.priceExhausted = true;
            return (round, false);
        }
        b.priceReads--;
        uint256 g3 = gasleft();
        try feed.getRoundData(knownId) returns (
            uint80, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound
        ) {
            if (updatedAt == 0 || updatedAt > block.timestamp) {
                return (round, false);
            }
            round = Round(knownId, answer, startedAt, updatedAt, answeredInRound);
            ok = true;
        } catch {
            _requireGas(g3);
            return (round, false);
        }
        // Advance up to MAX_FORWARD_PROBES rounds within the same phase
        uint80 curId = knownId;
        for (uint256 step = 0; step < MAX_FORWARD_PROBES; step++) {
            if (uint64(curId) == type(uint64).max) break;
            if (b.priceReads == 0) {
                b.priceExhausted = true;
                return (round, false);
            }
            uint80 nextId = curId + 1;
            b.priceReads--;
            uint256 g4 = gasleft();
            try feed.getRoundData(nextId) returns (
                uint80, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound
            ) {
                if (updatedAt == 0 || updatedAt > block.timestamp) break;
                round = Round(nextId, answer, startedAt, updatedAt, answeredInRound);
                curId = nextId;
            } catch {
                _requireGas(g4);
                break;
            }
        }
    }

    function _walkPhaseRounds(
        AggregatorV3Interface feed,
        uint256 stalePeriod,
        Round memory round,
        uint256 lo,
        uint256 hi,
        uint256 cap,
        bool bounded,
        int256 minAnswer,
        int256 maxAnswer,
        Run memory run,
        Budget memory b
    ) internal view {
        uint256 cursor = hi;
        bool readable;
        bool noEarlier = true;
        bool phased = uint16(round.id >> 64) != 0;
        for (;;) {
            if (round.updatedAt == 0 || round.updatedAt > block.timestamp) break;
            readable = _roundReadable(
                round.id, round.answer, round.startedAt, round.answeredInRound, bounded, minAnswer, maxAnswer
            );
            if (round.updatedAt < cursor) {
                if (readable) {
                    uint256 segLo = round.updatedAt > lo ? round.updatedAt : lo;
                    if (round.startedAt > segLo) segLo = round.startedAt;
                    uint256 segHi = stalePeriod > type(uint256).max - round.updatedAt
                        ? type(uint256).max
                        : round.updatedAt + stalePeriod;
                    if (segHi > cursor) segHi = cursor;
                    if (segHi > segLo) {
                        _addToRun(run, segLo, segHi, cap, b);
                        if (run.live >= cap || b.uptimeExhausted) return;
                    }
                }
                cursor = round.updatedAt;
            }
            if (cursor <= lo) return;
            if (round.id == 0 || (phased && uint64(round.id) <= 1)) break;
            if (b.priceReads == 0) {
                noEarlier = false;
                b.priceExhausted = true;
                break;
            }
            b.priceReads--;
            uint256 g20 = gasleft();
            try feed.getRoundData(round.id - 1) returns (
                uint80, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound
            ) {
                round = Round(round.id - 1, answer, startedAt, updatedAt, answeredInRound);
            } catch {
                _requireGas(g20);
                break;
            }
        }
        // No round shows what was read in (lo, cursor]
        if (noEarlier && readable && cursor > lo && !b.uptimeExhausted) {
            _addToRun(run, lo, cursor, cap, b);
        }
    }

    /// @dev _liveBetween for (`lo`, `hi`] inside one FeedEpoch. A round is current from its updatedAt
    ///      until the next round's, and readable for the stale period at most.
    function _feedLive(FeedEpoch memory epoch, uint256 lo, uint256 hi, uint256 cap, Budget memory b)
        internal
        view
        returns (uint256 live, uint256 lastLive)
    {
        AggregatorV3Interface feed = epoch.feed;
        if (epoch.stalePeriod == 0 || address(feed) == address(0)) return (0, 0);
        // getPrice also needs the feed's decimals (<= 18) and, when the feed names an aggregator, its bounds
        uint256 g18 = gasleft();
        try feed.decimals() returns (uint8 dec) {
            if (dec > 18) return (0, 0);
        } catch {
            _requireGas(g18);
            return (0, 0);
        }
        (bool bounded, int256 minAnswer, int256 maxAnswer, bool broken) = _answerBounds(feed);
        if (broken) return (0, 0);

        (Round memory round, bool ok) = _loadInitialRound(feed, epoch.endRoundId, b);
        if (!ok) return (0, 0);

        Run memory run;
        uint16 curPhase = uint16(round.id >> 64);
        uint256 phaseHi = hi;
        bool useInitial = true;

        while (phaseHi > lo && run.live < cap && !b.priceExhausted && !b.uptimeExhausted) {
            if (curPhase == 0) {
                _walkPhaseRounds(
                    feed, epoch.stalePeriod, round, lo, phaseHi, cap, bounded, minAnswer, maxAnswer, run, b
                );
                break;
            }
            uint16 maxObs = feedMaxObservedPhase[address(feed)];
            if (maxObs != 0 && curPhase > maxObs) {
                // Unacknowledged new phase contributes 0; step back to maxObs bounded by new phase start
                uint256 firstTs = _firstRoundTimestamp(feed, curPhase, b);
                if (b.priceExhausted) break;
                if (firstTs == 0) firstTs = epoch.endRoundId != 0 ? phaseHi : 0;
                if (firstTs < phaseHi) phaseHi = firstTs;
                if (phaseHi <= lo) break;
                if (b.phaseTransitions == 0) {
                    b.priceExhausted = true;
                    break;
                }
                b.phaseTransitions--;
                curPhase = maxObs;
                useInitial = false;
                continue;
            }
            uint256 obsAt = feedPhaseObservedAt[address(feed)][curPhase];
            uint256 phaseLo = obsAt > lo ? obsAt : lo;
            if (phaseHi > phaseLo) {
                Round memory startRound;
                bool hasRound;
                if (useInitial) {
                    startRound = round;
                    hasRound = true;
                } else {
                    (startRound, hasRound) = _loadPhaseEndRound(feed, curPhase, b);
                    if (b.priceExhausted) break;
                }
                if (hasRound) {
                    _walkPhaseRounds(
                        feed, epoch.stalePeriod, startRound, phaseLo, phaseHi, cap, bounded, minAnswer, maxAnswer, run, b
                    );
                    if (run.live >= cap || b.priceExhausted || b.uptimeExhausted) break;
                }
            }
            if (obsAt == 0 || obsAt <= lo) break;
            uint16 prevP = feedPrevPhase[address(feed)][curPhase];
            if (prevP == 0) break;
            if (b.phaseTransitions == 0) {
                b.priceExhausted = true;
                break;
            }
            b.phaseTransitions--;
            if (obsAt < phaseHi) phaseHi = obsAt;
            curPhase = prevP;
            useInitial = false;
        }

        _closeRun(run, b);
        return (run.live, run.lastLive);
    }

    /// @dev Seconds of (`lo`, `hi`] in which no sequencer uptime feed blocked getPrice, and the last
    ///      such moment (0 if none), going back through the uptime feed settings from the latest.
    function _uptimeLive(uint256 lo, uint256 hi, Budget memory b) internal view returns (uint256 live, uint256 lastLive) {
        for (uint256 k = uptimeEpochs.length; k > 0 && hi > lo && !b.uptimeExhausted; k--) {
            UptimeEpoch memory epoch = uptimeEpochs[k - 1];
            if (epoch.from >= hi) continue;
            uint256 from = epoch.from > lo ? epoch.from : lo;
            if (address(epoch.feed) == address(0)) {
                live += hi - from;
                if (lastLive == 0) lastLive = hi;
            } else {
                (uint256 found, uint256 last) = _uptimeFeedLive(epoch.feed, epoch.endRoundId, from, hi, b);
                live += found;
                if (lastLive == 0) lastLive = last;
                if (b.uptimeExhausted) return (live, lastLive);
            }
            hi = from;
        }
        // Before the first setting there was no uptime feed
        if (hi > lo && !b.uptimeExhausted) {
            live += hi - lo;
            if (lastLive == 0) lastLive = hi;
        }
    }

    /// @dev _uptimeLive for (`lo`, `hi`] under one uptime feed. A status round holds from its
    ///      startedAt until the next round's: "down" blocks getPrice throughout, "up" for the grace
    ///      period after it started.
    function _uptimeFeedLive(AggregatorV3Interface feed, uint80 endRoundId, uint256 lo, uint256 hi, Budget memory b)
        internal
        view
        returns (uint256 live, uint256 lastLive)
    {
        uint80 roundId;
        int256 status;
        uint256 since;
        bool loaded;
        if (endRoundId != 0) {
            if (b.uptimeReads == 0) {
                b.uptimeExhausted = true;
                return (0, 0);
            }
            b.uptimeReads--;
            uint256 g21a = gasleft();
            try feed.getRoundData(endRoundId) returns (uint80, int256 answer, uint256 startedAt, uint256, uint80) {
                (roundId, status, since, loaded) = (endRoundId, answer, startedAt, true);
            } catch {
                _requireGas(g21a);
            }
        }
        if (!loaded) {
            if (b.uptimeReads == 0) {
                b.uptimeExhausted = true;
                return (0, 0);
            }
            b.uptimeReads--;
            uint256 g21 = gasleft();
            try feed.latestRoundData() returns (uint80 id, int256 answer, uint256 startedAt, uint256, uint80) {
                (roundId, status, since) = (id, answer, startedAt);
            } catch {
                _requireGas(g21);
                return (0, 0);
            }
        }

        // (cursor, hi] is classified; `down` is the status of the oldest round seen and `noEarlier`
        // tells that the walk ended because the round before it cannot be had
        uint256 cursor = hi;
        bool down;
        bool noEarlier = true;
        bool phased = uint16(roundId >> 64) != 0;
        for (;;) {
            if (since == 0 || since > block.timestamp) break;
            down = status != 0;
            if (since < cursor) {
                if (!down) {
                    uint256 upFrom = since + SEQUENCER_GRACE_PERIOD;
                    if (upFrom < lo) upFrom = lo;
                    if (upFrom < cursor) {
                        live += cursor - upFrom;
                        if (lastLive == 0) lastLive = cursor;
                    }
                }
                cursor = since;
            }
            if (cursor <= lo) return (live, lastLive);
            if (roundId == 0 || (phased && uint64(roundId) <= 1)) break;
            if (b.uptimeReads == 0) {
                noEarlier = false;
                b.uptimeExhausted = true;
                break;
            }
            b.uptimeReads--;
            uint256 g22 = gasleft();
            try feed.getRoundData(roundId - 1) returns (uint80, int256 answer, uint256 startedAt, uint256, uint80) {
                (roundId, status, since) = (roundId - 1, answer, startedAt);
            } catch {
                _requireGas(g22);
                break;
            }
        }
        // No round shows the status in (lo, cursor]: the sequencer was up before it went down
        if (noEarlier && down && cursor > lo) {
            live += cursor - lo;
            if (lastLive == 0) lastLive = cursor;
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
