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
/// @dev Deployed by ClearingHouseLogic's constructor and intended to be reached through its fallback
///      via delegatecall in ClearingHouse's storage context. Its external functions can also be called
///      directly, in which case calls operate only on this module's own empty storage.
contract ClearingHouseViews is ClearingHouseLogicBase {
    error LiquidationPriceOutOfBand(uint256 markPriceX18, uint256 indexPriceX18);
    error MarketNotActive();
    error InsufficientMargin();
    error WouldBeLiquidatable();
    error MarginBelowPenalty();
    error MarginTopUpLocked();

    /// @notice Bitmask describing liquidatable siblings of `account` on `quoteToken` (excluding `skip`):
    ///         returns `1` immediately if a blocking liquidatable sibling exists; otherwise a bitmask of
    ///         bit `2` (a sibling was skipped as unreadable/paused, or in mode 4 had a nonzero quote
    ///         balance while liquidatable solely due to `fundingDebt`, requiring a band-checked fill)
    ///         and bit `4` (in mode 4, a sibling was liquidatable solely due to `fundingDebt`, requiring
    ///         a full close — returning `4` if quote balance is 0, or `6` if nonzero); else `0`.
    /// @dev Delegatecall target of ClearingHouse._hasLiquidatable. Mode 0 (withdraw, openPosition)
    ///      reads every position and reverts if an index cannot be read. Mode 1 (addMargin) skips a
    ///      position whose index cannot be read; mode 2 (closePosition) also skips a liquidatable
    ///      position on a paused market. Mode 4 (full closePosition during a quote-token wipe-out)
    ///      behaves like mode 2 and additionally admits a sibling that is liquidatable solely due to
    ///      `fundingDebt` (`getMarginRatio >= mmrBps * 1e14`), setting bit 4 (`4` when balance == 0,
    ///      `6` when balance != 0). No keeper can liquidate a skipped position until its index or
    ///      market is back, so it does not block the call.
    ///      Mode 3 (withdraw, after the vault call) is mode 0 after a backing check: the balance left
    ///      must still hold the penalty share units the account owes on the token (_owedUnits) and,
    ///      without them, stay worth the margin reserved on the token, else
    ///      InsufficientQuoteCollateral. A share not collected yet stays backed until it is paid.
    ///      Without reserved margin the balance is not valued (the owed units are compared as units),
    ///      so a token without positions leaves while its price is down.
    function hasLiquidatable(address account, address quoteToken, bytes32 skip, uint256 mode)
        external
        view
        returns (uint256 result)
    {
        if (mode == 3) {
            uint256 reserved = _reservedMarginForToken(account, quoteToken);
            uint256 owed = _owedUnits(account, quoteToken, skip);
            if (reserved != 0 || owed != 0) {
                uint256 balance = _vaultBalance(account, quoteToken);
                if (balance < owed || (reserved != 0 && _quoteValueX18(quoteToken, balance - owed) < reserved)) {
                    revert InsufficientQuoteCollateral();
                }
            }
            mode = 0;
        }
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i = 0; i < markets.length; i++) {
            if (markets[i] == skip || _quoteOf(markets[i]) != quoteToken) continue;
            if (mode != 0 && !_indexReadable(_readMarket(markets[i]).oracle)) {
                result |= 2;
                continue;
            }
            if (IClearingHouse(address(this)).isLiquidatable(account, markets[i])) {
                if ((mode == 2 || mode == 4) && !_marketActive(markets[i])) {
                    result |= 2;
                    continue;
                }
                if (
                    mode == 4
                        && IClearingHouse(address(this)).getMarginRatio(account, markets[i])
                            >= marketRiskParams[markets[i]].mmrBps * 1e14
                ) {
                    result |= _vaultBalance(account, quoteToken) == 0 ? 4 : 6;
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
    ///      position of the account that no keeper can liquidate yet: bounds collateral outflow
    ///      through the fill on the adverse side to at most the width of the liquidation price band
    ///      (with a 1-unit quote adjustment; favorable fills past the opposite bound pass), limiting
    ///      what a mark pushed by a second account or the trade's own price impact can move out. Also
    ///      enforced during a quote-token wipe-out on a full close beside a debt-only liquidatable
    ///      sibling whenever the account still has any remaining vault balance (`balance > 0`, mode 4
    ///      bit `2`). The band is ClearingHouse.liquidationPriceBandBps.
    ///      Delegatecall target of ClearingHouse.closePosition.
    function checkCloseFill(bytes32 marketId, bool closingLong, int256 baseDelta, int256 quoteDelta) external view {
        uint256 absBase = uint256(baseDelta >= 0 ? baseDelta : -baseDelta);
        if (absBase == 0) return;
        IMarketRegistry.Market memory m = _readMarket(marketId);
        uint256 absQuote = uint256(quoteDelta >= 0 ? quoteDelta : -quoteDelta);
        uint256 adjQuote = closingLong ? absQuote + 1 : (absQuote > 0 ? absQuote - 1 : 0);
        uint256 fillX18 = Calculations.mulDiv(adjQuote, 1e18, absBase);
        uint256 indexX18 = _getRiskPrice(m);
        uint256 band = _bandBps(marketId);
        if (
            closingLong
                ? fillX18 < Calculations.mulDiv(indexX18, BPS_DENOMINATOR - band, BPS_DENOMINATOR)
                : fillX18 > Calculations.mulDiv(indexX18, BPS_DENOMINATOR + band, BPS_DENOMINATOR)
        ) revert LiquidationPriceOutOfBand(fillX18, indexX18);
    }

    function _indexReadable(address indexOracle) internal view returns (bool) {
        return _tryPrice(indexOracle) > 0;
    }

    /// @notice Reverts if an openPosition trade (not a pure reduction) breaks the market's OI caps.
    /// @dev Delegatecall target of ClearingHouse.openPosition, after the trade. When `maxGrossOI != 0`,
    ///      let `side` be the post-trade OI of the actually growing side when `maxNetOI != 0`
    ///      (`longOIAfter` if `longOIAfter > longOIBefore`, else `shortOIAfter` if
    ///      `shortOIAfter > shortOIBefore`, else `0`), or `0` when `maxNetOI == 0`. A trade enters the
    ///      toward-index check whenever `gross > maxGrossOI` OR
    ///      `(side > maxNetOI && 2 * side > maxGrossOI)`, capping non-toward opens on any growing side
    ///      at `T = max(floor(maxGrossOI / 2), maxNetOI)` when `maxNetOI != 0` (when `maxNetOI == 0`,
    ///      `side == 0`, disabling the per-side growth trigger so only `gross > maxGrossOI` enters the
    ///      toward-index check). In that branch, the trade is accepted only if it moved the vAMM mark
    ///      strictly toward the index without crossing it AND satisfies the per-side bound
    ///      `2 * side <= maxGrossOI + maxNetOI` (i.e., checking the growing side directly against
    ///      `B = floor((maxGrossOI + maxNetOI) / 2)`, matching `SafeOiCaps`'s global cross-book bound;
    ///      when `maxNetOI == 0`, `side == 0`, so toward-index opens above `maxGrossOI` remain
    ///      unrestricted). When `maxNetOI != 0`, this preserves a centered `B - T` reserve above the
    ///      non-toward threshold `T = max(floor(maxGrossOI / 2), maxNetOI)` for toward-index arbitrage
    ///      up to `B` (which equals `B - maxNetOI` under the default `maxGrossOI = 2 * maxNetOI` ratio),
    ///      though off-center or oscillating index paths can still bring one or both sides to `B`
    ///      until positions close or liquidate (after which no further open on a side at `B` passes).
    ///      For net OI, a trade may increase or flip net OI as long as the post-trade net OI ends within
    ///      `maxNetOI` (`netAfter <= maxNetOI`); only when `netAfter > maxNetOI` must net OI strictly
    ///      not rise and stay on the same side (`netAfter <= netBefore && !sideChanged`).
    function checkOpenInterestCaps(bytes32 marketId, uint256 longOIBefore, uint256 shortOIBefore, uint256 markBefore)
        external
        view
    {
        IClearingHouse.OpenInterestCaps memory oiCaps = openInterestCaps[marketId];
        uint256 longOIAfter = totalLongOI[marketId];
        uint256 shortOIAfter = totalShortOI[marketId];

        uint256 maxGross = oiCaps.maxGrossOI;
        uint256 maxNet = oiCaps.maxNetOI;
        uint256 gross = longOIAfter + shortOIAfter;
        uint256 side = maxNet == 0
            ? 0
            : (longOIAfter > longOIBefore ? longOIAfter : (shortOIAfter > shortOIBefore ? shortOIAfter : 0));

        if (maxGross != 0 && (gross > maxGross || (side > maxNet && 2 * side > maxGross))) {
            IMarketRegistry.Market memory m = _readMarket(marketId);
            if (
                2 * side > maxGross + maxNet
                    || !_towardIndex(markBefore, _markPrice(IVAMM(m.vamm)), _getRiskPrice(m))
            ) {
                revert ExceedsMaxGrossOI();
            }
        }

        if (maxNet != 0) {
            bool longDomAfter = longOIAfter > shortOIAfter;
            bool longDomBefore = longOIBefore > shortOIBefore;
            uint256 netAfter = longDomAfter ? longOIAfter - shortOIAfter : shortOIAfter - longOIAfter;
            uint256 netBefore = longDomBefore ? longOIBefore - shortOIBefore : shortOIBefore - longOIBefore;
            if (netAfter > maxNet && (netAfter > netBefore || longDomAfter != longDomBefore)) revert ExceedsMaxNetOI();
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
    ///      When the quote oracle is down, a position with nonzero balance and reserved margin fails
    ///      closed (reverting via `_backedMargin` valuation); with zero balance or zero reserved margin
    ///      it returns backed margin plus unsettled pending funding (capped by `_payablePotUnits` on
    ///      credit, net of holding fee) minus carried debt.
    ///      Otherwise replays settleAccountFunding over the account's markets on the same quote token,
    ///      in the same order and with the same rules (ClearingHouseFunding._settleFundingInternal),
    ///      leaving out the markets whose index oracle cannot be read, which the settlement skips
    ///      (finding 61). For each market, the set-off with its pot: what the pot owes the position
    ///      (pending credit plus claim) less what it owes the pot (pending debit and carried debt,
    ///      net of the surplus share). A net credit is paid only up to the market's payable pot, and
    ///      adds the tokens to the balance and their value to that market's margin;
    ///      a net debit is paid up to the position's remaining un-owed weight plus free collateral
    ///      net of the penalty share units still owed on the quote token (`_unowedSpend`), the
    ///      rest staying as debt. Then that market's holding fee, as a separate debit under the same
    ///      rules (finding 26). Then markets left in debt are retried. Pending funding, surplus and
    ///      the holding fee are read from the vAMMs' current indices. The owed shares are held as
    ///      they are: a public settlement collects an owed share only when no funding debt is left,
    ///      and only from free collateral, never forgiving any of it, which changes nothing replayed
    ///      here (ClearingHouseFunding.settleAccountFunding, mode 2).
    function settledMargin(address account, bytes32 marketId) external view returns (uint256 debtLeft, int256 margin) {
        return _settledMarginReplay(account, marketId);
    }

    function settledMarginProjected(address account, bytes32 marketId) external view returns (uint256 debtLeft, int256 margin) {
        return _settledMarginReplay(account, marketId);
    }

    function _settledMarginReplay(address account, bytes32 marketId)
        internal
        view
        returns (uint256 debtLeft, int256 margin)
    {
        bool projectTarget = msg.sig == this.settledMarginProjected.selector;
        IClearingHouse.PositionView storage pos = positions[account][marketId];
        if (pos.size == 0) return (0, 0);

        FundingReplay memory r;
        r.quote = _quoteOf(marketId);
        if (!projectTarget && _isMarketActive[account][marketId] && _nothingToReplay(account, r.quote)) {
            r.bal = _vaultBalance(account, r.quote);
            r.reserved = _reservedMarginForToken(account, r.quote);
            return (0, int256(_backedMargin(r, pos.margin)));
        }

        r.bal = _vaultBalance(account, r.quote);
        r.reserved = _reservedMarginForToken(account, r.quote);
        if (!_quoteOracleLive(r.quote)) {
            EffectivePos memory ep0 = _effectivePosition(account, marketId, pos);
            if (r.bal > 0 && r.reserved > 0) {
                return (ep0.debt, int256(_backedMargin(r, pos.margin)) - int256(ep0.debt));
            }
            int256 pending;
            if (!_settledNow(account, marketId)) {
                pending = _pendingFundingOf(account, pos, marketId, _readMarket(marketId));
            }
            int256 net = pending + int256(ep0.claim) - int256(ep0.debt);
            if (net > 0) {
                uint256 payCap = Calculations.mulDiv(_payablePotUnits(marketId, r.quote), 1e18, _baseUnitOf(r.quote));
                if (uint256(net) > payCap) net = int256(payCap);
                return (0, int256(_backedMargin(r, pos.margin)) + net);
            }
            uint256 debtOut = uint256(-net);
            return (debtOut, int256(_backedMargin(r, pos.margin)) - int256(debtOut));
        }

        bytes32[] memory markets = _userActiveMarkets[account];
        uint256 n = markets.length;
        r.baseUnit = _baseUnitOf(r.quote);
        r.idx = _vaultIndex(r.quote);
        r.sh = _vaultShares(account, r.quote);
        r.owed = _owedUnits(account, r.quote, marketId);

        MarketReplay[] memory q = new MarketReplay[](n);
        uint256 target;
        for (uint256 i = 0; i < n; i++) {
            bytes32 id = markets[i];
            IMarketRegistry.Market memory mk = _readMarket(id);
            if (mk.quoteToken != r.quote) continue;
            IClearingHouse.PositionView storage p = positions[account][id];
            EffectivePos memory ep = _effectivePosition(account, id, p);
            IClearingHouse.FundingState storage fs = _fundingState[id];
            MarketReplay memory a = q[i];
            a.sameQuote = true;
            a.vamm = mk.vamm;
            a.margin = p.margin;
            a.mSpent = _unowedSpend[account][id].marginSpent;
            a.debt = ep.debt;
            a.debtSurplus = ep.debtSurplus;
            a.credit = ep.roundCredit;
            a.claim = ep.claim;
            a.pot = fundingPot[id];
            a.carry = fundingSurplusCarryX18[id];
            a.rcTotal = fs.roundCreditTotalX18;
            a.protPot = fs.protectedPotUnits;
            if (id == marketId) target = i;
            if (_indexReadable(mk.oracle) || (projectTarget && id == marketId)) a.settle = true;
        }
        for (uint256 i = 0; i < n; i++) {
            if (!q[i].settle) continue;
            bytes32 id = markets[i];
            (int256 funding, uint256 fee) = _pendingFundingAndFee(account, id, q[i].vamm);
            uint256 newSurplus = _pendingSurplus(account, id, q[i].vamm);
            if (funding != 0 || newSurplus != 0 || q[i].debt != 0 || q[i].claim != 0) {
                _replaySettle(r, q, i, funding, newSurplus);
            }
            if (fee != 0) {
                (, uint256 uFee) = _replayDebit(r, q, i, fee);
                q[i].debt += uFee;
                q[i].debtSurplus += uFee;
            }
        }
        for (uint256 round = 0; round <= n + 1; round++) {
            bool changed;
            for (uint256 i = 0; i < n; i++) {
                uint256 d = q[i].debt;
                if (q[i].settle && d != 0) {
                    _replaySettle(r, q, i, 0, 0);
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
            EffectivePos memory ep = _effectivePosition(account, id, positions[account][id]);
            if (!_settledNow(account, id) || ep.stale || ep.debt != 0) return false;
            if (ep.claim != 0 && _payablePotUnits(id, quoteToken) != 0 && _pnlToQuoteUnits(ep.claim, quoteToken, false) != 0) {
                return false;
            }
        }
        return true;
    }

    function _replaySettle(
        FundingReplay memory r,
        MarketReplay[] memory q,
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

        uint256 oldCredit = m.credit;
        uint256 debitX18 = net < 0 ? uint256(-net) : 0;
        uint256 used = m.credit < debitX18 ? m.credit : debitX18;
        m.credit -= used;
        debitX18 -= used;
        (uint256 paid, uint256 unpaidX18) = _replayDebit(r, q, i, debitX18);
        if (paid != 0) {
            uint256 paidX18 = Calculations.mulDiv(paid, 1e18, r.baseUnit);
            uint256 settledX18 = debitX18 - unpaidX18;
            if (paidX18 > settledX18) m.credit += paidX18 - settledX18;
        }
        if (m.credit != oldCredit) {
            m.rcTotal = m.rcTotal + m.credit > oldCredit ? m.rcTotal + m.credit - oldCredit : 0;
        }
        uint256 payingSurplus = surplus < debitX18 ? surplus : debitX18;
        uint256 carried = payingSurplus < unpaidX18 ? payingSurplus : unpaidX18;
        m.debt = unpaidX18;
        m.debtSurplus = carried;

        uint256 pot = m.pot + paid;
        if (m.protPot > pot) m.protPot = pot;
        uint256 unprot = pot - m.protPot;
        uint256 rcRes = Calculations.mulDivRoundingUp(m.rcTotal, r.baseUnit, 1e18);
        uint256 surpCap = _subFloor(unprot, rcRes);
        uint256 s = (surplus - carried) + m.carry;
        uint256 toSurp = Calculations.mulDiv(s, r.baseUnit, 1e18);
        if (toSurp > surpCap) toSurp = surpCap;
        uint256 bookedX18 = Calculations.mulDiv(toSurp, 1e18, r.baseUnit);
        uint256 left = _subFloor(s, bookedX18);
        if (m.protPot != 0) {
            uint256 unitX18 = Calculations.mulDiv(1, 1e18, r.baseUnit);
            if (unitX18 != 0 && left >= unitX18) left = left % unitX18;
        }
        m.carry = left;
        m.pot = pot - toSurp;

        if (net > 0) {
            uint256 dueX18 = uint256(net);
            uint256 payableUnits = _payablePotUnitsRaw(m.pot, m.protPot, m.carry, m.rcTotal, r.baseUnit);
            uint256 pUnits = Calculations.mulDiv(dueX18, r.baseUnit, 1e18);
            if (pUnits > payableUnits) pUnits = payableUnits;
            uint256 pX18 = Calculations.mulDiv(pUnits, 1e18, r.baseUnit);
            m.claim = dueX18 - pX18;
            if (pUnits != 0) {
                m.pot -= pUnits;
                if (m.protPot != 0) m.protPot = _subFloor(m.protPot, pUnits);
                uint256 before = r.bal;
                _replayVaultMove(r, pUnits, true);
                uint256 v = _creditValueX18(r.quote, r.bal - before);
                m.margin += v;
                r.reserved += v;
            }
        }
    }

    /// @dev Funding surplus share accrued on the position since its last settlement (epoch-clamped).
    function _pendingSurplus(address account, bytes32 marketId, address vammAddr) internal view returns (uint256) {
        IClearingHouse.PositionView storage p = positions[account][marketId];
        if (p.size == 0) return 0;
        EffectivePos memory ep = _effectivePosition(account, marketId, p);
        uint256 idx = _vammUint(
            vammAddr,
            p.size > 0
                ? IVAMM.currentCumulativeLongSurplusPerUnitX18.selector
                : IVAMM.currentCumulativeShortSurplusPerUnitX18.selector
        );
        uint256 surpD = _subFloor(idx, ep.surpIdx);
        return Calculations.mulDiv(surpD, uint256(p.size > 0 ? p.size : -p.size), 1e18);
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
        bool sameQuote;
        bool settle;
        address vamm;
        uint256 margin;
        uint256 mSpent;
        uint256 debt;
        uint256 debtSurplus;
        uint256 credit;
        uint256 claim;
        uint256 pot;
        uint256 carry;
        uint256 rcTotal;
        uint256 protPot;
    }

    function _pendingFundingAndFee(address account, bytes32 marketId, address vamm)
        internal
        view
        returns (int256 funding, uint256 fee)
    {
        IClearingHouse.PositionView storage p = positions[account][marketId];
        if (p.size == 0) return (0, 0);
        funding = _pendingFundingRaw(account, marketId, p, vamm);
        fee = _holdingFeeDue(p, _holdingFeeIndex(marketId, vamm));
    }

    function _replayDebit(
        FundingReplay memory r,
        MarketReplay[] memory q,
        uint256 i,
        uint256 debitX18
    ) internal view returns (uint256 paid, uint256 unpaidX18) {
        unpaidX18 = debitX18;
        while (unpaidX18 != 0) {
            uint256 balanceValue = r.bal == 0 ? 0 : _quoteValueX18(r.quote, r.bal);
            uint256 resBefore = r.reserved;
            uint256 cap;
            uint256 net;
            uint256 selfU;
            uint256 totalU;
            if (balanceValue != 0 && r.bal > r.owed) {
                uint256 unowed = r.bal - r.owed;
                net = r.owed == 0 ? balanceValue : _quoteValueX18(r.quote, unowed);
                if (net != 0) {
                    uint256 grossCapX18 = _capX18(q[i].margin, balanceValue, resBefore);
                    uint256 capX18;
                    if (r.owed == 0 || net >= resBefore) {
                        capX18 = _capX18(q[i].margin, net, resBefore);
                        if (capX18 > grossCapX18) capX18 = grossCapX18;
                    } else {
                        selfU = _subFloor(q[i].margin, q[i].mSpent);
                        for (uint256 k = 0; k < q.length; k++) {
                            if (q[k].sameQuote && q[k].margin > q[k].mSpent) {
                                totalU += q[k].margin - q[k].mSpent;
                            }
                        }
                        uint256 uCap = totalU == 0 ? 0 : _capX18(selfU, net, totalU);
                        if (uCap > net) uCap = net;
                        capX18 = uCap < grossCapX18 ? uCap : grossCapX18;
                    }
                    uint256 keepUnowed = _unitsWorth(r.quote, _subFloor(net, capX18));
                    cap = _subFloor(unowed, keepUnowed);
                }
            }
            if (r.owed == 0 || net >= resBefore) {
                for (uint256 k = 0; k < q.length; k++) {
                    if (q[k].sameQuote) q[k].mSpent = 0;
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
            r.reserved = _subFloor(resBefore, removed);
            if (r.owed != 0 && net < resBefore) {
                uint256 netAfter = r.bal > r.owed ? _quoteValueX18(r.quote, r.bal - r.owed) : 0;
                uint256 d = _subFloor(net, netAfter);
                if (d != 0 && net != 0) {
                    uint256 w = net < totalU ? Calculations.mulDivRoundingUp(d, totalU, net) : d;
                    uint256 uAfter = _subFloor(selfU, w);
                    q[i].mSpent = _subFloor(q[i].margin, uAfter);
                }
            }
            paid += p;
            unpaidX18 -= pX18;
            if (!capped) break;
        }
    }

    // Trade and margin steps moved from ClearingHouse and ClearingHouseLogic for size.

    function _towardIndex(uint256 markBefore, uint256 markAfter, uint256 index) internal pure returns (bool) {
        return markBefore > index
            ? markAfter < markBefore && markAfter >= index
            : markAfter > markBefore && markAfter <= index;
    }

    /// @notice Fills an openPosition or closePosition trade on the vAMM; ClearingHouse then applies it
    ///         with applyTrade.
    /// @dev Delegatecall target of ClearingHouse.openPosition and closePosition (a close is a trade
    ///      against the position no larger than it). A flip (an opposite-side trade larger
    ///      than the position) is filled as two swaps, the closing size first and then the rest, so
    ///      the closed position is realized at the closing swap's price and the new position entered
    ///      at the opening swap's price, as closePosition followed by openPosition would; if the
    ///      closing swap is clamped, leaves no room above the reserve floor for an opening swap, or
    ///      leaves remaining room above the reserve floor smaller than both `minPositionSize` and the
    ///      rest of the order, the opening one is skipped. A reduction (a close, or the closing swap of a flip) may cross the
    ///      vAMM reserve floors as far as the mark stays inside the market's price band around the
    ///      index (_bandSwap); a trade that adds exposure may trade through a floor only to restore the
    ///      mark strictly toward the index when the reserve is at/below floor or within the minimal
    ///      `needRoom` band just above it (for small/zero `minPositionSize`, up to 1 raw unit above
    ///      `minReserveBase` when buying or up to ~the quote value of 2 raw base units above
    ///      `minReserveQuote` when selling; up to `minPositionSize` base units' worth when larger).
    ///      The caller's amountLimit bounds what the trader pays or gets all in: buying base, the
    ///      quote plus the market's trade fee may not exceed it; selling base, the quote less the
    ///      trade fee may not fall below it. The fee is the one applyTrade charges on the summed quote
    ///      (rounded up, then to whole quote units as it is collected), at the rate read in this transaction, so a fee raised before the trade
    ///      executes refuses it instead of charging past the limit. A limit is a total for `size`,
    ///      scaled to the filled size if a reserve floor clamps the fill, as the vAMM scales it.
    ///      Returns the trade deltas, the closing swap quote of a flip (else 0) and the average price.
    function fillOpen(address account, bytes32 marketId, bool isLong, uint128 size, uint256 amountLimit)
        external
        returns (int256 baseDelta, int256 quoteDelta, uint256 closeQuote, uint256 avgPriceX18)
    {
        IMarketRegistry.Market memory m = _readMarket(marketId);
        IVAMM vamm = IVAMM(m.vamm);
        int256 s0 = positions[account][marketId].size;
        uint256 absS0 = uint256(s0 >= 0 ? s0 : -s0);
        bool adds = s0 == 0 || (s0 > 0) == isLong;
        uint128 first = adds || uint256(size) <= absS0 ? size : uint128(absS0);
        uint256 floor = _vammUint(address(vamm), isLong ? IVAMM.minReserveBase.selector : IVAMM.minReserveQuote.selector);
        uint256 minSz = marketRiskParams[marketId].minPositionSize;
        uint256 roomMin = minSz > 2 ? (minSz > type(uint128).max ? type(uint128).max : minSz) : 2;
        uint256 needRoom = uint256(first) < roomMin ? uint256(first) : roomMin;
        (baseDelta, quoteDelta) =
            _bandSwap(vamm, m.oracle, adds ? 0 : _bandBps(marketId), floor, needRoom, isLong, first, adds);
        int256 opened = quoteDelta;
        if (!adds && uint256(size) > absS0) {
            closeQuote = uint256(quoteDelta >= 0 ? quoteDelta : -quoteDelta);
            if (uint256(baseDelta >= 0 ? baseDelta : -baseDelta) == absS0) {
                bool canOpen = floor == 0;
                if (!canOpen) {
                    (uint256 x, uint256 y) = vamm.getReserves();
                    uint256 remaining = uint256(size) - absS0;
                    uint256 need = remaining < minSz ? remaining : minSz;
                    canOpen = _room(isLong, x, y, floor, need == 0 ? 1 : need);
                }
                if (canOpen) {
                    (int256 b2, int256 q2) = _swap(vamm, isLong, size - uint128(absS0), 0);
                    baseDelta += b2;
                    quoteDelta += q2;
                    opened = q2;
                    adds = true;
                }
            }
        }
        require(!adds || opened != 0, "no out");
        uint256 filled = uint256(baseDelta >= 0 ? baseDelta : -baseDelta);
        uint256 totalQuote = uint256(quoteDelta >= 0 ? quoteDelta : -quoteDelta);
        bool executedReduction = !adds && filled <= absS0;
        if (amountLimit != 0 && !(executedReduction && _wipedOut(m.quoteToken))) {
            // The trade fee ClearingHouseLogic._applyTrade charges on this quote, as it is collected:
            // rounded up to whole quote units, back in value.
            uint256 fee = Calculations.mulDiv(
                _pnlToQuoteUnits(Calculations.mulDivRoundingUp(totalQuote, m.feeBps, BPS_DENOMINATOR), m.quoteToken, true),
                1e18,
                _baseUnitOf(m.quoteToken)
            );
            require(
                isLong
                    ? totalQuote + fee <= Calculations.mulDiv(amountLimit, filled, size)
                    : totalQuote >= fee && totalQuote - fee >= Calculations.mulDivRoundingUp(amountLimit, filled, size),
                "slippage"
            );
        }
        avgPriceX18 = Calculations.mulDiv(totalQuote, 1e18, filled);
    }

    function _swap(IVAMM vamm, bool isLong, uint128 size, uint256 limit) internal returns (int256 b, int256 q) {
        (b, q,) = isLong ? vamm.buyBase(size, limit) : vamm.sellBase(size, limit);
    }

    /// @dev Returns true if reserves `(x, y)` have at least `b` base units of swap capacity above `floor`.
    function _room(bool buy, uint256 x, uint256 y, uint256 floor, uint256 b) internal pure returns (bool) {
        return buy ? (x >= floor && x - floor >= b) : (y > floor && Calculations.mulDiv(y, b, x + b) <= y - floor);
    }

    /// @dev Unified band-bounded swap for reductions and floor-pinned mark-restoring adds (#43).
    ///      For reductions (`!adds`), trades up to `_maxBandMarkBase(..., band)` through a reserve floor
    ///      when the fill would cross it. For exposure-adding trades (`adds`), bypasses the floor only
    ///      when the target reserve is at/below its floor or has less than `needRoom` base units of room
    ///      above it (`x <= floor || x - floor < needRoom` buying; `y <= floor || (needRoom * y) /
    ///      (x + needRoom) > y - floor` selling, where `needRoom = min(size, max(minPositionSize, 2))`,
    ///      so for small/zero `minPositionSize` up to 1 raw unit above base floor buying or ~the quote
    ///      value of 2 raw base units above quote floor selling) AND moves the mark strictly toward the
    ///      index without crossing it (`band == 0`).
    function _bandSwap(
        IVAMM vamm,
        address indexOracle,
        uint256 band,
        uint256 floor,
        uint256 needRoom,
        bool isLong,
        uint128 size,
        bool adds
    ) internal returns (int256 baseDelta, int256 quoteDelta) {
        if (floor != 0) {
            uint256 indexX18 = _tryPrice(indexOracle);
            if (indexX18 != 0) {
                (uint256 x, uint256 y) = vamm.getReserves();
                bool low = !_room(isLong, x, y, floor, needRoom);
                if (!adds || low) {
                    uint256 b = _maxBandMarkBase(x, y, band, isLong, indexX18);
                    if (b > size) b = size;
                    if (b != 0 && !_room(isLong, x, y, floor, b)) {
                        uint256 markBefore = adds ? Calculations.mulDiv(y, 1e18, x) : 0;
                        (baseDelta, quoteDelta,) = vamm.liquidationSwap(isLong, uint128(b), 0);
                        if (adds) require(_towardIndex(markBefore, _markPrice(vamm), indexX18), "no restore");
                        return (baseDelta, quoteDelta);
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
            uint256 xMin = Calculations.sqrtRatio(x, y * 1e18, hi, true)
                + Calculations.mulDivRoundingUp(1e18, 1, hi) + 2;
            return _subFloor(x, xMin);
        }
        uint256 lo = Calculations.mulDivRoundingUp(indexX18, BPS_DENOMINATOR - band, BPS_DENOMINATOR);
        uint256 xMax = Calculations.sqrtRatio(x, y * 1e18, lo, false);
        xMax = _subFloor(xMax, 2);
        return _subFloor(xMax, x);
    }

    /// @notice Removes margin from a position after ClearingHouse.removeMargin settled its funding.
    /// @dev Delegatecall target of ClearingHouse.removeMargin (msg.sender is the trader).
    function removeMargin(bytes32 marketId, uint256 amount) external {
        if (!(amount > 0)) revert AmountZero();
        if (!(_marketActive(marketId))) revert MarketNotActive();
        IClearingHouse.PositionView storage position = positions[msg.sender][marketId];
        if (!(position.margin >= amount)) revert InsufficientMargin();
        if (position.fundingDebt != 0) revert WouldBeLiquidatable();
        // Unrealized PnL is taken at the index only: the vAMM mark can be moved for one call by a
        // second account, so it must not decide how much margin leaves. Profit never counts towards
        // the initial margin below.
        IMarketRegistry.Market memory m = _readMarket(marketId);
        uint256 riskPrice = _getRiskPrice(m);
        int256 unrealizedPnL = _computeUnrealizedPnL(position, riskPrice);
        uint256 absSize = uint256(position.size > 0 ? position.size : -position.size);
        uint256 riskNotional = Calculations.mulDivRoundingUp(absSize, riskPrice, 1e18);
        IClearingHouse.MarketRiskParams storage rp = marketRiskParams[marketId];
        uint256 maintenanceMargin = Calculations.mulDivRoundingUp(riskNotional, rp.mmrBps, BPS_DENOMINATOR);
        // Use real-time collateral value for the margin component. `marginLocks` stores the nominal
        // top-up amount and is not immediately lowered when a socialized loss cut occurs: while
        // underbacked (`vaultValX18 < reserved`), `locked` is pro-rated by `vaultValX18 / reserved`
        // (rounded up), and if ordinary `deposit()` restores backing (`vaultValX18 >= reserved`), the
        // full nominal lock applies again and can hold back later fresh collateral until the position
        // is reduced or closed. However, if an underbacked account (whose pre-deposit balance valued
        // at par after haircut is below its reserved margin) calls `depositMargin`,
        // `ClearingHouseLiquidation._rebaseMargins` permanently scales down existing margins and
        // `marginLocks` of all of that account's positions in the quote token before adding the new
        // margin.
        uint256 nominalAfter = position.margin - amount;
        uint256 marginValueAfter = nominalAfter;
        uint256 locked = marginLocks[msg.sender][marketId].amount;
        {
            // Value the post-removal state: `amount` leaves the reserved sum together with the margin.
            uint256 reserved = _reservedMarginForToken(msg.sender, m.quoteToken);
            if (_isMarketActive[msg.sender][marketId]) reserved -= amount;
            if (reserved > 0) {
                uint256 vaultBal = _vaultBalance(msg.sender, m.quoteToken);
                uint256 vaultValX18 = _quoteValueX18(m.quoteToken, vaultBal);
                if (vaultValX18 < reserved) {
                    marginValueAfter = Calculations.mulDiv(nominalAfter, vaultValX18, reserved);
                    if (locked != 0) locked = Calculations.mulDivRoundingUp(locked, vaultValX18, reserved);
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
            // the initial margin of the whole position at max(mark, index) for longs and
            // max(mark, index, entryPriceX18) for shorts (preventing a short in profit from withdrawing
            // margin below its entry-price IMR floor). Moving the mark can only raise this requirement.
            uint256 markPrice = _markPrice(IVAMM(m.vamm));
            uint256 imrPrice = markPrice > riskPrice ? markPrice : riskPrice;
            if (position.size < 0 && position.entryPriceX18 > imrPrice) imrPrice = position.entryPriceX18;
            uint256 requiredMargin = Calculations.mulDiv(
                Calculations.mulDiv(absSize, imrPrice, 1e18), rp.imrBps, BPS_DENOMINATOR
            );
            int256 imrEquity = int256(marginValueAfter) + (unrealizedPnL < 0 ? unrealizedPnL : int256(0));
            if (!(imrEquity >= int256(requiredMargin))) revert IMRBreach();
            // Margin that came in through depositMargin stays on top of the initial margin until the
            // position is reduced or closed (pro-rated by backing ratio only while underbacked; nominal
            // lock is not reduced by a socialized loss cut and can hold back later fresh collateral).
            if (!(imrEquity - int256(locked) >= int256(requiredMargin))) {
                revert MarginTopUpLocked();
            }
        }

        uint256 oldM = position.margin;
        position.margin = oldM - amount;
        if (oldM != 0) _scaleSpent(msg.sender, marketId, oldM, oldM - amount);
        _totalReservedMargin[msg.sender] -= amount;
        emit IClearingHouse.MarginRemoved(msg.sender, marketId, amount);
    }

    /// @dev The one shortfall waterfall, reached only from a liquidation, for `units` token units a
    ///      liquidated account's whole balance could not pay (a realized trade loss, or with `toPot`
    ///      its unpaid funding owed to the market's receivers):
    ///      1.  the market's insurance fund pays into the vault, counted by the vault's balance delta
    ///          (_drawInsurance, which reverts the liquidation if the fund's transfer fails);
    ///      2.  the quote token's unswept funding surplus (`fundingSurplus`) is taken across its
    ///          markets (protocol income is junior to users);
    ///      2b. on a `toPot` shortfall, cancels `min(wholeUnitCarry, remainingShortfall)` (`dropCarry`)
    ///          from the target market's unbooked `fundingSurplusCarryX18[marketId]` before applying
    ///          haircut credit or depositor socialization;
    ///      2.5 if prior wipe-out profit haircuts left a negative hole (`_wipeoutState[q].hole < 0`),
    ///          that haircut credit absorbs up to `min(-hole, creditCap, rest)` (with `creditCap`
    ///          bounded by pre-draw unowned vault excess when `toPot` is true, else `type(uint256).max`),
    ///          emitting `HaircutCreditUsed(marketId, used)` and folded into `ShortfallCovered.socialized`
    ///          and `shortfallStats.socialized`;
    ///      3.  the rest is spread pro rata over every vault balance in the token
    ///          (CollateralVault.socializeLoss lowers the token's share index);
    ///      4.  only once every balance is gone (`wipedOut`), the funding pots of the token's markets
    ///          (excluding `marketId` when `toPot`) are taken in turn (they hold what payers paid and
    ///          receivers have not yet settled, which, like unrealized profit, is not cut while any
    ///          balance remains);
    ///      5.  what exceeds all of them is recorded as `uncovered` (or `unfundedFunding` when `toPot`).
    ///      With `toPot`, the covered part (`units - dropCarry - uncovered`) is added to the market's
    ///      pot (and `protectedPotUnits` is incremented by `socialized`, including `creditUsed`).
    ///      Nothing is recorded as owed by anyone. Only the token's own markets are visited
    ///      (MarketRegistry.marketIdsForQuote).
    ///      Delegatecall target of ClearingHouseLogic._coverShortfall only: ClearingHouse forwards no
    ///      call to it, so it cannot be reached from outside a liquidation.
    function coverShortfall(bytes32 marketId, address account, uint256 units, bool toPot, uint256 creditCap) external {
        IMarketRegistry.Market memory m = _readMarket(marketId);
        uint256 fromInsurance = _drawInsurance(m, units);
        uint256 rest = units - fromInsurance;
        uint256 fromSurplus;
        uint256 creditUsed;
        uint256 socialized;
        uint256 dropCarry;
        if (rest != 0) {
            bytes32[] memory ids = _marketIds(m.quoteToken);
            for (uint256 i = 0; i < ids.length && fromSurplus < rest; i++) {
                bytes32 id = ids[i];
                uint256 sp = fundingSurplus[id];
                if (sp == 0) continue;
                uint256 take = rest - fromSurplus < sp ? rest - fromSurplus : sp;
                fundingSurplus[id] = sp - take;
                fromSurplus += take;
            }
            rest -= fromSurplus;
            if (toPot && rest != 0) {
                uint256 carry = fundingSurplusCarryX18[marketId];
                uint256 carryUnits = _pnlToQuoteUnits(carry, m.quoteToken, false);
                dropCarry = carryUnits < rest ? carryUnits : rest;
                if (dropCarry != 0) {
                    uint256 dropX18 = Calculations.mulDiv(dropCarry, 1e18, _baseUnitOf(m.quoteToken));
                    fundingSurplusCarryX18[marketId] = _subFloor(carry, dropX18);
                    rest -= dropCarry;
                }
            }
            // Step 2.5: absorb prior wipe-out profit-haircut credit (hole < 0) only after InsuranceFund
            // and FundingSurplus, capped by pre-draw unowned vault excess when `toPot` is true.
            int256 h = _wipeoutState[m.quoteToken].hole;
            if (h < 0 && rest != 0 && creditCap != 0) {
                uint256 used = uint256(-h);
                if (used > creditCap) used = creditCap;
                if (used > rest) used = rest;
                _wipeoutState[m.quoteToken].hole = int128(h + int256(used));
                emit IClearingHouse.HaircutCreditUsed(marketId, used);
                rest -= used;
                creditUsed = used;
            }
            if (rest != 0) {
                for (uint256 i = 0; i < ids.length; i++) {
                    bytes32 id = ids[i];
                    if (totalLongOI[id] == 0 && totalShortOI[id] == 0) continue;
                    address vammAddr = _readMarket(id).vamm;
                    if (vammAddr == address(0)) continue;
                    uint256 g = gasleft();
                    try IVAMM(vammAddr).pokeFunding() {} catch {
                        _probeGas(g);
                    }
                }
                ICollateralVault cv = ICollateralVault(vault);
                bool wasWiped = _wipedOut(m.quoteToken);
                uint256 removed = cv.socializeLoss(m.quoteToken, rest);
                bool isWiped = _wipedOut(m.quoteToken);
                if ((!wasWiped && isWiped) || (removed != 0 && cv.totalBalances(m.quoteToken) == 0)) {
                    _wipeoutState[m.quoteToken].epoch += 1;
                }
                // Quote-wide dust-wipeout remainder beyond `rest` stays in recognized custody for
                // subsequent obligations / zero-OI excess allocation rather than one market's surplus.
                socialized = removed < rest ? removed : rest;
                if (isWiped) {
                    for (uint256 i = 0; i < ids.length; i++) {
                        bytes32 id = ids[i];
                        // A funding shortfall is owed to this market's pot: taking from it would only be
                        // credited straight back.
                        if (toPot && id == marketId) continue;
                        uint256 p = fundingPot[id];
                        uint256 rem = rest - socialized;
                        uint256 c = rem < p ? rem : p;
                        if (c != 0) {
                            fundingPot[id] = p - c;
                            socialized += c;
                            if (_fundingState[id].protectedPotUnits > p - c) {
                                _fundingState[id].protectedPotUnits = p - c;
                            }
                        }
                        if (fundingPot[id] == 0) {
                            _rollFundingEpoch(id);
                        }
                    }
                }
            }
        }
        uint256 uncovered = rest - socialized;
        socialized += creditUsed;
        uint256 effectiveShortfall = units - dropCarry;
        IClearingHouse.ShortfallStats storage st = shortfallStats[m.quoteToken];
        st.fromInsurance += fromInsurance;
        st.fromSurplus += fromSurplus;
        st.socialized += socialized;
        if (toPot) {
            st.unfundedFunding += uncovered;
            if (uncovered != 0) fundingSurplusCarryX18[marketId] = 0;
            uint256 potCredit = effectiveShortfall - uncovered;
            if (potCredit != 0) {
                fundingPot[marketId] += potCredit;
                if (socialized != 0) {
                    _fundingState[marketId].protectedPotUnits += socialized;
                }
                emit IClearingHouse.FundingPotMoved(marketId, account, int256(potCredit), 0);
            }
            if (uncovered != 0 && fundingPot[marketId] == 0) {
                _rollFundingEpoch(marketId);
            }
        } else {
            st.uncovered += uncovered;
            if (uncovered > 0) {
                require(uncovered <= uint128(type(int128).max), "Wipeout hole overflow");
                _wipeoutState[m.quoteToken].hole += int128(uint128(uncovered));
            }
        }
        totalBadDebt += socialized + uncovered;
        emit IClearingHouse.ShortfallCovered(
            marketId, account, effectiveShortfall, fromInsurance, fromSurplus, socialized, uncovered, toPot
        );
    }

    function syncFundingEpoch(address account, bytes32 marketId) external {
        _syncFundingEpoch(account, marketId, positions[account][marketId]);
    }

    function rollFundingEpoch(bytes32 marketId) external {
        _rollFundingEpoch(marketId);
    }

    function effectiveFunding(address account, bytes32 marketId)
        external
        view
        returns (uint256 debt, uint256 debtSurplus, uint256 roundCredit, uint256 payIdx, uint256 recvIdx, uint256 surpIdx)
    {
        EffectivePos memory ep = _effectivePosition(account, marketId, positions[account][marketId]);
        return (ep.debt, ep.debtSurplus, ep.roundCredit, ep.payIdx, ep.recvIdx, ep.surpIdx);
    }
}
