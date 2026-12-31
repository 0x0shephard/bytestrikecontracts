// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title IVAMM (Virtual AMM) Interface — Option A: single global liquidity
/// @notice Exposes swap, pricing, funding, and admin hooks for the Clearinghouse and governance.
interface IVAMM {
    // ========= Swaps (Clearinghouse-only) =========
    /// @notice Buy base asset by specifying the amount of base to receive.
    /// @param baseAmount Target base quantity to acquire (1e18-scaled base units).
    /// @param maxQuoteIn Slippage protection: maximum quote tokens willing to pay. 0 = no limit.
    /// @return baseDelta Signed base change for the trader (positive when receiving base).
    /// @return quoteDelta Signed quote change for the trader (negative when paying quote).
    /// @return avgPriceX18 Volume-weighted execution price (1e18).
    function buyBase(
        uint128 baseAmount,
        uint256 maxQuoteIn
    ) external returns (int256 baseDelta, int256 quoteDelta, uint256 avgPriceX18);

    /// @notice Sell base asset to receive quote. Used for shorting or closing longs.
    /// @param baseAmount Target base quantity to sell (1e18-scaled base units).
    /// @param minQuoteOut Slippage protection: minimum quote tokens expected to receive. 0 = no limit.
    /// @return baseDelta Signed base change for the trader (negative when providing base).
    /// @return quoteDelta Signed quote change for the trader (positive when receiving quote).
    /// @return avgPriceX18 Volume-weighted execution price (1e18).
    function sellBase(
        uint128 baseAmount,
        uint256 minQuoteOut
    ) external returns (int256 baseDelta, int256 quoteDelta, uint256 avgPriceX18);

    /// @notice ClearingHouse-only swap through the reserve floors: buys (`buy`) or sells `baseAmount` of
    ///         base without the floor clamp, for a liquidation or a position reduction whose size
    ///         ClearingHouse has bounded by the index band, or for a trade that adds exposure and moves
    ///         the mark strictly toward the index near or at a reserve floor (`ClearingHouseViews._bandSwap`).
    ///         `amountLimit` is maxQuoteIn when buying, minQuoteOut when selling.
    function liquidationSwap(
        bool buy,
        uint128 baseAmount,
        uint256 amountLimit
    ) external returns (int256 baseDelta, int256 quoteDelta, uint256 avgPriceX18);

    // ========= Views =========
    /// @notice Current mark price derived from virtual reserves (`reserveQuote * 1e18 / reserveBase`).
    function getMarkPrice() external view returns (uint256);

    /// @notice Current sqrt price (Q96) and tick for diagnostics.
    function getSqrtPriceX96() external view returns (uint160);
    function getTick() external view returns (int24);

    /// @notice Virtual liquidity scalar used solely for LP fee-growth accounting (does not affect swap pricing).
    function getLiquidity() external view returns (uint128);

    /// @notice Global fee growth index per unit liquidity in Q128 (for LP accounting).
    function feeGrowthGlobalX128() external view returns (uint256);

    // Stored indices (locked at last accrual)
    function cumulativeLongPayPerUnitX18() external view returns (uint256);
    function cumulativeLongReceivePerUnitX18() external view returns (uint256);
    function cumulativeShortPayPerUnitX18() external view returns (uint256);
    function cumulativeShortReceivePerUnitX18() external view returns (uint256);
    /// @notice Per paying unit, the part of the pay index not credited to receivers (booked by
    ///         ClearingHouse toward `fundingSurplus` once paid from unprotected pot capacity, available
    ///         to cover shortfalls or be swept to the insurance fund).
    function cumulativeLongSurplusPerUnitX18() external view returns (uint256);
    function cumulativeShortSurplusPerUnitX18() external view returns (uint256);

    // Real-time indices (include pending accrual)
    function currentCumulativeLongPayPerUnitX18() external view returns (uint256);
    function currentCumulativeLongReceivePerUnitX18() external view returns (uint256);
    function currentCumulativeShortPayPerUnitX18() external view returns (uint256);
    function currentCumulativeShortReceivePerUnitX18() external view returns (uint256);
    function currentCumulativeLongSurplusPerUnitX18() external view returns (uint256);
    function currentCumulativeShortSurplusPerUnitX18() external view returns (uint256);

    /// @notice Push open interest from ClearingHouse to vAMM for balanced funding scaling.
    function updateOpenInterest(uint256 longOI, uint256 shortOI) external;

    /// @notice Total long open interest tracked for funding scaling.
    function totalLongOI() external view returns (uint256);

