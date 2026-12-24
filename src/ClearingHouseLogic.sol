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

/// @notice Trade logic of ClearingHouse (applyTrade and its helpers), called via delegatecall.
/// @dev Storage layout comes from ClearingHouseLogicBase and MUST mirror ClearingHouse exactly.
///      Selectors not implemented here (views moved out for size) are forwarded by the fallback to
///      ClearingHouseViews, which runs in the same storage context. Funding settlement lives in
///      ClearingHouseFunding (a ClearingHouse constructor argument) and liquidation in
///      ClearingHouseLiquidation (deployed by ClearingHouse's constructor).
contract ClearingHouseLogic is ClearingHouseLogicBase {
    using Calculations for uint256;

    /// @dev ClearingHouseViews instance deployed with this contract; the fallback delegates to it.
    address private immutable _views;

    constructor() {
        _views = address(new ClearingHouseViews());
    }

    /// @notice The ClearingHouseViews module this contract forwards to (an immutable of its code)
    function viewsModule() external view returns (address) {
        return _views;
    }

    /// @notice Reverts while risk on `quoteToken` may not grow: the quote price is unreadable, or the
    ///         liquidation reaction window after it became readable again is open
    ///         (ClearingHouseLogicBase._checkReactionWindow). ClearingHouse calls it before an open,
    ///         increase or flip and before a withdrawal from an account with positions on the token.
    function checkReactionWindow(address quoteToken) external view {
        _checkReactionWindow(quoteToken);
    }

    /// @notice Reverts while the quote price of `quoteToken` is unreadable (QuoteOracleUnavailable).
    ///         ClearingHouse calls it before a close or a pure reduction: funding settlement skips
    ///         booking pending funding and holding fees while the quote price is down, so a reduction then
    ///         would shrink the position before they were charged and erase them.
    function checkQuoteLive(address quoteToken) external view {
        if (!_quoteOracleLive(quoteToken)) revert QuoteOracleUnavailable();
    }

    /// @dev Forwards the functions that live in ClearingHouseViews (the views, fillOpen, removeMargin,
    ///      lockMarginTopUp and the open-interest check). Reached only through ClearingHouse's delegatecall, so the second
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
    // Events — signatures must match IClearingHouse exactly so that events
    // emitted via delegatecall are decodable from the ClearingHouse ABI.
    // =========================================================================

    /// @dev checkCloseFill's error, with ClearingHouse's signature.
    error LiquidationPriceOutOfBand(uint256 markPriceX18, uint256 indexPriceX18);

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

    /// @notice Reverts if a close's average fill is worse than the index by more than the market's
    ///         liquidation price band: below index * (1 - band) closing a long, above
    ///         index * (1 + band) closing a short.
    /// @dev For a close that skips another
    ///      position of the account that no keeper can liquidate yet: neither a mark pushed by a
    ///      second account nor the trade's own price impact may move the collateral that the
    ///      liquidation will draw on out through the fill. The band is
    ///      ClearingHouse.liquidationPriceBandBps; a fill better than the index is never refused.
    ///      Delegatecall target of ClearingHouse.closePosition (lives here, not in ClearingHouseViews,
    ///      for code size).
    function checkCloseFill(bytes32 marketId, bool closingLong, int256 baseDelta, int256 quoteDelta) external view {
        uint256 absBase = uint256(baseDelta >= 0 ? baseDelta : -baseDelta);
        if (absBase == 0) return;
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        // A dust long's close paid no quote (ClearingHouseViews._reduceSwap) is held to the band at
        // the mark instead.
        uint256 fillX18 = quoteDelta == 0
            ? IVAMM(m.vamm).getMarkPrice()
            : Calculations.mulDiv(uint256(quoteDelta >= 0 ? quoteDelta : -quoteDelta), 1e18, absBase);
        uint256 indexX18 = _getRiskPrice(m);
        uint256 band = _bandBps(marketId);
        if (
            closingLong
                ? fillX18 < Calculations.mulDiv(indexX18, BPS_DENOMINATOR - band, BPS_DENOMINATOR)
                : fillX18 > Calculations.mulDiv(indexX18, BPS_DENOMINATOR + band, BPS_DENOMINATOR)
        ) revert LiquidationPriceOutOfBand(fillX18, indexX18);
    }

    /// @notice Applies a depositMargin deposit before ClearingHouseViews.lockMarginTopUp adds what is
    ///         left of it to the margin. Returns the balance to measure that rest from.
    /// @dev Delegatecall target of ClearingHouse.depositMargin, after the vault credited the deposit;
    ///      `balanceBefore` is the account's balance in the quote token before it.
    ///      1. An account whose balance before the deposit was worth less than the margin reserved on
    ///         the token has every margin on the token, and its depositMargin lock, scaled down to that
    ///         backing first, so the top-up adds to backed margin and collateral added later is free
    ///         instead of filling a stale nominal gap.
    ///      2. The deposited units pay the position's funding debt first, at par into the market's pot
    ///         with the surplus share as the last part paid, as a settlement pays it. Only the
    ///         deposited units pay it, so the owed penalty share units in the balance before stay.
    function applyMarginDeposit(address account, bytes32 marketId, uint256 balanceBefore)
        external
        returns (uint256)
    {
        address quote = _quoteOf(marketId);
        uint256 reserved = _reservedMarginForToken(account, quote);
        uint256 value = balanceBefore == 0 ? 0 : _quoteValueX18(quote, balanceBefore);
        if (value < reserved) {
            bytes32[] memory markets = _userActiveMarkets[account];
            uint256 cut;
            for (uint256 i = 0; i < markets.length; i++) {
                if (_quoteOf(markets[i]) != quote) continue;
                IClearingHouse.PositionView storage p = positions[account][markets[i]];
                uint256 kept = Calculations.mulDiv(p.margin, value, reserved);
                cut += p.margin - kept;
                p.margin = kept;
                IClearingHouse.MarginLock storage lock = marginLocks[account][markets[i]];
                uint256 locked = lock.amount;
                if (locked != 0) {
                    locked = Calculations.mulDivRoundingUp(locked, value, reserved);
                    lock.amount = locked < kept ? locked : kept;
                }
            }
            _totalReservedMargin[account] = _totalReservedMargin[account] > cut ? _totalReservedMargin[account] - cut : 0;
        }
        IClearingHouse.PositionView storage position = positions[account][marketId];
        uint256 debt = position.fundingDebt;
        uint256 grown = ICollateralVault(vault).balanceOf(account, quote) - balanceBefore;
        if (debt != 0 && grown != 0) {
            uint256 bu = _baseUnitOf(quote);
            uint256 units = _pnlToQuoteUnits(debt, quote, true);
            uint256 paidX18 = debt;
            if (units > grown) {
                units = grown;
                paidX18 = Calculations.mulDiv(units, 1e18, bu);
            } else {
                // The units beyond the debt are its rounding credit, held in the pot.
                position.fundingRoundCreditX18 += Calculations.mulDiv(units, 1e18, bu) - debt;
            }
            uint256 s = position.fundingDebtSurplus;
            uint256 fromS = paidX18 + s > debt ? paidX18 + s - debt : 0;
            if (fromS > paidX18) fromS = paidX18;
            position.fundingDebt = debt - paidX18;
            position.fundingDebtSurplus = s - fromS;
            ICollateralVault(vault).settlePnL(account, quote, -int256(units));
            uint256 toSurplus = _bookSurplus(marketId, quote, fromS);
            if (toSurplus != 0) fundingSurplus[marketId] += toSurplus;
            if (units > toSurplus) {
                fundingPot[marketId] += units - toSurplus;
                emit IClearingHouse.FundingPotMoved(marketId, account, int256(units - toSurplus), 0);
            }
        }
        uint256 balance = ICollateralVault(vault).balanceOf(account, quote);
        return balance < balanceBefore ? balance : balanceBefore;
    }

    // =========================================================================
    // Core logic (moved from ClearingHouse)
    // =========================================================================

    /// @param closeQuote For a flip (filled as two swaps), the quote of the swap that closed the old
    ///        position, possibly 0 (0 otherwise): the closed size is realized at its price and the new
    ///        position entered at the price of the rest of the quote.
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
            // A flip (always filled as two swaps, ClearingHouseViews.fillOpen) prices each leg at its
            // own fill, also a closing swap paid no quote.
            uint256 closePxX18 = flips ? Calculations.mulDiv(closeQuote, 1e18, absS0) : execPxX18;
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
                position.entryPriceX18 = Calculations.mulDiv(absQuote - closeQuote, 1e18, absS1);
            }
        }

        // A voluntary trade's realized loss is paid only up to the position's margin plus the account's
        // free collateral, the same cap as a funding debit, so it never takes the collateral that
        // backs the account's other positions, and never more than the balance's units beyond the
        // protocol penalty share units still owed on the quote token (_capUnits), which stay in the
        // balance until their episode ends; a larger loss reverts. Taken before the position changes
        // (a full close drops the market from the reserved total, which would count its margin twice). The cap bounds what the balance keeps
        // (_capUnits), as in _chargeFunding. The realized loss uses the nominal margin of the value
        // the debit removed from the balance (_marginUsed), not its par amount.
        // A voluntary trade's loss is measured on the balance without the owed penalty share units
        // (_netOfOwed, not floored at the reserved margin): its cap is the closing margin's share of
        // that value, and the margin it uses is the value it removed at reserved / value per unit
        // while that value is below the reserved margin (_marginUsed), the same ratio the
        // reduction's fee check below holds, so a healthy partial close at a loss passes it.
        uint256 lossCapUnits = type(uint256).max;
        uint256 lossMargin;
        uint256 lossUnits;
        uint256 lossAvailable;
        uint256 lossValue;
        uint256 lossReserved;
        uint256 lossOwed;
        uint256 backingValue;
        uint256 backingReserved;
        if (realized < 0) {
            (lossAvailable,, lossValue, lossReserved, lossOwed) =
                _debitBacking(account, m.quoteToken, marketId, !isLiquidation);
            lossUnits = _pnlToQuoteUnits(uint256(-realized), m.quoteToken, true);
            if (!isLiquidation) {
                (backingValue, backingReserved) = (lossValue, lossReserved);
                lossCapUnits = _capUnits(
                    m.quoteToken, _capX18(position.margin, lossValue, lossReserved), lossAvailable, lossValue, lossOwed
                );
            }
        }
        // Pre-trade backing of a voluntary pure reduction, for its fee check below: the value of the
        // balance without the owed penalty share units, not floored at the reserved margin
        // (_reductionBacking), so a reduction whose owed units already leave the margins short is
        // checked on its ratio and is never refused for that shortfall.
        bool pureReduction = (s0 > 0 && s1 >= 0 && s1 < s0) || (s0 < 0 && s1 <= 0 && s1 > s0);
        uint256 reduceValue = backingValue;
        uint256 reduceReserved = backingReserved;
        if (pureReduction && !isLiquidation) {
            (reduceValue, reduceReserved) = _reductionBacking(account, m.quoteToken, marketId);
        }

        position.size = s1;
        // A voluntary trade happens only while the position is healthy: a later liquidation is a new
        // episode, and the penalty cap is shared out again over the size the position then has.
        if (!isLiquidation) {
            position.liquidationPenaltyCharged = 0;
            if (position.liquidationSizeRef != 0) position.liquidationSizeRef = 0;
        }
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
                    ? _marginUsed(lossValue, _unowedValue(account, m.quoteToken, lossOwed), lossReserved)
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
            sliceMargin = Calculations.mulDiv(position.margin, reduceAmt, absS0);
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
            _spendMarginLock(account, marketId, loss);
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
            // it above); in a liquidation, that share of the margin the funding debt payment below
            // leaves. After a gain outside a liquidation, release the slice's pre-trade share plus
            // the whole credited profit, which is already in the vault balance, so the size that stays
            // open keeps only its own share. A liquidation in profit or a break-even releases a
            // proportional share of the margin the funding debt payment below leaves, so the closed
            // slice and the size that stays open share the debt (finding 10). A flip releases
            // nothing: the new position keeps the margin.
            uint256 marginRelease;
            bool proportional;
            // A liquidation at a loss: the slice's share, released after the funding debt payment
            uint256 lossShare;
            if (flip) {
                // kept for the new position
            } else if (realized < 0) {
                marginRelease = sliceMargin <= position.margin ? sliceMargin : position.margin;
                if (isLiquidation) {
                    lossShare = marginRelease;
                    marginRelease = 0;
                }
            } else if (realized > 0 && !isLiquidation) {
                marginRelease = sliceMargin + creditValue;
            } else {
                proportional = true;
            }
            if (marginRelease != 0) {
                position.margin -= marginRelease;
                _totalReservedMargin[account] -= marginRelease;
            }

            // Funding debt carried on the side being reduced is paid from the balance, which now
            // includes any profit this trade realized.
            uint256 marginBefore = position.margin;
            if (position.fundingDebt != 0) {
                uint256 used =
                    _settleFundingDebt(account, marketId, position, m.quoteToken, absBaseDelta >= absS0, isLiquidation);
                // A flip pays the whole debt (a voluntary trade reverts otherwise) from the balance
                // backing the kept margin, so the margin drops by the nominal margin the tokens paid used.
                if (flip) _reduceMargin(account, marketId, position, used);
            }
            if (proportional) {
                marginRelease = Calculations.mulDiv(position.margin, absBaseDelta <= absS0 ? absBaseDelta : absS0, absS0);
                position.margin -= marginRelease;
                _totalReservedMargin[account] -= marginRelease;
            } else if (lossShare != 0) {
                // The slice keeps its share of what the debt payment left, so it bears its share of
                // the debt as in a liquidation in profit (finding 10).
                marginRelease = Calculations.mulDiv(lossShare, position.margin, marginBefore);
                position.margin -= marginRelease;
                _totalReservedMargin[account] -= marginRelease;
            }

            if (flip) {
                uint256 openAmt = absBaseDelta - absS0;
                uint256 markPrice = IVAMM(m.vamm).getMarkPrice();
                uint256 oraclePrice = _getRiskPrice(m);
                uint256 imrPrice = markPrice > oraclePrice ? markPrice : oraclePrice;
                uint256 openNotional = Calculations.mulDivRoundingUp(openAmt, imrPrice, 1e18);
                uint256 marginRequired = Calculations.mulDivRoundingUp(openNotional, rp.imrBps, BPS_DENOMINATOR)
                    + _sliceLoss(s1 > 0, position.entryPriceX18, openAmt, oraclePrice);
                // Only what the kept margin is short of the new position's requirement is reserved. A
                // voluntary flip releases the kept margin above that requirement up to its realized
                // profit plus its trade fee, so a fully allocated trader's flip can pay the fee. The fee
                // is counted as it is collected, in whole token units (_feeCollectedX18): released at
                // its value alone, a 6-decimal fee would free one unit less than it takes.
                if (marginRequired < position.margin && !isLiquidation) {
                    uint256 release = position.margin - marginRequired;
                    uint256 cap = creditValue
                        + _feeCollectedX18(Calculations.mulDivRoundingUp(absQuote, m.feeBps, BPS_DENOMINATOR), m.quoteToken);
                    if (release > cap) release = cap;
                    position.margin -= release;
                    _totalReservedMargin[account] -= release;
                }
                marginRequired = marginRequired > position.margin ? marginRequired - position.margin : 0;
                if (!isLiquidation && marginRequired > 0) {
                    _ensureAvailableCollateral(account, marginRequired, m.quoteToken, marketId);
                }
                position.margin += marginRequired;
                _totalReservedMargin[account] += marginRequired;
            }
        }

        // While the account's quote value without the owed penalty share units is below its reserved
        // margin, a voluntary trade that realizes a loss may not lower that value / reserved margin,
        // so it cannot strip the backing of the account's other positions. The loss is charged to the
        // closing position's own margin at reserved / value per unit of value (lossMargin), which
        // keeps the ratio; this check is the backstop.
        if (backingValue < backingReserved) {
            (uint256 valueAfter, uint256 reservedAfter) = _reductionBacking(account, m.quoteToken, marketId);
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
            // An account whose quote value without its owed penalty share units was already below
            // its reserved margin (after a socialized loss or a quote dip) cannot meet that check, so
            // its reduction instead may not lower that value / reserved margin once the fee is paid:
            // de-risking stays open exactly when it matters, it never strips the backing of the
            // account's other positions, and the fee never comes out of the owed units.
            // Both checks run on the balance the fee left, valued as margin, so a haircut or the
            // vault's share rounding is counted exactly as it lowers that value.
            bool fromBalance = pureReduction && reduceValue < reduceReserved;
            _routeTradeFee(account, marketId, tradeFee, m, fromBalance);
            if (fromBalance) {
                (uint256 valueAfter, uint256 reservedAfter) = _reductionBacking(account, m.quoteToken, marketId);
                if (valueAfter * reduceReserved < reduceValue * reservedAfter) revert InsufficientQuoteCollateral();
            } else if (
                tradeFee > 0 || !pureReduction
                    || (m.feeBps == 0 && _owedUnits(account, m.quoteToken, marketId) != 0)
            ) {
                _ensureAvailableCollateral(account, 0, m.quoteToken, marketId);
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
            // the slice's margin takes the excess from the remaining size and is checked in full. The
            // fixed rounding charge on the realized PnL (2 * ceil(closed / 1e18) + 1 value-wei, above)
            // is not counted against the slice: it would exceed the margin of a slice of a few wei
            // and hold a tiny close of a position below its initial margin to the full check.
            bool onlyReduces = s0 != 0 && (s0 > 0) == (s1 > 0) && absS1 < absS0
                && (realized >= 0 || lossMargin <= sliceMargin + 2 * ((absS0 - absS1 + 1e18 - 1) / 1e18) + 1);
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

        // A voluntary close ends the healthy position's penalty episode before the trade
        // (settleAccountFunding), collecting what free collateral pays of its owed share; the rest
        // stays owed.
        // The close's own episode end (`kind` 3) runs once the trade has realized the position's PnL
        // and released its margin: while the account holds another open position on the quote token
        // the share must be collected in full (PenaltyShareNotCovered otherwise); the account's last
        // such position pays what its whole balance holds and only the rest is forgiven
        // (ClearingHouseLiquidation._endPenaltyEpisode). The share never outlives the position.
        if (s1 == 0 && !isLiquidation && liquidationPenaltyOwedUnits[account][marketId] != 0) {
            (bool ok, bytes memory ret) = address(this).call(
                abi.encodeWithSignature("endPenaltyEpisode(address,bytes32,uint256)", account, marketId, uint256(3))
            );
            if (!ok) assembly ("memory-safe") { revert(add(ret, 32), mload(ret)) }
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

    // =========================================================================
    // Helpers — moved exclusively from ClearingHouse
    // =========================================================================

    /// @dev An account holds at most MAX_ACTIVE_MARKETS open positions, so every loop over them
    ///      (funding settlement, its replay, the liquidatability scans) stays bounded in gas.
    function _addActiveMarket(address user, bytes32 marketId) internal {
        if (!_isMarketActive[user][marketId]) {
            if (_userActiveMarkets[user].length >= MAX_ACTIVE_MARKETS) revert TooManyActiveMarkets();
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


    /// @dev Settles funding debt carried by a position that a trade reduces. A partial reduction
    /// pays what the balance allows (_chargeToPot) and keeps the rest as debt. A close or flip
    /// settles all of it: a voluntary trade pays it from the position's margin plus the free
    /// collateral net of the owed penalty shares, and reverts beyond that; a liquidation pays it
    /// from the account's whole balance in the quote token, and the part the balance cannot pay,
    /// less the surplus share (dropped in value before the receivers' part is rounded up to units),
    /// goes through the shortfall waterfall into the market's pot (_coverShortfall with toPot). What is paid goes into the pot, the surplus share last.
    /// The voluntary cap bounds what the balance keeps (_capUnits), as in _chargeFunding, and never
    /// lets the owed penalty share units leave; only a liquidation's settlement may spend them.
    /// As in _chargeToPot, the position's funding rounding credit is taken off the debt first (the
    /// surplus share it covers is booked out of the pot, which holds the credit's units), what the
    /// debt's rounding up takes beyond it becomes the credit, and the surplus share's fraction of a
    /// unit is carried for the market (_bookSurplus).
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
            // The trade changed the backing, so a debit the owed units bound may pay again.
            position.sharedDebitAt = 0;
            _chargeToPot(account, marketId, position, quoteToken, debt, surplusX18);
            return 0;
        }
        uint256 credit = position.fundingRoundCreditX18;
        uint256 used = credit < debt ? credit : debt;
        debt -= used;
        credit -= used;
        uint256 owed = _pnlToQuoteUnits(debt, quoteToken, true);
        uint256 paid = owed;
        uint256 bu = _baseUnitOf(quoteToken);
        if (isLiquidation) {
            // A liquidation takes the balance first. What it cannot pay is the surplus share first
            // (the last part paid, which is dropped, in value), and only the receivers' part left
            // is rounded up to units for the shortfall waterfall: no unit is covered for a debt
            // that is all surplus share, and nothing is booked or credited beyond what is paid or
            // covered (no rounding credit is minted for a debt the balance did not pay in full).
            (uint256 take,) = _fitDebit(account, quoteToken, owed, ICollateralVault(vault).balanceOf(account, quoteToken));
            if (take < owed) {
                uint256 takeX18 = Calculations.mulDiv(take, 1e18, bu);
                uint256 inDebt = surplusX18 < debt ? surplusX18 : debt;
                uint256 receivers = debt - inDebt;
                // The share the credit covered stays booked; the unpaid share is dropped.
                surplusX18 -= inDebt - (takeX18 > receivers ? takeX18 - receivers : 0);
                paid = take;
                owed = take + (takeX18 < receivers ? _pnlToQuoteUnits(receivers - takeX18, quoteToken, true) : 0);
                debt = Calculations.mulDiv(owed, 1e18, bu);
            }
        }
        // The debt is paid in full (a voluntary trade reverts otherwise, a liquidation's shortfall is
        // covered into the pot), so the units beyond it are the new credit.
        credit += Calculations.mulDiv(owed, 1e18, bu) - debt;
        if (credit != position.fundingRoundCreditX18) position.fundingRoundCreditX18 = credit;
        uint256 surplusUnits = _takeSurplus(account, marketId, quoteToken, surplusX18, paid);
        if (owed == 0) return 0;
        if (isLiquidation) {
            _debitOrCover(account, marketId, quoteToken, owed, type(uint256).max, surplusUnits, true);
            return debt;
        }
        (uint256 available, uint256 balanceValue, uint256 value, uint256 reserved, uint256 owedUnits) =
            _debitBacking(account, quoteToken, marketId, true);
        // The debit's balance drop (share rounding can make it a unit larger) stays within the cap,
        // and the margin used is that of the value it removed. A debit the balance cannot pay reverts
        // (owed is at least one unit), so the balance was worth something.
        _debitOrCover(
            account, marketId, quoteToken, owed,
            _capUnits(quoteToken, _capX18(position.margin, value, reserved), available, value, owedUnits),
            surplusUnits, true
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
            uint256 units = _pnlToQuoteUnits(uint256(realized), quoteToken, false);
            // An uncovered liquidation shortfall (only possible once every balance on the token was
            // wiped out) left the losers' side short of what the winners are owed: while the book
            // stays wiped out, realized profit is credited only beyond what is left of it, so no
            // close mints a balance the vault holds no tokens for. Once deposits reopen (which
            // requires the vault to be solvent) what is left is dropped.
            uint256 left = uncoveredLeft[quoteToken];
            if (left != 0) {
                if (ICollateralVault(vault).wipedOut(quoteToken)) {
                    uint256 cut = left < units ? left : units;
                    uncoveredLeft[quoteToken] = left - cut;
                    units -= cut;
                } else {
                    uncoveredLeft[quoteToken] = 0;
                }
            }
            moved = _credit(account, quoteToken, units);
        } else {
            moved = _debitOrCover(account, marketId, quoteToken, _pnlToQuoteUnits(uint256(-realized), quoteToken, true), maxLossUnits, 0, false);
        }
    }

    /// @dev Debits `owed` token units from the account's balance, at most `maxUnits` of it. Beyond
    /// that a voluntary trade (a bounded `maxUnits`) reverts; a liquidation (unbounded) takes the
    /// whole balance and passes the rest to the shortfall waterfall (_coverShortfall). With `toPot`
    /// the debit is funding: `surplusUnits` (at most what the balance pays; the caller has dropped
    /// any unpaid surplus share) is booked to fundingSurplus, and the rest of what is paid goes
    /// into the market's pot. The balance is taken before the waterfall, so the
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

    /// @dev With `fromBalance` (an underbacked account's reduction, whose backing ratio the caller
    ///      checks on the balance the fee leaves) the fee is taken from the balance itself, as no free
    ///      collateral exists.
    function _routeTradeFee(address account, bytes32 marketId, uint256 fee, IMarketRegistry.Market memory m, bool fromBalance)
        internal
    {
        if (fee == 0 || m.feeRouter == address(0)) return;

        uint256 feeInQuoteDecimals = _notionalToQuoteUnits(fee, m.quoteToken);
        if (feeInQuoteDecimals == 0) return;
        // The fee never spends the owed penalty share units (_spendableUnits): its balance drop, which
        // share rounding can make a unit larger, stays within the units beyond them, or it reverts.
        uint256 spendable = _spendableUnits(account, m.quoteToken, marketId, ICollateralVault(vault).balanceOf(account, m.quoteToken));
        // What is pushed or booked is what the router's balance can give back (_creditedUnits): after
        // a socialization the vault mints the router's shares rounded down and burns rounded up.
        (uint256 idx, uint256 sh) = _sharesBefore(m.feeRouter, m.quoteToken);
        if (fromBalance) {
            (uint256 take,) = _fitDebit(account, m.quoteToken, feeInQuoteDecimals, spendable);
            if (take < feeInQuoteDecimals) revert InsufficientQuoteCollateral();
            ICollateralVault(vault).seize(account, m.feeRouter, m.quoteToken, feeInQuoteDecimals);
            feeInQuoteDecimals = _creditedUnits(m.feeRouter, m.quoteToken, idx, sh, feeInQuoteDecimals);
            (bool pushed,) = address(this).call(
                abi.encodeWithSignature(
                    "pushFee(address,address,uint256,bool)", m.feeRouter, m.quoteToken, feeInQuoteDecimals, false
                )
            );
            if (!pushed) _bookPending(m.feeRouter, m.quoteToken, feeInQuoteDecimals, false);
            return;
        }

        // The fee is booked to the router's vault balance first. Withdrawing it to the router and
        // splitting it run as one self-call (ClearingHouse.pushFee); if that fails (withdrawals or
        // the token paused, a blacklisted router or fund) the fee stays booked for sweepFees, so the
        // trade itself never reverts on the push.
        (uint256 seized, uint256 shortfall) =
            _collectQuote(account, m.feeRouter, m.quoteToken, feeInQuoteDecimals, spendable);
        if (!(shortfall == 0)) revert InsufficientQuoteForFee();
        seized = _creditedUnits(m.feeRouter, m.quoteToken, idx, sh, seized);
        (bool ok,) = address(this).call(
            abi.encodeWithSignature("pushFee(address,address,uint256,bool)", m.feeRouter, m.quoteToken, seized, false)
        );
        if (!ok) _bookPending(m.feeRouter, m.quoteToken, seized, false);
    }

    /// @dev Value of the account's quote balance without the penalty share units it owes on the token
    ///      (_owedUnits), not floored at the reserved margin, and the reserved margin.
    function _reductionBacking(address account, address quoteToken, bytes32 marketId)
        internal
        view
        returns (uint256 value, uint256 reserved)
    {
        uint256 balance = ICollateralVault(vault).balanceOf(account, quoteToken);
        uint256 owed = _owedUnits(account, quoteToken, marketId);
        value = balance > owed ? _quoteValueX18(quoteToken, balance - owed) : 0;
        reserved = _reservedMarginForToken(account, quoteToken);
    }

    /// @dev Requires the quote balance, without the penalty share units still owed on the quote token
    ///      (_owedUnits), to be worth at least the reserved margin + amount (as ClearingHouse.addMargin).
    ///      With amount 0 it still checks that the reserved margin and the owed units are backed.
    function _ensureAvailableCollateral(address account, uint256 amount, address quoteToken, bytes32 marketId)
        internal
        view
    {
        uint256 quoteBalance = ICollateralVault(vault).balanceOf(account, quoteToken);
        uint256 owed = _owedUnits(account, quoteToken, marketId);
        if (
            quoteBalance < owed
                || _quoteValueX18(quoteToken, quoteBalance - owed) < _reservedMarginForToken(account, quoteToken) + amount
        ) {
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
        uint256 amount,
        uint256 spendable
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
            // Nor the owed penalty share units (balance - spendable, _spendableUnits), taken off the
            // free units as units, as _unowedFreeUnits does.
            uint256 owed = balance > spendable ? balance - spendable : 0;
            available = available > owed ? available - owed : 0;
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
