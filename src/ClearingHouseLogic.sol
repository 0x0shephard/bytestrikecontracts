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

    /// @dev Forwards the functions that live in ClearingHouseViews (the views, fillOpen, removeMargin,
    ///      and the open-interest and close-fill checks). Intended to be reached through ClearingHouse's
    ///      delegatecall so the second delegatecall keeps ClearingHouse's storage, msg.sender and
    ///      address(this); the module can also be called directly, in which case calls operate only on
    ///      this module's own empty storage.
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

    uint256 private constant MAX_ACTIVE_MARKETS = 12;

    function applyTrade(
        address account,
        bytes32 marketId,
        int256 baseDelta,
        int256 quoteDelta,
        bool isLiquidation,
        uint256 closeQuote
    ) external returns (uint256 tradeFee) {
        if (positions[account][marketId].size != 0 && !_settledNow(account, marketId)) {
            revert QuoteOracleUnavailable();
        }
        return _applyTrade(account, marketId, baseDelta, quoteDelta, isLiquidation, closeQuote);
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
    ) internal returns (uint256 tradeFee) {
        IClearingHouse.PositionView storage position = positions[account][marketId];
        _syncFundingEpoch(account, marketId, position);
        int256 s0 = position.size;
        int256 s1 = s0 + baseDelta;
        uint256 absBaseDelta = uint256(baseDelta >= 0 ? baseDelta : -baseDelta);
        uint256 absS0 = uint256(s0 >= 0 ? s0 : -s0);
        uint256 absS1 = uint256(s1 >= 0 ? s1 : -s1);
        uint256 absQuote = uint256(quoteDelta >= 0 ? quoteDelta : -quoteDelta);

        uint256 execPxX18 = Calculations.mulDiv(absQuote, 1e18, absBaseDelta);

        IMarketRegistry.Market memory m = _readMarket(marketId);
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
            // A flip filled as two swaps prices each leg at its own fill (even when leg-1 quote is 0).
            uint256 closePxX18 = flips ? Calculations.mulDiv(closeQuote, 1e18, absS0) : execPxX18;
            realized = Calculations.pnlX18(position.entryPriceX18, closePxX18, reduceAmt, s0 > 0);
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
        // protocol penalty share units still owed on the quote token (_debitCapUnits), which stay in the
        // balance until their episode ends; a larger loss reverts normally, except during a quote-token
        // wipe-out (`wipedOut`) where a pure reduction (partial or full close via `closePosition` or
        // `openPosition`) pulls the remainder directly from the trader's wallet (`_payFromWallet`). Taken before the position changes
        // (a full close drops the market from the reserved total, which would count its margin twice). The cap bounds what the balance keeps
        // (_debitCapUnits), as in _chargeFunding. The realized loss uses the nominal margin of the value
        // the debit removed from the balance (_marginUsed), not its par amount.
        uint256 lossCapUnits = type(uint256).max;
        uint256 lossMargin;
        uint256 lossUnits;
        uint256 lossAvailable;
        uint256 lossValue;
        uint256 lossReserved;
        uint256 lossNet;
        uint256 lossSelfU;
        uint256 lossTotalU;
        uint256 lossOwed;
        if (realized < 0) {
            (lossAvailable, lossValue, lossReserved, lossOwed) =
                _debitBacking(account, m.quoteToken, marketId, !isLiquidation);
            lossUnits = _pnlToQuoteUnits(uint256(-realized), m.quoteToken, true);
            if (!isLiquidation) {
                (lossCapUnits, lossNet, lossSelfU, lossTotalU) = _debitCapUnits(
                    account, marketId, m.quoteToken, position.margin, lossAvailable, lossValue, lossReserved, lossOwed
                );
                // A loss whose whole units exceed the cap only by its round-up may also burn the one
                // extra unit a sub-RAY loss index takes; the backing checks below allow only that.
                if (lossCapUnits <= lossUnits && lossUnits <= lossCapUnits + 1) {
                    uint256 unowed = _subFloor(lossAvailable, lossOwed);
                    lossCapUnits = lossUnits + 1 < unowed ? lossUnits + 1 : unowed;
                }
                if (lossOwed == 0 || lossNet >= lossReserved) {
                    _clearUnowedSpend(account, m.quoteToken);
                }
            }
        }
        uint256 x0 = _unowedSpend[account][marketId].marginSpent;
        uint256 u0 = _subFloor(position.margin, x0);
        bool pureReduction = (s0 > 0 && s1 >= 0 && s1 < s0) || (s0 < 0 && s1 <= 0 && s1 > s0);
        if (absS1 != 0 && !pureReduction && position.entryPriceX18 == 0) revert AmountZero();
        uint256[3] memory pre;
        if (pureReduction && !isLiquidation) {
            pre = _reductionBacking(account, m.quoteToken, marketId);
        }

        position.size = s1;
        // A voluntary trade happens while the position is healthy—or, under L-2, as a voluntary full
        // close when liquidatable solely due to funding/holding-fee debt with `eff >= mm`: either way,
        // any later liquidation is a new episode, and the penalty cap is shared out again over the
        // size the position then has.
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

        if ((s1 > 0 && s0 <= 0) || (s1 < 0 && s0 >= 0)) {
            bool l = s1 > 0;
            position.lastFundingPayIndex = _vammUint(
                m.vamm, l ? IVAMM.cumulativeLongPayPerUnitX18.selector : IVAMM.cumulativeShortPayPerUnitX18.selector
            );
            position.lastFundingReceiveIndex = _vammUint(
                m.vamm, l ? IVAMM.cumulativeLongReceivePerUnitX18.selector : IVAMM.cumulativeShortReceivePerUnitX18.selector
            );
            position.lastFundingSurplusIndex = _vammUint(
                m.vamm, l ? IVAMM.cumulativeLongSurplusPerUnitX18.selector : IVAMM.cumulativeShortSurplusPerUnitX18.selector
            );
        }

        if (s0 == 0 && s1 != 0) {
            _addActiveMarket(account, marketId);
        } else if (s1 == 0) {
            _removeActiveMarket(account, marketId);
        }

        // A realized profit backs margin at the haircut value of what the balance actually grew by, as
        // the margin checks value the balance, so the credit never leaves reserved margin unbacked.
        uint256 creditValue;
        uint256 creditedUnits;
        uint256 haircutUnits;
        bool walletPaid;
        // On a pure reduction: the value the realized loss's debit took beyond the loss itself (its
        // round-up to a whole unit and a sub-RAY burn), which the backing checks allow. On a flip:
        // the kept margin above the new position's requirement (set below).
        uint256 flipExcess;
        if (realized != 0) {
            // Normally only a liquidation may realize a loss beyond the account's vault balance or the
            // cap above; during a quote-token wipe-out (`wipedOut`), however, a voluntary pure reduction
            // can also realize a loss exceeding the vault balance/cap, with the trader's wallet paying
            // the remainder (`_payFromWallet`).
            uint256 moved;
            (moved, haircutUnits, walletPaid) =
                _settleTradePnL(account, marketId, m.quoteToken, realized, lossCapUnits, pureReduction);
            if (realized > 0) {
                creditedUnits = moved;
                creditValue = _creditValueX18(m.quoteToken, moved);
            } else if (!isLiquidation) {
                if (pureReduction) flipExcess = _debitSlack(m.quoteToken, moved, uint256(-realized));
                // Voluntary trades settle realized loss completely (vault + optional wallet top-up during
                // wipe-out). Margin is charged only for the actual vault balance drop (`moved`), never
                // for tokens pulled directly from the wallet.
                if (moved == 0) {
                    lossMargin = 0;
                } else if (pureReduction && pre[1] < pre[2]) {
                    uint256 netAfter = _reductionBacking(account, m.quoteToken, marketId)[1];
                    lossMargin = pre[1] == 0 ? 0 : _marginUsed(pre[1], netAfter, pre[2]);
                } else {
                    lossMargin = lossValue == 0 ? 0 : _marginUsed(lossValue, _balanceValue(account, m.quoteToken), lossReserved);
                }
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

        uint256 lossW;
        if (realized > 0) {
            position.margin += creditValue;
            _totalReservedMargin[account] += creditValue;
        } else if (realized < 0) {
            // The closed slice's own margin absorbs its loss; only the excess is charged to the
            // margin of the size that stays open.
            uint256 loss = _subFloor(lossMargin, sliceMargin);
            _reduceMargin(account, marketId, position, loss);
            if (!isLiquidation && absS1 != 0 && !flip && lossOwed != 0 && lossNet < lossReserved) {
                uint256 availAfter = _vaultBalance(account, m.quoteToken);
                uint256 netAfter = availAfter > lossOwed ? _quoteValueX18(m.quoteToken, availAfter - lossOwed) : 0;
                uint256 d = _subFloor(lossNet, netAfter);
                if (d != 0 && lossNet != 0) {
                    lossW = lossNet < lossTotalU ? Calculations.mulDivRoundingUp(d, lossTotalU, lossNet) : d;
                }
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
            if (isLiquidation && absS1 != 0 && position.fundingDebt != 0) {
                _settleFundingDebt(account, marketId, position, m.quoteToken, false, true, 0);
            }
            uint256 liqCurU;
            bool liqHasU;
            if (isLiquidation && absS1 != 0 && !flip) {
                uint256 curX = _unowedSpend[account][marketId].marginSpent;
                if (curX != 0) {
                    liqHasU = true;
                    liqCurU = _subFloor(position.margin, curX);
                }
            }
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
                marginRelease = Calculations.mulDiv(position.margin, reduceAmt, absS0);
            }
            position.margin -= marginRelease;
            _totalReservedMargin[account] -= marginRelease;

            if (!isLiquidation && reducing && !flip && absS1 != 0 && (x0 != 0 || lossW != 0)) {
                uint256 uScaled = Calculations.mulDiv(u0, absS1, absS0);
                uint256 uLoss = _subFloor(u0, lossW);
                uint256 uAfter = uScaled < uLoss ? uScaled : uLoss;
                uint256 newX = _subFloor(position.margin, uAfter);
                if (newX != _unowedSpend[account][marketId].marginSpent) {
                    _unowedSpend[account][marketId].marginSpent = newX;
                }
            } else if (liqHasU) {
                uint256 uAfter = Calculations.mulDiv(liqCurU, absS1, absS0);
                _unowedSpend[account][marketId].marginSpent = _subFloor(position.margin, uAfter);
            }

            // Funding debt carried on the side being reduced is paid from the balance, which now
            // includes any profit this trade realized.
            if (position.fundingDebt != 0) {
                uint256 used = _settleFundingDebt(
                    account, marketId, position, m.quoteToken, absBaseDelta >= absS0, isLiquidation, creditedUnits
                );
                // A flip pays the whole debt (a voluntary trade reverts otherwise) from the balance
                // backing the kept margin, so the margin drops by the nominal margin the tokens paid used.
                if (flip) _reduceMargin(account, marketId, position, used);
            }
            if (absS1 == 0 || flip) delete _unowedSpend[account][marketId];

            if (flip) {
                uint256 openAmt = absBaseDelta - absS0;
                uint256 markPrice = _markPrice(IVAMM(m.vamm));
                uint256 oraclePrice = _getRiskPrice(m);
                uint256 imrPrice = markPrice > oraclePrice ? markPrice : oraclePrice;
                uint256 openNotional = Calculations.mulDivRoundingUp(openAmt, imrPrice, 1e18);
                uint256 newReq = Calculations.mulDivRoundingUp(openNotional, rp.imrBps, BPS_DENOMINATOR)
                    + _sliceLoss(s1 > 0, position.entryPriceX18, openAmt, oraclePrice);
                // Only what the kept margin is short of the new position's requirement is reserved.
                if (newReq > position.margin) {
                    uint256 marginRequired = newReq - position.margin;
                    if (!isLiquidation) _ensureAvailableCollateral(account, marginRequired, m.quoteToken, marketId);
                    position.margin += marginRequired;
                    _totalReservedMargin[account] += marginRequired;
                } else {
                    flipExcess = position.margin - newReq;
                }
            }
        }

        // While the account's gross quote value is below its reserved margin, a voluntary trade that
        // realizes a loss may not lower value / reserved margin.
        if (!isLiquidation && realized < 0 && lossValue < lossReserved) {
            (uint256 valueAfter, uint256 reservedAfter) = _quoteBacking(account, m.quoteToken);
            if ((valueAfter + (pureReduction ? flipExcess : 0)) * lossReserved < lossValue * reservedAfter) {
                revert BackingRatioLowered();
            }
        }

        if (!isLiquidation && absBaseDelta > 0) {
            tradeFee = _chargeAndCheckTradeFee(account, marketId, m, position, absQuote, pureReduction, flip, flipExcess, pre);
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
                    uint256 vaultBal = _vaultBalance(account, m.quoteToken);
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
            // the slice's margin takes the excess from the remaining size and is checked in full,
            // except when a wipeout pure reduction settled the remainder from the trader's wallet
            // (`walletPaid`), which still must pass the maintenance check below. The fixed rounding
            // charge on the realized PnL (2 * ceil(closed / 1e18) + 1 value-wei, above), as collected
            // in whole quote units and as margin at the backing the loss was charged at (lossMargin),
            // is not counted against the slice: it exceeds the margin of a slice of a few wei and
            // would hold a tiny close of a position below its initial margin to the full check.
            bool onlyReduces = s0 != 0 && (s0 > 0) == (s1 > 0) && absS1 < absS0
                && (
                    realized >= 0
                        || lossMargin
                            <= sliceMargin
                                + _chargeMargin(
                                    Calculations.mulDiv(
                                        _pnlToQuoteUnits(2 * ((absS0 - absS1 + 1e18 - 1) / 1e18) + 1, m.quoteToken, true) + 1,
                                        1e18,
                                        _baseUnitOf(m.quoteToken)
                                    ),
                                    pureReduction && pre[1] < pre[2] ? pre[1] : lossValue,
                                    lossReserved
                                ) || (pureReduction && walletPaid)
                );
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
        // The close's own episode end (`kind` 3) runs once a full close (`s1 == 0`) has realized the
        // position's PnL and released its margin: while the account holds another open position on the
        // quote token the share must be collected in full (or up to 1 raw unit less when `_vaultIndex
        // < 1e27`, PenaltyShareNotCovered otherwise); the account's last such position pays what its
        // whole balance holds and only the rest is forgiven (ClearingHouseLiquidation._endPenaltyEpisode).
        // The share never outlives a full close to zero (`s1 == 0`), but DOES survive a flip (`s1 != 0`),
        // staying owed on the flipped position in `marketId` until collected, fully closed, or cleared
        // by a quote-token wipe-out.
        if (s1 == 0 && !isLiquidation && _owedOf(account, marketId, m.quoteToken) != 0) {
            (bool ok, bytes memory ret) = address(this).call(
                abi.encodeWithSignature("endPenaltyEpisode(address,bytes32,uint256)", account, marketId, uint256(3))
            );
            if (!ok) assembly ("memory-safe") { revert(add(ret, 32), mload(ret)) }
        }

        if (s1 == 0 && _wipeoutState[m.quoteToken].hole > 0 && !_hasOpenInterest(m.quoteToken)) {
            _wipeoutState[m.quoteToken].hole = 0;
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

        if (haircutUnits != 0) {
            tradeFee += Calculations.mulDivRoundingUp(haircutUnits, 1e18, _baseUnitOf(m.quoteToken));
        }
    }

    function _hasOpenInterest(address quoteToken) internal view returns (bool) {
        bytes32[] memory ids = _marketIds(quoteToken);
        for (uint256 i = 0; i < ids.length; i++) {
            if (totalLongOI[ids[i]] != 0 || totalShortOI[ids[i]] != 0) return true;
        }
        return false;
    }

    // =========================================================================
    // Helpers — moved exclusively from ClearingHouse
    // =========================================================================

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
    /// collateral net of the owed penalty shares, and can also spend realized profit from the trade
    /// (`creditedUnits`, net of owed penalty share units) beyond that debit cap; it reverts beyond
    /// that (except a full close during a quote-token wipe-out, which pulls any remainder from the
    /// trader's wallet via _payFromWallet). A liquidation pays it from the account's whole balance in
    /// the quote token, and the part the balance cannot pay, less the surplus share (dropped), goes
    /// through the shortfall waterfall into the market's pot (_coverShortfall with toPot). What is
    /// paid goes into the pot, the surplus share last.
    /// The voluntary cap bounds what the balance keeps (`max(_debitCapUnits, min(creditedUnits,
    /// available - owedUnits))`), as in _chargeFunding except for the realized-profit room, and never
    /// lets the owed penalty share units leave; only a liquidation's settlement may spend them.
    /// As in _chargeToPot, the position's funding rounding credit is taken off the debt first (the
    /// surplus share it covers is booked out of the pot, which holds the credit's units), what the
    /// debt's rounding up takes beyond it becomes the credit, and unbooked surplus is carried for
    /// the market (_bookPot).
    /// Returns the nominal margin a voluntary close or flip used to pay the debt (_marginUsed, on the
    /// value the debit removed), which a flip cuts from the margin it keeps.
    function _settleFundingDebt(
        address account,
        bytes32 marketId,
        IClearingHouse.PositionView storage position,
        address quoteToken,
        bool closesSide,
        bool isLiquidation,
        uint256 creditedUnits
    ) internal returns (uint256 marginUsed) {
        _syncFundingEpoch(account, marketId, position);
        uint256 debt = position.fundingDebt;
        if (debt == 0) return 0;
        uint256 surplusX18 = position.fundingDebtSurplus;
        position.fundingDebt = 0;
        position.fundingDebtSurplus = 0;
        if (!closesSide) {
            _chargeToPot(account, marketId, position, quoteToken, debt, surplusX18);
            return 0;
        }
        uint256 credit = position.fundingRoundCreditX18;
        uint256 used = credit < debt ? credit : debt;
        debt -= used;
        uint256 owed = _pnlToQuoteUnits(debt, quoteToken, true);
        uint256 paid;
        uint256 walletPaid;
        uint256 unpaidX18;
        if (owed != 0) {
            if (isLiquidation) {
                (paid,) = _fitDebit(account, quoteToken, owed, _vaultBalance(account, quoteToken));
                if (paid != 0) ICollateralVault(vault).settlePnL(account, quoteToken, -int256(paid));
                if (paid < owed) {
                    uint256 paidX18 = Calculations.mulDiv(paid, 1e18, _baseUnitOf(quoteToken));
                    unpaidX18 = _subFloor(debt, paidX18);
                }
            } else {
                (uint256 available, uint256 balanceValue, uint256 reserved, uint256 owedUnits) =
                    _debitBacking(account, quoteToken, marketId, true);
                (uint256 cap,,,) = _debitCapUnits(
                    account, marketId, quoteToken, position.margin, available, balanceValue, reserved, owedUnits
                );
                uint256 unowedAvail = _subFloor(available, owedUnits);
                uint256 creditRoom = creditedUnits < unowedAvail ? creditedUnits : unowedAvail;
                uint256 effectiveCap = cap > creditRoom ? cap : creditRoom;
                uint256 room = available < effectiveCap ? available : effectiveCap;
                (paid,) = _fitDebit(account, quoteToken, owed, room);
                if (paid < owed) {
                    walletPaid = owed - paid;
                    _payFromWallet(account, marketId, quoteToken, walletPaid, false);
                }
                if (paid != 0) {
                    ICollateralVault(vault).settlePnL(account, quoteToken, -int256(paid));
                    if (balanceValue != 0) {
                        marginUsed = _marginUsed(balanceValue, _balanceValue(account, quoteToken), reserved);
                    }
                }
            }
        }
        uint256 totalPaid = paid + walletPaid;
        uint256 newCredit = credit - used + _roundingExcessX18(totalPaid, debt, unpaidX18, quoteToken);
        _setRoundCredit(marketId, position, newCredit);
        uint256 dropped = surplusX18 < unpaidX18 ? surplusX18 : unpaidX18;
        _bookPot(account, marketId, quoteToken, surplusX18 - dropped, totalPaid);
        if (unpaidX18 > dropped) {
            uint256 creditCap = _wipeoutState[quoteToken].hole < 0 ? _excess(quoteToken) : 0;
            _coverShortfall(
                marketId, account, _pnlToQuoteUnits(unpaidX18 - dropped, quoteToken, true), true, creditCap
            );
        }
        if (isLiquidation) return debt;
    }

    function _excess(address quoteToken) internal view returns (uint256) {
        uint256 held = _recognizedCustody(quoteToken);
        uint256 claims = ICollateralVault(vault).totalBalances(quoteToken);
        bytes32[] memory ids = _marketIds(quoteToken);
        for (uint256 i = 0; i < ids.length; i++) {
            claims += fundingPot[ids[i]] + fundingSurplus[ids[i]];
        }
        return _subFloor(held, claims);
    }

    function _settleTradePnL(
        address account,
        bytes32 marketId,
        address quoteToken,
        int256 realized,
        uint256 maxLossUnits,
        bool pureReduction
    ) internal returns (uint256 moved, uint256 haircut, bool paidWallet) {
        if (realized > 0) {
            uint256 want = _pnlToQuoteUnits(uint256(realized), quoteToken, false);
            if (want != 0 && _wipedOut(quoteToken)) {
                uint256 avail = _excess(quoteToken);
                if (want > avail) {
                    haircut = want - avail;
                    want = avail;
                    int256 h = _wipeoutState[quoteToken].hole;
                    require(haircut <= uint256(h - int256(type(int128).min)), "Wipeout hole underflow");
                    _wipeoutState[quoteToken].hole = int128(h - int256(haircut));
                    if (h > 0) {
                        uint256 absorb = haircut < uint256(h) ? haircut : uint256(h);
                        IClearingHouse.ShortfallStats storage st = shortfallStats[quoteToken];
                        uint256 statAbsorb = absorb < st.uncovered ? absorb : st.uncovered;
                        st.uncovered -= statAbsorb;
                        st.socialized += statAbsorb;
                    }
                    emit IClearingHouse.ProfitHaircut(account, marketId, quoteToken, haircut);
                }
            }
            moved = _credit(account, quoteToken, want);
        } else {
            (moved, paidWallet) = _debitOrCover(
                account,
                marketId,
                quoteToken,
                _pnlToQuoteUnits(uint256(-realized), quoteToken, true),
                maxLossUnits,
                pureReduction
            );
        }
    }

    /// @dev Pulls exact quote-token `units` directly from `account`'s wallet into `vault` (minting
    ///      0 vault shares and recording recognized custody) to settle a voluntary close's
    ///      realized loss (or full close's funding debt) while `quoteToken` is wiped out and deposits are paused.
    function _payFromWallet(address account, bytes32 marketId, address quoteToken, uint256 units, bool allowPartial)
        internal
    {
        ICollateralVault cv = ICollateralVault(vault);
        if ((!allowPartial && positions[account][marketId].size != 0) || !_wipedOut(quoteToken)) {
            revert InsufficientQuoteCollateral();
        }
        uint256 beforeBal = cv.totalOf(quoteToken);
        _safeTransferFrom(quoteToken, account, vault, units);
        uint256 afterBal = cv.totalOf(quoteToken);
        uint256 received = _subFloor(afterBal, beforeBal);
        if (received < units) revert InsufficientQuoteCollateral();
        cv.recordIn(quoteToken, received);
    }

    function _debitOrCover(
        address account,
        bytes32 marketId,
        address quoteToken,
        uint256 owed,
        uint256 maxUnits,
        bool allowPartial
    ) internal returns (uint256 drop, bool paidWallet) {
        uint256 room = _vaultBalance(account, quoteToken);
        if (room > maxUnits) room = maxUnits;
        uint256 take;
        (take, drop) = _fitDebit(account, quoteToken, owed, room);
        uint256 shortUnits;
        if (owed > take) {
            if (maxUnits != type(uint256).max) {
                _payFromWallet(account, marketId, quoteToken, owed - take, allowPartial);
                paidWallet = true;
                owed = take;
            } else {
                shortUnits = owed - take;
                owed = take;
            }
        }
        if (owed != 0) ICollateralVault(vault).settlePnL(account, quoteToken, -int256(owed));
        if (shortUnits != 0) {
            _coverShortfall(marketId, account, shortUnits, false, type(uint256).max);
        }
    }

    function _syncFundingEpoch(address account, bytes32 id, IClearingHouse.PositionView storage) internal override {
        IClearingHouse.FundingState storage fs = _fundingState[id];
        if (fs.accountEpoch[account] == fs.epoch) return;
        (bool ok, bytes memory ret) = _views.delegatecall(
            abi.encodeWithSignature("syncFundingEpoch(address,bytes32)", account, id)
        );
        if (!ok) assembly ("memory-safe") { revert(add(ret, 32), mload(ret)) }
    }

    /// @dev The shortfall waterfall (ClearingHouseViews.coverShortfall), run by delegatecall to the
    ///      views module in this storage context. Reached only from a liquidation.
    function _coverShortfall(
        bytes32 marketId,
        address account,
        uint256 units,
        bool toPot,
        uint256 creditCap
    ) internal {
        (bool ok, bytes memory ret) = _views.delegatecall(
            abi.encodeWithSignature(
                "coverShortfall(bytes32,address,uint256,bool,uint256)", marketId, account, units, toPot, creditCap
            )
        );
        if (!ok) assembly ("memory-safe") { revert(add(ret, 32), mload(ret)) }
    }

    /// @dev Value a debit of `exactX18` took beyond itself when `units` left the balance, valued as the
    ///      backing checks value the balance (par less the haircut): its round-up to a whole unit and
    ///      the extra unit a sub-RAY loss index burns, plus 1 wei for the valuation's floor.
    function _debitSlack(address quoteToken, uint256 units, uint256 exactX18) internal view returns (uint256) {
        (, uint256 h,) = _quoteParams(quoteToken);
        return _subFloor(
            _quoteValueX18(quoteToken, units) + 1, Calculations.mulDiv(exactX18, BPS_DENOMINATOR - h, BPS_DENOMINATOR)
        );
    }

    function _chargeAndCheckTradeFee(
        address account,
        bytes32 marketId,
        IMarketRegistry.Market memory m,
        IClearingHouse.PositionView storage position,
        uint256 absQuote,
        bool pureReduction,
        bool flip,
        uint256 flipExcess,
        uint256[3] memory pre
    ) internal returns (uint256 tradeFee) {
        bool wiped = _wipedOut(m.quoteToken);
        if (m.feeBps > 0 && !(pureReduction && wiped)) {
            tradeFee = Calculations.mulDivRoundingUp(absQuote, m.feeBps, BPS_DENOMINATOR);
        }
        bool short = pureReduction && pre[1] < pre[2];
        uint256 feeShBefore;
        uint256 feeBalBefore;
        uint256 slack = short ? flipExcess : 0;
        bool feeSeized;
        if (tradeFee > 0 && m.feeRouter != address(0)) {
            uint256 feeUnits = _pnlToQuoteUnits(tradeFee, m.quoteToken, true);
            if (feeUnits > 0) {
                uint256 bal = _vaultBalance(account, m.quoteToken);
                uint256 spendable = _spendableUnits(account, m.quoteToken, marketId, bal);
                (uint256 take,) = _fitDebit(account, m.quoteToken, feeUnits, spendable);
                if (take < feeUnits) {
                    if (short) revert InsufficientQuoteCollateral();
                    revert InsufficientQuoteForFee();
                }
                feeShBefore = _vaultShares(m.feeRouter, m.quoteToken);
                feeBalBefore = _vaultBalance(m.feeRouter, m.quoteToken);
                ICollateralVault(vault).seize(account, m.feeRouter, m.quoteToken, feeUnits);
                feeSeized = true;
                if (short) slack += _debitSlack(m.quoteToken, bal - _vaultBalance(account, m.quoteToken), tradeFee);
            }
        }
        if (short) {
            // An under-backed pure reduction may not lower the account's backing ratio, its loss and
            // fee included, beyond the rounding of their debits (`slack`).
            uint256[3] memory post = _reductionBacking(account, m.quoteToken, marketId);
            if (
                (pre[0] < pre[2] && post[0] + slack < Calculations.mulDiv(pre[0], post[2], pre[2]))
                    || post[1] + slack + pre[2] + 2 < pre[1] + post[2]
            ) revert InsufficientQuoteCollateral();
        } else {
            if (flip && flipExcess != 0) {
                uint256[3] memory post = _reductionBacking(account, m.quoteToken, marketId);
                if (post[2] > post[1]) {
                    uint256 release = post[2] - post[1];
                    if (release > flipExcess) release = flipExcess;
                    position.margin -= release;
                    _totalReservedMargin[account] -= release;
                }
            }
            if (
                tradeFee > 0 || !pureReduction
                    || (tradeFee == 0 && (!wiped || position.size != 0) && _owedUnits(account, m.quoteToken, marketId) != 0)
            ) {
                _ensureAvailableCollateral(account, 0, m.quoteToken, marketId);
            }
        }
        if (feeSeized) _pushOrBook(m.feeRouter, m.quoteToken, feeShBefore, feeBalBefore, false);
    }

    /// @dev [grossValue, unowedNetValue, reservedMargin] for an account on `quoteToken`.
    function _reductionBacking(address account, address quoteToken, bytes32 marketId)
        internal
        view
        returns (uint256[3] memory b)
    {
        uint256 balance = _vaultBalance(account, quoteToken);
        uint256 owed = _owedUnits(account, quoteToken, marketId);
        b[0] = balance == 0 ? 0 : _quoteValueX18(quoteToken, balance);
        b[1] = balance > owed ? _quoteValueX18(quoteToken, balance - owed) : 0;
        b[2] = _reservedMarginForToken(account, quoteToken);
    }

    /// @dev Requires the quote balance, without the penalty share units still owed on the quote token
    ///      (_owedUnits), to be worth at least the reserved margin + amount (as ClearingHouse.addMargin).
    ///      With amount 0 it still checks that the reserved margin and the owed units are backed.
    function _ensureAvailableCollateral(address account, uint256 amount, address quoteToken, bytes32 marketId)
        internal
        view
    {
        uint256 quoteBalance = _vaultBalance(account, quoteToken);
        uint256 owed = _owedUnits(account, quoteToken, marketId);
        if (
            quoteBalance < owed
                || _quoteValueX18(quoteToken, quoteBalance - owed) < _reservedMarginForToken(account, quoteToken) + amount
        ) {
            revert InsufficientQuoteCollateral();
        }
    }

    /// @dev Price the initial margin of a trade is taken at: the higher of mark and index.
    function _imrPrice(address vamm, uint256 oraclePrice) internal view returns (uint256) {
        uint256 markPrice = _markPrice(IVAMM(vamm));
        return markPrice > oraclePrice ? markPrice : oraclePrice;
    }

    /// @dev Margin `v` of value takes when charged to a balance worth `backing` against `reserved`
    ///      margin, rounded up as _marginUsed rounds it.
    function _chargeMargin(uint256 v, uint256 backing, uint256 reserved) internal pure returns (uint256) {
        return backing != 0 && backing < reserved ? Calculations.mulDivRoundingUp(v, reserved, backing) : v;
    }

    /// @dev Loss at `indexX18` of `qty` base just filled at `pxX18` on the long (`isLong`) or short
    /// side, rounded up; 0 if the fill is no worse than the index.
    function _sliceLoss(bool isLong, uint256 pxX18, uint256 qty, uint256 indexX18) internal pure returns (uint256) {
        if (isLong ? pxX18 <= indexX18 : pxX18 >= indexX18) return 0;
        return Calculations.mulDivRoundingUp(isLong ? pxX18 - indexX18 : indexX18 - pxX18, qty, 1e18);
    }

}
