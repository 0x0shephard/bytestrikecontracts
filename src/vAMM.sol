//SPDX-License-Identifier:MIT
pragma solidity 0.8.28;

import {IVAMM} from "./Interfaces/IVAMM.sol";
import {Calculations} from "./Libraries/Calculations.sol";
import {IOracle, IOracleAvailability, IOracleLiveTime, IOracleOutage, IOracleIndexCumulative} from "./Interfaces/IOracle.sol";
import {ICollateralVault} from "./Interfaces/ICollateralVault.sol";
import {IClearingHouse} from "./Interfaces/IClearingHouse.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";


/// @dev ClearingHouse's vault getter, read by the funding accruals to value the quote token.
interface IVaultHolder {
	function vault() external view returns (address);
}

/// @title vAMM (Uniswap v2-style, constant product, no ticks)
/// @notice Virtual reserves X/Y, fee-on-input swaps, funding, and simple admin. CH-only entry.
contract vAMM is Initializable, UUPSUpgradeable, Ownable2StepUpgradeable, IVAMM {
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

	uint256 private _cachedIndexPriceX18; // Cached oracle price for funding between pokeFunding calls

	// ========= Constants =========
	uint256 public constant BPS_DENOMINATOR = 10_000;

	// ========= Price Change Protection =========
	/// @notice Maximum allowed price change per resetReserves call (10% = 1000 bps)
	uint256 public constant MAX_PRICE_CHANGE_BPS = 1000;
	/// @notice Minimum delay between resetReserves calls to prevent chaining
	uint256 public constant RESET_COOLDOWN = 1 hours;
	/// @notice Timestamp of the last resetReserves call
	uint64 public lastResetTimestamp;
	/// @notice Depth a reset must leave over open interest unless it keeps the current base reserve or
	///         more: a one-sided exit of the (balanced) open interest then averages within about a
	///         tenth of the mark, so the side that exits first cannot be made to pay the other far from it.
	uint256 public constant MIN_RESET_DEPTH_OVER_OI = 10;
	/// @notice Largest reserve floor, in bps of the live reserve: a floor may take at most half of it,
	///         so trades keep real headroom above it.
	uint256 public constant MAX_FLOOR_BPS = 5_000;
	/// @notice Largest funding clamp per hour (1%), well inside the margin buffer above maintenance.
	uint256 public constant MAX_FR_BPS_PER_HOUR = 100;

	// ========= Funding surplus (appended storage) =========
	/// @dev Per paying unit, the part of the long (short) pay index that no receiver is credited: the
	///      receiving side earns at most the paying rate per unit, so when the paying side is larger
	///      its excess payment is owed to the insurance fund. ClearingHouse books each payer's share
	///      once the payer has actually paid it.
	uint256 private _cumulativeLongSurplusPerUnitX18;
	uint256 private _cumulativeShortSurplusPerUnitX18;

	// ========= Quote token (appended storage) =========
	/// @notice Quote token of this vAMM's market, bound by ClearingHouse at the market's first settlement.
	///         The funding flushes (pause, oracle change, parameter change, reserve reset) use it to skip
	///         time in which the quote token cannot be valued, as ClearingHouse settlement does.
	address public quoteToken;

	// ========= Live funding time (appended storage) =========
	/// @notice Seconds over which funding has accrued (each accrual capped at MAX_FUNDING_ELAPSED, as
	///         funding is). Paused time, skipped outage time and time no accrual covers never count, so
	///         ClearingHouse's holding fee, measured in these seconds, runs on exactly the funding clock.
	uint256 public liveFundingSeconds;

	// ========= Index-weighted live funding time (appended storage) =========
	/// @notice The index price integrated over liveFundingSeconds (1e18 quote per base unit, times
	///         seconds): each stretch an accrual adds is weighted by the index current in it, as its
	///         funding is (_fundingSegments). ClearingHouse's holding fee is the rate times the growth of
	///         this sum, so a position's fee is the price path's integral, whenever it is settled.
	uint256 public liveIndexSeconds;

	// ========= Index totals reading (appended storage) =========
	/// @dev The index oracle's running totals (IOracleIndexCumulative) as read when the funding clock
	///      last moved: the oracle and moment of the reading, the totals' generation, and the readable
	///      seconds and price-seconds. The next accrual takes the difference from it.
	address private _indexTotalsOracle;
	uint64 private _indexTotalsAt;
	uint64 private _indexTotalsGen;
	uint192 private _indexTotalsLive;
	uint256 private _indexTotalsPriceSeconds;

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
		_storeIndexTotals(_readIndexTotals(block.timestamp));

		// Seed cached oracle price for continuous funding accrual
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

	/// @notice Closes a liquidated position: buys (`buy`) or sells `baseAmount` of base, ignoring the
	///         reserve floors, so a trade that parks a reserve on its floor cannot block liquidations.
	/// @dev ClearingHouse-only. ClearingHouse.liquidate caps the size so the average fill stays within
	///      mmrBps - liquidationPenaltyBps of the index (_maxLiquidationBase), which bounds how far the
	///      reserves can move. The floors still clamp every other trade.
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
		uint256 fee_ = feeBps;
		uint256 requestedBase = uint256(baseAmount);

		// Clamp to available capacity at the reserve boundary so that
		// near-boundary trades are partially filled instead of reverting.
		// This prevents front-running from blocking liquidations.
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
		uint256 fee_ = feeBps;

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

		require(quoteOut > 0, "no out");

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
		uint256 priceX18 = getMarkPrice();
		uint256 scaled = Calculations.mulDiv(priceX18, uint256(1) << 192, 1e18);
		uint256 r = Calculations.sqrt(scaled);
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

	/// @notice Per long unit, the part of the long pay index owed to the insurance fund (1e18).
	function cumulativeLongSurplusPerUnitX18() external view returns (uint256) {
		return _cumulativeLongSurplusPerUnitX18;
	}

	/// @notice Per short unit, the part of the short pay index owed to the insurance fund (1e18).
	function cumulativeShortSurplusPerUnitX18() external view returns (uint256) {
		return _cumulativeShortSurplusPerUnitX18;
	}

	/// @dev The funding and live seconds the next accrual would add now (view mirror of _accrueTo).
	function _pendingFunding() internal view returns (FundingDeltas memory d, uint256 live) {
		if (swapsPaused || block.timestamp <= lastFundingTimestamp) return (d, live);
		return _fundingDeltas(_fundingSegments(_indexPrice(), block.timestamp, _readIndexTotals(block.timestamp)));
	}

	/// @dev Signed funding per unit for `timeElapsed` seconds (positive: longs pay). The magnitude
	///      |mark - index| * kFundingX18 * timeElapsed / (1 days * 1e18) is formed unsigned in full
	///      precision and saturates at the hourly clamp before it is converted to int256; the premium's
	///      sign is applied last. So no kFundingX18 can overflow the product or flip the direction.
	function _fundingRateX18(uint256 markX18, uint256 indexPriceX18, uint256 timeElapsed) internal view returns (int256) {
		if (markX18 == indexPriceX18) return 0;
		bool longsPay = markX18 > indexPriceX18;
		uint256 premiumAbs = longsPay ? markX18 - indexPriceX18 : indexPriceX18 - markX18;

		// Hourly clamp; frMaxBpsPerHour <= 100 and timeElapsed <= 1 hour, so it is at most index / 100
		uint256 maxRateAbs = Calculations.mulDiv(indexPriceX18, frMaxBpsPerHour * timeElapsed, 1 hours * BPS_DENOMINATOR);
		if (maxRateAbs > uint256(type(int256).max)) maxRateAbs = uint256(type(int256).max);

		uint256 k = kFundingX18;
		uint256 rateAbs;
		if (k <= type(uint256).max / timeElapsed) {
			rateAbs = _mulDivCapped(premiumAbs, k * timeElapsed, 1 days * 1e18, maxRateAbs);
		} else if (premiumAbs <= type(uint256).max / timeElapsed) {
			rateAbs = _mulDivCapped(premiumAbs * timeElapsed, k, 1 days * 1e18, maxRateAbs);
		} else {
			// Both factors exceed 2^244: the quotient is far beyond any clamp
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

	/// @notice Returns the cached oracle index price used for continuous funding accrual.
	function cachedIndexPrice() external view returns (uint256) {
		return _cachedIndexPriceX18;
	}

	// ========= Admin / Keepers =========

	/// @notice Updates the virtual liquidity scalar used for fee growth accounting.
	/// @dev Restricted to the owner; reverts if set to zero.
	function setLiquidity(uint128 newLiquidity) external onlyOwner {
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
	) external onlyOwner {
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

	/// @notice Updates the cumulative funding index using the current mark price and oracle index price.
	/// @dev Funding rate is clamped by frMaxBpsPerHour and accumulated into the long/short cumulative indices.
	/// @dev Funding accrues only over the time in which ClearingHouse could settle it: the seconds
	///      since the last accrual in which both the index and the quote token's price were readable
	///      (_fundingSegments). The rest of the interval is skipped, wherever in it the outage lay and
	///      whether or not it is over, so payers are never charged for time in which they could not
	///      close, add margin or withdraw, and readable time is not dropped.
	/// @dev Caps the accrued time to 1 hour so a single update never covers more than one funding interval.
	/// @dev ClearingHouse-only. Keepers advance funding through ClearingHouse.settleFunding.
	/// @dev Funding for a gap past the cap is not charged, so a keeper must settle every market at least
	///      every 30 minutes (script/FundingKeeper.s.sol). The cap stays: it bounds what the first
	///      settlement after an outage that no settlement observed can charge.
	uint256 public constant MAX_FUNDING_ELAPSED = 1 hours; // 1 hour cap per update

	function pokeFunding() external onlyCH returns (uint256 longPay, uint256 longReceive, uint256 shortPay, uint256 shortReceive) {
		_pokeFundingInternal();
		return (
			_cumulativeLongPayPerUnitX18,
			_cumulativeLongReceivePerUnitX18,
			_cumulativeShortPayPerUnitX18,
			_cumulativeShortReceivePerUnitX18
		);
	}

	/// @notice Accrues funding up to `liveUntil`, then advances the funding clock to now without
	///         accruing the rest.
	/// @dev ClearingHouse-only. ClearingHouse calls it with 0 for a market that is not active, whose
	///      traders cannot act; outage time is left out by pokeFunding itself.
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
		if (liveUntil > lastFundingTimestamp) _accrueTo(liveUntil < nowTs ? liveUntil : nowTs, _indexPrice());
		if (lastFundingTimestamp != nowTs) {
			lastFundingTimestamp = nowTs;
			_storeIndexTotals(_readIndexTotals(nowTs));
		}
		emit FundingSkipped(nowTs);
	}

	/// @dev Funding flush for the paths ClearingHouse does not drive (pause, oracle change, parameter
	///      change, reserve reset). Accrues like a ClearingHouse settlement: over the time in which
	///      the quote token could be valued and the index read, skipping the rest.
	function _flushFunding() internal {
		_pokeFundingInternal();
	}

	/// @dev The index oracle's price, 0 when it reverts.
	function _indexPrice() internal view returns (uint256 price) {
		uint256 g = gasleft();
		try IOracle(oracle).getPrice() returns (uint256 p) {
			price = p;
		} catch {
			_probeGas(g);
		}
	}

	/// @dev For an index oracle that lists no update history: the index was readable over
	///      (last, liveTo] and (liveFrom, now]: all of the interval, the part before its current outage,
	///      or the parts around the outage its latest price ended (IOracleOutage; an index oracle
	///      without it only reports a current outage, through IOracleAvailability, and an outage whose
	///      start is unknown leaves nothing before it). `indexLive` tells whether it is readable now.
	function _liveBounds(bool indexLive) internal view returns (uint256 liveTo, uint256 liveFrom) {
		uint256 last = lastFundingTimestamp;
		uint256 nowTs = block.timestamp;
		liveTo = indexLive ? nowTs : last;
		liveFrom = nowTs;
		uint256 g = gasleft();
		try IOracleOutage(oracle).lastPriceOutage() returns (uint256 since, uint256 until) {
			if (since > nowTs) since = nowTs;
			if (indexLive) {
				// An outage that ended inside the interval
				if (until > last && until <= nowTs) {
					liveFrom = until;
					liveTo = since > last ? (since < until ? since : until) : last;
				}
			} else if (until > nowTs && since > last) {
				liveTo = since;
			}
		} catch {
			_probeGas(g);
			if (!indexLive) {
				uint256 since = _unavailableSince(oracle, "");
				if (since > last) liveTo = since;
			}
		}
	}

	/// @dev One stretch of an accrual interval: its live seconds and the index they are priced at.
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

	/// @dev One reading of the index oracle's running totals (IOracleIndexCumulative); `ok` is false
	///      when the oracle keeps none.
	struct IndexTotals {
		bool ok;
		uint256 gen;
		uint256 since;
		uint256 readableUntil;
		uint256 price;
		uint256 liveSeconds;
		uint256 priceSeconds;
	}

	/// @dev The seconds of (lastFundingTimestamp, `to`] in which funding could be settled (the index
	///      and the quote token's price both readable), with the index they are priced at. `price` is
	///      the index read now (0 when unreadable), `totals` the index oracle's running totals at `to`.
	///      An index oracle that keeps running totals (IOracleIndexCumulative) gives, as the difference
	///      from the reading stored when the clock last moved, exactly the seconds in which the index
	///      was readable and the sum of the index over them, however many updates and outages the
	///      interval held: they are priced at that time-weighted average index. Without a comparable
	///      stored reading (first accrual on these totals, or totals the oracle does not keep for this
	///      bound) only the seconds after the current price's arrival are counted, so an outage is
	///      never charged. An index oracle without totals falls back to _liveBounds: the seconds
	///      after an outage its latest price ended are priced at the price read now, the rest at the
	///      cache. The quote token's readable seconds are read once for the whole interval; where
	///      both prices had an outage, only the seconds certain to have both readable are counted
	///      (the index's readable seconds less the quote's unreadable ones).
	function _fundingSegments(uint256 price, uint256 to, IndexTotals memory totals)
		internal
		view
		returns (IndexSegment[] memory segs)
	{
		uint256 last = lastFundingTimestamp;
		segs = new IndexSegment[](2);
		if (to <= last) {
			assembly ("memory-safe") {
				mstore(segs, 0)
			}
			return segs;
		}
		uint256 n;
		uint256 quoteDown = (to - last) - _quoteLiveSeconds(last, to);
		if (totals.ok) {
			(uint256 live, uint256 average) = _indexTotalsSince(totals, last, to);
			if (live > quoteDown) segs[n++] = IndexSegment(live - quoteDown, average);
		} else {
			(uint256 liveTo, uint256 liveFrom) = _liveBounds(price > 0);
			uint256 lo = liveFrom > last ? liveFrom : last;
			// The seconds after an outage the latest price ended are priced at that price
			if (to > lo && to - lo > quoteDown) {
				segs[n++] = IndexSegment(to - lo - quoteDown, lo > last && price > 0 ? price : _cachedIndexPriceX18);
			}
			uint256 hi = liveTo < to ? liveTo : to;
			if (hi > last && hi - last > quoteDown) segs[n++] = IndexSegment(hi - last - quoteDown, _cachedIndexPriceX18);
		}
		assembly ("memory-safe") {
			mstore(segs, n)
		}
	}

	/// @dev The index's readable seconds in (last, to] and their average index, from `totals` (read at
	///      `to`). With a stored reading of the same totals taken at `last`, the exact difference;
	///      otherwise only the seconds after the current price's arrival. None when that price arrived
	///      after `to` (an accrual that stops before now), since the totals cannot be read before it.
	function _indexTotalsSince(IndexTotals memory totals, uint256 last, uint256 to)
		internal
		view
		returns (uint256 live, uint256 average)
	{
		if (totals.since == 0 || totals.since > to) return (0, 0);
		uint256 priceSeconds;
		if (
			totals.gen != 0 && _indexTotalsOracle == oracle && _indexTotalsAt == last && _indexTotalsGen == totals.gen
				&& totals.liveSeconds >= _indexTotalsLive && totals.priceSeconds >= _indexTotalsPriceSeconds
		) {
			live = totals.liveSeconds - _indexTotalsLive;
			priceSeconds = totals.priceSeconds - _indexTotalsPriceSeconds;
		} else {
			uint256 from = totals.since > last ? totals.since : last;
			uint256 end = totals.readableUntil < to ? totals.readableUntil : to;
			if (end <= from) return (0, 0);
			live = end - from;
			priceSeconds = live * totals.price;
		}
		if (live != 0) average = priceSeconds / live;
	}

	/// @dev The index oracle's running totals at `t` (IOracleIndexCumulative); `ok` false when it keeps none.
	function _readIndexTotals(uint256 t) internal view returns (IndexTotals memory r) {
		uint256 g = gasleft();
		(bool success, bytes memory ret) =
			oracle.staticcall(abi.encodeCall(IOracleIndexCumulative.indexCumulative, (t)));
		if (!success) {
			_probeGas(g);
			return r;
		}
		if (ret.length < 192) return r;
		(r.gen, r.since, r.readableUntil, r.price, r.liveSeconds, r.priceSeconds) =
			abi.decode(ret, (uint256, uint256, uint256, uint256, uint256, uint256));
		r.ok = true;
	}

	/// @dev Stores `r`, read when the funding clock moved to now, for the next accrual to difference.
	function _storeIndexTotals(IndexTotals memory r) internal {
		if (!r.ok || r.gen == 0 || r.liveSeconds > type(uint192).max || r.gen > type(uint64).max) return;
		_indexTotalsOracle = oracle;
		_indexTotalsAt = uint64(block.timestamp);
		_indexTotalsGen = uint64(r.gen);
		_indexTotalsLive = uint192(r.liveSeconds);
		_indexTotalsPriceSeconds = r.priceSeconds;
	}

	/// @dev The funding `segs` add, each stretch with its own premium, pay/receive/surplus split and
	///      hourly clamp, the newest seconds first within one MAX_FUNDING_ELAPSED budget, and the live
	///      seconds that budget used. Neighbouring segments at the same index are booked as one, so an
	///      interval with one index rounds exactly as a single accrual.
	function _fundingDeltas(IndexSegment[] memory segs) internal view returns (FundingDeltas memory d, uint256 live) {
		bool book = totalLongOI > 0 && totalShortOI > 0;
		uint256 markX18 = book ? getMarkPrice() : 0;
		uint256 budget = MAX_FUNDING_ELAPSED;
		uint256 runPrice;
		uint256 runSeconds;
		for (uint256 i = 0; i <= segs.length && budget > 0; i++) {
			uint256 price;
			uint256 secs;
			if (i < segs.length) {
				price = segs[i].indexPriceX18;
				secs = segs[i].liveSeconds;
				if (secs == 0) continue;
				if (runSeconds == 0 || price == runPrice) {
					runPrice = price;
					runSeconds += secs;
					continue;
				}
			}
			if (runSeconds != 0) {
				uint256 timeElapsed = runSeconds < budget ? runSeconds : budget;
				budget -= timeElapsed;
				d.indexSeconds += runPrice * timeElapsed;
				if (book && runPrice != 0) _bookFunding(d, _fundingRateX18(markX18, runPrice, timeElapsed));
			}
			runPrice = price;
			runSeconds = secs;
		}
		live = MAX_FUNDING_ELAPSED - budget;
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
				d.longSurplus += (rate * (longOI - shortOI)) / longOI;
			} else {
				d.shortReceive += (rate * longOI) / shortOI;
			}
		} else if (fundingRateX18 < 0) {
			uint256 rate = uint256(-fundingRateX18);
			d.shortPay += rate;
			if (shortOI > longOI) {
				d.longReceive += rate;
				d.shortSurplus += (rate * (shortOI - longOI)) / shortOI;
			} else {
				d.longReceive += (rate * shortOI) / longOI;
			}
		}
	}

	/// @dev Seconds of (from, to] in which the vault oracle priced the quote token (all of them while
	///      no quote token is bound yet). An oracle that keeps no history of its price's readability
	///      (IOracleLiveTime) counts as readable throughout while it prices the token now, and
	///      otherwise up to the moment it reports the price became unreadable (none if unknown).
	function _quoteLiveSeconds(uint256 from, uint256 to) internal view returns (uint256) {
		if (to <= from) return 0;
		address quote = quoteToken;
		if (quote == address(0)) return to - from;
		ICollateralVault vault = ICollateralVault(IVaultHolder(clearinghouse).vault());
		address quoteOracle = vault.oracle();
		string memory sym = vault.getConfig(quote).oracleSymbol;
		uint256 g = gasleft();
		try IOracleLiveTime(quoteOracle).priceLiveSeconds(sym, from, to, MAX_FUNDING_ELAPSED) returns (uint256 live) {
			return live < to - from ? live : to - from;
		} catch {
			_probeGas(g);
		}
		g = gasleft();
		try IOracle(quoteOracle).getPrice(sym) returns (uint256 price) {
			if (price > 0) return to - from;
		} catch {
			_probeGas(g);
		}
		uint256 since = _unavailableSince(quoteOracle, sym);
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
	///      (the index cache is only refreshed by settlements).
	function _accrueFunding() internal {
		if (block.timestamp > lastFundingTimestamp) _accrueTo(block.timestamp, _indexPrice());
	}

	/// @dev Accrues the funding of the live seconds of (lastFundingTimestamp, `to`] (_fundingSegments)
	///      and moves the clock to now. Uses two separate indices scaled by OI ratio; a receiver earns
	///      at most the paying rate per unit, so total paid == total received + surplus.
	function _accrueTo(uint256 to, uint256 price) internal {
		if (swapsPaused) return;
		uint64 nowTs = uint64(block.timestamp);
		if (nowTs <= lastFundingTimestamp) return;
		IndexTotals memory totals = _readIndexTotals(to);
		if (to > lastFundingTimestamp) {
			IndexSegment[] memory segs = _fundingSegments(price, to, totals);
			(FundingDeltas memory d, uint256 live) = _fundingDeltas(segs);
			// Part of the interval was an index or quote outage: its seconds are left out
			uint256 found;
			for (uint256 i = 0; i < segs.length; i++) found += segs[i].liveSeconds;
			if (found < MAX_FUNDING_ELAPSED && found < to - lastFundingTimestamp) emit FundingSkipped(nowTs);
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
		_storeIndexTotals(to == nowTs ? totals : _readIndexTotals(nowTs));
	}

	/// @dev Accrue funding over the time it could be settled in, then refresh the oracle cache.
	function _pokeFundingInternal() internal {
		if (swapsPaused) return;

		// Snapshot long pay before accrual to compute the delta for the event
		uint256 longPayBefore = _cumulativeLongPayPerUnitX18;

		// Read the index first: funding accrues only while the index oracle is live.
		uint256 price = _indexPrice();
		_accrueTo(block.timestamp, price);
		if (price > 0) _cachedIndexPriceX18 = price;

		// Derive the signed funding rate delta from the long pay index change
		int256 fundingRateDelta = int256(_cumulativeLongPayPerUnitX18 - longPayBefore);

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
			_storeIndexTotals(_readIndexTotals(block.timestamp));
			// Refresh the index cached at pause time so the first accrual prices against the current index
			try IOracle(oracle).getPrice() returns (uint256 price) {
				if (price > 0) _cachedIndexPriceX18 = price;
			} catch {}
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
	function setRegistry(address newRegistry) external onlyOwner {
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
		_flushFunding(); // Flush funding at old oracle price; skipped (clock advanced) while it is down
		uint256 price = IOracle(newOracle).getPrice();
		require(price > 0, "oracle price=0");
		oracle = newOracle;
		_cachedIndexPriceX18 = price;
		// The new oracle's totals, for the first accrual on it (only used while the clock reads now)
		_storeIndexTotals(_readIndexTotals(block.timestamp));
		emit OracleChanged(newOracle);
	}

	/// @notice Sets minimum reserve thresholds to prevent reserve depletion
	/// @dev Each floor may be at most MAX_FLOOR_BPS (half) of the live reserve, so a floor never sits at
	///      or just under a reserve and blocks closes and liquidations on one side. A rescue sets the
	///      floors after resetReserves, not before.
	/// @param minBase_ Minimum base reserve (1e18 units)
	/// @param minQuote_ Minimum quote reserve (1e18 units)
	function setMinReserves(uint256 minBase_, uint256 minQuote_) external onlyOwner {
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
	/// (10%) per call to prevent instant liquidations: a target further from the mark at execution is
	/// clamped to that limit, so the call is one step of at most 10% toward the target (pass the index
	/// itself) and a trade landing first cannot make it move the mark away from the target. A trade that
	/// lands first can still revert it through the equal open interest check below, after which the
	/// owner resubmits.
	/// Only allowed while long and short open interest are equal: with a net open position, a change
	/// of depth or price changes what the net side gets back on exit, and no account pays for it.
	/// Mark is otherwise brought to the index by funding, not by resets.
	/// @param newPriceX18 Target mark price (quote per base, 1e18); clamped between the mark and the live
	///        index, then to within 10% of the current mark
	/// @param newBaseReserve New base reserve amount (1e18 units)
	function resetReserves(uint256 newPriceX18, uint256 newBaseReserve) external onlyOwner {
		require(newPriceX18 > 0, "price=0");
		require(newBaseReserve > 0, "base=0");
		require(totalLongOI == totalShortOI, "Net OI open");
		require(block.timestamp >= lastResetTimestamp + RESET_COOLDOWN, "Reset cooldown active");

		// The step only moves the mark toward the index read now, never away from it or past it: a
		// target fixed when the call was built cannot move the mark away from an index that has since
		// moved. While the index cannot be read, the mark is kept and only the depth changes.
		uint256 currentPrice = getMarkPrice();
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
		if (priceDiff > maxAllowedChange) {
			newPriceX18 = newPriceX18 > currentPrice
				? currentPrice + maxAllowedChange
				: currentPrice - maxAllowedChange;
		}

		// Calculate new quote reserve: Y = X * Price, rounded toward the current mark so the rounding
		// cannot carry the new mark past the target
		uint256 newQuoteReserve = newPriceX18 < currentPrice
			? Calculations.mulDivRoundingUp(newBaseReserve, newPriceX18, 1e18)
			: Calculations.mulDiv(newBaseReserve, newPriceX18, 1e18);
		require(newQuoteReserve > 0, "quote=0");
		// The mark the stored reserves give, not only the requested price, must be within the step
		{
			uint256 newMark = Calculations.mulDiv(newQuoteReserve, 1e18, newBaseReserve);
			require(newMark > 0, "mark price=0");
			require(
				(newMark > currentPrice ? newMark - currentPrice : currentPrice - newMark) <= maxAllowedChange,
				"mark step too large"
			);
		}
		// Deep enough for every open short to buy back (OI is balanced here, so for every long too)
		require(newBaseReserve > totalShortOI, "depth below OI");
		// And not shallower than MIN_RESET_DEPTH_OVER_OI times open interest, unless the reset keeps the
		// current depth or more (a rescue of a book already below that is not blocked)
		require(
			newBaseReserve >= reserveBase || newBaseReserve >= totalShortOI * MIN_RESET_DEPTH_OVER_OI,
			"depth too shallow"
		);
		_checkReserveBounds(newBaseReserve, newQuoteReserve);

		// Ensure new reserves meet minimum requirements
		require(minReserveBase <= newBaseReserve * MAX_FLOOR_BPS / BPS_DENOMINATOR, "base too close to min");
		require(minReserveQuote <= newQuoteReserve * MAX_FLOOR_BPS / BPS_DENOMINATOR, "quote too close to min");

		// Flush funding at current (pre-reset) mark price and refresh oracle cache
		_flushFunding();

		reserveBase = newBaseReserve;
		reserveQuote = newQuoteReserve;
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

	/// @notice Returns the current virtual base and quote reserves used for pricing.
	function getReserves() external view returns (uint256 base, uint256 quote) {
		return (reserveBase, reserveQuote);
	}

	function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}

	/// @notice Disabled: renouncing would permanently remove upgrade and repair authority
	///         (setOracle via the registry aside, resetReserves, setMinReserves, setParams).
	function renounceOwnership() public pure override {
		revert("vAMM: renounce disabled");
	}

}