    /// @notice Total short open interest tracked for funding scaling.
    function totalShortOI() external view returns (uint256);

    /// @notice Returns the latest non-zero index price from the newest up to `MAX_INDEX_UPDATES_PER_ACCRUAL`
    ///         (8) entries of `IOracleHistory`, falling back to the stored cached index price
    ///         (`_cachedIndexPriceX18`, refreshed on `initialize`, `setOracle`, `_pokeFundingInternal`,
    ///         and `pauseSwaps(false)`) when history is unavailable or contains no non-zero entry.
    ///         Used as fallback during index outages (e.g. `lockMarginTopUp`).
    function cachedIndexPrice() external view returns (uint256);

    /// @notice Get current virtual reserves
    function getReserves() external view returns (uint256 base, uint256 quote);
    function blockStartState() external view returns (uint256 base, bool sold, bool bought);
    /// @notice Base reserve floor; the floored buyBase never takes the base reserve below it (0 = none).
    function minReserveBase() external view returns (uint256);
    /// @notice Quote reserve floor; the floored sellBase never takes the quote reserve below it (0 = none).
    function minReserveQuote() external view returns (uint256);

    // ========= Admin / Keepers =========
    /// @notice Set the stored virtual liquidity metadata value (does not change vAMM reserve depth).
    function setLiquidity(uint128 newLiquidity) external;

    /// @notice Update protocol parameters for fees and funding.
    /// @param feeBps Swap fee in basis points; must be 0 (trade fees are configured in MarketRegistry).
    /// @param frMaxBpsPerHour Funding clamp per hour in bps.
    /// @param kFundingX18 Funding scaling factor (1e18 = 1.0).
    function setParams(
        uint16 feeBps,
        uint256 frMaxBpsPerHour,
        uint256 kFundingX18
    ) external;

    /// @notice ClearingHouse-only trigger to advance funding indices based on mark vs index.
    /// @return longPay     Updated cumulative long-pay index (1e18 per unit).
    /// @return longReceive Updated cumulative long-receive index (1e18 per unit).
    /// @return shortPay    Updated cumulative short-pay index (1e18 per unit).
    /// @return shortReceive Updated cumulative short-receive index (1e18 per unit).
    function pokeFunding() external returns (uint256 longPay, uint256 longReceive, uint256 shortPay, uint256 shortReceive);

    /// @notice ClearingHouse-only: accrue funding up to `liveUntil` (0 = not at all), then advance the
    ///         funding clock to now without accruing (used while funding cannot be settled). No-op for
    ///         an already paused market (`swapsPaused`), where unpausing advances the funding clock.
    function skipFunding(uint64 liveUntil) external;

    /// @notice Quote token of the vAMM's market, bound by ClearingHouse at its first settlement.
    function quoteToken() external view returns (address);

    /// @notice Binds the market's quote token (ClearingHouse-only, once).
    function bindQuoteToken(address quoteToken_) external;

    /// @notice Seconds over which funding has accrued (the holding fee uses liveIndexSeconds).
    function liveFundingSeconds() external view returns (uint256);

    /// @notice liveFundingSeconds including the time the next accrual would add now.
    function currentLiveFundingSeconds() external view returns (uint256);

    /// @notice The index price integrated over the live funding seconds (index 1e18 times seconds):
    ///         the holding fee's clock, so the fee follows the index over time.
    function liveIndexSeconds() external view returns (uint256);

    /// @notice liveIndexSeconds including what the next accrual would add now.
    function currentLiveIndexSeconds() external view returns (uint256);

    /// @notice Optional trading pause (e.g., after lastTradeTimestamp for dated futures). Blocks all swaps, including closes and liquidations.
    function pauseSwaps(bool paused) external;

    /// @notice Registry-only: moves the funding index oracle (MarketRegistry.setOracle / addMarket).
    function setOracle(address newOracle) external;

    /// @notice Registry-only: the index oracle is about to publish a new price; accrues funding up to now
    ///         at the current one (MarketRegistry.onIndexPublish), or defers accrual (emitting
    ///         `FundingPublishDeferred`) if the quote-oracle read budget is exhausted.
    function onIndexPublish() external;

    /// @notice Index oracle read for funding.
    function oracle() external view returns (address);

    /// @notice ClearingHouse this vAMM takes trades from; fixed at initialization.
    function clearinghouse() external view returns (address);

    /// @notice Market registry allowed to pause swaps and set the oracle.
    function registry() external view returns (address);
}
