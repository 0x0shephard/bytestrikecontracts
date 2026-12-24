// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IClearingHouse} from "./Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "./Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "./Interfaces/IMarketRegistry.sol";
import {IOracle} from "./Interfaces/IOracle.sol";
import {IVAMM} from "./Interfaces/IVAMM.sol";
import {IInsuranceFund} from "./Interfaces/IInsuranceFund.sol";
import {Calculations} from "./Libraries/Calculations.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Arbitrum's precompile for the L2 block number.
interface IArbSys {
    function arbBlockNumber() external view returns (uint256);
}

/// @notice Storage layout and shared helpers of the ClearingHouse delegatecall targets
///         (ClearingHouseLogic, ClearingHouseViews, ClearingHouseFunding and ClearingHouseLiquidation).
/// @dev Storage layout MUST mirror ClearingHouse exactly (slots 11-12 are placeholders); checked by
///      script/check-storage-layout.sh.
///      Any addition/removal of storage variables in ClearingHouse must be reflected here.
abstract contract ClearingHouseLogicBase {
    // =========================================================================
    // Storage layout — must mirror ClearingHouse exactly
    // =========================================================================

    address public vault;           // slot 0
    address public marketRegistry;  // slot 1
    mapping(address => bool) public whitelistedLiquidators; // slot 2
    mapping(address => mapping(bytes32 => IClearingHouse.PositionView)) internal positions; // slot 3
    mapping(address => uint256) internal _totalReservedMargin; // slot 4
    mapping(bytes32 => IClearingHouse.MarketRiskParams) internal marketRiskParams; // slot 5
    mapping(address => bytes32[]) internal _userActiveMarkets; // slot 6
    mapping(address => mapping(bytes32 => bool)) internal _isMarketActive; // slot 7
    uint256 internal totalBadDebt; // slot 8
    mapping(bytes32 => uint256) internal totalLongOI; // slot 9
    mapping(bytes32 => uint256) internal totalShortOI; // slot 10
    // Slots 11-12 are set by ClearingHouse only; they are held here so the slots after them line up.
    address private _slot11AllowlistManager; // slot 11
    bool private _slot11AllowlistEnforced; // slot 11 (packed)
    mapping(address => bool) private _slot12AllowedTraders; // slot 12
    mapping(bytes32 => IClearingHouse.OpenInterestCaps) internal openInterestCaps; // slot 13 (read by checkOpenInterestCaps)
    mapping(bytes32 => uint256) internal _liquidationPriceBandBps; // slot 14 (set by ClearingHouseFunding.setLiquidationPriceBand, run for ClearingHouse.setLiquidationPriceBand)
    mapping(bytes32 => uint256) internal fundingSurplus; // slot 15
    mapping(address => mapping(address => uint256)) internal pendingTradeFees; // slot 16
    mapping(address => mapping(address => uint256)) internal pendingLiqPenalties; // slot 17
    mapping(bytes32 => IClearingHouse.HoldingFee) internal holdingFees; // slot 18
    mapping(bytes32 => uint256) internal holdingFeeLiveSecondsAt; // slot 19
    mapping(address => mapping(bytes32 => IClearingHouse.MarginLock)) internal marginLocks; // slot 20
    mapping(bytes32 => uint256) internal fundingPot; // slot 21
    mapping(address => mapping(bytes32 => uint256)) internal fundingClaims; // slot 22
    mapping(address => IClearingHouse.ShortfallStats) internal shortfallStats; // slot 23
    mapping(bytes32 => uint256) internal holdingFeeIndexSecondsAt; // slot 24
    mapping(address => mapping(address => mapping(address => IClearingHouse.KeeperShare))) private _deprecatedDeferredKeeperShares; // slot 25 (never read)
    mapping(address => mapping(address => uint256)) private _deprecatedDeferredKeeperTotal; // slot 26 (never read)
    mapping(address => mapping(bytes32 => uint256)) internal liquidationPenaltyOwedUnits; // slot 27
    mapping(bytes32 => uint256) internal fundingSurplusCarryX18; // slot 28
    mapping(address => mapping(address => address[])) private _deprecatedDeferredKeepers; // slot 29 (never read)
    mapping(address => mapping(address => bytes32[])) private _deprecatedClosedShareMarkets; // slot 30 (never read)
    mapping(address => uint256) internal uncoveredLeft; // slot 31
    mapping(address => mapping(bytes32 => uint256)) internal liquidationPenaltyOwedEpoch; // slot 32
    mapping(bytes32 => uint256) internal _lastLiquidationBlock; // slot 33

    uint256 internal constant BPS_DENOMINATOR = 10_000;
    /// @dev Mirrors ClearingHouse.DEFAULT_LIQUIDATION_PRICE_BAND_BPS and MIN_LIQUIDATION_BAND_BPS.
    uint256 internal constant DEFAULT_LIQUIDATION_PRICE_BAND_BPS = 500;
    uint256 internal constant MIN_LIQUIDATION_BAND_BPS = 100;
    /// @dev Most open positions one account may hold (ClearingHouseLogic._addActiveMarket).
    uint256 internal constant MAX_ACTIVE_MARKETS = 20;

    // =========================================================================
    // Errors — must match ClearingHouse custom errors exactly
    // =========================================================================

    error OracleNotSet();
    error OracleProbeOutOfGas();
    error OraclePriceZero();
    error MarketNotFound();
    error QuoteTokenValuationUnavailable();
    error QuoteOracleUnavailable();
    error InsufficientQuoteCollateral();
    error InsufficientQuoteForFee();
    error IMRBreach();
    error ImmediatelyLiquidatable();
    error AmountZero();
    error ZeroAddress();
    error ExceedsMaxGrossOI();
    error ExceedsMaxNetOI();
    error InvalidHoldingFeeRate();
    error BackingRatioLowered();
    error SurplusNotBooked();
    error TooManyActiveMarkets();
    error InvalidFeeRoute();
    error HasLiquidatablePosition();
    error LiquidationReactionWindow();

    // =========================================================================
    // Shared helpers
    // =========================================================================

    /// @dev Pays up to `amount` quote tokens from the market's insurance fund into the vault, capped
    /// at the fund's tracked balance (what payout enforces). Returns the amount the vault received
    /// (its balance delta, net of any transfer fee); 0 if the fund
    /// is unset, holds a different token or is empty. A payout that reverts (the quote token paused,
    /// or the fund's address blocked by the issuer) reverts the liquidation: the fund is senior to
    /// every balance, and treating it as empty would socialize what it holds for good.
    function _drawInsurance(IMarketRegistry.Market memory m, uint256 amount) internal returns (uint256 paid) {
        if (m.insuranceFund == address(0)) return 0;
        IInsuranceFund fund = IInsuranceFund(m.insuranceFund);
        if (fund.quoteToken() != m.quoteToken) return 0;
        uint256 tracked = fund.trackedBalance();
        // payout refuses a fund holding no tokens; capping at what it holds leaves only a failed
        // transfer to revert.
        uint256 held = IERC20(m.quoteToken).balanceOf(address(fund));
        if (held < tracked) tracked = held;
        paid = amount < tracked ? amount : tracked;
        if (paid == 0) return 0;
        // Only what the vault actually received backs the loss: a quote token with a transfer fee
        // delivers less than the payout, and the rest of the shortfall goes on down the waterfall.
        uint256 before = IERC20(m.quoteToken).balanceOf(vault);
        fund.payout(vault, paid);
        uint256 received = IERC20(m.quoteToken).balanceOf(vault) - before;
        if (received < paid) paid = received;
    }

    // Transient caches (EIP-1153), all in ClearingHouse's context. A market's quote token never
    // changes once listed (MarketRegistry sets it only in addMarket), so it can be cached for the
    // whole transaction. The settlement mark records the timestamp at which an account's position
    // in a market was last settled in this transaction (ClearingHouseFunding._settleFundingInternal).
    bytes32 private constant _QUOTE_TAG = keccak256("ClearingHouse.quoteOf");
    bytes32 private constant _SETTLED_TAG = keccak256("ClearingHouse.settledAt");
    bytes32 private constant _QUOTE_PARAMS_TAG = keccak256("ClearingHouse.quoteParams");

    /// @dev The market's quote token: from the transient cache, else from the registry. Views can
    ///      read the cache but not fill it (TSTORE is not allowed in a static call); _quoteOfCaching
    ///      fills it.
    function _quoteOf(bytes32 marketId) internal view returns (address q) {
        bytes32 slot = _slot2(_QUOTE_TAG, marketId);
        assembly ("memory-safe") {
            q := tload(slot)
        }
        if (q == address(0)) q = IMarketRegistry(marketRegistry).getMarket(marketId).quoteToken;
    }

    /// @dev _quoteOf, caching what it reads from the registry. Only in a state-changing context.
    function _quoteOfCaching(bytes32 marketId) internal returns (address q) {
        bytes32 slot = _slot2(_QUOTE_TAG, marketId);
        assembly ("memory-safe") {
            q := tload(slot)
        }
        if (q == address(0)) {
            q = IMarketRegistry(marketRegistry).getMarket(marketId).quoteToken;
            assembly ("memory-safe") {
                tstore(slot, q)
            }
        }
    }

    /// @dev Records that the account's funding, holding fee, surplus and claim in `marketId` were
    ///      settled up to the vAMM's clock at this timestamp.
    function _markSettled(address account, bytes32 marketId) internal {
        bytes32 slot = _slot2(_slot2(_SETTLED_TAG, bytes32(uint256(uint160(account)))), marketId);
        uint256 t = block.timestamp;
        assembly ("memory-safe") {
            tstore(slot, t)
        }
    }

    /// @dev True if the account's position in `marketId` was settled earlier in this transaction at
    ///      the current timestamp: nothing has accrued since (funding, the holding fee and the surplus
    ///      accrue only with time), so its pending funding, fee and surplus are zero.
    function _settledNow(address account, bytes32 marketId) internal view returns (bool) {
        bytes32 slot = _slot2(_slot2(_SETTLED_TAG, bytes32(uint256(uint160(account)))), marketId);
        uint256 t;
        assembly ("memory-safe") {
            t := tload(slot)
        }
        return t == block.timestamp;
    }

    /// @dev keccak256(a, b), hashed in the scratch space (no memory allocated).
    function _slot2(bytes32 a, bytes32 b) private pure returns (bytes32 h) {
        assembly ("memory-safe") {
            mstore(0x00, a)
            mstore(0x20, b)
            h := keccak256(0x00, 0x40)
        }
    }

    /// @dev Caches `token`'s vault configuration (base unit, haircut) and its price for the rest of the
    ///      current liquidation, which reads them many times; _clearQuoteParams ends the cache when the
    ///      liquidation returns. Neither can change within it. A price that cannot be read is not
    ///      cached (each read then goes to the oracle and fails as it would without the cache).
    ///      Returns the vault oracle, the token's oracle symbol and the price it read (0 when it
    ///      could not), so the caller's reaction window check needs no second read of them.
    function _cacheQuoteParams(address token)
        internal
        returns (address quoteOracle, string memory symbol, uint256 px)
    {
        ICollateralVault.CollateralConfig memory cfg = ICollateralVault(vault).getConfig(token);
        quoteOracle = ICollateralVault(vault).oracle();
        symbol = cfg.oracleSymbol;
        uint256 g = gasleft();
        try IOracle(quoteOracle).getPrice(symbol) returns (uint256 p) {
            px = p;
        } catch {
            _probeGas(g);
        }
        bytes32 s = _QUOTE_PARAMS_TAG;
        uint256 bu = cfg.baseUnit;
        uint256 h = cfg.haircutBps;
        assembly ("memory-safe") {
            tstore(s, token)
            tstore(add(s, 1), bu)
            tstore(add(s, 2), h)
            tstore(add(s, 3), px)
        }
    }

    function _clearQuoteParams() internal {
        bytes32 s = _QUOTE_PARAMS_TAG;
        assembly ("memory-safe") {
            tstore(s, 0)
        }
    }

    /// @dev The cached base unit, haircut and price of `token` (_cacheQuoteParams), if cached (all 0
    ///      otherwise).
    function _cachedQuote(address token) internal view returns (bool hit, uint256 bu, uint256 h, uint256 px) {
        bytes32 s = _QUOTE_PARAMS_TAG;
        address t;
        assembly ("memory-safe") {
            t := tload(s)
            bu := tload(add(s, 1))
            h := tload(add(s, 2))
            px := tload(add(s, 3))
        }
        hit = t == token && token != address(0);
        // The other slots outlive _clearQuoteParams: a miss returns nothing from them.
        if (!hit) (bu, h, px) = (0, 0, 0);
    }

    /// @dev The vault's base unit of `token` (cached during a liquidation).
    function _baseUnitOf(address token) internal view returns (uint256) {
        (bool hit, uint256 bu,,) = _cachedQuote(token);
        return hit ? bu : ICollateralVault(vault).getConfig(token).baseUnit;
    }

    /// @dev The base unit, haircut and oracle price of `token` (cached during a liquidation); the
    ///      oracle read reverts as the oracle does.
    function _quoteParams(address token) internal view returns (uint256 bu, uint256 h, uint256 px) {
        bool hit;
        (hit, bu, h, px) = _cachedQuote(token);
        if (hit && px != 0) return (bu, h, px);
        ICollateralVault.CollateralConfig memory cfg = ICollateralVault(vault).getConfig(token);
        return (cfg.baseUnit, cfg.haircutBps, IOracle(ICollateralVault(vault).oracle()).getPrice(cfg.oracleSymbol));
    }

    /// @dev The market's holding fee index brought up to now at its current rate, over the
    ///      index-weighted funding seconds the vAMM would have accrued by now
    ///      (IVAMM.currentLiveIndexSeconds).
    ///      A vAMM without the accumulator (not upgraded yet) adds nothing (_liveIndexSeconds).
    ///      While the rate is 0 the index stands (ClearingHouseFunding._accrueHoldingFee), unread.
    function _holdingFeeIndex(bytes32 marketId, address vamm) internal view returns (uint256) {
        if (holdingFees[marketId].rateBpsPerYear == 0) return holdingFees[marketId].cumulativeX18;
        (bool ok, uint256 live) = _liveIndexSeconds(vamm, true);
        uint256 at = holdingFeeIndexSecondsAt[marketId];
        return _holdingFeeGrowth(holdingFees[marketId], ok ? live : at, at);
    }

    /// @dev The vAMM's index-weighted funding seconds: IVAMM.currentLiveIndexSeconds when `current`,
    ///      else IVAMM.liveIndexSeconds. `ok` is false when the call fails or returns no word, as on a
    ///      vAMM implementation from before the accumulator: a ClearingHouse upgraded before its vAMMs
    ///      then charges no holding fee on them instead of reverting every settlement. A call that
    ///      fails because the caller gave it too little gas reverts (_probeGas).
    function _liveIndexSeconds(address vamm, bool current) internal view returns (bool ok, uint256 live) {
        uint256 g = gasleft();
        bytes memory ret;
        (ok, ret) = vamm.staticcall(
            abi.encodeWithSelector(
                current ? IVAMM.currentLiveIndexSeconds.selector : IVAMM.liveIndexSeconds.selector
            )
        );
        if (ok && ret.length >= 32) return (true, abi.decode(ret, (uint256)));
        _probeGas(g);
        return (false, 0);
    }

    /// @dev `h`'s index grown at its rate over the index-weighted seconds from `at` to `live`
    ///      (vAMM.liveIndexSeconds): the fee per unit of base, in quote value (1e18), is the rate times
    ///      the index price integrated over the live funding time.
    function _holdingFeeGrowth(IClearingHouse.HoldingFee storage h, uint256 live, uint256 at)
        internal
        view
        returns (uint256)
    {
        return live > at
            ? h.cumulativeX18 + Calculations.mulDiv(h.rateBpsPerYear * 1e14, live - at, 365 days * 1e18)
            : h.cumulativeX18;
    }

    /// @dev Holding fee a settlement charges a position up to index `feeIndex`: _holdingFeeAccrued less
    ///      the position's holding fee rounding credit (holdingFeeRoundCreditX18), which the settlement
    ///      takes off the fee first (ClearingHouseFunding._chargeHoldingFee).
    function _holdingFeeDue(IClearingHouse.PositionView storage position, uint256 feeIndex)
        internal
        view
        returns (uint256)
    {
        return _netOfFeeCredit(position, _holdingFeeAccrued(position, feeIndex));
    }

    /// @dev `gross` less the position's holding fee rounding credit, floored at zero.
    function _netOfFeeCredit(IClearingHouse.PositionView storage position, uint256 gross)
        internal
        view
        returns (uint256)
    {
        if (gross == 0) return 0;
        uint256 credit = position.holdingFeeRoundCreditX18;
        return gross > credit ? gross - credit : 0;
    }

    /// @dev Holding fee a position owes up to index `feeIndex`: its absolute size times the index's
    ///      growth since the position's snapshot, rounded up. It reads no price: the index already
    ///      integrates the index price over the live funding time (vAMM.liveIndexSeconds), so a fee
    ///      accrued before an index outage still counts during it (finding 26).
    function _holdingFeeAccrued(IClearingHouse.PositionView storage position, uint256 feeIndex)
        internal
        view
        returns (uint256)
    {
        if (feeIndex == position.lastHoldingFeeIndexX18 || position.size == 0) return 0;
        return Calculations.mulDivRoundingUp(
            uint256(position.size > 0 ? position.size : -position.size), feeIndex - position.lastHoldingFeeIndexX18, 1e18
        );
    }

    /// @dev Funding not yet settled for a position, from the vAMM's current (accrued) indices, minus
    ///      the holding fee accrued since its last settlement.
    function _pendingFunding(address account, bytes32 marketId) internal view returns (int256) {
        IClearingHouse.PositionView storage position = positions[account][marketId];
        if (position.size == 0 || _settledNow(account, marketId)) return 0;
        return _pendingFundingOf(position, marketId, IMarketRegistry(marketRegistry).getMarket(marketId));
    }

    /// @dev _pendingFunding of an open position not settled at this timestamp, for market `m` as the
    ///      caller has read it.
    function _pendingFundingOf(
        IClearingHouse.PositionView storage position,
        bytes32 marketId,
        IMarketRegistry.Market memory m
    ) internal view returns (int256) {
        return _pendingFundingRaw(position, m.vamm) - int256(_holdingFeeDue(position, _holdingFeeIndex(marketId, m.vamm)));
    }

    /// @dev Funding not yet settled for an open position on `vamm`, from its current (accrued)
    ///      indices, without the holding fee.
    function _pendingFundingRaw(IClearingHouse.PositionView storage position, address vammAddr)
        internal
        view
        returns (int256)
    {
        IVAMM vamm = IVAMM(vammAddr);
        uint256 payDelta;
        uint256 receiveDelta;
        if (position.size > 0) {
            payDelta = vamm.currentCumulativeLongPayPerUnitX18() - position.lastFundingPayIndex;
            receiveDelta = vamm.currentCumulativeLongReceivePerUnitX18() - position.lastFundingReceiveIndex;
        } else {
            payDelta = vamm.currentCumulativeShortPayPerUnitX18() - position.lastFundingPayIndex;
            receiveDelta = vamm.currentCumulativeShortReceivePerUnitX18() - position.lastFundingReceiveIndex;
        }
        uint256 absSize = uint256(position.size > 0 ? position.size : -position.size);
        return receiveDelta >= payDelta
            ? int256(Calculations.mulDiv(receiveDelta - payDelta, absSize, 1e18))
            : -int256(Calculations.mulDivRoundingUp(payDelta - receiveDelta, absSize, 1e18));
    }

    function _reservedMarginForToken(address account, address quoteToken) internal view returns (uint256 reserved) {
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i = 0; i < markets.length; i++) {
            if (_quoteOf(markets[i]) == quoteToken) reserved += positions[account][markets[i]].margin;
        }
    }

    /// @dev True when the vault's oracle returns a non-zero price for the quote token.
    function _quoteOracleLive(address quoteToken) internal view returns (bool) {
        (bool hit,,, uint256 cachedPx) = _cachedQuote(quoteToken);
        if (hit && cachedPx != 0) return true;
        ICollateralVault.CollateralConfig memory cfg = ICollateralVault(vault).getConfig(quoteToken);
        uint256 g = gasleft();
        try IOracle(ICollateralVault(vault).oracle()).getPrice(cfg.oracleSymbol) returns (uint256 priceX18) {
            return priceX18 > 0;
        } catch {
            _probeGas(g);
            return false;
        }
    }

    /// @dev Mirrors ClearingHouse.LIQUIDATION_REACTION_WINDOW.
    uint256 internal constant LIQUIDATION_REACTION_WINDOW = 30 minutes;

    /// @notice Reverts while the quote price of `quoteToken` cannot be valued (QuoteOracleUnavailable), and
    ///         for LIQUIDATION_REACTION_WINDOW after it became readable again (LiquidationReactionWindow):
    ///         after the vault oracle's post-restart sequencer grace period ends (sequencerGraceEndsAt),
    ///         and after the round that made the token's price readable again after it was stale
    ///         (priceResumedAt). addMargin and depositMargin cannot value collateral while the quote
    ///         price is unreadable, so traders need that time to top up. Liquidations wait for it, and so
    ///         does everything that adds risk while they wait: opening, increasing or flipping a
    ///         position, and removing margin.
    /// @dev Each time is probed with a low-level staticcall: a failed call or short return data (an
    ///      oracle without the function) reads as 0 (no window). A call that fails
    ///      for lack of gas reverts instead.
    function _checkReactionWindow(address quoteToken) internal view {
        if (!_quoteOracleLive(quoteToken)) revert QuoteOracleUnavailable();
        _checkReactionWindowAt(ICollateralVault(vault).oracle(), ICollateralVault(vault).getConfig(quoteToken).oracleSymbol);
    }

    /// @dev The window part of _checkReactionWindow, for a quote price already known to be readable,
    ///      with the vault oracle `quoteOracle` and the token's oracle symbol `symbol` already read.
    function _checkReactionWindowAt(address quoteOracle, string memory symbol) internal view {
        uint256 opensAt = _probeTime(quoteOracle, abi.encodeWithSignature("sequencerGraceEndsAt()"));
        uint256 resumedAt = _probeTime(
            quoteOracle, abi.encodeWithSignature("priceResumedAt(string,uint256)", symbol, LIQUIDATION_REACTION_WINDOW)
        );
        if (resumedAt > opensAt) opensAt = resumedAt;
        if (opensAt != 0 && block.timestamp < opensAt + LIQUIDATION_REACTION_WINDOW) {
            revert LiquidationReactionWindow();
        }
    }

    function _probeTime(address target, bytes memory data) internal view returns (uint256) {
        uint256 g = gasleft();
        (bool ok, bytes memory ret) = target.staticcall(data);
        if (!ok) _probeGas(g);
        return ok && ret.length >= 32 ? abi.decode(ret, (uint256)) : 0;
    }

    /// @dev Called first in the catch block of an oracle probe, with the gas left before the call. A
    ///      probe that fails because the caller gave too little gas leaves almost none of it; taking
    ///      that for an oracle outage would let a caller pick the outcome through its gas limit, so
    ///      the transaction reverts instead.
    function _probeGas(uint256 gasBefore) internal view {
        if (gasleft() < gasBefore / 2) revert OracleProbeOutOfGas();
    }

    /// @dev Value of a quote-token amount as margin: par (1e18 per whole token) less the haircut. The
    ///      quote token is the unit of account: each market's index is published in its quote token,
    ///      and notional, PnL, funding, fees, penalties and margin are all in quote-token units, so
    ///      the token's USD price does not enter its value as margin. The quote price is still read:
    ///      a balance the vault values at 0 while a whole token still has a value is dust and is
    ///      valued at 0, and a token that cannot be priced reverts.
    function _quoteValueX18(address quoteToken, uint256 amount) internal view returns (uint256) {
        return _parValueX18(quoteToken, amount, true);
    }

    /// @dev Value of credited tokens (realized profit or funding credit) as margin: the same par
    ///      value, but a credit the vault values at zero (dust after the haircut) backs no margin
    ///      instead of reverting, so a dust credit cannot block the settlement that carries it.
    function _creditValueX18(address quoteToken, uint256 amount) internal view returns (uint256) {
        return _parValueX18(quoteToken, amount, false);
    }

    function _parValueX18(address quoteToken, uint256 amount, bool strict) private view returns (uint256) {
        if (amount == 0) return 0;
        (bool hit, uint256 bu, uint256 h, uint256 px) = _cachedQuote(quoteToken);
        uint256 v;
        if (hit && px != 0) {
            // CollateralVault.getTokenValueX18, from the cached base unit, haircut and price.
            v = _haircutValue(px, amount, bu, h);
        } else {
            v = ICollateralVault(vault).getTokenValueX18(quoteToken, amount);
            ICollateralVault.CollateralConfig memory cfg = ICollateralVault(vault).getConfig(quoteToken);
            (bu, h) = (cfg.baseUnit, cfg.haircutBps);
        }
        if (v == 0) {
            if (
                strict
                    && (
                        hit && px != 0
                            ? _haircutValue(px, bu, bu, h)
                            : ICollateralVault(vault).getTokenValueX18(quoteToken, bu)
                    ) == 0
            ) {
                revert QuoteTokenValuationUnavailable();
            }
            return 0;
        }
        return Calculations.mulDiv(Calculations.mulDiv(1e18, amount, bu), BPS_DENOMINATOR - h, BPS_DENOMINATOR);
    }

    /// @dev CollateralVault.getTokenValueX18's arithmetic: price times amount over the base unit, less
    ///      the haircut.
    function _haircutValue(uint256 px, uint256 amount, uint256 bu, uint256 h) private pure returns (uint256 v) {
        v = Calculations.mulDiv(px, amount, bu);
        if (h != 0) v = Calculations.mulDiv(v, BPS_DENOMINATOR - h, BPS_DENOMINATOR);
    }

    /// @dev Fewest token units _quoteValueX18 values at `valueX18` or more. It inverts the valuation's
    ///      floored steps exactly: with the haircut h, the value of u units is at least V iff
    ///      floor(1e18 * u / baseUnit) >= ceil(V / (1 - h)), iff u >= ceil(ceil(V / (1 - h)) * baseUnit / 1e18). The valuation's floors make it superadditive,
    ///      so a balance's average rate cannot size what may leave it; this can.
    function _unitsWorth(address quoteToken, uint256 valueX18) internal view returns (uint256) {
        if (valueX18 == 0) return 0;
        (uint256 bu, uint256 h,) = _quoteParams(quoteToken);
        return Calculations.mulDivRoundingUp(
            Calculations.mulDivRoundingUp(valueX18, BPS_DENOMINATOR, BPS_DENOMINATOR - h), bu, 1e18
        );
    }

    /// @dev Token units a debit of at most `capX18` in value may move out of a balance of `available`
    ///      units, `owed` of which are penalty share units (_owedUnits) and the rest worth `net`
    ///      (_netOfOwed). The owed units never leave (counted as units), and the debit is measured on
    ///      the rest only: what stays of it is still worth net - capX18 (_unitsWorth), so the backing
    ///      the cap protects is measured on the balance left, not at the balance's average rate.
    function _capUnits(address quoteToken, uint256 capX18, uint256 available, uint256 net, uint256 owed)
        internal
        view
        returns (uint256)
    {
        if (net == 0 || available <= owed) return 0;
        available -= owed;
        uint256 keep = _unitsWorth(quoteToken, net > capX18 ? net - capX18 : 0);
        return available > keep ? available - keep : 0;
    }

    /// @dev Nominal margin a debit used that lowered the balance's value from `balanceValue` (> 0) to
    ///      `valueAfter`, rounded up: the value it removed while the balance covers the reserved margin
    ///      R, otherwise that value's share of R (removed * R / balanceValue), so the other margins
    ///      keep their backing ratio.
    function _marginUsed(uint256 balanceValue, uint256 valueAfter, uint256 reserved) internal pure returns (uint256) {
        return Calculations.mulDivRoundingUp(
            balanceValue - valueAfter, balanceValue < reserved ? reserved : balanceValue, balanceValue
        );
    }

    /// @dev margin + (V - R) when the balance value V covers the reserved margin R; otherwise each
    /// margin is backed only in the ratio V / R, so margin * V / R.
    function _capX18(uint256 margin, uint256 value, uint256 reserved) internal pure returns (uint256) {
        return value >= reserved ? margin + (value - reserved) : Calculations.mulDiv(margin, value, reserved);
    }

    function _getRiskPrice(IMarketRegistry.Market memory m) internal view returns (uint256) {
        if (!(m.oracle != address(0))) revert OracleNotSet();
        uint256 indexPrice = IOracle(m.oracle).getPrice();
        if (!(indexPrice > 0)) revert OraclePriceZero();
        return indexPrice;
    }

    // Moved from ClearingHouseLogic for size: shared by Logic and Views.

    /// @dev Token units the account still owes as penalty shares on `quoteToken`: the protocol shares
    ///      its open positions still owe (liquidationPenaltyOwedUnits), collected as far as the loss
    ///      room allows when an episode ends (from free collateral only while the position stays
    ///      open) and settled at the latest when the position closes
    ///      (ClearingHouseLiquidation._endPenaltyEpisode). They stay in the
    ///      balance until then, and every check that keeps them out of free collateral values the
    ///      balance without these units (_netOfOwed), so it reserves exactly what they take from the
    ///      balance's value when they leave, at par less the haircut of the moment.
    ///      `marketId`'s share is counted even when the position has just left the active markets.
    function _owedUnits(address account, address quoteToken, bytes32 marketId) internal view returns (uint256 owed) {
        owed = liquidationPenaltyOwedUnits[account][marketId];
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i = 0; i < markets.length; i++) {
            if (markets[i] != marketId) {
                uint256 o = liquidationPenaltyOwedUnits[account][markets[i]];
                if (o != 0 && _quoteOf(markets[i]) == quoteToken) owed += o;
            }
        }
    }

    /// @dev Units of a `balance` of `quoteToken` that a trade fee may spend: those beyond the penalty
    ///      share units the account owes on the token (_owedUnits), counted as units, so no quote
    ///      price, haircut or reserved margin can make an owed unit spendable. Losses and funding or
    ///      holding-fee debits are bounded the same way (_capUnits), withdrawals by the same unit
    ///      count (ClearingHouseViews.hasLiquidatable, mode 3).
    function _spendableUnits(address account, address quoteToken, bytes32 marketId, uint256 balance)
        internal
        view
        returns (uint256)
    {
        uint256 owed = _owedUnits(account, quoteToken, marketId);
        return balance > owed ? balance - owed : 0;
    }

    /// @dev Value of a balance of `balance` units worth `balanceValue` without the `owed` penalty share
    ///      units it holds (_owedUnits), as the balance is valued (_quoteValueX18); `balanceValue` when
    ///      nothing is owed. Not floored at the reserved margin: owed units are not spendable backing,
    ///      so a debit's cap is the paying margin's share of this value (_capX18), and one position's
    ///      debit cannot spend the units its siblings' margins hold of it.
    function _netOfOwed(address quoteToken, uint256 balance, uint256 balanceValue, uint256 owed)
        internal
        view
        returns (uint256)
    {
        if (owed == 0) return balanceValue;
        return balance > owed ? _quoteValueX18(quoteToken, balance - owed) : 0;
    }

    /// @dev Value of the account's quote-token balance and the margin reserved on that token.
    function _quoteBacking(address account, address quoteToken)
        internal
        view
        returns (uint256 value, uint256 reserved)
    {
        uint256 balance = ICollateralVault(vault).balanceOf(account, quoteToken);
        value = balance == 0 ? 0 : _quoteValueX18(quoteToken, balance);
        reserved = _reservedMarginForToken(account, quoteToken);
    }

    /// @dev Lowers a position's margin and the account's reserved margin by `amount`, floored at zero,
    ///      and spends its depositMargin lock by the margin removed (_spendMarginLock).
    function _reduceMargin(
        address account,
        bytes32 marketId,
        IClearingHouse.PositionView storage position,
        uint256 amount
    ) internal {
        uint256 cut = amount < position.margin ? amount : position.margin;
        position.margin -= cut;
        _totalReservedMargin[account] = _totalReservedMargin[account] > cut ? _totalReservedMargin[account] - cut : 0;
        _spendMarginLock(account, marketId, cut);
    }

    /// @dev Lowers the position's depositMargin lock (marginLocks) by `spent`, floored at zero, where
    ///      the position's margin fell by `spent` without its size changing: a funding, holding-fee or
    ///      funding-debt debit, a liquidation penalty cut, a surplus draw for a sibling, or a realized
    ///      loss beyond the closed slice's margin. The top-up is treated as spent first, so the lock
    ///      never keeps margin that later added collateral replaced (removeMargin subtracts it whole).
    ///      Size reductions scale the lock instead (ClearingHouseLogic._applyTrade).
    function _spendMarginLock(address account, bytes32 marketId, uint256 spent) internal {
        if (spent == 0) return;
        IClearingHouse.MarginLock storage lock = marginLocks[account][marketId];
        uint256 locked = lock.amount;
        if (locked != 0) lock.amount = locked > spent ? locked - spent : 0;
    }

    /// @dev Calculations.fitDebit on the account's shares in `token`: the largest debit of at most
    ///      `units` whose drop of the vault balance stays within `room`, and that drop. After a
    ///      socialization (index below RAY) a debit can lower the balance by one unit more than it
    ///      moves; at RAY the drop is the debit.
    function _fitDebit(address account, address token, uint256 units, uint256 room)
        internal
        view
        returns (uint256, uint256)
    {
        uint256 idx = ICollateralVault(vault).lossIndex(token);
        if (idx == 1e27) {
            uint256 u = units < room ? units : room;
            return (u, u);
        }
        return Calculations.fitDebit(ICollateralVault(vault).sharesOf(account, token), idx, units, room);
    }

    /// @dev Trade fees and liquidation penalties in token units: at par, like PnL and funding
    ///      (_pnlToQuoteUnits), rounded up, since notional is in quote-token units.
    function _notionalToQuoteUnits(uint256 notionalX18, address quoteToken) internal view returns (uint256) {
        return _pnlToQuoteUnits(notionalX18, quoteToken, true);
    }

    /// @dev A trade fee as _routeTradeFee collects it: rounded up to whole token units
    ///      (_notionalToQuoteUnits), back in 1e18 quote value.
    function _feeCollectedX18(uint256 feeX18, address quoteToken) internal view returns (uint256) {
        return Calculations.mulDiv(_notionalToQuoteUnits(feeX18, quoteToken), 1e18, _baseUnitOf(quoteToken));
    }

    function _computeUnrealizedPnL(IClearingHouse.PositionView storage position, uint256 priceX18) internal view returns (int256) {
        int256 size = position.size;
        uint256 entryPrice = position.entryPriceX18;
        if (priceX18 == 0 || size == 0 || entryPrice == 0) {
            return 0;
        }

        uint256 absSize = uint256(size > 0 ? size : -size);
        if (size > 0) {
            return (int256(priceX18) - int256(entryPrice)) * int256(absSize) / 1e18;
        } else {
            return (int256(entryPrice) - int256(priceX18)) * int256(absSize) / 1e18;
        }
    }

    /// @dev Takes up to `need` token units from margin the account's open positions in `quoteToken` hold
    ///      above both their maintenance requirement (equity net of funding debt and of pending funding
    ///      owed) and their liquidation penalty floor, lowering those margins so reserved margin stays
    ///      backed by the balance. A market whose index cannot be read keeps its margin instead of
    ///      reverting the liquidation.
    ///      `skipMarket` (the market being liquidated, or 0) is never drawn from.
    function _drawSurplusMargin(
        address account,
        address quoteToken,
        uint256 need,
        uint256 balanceLeft,
        bytes32 skipMarket
    ) internal returns (uint256 drawn) {
        (drawn,) = _drawSurplus(account, quoteToken, need, balanceLeft, skipMarket, true);
    }

    /// @dev _drawSurplusMargin, also returning the nominal margin released. Without `writes` nothing
    ///      is written: it returns what the draw would take, so a caller can see whether a draw pays
    ///      anything before it cuts a margin.
    function _drawSurplus(
        address account,
        address quoteToken,
        uint256 need,
        uint256 balanceLeft,
        bytes32 skipMarket,
        bool writes
    ) internal returns (uint256 drawn, uint256 released) {
        if (balanceLeft == 0) return (0, 0);
        if (need > balanceLeft) need = balanceLeft;
        uint256 reserved = _reservedMarginForToken(account, quoteToken);
        if (reserved == 0) return (0, 0);
        uint256 valueX18 = _quoteValueX18(quoteToken, balanceLeft);
        // A dust balance worth nothing backs no margin, so there is no value to draw.
        if (valueX18 == 0) return (0, 0);
        // A balance worth less than the reserved margin backs each margin only in that ratio.
        uint256 backedX18 = valueX18 < reserved ? valueX18 : reserved;
        // The value the whole draw takes from the balance, and the value the draws so far may take:
        // the units drawn always leave the balance worth at least valueX18 - takenX18 (_unitsWorth),
        // and the margin released for a value x is x * reserved / backed rounded up, so the margins
        // left stay backed (or keep their backing ratio) to the value-wei.
        uint256 needX18 = valueX18 - _quoteValueX18(quoteToken, balanceLeft - need);
        uint256 takenX18;
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i = 0; i < markets.length && drawn < need; i++) {
            IMarketRegistry.Market memory mkt = IMarketRegistry(marketRegistry).getMarket(markets[i]);
            if (markets[i] == skipMarket || mkt.quoteToken != quoteToken || mkt.oracle == address(0)) continue;
            IClearingHouse.PositionView storage p = positions[account][markets[i]];
            if (p.size == 0 || p.margin == 0) continue;
            uint256 riskPrice;
            uint256 g = gasleft();
            try IOracle(mkt.oracle).getPrice() returns (uint256 price) {
                riskPrice = price;
            } catch {
                _probeGas(g);
                continue;
            }
            if (riskPrice == 0) continue;
            IClearingHouse.MarketRiskParams storage rp = marketRiskParams[markets[i]];
            uint256 notional = Calculations.mulDivRoundingUp(uint256(p.size > 0 ? p.size : -p.size), riskPrice, 1e18);
            uint256 penaltyFloor = Calculations.mulDivRoundingUp(notional, rp.liquidationPenaltyBps, BPS_DENOMINATOR);
            if (rp.penaltyCap > 0 && penaltyFloor > rp.penaltyCap) penaltyFloor = rp.penaltyCap;
            if (p.margin <= penaltyFloor) continue;
            uint256 mm = Calculations.mulDivRoundingUp(notional, rp.mmrBps, BPS_DENOMINATOR);
            uint256 backedMargin = Calculations.mulDiv(p.margin, backedX18, reserved);
            int256 equity = int256(backedMargin) + _computeUnrealizedPnL(p, riskPrice) - int256(p.fundingDebt);
            // Funding it still owes (unsettled, e.g. flushed when its market was paused) is charged at its
            // next settlement, so it is not surplus either; pending credits are not counted.
            {
                int256 pending = _pendingFunding(account, markets[i]);
                if (pending < 0) equity += pending;
            }
            if (equity <= int256(mm)) continue;
            // Value that can leave: above maintenance, within the backed margin, and leaving the
            // position at least its penalty floor (taken in nominal margin below).
            // While the balance is worth less than the reserved margin (V < R) the margin released for
            // x is take = ceil(x * R / V), and the donor keeps floor((margin - take) * V' / R') of
            // backed margin, where V' / R' >= V / R (every draw keeps the ratio). take * V / R exceeds
            // x by less than V / R < 1, so its backed margin can fall by x + 1 after the floor. Drawing
            // at most equity - mm - 1 then always leaves it at or above maintenance: with x' = x - 1,
            // (margin - take') * V / R > margin * V / R - x, whose floor is at least backed - x.
            // While V >= R, take = x exactly and the margin left stays fully backed.
            uint256 x = uint256(equity - int256(mm));
            if (valueX18 < reserved) x -= 1;
            if (x > backedMargin) x = backedMargin;
            // No more than the penalty floor lets the margin release.
            uint256 xMax = Calculations.mulDiv(p.margin - penaltyFloor, backedX18, reserved);
            if (x > xMax) x = xMax;
            uint256 units;
            if (takenX18 + x >= needX18) {
                x = needX18 > takenX18 ? needX18 - takenX18 : 0;
                units = need - drawn;
            } else {
                units = balanceLeft - _unitsWorth(quoteToken, valueX18 - takenX18 - x) - drawn;
            }
            if (units == 0) continue;
            takenX18 += x;
            uint256 take = Calculations.mulDivRoundingUp(x, reserved, backedX18);
            released += take;
            drawn += units;
            if (!writes) continue;
            p.margin -= take;
            _totalReservedMargin[account] = _totalReservedMargin[account] >= take ? _totalReservedMargin[account] - take : 0;
            _spendMarginLock(account, markets[i], take);
        }
    }

    // Funding debit helpers shared by ClearingHouseLogic (trade) and ClearingHouseFunding (settlement).

    /// @dev Charges a funding debit of `debitX18` (of which `surplusX18` is the surplus share, the
    ///      last part paid) like any funding debit (_chargeFunding): the paid surplus share is booked
    ///      to fundingSurplus and the rest of what was paid goes into the market's pot; the unpaid
    ///      part is carried as funding debt with up to its size of the surplus share.
    ///      The position's funding rounding credit (what earlier debits' rounding up to whole token
    ///      units took beyond them, held in the pot) is taken off the debit first, and what this
    ///      debit's rounding takes beyond it becomes the credit (_roundingExcessX18). The surplus share
    ///      the credit covers is booked to fundingSurplus out of the pot. So repeated settlements of a
    ///      position take the round-up once in total, and no caller can charge it once per call.
    ///      The surplus share is booked in whole units; the fraction of a unit below that stays in the
    ///      pot and is carried for the market (_bookSurplus), so repeated settlements do not move a
    ///      unit of surplus into the pot each.
    function _chargeToPot(
        address account,
        bytes32 marketId,
        IClearingHouse.PositionView storage position,
        address quoteToken,
        uint256 debitX18,
        uint256 surplusX18
    ) internal {
        uint256 credit = position.fundingRoundCreditX18;
        if (credit != 0) {
            uint256 used = credit < debitX18 ? credit : debitX18;
            credit -= used;
            debitX18 -= used;
        }
        (uint256 paid, uint256 unpaidX18) = _chargeFunding(account, marketId, position, quoteToken, debitX18);
        credit += _roundingExcessX18(paid, debitX18, unpaidX18, quoteToken);
        if (credit != position.fundingRoundCreditX18) position.fundingRoundCreditX18 = credit;
        // The surplus share is the last part of the (credited) debit paid.
        uint256 payingSurplusX18 = surplusX18 < debitX18 ? surplusX18 : debitX18;
        uint256 carried = payingSurplusX18 < unpaidX18 ? payingSurplusX18 : unpaidX18;
        position.fundingDebt += unpaidX18;
        position.fundingDebtSurplus += carried;
        uint256 toSurplus = _takeSurplus(account, marketId, quoteToken, surplusX18 - carried, paid);
        if (toSurplus != 0) fundingSurplus[marketId] += toSurplus;
        if (paid > toSurplus) {
            fundingPot[marketId] += paid - toSurplus;
            emit IClearingHouse.FundingPotMoved(marketId, account, int256(paid - toSurplus), 0);
        }
    }

    /// @dev Books the surplus share worth `shareX18` of a debit that moved `paid` token units, in whole
    ///      units with the carried fraction (_bookSurplus). Returns the units to book out of what was
    ///      paid (at most `paid`); the rest is the share a funding rounding credit covered, which
    ///      comes out of the pot that holds the credit's units. Units the pot cannot give now are
    ///      carried again (fundingSurplusCarryX18) and booked by a later debit, so an empty pot
    ///      never drops a unit of surplus (finding 81).
    function _takeSurplus(address account, bytes32 marketId, address quoteToken, uint256 shareX18, uint256 paid)
        internal
        returns (uint256 toSurplus)
    {
        toSurplus = _bookSurplus(marketId, quoteToken, shareX18);
        if (toSurplus <= paid) return toSurplus;
        uint256 pot = fundingPot[marketId];
        uint256 take = toSurplus - paid;
        if (take > pot) {
            fundingSurplusCarryX18[marketId] += Calculations.mulDiv(take - pot, 1e18, _baseUnitOf(quoteToken));
            take = pot;
        }
        if (take != 0) {
            fundingPot[marketId] = pot - take;
            fundingSurplus[marketId] += take;
            emit IClearingHouse.FundingPotMoved(marketId, account, -int256(take), 0);
        }
        return paid;
    }

    /// @dev Whole token units of the market's surplus share to book for a paid share worth `shareX18`
    ///      plus the fraction of a unit earlier bookings left (fundingSurplusCarryX18); the fraction
    ///      this leaves is carried to the next booking. The carried fraction's units are in the pot:
    ///      every caller puts what it paid beyond the units booked to the surplus there.
    function _bookSurplus(bytes32 marketId, address quoteToken, uint256 shareX18) internal returns (uint256 units) {
        uint256 carry = fundingSurplusCarryX18[marketId];
        uint256 s = shareX18 + carry;
        units = _pnlToQuoteUnits(s, quoteToken, false);
        uint256 left = s - Calculations.mulDiv(units, 1e18, _baseUnitOf(quoteToken));
        if (left != carry) fundingSurplusCarryX18[marketId] = left;
    }

    /// @dev Debits up to `debitX18` of funding (converted at the fixed PnL rate, rounded up) from the
    /// account's vault balance, but never more than the paying position's margin's share of the
    /// balance without the penalty share units still owed on the quote token (_capX18 of its margin
    /// on that value, _netOfOwed, not floored at the reserved margin): its margin plus the free
    /// collateral when that value covers the reserved margin, else margin * value / reserved. So one
    /// position's funding never takes the collateral that backs the account's other positions, nor
    /// an owed share's units, nor the unowed units the other margins' shares hold, which their own
    /// voluntary exits need. The cap bounds what the unowed part of the balance keeps, measured as
    /// the vault values it (_capUnits). The paying margin is cut by the nominal margin the value the
    /// debit removed used (_marginUsed, on the balance's value before and after). A debit the cap
    /// bounds while the margin's own share is what binds (nothing is owed, or the balance without
    /// the owed units still covers the reserved margin) has spent everything backing the margin and
    /// uses the whole margin; it is charged again on the backing it left until it pays nothing
    /// more, so the valuation's rounding leaves no unit that a later settlement could still pay:
    /// one settlement is final. A debit bound instead by the owed units (they leave the rest worth
    /// less than the reserved margin) uses only the margin of the value it removed, pays once, and
    /// leaves the rest as funding debt: the margin and its depositMargin lock are not wiped for a
    /// debit that took a few units. It pays once per timestamp (position.sharedDebitAt): no retry
    /// or later settlement in the block pays more of it, only a trade reducing the position does. The drop is what the vault's share rounding takes, which after
    /// a socialization can be one unit more than the debit; the cap bounds the drop (_fitDebit).
    /// Returns the token units debited and the value left unpaid, which the caller carries as
    /// funding debt.
    function _chargeFunding(
        address account,
        bytes32 marketId,
        IClearingHouse.PositionView storage position,
        address quoteToken,
        uint256 debitX18
    ) internal returns (uint256 paid, uint256 unpaidX18) {
        unpaidX18 = debitX18;
        while (unpaidX18 != 0) {
            (uint256 available, uint256 balanceValue, uint256 value, uint256 reserved, uint256 owed) =
                _debitBacking(account, quoteToken, marketId, true);
            uint256 units = _pnlToQuoteUnits(unpaidX18, quoteToken, true);
            // The cap bounds the balance drop, not the units moved: after a socialization the vault
            // burns shares rounded up, and the drop can be one unit more than the debit (_fitDebit).
            (uint256 p,) = _fitDebit(
                account,
                quoteToken,
                units,
                _capUnits(quoteToken, _capX18(position.margin, value, reserved), available, value, owed)
            );
            if (p == 0) break;
            bool capped = p < units;
            bool shared = owed != 0 && value < reserved;
            // A debit the owed units bind pays once per settlement: once one has paid at this
            // timestamp, a later charge of the rest (a retry, or another settlement in the block)
            // pays nothing more, so the settlement is final and its retry stops (finding 61).
            if (shared && capped) {
                if (position.sharedDebitAt == block.timestamp) break;
                position.sharedDebitAt = block.timestamp;
            }
            uint256 pX18 = capped ? Calculations.mulDiv(p, 1e18, _baseUnitOf(quoteToken)) : unpaidX18;
            ICollateralVault(vault).settlePnL(account, quoteToken, -int256(p));
            _reduceMargin(
                account,
                marketId,
                position,
                capped && !shared
                    ? position.margin
                    : _marginUsed(balanceValue, _balanceValue(account, quoteToken), reserved)
            );
            paid += p;
            unpaidX18 -= pX18;
            if (!capped || shared) break;
        }
    }

    /// @dev Value of the account's `quoteToken` balance without the `owed` penalty share units
    ///      (_netOfOwed).
    function _unowedValue(address account, address quoteToken, uint256 owed) internal view returns (uint256) {
        uint256 bal = ICollateralVault(vault).balanceOf(account, quoteToken);
        return bal <= owed ? 0 : _quoteValueX18(quoteToken, bal - owed);
    }

    /// @dev Value (1e18) by which the `paid` token units a debit of `debitX18` took exceed the part of
    ///      it they settled (`debitX18` less `unpaidX18`): the rounding up to whole token units, under
    ///      one unit; zero when nothing was paid or the debit was capped.
    function _roundingExcessX18(uint256 paid, uint256 debitX18, uint256 unpaidX18, address quoteToken)
        internal
        view
        returns (uint256)
    {
        if (paid == 0) return 0;
        uint256 paidX18 = Calculations.mulDiv(paid, 1e18, _baseUnitOf(quoteToken));
        uint256 settledX18 = debitX18 - unpaidX18;
        return paidX18 > settledX18 ? paidX18 - settledX18 : 0;
    }

    /// @dev The account's quote-token balance, its value (_quoteValueX18), the value a debit may
    ///      spend (the balance without the owed penalty share units when `netOwed`, _netOfOwed; the
    ///      whole value otherwise), the reserved margin and the owed units (0 without `netOwed`),
    ///      read before the debit.
    function _debitBacking(address account, address quoteToken, bytes32 marketId, bool netOwed)
        internal
        view
        returns (uint256 available, uint256 balanceValue, uint256 value, uint256 reserved, uint256 owed)
    {
        available = ICollateralVault(vault).balanceOf(account, quoteToken);
        balanceValue = available == 0 ? 0 : _quoteValueX18(quoteToken, available);
        reserved = _reservedMarginForToken(account, quoteToken);
        if (netOwed) owed = _owedUnits(account, quoteToken, marketId);
        value = _netOfOwed(quoteToken, available, balanceValue, owed);
    }

    /// @dev Value of the account's balance in `quoteToken` now (after a debit).
    function _balanceValue(address account, address quoteToken) internal view returns (uint256) {
        return _quoteValueX18(quoteToken, ICollateralVault(vault).balanceOf(account, quoteToken));
    }

    /// @dev Credits `units` to the account's vault balance and returns what the balance grew by. After
    ///      a socialization (index below RAY) the vault mints the credit's shares rounded down, so the
    ///      balance can grow by one unit less than the credit; margin reserved for a credit is the
    ///      value of that growth, so it never exceeds what the balance gained.
    function _credit(address account, address quoteToken, uint256 units) internal returns (uint256) {
        if (units == 0) return 0;
        uint256 before = ICollateralVault(vault).balanceOf(account, quoteToken);
        ICollateralVault(vault).settlePnL(account, quoteToken, int256(units));
        return ICollateralVault(vault).balanceOf(account, quoteToken) - before;
    }

    /// @dev Converts realized PnL or funding (1e18 quote value) to quote-token units at a fixed
    /// rate of one whole token (`baseUnit`, i.e. 10**decimals) per 1e18 of quote value, independent
    /// of the live quote-token oracle. Profits round down, losses round up.
    /// Fees and penalties are converted at the same rate (_notionalToQuoteUnits), and margin is
    /// valued at it less the haircut (_quoteValueX18).
    function _pnlToQuoteUnits(uint256 amountX18, address quoteToken, bool roundUp) internal view returns (uint256) {
        if (amountX18 == 0) return 0;
        uint256 baseUnit = _baseUnitOf(quoteToken);
        return roundUp
            ? Calculations.mulDivRoundingUp(amountX18, baseUnit, 1e18)
            : Calculations.mulDiv(amountX18, baseUnit, 1e18);
    }

    // Shared by ClearingHouseViews and ClearingHouseLiquidation.

    /// @notice Largest base size a close can trade from the current vAMM reserves with its average
    ///         fill no worse than index * (1 - d) closing a long, or index * (1 + d) closing a short.
    /// @dev ClearingHouseLiquidation._liquidationFill passes d = mmrBps - liquidationPenaltyBps, so a
    ///      position at the maintenance edge always keeps enough margin for its loss and the penalty.
    ///      (A voluntary reduction through a reserve floor is bounded by where it leaves the mark
    ///      instead, ClearingHouseViews._maxBandMarkBase.) Constant product with no swap fee (the vAMM
    ///      fee is fixed at 0): selling dx fills at y / (x + dx), buying dx at y / (x - dx). The size
    ///      allows for the vAMM's rounding of the quote, so the executed quote itself meets the bound.
    function _maxBandFillBase(IVAMM vamm, uint256 d, bool closingLong, uint256 indexPriceX18)
        internal
        view
        returns (uint256)
    {
        (uint256 x, uint256 y) = vamm.getReserves();
        // `edge` is the base reserve at which the unrounded average fill meets the bound price.
        uint256 boundPx;
        uint256 edge;
        uint256 maxBase;
        if (closingLong) {
            boundPx = Calculations.mulDivRoundingUp(indexPriceX18, BPS_DENOMINATOR - d, BPS_DENOMINATOR);
            edge = Calculations.mulDiv(y, 1e18, boundPx);
            maxBase = edge > x ? edge - x : 0;
        } else {
            boundPx = Calculations.mulDiv(indexPriceX18, BPS_DENOMINATOR + d, BPS_DENOMINATOR);
            edge = Calculations.mulDivRoundingUp(y, 1e18, boundPx);
            maxBase = x > edge ? x - edge : 0;
        }
        if (maxBase == 0) return 0;
        // The vAMM rounds the quote against the trader (a sale's output down, a purchase's input up),
        // and the bound in quote is rounded the other way, so the size is cut by enough base to gain
        // two quote wei on the bound: stepping the reserve k wei back from the edge gains
        // k * boundPx / 1e18 per unit of the remaining size, and k = ceil(8e18 * edge / (boundPx * maxBase))
        // + 1 gains 2 * (edge + k) / (maxBase - k) while k <= maxBase / 2 and k <= edge. A size too
        // small to give that up is dust and is not filled.
        uint256 k = Calculations.mulDivRoundingUp(8e18, edge, boundPx * maxBase) + 1;
        if (k > maxBase / 2 || k > edge) return 0;
        return maxBase - k;
    }


    /// @dev Effective liquidation price band of a market (ClearingHouse.liquidationPriceBandBps).
    function _bandBps(bytes32 marketId) internal view returns (uint256) {
        uint256 band = _liquidationPriceBandBps[marketId];
        if (band == 0) band = DEFAULT_LIQUIDATION_PRICE_BAND_BPS;
        IClearingHouse.MarketRiskParams storage rp = marketRiskParams[marketId];
        uint256 maxBand = rp.mmrBps > rp.liquidationPenaltyBps ? rp.mmrBps - rp.liquidationPenaltyBps : 0;
        return band < maxBand ? band : maxBand;
    }

    /// @dev The pending trade-fee and penalty ledgers of `feeRouter` in `token`, cut to the router's
    ///      live vault balance less `excluded` (units just credited to it and not booked yet) when a
    ///      socialized shortfall (CollateralVault.socializeLoss) has cut that balance below their sum:
    ///      both are scaled by live / (tradeFees + liqPenalties), so the cut falls on each ledger pro
    ///      rata and the two results sum to the live balance. `cut` is true when they were scaled.
    ///      The router's vault balance holds exactly its two ledgers, and between two bookings only a
    ///      cut moves it, in proportion. Every booking brings the ledgers up to date first
    ///      (_bookPending), so a cut is charged only to the ledgers present when it happened, never to
    ///      a fee booked after it, and the router's different splits move no value between the
    ///      insurance fund and the treasury.
    function _livePending(address feeRouter, address token, uint256 excluded)
        internal
        view
        returns (uint256 tradeFees, uint256 liqPenalties, bool cut)
    {
        tradeFees = pendingTradeFees[feeRouter][token];
        liqPenalties = pendingLiqPenalties[feeRouter][token];
        uint256 total = tradeFees + liqPenalties;
        if (total == 0) return (0, 0, false);
        uint256 live = ICollateralVault(vault).balanceOf(feeRouter, token);
        live = live > excluded ? live - excluded : 0;
        if (total <= live) return (tradeFees, liqPenalties, false);
        tradeFees = Calculations.mulDiv(tradeFees, live, total);
        return (tradeFees, live - tradeFees, true);
    }

    /// @dev _livePending, writing the scaled ledgers back.
    function _syncPending(address feeRouter, address token, uint256 excluded) internal {
        (uint256 tradeFees, uint256 liqPenalties, bool cut) = _livePending(feeRouter, token, excluded);
        if (cut) {
            pendingTradeFees[feeRouter][token] = tradeFees;
            pendingLiqPenalties[feeRouter][token] = liqPenalties;
        }
    }

    /// @dev The chain's block number for the same-block trade guards: on Arbitrum (One and Sepolia)
    ///      the L2 block number (ArbSys.arbBlockNumber), as block.number there is an estimate of the
    ///      L1 block that many L2 blocks share; block.number elsewhere.
    function _blockNumber() internal view returns (uint256) {
        if (block.chainid == 42161 || block.chainid == 421614) return IArbSys(address(100)).arbBlockNumber();
        return block.number;
    }

    /// @dev Drops the position's owed penalty share units when they were booked before a wipe-out of
    ///      the quote token's book: the balance they were held in is gone, and they may not claim the
    ///      balance of the new epoch. An epoch the vault started without a wipe-out (a socialization
    ///      that took the index below MIN_INDEX, whose balances carry over) is an ordinary loss cut,
    ///      which leaves owed units as they are, as a cut within an epoch does: the units are kept and
    ///      stamped with the current epoch (_owedLive).
    function _voidStaleOwed(address account, bytes32 marketId) internal {
        if (liquidationPenaltyOwedUnits[account][marketId] == 0) return;
        address quote = _quoteOfCaching(marketId);
        uint256 current = ICollateralVault(vault).lossEpoch(quote);
        if (liquidationPenaltyOwedEpoch[account][marketId] == current) return;
        if (_owedLive(account, marketId, quote) == 0) liquidationPenaltyOwedUnits[account][marketId] = 0;
        else liquidationPenaltyOwedEpoch[account][marketId] = current;
    }

    /// @dev The position's owed penalty share units as _voidStaleOwed leaves them: 0 if an epoch of
    ///      the quote token that started at or after their booking ended in a wipe-out
    ///      (CollateralVault.epochCarry 0), else the units booked.
    function _owedLive(address account, bytes32 marketId, address quote) internal view returns (uint256 owed) {
        owed = liquidationPenaltyOwedUnits[account][marketId];
        if (owed == 0) return 0;
        uint256 current = ICollateralVault(vault).lossEpoch(quote);
        for (uint256 e = liquidationPenaltyOwedEpoch[account][marketId]; e < current; e++) {
            if (ICollateralVault(vault).epochCarry(quote, e) == 0) return 0;
        }
    }

    /// @dev The quote token's loss index and, below RAY, `router`'s vault shares, read before a
    ///      credit to it (_creditedUnits).
    function _sharesBefore(address router, address token) internal view returns (uint256 idx, uint256 sh) {
        idx = ICollateralVault(vault).lossIndex(token);
        if (idx != 1e27) sh = ICollateralVault(vault).sharesOf(router, token);
    }

    /// @dev Units of a credit of `units` to `router` that the router can withdraw again, given its
    ///      shares `sh` before the credit at index `idx` (_sharesBefore): `units` at the full index;
    ///      below it, the shares minted (rounded down by the vault) at the index rounded down, so a
    ///      push or booking of them never burns more shares than the credit minted (CollateralVault
    ///      burns rounded up) and no ledger holds a unit the balance did not gain.
    function _creditedUnits(address router, address token, uint256 idx, uint256 sh, uint256 units)
        internal
        view
        returns (uint256)
    {
        if (idx == 1e27) return units;
        uint256 got = Calculations.mulDiv(ICollateralVault(vault).sharesOf(router, token) - sh, idx, 1e27);
        return got < units ? got : units;
    }

    /// @dev Books `amount` units, already credited to `feeRouter`'s vault balance, on its penalty
    ///      (`isLiquidationPenalty`) or trade-fee ledger. When the other ledger holds anything, both
    ///      are first scaled to the balance as it was before the credit (_syncPending), so a cut made
    ///      since the last booking stays with the ledgers it cut. With the other ledger empty this is
    ///      not needed: a single ledger is always swept or rerouted at the whole live balance.
    function _bookPending(address feeRouter, address token, uint256 amount, bool isLiquidationPenalty) internal {
        if (amount == 0) return;
        mapping(address => mapping(address => uint256)) storage ledger =
            isLiquidationPenalty ? pendingLiqPenalties : pendingTradeFees;
        mapping(address => mapping(address => uint256)) storage other =
            isLiquidationPenalty ? pendingTradeFees : pendingLiqPenalties;
        if (other[feeRouter][token] != 0) _syncPending(feeRouter, token, amount);
        ledger[feeRouter][token] += amount;
    }

    /// @dev Value of the account's balance in `quoteToken` without the penalty share units it still
    ///      owes on the token (_owedUnits), above the margin reserved on it
    ///      (ClearingHouseViews.unowedFreeValue).
    function _unowedFreeValue(address account, address quoteToken, bytes32 marketId) internal view returns (uint256) {
        uint256 balance = ICollateralVault(vault).balanceOf(account, quoteToken);
        uint256 owed = _owedUnits(account, quoteToken, marketId);
        if (balance <= owed) return 0;
        uint256 value = _quoteValueX18(quoteToken, balance - owed);
        uint256 reserved = _reservedMarginForToken(account, quoteToken);
        return value > reserved ? value - reserved : 0;
    }
}
