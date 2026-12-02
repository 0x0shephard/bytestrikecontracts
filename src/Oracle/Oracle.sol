//SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

//@dev - having same stale time period for uptime and price staleness check

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {AggregatorV3Interface, AggregatorInterface} from "./Interfaces/AggregatorV3Interface.sol";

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
 */
contract Oracle is Ownable2Step {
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

    /// @dev Readability of a price at the last owner change that could alter it (`at`): whether it
    ///      was unreadable just before the change and, if so, since when (0 if unknown).
    struct PolicyMark {
        uint64 at;
        uint64 since;
        bool wasUnreadable;
    }

    /// @dev An unreadable period that an owner change ended at `until`; it began at `since` (0 if
    ///      unknown).
    struct RestoredOutage {
        uint64 since;
        uint64 until;
    }

    /// @notice Per token: readability at the last change of its feed or stale period. Time before
    ///         the change keeps the classification it had under the settings of that time.
    mapping(string => PolicyMark) public policyMarks;
    /// @notice Per token: the last unreadable period that a change of its feed or stale period ended.
    mapping(string => RestoredOutage) public restoredOutages;
    /// @notice Readability under the sequencer uptime feed at its last change.
    PolicyMark public sequencerMark;
    /// @notice The last sequencer-blocked period that an uptime feed change ended.
    RestoredOutage public sequencerOutage;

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
     *      scan's round limit.
     * @param _tokenSymbol The symbol of the token (e.g., "USDC").
     * @param _within How far back, in seconds, a recovery is still reported.
     * @return The time of the latest recovery within `_within`, or 0.
     */
    function priceResumedAt(string memory _tokenSymbol, uint256 _within) external view returns (uint256) {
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
        _recordRestored(_tokenSymbol, _scanResume(_tokenSymbol, RESUME_RETENTION));
    }

    /**
     * @dev Walks back from the latest round while the rounds are younger than `_within`, through at
     *      most RESUME_LOOKBACK_ROUNDS rounds, and returns the updatedAt of the first round that ended
     *      an unreadable period: one that landed more than the stale period after the round before
     *      it, or whose previous round getPrice could not have read (non-positive answer, incomplete
     *      or carried-over round, answer at or outside the aggregator's bounds). Only readable rounds
     *      are walked, so a round that left the price unreadable never starts the clock. Returns 0
     *      when no such round is found, when the latest round is itself unreadable, when no feed or
     *      stale period is set, or when a previous round cannot be fetched (e.g. the first round of a
     *      new aggregator phase).
     */
    function _scanResume(string memory _tokenSymbol, uint256 _within) internal view returns (uint256) {
        uint256 stalePeriod = priceStalePeriods[_tokenSymbol];
        AggregatorV3Interface priceFeed = priceFeeds[_tokenSymbol];
        if (stalePeriod == 0 || address(priceFeed) == address(0)) return 0;
        (bool bounded, int256 minAnswer, int256 maxAnswer) = _answerBounds(priceFeed);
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
            uint256 g2 = gasleft();
            try priceFeed.getRoundData(roundId - 1) returns (
                uint80, int256 prevAnswer, uint256 prevStartedAt, uint256 prevUpdatedAt, uint80 prevAnsweredInRound
            ) {
                if (prevUpdatedAt == 0 || prevUpdatedAt > updatedAt) return 0;
                if (
                    !_roundReadable(
                        roundId - 1, prevAnswer, prevStartedAt, prevAnsweredInRound, bounded, minAnswer, maxAnswer
                    )
                ) return updatedAt;
                if (updatedAt - prevUpdatedAt > stalePeriod) return updatedAt;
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
    function _answerBounds(AggregatorV3Interface priceFeed)
        internal
        view
        returns (bool bounded, int256 minAnswer, int256 maxAnswer)
    {
        uint256 g3 = gasleft();
        try priceFeed.aggregator() returns (address aggregatorAddr) {
            if (aggregatorAddr != address(0)) {
                uint256 g4 = gasleft();
                try AggregatorInterface(aggregatorAddr).minAnswer() returns (int192 lo) {
                    uint256 g5 = gasleft();
                    try AggregatorInterface(aggregatorAddr).maxAnswer() returns (int192 hi) {
                        return (true, int256(lo), int256(hi));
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

    /// @dev Keeps a token's recovery time across an owner change of its feed or stale period: the
    ///      recovery the old configuration shows is recorded first, and if the change itself makes an
    ///      unreadable price readable, the change is the recovery. A symbol being configured for the
    ///      first time has nothing to recover from.
    modifier keepsPriceRecovery(string memory _tokenSymbol) {
        bool configured = priceStalePeriods[_tokenSymbol] != 0 && address(priceFeeds[_tokenSymbol]) != address(0);
        uint256 restoredAt = _scanResume(_tokenSymbol, RESUME_RETENTION);
        bool readableBefore = _priceReadable(_tokenSymbol);
        uint256 sinceBefore = readableBefore ? 0 : priceUnavailableSince(_tokenSymbol);
        _;
        if (configured) {
            // Time before the change keeps its classification: an outage the change ends is kept as
            // an outage, and a price the change makes unreadable was live until the change.
            if (!readableBefore && _priceReadable(_tokenSymbol)) {
                restoredAt = block.timestamp;
                restoredOutages[_tokenSymbol] = RestoredOutage(uint64(sinceBefore), uint64(block.timestamp));
            }
            policyMarks[_tokenSymbol] = PolicyMark(uint64(block.timestamp), uint64(sinceBefore), !readableBefore);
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
        return (normalizedPrice * 1e18) / baseUnit;
    }

    /**
     * @notice Returns the moment from which getPrice(symbol) has been unreadable, so funding can be
     *         accrued for the time before it and skipped only for the outage itself.
     * @dev Covers the outages whose start can be read from the feeds: a stale price round (stale from
     *      updatedAt + stale period), a sequencer that is down (since the status round started) and a
     *      sequencer inside its grace period after a restart (since the previous, down, status round
     *      started). Returns 0 when the price is readable, or when the start of the outage cannot be
     *      determined (zero or out-of-bounds price, incomplete round, missing previous status round).
     * @param _tokenSymbol The symbol of the token (e.g., "USDC").
     * @return since Timestamp from which the price has been unreadable, or 0.
     */
    function priceUnavailableSince(string memory _tokenSymbol) public view returns (uint256 since) {
        uint256 roundAt;
        (since, roundAt) = _priceUnavailableSince(_tokenSymbol);
        // An outage that an owner change left in place (no round has landed since) keeps the start
        // it had before the change, or stays unknown.
        PolicyMark memory mark = policyMarks[_tokenSymbol];
        if (since != 0 && mark.wasUnreadable && roundAt <= mark.at && mark.since < since) since = mark.since;
    }

    /**
     * @notice Start of an unreadable period that an owner change (feed, stale period or uptime feed)
     *         ended after `_after`, so a caller that accrued up to `_after` can leave it out.
     * @dev ClearingHouse and vAMM call it with the market's last funding time when the price is
     *      readable: a change that makes an unreadable price readable must not turn the time it was
     *      unreadable into chargeable time.
     * @return since Start of the earliest such period (0 if its start is unknown), or
     *         type(uint256).max when there is none.
     */
    function restoredOutageSince(string memory _tokenSymbol, uint256 _after) external view returns (uint256 since) {
        since = type(uint256).max;
        RestoredOutage memory outage = restoredOutages[_tokenSymbol];
        if (outage.until > _after) since = outage.since;
        outage = sequencerOutage;
        if (outage.until > _after && outage.since < since) since = outage.since;
    }

    /// @dev priceUnavailableSince under the current settings, with the latest round's updatedAt.
    function _priceUnavailableSince(string memory _tokenSymbol) internal view returns (uint256 since, uint256 roundAt) {
        uint256 stalePeriod = priceStalePeriods[_tokenSymbol];
        AggregatorV3Interface priceFeed = priceFeeds[_tokenSymbol];
        if (stalePeriod == 0 || address(priceFeed) == address(0)) return (0, 0);
        since = type(uint256).max;

        since = _sequencerBlockedSince();
        if (since == 0) return (0, 0);

        uint256 g8 = gasleft();
        try priceFeed.latestRoundData() returns (
            uint80 roundId, int256 price, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound
        ) {
            if (price <= 0 || startedAt == 0 || answeredInRound < roundId || updatedAt > block.timestamp) return (0, 0);
            // A round at or outside the aggregator's bounds is unreadable (getPrice reverts
            // PriceOutOfBounds) from the moment it landed, which this round does not tell: unknown.
            uint256 g9 = gasleft();
            try priceFeed.aggregator() returns (address aggregatorAddr) {
                if (aggregatorAddr != address(0)) {
                    AggregatorInterface aggregator = AggregatorInterface(aggregatorAddr);
                    if (price <= int256(aggregator.minAnswer()) || price >= int256(aggregator.maxAnswer())) return (0, 0);
                }
            } catch { _requireGas(g9); }
            roundAt = updatedAt;
            uint256 staleFrom = updatedAt + stalePeriod;
            if (staleFrom < block.timestamp) {
                // Readable at the last owner change: live through it, whatever the new settings say
                PolicyMark memory mark = policyMarks[_tokenSymbol];
                if (!mark.wasUnreadable && mark.at > staleFrom) staleFrom = mark.at;
                if (staleFrom < since) since = staleFrom;
            }
        } catch {
            _requireGas(g8);
            return (0, 0);
        }

        // Nothing found that makes the price unreadable now: it is readable, or the cause is unknown
        if (since > block.timestamp) return (0, 0);
    }

    /// @dev Since when the uptime feed blocks getPrice: type(uint256).max when it does not (or none is
    ///      set), 0 when it does and the start cannot be determined. A feed that was not blocking at
    ///      the last uptime feed change was live through that change.
    function _sequencerBlockedSince() internal view returns (uint256 since) {
        since = type(uint256).max;
        if (address(sequencerUptimeFeed) != address(0)) {
            uint256 g10 = gasleft();
            try sequencerUptimeFeed.latestRoundData() returns (
                uint80 roundId, int256 answer, uint256 statusStartedAt, uint256, uint80
            ) {
                if (statusStartedAt == 0 || statusStartedAt > block.timestamp) return 0;
                if (answer != 0) {
                    // Down since the current status round started
                    since = statusStartedAt;
                } else if (block.timestamp - statusStartedAt <= SEQUENCER_GRACE_PERIOD) {
                    // Back up but inside the grace period: unreadable since the outage began, which is
                    // when the previous (down) status round started
                    if (roundId == 0) return 0;
                    uint256 g11 = gasleft();
                    try sequencerUptimeFeed.getRoundData(roundId - 1) returns (
                        uint80, int256 prevAnswer, uint256 prevStartedAt, uint256, uint80
                    ) {
                        if (prevAnswer == 0 || prevStartedAt == 0 || prevStartedAt > statusStartedAt) return 0;
                        since = prevStartedAt;
                    } catch {
                        _requireGas(g11);
                        return 0;
                    }
                }
            } catch {
                _requireGas(g10);
                return 0;
            }
        }

        if (since != type(uint256).max) {
            PolicyMark memory mark = sequencerMark;
            if (!mark.wasUnreadable && mark.at > since) since = mark.at;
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
        onlyOwner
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
     * @param _baseUnit The base unit of the token.
     */
    function setBaseUnit(string memory _tokenSymbol, uint256 _baseUnit) external onlyOwner {
        baseUnits[_tokenSymbol] = _baseUnit;
        emit BaseUnitSet(_tokenSymbol, _baseUnit);
    }

    /**
     * @notice Sets the address for the L2 sequencer uptime feed.
     * @dev Find addresses in the Chainlink documentation. Set to address(0) to disable.
     * @param _uptimeFeedAddress The address of the uptime feed contract.
     */
    function setSequencerUptimeFeed(address _uptimeFeedAddress) external onlyOwner {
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
        uint256 sinceBefore = blockedBefore ? _sequencerBlockedSince() : 0;
        if (sinceBefore == type(uint256).max) sinceBefore = 0;
        sequencerUptimeFeed = AggregatorV3Interface(_uptimeFeedAddress);
        if (blockedBefore) {
            (bool blockedAfter, ) = _sequencerState();
            if (!blockedAfter) {
                restoredAt = block.timestamp;
                sequencerOutage = RestoredOutage(uint64(sinceBefore), uint64(block.timestamp));
            }
        }
        sequencerMark = PolicyMark(uint64(block.timestamp), uint64(sinceBefore), blockedBefore);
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
        onlyOwner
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
        return price / divisor;
    }
}
