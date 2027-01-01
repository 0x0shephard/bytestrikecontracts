//SPDX-License-Identifier:MIT
pragma solidity 0.8.28;

import {IVAMM} from "./Interfaces/IVAMM.sol";
import {Calculations} from "./Libraries/Calculations.sol";
import {
	IOracle,
	IOracleAvailability,
	IOracleLiveTime,
	IOracleLiveTimeBatch,
	IOracleHistory
} from "./Interfaces/IOracle.sol";
import {ICollateralVault} from "./Interfaces/ICollateralVault.sol";
import {IClearingHouse} from "./Interfaces/IClearingHouse.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {HandoverOwnableUpgradeable} from "./Libraries/HandoverOwnableUpgradeable.sol";


/// @dev ClearingHouse's vault getter, read by the funding accruals to value the quote token.
interface IVaultHolder {
	function vault() external view returns (address);
}

/// @title vAMM (Uniswap v2-style, constant product, no ticks)
/// @notice Virtual reserves X/Y, fee-on-input swaps, funding, and simple admin. CH-only entry.
/// @dev Every owner configuration function and upgrade reverts while an ownership transfer is pending
///      or cooling down (HandoverOwnableUpgradeable); the outgoing owner can still cancel a pending
///      transfer, which starts the post-cancel cooldown, so it cannot change the market before the new
///      owner accepts.
contract vAMM is Initializable, UUPSUpgradeable, HandoverOwnableUpgradeable, IVAMM {
	using Calculations for uint256;

	// ========= Roles =========
	/// @dev Set once in initialize: the ClearingHouse proxy is upgraded in place, so the market's
	///      positions never move to another clearinghouse.
	address public clearinghouse;
	address public registry;
	address public oracle;

	modifier onlyCH() {
		require(msg.sender == clearinghouse, "Not CH");
		_;
	}

	// ========= Virtual reserves (1e18-scaled units) =========
	uint256 private reserveBase;   // X
	uint256 private reserveQuote;  // Y

	// ========= Params / indices =========
	uint16 public feeBps;                // swap fee on input, in bps; fixed at 0 (slot kept for layout)
	uint256 public frMaxBpsPerHour;      // funding clamp per hour (bps)
	uint256 public kFundingX18;          // funding scaling factor (1e18 = 1.0)
	// ========= Reserve Protection =========
	uint256 public minReserveBase;       // Minimum base reserve to prevent depletion (1e18)
	uint256 public minReserveQuote;      // Minimum quote reserve to prevent depletion (1e18)

	uint128 private _liquidity;          // accounting denominator for fee growth (not price impacting)
	uint256 private _feeGrowthGlobalX128;
	uint256 private _cumulativeLongPayPerUnitX18;
	uint256 private _cumulativeLongReceivePerUnitX18;
	uint256 private _cumulativeShortPayPerUnitX18;
	uint256 private _cumulativeShortReceivePerUnitX18;
	uint256 public totalLongOI;
	uint256 public totalShortOI;
	uint64  public lastFundingTimestamp;

	bool public swapsPaused;

	uint256 private _cachedIndexPriceX18; // Last cached oracle index price (fallback during index outages)

	// ========= Constants =========
	uint256 public constant BPS_DENOMINATOR = 10_000;

	// ========= Price Change Protection =========
	/// @notice Maximum allowed price change per resetReserves call (10% = 1000 bps; minimum step is
	///         1 wei, which can exceed 10% when the current mark is below 10 wei)
	uint256 public constant MAX_PRICE_CHANGE_BPS = 1000;
	/// @notice Minimum delay between resetReserves calls to prevent chaining
	uint256 public constant RESET_COOLDOWN = 1 hours;
	/// @notice Timestamp of the last resetReserves call
	uint64 public lastResetTimestamp;
	/// @notice Legacy depth-over-OI constant kept for ABI compatibility; depth-changing resetReserves
	///         calls require zero open interest (totalLongOI == 0 && totalShortOI == 0).
	uint256 public constant MIN_RESET_DEPTH_OVER_OI = 10;
	/// @notice Largest reserve floor, in bps of the live reserve: a floor may take at most half of it,
	///         so trades keep real headroom above it.
	uint256 public constant MAX_FLOOR_BPS = 5_000;
	/// @notice Largest funding clamp per hour (1% = 100 bps).
	uint256 public constant MAX_FR_BPS_PER_HOUR = 100;

	// ========= Funding surplus (appended storage) =========
	/// @dev Per paying unit, the part of the long (short) pay index that no receiver is credited:
	///      when both sides have non-zero OI and the paying side is larger, receivers earn at most the
	///      paying rate per unit and the excess is tracked as surplus (rounded down per run).
	///      ClearingHouse books each payer's paid share into `fundingSurplus` only in whole units from
	///      unprotected pot capacity above `protectedPotUnits` and aggregate `roundCreditTotalX18`
	///      (carrying sub-unit/capped remainders in `fundingSurplusCarryX18`; see
	///      `ClearingHouseLogicBase._bookPot`); unswept `fundingSurplus` can also be consumed by the
	///      shortfall waterfall before being swept to the insurance fund, and unpaid carried surplus
	///      (`fundingDebtSurplus`) is dropped first on liquidation shortfalls.
	uint256 private _cumulativeLongSurplusPerUnitX18;
	uint256 private _cumulativeShortSurplusPerUnitX18;

	// ========= Quote token (appended storage) =========
	/// @notice Quote token of this vAMM's market, bound by ClearingHouse at the market's first settlement.
	///         The funding flushes (pause, oracle change, parameter change, reserve reset) use it to skip
	///         time in which the quote token cannot be valued, as ClearingHouse settlement does.
	address public quoteToken;

	// ========= Live funding time (appended storage) =========
	/// @notice Seconds over which funding has accrued (each accrual capped at MAX_FUNDING_ELAPSED, as
	///         funding is). Paused time, skipped outage time and time no accrual covers never count;
	///         ClearingHouse's holding fee uses liveIndexSeconds (the index-weighted integral below).
	uint256 public liveFundingSeconds;

	// ========= Index-weighted live funding time (appended storage) =========
	/// @notice The index price integrated over liveFundingSeconds (1e18 quote per base unit, times
	///         seconds): each stretch an accrual adds is weighted by the index current in it, as its
	///         funding is (_fundingSegments). ClearingHouse's holding fee is the rate times the growth of
	///         this sum, so a position's fee is the price path's integral, whenever it is settled.
	uint256 public liveIndexSeconds;

	// ========= Funding run (appended storage) =========
	/// @dev The funding run the last accrual ended in: how many live seconds of it are booked, and its
	///      key (_runKeyOf: the index, mark, open interest and funding parameters that fix its rate per
	///      second). A stretch continuing the run books the run's funding over its whole length less
	///      what was booked before, so funding does not depend on how accruals split the time.
	uint64 private _fundingRunSeconds;
	uint192 private _fundingRunKey;

	// ========= Block-start base reserve (appended storage) =========
	/// @dev The lowest base reserve a swap of a block started from (low 190 bits), whether a swap in
	///      that block sold base (bit 190) or bought base (bit 191), and the block's number plus one in
	///      the top 64 bits (_blockNumber). ClearingHouse measures a liquidation against it, so a
	///      same-block swap before the liquidation can neither dilute the measured volume nor go unseen
	///      (blockStartState).
	uint256 private _blockStartBase;

	// ========= Events =========
	event Initialized(
		address indexed owner,
		address indexed clearinghouse,
		uint256 priceX18,
		uint256 baseReserve,
		uint256 quoteReserve
	);
	event Swap(address indexed sender, int256 baseDelta, int256 quoteDelta, uint256 avgPriceX18);
	event LiquiditySet(uint128 newLiquidity);
	event ParamsSet(uint16 feeBps, uint256 frMaxBpsPerHour, uint256 kFundingX18);
	event SwapsPaused(bool paused);
	event FundingPoked(uint256 longPay, uint256 longReceive, uint256 shortPay, uint256 shortReceive, uint64 timestamp, int256 fundingRateX18);
	event RegistryChanged(address indexed newRegistry);
	event OracleChanged(address indexed newOracle);
	event MinReservesSet(uint256 minBase, uint256 minQuote);
	event ReservesReset(uint256 newPrice, uint256 newBaseReserve, uint256 newQuoteReserve);
	event FundingSkipped(uint64 timestamp);
	/// @notice Emitted when an `onIndexPublish` funding accrual defers because the quote oracle read
	///         budget was exhausted; `lastFundingTimestamp` stays at `accruedUntil` so the next
	///         settlement catches up up to `MAX_FUNDING_ELAPSED` (1 hour) and
	///         `MAX_INDEX_UPDATES_PER_ACCRUAL` (8 index updates).
	event FundingPublishDeferred(uint64 accruedUntil, uint64 timestamp);
	/// @notice The index oracle answers getPrice() but lists no price history (IOracleHistory), so the
	///         accrual found no stretch to price: no funding and no holding fee seconds were booked. A
	///         market in this state must be moved to an index MarketRegistry accepts (setOracle).
	event IndexHistoryMissing(address indexed oracle, uint64 timestamp);

	// ========= Constructor =========
	constructor() {
		_disableInitializers();
	}

	/// @param _clearinghouse CH that can call swaps.
	/// @param _oracle Oracle used for funding calculations.
	/// @param initialPriceX18 initial mark price (quote per base, 1e18).
	/// @param initialBaseReserve virtual base reserve (1e18 units).
	/// @param liquidity_ fee index denominator.
	/// @param feeBps_ swap fee bps; must be 0. The trading fee is the market fee ClearingHouse routes to
	///        FeeRouter, a vAMM fee would stay in the reserves and drift the mark.
	/// @param frMaxBpsPerHour_ funding clamp per hour (bps).
	/// @param kFundingX18_ funding scaling factor (1e18 = 1.0).
	function initialize(
		address _clearinghouse,
		address _oracle,
		uint256 initialPriceX18,
		uint256 initialBaseReserve,
		uint128 liquidity_,
		uint16 feeBps_,
		uint256 frMaxBpsPerHour_,
		uint256 kFundingX18_
	) external initializer {
		require(_clearinghouse != address(0), "CH=0");
		require(_oracle != address(0), "Oracle=0");
		require(initialPriceX18 > 0, "price=0");
		require(initialBaseReserve > 0, "baseRes=0");
		require(liquidity_ > 0, "L=0");
		require(feeBps_ == 0, "vAMM fee must be 0");
		require(frMaxBpsPerHour_ > 0, "frMax=0");
		require(frMaxBpsPerHour_ <= MAX_FR_BPS_PER_HOUR, "frMax too high");
		require(kFundingX18_ > 0, "kFunding=0");
		require(kFundingX18_ <= uint256(type(int256).max), "kFunding too high");

		__Ownable_init(msg.sender);
		__Ownable2Step_init();
		clearinghouse = _clearinghouse;
		oracle = _oracle;

		reserveBase = initialBaseReserve;
		reserveQuote = Calculations.mulDiv(initialBaseReserve, initialPriceX18, 1e18);
		require(reserveQuote > 0, "quote=0");
		_checkReserveBounds(initialBaseReserve, reserveQuote);
		require(getMarkPrice() > 0, "mark price=0");

		_liquidity = liquidity_;
		feeBps = feeBps_;
		frMaxBpsPerHour = frMaxBpsPerHour_;
		kFundingX18 = kFundingX18_;
		lastFundingTimestamp = uint64(block.timestamp);

		// Seed cached index price fallback for outage margin top-up valuation
		try IOracle(_oracle).getPrice() returns (uint256 price) {
			_cachedIndexPriceX18 = price > 0 ? price : initialPriceX18;
		} catch {
			_cachedIndexPriceX18 = initialPriceX18;
		}

		emit Initialized(msg.sender, clearinghouse, initialPriceX18, reserveBase, reserveQuote);
		emit ParamsSet(feeBps, frMaxBpsPerHour, kFundingX18);
		emit LiquiditySet(_liquidity);
	}

	// ========= Swaps (CH-only) =========

	/// @notice Buy base asset by paying quote. Trader receives baseAmount of base.
	/// @param baseAmount Amount of base asset to buy (receive).
	/// @param maxQuoteIn Slippage protection: maximum quote tokens willing to pay for baseAmount. 0 = no
	///        limit. If the reserve floor clamps the fill, the limit is scaled to the filled amount so the
	///        limit price per unit is kept.
	/// @return baseDelta Positive base received by trader.
	/// @return quoteDelta Negative quote paid by trader.
	/// @return avgPriceX18 Effective execution price.
	function buyBase(
		uint128 baseAmount,
		uint256 maxQuoteIn
	) external onlyCH returns (int256 baseDelta, int256 quoteDelta, uint256 avgPriceX18) {
		return _buyBase(baseAmount, maxQuoteIn, true);
	}

	/// @notice Sell base asset to receive quote. Used for shorting or closing longs.
	/// @param baseAmount Amount of base asset to sell.
	/// @param minQuoteOut Slippage protection: minimum quote tokens expected to receive for baseAmount. 0 =
	///        no limit. If the reserve floor clamps the fill, the limit is scaled to the base consumed so
	///        the limit price per unit is kept.
	/// @return baseDelta Negative base sold by trader.
	/// @return quoteDelta Positive quote received by trader.
	/// @return avgPriceX18 Effective execution price.
	function sellBase(
		uint128 baseAmount,
		uint256 minQuoteOut
	) external onlyCH returns (int256 baseDelta, int256 quoteDelta, uint256 avgPriceX18) {
		return _sellBase(baseAmount, minQuoteOut, true);
	}

	/// @notice Closes a position through the reserve floors: buys (`buy`) or sells `baseAmount` of base,
	///         ignoring the floors, so a reserve parked on its floor cannot block a liquidation or a close.
	/// @dev ClearingHouse-only. ClearingHouse.liquidate caps the size so the average fill stays within
	///      mmrBps - liquidationPenaltyBps of the index. A position reduction (closePosition, or the
	///      closing swap of a flip) only uses it when a fill that leaves the mark inside the market's
	///      price band around the index (never wider than that) would cross a floor, capped to that
	///      size (ClearingHouseViews._maxBandMarkBase), which bounds how far the reserves can move.
	///      Exposure-adding trades are clamped at the floors while sufficient room exists above them,
	///      and may trade through a floor only to restore the mark strictly toward the index when the
	///      reserve is at/below floor or within the minimal trade-room band just above it (up to 1 raw
	///      unit above base floor when buying, or ~the quote value of 2 raw base units above quote
	///      floor when selling, or up to `minPositionSize` base units' worth of room when larger;
	///      ClearingHouseViews._bandSwap).
	/// @param amountLimit maxQuoteIn when buying, minQuoteOut when selling; 0 = no limit.
	function liquidationSwap(
		bool buy,
		uint128 baseAmount,
		uint256 amountLimit
	) external onlyCH returns (int256 baseDelta, int256 quoteDelta, uint256 avgPriceX18) {
		return buy ? _buyBase(baseAmount, amountLimit, false) : _sellBase(baseAmount, amountLimit, false);
	}

	/// @dev buyBase, with the base reserve floor applied only when `useFloor`.
	function _buyBase(
		uint128 baseAmount,
		uint256 maxQuoteIn,
		bool useFloor
	) internal returns (int256 baseDelta, int256 quoteDelta, uint256 avgPriceX18) {
		require(!swapsPaused, "Swaps paused");
		require(baseAmount > 0, "amount=0");
		uint256 X = reserveBase;
		uint256 Y = reserveQuote;
		// The swap fee is fixed at 0 (initialize and setParams refuse any other), so the stored feeBps
		// is not read: a proxy initialized with a fee before that rule prices as every other vAMM, as
		// ClearingHouseLogicBase._maxBandFillBase and ClearingHouseViews._maxBandMarkBase assume.
		uint256 fee_ = 0;
		uint256 requestedBase = uint256(baseAmount);

		// Clamp voluntary swaps (`useFloor == true`) to available capacity at the reserve
		// boundary so near-boundary trades are partially filled instead of reverting
		// (`liquidationSwap` passes `useFloor = false` and bypasses the floor).
		if (useFloor && minReserveBase > 0) {
			uint256 available = X > minReserveBase ? X - minReserveBase : 0;
			require(available > 0, "Reserve base depleted");
			if (uint256(baseAmount) > available) {
				baseAmount = uint128(available);
			}
		}
		// After the clamp, so that with a floor every oversized order is partly filled
		require(uint256(baseAmount) < X, "insufficient X");

		// Uniswap v2 inverse formula (solve for gross quote in given base out):
		// inWithFeeScaled = dx * Y * 10000 / (X - dx)
		// grossIn = ceil(inWithFeeScaled / (10000 - feeBps))
		uint256 inWithFeeScaled = Calculations.mulDivRoundingUp(uint256(baseAmount), Y * BPS_DENOMINATOR, X - uint256(baseAmount));
		uint256 grossQuoteIn = Calculations.mulDivRoundingUp(inWithFeeScaled, 1, BPS_DENOMINATOR - fee_);

		avgPriceX18 = Calculations.mulDivRoundingUp(grossQuoteIn, 1e18, uint256(baseAmount));
		// maxQuoteIn is a total for requestedBase: scale it to a clamped fill (rounded down)
		require(
			maxQuoteIn == 0 || grossQuoteIn <= Calculations.mulDiv(maxQuoteIn, uint256(baseAmount), requestedBase),
			"slippage"
		);

		// Accrue funding at current (pre-trade) mark price before reserves change
		_accrueFunding();

		// Update reserves (v2 style: reserves add gross input, subtract output)
		_noteBlockStart(X, 1 << 191);
		_checkReserveBounds(X, Y + grossQuoteIn);
		reserveQuote = Y + grossQuoteIn;
		reserveBase = X - uint256(baseAmount);

		// Fee accounting
		uint256 fee = grossQuoteIn - Calculations.mulDiv(grossQuoteIn, BPS_DENOMINATOR - fee_, BPS_DENOMINATOR);
		if (_liquidity > 0 && fee > 0) {
			_feeGrowthGlobalX128 += (fee << 128) / _liquidity;
		}

		baseDelta = int256(uint256(baseAmount));   // +base to trader
		quoteDelta = -int256(grossQuoteIn);        // -quote from trader
		emit Swap(msg.sender, baseDelta, quoteDelta, avgPriceX18);
	}

	/// @dev sellBase, with the quote reserve floor applied only when `useFloor`.
	function _sellBase(
		uint128 baseAmount,
		uint256 minQuoteOut,
		bool useFloor
	) internal returns (int256 baseDelta, int256 quoteDelta, uint256 avgPriceX18) {
		require(!swapsPaused, "Swaps paused");
		require(baseAmount > 0, "amount=0");
		uint256 X = reserveBase;
		uint256 Y = reserveQuote;
		// The swap fee is fixed at 0 (initialize and setParams refuse any other), so the stored feeBps
		// is not read: a proxy initialized with a fee before that rule prices as every other vAMM, as
		// ClearingHouseLogicBase._maxBandFillBase and ClearingHouseViews._maxBandMarkBase assume.
		uint256 fee_ = 0;

		// Uniswap v2 formula (solve for quote out given base in):
		// out = dy = Y * dx * (10000 - fee) / (X * 10000 + dx * (10000 - fee))
		uint256 grossBaseIn = uint256(baseAmount);
		uint256 numerator = Y * grossBaseIn * (BPS_DENOMINATOR - fee_);
		uint256 denominator = X * BPS_DENOMINATOR + grossBaseIn * (BPS_DENOMINATOR - fee_);
		uint256 quoteOut = numerator / denominator;

		// Clamp to available reserve capacity so that near-boundary trades
		// are partially filled instead of reverting.
		if (useFloor && minReserveQuote > 0) {
			uint256 newReserveQuote = Y - quoteOut;
			if (newReserveQuote < minReserveQuote) {
				uint256 maxQuoteOut = Y > minReserveQuote ? Y - minReserveQuote : 0;
				require(maxQuoteOut > 0, "Reserve quote depleted");
				// Largest base input whose forward output stays within the capacity:
				// floor(Y*dx*f / (X*10000 + dx*f)) <= maxQuoteOut
				//   <=> dx * f * (minReserveQuote - 1) < (maxQuoteOut + 1) * X * 10000
				// (always true when minReserveQuote == 1, but then the full order fits and this
				// branch is not reached). It is below the offered base, whose output exceeds the capacity.
				uint256 f = BPS_DENOMINATOR - fee_;
				if (minReserveQuote > 1) {
					uint256 maxBaseIn = Calculations.mulDivRoundingUp(
						maxQuoteOut + 1, X * BPS_DENOMINATOR, f * (minReserveQuote - 1)
					) - 1;
					if (maxBaseIn < grossBaseIn) grossBaseIn = maxBaseIn;
				}
				require(grossBaseIn > 0, "Reserve quote depleted");
				// The fill is paid what the curve gives for the base actually consumed
				quoteOut = (Y * grossBaseIn * f) / (X * BPS_DENOMINATOR + grossBaseIn * f);
			}
		}

		avgPriceX18 = Calculations.mulDiv(quoteOut, 1e18, grossBaseIn);
		// minQuoteOut is a total for baseAmount: scale it to a clamped fill (rounded up)
		require(
			minQuoteOut == 0
				|| quoteOut >= Calculations.mulDivRoundingUp(minQuoteOut, grossBaseIn, uint256(baseAmount)),
			"slippage"
		);

		// Accrue funding at current (pre-trade) mark price before reserves change
		_accrueFunding();

		// Update reserves
		_noteBlockStart(X, 1 << 190);
		_checkReserveBounds(X + grossBaseIn, Y);
		reserveBase = X + grossBaseIn;
		reserveQuote = Y - quoteOut;

		require(getMarkPrice() > 0, "Mark price zero");

		// Fee accounting
		uint256 feeInBase = Calculations.mulDivRoundingUp(grossBaseIn, fee_, BPS_DENOMINATOR);
		if (_liquidity > 0 && feeInBase > 0) {
			uint256 feeInQuote = Calculations.mulDivRoundingUp(feeInBase, avgPriceX18, 1e18);
			_feeGrowthGlobalX128 += (feeInQuote << 128) / _liquidity;
		}

		baseDelta = -int256(grossBaseIn);  // -base from trader
		quoteDelta = int256(quoteOut);     // +quote to trader
		emit Swap(msg.sender, baseDelta, quoteDelta, avgPriceX18);
	}

	// ========= Views =========

	/// @notice Returns the instantaneous mark price derived from the current virtual reserves.
	/// @dev Mark price is computed as quote reserve divided by base reserve in 1e18 precision.
	function getMarkPrice() public view returns (uint256) {
		require(reserveBase > 0, "X=0");
		return Calculations.mulDiv(reserveQuote, 1e18, reserveBase); // Y/X in 1e18
	}

	/// @notice Exposes the current sqrt price in Uniswap V3 Q96 format for integrations and diagnostics.
	/// @dev Converts the 1e18 mark price into a Q96 value by scaling before taking the square root.
	function getSqrtPriceX96() external view returns (uint160) {
		// sqrtPriceX96 = sqrt(priceX18 * 2^192 / 1e18)
		uint256 r = Calculations.sqrtRatio(getMarkPrice(), uint256(1) << 192, 1e18, false);
		require(r <= type(uint160).max, "sqrt overflow");
		return uint160(r);
	}

	/// @notice Returns the current tick for compatibility with AMM style interfaces.
	/// @dev vAMM emulates constant product pricing with no discrete ticks, so this always returns zero.
	function getTick() external pure returns (int24) {
		// No ticks in v2 style; return 0 for diagnostics.
		return 0;
	}

	/// @notice Returns the virtual liquidity scalar used for fee growth accounting.
	/// @dev This value does not affect pricing and is only used to index protocol fee accumulation per unit liquidity.
	function getLiquidity() external view returns (uint128) {
		// Accounting denominator only; does not affect price
		return _liquidity;
	}

	/// @notice Returns the global fee growth accumulator scaled by 2^128.
	/// @dev Consumers can use this alongside their liquidity share to compute realized protocol fees.
	function feeGrowthGlobalX128() external view returns (uint256) {
		return _feeGrowthGlobalX128;
	}

	function cumulativeLongPayPerUnitX18() external view returns (uint256) {
		return _cumulativeLongPayPerUnitX18;
	}

	function cumulativeLongReceivePerUnitX18() external view returns (uint256) {
		return _cumulativeLongReceivePerUnitX18;
	}

	function cumulativeShortPayPerUnitX18() external view returns (uint256) {
		return _cumulativeShortPayPerUnitX18;
	}

	function cumulativeShortReceivePerUnitX18() external view returns (uint256) {
		return _cumulativeShortReceivePerUnitX18;
	}

	/// @notice Per long unit, the part of the long pay index not credited to receivers (1e18; see _cumulativeLongSurplusPerUnitX18).
	function cumulativeLongSurplusPerUnitX18() external view returns (uint256) {
		return _cumulativeLongSurplusPerUnitX18;
	}

	/// @notice Per short unit, the part of the short pay index not credited to receivers (1e18; see _cumulativeShortSurplusPerUnitX18).
	function cumulativeShortSurplusPerUnitX18() external view returns (uint256) {
		return _cumulativeShortSurplusPerUnitX18;
	}

	/// @dev The funding and live seconds the next accrual would add now (view mirror of _accrueTo).
	function _pendingFunding() internal view returns (FundingDeltas memory d, uint256 live) {
		if (swapsPaused || block.timestamp <= lastFundingTimestamp) return (d, live);
		(IndexSegment[] memory segs,) = _fundingSegments(block.timestamp, _indexPrice() > 0, false);
		(d, live,,) = _fundingDeltas(segs);
	}

	/// @dev Signed funding per unit for `timeElapsed` seconds (positive: longs pay). The magnitude
	///      |mark - index| * kFundingX18 * timeElapsed / (1 days * 1e18) is formed unsigned in full
	///      precision and saturates at the hourly clamp before it is converted to int256; the premium's
	///      sign is applied last. So no kFundingX18 can overflow the product or flip the direction.
	function _fundingRateX18(uint256 markX18, uint256 indexPriceX18, uint256 timeElapsed) internal view returns (int256) {
		if (markX18 == indexPriceX18) return 0;
		bool longsPay = markX18 > indexPriceX18;
		uint256 premiumAbs = longsPay ? markX18 - indexPriceX18 : indexPriceX18 - markX18;

		// Hourly clamp, linear in the time like the premium, so a stretch is clamped as the sum of its seconds
		uint256 maxRateAbs = Calculations.mulDiv(indexPriceX18, frMaxBpsPerHour * timeElapsed, 1 hours * BPS_DENOMINATOR);
		if (maxRateAbs > uint256(type(int256).max)) maxRateAbs = uint256(type(int256).max);

		uint256 k = kFundingX18;
		uint256 rateAbs;
		if (k <= type(uint256).max / timeElapsed) {
			rateAbs = _mulDivCapped(premiumAbs, k * timeElapsed, 1 days * 1e18, maxRateAbs);
		} else if (premiumAbs <= type(uint256).max / timeElapsed) {
			rateAbs = _mulDivCapped(premiumAbs * timeElapsed, k, 1 days * 1e18, maxRateAbs);
		} else {
			// Both `k` and `premiumAbs` exceed `2^256 / timeElapsed` (where `timeElapsed` can
			// exceed 4,096 seconds): their product divided by `1 days * 1e18` is far beyond any clamp
			rateAbs = maxRateAbs;
		}
		return longsPay ? int256(rateAbs) : -int256(rateAbs);
	}

	/// @dev min(floor(a * b / d), cap) without overflowing, whatever the size of a * b.
	function _mulDivCapped(uint256 a, uint256 b, uint256 d, uint256 cap) internal pure returns (uint256) {
		uint256 prod0;
		uint256 prod1;
		assembly {
			let mm := mulmod(a, b, not(0))
			prod0 := mul(a, b)
			prod1 := sub(sub(mm, prod0), lt(mm, prod0))
		}
		// High word >= d: the quotient does not fit 256 bits, so it is above the cap
		if (prod1 >= d) return cap;
		uint256 r = Calculations.mulDiv(a, b, d);
		return r > cap ? cap : r;
	}

	/// @notice liveFundingSeconds including the time the next accrual would add now.
	function currentLiveFundingSeconds() external view returns (uint256) {
		(, uint256 live) = _pendingFunding();
		return liveFundingSeconds + live;
	}

	/// @notice liveIndexSeconds including what the next accrual would add now.
	function currentLiveIndexSeconds() external view returns (uint256) {
		(FundingDeltas memory d,) = _pendingFunding();
		return liveIndexSeconds + d.indexSeconds;
	}

	function currentCumulativeLongPayPerUnitX18() external view returns (uint256) {
		(FundingDeltas memory d,) = _pendingFunding();
		return _cumulativeLongPayPerUnitX18 + d.longPay;
	}

	function currentCumulativeLongReceivePerUnitX18() external view returns (uint256) {
		(FundingDeltas memory d,) = _pendingFunding();
		return _cumulativeLongReceivePerUnitX18 + d.longReceive;
	}

	function currentCumulativeShortPayPerUnitX18() external view returns (uint256) {
		(FundingDeltas memory d,) = _pendingFunding();
		return _cumulativeShortPayPerUnitX18 + d.shortPay;
	}

	function currentCumulativeShortReceivePerUnitX18() external view returns (uint256) {
		(FundingDeltas memory d,) = _pendingFunding();
		return _cumulativeShortReceivePerUnitX18 + d.shortReceive;
	}

	/// @notice cumulativeLongSurplusPerUnitX18 as the next accrual would leave it (view mirror of
	///         _accrueTo, as the other current* views).
	function currentCumulativeLongSurplusPerUnitX18() external view returns (uint256) {
		(FundingDeltas memory d,) = _pendingFunding();
		return _cumulativeLongSurplusPerUnitX18 + d.longSurplus;
	}

	/// @notice cumulativeShortSurplusPerUnitX18 as the next accrual would leave it.
	function currentCumulativeShortSurplusPerUnitX18() external view returns (uint256) {
		(FundingDeltas memory d,) = _pendingFunding();
		return _cumulativeShortSurplusPerUnitX18 + d.shortSurplus;
	}

	/// @notice Returns the latest non-zero oracle index price from history, falling back to the cached price.
	function cachedIndexPrice() external view returns (uint256) {
		uint256 count = _indexUpdateCount();
		uint256 steps = count < MAX_INDEX_UPDATES_PER_ACCRUAL ? count : MAX_INDEX_UPDATES_PER_ACCRUAL;
		for (uint256 k = 0; k < steps; k++) {
			(, uint256 p,) = _indexUpdateAt(count - 1 - k);
			if (p != 0) return p;
		}
		return _cachedIndexPriceX18;
	}

	// ========= Admin / Keepers =========

	/// @notice Updates the virtual liquidity scalar used for fee growth accounting.
	/// @dev Restricted to the owner; reverts if set to zero.
	function setLiquidity(uint128 newLiquidity) external onlyActiveOwner {
		require(newLiquidity > 0, "L=0");
		require(_feeGrowthGlobalX128 == 0, "Fees already accruing");
		_liquidity = newLiquidity; // does not change price; used for fee index scaling
		emit LiquiditySet(newLiquidity);
	}

	/// @notice Updates core trading and funding parameters for the vAMM.
	/// @param feeBps_ Swap fee in basis points; must be 0 (kept in the signature and storage layout).
	///        Setting it to 0 also clears a fee left on a vAMM initialized before this rule.
	/// @param frMaxBpsPerHour_ Maximum allowed funding rate drift per hour in basis points.
	/// @param kFundingX18_ Funding sensitivity scaling factor; positive and within int256.
	function setParams(
		uint16 feeBps_,
		uint256 frMaxBpsPerHour_,
		uint256 kFundingX18_
	) external onlyActiveOwner {
		// Settle accumulated funding under current parameters before applying new ones
		_flushFunding();
		require(feeBps_ == 0, "vAMM fee must be 0");
		require(frMaxBpsPerHour_ > 0, "frMax=0");
		require(frMaxBpsPerHour_ <= MAX_FR_BPS_PER_HOUR, "frMax too high");
		require(kFundingX18_ > 0, "kFunding=0");
		require(kFundingX18_ <= uint256(type(int256).max), "kFunding too high");
		feeBps = feeBps_;
		frMaxBpsPerHour = frMaxBpsPerHour_;
		kFundingX18 = kFundingX18_;
		emit ParamsSet(feeBps_, frMaxBpsPerHour_, kFundingX18_);
	}

	uint256 public constant MAX_FUNDING_ELAPSED = 1 hours; // 1 hour cap per update
	uint256 internal constant SETTLE_MAX_PRICE_READS = 256;
	uint256 internal constant PUBLISH_MAX_PRICE_READS = 32;
	uint256 internal constant SETTLE_MAX_UPTIME_READS = 256;
	uint256 internal constant PUBLISH_MAX_UPTIME_READS = 8;

	/// @notice Updates the cumulative funding index using the current mark price and oracle index price.
	/// @dev Funding rate is clamped by frMaxBpsPerHour and accumulated into the long/short cumulative indices.
	/// @dev Funding (and holding-fee index time) accrues only over the time in which ClearingHouse
	///      could settle it: the seconds since the last accrual in which both the index and the quote
	///      token's price were readable according to oracle history, each priced at the index current
	///      in it (_fundingSegments). The rest of the interval is skipped, wherever in it the outage
	///      lay and whether or not it is over, when oracle history reflects the outage (does not apply
	///      when the feed call reverts or stops answering while history still reports live, and
	///      readable time can still be dropped on history lookback/phase limits or past
	///      MAX_FUNDING_ELAPSED).
	/// @dev Caps the accrued time to 1 hour so a single update never covers more than one funding interval.
	/// @dev ClearingHouse-only. Keepers advance funding through ClearingHouse.settleFunding.
	/// @dev Funding for a gap past the cap is not charged, so a keeper must settle every market at least
	///      every 30 minutes (script/FundingKeeper.s.sol). The cap stays: it bounds what the first
	///      settlement after an outage that no settlement observed can charge.
	function pokeFunding() external onlyCH returns (uint256 longPay, uint256 longReceive, uint256 shortPay, uint256 shortReceive) {
		_pokeFundingInternal(false);
		return (
			_cumulativeLongPayPerUnitX18,
			_cumulativeLongReceivePerUnitX18,
			_cumulativeShortPayPerUnitX18,
			_cumulativeShortReceivePerUnitX18
		);
	}

	/// @notice Accrues funding up to `liveUntil`, then advances the funding clock to now without
	///         accruing the rest.
	/// @dev ClearingHouse-only. For an already paused market (`swapsPaused`), this is a no-op
	///      (`if (swapsPaused) return;`), and unpausing (`pauseSwaps(false)`) advances the
	///      funding clock. ClearingHouse calls it with 0 for a market that is not active, whose
	///      traders cannot act; outage time reflected in oracle history is left out by pokeFunding
	///      itself (does not apply when the feed call reverts or stops answering while history still
	///      reports live).
	/// @param liveUntil Timestamp up to which funding is accrued, or 0 for none of the interval.
	function skipFunding(uint64 liveUntil) external onlyCH {
		_skipFunding(liveUntil);
	}

	/// @notice Binds the market's quote token. ClearingHouse-only; set once.
	function bindQuoteToken(address quoteToken_) external onlyCH {
		if (quoteToken == address(0)) quoteToken = quoteToken_;
	}

	function _skipFunding(uint64 liveUntil) internal {
		if (swapsPaused) return;
		uint64 nowTs = uint64(block.timestamp);
		if (liveUntil > lastFundingTimestamp) _accrueTo(liveUntil < nowTs ? liveUntil : nowTs, _indexPrice(), false);
		if (lastFundingTimestamp != nowTs) lastFundingTimestamp = nowTs;
		emit FundingSkipped(nowTs);
	}

	/// @notice Most index updates one accrual reads, newest first. The index publisher calls
	///         onIndexPublish (through the market registry) before every publish, so an accrual
	///         normally reads only the update current since the last one; the rest serve pokes that
	///         failed. A stretch older than that many updates is not charged.
	uint256 public constant MAX_INDEX_UPDATES_PER_ACCRUAL = 8;

	/// @notice Accrues funding up to now at the current index, which the index oracle is about to
	///         replace. Registry-only (MarketRegistry.onIndexPublish, called by the publisher before it
	///         makes the new price visible), so each accrual interval normally holds a single index.
	///         If the quote oracle read budget is exhausted under the bounded publish callback, defers
	///         without advancing lastFundingTimestamp (emitting `FundingPublishDeferred`) so the next
	///         settlement catches up up to `MAX_FUNDING_ELAPSED` (1 hour) and
	///         `MAX_INDEX_UPDATES_PER_ACCRUAL` (8 index updates).
	function onIndexPublish() external {
		require(msg.sender == registry, "Not registry");
		_pokeFundingInternal(true);
	}

	/// @dev Funding flush for the paths ClearingHouse does not drive (pause, oracle change, parameter
	///      change, reserve reset). Accrues like a ClearingHouse settlement: over the time in which
	///      the quote token could be valued and the index read, skipping the rest.
	function _flushFunding() internal {
		_pokeFundingInternal(false);
	}

	/// @dev The index oracle's price, 0 when it reverts or returns fewer than 32 bytes.
	///      Uses a zero-allocation assembly staticcall (selector 0x98d5fdca = getPrice()) capped at 32
	///      bytes of copied return data so empty/malformed returns do not cause ABI-decoding failures
	///      in _indexPrice() and oversized return payloads cannot OOG; on call failure, invokes
	///      `_probeGas` (reverting `"probe out of gas"` if fewer than half the pre-call gas remains).
	function _indexPrice() internal view returns (uint256 price) {
		address target = oracle;
		uint256 g = gasleft();
		bool ok;
		assembly ("memory-safe") {
			mstore(0x00, 0x98d5fdca00000000000000000000000000000000000000000000000000000000)
			ok := staticcall(gas(), target, 0x00, 4, 0x00, 32)
			if and(ok, iszero(lt(returndatasize(), 32))) {
				price := mload(0x00)
			}
		}
		if (!ok) _probeGas(g);
	}

	/// @dev One stretch of an accrual interval with a single index: the seconds of it in which both the
	///      index and the quote token's price were readable, and that index.
	struct IndexSegment {
		uint256 liveSeconds;
		uint256 indexPriceX18;
	}

	/// @dev What one accrual adds to each funding index.
	struct FundingDeltas {
		uint256 longPay;
		uint256 longReceive;
		uint256 shortPay;
		uint256 shortReceive;
		uint256 longSurplus;
		uint256 shortSurplus;
		// The live seconds the accrual books, each times the index it is priced at
		uint256 indexSeconds;
	}

	/// @dev Where the quote token's price is read: the vault oracle and symbol (`bound` false while no
	///      quote token is bound, when every second counts), plus whether the quote token is wiped out.
	struct QuoteSource {
		bool bound;
		bool wiped;
		address oracle;
		string symbol;
	}

	/// @dev The stretches of (lastFundingTimestamp, `to`] in which funding could be settled, newest
	///      first, each priced at the index current in it. They come from the index oracle's price
	///      history (IOracleHistory): update i is current from its arrival to the next one's and
	///      readable up to its readableUntil, so the seconds after it went stale, and a price that was
	///      stale on arrival, count for nothing. Within each stretch only the seconds in which the
	///      quote token's price was readable count. Because the publisher pokes the vAMM before every
	///      publish (onIndexPublish), the interval normally holds one update; after failed pokes up to
	///      MAX_INDEX_UPDATES_PER_ACCRUAL are read, and anything older is not charged. `liveNow` tells
	///      whether getPrice() answers now: if it does not while the history calls the current price
	///      readable (an oracle failing outside its history), the current price's stretch is not
	///      charged either. Every rule here can only leave seconds out, never charge an unreadable one
	///      when oracle history reflects the outage (does not apply to an earlier outage where the feed
	///      call reverted or stopped answering while history still reported live, if the feed answers
	///      again at settlement), the vault oracle implements price history (`priceLiveSecondsBatch`),
	///      and the oldest readable Chainlink round precedes the interval (assuming a Chainlink
	///      quote-feed proxy never switches to a new aggregator with zero rounds yet; if it did, the
	///      gap before round 1 of that phase could be charged, up to MAX_FUNDING_ELAPSED / 1 hour). A
	///      legacy vault oracle lacking
	///      `priceLiveSecondsBatch`, or time before the oldest readable Chainlink round on an earliest
	///      phase, can still count past outage seconds if the price is readable now.
	function _fundingSegments(uint256 to, bool liveNow, bool fromPublish)
		internal
		view
		returns (IndexSegment[] memory segs, bool deferred)
	{
		uint256 last = lastFundingTimestamp;
		if (to <= last) return (new IndexSegment[](0), false);
		uint256 count = _indexUpdateCount();
		if (count == 0) return (new IndexSegment[](0), false);
		QuoteSource memory q = _quoteSource();
		if (q.wiped) return (new IndexSegment[](0), false);

		// Fast-path single update (common onIndexPublish case: avoids 32 words of heap zeroing)
		(uint256 at0, uint256 price0, uint256 readableUntil0) = _indexUpdateAt(count - 1);
		uint256 capN = (at0 <= last || count == 1) ? 1 : MAX_INDEX_UPDATES_PER_ACCRUAL;
		uint256[] memory starts = new uint256[](capN);
		uint256[] memory ends = new uint256[](capN);
		uint256[] memory prices = new uint256[](capN);
		uint256 m;
		uint256 end = to;
		for (uint256 k = 0; k < count && k < capN; k++) {
			(uint256 at, uint256 price, uint256 readableUntil) = k == 0 ? (at0, price0, readableUntil0) : _indexUpdateAt(count - 1 - k);
			uint256 start = at > last ? at : last;
			uint256 hi = readableUntil < end ? readableUntil : end;
			if (k == 0 && !liveNow && readableUntil >= block.timestamp) hi = start;
			if (price != 0 && hi > start) {
				starts[m] = start;
				ends[m] = hi;
				prices[m] = price;
				m++;
			}
			if (at <= last) break;
			if (at < end) end = at;
		}
		if (m == 0) return (new IndexSegment[](0), false);

		segs = new IndexSegment[](m);
		uint256 n;
		uint256 budget = MAX_FUNDING_ELAPSED;
		if (!q.bound) {
			for (uint256 j = 0; j < m && budget != 0; j++) {
				uint256 live = ends[j] - starts[j];
				segs[n++] = IndexSegment(live, prices[j]);
				budget = live < budget ? budget - live : 0;
			}
		} else {
			assembly ("memory-safe") {
				mstore(starts, m)
				mstore(ends, m)
			}
			uint256 maxP = fromPublish ? PUBLISH_MAX_PRICE_READS : SETTLE_MAX_PRICE_READS;
			uint256 maxU = fromPublish ? PUBLISH_MAX_UPTIME_READS : SETTLE_MAX_UPTIME_READS;
			bool batchOk;
			uint256 g = gasleft();
			try IOracleLiveTimeBatch(q.oracle).priceLiveSecondsBatch(
				q.symbol, starts, ends, MAX_FUNDING_ELAPSED, maxP, maxU
			) returns (uint256[] memory lives, bool exhausted) {
				batchOk = true;
				if (fromPublish && exhausted) return (new IndexSegment[](0), true);
				for (uint256 j = 0; j < m && j < lives.length && budget != 0; j++) {
					uint256 span = ends[j] - starts[j];
					uint256 live = lives[j] < span ? lives[j] : span;
					if (live != 0) {
						segs[n++] = IndexSegment(live, prices[j]);
						budget = live < budget ? budget - live : 0;
					}
				}
			} catch {
				_probeGas(g);
			}
			if (!batchOk) {
				for (uint256 j = 0; j < m && budget != 0; j++) {
					uint256 live = _quoteLiveSeconds(q, starts[j], ends[j], budget);
					if (live != 0) {
						segs[n++] = IndexSegment(live, prices[j]);
						budget = live < budget ? budget - live : 0;
					}
				}
			}
		}
		assembly ("memory-safe") {
			mstore(segs, n)
		}
	}

	/// @dev How many updates the index oracle lists (IOracleHistory), 0 if it lists none.
	function _indexUpdateCount() internal view returns (uint256 count) {
		(count,) = _indexHistory();
	}

	/// @dev The index oracle's update count, and whether it answers priceUpdateCount at all.
	function _indexHistory() internal view returns (uint256 count, bool listed) {
		uint256 g = gasleft();
		address o = oracle;
		bytes4 sel = IOracleHistory.priceUpdateCount.selector;
		bool ok;
		assembly ("memory-safe") {
			mstore(0x00, sel)
			ok := staticcall(gas(), o, 0x00, 4, 0x00, 32)
			if and(ok, eq(returndatasize(), 32)) {
				count := mload(0x00)
				listed := 1
			}
		}
		if (!ok) _probeGas(g);
	}

	/// @notice Reverts unless the index oracle lists its price history (IOracleHistory), without which
	///         funding and the holding fee accrue nothing (IndexHistoryMissing). Upgrade scripts pass
	///         it as upgradeToAndCall data, so an in-place upgrade of a vAMM still reading an index
	///         without a price list (one listed before the history existed) reverts.
	function requireIndexHistory() external view {
		(, bool listed) = _indexHistory();
		require(listed, "Index lists no history");
	}

	/// @dev Update `i` of the index oracle's history; all zero (no seconds) if it cannot be read.
	function _indexUpdateAt(uint256 i) internal view returns (uint256 at, uint256 price, uint256 readableUntil) {
		uint256 g = gasleft();
		address o = oracle;
		bytes4 sel = IOracleHistory.priceUpdateAt.selector;
		bool ok;
		assembly ("memory-safe") {
			let ptr := mload(0x40)
			mstore(ptr, sel)
			mstore(add(ptr, 4), i)
			ok := staticcall(gas(), o, ptr, 36, ptr, 96)
			if and(ok, eq(returndatasize(), 96)) {
				at := mload(ptr)
				price := mload(add(ptr, 32))
				readableUntil := mload(add(ptr, 64))
			}
		}
		if (!ok) _probeGas(g);
	}

	/// @dev The funding `segs` (newest first) add, the live seconds they use and the funding run they
	///      leave. Each stretch is booked with its own premium, pay/receive/surplus split and hourly
	///      clamp. The stretches are taken oldest first, and one that continues the run before it (same
	///      _runKeyOf) is booked as the run's funding over its whole length less what the run booked
	///      already, so the rounding and the clamp of a stretch do not depend on how accruals split it.
	///      When the collected segments' sum `total` exceeds MAX_FUNDING_ELAPSED (`drop > 0`), the
	///      oldest excess seconds are omitted and the funding run restarts (`base = 0`).
	function _fundingDeltas(IndexSegment[] memory segs)
		internal
		view
		returns (FundingDeltas memory d, uint256 live, uint192 runKey, uint64 runSeconds)
	{
		runKey = _fundingRunKey;
		runSeconds = _fundingRunSeconds;
		uint256 total;
		for (uint256 i = 0; i < segs.length; i++) total += segs[i].liveSeconds;
		live = total < MAX_FUNDING_ELAPSED ? total : MAX_FUNDING_ELAPSED;
		uint256 drop = total - live;
		bool book = totalLongOI > 0 && totalShortOI > 0;
		uint256 markX18 = getMarkPrice();
		for (uint256 i = segs.length; i > 0; i--) {
			uint256 price = segs[i - 1].indexPriceX18;
			uint256 secs = segs[i - 1].liveSeconds;
			uint192 key = _runKeyOf(markX18, price);
			uint256 base = key == runKey ? runSeconds : 0;
			if (drop != 0) {
				uint256 cut = drop < secs ? drop : secs;
				drop -= cut;
				secs -= cut;
				base = 0;
			}
			if (secs != 0) {
				d.indexSeconds += price * secs;
				if (book) _bookRun(d, markX18, price, base, secs);
			}
			runKey = key;
			runSeconds = uint64(base + secs);
		}
	}

	/// @dev Identifies a funding run: the index, mark, open interest and funding parameters, which fix
	///      the funding booked per second.
	function _runKeyOf(uint256 markX18, uint256 price) internal view returns (uint192) {
		return uint192(
			uint256(keccak256(abi.encode(price, markX18, totalLongOI, totalShortOI, kFundingX18, frMaxBpsPerHour)))
		);
	}

	/// @dev Adds `secs` more seconds of a run that has booked `base` seconds: the run's funding over
	///      base + secs less its funding over base, each with its hourly clamp. Every part is a
	///      non-decreasing function of the time, so no difference is negative.
	function _bookRun(FundingDeltas memory d, uint256 markX18, uint256 price, uint256 base, uint256 secs)
		internal
		view
	{
		FundingDeltas memory hi;
		_bookFunding(hi, _fundingRateX18(markX18, price, base + secs));
		FundingDeltas memory lo;
		if (base != 0) _bookFunding(lo, _fundingRateX18(markX18, price, base));
		d.longPay += hi.longPay - lo.longPay;
		d.longReceive += hi.longReceive - lo.longReceive;
		d.shortPay += hi.shortPay - lo.shortPay;
		d.shortReceive += hi.shortReceive - lo.shortReceive;
		d.longSurplus += hi.longSurplus - lo.longSurplus;
		d.shortSurplus += hi.shortSurplus - lo.shortSurplus;
	}

	/// @dev Adds one stretch's signed rate (positive: longs pay) to `d`. A receiver earns at most the
	///      paying rate per unit; when the paying side is larger, its excess is surplus, spread over
	///      the paying units (rounded down, so the booked surplus never exceeds what payers pay).
	function _bookFunding(FundingDeltas memory d, int256 fundingRateX18) internal view {
		uint256 longOI = totalLongOI;
		uint256 shortOI = totalShortOI;
		if (fundingRateX18 > 0) {
			uint256 rate = uint256(fundingRateX18);
			d.longPay += rate;
			if (longOI > shortOI) {
				d.shortReceive += rate;
				d.longSurplus += Calculations.mulDiv(rate, longOI - shortOI, longOI);
			} else {
				d.shortReceive += Calculations.mulDiv(rate, longOI, shortOI);
			}
		} else if (fundingRateX18 < 0) {
			uint256 rate = uint256(-fundingRateX18);
			d.shortPay += rate;
			if (shortOI > longOI) {
				d.longReceive += rate;
				d.shortSurplus += Calculations.mulDiv(rate, shortOI - longOI, shortOI);
			} else {
				d.longReceive += Calculations.mulDiv(rate, shortOI, longOI);
			}
		}
	}

	/// @dev The vault oracle, symbol and wipe-out state for the market's quote token.
	function _quoteSource() internal view returns (QuoteSource memory q) {
		address quote = quoteToken;
		if (quote == address(0)) return q;
		ICollateralVault vault = ICollateralVault(IVaultHolder(clearinghouse).vault());
		q.bound = true;
		q.wiped = vault.wipedOut(quote);
		q.oracle = vault.oracle();
		q.symbol = vault.getConfig(quote).oracleSymbol;
	}

	/// @dev Seconds of (from, to] in which the vault oracle priced the quote token (all of them while
	///      no quote token is bound yet; zero while the quote token is wiped out). An oracle that keeps
	///      no history of its price's readability (IOracleLiveTime) counts as readable throughout while
	///      it prices the token now, and otherwise up to the moment it reports the price became
	///      unreadable (none if unknown).
	function _quoteLiveSeconds(QuoteSource memory q, uint256 from, uint256 to, uint256 cap)
		internal
		view
		returns (uint256)
	{
		if (to <= from || q.wiped) return 0;
		if (!q.bound) return to - from;
		uint256 g = gasleft();
		try IOracleLiveTime(q.oracle).priceLiveSeconds(q.symbol, from, to, cap) returns (uint256 live) {
			return live < to - from ? live : to - from;
		} catch {
			_probeGas(g);
		}
		g = gasleft();
		try IOracle(q.oracle).getPrice(q.symbol) returns (uint256 price) {
			if (price > 0) return to - from;
		} catch {
			_probeGas(g);
		}
		uint256 since = _unavailableSince(q.oracle, q.symbol);
		if (since <= from) return 0;
		return since < to ? since - from : to - from;
	}

	/// @dev When the oracle's price for `sym` became unreadable (IOracleAvailability), 0 if unknown.
	function _unavailableSince(address priceOracle, string memory sym) internal view returns (uint256) {
		uint256 g = gasleft();
		try IOracleAvailability(priceOracle).priceUnavailableSince(sym) returns (uint256 t) {
			return t > block.timestamp ? 0 : t;
		} catch {
			_probeGas(g);
			return 0;
		}
	}

	/// @dev Called first in the catch block of an oracle probe, with the gas left before the call. A
	///      probe that fails because the caller gave too little gas leaves almost none of it; taking
	///      that for an oracle outage would let a caller skip funding through its gas limit.
	function _probeGas(uint256 gasBefore) internal view {
		require(gasleft() >= gasBefore / 2, "probe out of gas");
	}

	/// @dev Brings funding up to date before a reserve change, so the cumulative indices are a true
	///      time-integral of the mark. ClearingHouse settles funding before every trade, so this is a
	///      no-op in practice; if it is not, it accrues over the same live seconds as a settlement
	///      (the index cache is not updated here; it is refreshed by `_pokeFundingInternal` via
	///      `pokeFunding`/`onIndexPublish`/`_flushFunding`, `pauseSwaps(false)`, `setOracle`, and
	///      `initialize`).
	function _accrueFunding() internal {
		if (block.timestamp > lastFundingTimestamp) _accrueTo(block.timestamp, _indexPrice(), false);
	}

	/// @dev Accrues the funding of the live seconds of (lastFundingTimestamp, `to`] (_fundingSegments)
	///      and moves the clock to now. Uses two separate indices scaled by OI ratio; a receiver earns
	///      at most the paying rate per unit, so total paid matches total received + surplus up to
	///      integer rounding (with received + surplus <= paid, never over-crediting receivers). `price`
	///      is the index read now (0 when getPrice() does not answer). Returns false if deferred under
	///      onIndexPublish read-budget exhaustion without advancing lastFundingTimestamp.
	function _accrueTo(uint256 to, uint256 price, bool fromPublish) internal returns (bool) {
		if (swapsPaused) return true;
		uint64 nowTs = uint64(block.timestamp);
		uint256 last = lastFundingTimestamp;
		if (nowTs <= last) return true;
		if (to > last) {
			(IndexSegment[] memory segs, bool deferred) = _fundingSegments(to, price > 0, fromPublish);
			if (deferred) {
				emit FundingPublishDeferred(lastFundingTimestamp, nowTs);
				return false;
			}
			(FundingDeltas memory d, uint256 live, uint192 runKey, uint64 runSeconds) = _fundingDeltas(segs);
			(_fundingRunKey, _fundingRunSeconds) = (runKey, runSeconds);
			// Part of the interval was an index or quote outage: its seconds are left out
			uint256 found;
			for (uint256 i = 0; i < segs.length; i++) found += segs[i].liveSeconds;
			if (found < MAX_FUNDING_ELAPSED && found < to - last) emit FundingSkipped(nowTs);
			// A live index without a price list is a wiring fault, not an outage: say so on-chain.
			// Nothing is charged (charging the whole interval at the price read now is what the
			// history exists to avoid) and settlement goes on, so trading and liquidation never block.
			if (found == 0 && price != 0) {
				(, bool listed) = _indexHistory();
				if (!listed) emit IndexHistoryMissing(oracle, nowTs);
			}
			liveFundingSeconds += live;
			if (d.indexSeconds != 0) liveIndexSeconds += d.indexSeconds;
			_cumulativeLongPayPerUnitX18 += d.longPay;
			_cumulativeLongReceivePerUnitX18 += d.longReceive;
			_cumulativeShortPayPerUnitX18 += d.shortPay;
			_cumulativeShortReceivePerUnitX18 += d.shortReceive;
			_cumulativeLongSurplusPerUnitX18 += d.longSurplus;
			_cumulativeShortSurplusPerUnitX18 += d.shortSurplus;
		}
		lastFundingTimestamp = nowTs;
		return true;
	}

	/// @dev Accrue funding over the time it could be settled in, then refresh the oracle cache.
	function _pokeFundingInternal(bool fromPublish) internal {
		if (swapsPaused) return;

		// Snapshot pay indices before accrual to compute the signed delta for the event
		uint256 longPayBefore = _cumulativeLongPayPerUnitX18;
		uint256 shortPayBefore = _cumulativeShortPayPerUnitX18;

		// Read the index first: funding accrues only while the index oracle is live.
		uint256 price = _indexPrice();
		if (!_accrueTo(block.timestamp, price, fromPublish)) return;
		if (price > 0) _cachedIndexPriceX18 = price;

		// Derive the signed funding rate delta (positive when longs paid, negative when shorts paid)
		int256 fundingRateDelta =
			int256(_cumulativeLongPayPerUnitX18 - longPayBefore) - int256(_cumulativeShortPayPerUnitX18 - shortPayBefore);

		emit FundingPoked(
			_cumulativeLongPayPerUnitX18,
			_cumulativeLongReceivePerUnitX18,
			_cumulativeShortPayPerUnitX18,
			_cumulativeShortReceivePerUnitX18,
			uint64(block.timestamp),
			fundingRateDelta
		);
	}

	/// @notice Toggles the swap execution flag, enabling or disabling all trading through the vAMM.
	/// @dev Registry-only, so the flag always moves with MarketRegistry.pauseMarket and funding never
	///      runs while the registry keeps the market paused. setRegistry must be called on every vAMM
	///      before its market can be paused.
	/// @param paused True to pause swaps, false to resume.
	function pauseSwaps(bool paused) external {
		require(msg.sender == registry, "Not authorized");
		if (paused) {
			// Flush any accumulated funding under the current price before pausing
			_flushFunding();
		} else if (swapsPaused) {
			// Skip the paused interval for funding so it doesn't retroactively accrue. Only on a
			// paused-to-unpaused transition: a redundant unpause must not erase funding owed.
			lastFundingTimestamp = uint64(block.timestamp);
			// Refresh cached index price fallback on unpause via `_indexPrice()` (return-size-capped
			// low-level staticcall; invokes `_probeGas` on call failure and reverts on probe OOG)
			uint256 price = _indexPrice();
			if (price > 0) _cachedIndexPriceX18 = price;
		}
		swapsPaused = paused;
		emit SwapsPaused(paused);
	}

	/// @notice Updates open interest from ClearingHouse for balanced funding scaling.
	/// @param longOI Total long open interest.
	/// @param shortOI Total short open interest.
	function updateOpenInterest(uint256 longOI, uint256 shortOI) external onlyCH {
		totalLongOI = longOI;
		totalShortOI = shortOI;
	}

	/// @notice Names the market registry authorized to pause/unpause swaps and move the funding oracle.
	/// @dev Must be the ClearingHouse's own registry, so the vAMM owner cannot rebind a live market's pause
	///      flag and funding oracle to a registry the ClearingHouse does not read.
	/// @param newRegistry The ClearingHouse's market registry.
	function setRegistry(address newRegistry) external onlyActiveOwner {
		require(newRegistry != address(0), "Registry=0");
		require(newRegistry == IClearingHouse(clearinghouse).marketRegistry(), "Registry mismatch");
		registry = newRegistry;
		emit RegistryChanged(newRegistry);
	}

	/// @notice Sets the oracle used to retrieve index prices for funding calculations.
	/// @dev Registry-only: MarketRegistry.setOracle (and addMarket) move the market's risk oracle and
	///      this funding oracle in one call, so the two never split. Flushes pending funding at the old
	///      oracle price, then seeds the cache from the new oracle, which must report a price.
	/// @param newOracle Address of the oracle contract; must not be zero and must return a non-zero price.
	function setOracle(address newOracle) external {
		require(msg.sender == registry, "Not registry");
		require(newOracle != address(0), "oracle=0");
		_flushFunding(); // Flush funding at old oracle price; readable time before a stale outage is charged and unreadable time is skipped only when oracle history reflects the outage (does not apply if the feed call reverts or stops answering while history still reports live, and pre-outage time can be dropped on history lookback/phase limits)
		uint256 price = IOracle(newOracle).getPrice();
		require(price > 0, "oracle price=0");
		oracle = newOracle;
		_cachedIndexPriceX18 = price;
		emit OracleChanged(newOracle);
	}

	/// @notice Sets minimum reserve thresholds to prevent reserve depletion
	/// @dev Each floor may be at most MAX_FLOOR_BPS (half) of the live reserve when it is set. Later trades
	///      and index moves can still bring a reserve down to its floor, so closes and liquidations do not
	///      rely on that room: both can trade through the floors within an index band (liquidationSwap).
	///      Exposure-adding trades are clamped at the floors while sufficient room exists above them,
	///      and may trade through a floor only to restore the mark strictly toward the index when the
	///      reserve is at/below floor or within the minimal trade-room band just above it (up to 1 raw
	///      unit above base floor when buying, or ~the quote value of 2 raw base units above quote
	///      floor when selling, or up to `minPositionSize` base units' worth of room when larger;
	///      ClearingHouseViews._bandSwap).
	///      A reduction takes the floored swap when its band-sized fill would not cross a floor, when the
	///      index cannot be read, or when the mark is already past the band against the position
	///      (ClearingHouseViews._bandSwap). Before a large downward `resetReserves`, lower the reserve
	///      floors first (since `resetReserves` requires new reserves to be at least twice (`2x`) the
	///      active floors, matching `MAX_FLOOR_BPS = 50%`), then restore the floors afterwards via
	///      `setMinReserves`.
	/// @param minBase_ Minimum base reserve (1e18 units)
	/// @param minQuote_ Minimum quote reserve (1e18 units)
	function setMinReserves(uint256 minBase_, uint256 minQuote_) external onlyActiveOwner {
		require(minBase_ <= reserveBase * MAX_FLOOR_BPS / BPS_DENOMINATOR, "minBase too close to reserve");
		require(minQuote_ <= reserveQuote * MAX_FLOOR_BPS / BPS_DENOMINATOR, "minQuote too close to reserve");
		minReserveBase = minBase_;
		minReserveQuote = minQuote_;
		emit MinReservesSet(minBase_, minQuote_);
	}

	/// @notice Emergency function to reset reserves if they become depleted
	/// @dev Only callable by owner. Use to rescue vAMM from broken state.
	/// The target is first bounded by the mark and the index read at execution, so the step only moves
	/// the mark toward the live index and never past it, whatever index the target was taken from; while
	/// the index cannot be read the mark is kept. Price change is then limited to MAX_PRICE_CHANGE_BPS
	/// (10%) per call (with a 1-wei minimum step, which can exceed 10% at a mark below 10 wei) to
	/// prevent instant liquidations: a target further from the mark at execution is clamped to that
	/// limit, so the call is one step toward the target (pass the index itself) and a trade landing
	/// first cannot make it move the mark away from the target. For a price-only call
	/// (`newBaseReserve == reserveBase`) requesting a different price (`newPriceX18 != currentPrice`),
	/// if clamping (against the live or unreadable index) reduces the target back to the current mark,
	/// the call reverts with `"target clamped to mark"`. Any clamped target differing from the
	/// current mark must also produce a changed mark after reserve rounding (reverts otherwise). A trade
	/// that lands first can still revert the call through the open interest checks below, after which
	/// the owner resubmits.
	/// Price-only resets (`newBaseReserve == reserveBase`) require balanced open interest on-chain
	/// (`totalLongOI == totalShortOI`); any depth change (`newBaseReserve != reserveBase`) requires zero
	/// open interest (`totalLongOI == 0 && totalShortOI == 0`), so no open side's exit depth or price
	/// can be altered without a counterparty paying for it. Operationally (M-1 / I-11), always run
	/// `resetReserves` at zero OI (reducing to zero first), lower `minReserveBase` / `minReserveQuote`
	/// first before a large downward reset, then restore reserve floors via `setMinReserves` and
	/// recalculate/reconcile `SafeOiCaps` for the new base reserve before reopening trading.
	/// Mark is otherwise brought to the index by funding, not by resets.
	/// @param newPriceX18 Target mark price (quote per base, 1e18); clamped between the mark and the live
	///        index, then to within max(10% of current mark, 1 wei)
	/// @param newBaseReserve New base reserve amount (1e18 units)
	function resetReserves(uint256 newPriceX18, uint256 newBaseReserve) external onlyActiveOwner {
		require(newPriceX18 > 0, "price=0");
		require(newBaseReserve > 0, "base=0");
		require(totalLongOI == totalShortOI, "Net OI open");
		require(newBaseReserve == reserveBase || totalLongOI == 0, "OI open");
		require(block.timestamp >= lastResetTimestamp + RESET_COOLDOWN, "Reset cooldown active");

		// The step only moves the mark toward the index read now, never away from it or past it: a
		// target fixed when the call was built cannot move the mark away from an index that has since
		// moved. While the index cannot be read, the mark is kept and only the depth changes.
		uint256 currentPrice = getMarkPrice();
		uint256 requested = newPriceX18;
		{
			uint256 indexNow = _indexPrice();
			uint256 lo = indexNow < currentPrice ? indexNow : currentPrice;
			uint256 hi = indexNow > currentPrice ? indexNow : currentPrice;
			if (indexNow == 0) (lo, hi) = (currentPrice, currentPrice);
			if (newPriceX18 < lo) newPriceX18 = lo;
			if (newPriceX18 > hi) newPriceX18 = hi;
		}

		// Check price change is within allowed limits to prevent instant liquidations
		uint256 priceDiff = newPriceX18 > currentPrice
			? newPriceX18 - currentPrice
			: currentPrice - newPriceX18;
		uint256 maxAllowedChange = (currentPrice * MAX_PRICE_CHANGE_BPS) / BPS_DENOMINATOR;
		if (maxAllowedChange == 0) maxAllowedChange = 1;
		if (priceDiff > maxAllowedChange) {
			newPriceX18 = newPriceX18 > currentPrice
				? currentPrice + maxAllowedChange
				: currentPrice - maxAllowedChange;
		}
		require(
			newPriceX18 != currentPrice || newBaseReserve != reserveBase || requested == currentPrice,
			"target clamped to mark"
		);

		// New quote reserve Y for the price. The mark the stored reserves give, floor(Y * 1e18 / X), must
		// lie between the current mark and the target (so between the mark and the live index, and
		// within the step), not only the requested price. floor(X * P / 1e18) gives a mark at most P
		// and one more wei of Y a mark at least P; take the first that lands in range, else revert (only
		// a depth below one base unit can leave no quote reserve whose mark is in range).
		uint256 newQuoteReserve = Calculations.mulDiv(newBaseReserve, newPriceX18, 1e18);
		{
			uint256 lo = newPriceX18 < currentPrice ? newPriceX18 : currentPrice;
			uint256 hi = newPriceX18 > currentPrice ? newPriceX18 : currentPrice;
			uint256 newMark = Calculations.mulDiv(newQuoteReserve, 1e18, newBaseReserve);
			if (newMark < lo || (newPriceX18 > currentPrice && newMark == currentPrice)) {
				newMark = Calculations.mulDiv(++newQuoteReserve, 1e18, newBaseReserve);
			}
			require(
				newMark >= lo && newMark <= hi && newMark > 0
					&& (newPriceX18 == currentPrice || newMark != currentPrice),
				"depth cannot hold the price"
			);
		}
		// Deep enough for every open short to buy back on depth changes (price-only resets keep depth)
		if (newBaseReserve != reserveBase) {
			require(newBaseReserve > totalShortOI, "depth below OI");
		}
		_checkReserveBounds(newBaseReserve, newQuoteReserve);

		// Ensure new reserves meet minimum requirements
		require(minReserveBase <= newBaseReserve * MAX_FLOOR_BPS / BPS_DENOMINATOR, "base too close to min");
		require(minReserveQuote <= newQuoteReserve * MAX_FLOOR_BPS / BPS_DENOMINATOR, "quote too close to min");

		// Flush funding at current (pre-reset) mark price and refresh oracle cache
		_flushFunding();

		reserveBase = newBaseReserve;
		reserveQuote = newQuoteReserve;
		delete _blockStartBase;
		lastResetTimestamp = uint64(block.timestamp);

		emit ReservesReset(newPriceX18, newBaseReserve, newQuoteReserve);
	}

	// ========= Helpers =========
	/// @dev Reserve sizes for which the swap formulas' plain products cannot overflow for any uint128
	///      trade: Y * size * 10_000 in a sell and Y * 10_000 in a buy, and X * 10_000 + size * 10_000
	///      in a sell's denominator.
	function _checkReserveBounds(uint256 X, uint256 Y) internal pure {
		require(
			Y <= type(uint256).max / (uint256(type(uint128).max) * BPS_DENOMINATOR)
				&& X <= type(uint256).max / BPS_DENOMINATOR - type(uint128).max,
			"reserves too large"
		);
	}

	/// @notice Lowest base reserve any swap in this block started from (the current reserve if none
	///         has run), and whether a swap in this block sold or bought base.
	function blockStartState() external view returns (uint256 base, bool sold, bool bought) {
		uint256 w = _blockStartBase;
		if (w >> 192 != _blockNumber() + 1) return (reserveBase, false, false);
		return (w & ((1 << 190) - 1), (w >> 190) & 1 != 0, (w >> 191) & 1 != 0);
	}

	/// @dev Records, before a swap, its side and its starting base reserve `x` when lower than the
	///      block's lowest so far, so a buy that shrinks the reserve ahead of a sell front-run cannot
	///      leave a larger reserve to measure a liquidation against (#105).
	function _noteBlockStart(uint256 x, uint256 side) private {
		uint256 tag = (_blockNumber() + 1) << 192;
		uint256 w = _blockStartBase;
		if (w >> 192 != tag >> 192) {
			_blockStartBase = tag | side | x;
		} else {
			uint256 low = w & ((1 << 190) - 1);
			uint256 nw = (w | side) - (x < low ? low - x : 0);
			if (nw != w) _blockStartBase = nw;
		}
	}

	/// @dev ClearingHouse's block number: the L2 block on Arbitrum, where block.number is L1's.
	function _blockNumber() private view returns (uint256) {
		if (block.chainid == 42161 || block.chainid == 421614 || block.chainid == 42170) {
			(bool ok, bytes memory ret) = address(0x64).staticcall(abi.encodeWithSignature("arbBlockNumber()"));
			if (ok && ret.length >= 32) return abi.decode(ret, (uint256));
		}
		return block.number;
	}

	/// @notice Returns the current virtual base and quote reserves used for pricing.
	function getReserves() external view returns (uint256 base, uint256 quote) {
		return (reserveBase, reserveQuote);
	}

	function _authorizeUpgrade(address newImplementation) internal override onlyActiveOwner {}

	/// @notice Disabled: renouncing would permanently remove upgrade and repair authority
	///         (setOracle via the registry aside, resetReserves, setMinReserves, setParams).
	function renounceOwnership() public pure override {
		revert("vAMM: renounce disabled");
	}

}
