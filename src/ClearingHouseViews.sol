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

/// @notice ClearingHouse views and margin steps moved out of ClearingHouseLogic for contract size.
/// @dev Deployed by ClearingHouseLogic's constructor and reached through its fallback, i.e. always by
///      delegatecall in ClearingHouse's storage context.
contract ClearingHouseViews is ClearingHouseLogicBase {
    error LiquidationPriceOutOfBand(uint256 markPriceX18, uint256 indexPriceX18);
    error MarketNotActive();
    error InsufficientMargin();
    error WouldBeLiquidatable();
    error MarginBelowPenalty();
    error MarginTopUpLocked();
    error ExceedsMarginTopUp();

    /// @notice 1 if a position of the account on `quoteToken`, other than the one in `skip`, is
    ///         liquidatable (ClearingHouse.isLiquidatable); otherwise 2 if `mode` skipped a position,
    ///         else 0.
    /// @dev Delegatecall target of ClearingHouse._hasLiquidatable. Mode 0 (withdraw, openPosition)
    ///      reads every position and reverts if an index cannot be read. Mode 1 (addMargin) skips a
    ///      position whose index cannot be read; mode 2 (closePosition) also skips a liquidatable
    ///      position on a paused market. No keeper can liquidate a skipped position until its index or
    ///      market is back, so it does not block the call.
    ///      Mode 3 (withdraw, after the vault call) is mode 0 after a backing check: the balance left
    ///      must still hold the penalty share units the account owes on the token (_owedUnits) and,
    ///      without them, stay worth the margin reserved on the token, else
    ///      InsufficientQuoteCollateral. A share not collected yet stays backed until it is paid.
    ///      Without reserved margin the balance is not valued (the owed units are compared as units),
    ///      so a token without positions leaves while its price is down.
    function hasLiquidatable(address account, address quoteToken, bytes32 skip, uint256 mode)
        public
        view
        returns (uint256 result)
    {
        if (mode == 3) {
            uint256 reserved = _reservedMarginForToken(account, quoteToken);
            uint256 owed = _owedUnits(account, quoteToken, skip);
            if (reserved != 0 || owed != 0) {
                uint256 balance = ICollateralVault(vault).balanceOf(account, quoteToken);
                if (balance < owed || (reserved != 0 && _quoteValueX18(quoteToken, balance - owed) < reserved)) {
                    revert InsufficientQuoteCollateral();
                }
            }
            mode = 0;
        }
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i = 0; i < markets.length; i++) {
            if (markets[i] == skip || _quoteOf(markets[i]) != quoteToken) continue;
            if (mode != 0 && !_indexReadable(IMarketRegistry(marketRegistry).getMarket(markets[i]).oracle)) {
                result = 2;
                continue;
            }
            if (IClearingHouse(address(this)).isLiquidatable(account, markets[i])) {
                if (mode == 2 && !IMarketRegistry(marketRegistry).isActive(markets[i])) {
                    result = 2;
                    continue;
                }
                return 1;
            }
        }
    }

    /// @notice Reverts if a close's average fill is worse than the index by more than the market's
    ///         liquidation price band: below index * (1 - band) closing a long, above
    ///         index * (1 + band) closing a short.
    /// @dev For a close that skips another
    ///      position of the account that no keeper can liquidate yet: neither a mark pushed by a
    ///      second account nor the trade's own price impact may move the collateral that the
    ///      liquidation will draw on out through the fill. The band is
    ///      ClearingHouse.liquidationPriceBandBps; a fill better than the index is never refused.
    ///      Delegatecall target of ClearingHouse.closePosition.
    function checkCloseFill(bytes32 marketId, bool closingLong, int256 baseDelta, int256 quoteDelta) external view {
        uint256 absBase = uint256(baseDelta >= 0 ? baseDelta : -baseDelta);
        if (absBase == 0) return;
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        uint256 absQuote = uint256(quoteDelta >= 0 ? quoteDelta : -quoteDelta);
        uint256 fillX18 =
            closingLong && absQuote == 0 ? IVAMM(m.vamm).getMarkPrice() : Calculations.mulDiv(absQuote, 1e18, absBase);
        uint256 indexX18 = _getRiskPrice(m);
        uint256 band = _bandBps(marketId);
        if (
            closingLong
                ? fillX18 < Calculations.mulDiv(indexX18, BPS_DENOMINATOR - band, BPS_DENOMINATOR)
                : fillX18 > Calculations.mulDiv(indexX18, BPS_DENOMINATOR + band, BPS_DENOMINATOR)
        ) revert LiquidationPriceOutOfBand(fillX18, indexX18);
    }

    function _indexReadable(address indexOracle) internal view returns (bool) {
        if (indexOracle == address(0)) return false;
        uint256 g = gasleft();
        try IOracle(indexOracle).getPrice() returns (uint256 price) {
            return price > 0;
        } catch {
            _probeGas(g);
            return false;
        }
    }

    /// @notice Reverts if an openPosition trade (not a pure reduction) breaks the market's OI caps.
    /// @dev Delegatecall target of ClearingHouse.openPosition, after the trade. A trade that leaves gross
    ///      OI above its cap is accepted only if it moved the vAMM mark toward the index without
    ///      crossing it, whether gross rose or not. Arbitrage can then always trade a pushed premium
    ///      back to the index through a filled gross cap, so a pair of offsetting positions cannot
    ///      hold funding at its clamp; above the cap gross grows only by what that takes. Net OI above
    ///      its cap may only fall and stay on its side: moving it up or to the other side is new
    ///      one-sided exposure.
    function checkOpenInterestCaps(bytes32 marketId, uint256 longOIBefore, uint256 shortOIBefore, uint256 markBefore)
        external
        view
    {
        IClearingHouse.OpenInterestCaps memory oiCaps = openInterestCaps[marketId];
        uint256 longOIAfter = totalLongOI[marketId];
        uint256 shortOIAfter = totalShortOI[marketId];

        if (oiCaps.maxGrossOI != 0 && longOIAfter + shortOIAfter > oiCaps.maxGrossOI) {
            IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
            if (!_towardIndex(markBefore, IVAMM(m.vamm).getMarkPrice(), _getRiskPrice(m))) {
                revert ExceedsMaxGrossOI();
            }
        }

        if (oiCaps.maxNetOI != 0) {
            uint256 netAfter = longOIAfter > shortOIAfter ? longOIAfter - shortOIAfter : shortOIAfter - longOIAfter;
            uint256 netBefore =
                longOIBefore > shortOIBefore ? longOIBefore - shortOIBefore : shortOIBefore - longOIBefore;
            bool sideChanged = (longOIAfter > shortOIAfter) != (longOIBefore > shortOIBefore);
            if (netAfter > oiCaps.maxNetOI && (netAfter > netBefore || sideChanged)) revert ExceedsMaxNetOI();
        }
    }

    /// @notice Funding not yet settled for a position, net of the holding fee accrued since its last
    ///         settlement.
    function pendingFunding(address account, bytes32 marketId) external view returns (int256) {
        return _pendingFunding(account, marketId);
    }

    /// @notice The position's margin as funding settlement would leave it, and the funding debt
    ///         settlement would leave it carrying.
    /// @dev View behind ClearingHouse._marginState and _isLiquidatable (reached through
    ///      ClearingHouse.delegateView). `margin` is the margin valued at the backing collateral
    ///      (margin * value / reserved when the quote balance is worth less than the reserved margin),
    ///      minus the funding debt left (finding 59).
    ///      When the position has nothing to settle and is the account's only one, or its funding
    ///      cannot be settled now (quote or own index oracle down), nothing is replayed: `margin` is
    ///      the backed margin plus pending funding (a credit counted only up to the market's pot, net
    ///      of the holding fee) minus carried debt, and debt is left only if the position carries
    ///      debt that cannot be settled.
    ///      Otherwise replays settleAccountFunding over the account's markets on the same quote token,
    ///      in the same order and with the same rules (ClearingHouseFunding._settleFundingInternal),
    ///      leaving out the markets whose index oracle cannot be read, which the settlement skips
    ///      (finding 61). For each market, the set-off with its pot: what the pot owes the position
    ///      (pending credit plus claim) less what it owes the pot (pending debit and carried debt,
    ///      net of the surplus share). A net credit is paid only up to the market's pot, the surplus
    ///      share first, and adds the tokens to the balance and their value to that market's margin;
    ///      a surplus share the payment does not cover, or a net debit plus the surplus share, is
    ///      paid up to the backed part of the paying market's margin plus the free collateral value
    ///      net of the penalty share units still owed on the quote token (_unowedBacking), the
    ///      rest staying as debt. Then that market's holding fee, as a separate debit under the same
    ///      rules (finding 26). Then markets left in debt are retried. Pending funding, surplus and
    ///      the holding fee are read from the vAMMs' current indices. The owed shares are held as
    ///      they are: a public settlement collects an owed share only when no funding debt is left,
    ///      and only from free collateral, never forgiving any of it, which changes nothing replayed
    ///      here (ClearingHouseFunding.settleAccountFunding, mode 2).
    function settledMargin(address account, bytes32 marketId) public view returns (uint256 debtLeft, int256 margin) {
        return _settledMarginReplay(account, marketId, false);
    }

    function settledMarginProjected(address account, bytes32 marketId) external view returns (uint256 debtLeft, int256 margin) {
        return _settledMarginReplay(account, marketId, true);
    }

    function _settledMarginReplay(address account, bytes32 marketId, bool projectTarget)
        internal
        view
        returns (uint256 debtLeft, int256 margin)
    {
        IClearingHouse.PositionView storage pos = positions[account][marketId];
        if (pos.size == 0) return (0, 0);

        FundingReplay memory r;
        r.quote = _quoteOf(marketId);
        if (!projectTarget && _isMarketActive[account][marketId] && _nothingToReplay(account, r.quote)) {
            r.bal = ICollateralVault(vault).balanceOf(account, r.quote);
            r.reserved = _reservedMarginForToken(account, r.quote);
            return (0, int256(_backedMargin(r, pos.margin)));
        }

        r.bal = ICollateralVault(vault).balanceOf(account, r.quote);
        r.reserved = _reservedMarginForToken(account, r.quote);
        if (!_quoteOracleLive(r.quote)) {
            return (pos.fundingDebt, int256(_backedMargin(r, pos.margin)) - int256(pos.fundingDebt));
        }

        bytes32[] memory markets = _userActiveMarkets[account];
        uint256 n = markets.length;
        r.baseUnit = _baseUnitOf(r.quote);
        r.idx = ICollateralVault(vault).lossIndex(r.quote);
        r.sh = ICollateralVault(vault).sharesOf(account, r.quote);
        r.owed = _owedUnits(account, r.quote, marketId);

        MarketReplay[] memory q = new MarketReplay[](n);
        bool[] memory sameQuote = new bool[](n);
        bool[] memory settle = new bool[](n);
        IMarketRegistry.Market[] memory mks = new IMarketRegistry.Market[](n);
        uint256 target;
        for (uint256 i = 0; i < n; i++) {
            IMarketRegistry.Market memory mk = IMarketRegistry(marketRegistry).getMarket(markets[i]);
            mks[i] = mk;
            if (mk.quoteToken != r.quote) continue;
            sameQuote[i] = true;
            IClearingHouse.PositionView storage p = positions[account][markets[i]];
            IClearingHouse.UnowedSpend storage us = _unowedSpend[account][markets[i]];
            q[i] = MarketReplay({
                margin: p.margin,
                valSpent: us.valueSpent,
                mSpent: us.marginSpent,
                debt: p.fundingDebt,
                debtSurplus: p.fundingDebtSurplus,
                credit: p.fundingRoundCreditX18,
                claim: fundingClaims[account][markets[i]],
                pot: fundingPot[markets[i]],
                carry: fundingSurplusCarryX18[markets[i]]
            });
            if (markets[i] == marketId) target = i;
            if (_indexReadable(mk.oracle) || (projectTarget && markets[i] == marketId)) settle[i] = true;
        }
        for (uint256 i = 0; i < n; i++) {
            if (!settle[i]) continue;
            (int256 funding, uint256 fee) = _pendingFundingAndFee(account, markets[i], mks[i]);
            uint256 newSurplus = _pendingSurplus(account, markets[i], mks[i].vamm);
            if (funding != 0 || newSurplus != 0 || q[i].debt != 0 || q[i].claim != 0) {
                _replaySettle(r, q, sameQuote, i, funding, newSurplus);
            }
            if (fee != 0) {
                (, uint256 uFee) = _replayDebit(r, q, sameQuote, i, fee);
                q[i].debt += uFee;
                q[i].debtSurplus += uFee;
            }
        }
        for (uint256 round = 0; round <= n + 1; round++) {
            bool changed;
            for (uint256 i = 0; i < n; i++) {
                uint256 d = q[i].debt;
                if (settle[i] && d != 0) {
                    _replaySettle(r, q, sameQuote, i, 0, 0);
                    if (q[i].debt < d) changed = true;
                }
            }
            if (!changed) break;
        }
        debtLeft = q[target].debt;
        margin = int256(_backedMargin(r, q[target].margin)) - int256(q[target].debt);
    }

    /// @dev True if every open position of the account on `quoteToken` was settled at this timestamp
    ///      earlier in this transaction (_settledNow) and carries no funding debt and no payable claim.
    function _nothingToReplay(address account, address quoteToken) internal view returns (bool) {
        bytes32[] memory markets = _userActiveMarkets[account];
        if (markets.length == 0) return false;
        for (uint256 i = 0; i < markets.length; i++) {
            bytes32 id = markets[i];
            if (_quoteOf(id) != quoteToken) continue;
            if (!_settledNow(account, id) || positions[account][id].fundingDebt != 0) return false;
            uint256 claim = fundingClaims[account][id];
            if (claim != 0 && fundingPot[id] != 0 && _pnlToQuoteUnits(claim, quoteToken, false) != 0) return false;
        }
        return true;
    }

    function _replaySettle(
        FundingReplay memory r,
        MarketReplay[] memory q,
        bool[] memory sameQuote,
        uint256 i,
        int256 funding,
        uint256 newSurplus
    ) internal view {
        MarketReplay memory m = q[i];
        uint256 surplus = m.debtSurplus + newSurplus;
        int256 net = funding + int256(m.claim) - int256(m.debt);
        m.debt = 0;
        m.debtSurplus = 0;
        m.claim = 0;

        uint256 debitX18 = net < 0 ? uint256(-net) : 0;
        uint256 used = m.credit < debitX18 ? m.credit : debitX18;
        m.credit -= used;
        debitX18 -= used;
        (uint256 paid, uint256 unpaidX18) = _replayDebit(r, q, sameQuote, i, debitX18);
        if (paid != 0) {
            uint256 paidX18 = Calculations.mulDiv(paid, 1e18, r.baseUnit);
            uint256 settledX18 = debitX18 - unpaidX18;
            if (paidX18 > settledX18) m.credit += paidX18 - settledX18;
        }
        uint256 payingSurplus = surplus < debitX18 ? surplus : debitX18;
        uint256 carried = payingSurplus < unpaidX18 ? payingSurplus : unpaidX18;
        m.debt = unpaidX18;
        m.debtSurplus = carried;

        uint256 pot = m.pot + paid;
        uint256 s = (surplus - carried) + m.carry;
        uint256 toSurp = Calculations.mulDiv(s, r.baseUnit, 1e18);
        if (toSurp > pot) toSurp = pot;
        uint256 bookedX18 = Calculations.mulDiv(toSurp, 1e18, r.baseUnit);
        m.carry = s > bookedX18 ? s - bookedX18 : 0;
        m.pot = pot - toSurp;

        if (net > 0) {
            uint256 dueX18 = uint256(net);
            uint256 pUnits = Calculations.mulDiv(dueX18, r.baseUnit, 1e18);
            if (pUnits > m.pot) pUnits = m.pot;
            uint256 pX18 = Calculations.mulDiv(pUnits, 1e18, r.baseUnit);
            m.claim = dueX18 - pX18;
            if (pUnits != 0) {
                m.pot -= pUnits;
                uint256 before = r.bal;
                _replayVaultMove(r, pUnits, true);
                uint256 v = _creditValueX18(r.quote, r.bal - before);
                m.margin += v;
                r.reserved += v;
            }
        }
    }

    /// @dev Funding surplus share accrued on the position since its last settlement.
    function _pendingSurplus(address account, bytes32 marketId, address vammAddr) internal view returns (uint256) {
        IClearingHouse.PositionView storage p = positions[account][marketId];
        if (p.size == 0) return 0;
        IVAMM vamm = IVAMM(vammAddr);
        uint256 idx = p.size > 0 ? vamm.currentCumulativeLongSurplusPerUnitX18() : vamm.currentCumulativeShortSurplusPerUnitX18();
        return Calculations.mulDiv(idx - p.lastFundingSurplusIndex, uint256(p.size > 0 ? p.size : -p.size), 1e18);
    }

    /// @dev Part of `nominal` margin the quote balance backs: all of it, or nominal * value / reserved
    ///      when the balance is worth less than the reserved margin.
    function _backedMargin(FundingReplay memory r, uint256 nominal) internal view returns (uint256) {
        if (r.reserved == 0) return nominal;
        uint256 value = r.bal == 0 ? 0 : _quoteValueX18(r.quote, r.bal);
        return value < r.reserved ? Calculations.mulDiv(nominal, value, r.reserved) : nominal;
    }

    /// @dev Replays CollateralVault.settlePnL of `units` for the account.
    function _replayVaultMove(FundingReplay memory r, uint256 units, bool credit) internal pure {
        if (units == 0) return;
        uint256 s =
            credit ? Calculations.mulDiv(units, 1e27, r.idx) : Calculations.mulDivRoundingUp(units, 1e27, r.idx);
        r.sh = credit ? r.sh + s : (s < r.sh ? r.sh - s : 0);
        r.bal = Calculations.mulDiv(r.sh, r.idx, 1e27);
        if (!credit && r.bal == 0) r.sh = 0;
    }

    struct FundingReplay {
        address quote;
        uint256 bal;
        uint256 sh;
        uint256 idx;
        uint256 reserved;
        uint256 baseUnit;
        uint256 owed;
    }

    struct MarketReplay {
        uint256 margin;
        uint256 valSpent;
        uint256 mSpent;
        uint256 debt;
        uint256 debtSurplus;
        uint256 credit;
        uint256 claim;
        uint256 pot;
        uint256 carry;
    }

    function _pendingFundingAndFee(address account, bytes32 marketId, IMarketRegistry.Market memory m)
        internal
        view
        returns (int256 funding, uint256 fee)
    {
        IClearingHouse.PositionView storage p = positions[account][marketId];
        if (p.size == 0) return (0, 0);
        funding = _pendingFundingRaw(p, m.vamm);
        fee = _holdingFeeDue(p, _holdingFeeIndex(marketId, m.vamm));
    }

    function _replayDebit(
        FundingReplay memory r,
        MarketReplay[] memory q,
        bool[] memory sameQuote,
        uint256 i,
        uint256 debitX18
    ) internal view returns (uint256 paid, uint256 unpaidX18) {
        unpaidX18 = debitX18;
        while (unpaidX18 != 0) {
            uint256 balanceValue = r.bal == 0 ? 0 : _quoteValueX18(r.quote, r.bal);
            uint256 resBefore = r.reserved;
            uint256 cap;
            uint256 net;
            if (balanceValue != 0 && r.bal > r.owed) {
                uint256 unowed = r.bal - r.owed;
                net = r.owed == 0 ? balanceValue : _quoteValueX18(r.quote, unowed);
                if (net != 0) {
                    uint256 grossCapX18 = _capX18(q[i].margin, balanceValue, resBefore);
                    uint256 capX18;
                    if (r.owed == 0 || net >= resBefore) {
                        capX18 = _capX18(q[i].margin, net, resBefore);
                        if (capX18 > grossCapX18) capX18 = grossCapX18;
                        q[i].valSpent = 0;
                        q[i].mSpent = 0;
                    } else {
                        uint256 sVal;
                        uint256 sM;
                        for (uint256 k = 0; k < q.length; k++) {
                            if (sameQuote[k]) {
                                sVal += q[k].valSpent;
                                sM += q[k].mSpent;
                            }
                        }
                        uint256 pool = net + sVal;
                        uint256 wSelf = q[i].margin + q[i].mSpent;
                        uint256 wTotal = resBefore + sM;
                        uint256 ent = pool >= wTotal
                            ? wSelf + (pool - wTotal)
                            : Calculations.mulDiv(wSelf, pool, wTotal);
                        uint256 uCap = ent > q[i].valSpent ? ent - q[i].valSpent : 0;
                        if (uCap > net) uCap = net;
                        capX18 = uCap < grossCapX18 ? uCap : grossCapX18;
                    }
                    uint256 keepUnowed = _unitsWorth(r.quote, net > capX18 ? net - capX18 : 0);
                    cap = unowed > keepUnowed ? unowed - keepUnowed : 0;
                }
            }
            uint256 units = Calculations.mulDivRoundingUp(unpaidX18, r.baseUnit, 1e18);
            (uint256 p,) = Calculations.fitDebit(r.sh, r.idx, units, cap);
            if (p == 0) break;
            bool capped = p < units;
            uint256 pX18 = capped ? Calculations.mulDiv(p, 1e18, r.baseUnit) : unpaidX18;
            _replayVaultMove(r, p, false);
            uint256 valAfter = r.bal == 0 ? 0 : _quoteValueX18(r.quote, r.bal);
            uint256 cut = (capped && r.owed == 0) ? q[i].margin : _marginUsed(balanceValue, valAfter, resBefore);
            uint256 removed = cut < q[i].margin ? cut : q[i].margin;
            q[i].margin -= removed;
            r.reserved = resBefore > removed ? resBefore - removed : 0;
            if (r.owed != 0 && net < resBefore) {
                uint256 netAfter = r.bal > r.owed ? _quoteValueX18(r.quote, r.bal - r.owed) : 0;
                uint256 d = net > netAfter ? net - netAfter : 0;
                q[i].valSpent += d;
                q[i].mSpent += removed;
            }
            paid += p;
            unpaidX18 -= pX18;
            if (!capped) break;
        }
    }

    /// @notice Free quote value the account can spend or move into margin: the value of its balance
    ///         without the protocol penalty share units its open positions still owe on `quoteToken`
    ///         (ClearingHouseLogicBase._owedUnits), above the margin reserved on
    ///         that token. Delegatecall target of ClearingHouse.addMargin.
    /// @dev `marketId`'s owed share is counted even when the position has just been closed and left
    ///      the account's active markets.
    function unowedFreeValue(address account, address quoteToken, bytes32 marketId) external view returns (uint256) {
        return _unowedFreeValue(account, quoteToken, marketId);
    }

    // Trade and margin steps moved from ClearingHouse and ClearingHouseLogic for size.

    /// @notice Fills an openPosition or closePosition trade on the vAMM; ClearingHouse then applies it
    ///         with applyTrade.
    /// @dev Delegatecall target of ClearingHouse.openPosition and closePosition (a close is a trade
    ///      against the position no larger than it). A flip (an opposite-side trade larger
    ///      than the position) is filled as two swaps, the closing size first and then the rest, so
    ///      the closed position is realized at the closing swap's price and the new position entered
    ///      at the opening swap's price, as closePosition followed by openPosition would; if the
    ///      closing swap is clamped or crosses a reserve floor, the opening one is skipped. A
    ///      reduction (a close, or the closing swap of a flip) may cross the vAMM reserve floors as
    ///      far as the mark stays inside the market's price band around the index (_reduceSwap); a
    ///      trade that adds exposure never crosses them.
    ///      The caller's amountLimit bounds what the trader pays or gets all in: buying base, the
    ///      quote plus the market's trade fee may not exceed it; selling base, the quote less the
    ///      trade fee may not fall below it. The fee is the one applyTrade charges on the summed quote
    ///      (rounded up), at the rate read in this transaction, so a fee raised before the trade
    ///      executes refuses it instead of charging past the limit. A limit is a total for `size`,
    ///      scaled to the filled size if a reserve floor clamps the fill, as the vAMM scales it.
    ///      Returns the trade deltas, the closing swap quote of a flip (else 0) and the average price.
    function _towardIndex(uint256 markBefore, uint256 markAfter, uint256 index) internal pure returns (bool) {
        return markBefore > index
            ? markAfter < markBefore && markAfter >= index
            : markAfter > markBefore && markAfter <= index;
    }

    function fillOpen(address account, bytes32 marketId, bool isLong, uint128 size, uint256 amountLimit)
        external
        returns (int256 baseDelta, int256 quoteDelta, uint256 closeQuote, uint256 avgPriceX18)
    {
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        IVAMM vamm = IVAMM(m.vamm);
        int256 s0 = positions[account][marketId].size;
        uint256 absS0 = uint256(s0 >= 0 ? s0 : -s0);
        bool adds = s0 == 0 || (s0 > 0) == isLong;
        uint128 first = adds || uint256(size) <= absS0 ? size : uint128(absS0);
        bool crossed;
        (baseDelta, quoteDelta, crossed) =
            _bandSwap(vamm, m.oracle, adds ? 0 : _bandBps(marketId), isLong, first, adds);
        int256 opened = quoteDelta;
        if (!adds && uint256(size) > absS0) {
            closeQuote = uint256(quoteDelta >= 0 ? quoteDelta : -quoteDelta);
            // A closing swap that crossed a floor left the reserve below it, where the opening swap
            // (new exposure) cannot fill: the flip ends at the close, as a clamped one does.
            if (!crossed && uint256(baseDelta >= 0 ? baseDelta : -baseDelta) == absS0) {
                (int256 b2, int256 q2) = _swap(vamm, isLong, size - uint128(absS0), 0);
                baseDelta += b2;
                quoteDelta += q2;
                opened = q2;
                adds = true;
            }
        }
        require(!adds || opened != 0, "no out");
        uint256 filled = uint256(baseDelta >= 0 ? baseDelta : -baseDelta);
        uint256 totalQuote = uint256(quoteDelta >= 0 ? quoteDelta : -quoteDelta);
        if (amountLimit != 0) {
            // The trade fee ClearingHouseLogic._applyTrade charges on this quote.
            uint256 fee = Calculations.mulDivRoundingUp(totalQuote, m.feeBps, BPS_DENOMINATOR);
            require(
                isLong
                    ? totalQuote + fee <= Calculations.mulDiv(amountLimit, filled, size)
                    : totalQuote > fee && totalQuote - fee >= Calculations.mulDivRoundingUp(amountLimit, filled, size),
                "slippage"
            );
        }
        avgPriceX18 = Calculations.mulDiv(totalQuote, 1e18, filled);
    }

    function _swap(IVAMM vamm, bool isLong, uint128 size, uint256 limit) internal returns (int256 b, int256 q) {
        (b, q,) = isLong ? vamm.buyBase(size, limit) : vamm.sellBase(size, limit);
    }

    /// @dev Unified band-bounded swap for reductions and below-floor mark-restoring adds (#43).
    ///      For reductions (`!adds`), trades up to `_maxBandMarkBase(..., band)` through a reserve floor
    ///      when the fill would cross it. For exposure-adding trades (`adds`), only bypasses the floor
    ///      when the target reserve is already strictly below its floor (`x < floor` buying / `y < floor`
    ///      selling) AND moves the mark strictly toward the index without crossing it (`band == 0`).
    function _bandSwap(IVAMM vamm, address indexOracle, uint256 band, bool isLong, uint128 size, bool adds)
        internal
        returns (int256 baseDelta, int256 quoteDelta, bool crossed)
    {
        uint256 floor = isLong ? vamm.minReserveBase() : vamm.minReserveQuote();
        if (floor != 0 && indexOracle != address(0)) {
            uint256 indexX18;
            uint256 g = gasleft();
            try IOracle(indexOracle).getPrice() returns (uint256 p) {
                indexX18 = p;
            } catch {
                _probeGas(g);
            }
            if (indexX18 != 0) {
                (uint256 x, uint256 y) = vamm.getReserves();
                if (!adds || (isLong ? x < floor : y < floor)) {
                    uint256 b = _maxBandMarkBase(x, y, band, isLong, indexX18);
                    if (b > size) b = size;
                    if (b != 0 && (adds || (isLong ? x < floor + b : y - (y * b) / (x + b) < floor))) {
                        uint256 markBefore = adds ? Calculations.mulDiv(y, 1e18, x) : 0;
                        (baseDelta, quoteDelta,) = vamm.liquidationSwap(isLong, uint128(b), 0);
                        if (adds) require(_towardIndex(markBefore, vamm.getMarkPrice(), indexX18), "no restore");
                        return (baseDelta, quoteDelta, true);
                    }
                }
            }
        }
        (baseDelta, quoteDelta) = _swap(vamm, isLong, size, 0);
    }

    /// @dev Largest base amount a fee-free constant product swap on reserves (x, y) can buy (`buy`) or
    ///      sell with the mark y / x after it no worse than index * (1 + band) buying, or
    ///      index * (1 - band) selling: the base reserve stays at least sqrt(x * y / bound) buying, at
    ///      most that selling, kept inside it by enough wei for the vAMM's rounding of the quote
    ///      (two selling; ceil(1e18 / bound) + 2 buying, where the quote paid rounds up). 0 when the
    ///      mark is already past the bound.
    function _maxBandMarkBase(uint256 x, uint256 y, uint256 band, bool buy, uint256 indexX18)
        internal
        pure
        returns (uint256)
    {
        if (buy) {
            uint256 hi = Calculations.mulDiv(indexX18, BPS_DENOMINATOR + band, BPS_DENOMINATOR);
            // The vAMM rounds the quote paid up by up to one wei, which lifts the mark after by up to
            // 1e18 / x'; each wei the base reserve stays above the root lowers it by about
            // 2 * hi / x', so ceil(1e18 / hi) + 2 wei cover it at any price
            uint256 xMin = Calculations.sqrt(Calculations.mulDivRoundingUp(x, y * 1e18, hi))
                + Calculations.mulDivRoundingUp(1e18, 1, hi) + 2;
            return x > xMin ? x - xMin : 0;
        }
        uint256 lo = Calculations.mulDivRoundingUp(indexX18, BPS_DENOMINATOR - band, BPS_DENOMINATOR);
        uint256 xMax = Calculations.sqrt(Calculations.mulDiv(x, y * 1e18, lo));
        xMax = xMax > 2 ? xMax - 2 : 0;
        return xMax > x ? xMax - x : 0;
    }

    /// @notice Removes margin from a position after ClearingHouse.removeMargin settled its funding.
    /// @dev Delegatecall target of ClearingHouse.removeMargin (msg.sender is the trader).
    function removeMargin(bytes32 marketId, uint256 amount) external {
        if (!(amount > 0)) revert AmountZero();
        if (!(IMarketRegistry(marketRegistry).isActive(marketId))) revert MarketNotActive();
        IClearingHouse.PositionView storage position = positions[msg.sender][marketId];
        if (!(position.margin >= amount)) revert InsufficientMargin();
        if (position.fundingDebt != 0) revert WouldBeLiquidatable();
        // Unrealized PnL is taken at the index only: the vAMM mark can be moved for one call by a
        // second account, so it must not decide how much margin leaves. Profit never counts towards
        // the initial margin below.
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        uint256 riskPrice = _getRiskPrice(m);
        int256 unrealizedPnL = _computeUnrealizedPnL(position, riskPrice);
        uint256 absSize = uint256(position.size > 0 ? position.size : -position.size);
        uint256 riskNotional = Calculations.mulDivRoundingUp(absSize, riskPrice, 1e18);
        IClearingHouse.MarketRiskParams storage rp = marketRiskParams[marketId];
        uint256 maintenanceMargin = Calculations.mulDivRoundingUp(riskNotional, rp.mmrBps, BPS_DENOMINATOR);
        // Use real-time collateral value for the margin component
        uint256 nominalAfter = position.margin - amount;
        uint256 marginValueAfter = nominalAfter;
        {
            // Value the post-removal state: `amount` leaves the reserved sum together with the margin.
            uint256 reserved = _reservedMarginForToken(msg.sender, m.quoteToken);
            if (_isMarketActive[msg.sender][marketId]) reserved -= amount;
            if (reserved > 0) {
                uint256 vaultBal = ICollateralVault(vault).balanceOf(msg.sender, m.quoteToken);
                uint256 vaultValX18 = _quoteValueX18(m.quoteToken, vaultBal);
                if (vaultValX18 < reserved) {
                    marginValueAfter = Calculations.mulDiv(nominalAfter, vaultValX18, reserved);
                }
            }
        }
        int256 effectiveMarginAfter = int256(marginValueAfter) + unrealizedPnL;
        if (!(effectiveMarginAfter >= int256(maintenanceMargin))) revert WouldBeLiquidatable();

        if (position.size != 0) {
            // Enforce minimum margin floor: position margin must always cover the liquidation penalty
            uint256 minMargin = Calculations.mulDivRoundingUp(riskNotional, rp.liquidationPenaltyBps, BPS_DENOMINATOR);
            if (rp.penaltyCap > 0 && minMargin > rp.penaltyCap) minMargin = rp.penaltyCap;
            if (!(nominalAfter >= minMargin)) revert MarginBelowPenalty();

            // The margin left plus min(unrealized PnL at the index, 0) must meet
            // the initial margin of the whole position at max(mark, index), the price and rate of an
            // open or increase. Moving the mark can only raise this requirement.
            uint256 markPrice = IVAMM(m.vamm).getMarkPrice();
            uint256 imrPrice = markPrice > riskPrice ? markPrice : riskPrice;
            uint256 requiredMargin = Calculations.mulDiv(
                Calculations.mulDiv(absSize, imrPrice, 1e18), rp.imrBps, BPS_DENOMINATOR
            );
            int256 imrEquity = int256(marginValueAfter) + (unrealizedPnL < 0 ? unrealizedPnL : int256(0));
            if (!(imrEquity >= int256(requiredMargin))) revert IMRBreach();
            // Margin that came in through depositMargin stays on top of the initial margin until the
            // position is reduced or closed.
            if (!(imrEquity - int256(marginLocks[msg.sender][marketId].amount) >= int256(requiredMargin))) {
                revert MarginTopUpLocked();
            }
        }

        position.margin -= amount;
        _totalReservedMargin[msg.sender] -= amount;
        emit IClearingHouse.MarginRemoved(msg.sender, marketId, amount);
    }

    /// @dev The one shortfall waterfall, reached only from a liquidation, for `units` token units a
    ///      liquidated account's whole balance could not pay (a realized trade loss, or with `toPot`
    ///      its unpaid funding owed to the market's receivers):
    ///      1. the market's insurance fund pays into the vault, counted by the vault's balance delta
    ///         (_drawInsurance, which reverts the liquidation if the fund's transfer fails);
    ///      2. the quote token's unswept funding surplus is taken (protocol income is junior to users);
    ///      3. the rest is spread pro rata over every vault balance in the token
    ///         (CollateralVault.socializeLoss lowers the token's share index);
    ///      4. only once every balance is gone, the funding pots of the token's markets are taken in
    ///         turn (they hold what payers paid and receivers have not yet settled, which, like
    ///         unrealized profit, is not cut while any balance remains);
    ///      5. what exceeds all of them is recorded as uncovered.
    ///      With `toPot` the covered part (steps 1 to 4) is added to the market's pot. Nothing is
    ///      recorded as owed by anyone. Only the token's own markets are visited
    ///      (MarketRegistry.marketIdsForQuote).
    ///      Delegatecall target of ClearingHouseLogic._coverShortfall only: ClearingHouse forwards no
    ///      call to it, so it cannot be reached from outside a liquidation.
    function coverShortfall(bytes32 marketId, address account, uint256 units, bool toPot) external {
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        uint256 fromInsurance = _drawInsurance(m, units);
        uint256 rest = units - fromInsurance;
        uint256 fromSurplus;
        uint256 socialized;
        if (rest != 0) {
            bytes32[] memory ids = IMarketRegistry(marketRegistry).marketIdsForQuote(m.quoteToken);
            for (uint256 i = 0; i < ids.length && fromSurplus < rest; i++) {
                uint256 sp = fundingSurplus[ids[i]];
                if (sp == 0) continue;
                uint256 take = rest - fromSurplus < sp ? rest - fromSurplus : sp;
                fundingSurplus[ids[i]] = sp - take;
                fromSurplus += take;
            }
            rest -= fromSurplus;
            if (rest != 0) {
                for (uint256 i = 0; i < ids.length; i++) {
                    if (totalLongOI[ids[i]] == 0 && totalShortOI[ids[i]] == 0) continue;
                    address vammAddr = IMarketRegistry(marketRegistry).getMarket(ids[i]).vamm;
                    if (vammAddr == address(0)) continue;
                    uint256 g = gasleft();
                    try IVAMM(vammAddr).pokeFunding() {} catch {
                        _probeGas(g);
                    }
                }
                uint256 removed = ICollateralVault(vault).socializeLoss(m.quoteToken, rest);
                // A cut that leaves less than one unit in 1e18 wipes every balance: what it removed
                // beyond `rest` is owned by no one and is booked as the market's surplus.
                if (removed > rest) {
                    fundingSurplus[marketId] += removed - rest;
                    removed = rest;
                }
                socialized = removed;
                for (uint256 i = 0; i < ids.length && socialized < rest; i++) {
                    // A funding shortfall is owed to this market's pot: taking from it would only be
                    // credited straight back.
                    if (toPot && ids[i] == marketId) continue;
                    uint256 p = fundingPot[ids[i]];
                    if (p == 0) continue;
                    uint256 c = rest - socialized < p ? rest - socialized : p;
                    fundingPot[ids[i]] = p - c;
                    if (p == c) fundingSurplusCarryX18[ids[i]] = 0;
                    socialized += c;
                }
            }
        }
        uint256 uncovered = rest - socialized;
        IClearingHouse.ShortfallStats storage st = shortfallStats[m.quoteToken];
        st.fromInsurance += fromInsurance;
        st.fromSurplus += fromSurplus;
        st.socialized += socialized;
        if (toPot) {
            st.unfundedFunding += uncovered;
            if (uncovered != 0) {
                uint256 carry = fundingSurplusCarryX18[marketId];
                if (carry != 0) {
                    uint256 dropX18 = Calculations.mulDiv(uncovered, 1e18, _baseUnitOf(m.quoteToken));
                    fundingSurplusCarryX18[marketId] = carry > dropX18 ? carry - dropX18 : 0;
                }
            }
            _bookPot(account, marketId, m.quoteToken, 0, units - uncovered);
        } else {
            st.uncovered += uncovered;
        }
        totalBadDebt += socialized + uncovered;
        emit IClearingHouse.ShortfallCovered(
            marketId, account, units, fromInsurance, fromSurplus, socialized, uncovered, toPot
        );
    }

    /// @notice Adds a depositMargin top-up to the position's margin, then bounds and locks it. Returns
    ///         the margin added.
    /// @dev Delegatecall target of ClearingHouse.depositMargin, after the vault credited the deposit;
    ///      `balanceBefore` is the account's balance in the quote token before it. The margin added is
    ///      the value of what the balance grew by: after a socialization (index below RAY) the vault
    ///      mints the deposit's shares rounded down, so the balance can grow by one unit less than it
    ///      received, and reserving the received amount would leave the other margins short of
    ///      backing. The position's equity after the top-up
    ///      (margin as funding settlement leaves it, plus min(unrealized PnL at the index, 0)) may not
    ///      exceed its initial margin at the index. The index is used alone: the vAMM mark can be
    ///      pushed up for one block by a second account, which would enlarge the shortfall of every
    ///      holder and let them deposit past the vault's pause and caps. While the index cannot be
    ///      read, the vAMM's cached index at a 100% rate bounds it instead. The amount is then added to
    ///      the position's MarginLock, which every later reduction of the position scales down with
    ///      its size (ClearingHouseLogic._applyTrade), and which any margin the position loses without
    ///      a size change spends first (ClearingHouseLogicBase._spendMarginLock).
    function lockMarginTopUp(address account, bytes32 marketId, uint256 balanceBefore)
        external
        returns (uint256 valueX18)
    {
        IClearingHouse.PositionView storage position = positions[account][marketId];
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        valueX18 = _quoteValueX18(m.quoteToken, ICollateralVault(vault).balanceOf(account, m.quoteToken) - balanceBefore);
        position.margin += valueX18;
        _totalReservedMargin[account] += valueX18;
        // While the position's own index cannot be read (no oracle, a revert or a zero price) the
        // top-up stays open, as addMargin does: the position cannot be liquidated until the index is
        // back, and the trader must be able to defend it before then. The bound then uses the last
        // index the vAMM cached (not the mark, which a second account can push) at a 100% rate, so
        // the position can be fully collateralized against a move of unknown size, and no further.
        uint256 riskPrice;
        uint256 rateBps = marketRiskParams[marketId].imrBps;
        if (m.oracle != address(0)) {
            uint256 g = gasleft();
            try IOracle(m.oracle).getPrice() returns (uint256 p) {
                riskPrice = p;
            } catch {
                _probeGas(g);
            }
        }
        if (riskPrice == 0) {
            riskPrice = IVAMM(m.vamm).cachedIndexPrice();
            if (riskPrice == 0) revert OraclePriceZero();
            rateBps = BPS_DENOMINATOR;
        }
        (, int256 equityAfter) = _settledMarginReplay(account, marketId, true);
        int256 unrealizedPnL = _computeUnrealizedPnL(position, riskPrice);
        if (unrealizedPnL < 0) equityAfter += unrealizedPnL;
        uint256 absSize = uint256(position.size > 0 ? position.size : -position.size);
        uint256 imrMargin =
            Calculations.mulDiv(Calculations.mulDiv(absSize, riskPrice, 1e18), rateBps, BPS_DENOMINATOR);
        if (equityAfter > int256(imrMargin)) revert ExceedsMarginTopUp();
        IClearingHouse.MarginLock storage lock = marginLocks[account][marketId];
        lock.amount += valueX18;
        lock.size = absSize;
    }
}
