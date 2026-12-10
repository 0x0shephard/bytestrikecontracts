// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IClearingHouse} from "./Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "./Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "./Interfaces/IMarketRegistry.sol";
import {IVAMM} from "./Interfaces/IVAMM.sol";
import {IOracle} from "./Interfaces/IOracle.sol";
import {IInsuranceFund} from "./Interfaces/IInsuranceFund.sol";
import {IFeeRouter} from "./Interfaces/IFeeRouter.sol";
import {Calculations} from "./Libraries/Calculations.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ClearingHouseLogicBase} from "./ClearingHouseLogicBase.sol";
import {ClearingHouseViews} from "./ClearingHouseViews.sol";

interface IClearingHouseSelfCalls {
    function endPenaltyEpisode(address account, bytes32 marketId, uint256 kind) external;
}

/// @notice Logic contract for ClearingHouse heavy functions, called via delegatecall.
/// @dev Storage layout comes from ClearingHouseLogicBase and MUST mirror ClearingHouse exactly.
///      Selectors not implemented here (views moved out for size) are forwarded by the fallback to
///      ClearingHouseViews, which runs in the same storage context.
contract ClearingHouseLogic is ClearingHouseLogicBase {
    using Calculations for uint256;

    /// @dev ClearingHouseViews instance deployed with this contract; the fallback delegates to it.
    address private immutable _views;

    constructor() {
        _views = address(new ClearingHouseViews());
    }

    /// @dev Forwards the functions that live in ClearingHouseViews (the views, the admin setters,
    ///      fillOpen, sweepFundingSurplus, removeMargin and the liquidation steps other than
    ///      checkLiquidationWindow). Reached only through ClearingHouse's delegatecall, so the second
    ///      delegatecall keeps ClearingHouse's storage, msg.sender and address(this).
    fallback() external {
        address target = _views;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            calldatacopy(ptr, 0, calldatasize())
            let ok := delegatecall(gas(), target, ptr, calldatasize(), 0, 0)
            returndatacopy(ptr, 0, returndatasize())
            if iszero(ok) { revert(ptr, returndatasize()) }
            return(ptr, returndatasize())
        }
    }

    // =========================================================================
    // Constants
    // =========================================================================

    /// @dev Highest holding fee rate: 100% of notional per year.
    uint256 private constant MAX_HOLDING_FEE_BPS_PER_YEAR = 10_000;
    /// @dev Mirrors ClearingHouse.LIQUIDATION_REACTION_WINDOW.
    uint256 private constant LIQUIDATION_REACTION_WINDOW = 30 minutes;

    error LiquidationReactionWindow();

    // =========================================================================
    // Events — signatures must match IClearingHouse exactly so that events
    // emitted via delegatecall are decodable from the ClearingHouse ABI.
    // =========================================================================

    event TradeExecuted(
        address indexed user,
        bytes32 indexed marketId,
        int256 baseDelta,
        int256 quoteDelta,
        uint256 executionPrice,
        int256 newSize,
        uint256 newMargin,
        int256 realizedPnL,
        uint256 fee
    );
    event FundingSettled(bytes32 indexed marketId, address indexed account, int256 fundingPayment);
    event HoldingFeeRateSet(bytes32 indexed marketId, uint256 rateBpsPerYear);

    // =========================================================================
    // External entry points (delegatecall targets from ClearingHouse)
    // =========================================================================

    function applyTrade(
        address account,
        bytes32 marketId,
        int256 baseDelta,
        int256 quoteDelta,
        bool isLiquidation,
        uint256 closeQuote
    ) external {
        _applyTrade(account, marketId, baseDelta, quoteDelta, isLiquidation, closeQuote);
    }

    /// @notice Sets a market's holding fee rate, in bps of notional per year.
    /// @dev Delegatecall target of ClearingHouse.setHoldingFeeRate (owner only). The market's funding
    ///      clock is first brought up to now as a settlement does (accrued while funding can be settled,
    ///      skipped while the market is paused or an oracle is down) and the old rate accrued over it,
    ///      so a change applies from this moment on and charges no paused or outage time.
    function setHoldingFeeRate(bytes32 marketId, uint256 rateBpsPerYear) external {
        if (rateBpsPerYear > MAX_HOLDING_FEE_BPS_PER_YEAR) revert InvalidHoldingFeeRate();
        _settleFundingInternal(marketId, address(0));
        holdingFees[marketId].rateBpsPerYear = rateBpsPerYear;
        emit HoldingFeeRateSet(marketId, rateBpsPerYear);
    }

    /// @notice Reverts while liquidations of positions on `quoteToken` wait for traders to top up:
    ///         until LIQUIDATION_REACTION_WINDOW after the vault oracle's post-restart sequencer grace
    ///         period ends (sequencerGraceEndsAt), and after the round that made the token's price
    ///         readable again after it was stale (priceResumedAt). addMargin and depositMargin cannot
    ///         value collateral while the quote price is unreadable, so they need that time first.
    /// @dev Delegatecall target of ClearingHouse.liquidate. Each time is probed with a low-level
    ///      staticcall: a failed call or short return data (an oracle without the function) reads as
    ///      0, which leaves liquidation open. A call that fails for lack of gas reverts instead.
    function checkLiquidationWindow(address quoteToken) external view {
        address quoteOracle = ICollateralVault(vault).oracle();
        uint256 opensAt = _probeTime(quoteOracle, abi.encodeWithSignature("sequencerGraceEndsAt()"));
        uint256 resumedAt = _probeTime(
            quoteOracle,
            abi.encodeWithSignature(
                "priceResumedAt(string,uint256)",
                ICollateralVault(vault).getConfig(quoteToken).oracleSymbol,
                LIQUIDATION_REACTION_WINDOW
            )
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

    function settleFundingInternal(bytes32 marketId, address account) external {
        _settleFundingInternal(marketId, account);
    }

    /// @notice Settles funding for `account` in its active markets and in `marketId` (skipped when 0).
    /// @dev `mode` 0 (withdraw, openPosition) settles every market and ends the penalty episode of
    ///      every settled position that is no longer liquidatable; 1 (closePosition, addMargin,
    ///      depositMargin, liquidate) and 2 (settleFunding) settle only the markets sharing
    ///      `marketId`'s quote token, so markets on other quote tokens cannot block a close or
    ///      liquidation, and end only `marketId`'s episode. Markets left carrying funding debt are
    ///      settled again afterwards with the free collateral left at the end. A credit in another
    ///      market is reserved as that market's margin and does not pay the debt (finding 61).
    ///      Ending an episode collects or forgives the protocol's owed share, which funding debits
    ///      leave free until then. In modes 0 and 1 the two steps feed each other: collateral a
    ///      collected or forgiven share frees can pay a debt, and a paid debt can make a position
    ///      healthy, whose episode must then end. They are repeated until a round ends no episode and
    ///      pays no debt (a further round needs an episode ended or a debt paid in the round before,
    ///      bounded by the active markets), so no healthy position the mode covers is left with its
    ///      episode open. A public settlement (mode 2) must change nothing
    ///      ClearingHouseViews.settledMargin does not replay: one retry, no episode ended before it.
    ///      It always resets a healthy `marketId`'s running penalty total (the view never reads it),
    ///      but settles the owed share only once no market on the quote token carries funding debt,
    ///      and only from free collateral alone (ClearingHouse._endPenaltyEpisode, `kind` 1 or 2):
    ///      forgiving a share then frees nothing a debt could use, and no margin is drawn. Otherwise
    ///      the share waits for the account's next action. One settlement is final: a second one in
    ///      the same block changes nothing.
    function settleAccountFunding(address account, bytes32 marketId, uint256 mode) external {
        address quote;
        if (mode != 0) quote = IMarketRegistry(marketRegistry).getMarket(marketId).quoteToken;
        bytes32[] memory markets = _userActiveMarkets[account];
        uint256 n = markets.length;
        bool[] memory settled = new bool[](n);
        for (uint256 i = 0; i < n; i++) {
            if (mode == 0 || IMarketRegistry(marketRegistry).getMarket(markets[i]).quoteToken == quote) {
                _settleFundingInternal(markets[i], account);
                settled[i] = true;
            }
        }
        if (marketId != bytes32(0) && !_isMarketActive[account][marketId]) {
            _settleFundingInternal(marketId, account);
        }
        bool debt;
        // Round 0 and each round that ends an owed share can change state (at most n + 1 rounds);
        // one more round then ends every episode the last debt payment cured.
        for (uint256 round = 0; round <= n + 1; round++) {
            // A position that is no longer liquidatable ends its penalty episode before the account
            // trades or withdraws (every settled market) or closes it (marketId), so the protocol's
            // owed share is collected. A liquidation's own market is still liquidatable, and its
            // siblings are left as they are.
            bool changed;
            for (uint256 i = 0; i < n; i++) {
                if (
                    settled[i] && (mode == 0 || (mode == 1 && markets[i] == marketId))
                        && _endPenaltyEpisodeIfOpen(account, markets[i], 0)
                ) changed = true;
            }
            debt = false;
            for (uint256 i = 0; i < n; i++) {
                IClearingHouse.PositionView storage p = positions[account][markets[i]];
                uint256 d = p.fundingDebt;
                if (settled[i] && d != 0) {
                    _settleFundingInternal(markets[i], account);
                    if (p.fundingDebt < d) changed = true;
                    if (p.fundingDebt != 0) debt = true;
                }
            }
            if (!changed || mode == 2) break;
        }
        if (mode == 2 && _isMarketActive[account][marketId]) _endPenaltyEpisodeIfOpen(account, marketId, debt ? 2 : 1);
    }

    /// @dev ClearingHouse.endPenaltyEpisode (a self-call) for a position in a penalty episode
    ///      (anything charged or owed). True if the episode's owed share was settled.
    function _endPenaltyEpisodeIfOpen(address account, bytes32 marketId, uint256 kind) internal returns (bool) {
        IClearingHouse.PositionView storage position = positions[account][marketId];
        uint256 owed = position.liquidationPenaltyOwed;
        if (position.liquidationPenaltyCharged != 0 || owed != 0) {
            IClearingHouseSelfCalls(address(this)).endPenaltyEpisode(account, marketId, kind);
        }
        return owed != 0 && position.liquidationPenaltyOwed == 0;
    }

    /// @dev Brings the market's holding fee index up to the vAMM's funding clock: the current rate is
    ///      accrued over the seconds funding has accrued since the last call (vAMM.liveFundingSeconds),
    ///      so time funding skips (market paused, quote or index oracle down, gaps past the 1 hour
    ///      cap) is never charged, and the live time a pause or other vAMM flush accrued before it
    ///      is. Call after the vAMM's clock was moved. Returns the index.
    function _accrueHoldingFee(bytes32 marketId, address vamm) internal returns (uint256) {
        IClearingHouse.HoldingFee storage h = holdingFees[marketId];
        uint256 live = IVAMM(vamm).liveFundingSeconds();
        uint256 at = holdingFeeLiveSecondsAt[marketId];
        if (live > at) h.cumulativeX18 += h.rateBpsPerYear * 1e14 * (live - at) / 365 days;
        holdingFeeLiveSecondsAt[marketId] = live;
        h.updatedAt = block.timestamp;
        return h.cumulativeX18;
    }

    /// @dev Charges a position's holding fee like a funding debit: paid up to its margin plus the free
    ///      collateral, the units debited credited to the market's fee router (booked for sweepFees)
    ///      or, without a router, to the funding surplus for the insurance fund. The unpaid part is carried
    ///      as funding debt with a surplus share, so once paid it goes to the insurance fund.
    function _chargeHoldingFee(
        address account,
        bytes32 marketId,
        IClearingHouse.PositionView storage position,
        IMarketRegistry.Market memory m,
        uint256 feeX18
    ) internal {
        // The fee's destination is credited the token units the payer was debited (rounded up, and
        // clamped to its balance), so no unit leaves the payer without reaching the destination.
        (uint256 units, uint256 unpaidX18) = _chargeFunding(account, marketId, position, m.quoteToken, feeX18);
        position.fundingDebt += unpaidX18;
        position.fundingDebtSurplus += unpaidX18;
        if (units == 0) return;
        if (m.feeRouter == address(0)) {
            fundingSurplus[marketId] += units;
        } else {
            ICollateralVault(vault).settlePnL(m.feeRouter, m.quoteToken, int256(units));
            pendingTradeFees[m.feeRouter][m.quoteToken] += units;
        }
    }


    // =========================================================================
    // Core logic (moved from ClearingHouse)
    // =========================================================================

    /// @param closeQuote For a flip filled as two swaps, the quote of the swap that closed the old
    ///        position (0 otherwise): the closed size is realized at its price and the new position
    ///        entered at the price of the rest of the quote.
    function _applyTrade(
        address account,
        bytes32 marketId,
        int256 baseDelta,
        int256 quoteDelta,
        bool isLiquidation,
        uint256 closeQuote
    ) internal {
        IClearingHouse.PositionView storage position = positions[account][marketId];
        int256 s0 = position.size;
        int256 s1 = s0 + baseDelta;
        uint256 absBaseDelta = uint256(baseDelta >= 0 ? baseDelta : -baseDelta);
        uint256 absS0 = uint256(s0 >= 0 ? s0 : -s0);
        uint256 absS1 = uint256(s1 >= 0 ? s1 : -s1);
        uint256 absQuote = uint256(quoteDelta >= 0 ? quoteDelta : -quoteDelta);
        uint256 tradeFee = 0;

        uint256 execPxX18 = Calculations.mulDiv(absQuote, 1e18, absBaseDelta);

        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        IClearingHouse.MarketRiskParams memory rp = marketRiskParams[marketId];

        int256 realized = 0;
        if (s0 == 0) {
            position.entryPriceX18 = execPxX18;
        } else if ((s0 > 0 && baseDelta > 0) || (s0 < 0 && baseDelta < 0)) {
            uint256 oldNotional = absS0 * position.entryPriceX18;
            uint256 newNotional = oldNotional + (absBaseDelta * execPxX18);
            // Rounded against the trader (up for a long, down for a short): each averaging step
            // drops a fraction of a value-wei per unit of size, and rounded the trader's way those
            // fractions would accumulate into PnL the curve never paid (with an 18-decimal quote
            // token, liabilities without tokens). The slice losses reserved at open can then fall
            // short of the averaged position's loss by under one value-wei per unit, which the
            // margin checks' rounding already tolerates.
            position.entryPriceX18 = s0 > 0 ? (newNotional + absS1 - 1) / absS1 : newNotional / absS1;
        } else {
            uint256 reduceAmt = absBaseDelta <= absS0 ? absBaseDelta : absS0;
            bool flips = (s0 > 0 && s1 < 0) || (s0 < 0 && s1 > 0);
            // A flip filled as two swaps prices each leg at its own fill.
            uint256 closePxX18 = flips && closeQuote != 0 ? Calculations.mulDiv(closeQuote, 1e18, absS0) : execPxX18;
            if (s0 > 0) {
                realized = (int256(closePxX18) - int256(position.entryPriceX18)) * int256(reduceAmt) / 1e18;
            } else {
                realized = (int256(position.entryPriceX18) - int256(closePxX18)) * int256(reduceAmt) / 1e18;
            }
            // The entry and close prices are each rounded by under one value-wei per unit of base
            // (some in the trader's favour), and the division above truncates toward zero. Realized
            // PnL is lowered by that bound so the trader is never booked more than the curve's quote
            // amounts give; with an 18-decimal quote token nothing later absorbs the error, and it
            // would accrue as liabilities without tokens.
            realized -= int256(2 * ((reduceAmt + 1e18 - 1) / 1e18) + 1);

            if (absS1 == 0) {
                position.entryPriceX18 = 0;
            } else if (flips) {
                position.entryPriceX18 =
                    closeQuote != 0 ? Calculations.mulDiv(absQuote - closeQuote, 1e18, absS1) : execPxX18;
            }
        }

        // A voluntary trade's realized loss is paid only up to the position's margin plus the account's
        // free collateral, the same cap as a funding debit, so it never takes the collateral that backs
        // the account's other positions; a larger loss reverts. The free collateral is net of the
        // protocol penalty shares still owed on the quote token, which stay free until their episode
        // ends. Taken before the position changes (a full close drops the market from the reserved
        // total, which would count its margin twice). The cap bounds what the balance keeps
        // (_capUnits), as in _chargeFunding. The realized loss uses the nominal margin of the value
        // the debit removed from the balance (_marginUsed), not its par amount.
        uint256 lossCapUnits = type(uint256).max;
        uint256 lossMargin;
        uint256 lossUnits;
        uint256 lossAvailable;
        uint256 lossValue;
        uint256 lossReserved;
        uint256 backingValue;
        uint256 backingReserved;
        if (realized < 0) {
            uint256 value;
            (lossAvailable, lossValue, value, lossReserved) =
                _debitBacking(account, m.quoteToken, marketId, !isLiquidation);
            lossUnits = _pnlToQuoteUnits(uint256(-realized), m.quoteToken, true);
            if (!isLiquidation) {
                (backingValue, backingReserved) = (value, lossReserved);
                lossCapUnits = _capUnits(
                    m.quoteToken, _capX18(position.margin, value, lossReserved), lossAvailable, lossValue
                );
            }
        }
        // Pre-trade backing of a voluntary pure reduction, for its fee check below.
        bool pureReduction = (s0 > 0 && s1 >= 0 && s1 < s0) || (s0 < 0 && s1 <= 0 && s1 > s0);
        uint256 reduceValue = backingValue;
        uint256 reduceReserved = backingReserved;
        if (pureReduction && !isLiquidation && realized >= 0) {
            (reduceValue, reduceReserved) = _unowedBacking(account, m.quoteToken, marketId);
        }

        // A voluntary close ends the healthy position's penalty episode before the trade
        // (settleAccountFunding), collecting its owed share. A share still owed here was skipped
        // there because the quote price could not be read; the position may not leave the active
        // markets with it, where no backing check counts it any more.
        if (s1 == 0 && !isLiquidation && position.liquidationPenaltyOwed != 0) revert QuoteOracleUnavailable();
        position.size = s1;
        // A voluntary trade happens only while the position is healthy: a later liquidation is a new
        // episode with a full penalty cap.
        if (!isLiquidation) position.liquidationPenaltyCharged = 0;
        position.realizedPnL += realized;

        {
            uint256 oldLong = s0 > 0 ? uint256(s0) : 0;
            uint256 newLong = s1 > 0 ? uint256(s1) : 0;
            uint256 oldShort = s0 < 0 ? uint256(-s0) : 0;
            uint256 newShort = s1 < 0 ? uint256(-s1) : 0;
            totalLongOI[marketId] = totalLongOI[marketId] - oldLong + newLong;
            totalShortOI[marketId] = totalShortOI[marketId] - oldShort + newShort;
            IVAMM(m.vamm).updateOpenInterest(totalLongOI[marketId], totalShortOI[marketId]);
        }

        {
            IVAMM vammFI = IVAMM(m.vamm);
            if (s1 > 0 && s0 <= 0) {
                position.lastFundingPayIndex = vammFI.cumulativeLongPayPerUnitX18();
                position.lastFundingReceiveIndex = vammFI.cumulativeLongReceivePerUnitX18();
                position.lastFundingSurplusIndex = vammFI.cumulativeLongSurplusPerUnitX18();
            } else if (s1 < 0 && s0 >= 0) {
                position.lastFundingPayIndex = vammFI.cumulativeShortPayPerUnitX18();
                position.lastFundingReceiveIndex = vammFI.cumulativeShortReceivePerUnitX18();
                position.lastFundingSurplusIndex = vammFI.cumulativeShortSurplusPerUnitX18();
            }
        }

        if (s0 == 0 && s1 != 0) {
            _addActiveMarket(account, marketId);
        } else if (s1 == 0) {
            _removeActiveMarket(account, marketId);
        }

        // A realized profit backs margin at the haircut value of what the balance actually grew by, as
        // the margin checks value the balance, so the credit never leaves reserved margin unbacked.
        uint256 creditValue;
        if (realized != 0) {
            // Only a liquidation may realize a loss beyond the account's vault balance or the cap above.
            uint256 moved = _settleTradePnL(account, marketId, m.quoteToken, realized, lossCapUnits);
            if (realized > 0) {
                creditValue = _creditValueX18(m.quoteToken, moved);
            } else {
                // A liquidation's shortfall drops the balance by less than the loss: the loss stands,
                // at the rate of the balance it empties.
                lossMargin = moved >= lossUnits && lossValue != 0
                    ? _marginUsed(lossValue, _balanceValue(account, m.quoteToken), lossReserved)
                    : lossAvailable == 0
                        ? uint256(-realized)
                        : Calculations.mulDivRoundingUp(
                            lossUnits, lossValue < lossReserved ? lossReserved : lossValue, lossAvailable
                        );
            }
        }

        // Margin share of the closed slice, taken from the margin before any realized loss. A flip
        // keeps the market's whole margin for the new position, so its closed size has no slice
        // margin and its realized loss is charged to that margin.
        bool reducing = s0 != 0 && ((s0 > 0) != (baseDelta > 0));
        bool flip = reducing && absBaseDelta > absS0;
        uint256 sliceMargin;
        if (reducing && !flip) {
            uint256 reduceAmt = absBaseDelta <= absS0 ? absBaseDelta : absS0;
            sliceMargin = (position.margin * reduceAmt) / absS0;
        }
        // The depositMargin lock follows the position down: a reduction releases the same share of
        // the locked top-up as of the margin, so the stored lock is scaled to the size that stays
        // open and growing back cannot lock the released share again. A flip closes the position
        // that was topped up, so its lock ends (a full close ended it in _removeActiveMarket).
        if (reducing) {
            IClearingHouse.MarginLock storage lock = marginLocks[account][marketId];
            uint256 locked = lock.amount;
            if (locked != 0) {
                lock.amount = flip ? 0 : Calculations.mulDivRoundingUp(locked, absS1, absS0);
                lock.size = flip ? 0 : absS1;
            }
        }

        if (realized > 0) {
            position.margin += creditValue;
            _totalReservedMargin[account] += creditValue;
        } else if (realized < 0) {
            // The closed slice's own margin absorbs its loss; only the excess is charged to the
            // margin of the size that stays open.
            uint256 loss = lossMargin > sliceMargin ? lossMargin - sliceMargin : 0;
            if (loss >= position.margin) {
                _totalReservedMargin[account] = _totalReservedMargin[account] > position.margin
                    ? _totalReservedMargin[account] - position.margin
                    : 0;
                position.margin = 0;
            } else {
                position.margin -= loss;
                _totalReservedMargin[account] -= loss;
            }
        }

        if (s0 == 0 || ((s0 > 0 && baseDelta > 0) || (s0 < 0 && baseDelta < 0))) {
            uint256 oraclePrice = _getRiskPrice(m);
            uint256 imrPrice = _imrPrice(m.vamm, oraclePrice);
            // Rounded up at both steps so the slices' reserves always cover the requirement on the
            // whole position, which is rounded down once. The slice also reserves its own loss at
            // the index from its fill, so a fresh open meets the initial margin net of that loss.
            uint256 tradeNotional = Calculations.mulDivRoundingUp(absBaseDelta, imrPrice, 1e18);
            uint256 marginRequired = Calculations.mulDivRoundingUp(tradeNotional, rp.imrBps, BPS_DENOMINATOR)
                + _sliceLoss(baseDelta > 0, execPxX18, absBaseDelta, oraclePrice);
            // An increase averages the entry against the trader, by under one value-wei per unit of
            // the new size; that much more of the position's loss is reserved with the slice.
            if (s0 != 0) marginRequired += (absS1 + 1e18 - 1) / 1e18;
            if (!isLiquidation && marginRequired > 0) {
                _ensureAvailableCollateral(account, marginRequired, m.quoteToken, marketId);
            }
            position.margin += marginRequired;
            _totalReservedMargin[account] += marginRequired;
        } else {
            // After a loss, release the slice's pre-loss margin share (its loss was netted against
            // it above). After a gain outside a liquidation, release the slice's pre-trade share plus
            // the whole credited profit, which is already in the vault balance, so the size that stays
            // open keeps only its own share. A liquidation in profit or a break-even releases a
            // proportional share. A flip releases nothing: the new position keeps the margin.
            uint256 marginRelease;
            if (flip) {
                // kept for the new position
            } else if (realized < 0) {
                marginRelease = sliceMargin <= position.margin ? sliceMargin : position.margin;
            } else if (realized > 0 && !isLiquidation) {
                marginRelease = sliceMargin + creditValue;
            } else {
                uint256 reduceAmt = absBaseDelta <= absS0 ? absBaseDelta : absS0;
                marginRelease = (position.margin * reduceAmt) / absS0;
            }
            position.margin -= marginRelease;
            _totalReservedMargin[account] -= marginRelease;

            // Funding debt carried on the side being reduced is paid from the balance, which now
            // includes any profit this trade realized.
            if (position.fundingDebt != 0) {
                uint256 used =
                    _settleFundingDebt(account, marketId, position, m.quoteToken, absBaseDelta >= absS0, isLiquidation);
                // A flip pays the whole debt (a voluntary trade reverts otherwise) from the balance
                // backing the kept margin, so the margin drops by the nominal margin the tokens paid used.
                if (flip) _reduceMargin(account, position, used);
            }

            if (flip) {
                uint256 openAmt = absBaseDelta - absS0;
                uint256 markPrice = IVAMM(m.vamm).getMarkPrice();
                uint256 oraclePrice = _getRiskPrice(m);
                uint256 imrPrice = markPrice > oraclePrice ? markPrice : oraclePrice;
                uint256 openNotional = Calculations.mulDivRoundingUp(openAmt, imrPrice, 1e18);
                uint256 marginRequired = Calculations.mulDivRoundingUp(openNotional, rp.imrBps, BPS_DENOMINATOR)
                    + _sliceLoss(s1 > 0, position.entryPriceX18, openAmt, oraclePrice);
                // Only what the kept margin is short of the new position's requirement is reserved.
                marginRequired = marginRequired > position.margin ? marginRequired - position.margin : 0;
                if (!isLiquidation && marginRequired > 0) {
                    _ensureAvailableCollateral(account, marginRequired, m.quoteToken, marketId);
                }
                position.margin += marginRequired;
                _totalReservedMargin[account] += marginRequired;
            }
        }

        // While the account's quote value is below its reserved margin, a voluntary trade that realizes
        // a loss may not lower value / reserved margin, so it cannot strip the backing of the account's
        // other positions. The loss is charged to the closing position's own margin at reserved /
        // balance per token (lossMargin), which keeps the ratio; this check is the backstop.
        if (backingValue < backingReserved) {
            (uint256 valueAfter, uint256 reservedAfter) = _quoteBacking(account, m.quoteToken);
            if (valueAfter * backingReserved < backingValue * reservedAfter) revert BackingRatioLowered();
        }

        if (!isLiquidation && absBaseDelta > 0) {
            if (m.feeBps > 0) {
                // On the quote the vAMM actually exchanged: a notional rebuilt from the truncated
                // execution price can be smaller.
                tradeFee = Calculations.mulDivRoundingUp(absQuote, m.feeBps, BPS_DENOMINATOR);
            }
            // Every voluntary trade that opens, increases or flips must leave the quote collateral
            // value at or above reserved margin plus fee, even on a zero-fee market. A pure
            // reduction checks only its fee, so de-risking is not blocked; on a zero-fee market it
            // must still leave the protocol penalty shares the account owes on the token covered,
            // as the fee check does elsewhere, so a fill cannot give their backing away.
            // An account whose quote value was already below its reserved margin (after a socialized
            // loss or a quote depeg) cannot meet that check, so its reduction instead may not lower
            // value / reserved margin once the fee is paid: de-risking stays open exactly when it
            // matters, and it never strips the backing of the account's other positions.
            if (pureReduction && reduceValue < reduceReserved) {
                (uint256 valueAfter, uint256 reservedAfter) = _quoteBacking(account, m.quoteToken);
                if (valueAfter < tradeFee || (valueAfter - tradeFee) * reduceReserved < reduceValue * reservedAfter) {
                    revert InsufficientQuoteCollateral();
                }
            } else if (
                tradeFee > 0 || !pureReduction
                    || (m.feeBps == 0 && _owedPenaltyShares(account, m.quoteToken, marketId) != 0)
            ) {
                _ensureAvailableCollateral(account, tradeFee, m.quoteToken, marketId);
            }
            if (tradeFee > 0) {
                bool fromBalance = pureReduction && reduceValue < reduceReserved;
                _routeTradeFee(account, tradeFee, m, fromBalance);
                // Checked again on the balance the seize left, which share rounding can make a unit
                // smaller than the fee alone.
                if (fromBalance) {
                    (uint256 valueAfter, uint256 reservedAfter) = _quoteBacking(account, m.quoteToken);
                    if (valueAfter * reduceReserved < reduceValue * reservedAfter) revert InsufficientQuoteCollateral();
                }
            }
        }

        if (!isLiquidation && absS1 > 0) {
            uint256 oraclePrice = _getRiskPrice(m);
            uint256 imrPrice = _imrPrice(m.vamm, oraclePrice);
            uint256 notional = absS1.mulDiv(imrPrice, 1e18);
            uint256 requiredMargin = notional.mulDiv(rp.imrBps, BPS_DENOMINATOR);

            uint256 marginValue = position.margin;
            {
                uint256 reserved = _reservedMarginForToken(account, m.quoteToken);
                if (reserved > 0) {
                    uint256 vaultBal = ICollateralVault(vault).balanceOf(account, m.quoteToken);
                    uint256 vaultValX18 = _quoteValueX18(m.quoteToken, vaultBal);
                    if (vaultValX18 < reserved) {
                        marginValue = Calculations.mulDiv(position.margin, vaultValX18, reserved);
                    }
                }
            }
            int256 unrealizedPnL = _computeUnrealizedPnL(position, oraclePrice);
            // IMR applies to trades that open, increase or flip: the margin, net of unrealized loss at
            // the index (profit ignored) and of funding debt, must cover the initial margin of the
            // whole position. An existing shortfall reverts the trade; it is not pulled from free
            // collateral. A trade that only shrinks the position on the same side, with a realized
            // loss its closed slice's margin covers, adds no exposure and leaves the remaining size's
            // margin untouched, so only the maintenance check applies. A reduction whose loss exceeds
            // the slice's margin takes the excess from the remaining size and is checked in full.
            bool onlyReduces = s0 != 0 && (s0 > 0) == (s1 > 0) && absS1 < absS0
                && (realized >= 0 || lossMargin <= sliceMargin);
            int256 shortfall = int256(requiredMargin) - int256(marginValue)
                - (unrealizedPnL < 0 ? unrealizedPnL : int256(0)) + int256(position.fundingDebt);
            if (shortfall > 0 && !onlyReduces) revert IMRBreach();

            {
                int256 effectiveMargin = int256(marginValue) + unrealizedPnL - int256(position.fundingDebt);
                uint256 riskNotional = Calculations.mulDivRoundingUp(absS1, oraclePrice, 1e18);
                uint256 maintenanceMargin = Calculations.mulDivRoundingUp(riskNotional, rp.mmrBps, BPS_DENOMINATOR);
                if (!(effectiveMargin >= int256(maintenanceMargin))) revert ImmediatelyLiquidatable();
            }
        }

        emit TradeExecuted(
            account,
            marketId,
            baseDelta,
            quoteDelta,
            execPxX18,
            s1,
            position.margin,
            realized,
            tradeFee
        );
    }

    function _settleFundingInternal(bytes32 marketId, address account) internal {
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        if (!(m.vamm != address(0))) revert MarketNotFound();

        IVAMM vamm = IVAMM(m.vamm);

        // No funding accrues while the market is not active: its traders cannot top up, trade or close.
        // What the pause flushed (debit or credit) is still settled below, so a liquidation's own
        // settlement books a paused sibling's flushed funding; the paused time itself stays uncharged.
        if (!IMarketRegistry(marketRegistry).isActive(marketId)) {
            vamm.skipFunding(0);
            _accrueHoldingFee(marketId, m.vamm);
        }

        // Funding only accrues over time in which it could be settled: the quote token's price
        // (stale round, sequencer down or in its grace period) and the market's index (the risk
        // price, without which positions can be neither closed nor liquidated) were both readable.
        // The vAMM counts those seconds since its last accrual from the oracles' own history, accrues
        // them and moves its clock past the rest, wherever the outage lay in the interval and whether
        // or not it is over; it reads the market's quote token for that. The holding fee index
        // follows the same clock.
        if (vamm.quoteToken() == address(0)) vamm.bindQuoteToken(m.quoteToken);
        // While a price is down nothing can be settled
        bool down = !_indexOracleLive(m.oracle) || !_quoteOracleLive(m.quoteToken);

        (uint256 longPay, uint256 longReceive, uint256 shortPay, uint256 shortReceive) = vamm.pokeFunding();
        uint256 feeIndex = _accrueHoldingFee(marketId, m.vamm);
        if (down) return;

        IClearingHouse.PositionView storage position = positions[account][marketId];

        uint256 currentPay;
        uint256 currentReceive;
        uint256 currentSurplus;
        if (position.size > 0) {
            currentPay = longPay;
            currentReceive = longReceive;
            currentSurplus = vamm.cumulativeLongSurplusPerUnitX18();
        } else if (position.size < 0) {
            currentPay = shortPay;
            currentReceive = shortReceive;
            currentSurplus = vamm.cumulativeShortSurplusPerUnitX18();
        } else {
            position.lastFundingPayIndex = 0;
            position.lastFundingReceiveIndex = 0;
            position.lastFundingSurplusIndex = 0;
            // A position opened next is charged the holding fee from now on.
            position.lastHoldingFeeIndexX18 = feeIndex;
            // A claim left from a closed position is paid from the pot to the free balance.
            uint256 claimLeft = fundingClaims[account][marketId];
            if (claimLeft != 0) _payFromPot(account, marketId, position, m.quoteToken, claimLeft, 0);
            return;
        }

        uint256 payDelta = currentPay - position.lastFundingPayIndex;
        uint256 receiveDelta = currentReceive - position.lastFundingReceiveIndex;
        uint256 debt = position.fundingDebt;
        uint256 claim = fundingClaims[account][marketId];

        if (payDelta != 0 || receiveDelta != 0 || debt != 0 || claim != 0) {
            uint256 absSize = uint256(position.size > 0 ? position.size : -position.size);

            int256 fundingPayment;
            if (receiveDelta >= payDelta) {
                fundingPayment = int256(Calculations.mulDiv(receiveDelta - payDelta, absSize, 1e18));
            } else {
                // A payer's debit rounds up, like fees and margin requirements; a credit rounds down.
                fundingPayment = -int256(Calculations.mulDivRoundingUp(payDelta - receiveDelta, absSize, 1e18));
            }
            // The position's share of what it paid that no receiver is credited (owed to the insurance
            // fund through fundingSurplus): this interval's share plus the share carried with earlier
            // unpaid debt.
            uint256 newSurplusX18 = Calculations.mulDiv(currentSurplus - position.lastFundingSurplusIndex, absSize, 1e18);
            uint256 surplusX18 = position.fundingDebtSurplus + newSurplusX18;
            // Set-off with the pot (F4): what the pot owes the position (its credit and its pending
            // claim) less what the position owes the pot (its debit and its carried debt, each net of
            // the surplus share). Only the net amount moves.
            int256 net = fundingPayment + int256(newSurplusX18) + int256(claim) - int256(debt)
                + int256(position.fundingDebtSurplus);
            position.fundingDebt = 0;
            position.fundingDebtSurplus = 0;
            if (net > 0) {
                // A receiver is paid only from the pot (F3); the rest stays a claim. The payment first
                // covers the position's surplus share; what it cannot is charged as a debit below.
                surplusX18 = _payFromPot(account, marketId, position, m.quoteToken, uint256(net), surplusX18);
                if (surplusX18 != 0) _chargeToPot(account, marketId, position, m.quoteToken, surplusX18, surplusX18);
            } else {
                if (claim != 0) fundingClaims[account][marketId] = 0;
                // A payer's debit goes into the pot (F2), the surplus share being the last part paid;
                // what the balance cannot pay stays as funding debt, which makes it liquidatable.
                uint256 owed = uint256(-net) + surplusX18;
                if (owed != 0) _chargeToPot(account, marketId, position, m.quoteToken, owed, surplusX18);
            }

            if (payDelta != 0 || receiveDelta != 0) emit FundingSettled(marketId, account, fundingPayment);
        }

        // The holding fee accrued since the last settlement, charged after funding (finding 26).
        {
            uint256 feeX18 = _holdingFeeDue(position, m.oracle, feeIndex);
            position.lastHoldingFeeIndexX18 = feeIndex;
            if (feeX18 != 0) _chargeHoldingFee(account, marketId, position, m, feeX18);
        }

        position.lastFundingPayIndex = currentPay;
        position.lastFundingReceiveIndex = currentReceive;
        position.lastFundingSurplusIndex = currentSurplus;
    }

    /// @dev Pays up to `dueX18` of funding owed to the account in `marketId` from the market's pot
    ///      (rounded down to token units); the rest is kept as its claim (fundingClaims). Of the
    ///      payment, up to `surplusX18` (the position's surplus share, owed to the insurance fund) is
    ///      booked to fundingSurplus first; the rest is credited to the account's balance and, for an
    ///      open position, to its margin at the haircut value of what the balance grew by (_credit). Returns the
    ///      surplus share the payment did not cover.
    function _payFromPot(
        address account,
        bytes32 marketId,
        IClearingHouse.PositionView storage position,
        address quoteToken,
        uint256 dueX18,
        uint256 surplusX18
    ) internal returns (uint256) {
        uint256 pot = fundingPot[marketId];
        uint256 paid = _pnlToQuoteUnits(dueX18, quoteToken, false);
        if (paid > pot) paid = pot;
        uint256 paidX18 = Calculations.mulDiv(paid, 1e18, ICollateralVault(vault).getConfig(quoteToken).baseUnit);
        fundingClaims[account][marketId] = dueX18 - paidX18;
        if (paid == 0) return surplusX18;
        fundingPot[marketId] = pot - paid;
        uint256 toSurplusX18 = paidX18 < surplusX18 ? paidX18 : surplusX18;
        // The surplus share is booked rounded up (within the payment), so its fraction of a unit is
        // not credited to the account.
        uint256 toSurplus = _pnlToQuoteUnits(toSurplusX18, quoteToken, true);
        if (toSurplus > paid) toSurplus = paid;
        if (toSurplus != 0) fundingSurplus[marketId] += toSurplus;
        uint256 credit = paid - toSurplus;
        if (credit != 0) {
            uint256 grown = _credit(account, quoteToken, credit);
            if (position.size != 0) {
                uint256 creditValue = _creditValueX18(quoteToken, grown);
                position.margin += creditValue;
                _totalReservedMargin[account] += creditValue;
            }
        }
        emit IClearingHouse.FundingPotMoved(marketId, account, -int256(paid), dueX18 - paidX18);
        return surplusX18 - toSurplusX18;
    }

    /// @dev Charges a funding debit of `debitX18` (of which `surplusX18` is the surplus share, the
    ///      last part paid) like any funding debit (_chargeFunding): the paid surplus share is booked
    ///      to fundingSurplus and the rest of what was paid goes into the market's pot; the unpaid
    ///      part is carried as funding debt with up to its size of the surplus share.
    function _chargeToPot(
        address account,
        bytes32 marketId,
        IClearingHouse.PositionView storage position,
        address quoteToken,
        uint256 debitX18,
        uint256 surplusX18
    ) internal {
        (uint256 paid, uint256 unpaidX18) = _chargeFunding(account, marketId, position, quoteToken, debitX18);
        uint256 carried = surplusX18 < unpaidX18 ? surplusX18 : unpaidX18;
        position.fundingDebt += unpaidX18;
        position.fundingDebtSurplus += carried;
        uint256 toSurplus = _pnlToQuoteUnits(surplusX18 - carried, quoteToken, false);
        if (toSurplus != 0) fundingSurplus[marketId] += toSurplus;
        if (paid > toSurplus) {
            fundingPot[marketId] += paid - toSurplus;
            emit IClearingHouse.FundingPotMoved(marketId, account, int256(paid - toSurplus), 0);
        }
    }

    // =========================================================================
    // Helpers — moved exclusively from ClearingHouse
    // =========================================================================

    function _addActiveMarket(address user, bytes32 marketId) internal {
        if (!_isMarketActive[user][marketId]) {
            _userActiveMarkets[user].push(marketId);
            _isMarketActive[user][marketId] = true;
        }
    }

    function _removeActiveMarket(address user, bytes32 marketId) internal {
        if (_isMarketActive[user][marketId]) {
            bytes32[] storage markets = _userActiveMarkets[user];
            for (uint256 i = 0; i < markets.length; i++) {
                if (markets[i] == marketId) {
                    markets[i] = markets[markets.length - 1];
                    markets.pop();
                    break;
                }
            }
            _isMarketActive[user][marketId] = false;
            // The closed position's depositMargin lock ends with it.
            delete marginLocks[user][marketId];
        }
    }

    /// @dev Debits up to `debitX18` of funding (converted at the fixed PnL rate, rounded up) from the
    /// account's vault balance, but never more than the backed part of the paying position's margin
    /// plus the account's free collateral value net of the protocol penalty shares still owed on the
    /// quote token (_unowedBacking), so one position's funding never takes the collateral that backs
    /// the account's other positions, nor an owed share that its episode's end must collect. The cap
    /// bounds what the balance keeps, measured as the vault values it (_capUnits): the balance left
    /// is worth at least its value before less the cap, so the other margins stay backed (or keep
    /// their backing ratio) to the value-wei. The paying margin is cut by the nominal margin the
    /// value the debit removed used (_marginUsed, on the balance's value before and after); a debit
    /// the cap bounds uses the whole margin. The drop is what the vault's share rounding takes,
    /// which after a socialization can be one unit more than the debit; the cap bounds the drop
    /// (_fitDebit). A capped debit is charged again on the backing it left until it pays nothing
    /// more, so the valuation's rounding leaves no unit that a later settlement could still pay: one
    /// settlement is final. Returns the token units debited and the value left unpaid, which the
    /// caller carries as funding debt.
    function _chargeFunding(
        address account,
        bytes32 marketId,
        IClearingHouse.PositionView storage position,
        address quoteToken,
        uint256 debitX18
    ) internal returns (uint256 paid, uint256 unpaidX18) {
        unpaidX18 = debitX18;
        while (unpaidX18 != 0) {
            (uint256 available, uint256 balanceValue, uint256 value, uint256 reserved) =
                _debitBacking(account, quoteToken, marketId, true);
            uint256 units = _pnlToQuoteUnits(unpaidX18, quoteToken, true);
            // The cap bounds the balance drop, not the units moved: after a socialization the vault
            // burns shares rounded up, and the drop can be one unit more than the debit (_fitDebit).
            (uint256 p,) = _fitDebit(
                account, quoteToken, units, _capUnits(quoteToken, _capX18(position.margin, value, reserved), available, balanceValue)
            );
            if (p == 0) break;
            bool capped = p < units;
            uint256 pX18 =
                capped ? Calculations.mulDiv(p, 1e18, ICollateralVault(vault).getConfig(quoteToken).baseUnit) : unpaidX18;
            ICollateralVault(vault).settlePnL(account, quoteToken, -int256(p));
            _reduceMargin(
                account,
                position,
                capped ? position.margin : _marginUsed(balanceValue, _balanceValue(account, quoteToken), reserved)
            );
            paid += p;
            unpaidX18 -= pX18;
            if (!capped) break;
        }
    }

    /// @dev The account's quote-token balance, its value (_quoteValueX18) and the backing a debit
    ///      may spend (as _unowedBacking: the value, net of the owed penalty shares above the reserved
    ///      margin when `netOwed`, and the reserved margin), read before the debit. Without `netOwed`
    ///      `value` only tells whether the balance covers the reserved margin, which the owed shares
    ///      never change.
    function _debitBacking(address account, address quoteToken, bytes32 marketId, bool netOwed)
        internal
        view
        returns (uint256 available, uint256 balanceValue, uint256 value, uint256 reserved)
    {
        available = ICollateralVault(vault).balanceOf(account, quoteToken);
        balanceValue = available == 0 ? 0 : _quoteValueX18(quoteToken, available);
        reserved = _reservedMarginForToken(account, quoteToken);
        value = balanceValue;
        if (netOwed && value > reserved) {
            uint256 owed = _owedPenaltyShares(account, quoteToken, marketId);
            value -= owed < value - reserved ? owed : value - reserved;
        }
    }

    /// @dev Value of the account's balance in `quoteToken` now (after a debit).
    function _balanceValue(address account, address quoteToken) internal view returns (uint256) {
        return _quoteValueX18(quoteToken, ICollateralVault(vault).balanceOf(account, quoteToken));
    }


    /// @dev Settles funding debt carried by a position that a trade reduces. A partial reduction
    /// pays what the balance allows (_chargeToPot) and keeps the rest as debt. A close or flip
    /// settles all of it: a voluntary trade pays it from the position's margin plus the free
    /// collateral net of the owed penalty shares, and reverts beyond that; a liquidation pays it
    /// from the account's whole balance in the quote token, and the part the balance cannot pay,
    /// less the surplus share (dropped), goes through the shortfall waterfall into the market's
    /// pot (_coverShortfall with toPot). What is paid goes into the pot, the surplus share last.
    /// The voluntary cap bounds what the balance keeps (_capUnits), as in _chargeFunding.
    /// Returns the nominal margin a voluntary close or flip used to pay the debt (_marginUsed, on the
    /// value the debit removed), which a flip cuts from the margin it keeps.
    function _settleFundingDebt(
        address account,
        bytes32 marketId,
        IClearingHouse.PositionView storage position,
        address quoteToken,
        bool closesSide,
        bool isLiquidation
    ) internal returns (uint256 marginUsed) {
        uint256 debt = position.fundingDebt;
        uint256 surplusX18 = position.fundingDebtSurplus;
        position.fundingDebt = 0;
        position.fundingDebtSurplus = 0;
        if (!closesSide) {
            _chargeToPot(account, marketId, position, quoteToken, debt, surplusX18);
            return 0;
        }
        uint256 owed = _pnlToQuoteUnits(debt, quoteToken, true);
        uint256 surplusUnits = _pnlToQuoteUnits(surplusX18, quoteToken, false);
        if (isLiquidation) {
            _debitOrCover(account, marketId, quoteToken, owed, type(uint256).max, surplusUnits, true);
            return debt;
        }
        (uint256 available, uint256 balanceValue, uint256 value, uint256 reserved) =
            _debitBacking(account, quoteToken, marketId, true);
        // The debit's balance drop (share rounding can make it a unit larger) stays within the cap,
        // and the margin used is that of the value it removed. A debit the balance cannot pay reverts
        // (owed is at least one unit), so the balance was worth something.
        _debitOrCover(
            account, marketId, quoteToken, owed,
            _capUnits(quoteToken, _capX18(position.margin, value, reserved), available, balanceValue), surplusUnits, true
        );
        marginUsed = _marginUsed(balanceValue, _balanceValue(account, quoteToken), reserved);
    }

    /// @dev Books a trade's realized PnL in the vault, converted at the fixed par rate
    /// (_pnlToQuoteUnits) so the winner's credit and the loser's debit net in tokens. A profit is
    /// credited. A loss is debited up to `maxLossUnits` and the balance; beyond that a voluntary
    /// trade reverts, and a liquidation (the only caller with an unbounded `maxLossUnits` for a
    /// loss) debits the whole balance and passes the rest to the shortfall waterfall. Returns the
    /// growth of the balance for a profit (_credit), or the drop of the balance for a loss.
    function _settleTradePnL(
        address account,
        bytes32 marketId,
        address quoteToken,
        int256 realized,
        uint256 maxLossUnits
    ) internal returns (uint256 moved) {
        if (realized > 0) {
            moved = _credit(account, quoteToken, _pnlToQuoteUnits(uint256(realized), quoteToken, false));
        } else {
            moved = _debitOrCover(account, marketId, quoteToken, _pnlToQuoteUnits(uint256(-realized), quoteToken, true), maxLossUnits, 0, false);
        }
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

    /// @dev Debits `owed` token units from the account's balance, at most `maxUnits` of it. Beyond
    /// that a voluntary trade (a bounded `maxUnits`) reverts; a liquidation (unbounded) takes the
    /// whole balance and passes the rest to the shortfall waterfall (_coverShortfall). With `toPot`
    /// the debit is funding: `surplusUnits` of it is the surplus share, the last part paid (an
    /// unpaid part of it is dropped, not covered), booked to fundingSurplus, and the rest of what is
    /// paid goes into the market's pot. The balance is taken before the waterfall, so the
    /// socialization never reaches it. Returns the drop of the account's balance.
    function _debitOrCover(
        address account,
        bytes32 marketId,
        address quoteToken,
        uint256 owed,
        uint256 maxUnits,
        uint256 surplusUnits,
        bool toPot
    ) internal returns (uint256 drop) {
        uint256 room = ICollateralVault(vault).balanceOf(account, quoteToken);
        if (room > maxUnits) room = maxUnits;
        // The balance drop, not the units moved, stays within the room (_fitDebit): a voluntary debit
        // whose share rounding would take one unit beyond its cap reverts like a larger one.
        uint256 take;
        (take, drop) = _fitDebit(account, quoteToken, owed, room);
        uint256 shortUnits;
        if (owed > take) {
            if (maxUnits != type(uint256).max) revert InsufficientQuoteCollateral();
            shortUnits = owed - take;
            owed = take;
            uint256 dropped = surplusUnits < shortUnits ? surplusUnits : shortUnits;
            surplusUnits -= dropped;
            shortUnits -= dropped;
        }
        if (owed != 0) ICollateralVault(vault).settlePnL(account, quoteToken, -int256(owed));
        if (toPot) {
            if (surplusUnits != 0) fundingSurplus[marketId] += surplusUnits;
            if (owed > surplusUnits) {
                fundingPot[marketId] += owed - surplusUnits;
                emit IClearingHouse.FundingPotMoved(marketId, account, int256(owed - surplusUnits), 0);
            }
        }
        if (shortUnits != 0) _coverShortfall(marketId, account, shortUnits, toPot);
    }

    /// @dev The shortfall waterfall (ClearingHouseViews.coverShortfall), run by delegatecall to the
    ///      views module in this storage context. Reached only from a liquidation.
    function _coverShortfall(
        bytes32 marketId,
        address account,
        uint256 units,
        bool toPot
    ) internal {
        (bool ok, bytes memory ret) = _views.delegatecall(
            abi.encodeWithSignature("coverShortfall(bytes32,address,uint256,bool)", marketId, account, units, toPot)
        );
        if (!ok) assembly ("memory-safe") { revert(add(ret, 32), mload(ret)) }
    }

    /// @dev With `fromBalance` (an underbacked account's reduction, whose backing ratio the caller has
    ///      checked with the fee) the fee is taken from the balance itself, as no free collateral exists.
    function _routeTradeFee(address account, uint256 fee, IMarketRegistry.Market memory m, bool fromBalance) internal {
        if (fee == 0 || m.feeRouter == address(0)) return;

        uint256 feeInQuoteDecimals = _notionalToQuoteUnits(fee, m.quoteToken);
        if (feeInQuoteDecimals == 0) return;
        if (fromBalance) {
            ICollateralVault(vault).seize(account, m.feeRouter, m.quoteToken, feeInQuoteDecimals);
            (bool pushed,) = address(this).call(
                abi.encodeWithSignature(
                    "pushFee(address,address,uint256,bool)", m.feeRouter, m.quoteToken, feeInQuoteDecimals, false
                )
            );
            if (!pushed) pendingTradeFees[m.feeRouter][m.quoteToken] += feeInQuoteDecimals;
            return;
        }

        // The fee is booked to the router's vault balance first. Withdrawing it to the router and
        // splitting it run as one self-call (ClearingHouse.pushFee); if that fails (withdrawals or
        // the token paused, a blacklisted router or fund) the fee stays booked for sweepFees, so the
        // trade itself never reverts on the push.
        (uint256 seized, uint256 shortfall) = _collectQuote(account, m.feeRouter, m.quoteToken, feeInQuoteDecimals);
        if (!(shortfall == 0)) revert InsufficientQuoteForFee();
        (bool ok,) = address(this).call(
            abi.encodeWithSignature("pushFee(address,address,uint256,bool)", m.feeRouter, m.quoteToken, seized, false)
        );
        if (!ok) pendingTradeFees[m.feeRouter][m.quoteToken] += seized;
    }

    /// @dev Requires quote collateral value >= reserved margin + amount. With amount 0 it still
    /// checks that the reserved margin is fully backed.
    /// @dev A voluntary trade's fee or margin reservation spends only free collateral net of the
    ///      protocol penalty shares still owed on the quote token (as ClearingHouse.addMargin).
    function _ensureAvailableCollateral(address account, uint256 amount, address quoteToken, bytes32 marketId)
        internal
        view
    {
        uint256 quoteBalance = ICollateralVault(vault).balanceOf(account, quoteToken);
        uint256 quoteValueX18 = _quoteValueX18(quoteToken, quoteBalance);
        uint256 reservedForToken = _reservedMarginForToken(account, quoteToken);
        if (!(quoteValueX18 >= reservedForToken + _owedPenaltyShares(account, quoteToken, marketId) + amount)) {
            revert InsufficientQuoteCollateral();
        }
    }

    // =========================================================================
    // Helpers — duplicated from ClearingHouse (also needed there for liquidate)
    // =========================================================================

    function _collectQuote(
        address account,
        address recipient,
        address quoteToken,
        uint256 amount
    ) internal returns (uint256 actualReceived, uint256 shortfall) {
        if (amount == 0) {
            return (0, 0);
        }

        uint256 balance = ICollateralVault(vault).balanceOf(account, quoteToken);
        uint256 available = balance;
        {
            // Free is what the balance holds beyond the fewest units still worth the reserved margin
            // (_unitsWorth), as the margin, withdrawal and health checks value the balance.
            uint256 reservedForToken = _reservedMarginForToken(account, quoteToken);
            if (reservedForToken != 0) {
                uint256 keep = _unitsWorth(quoteToken, reservedForToken);
                available = balance > keep ? balance - keep : 0;
            }
        }
        // The balance drop, which share rounding can make a unit larger than the seize, stays within
        // the free collateral (_fitDebit), so the fee never takes reserved margin's backing.
        (uint256 seized,) = _fitDebit(account, quoteToken, amount, available);
        actualReceived = seized;

        if (seized > 0) {
            ICollateralVault(vault).seize(account, recipient, quoteToken, seized);
        }
        shortfall = amount - seized;
    }


    /// @dev True when the market's index oracle is set and returns a non-zero price.
    function _indexOracleLive(address oracle) internal view returns (bool) {
        if (oracle == address(0)) return false;
        uint256 g = gasleft();
        try IOracle(oracle).getPrice() returns (uint256 priceX18) {
            return priceX18 > 0;
        } catch {
            _probeGas(g);
            return false;
        }
    }


    /// @dev Converts realized PnL or funding (1e18 quote value) to quote-token units at a fixed
    /// rate of one whole token (`baseUnit`, i.e. 10**decimals) per 1e18 of quote value, independent
    /// of the live quote-token oracle. Profits round down, losses round up.
    /// Fees and penalties keep using the live oracle price; margin valuation uses it capped at par.
    function _pnlToQuoteUnits(uint256 amountX18, address quoteToken, bool roundUp) internal view returns (uint256) {
        if (amountX18 == 0) return 0;
        uint256 baseUnit = ICollateralVault(vault).getConfig(quoteToken).baseUnit;
        return roundUp
            ? Calculations.mulDivRoundingUp(amountX18, baseUnit, 1e18)
            : Calculations.mulDiv(amountX18, baseUnit, 1e18);
    }

    /// @dev Price the initial margin of a trade is taken at: the higher of mark and index.
    function _imrPrice(address vamm, uint256 oraclePrice) internal view returns (uint256) {
        uint256 markPrice = IVAMM(vamm).getMarkPrice();
        return markPrice > oraclePrice ? markPrice : oraclePrice;
    }

    /// @dev Loss at `indexX18` of `qty` base just filled at `pxX18` on the long (`isLong`) or short
    /// side, rounded up; 0 if the fill is no worse than the index.
    function _sliceLoss(bool isLong, uint256 pxX18, uint256 qty, uint256 indexX18) internal pure returns (uint256) {
        if (isLong ? pxX18 <= indexX18 : pxX18 >= indexX18) return 0;
        return Calculations.mulDivRoundingUp(isLong ? pxX18 - indexX18 : indexX18 - pxX18, qty, 1e18);
    }

}
