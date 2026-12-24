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
        uint256 fillX18 = Calculations.mulDiv(uint256(quoteDelta >= 0 ? quoteDelta : -quoteDelta), 1e18, absBase);
        uint256 indexX18 = _getRiskPrice(IMarketRegistry(marketRegistry).getMarket(marketId));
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
            uint256 markAfter = IVAMM(m.vamm).getMarkPrice();
            uint256 index = _getRiskPrice(m);
            bool towardIndex = markBefore > index
                ? markAfter < markBefore && markAfter >= index
                : markAfter > markBefore && markAfter <= index;
            if (!towardIndex) revert ExceedsMaxGrossOI();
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
    ///      cannot be settled now (quote oracle down), nothing is replayed: `margin` is
    ///      the backed margin plus pending funding (a credit counted only up to the market's pot, net
    ///      of the holding fee) minus carried debt, and debt is left only if the position carries
    ///      debt that cannot be settled.
    ///      Otherwise replays settleAccountFunding over the account's markets on the same quote token,
    ///      in the same order and with the same rules (ClearingHouseFunding._settleFundingInternal),
    ///      leaving out the other markets whose index oracle cannot be read, which the settlement
    ///      skips (finding 61); the position's own market is replayed even then, as its settlement
    ///      will run once its index is back (finding 59). For each market, the set-off with its pot:
    ///      what the pot owes the position (pending credit plus claim) less what it owes the pot
    ///      (pending debit and carried debt, net of the surplus share). A net credit is paid only up to the market's pot, the surplus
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
        FundingReplay memory r;
        // Every position of the account on the quote token was settled earlier in this transaction,
        // at this timestamp, and carries neither funding debt nor a claim: nothing has accrued since
        // and one settlement is final, so the replay would change nothing and the stored margin
        // stands (backed as the balance backs it). A liquidation reads this right after its own
        // settlement, so it does not replay every sibling again.
        r.quote = _quoteOf(marketId);
        r.bal = ICollateralVault(vault).balanceOf(account, r.quote);
        r.reserved = _reservedMarginForToken(account, r.quote);
        if (_isMarketActive[account][marketId] && _nothingToReplay(account, r.quote)) {
            return (0, int256(_backedMargin(r, positions[account][marketId].margin)));
        }
        {
            int256 targetFunding;
            uint256 targetFee;
            bool alone;
            {
                IMarketRegistry.Market memory own = IMarketRegistry(marketRegistry).getMarket(marketId);
                (targetFunding, targetFee) = _pendingFundingAndFee(account, marketId, own);
                alone = _userActiveMarkets[account].length <= 1 && _pendingSurplus(account, marketId, own.vamm) == 0;
            }
            IClearingHouse.PositionView storage pos = positions[account][marketId];
            // The account's only position, with nothing to settle: the stored margin stands.
            if (
                alone && targetFee == 0 && targetFunding == int256(pos.fundingDebt) && pos.fundingDebtSurplus == 0
                    && fundingClaims[account][marketId] == 0
            ) {
                return (0, int256(_backedMargin(r, pos.margin)));
            }
            // Funding is not settled while the quote oracle is down: the carried debt stays as it
            // is. While only the position's own index is down, the replay below includes the
            // position's market as its settlement will run once the index is back (finding 59).
            if (!_quoteOracleLive(r.quote)) return _unsettledMargin(r, pos, marketId, targetFunding, targetFee);
        }

        bytes32[] memory markets = _userActiveMarkets[account];
        uint256 n = markets.length;
        r.margin = new uint256[](n);
        r.baseUnit = _baseUnitOf(r.quote);
        // The balance is replayed as the vault keeps it, in shares at the loss index
        // (_replayVaultMove), so every debit and credit rounds as CollateralVault's does.
        r.idx = ICollateralVault(vault).lossIndex(r.quote);
        r.sh = ICollateralVault(vault).sharesOf(account, r.quote);
        // Owed penalty share units are kept out of every debit, as in ClearingHouseLogicBase._chargeFunding
        // (_unowedBacking): they are not free collateral that can pay funding.
        // As the settlement leaves them: units booked before a wipe-out are void (_voidStaleOwed).
        // The other positions' units are added below.
        r.owed = _owedLive(account, marketId, r.quote);
        // Debt each market carries after the first pass: its unpaid funding plus its unpaid holding fee.
        uint256[] memory debt = new uint256[](n);
        // The claim each market's position is left with after the first pass.
        uint256[] memory claim = new uint256[](n);
        // The funding rounding credit each market's position holds as the replay goes
        // (ClearingHouseLogicBase._chargeToPot).
        uint256[] memory credit = new uint256[](n);
        bool[] memory sameQuote = new bool[](n);
        IMarketRegistry.Market[] memory mks = new IMarketRegistry.Market[](n);
        uint256 target;
        for (uint256 i = 0; i < n; i++) {
            IMarketRegistry.Market memory mk = IMarketRegistry(marketRegistry).getMarket(markets[i]);
            mks[i] = mk;
            if (mk.quoteToken == r.quote && markets[i] != marketId) r.owed += _owedLive(account, markets[i], r.quote);
            // A market whose index cannot be read is skipped by the settlement (finding 61): its margin
            // stays in the reserved total, and neither its debt is paid nor its credit applied.
            if (mk.quoteToken != r.quote || (markets[i] != marketId && !_indexReadable(mk.oracle))) continue;
            sameQuote[i] = true;
            r.margin[i] = positions[account][markets[i]].margin;
            if (markets[i] == marketId) target = i;
        }
        for (uint256 i = 0; i < n; i++) {
            if (!sameQuote[i]) continue;
            IClearingHouse.PositionView storage p = positions[account][markets[i]];
            if (p.sharedDebitAt == block.timestamp) r.once |= 1 << i;
            (int256 funding, uint256 fee) = _pendingFundingAndFee(account, markets[i], mks[i]);
            uint256 newSurplus = _pendingSurplus(account, markets[i], mks[i].vamm);
            uint256 surplus = newSurplus + p.fundingDebtSurplus;
            int256 x = funding + int256(newSurplus) + int256(fundingClaims[account][markets[i]])
                - int256(p.fundingDebt) + int256(p.fundingDebtSurplus);
            credit[i] = p.fundingRoundCreditX18;
            if (x > 0) {
                uint256 claimLeft;
                (surplus, claimLeft) = _replayPotPayment(r, i, uint256(x), surplus, fundingPot[markets[i]]);
                // The uncovered surplus share is set off against the claim left first.
                uint256 off = surplus < claimLeft ? surplus : claimLeft;
                claim[i] = claimLeft - off;
                surplus -= off;
                if (surplus != 0) debt[i] = _replayCreditedDebit(r, i, surplus, credit);
            } else if (uint256(-x) + surplus != 0) {
                debt[i] = _replayCreditedDebit(r, i, uint256(-x) + surplus, credit);
            }
            // The fee is already net of the position's holding fee rounding credit (_holdingFeeDue).
            if (fee != 0) debt[i] += _replayDebit(r, i, fee);
        }
        // The retry of the markets left in debt. It settles the market again, which nets the debt
        // against the claim the first pass left (ClearingHouseFunding._settleFundingInternal; a claim
        // is left only where the pot ran short, so nothing more is paid from it): only the part of the
        // debt beyond that claim is charged to the balance again. As in settleAccountFunding, the
        // rounds are repeated while one pays any debt (a debit that wipes a margin can raise the
        // backing of the markets before it), at most n + 2 of them.
        _replayRetries(r, debt, claim, credit);
        debtLeft = debt[target];
        margin = int256(_backedMargin(r, r.margin[target])) - int256(debt[target]);
    }

    /// @dev settledMargin's retry rounds of the markets left in `debt` (see there).
    function _replayRetries(FundingReplay memory r, uint256[] memory debt, uint256[] memory claim, uint256[] memory credit)
        internal
        view
    {
        uint256 n = debt.length;
        for (uint256 round = 0; round <= n + 1; round++) {
            bool changed;
            for (uint256 i = 0; i < n; i++) {
                uint256 d = debt[i];
                if (d == 0) continue;
                uint256 off = claim[i] < d ? claim[i] : d;
                claim[i] -= off;
                debt[i] = d == off ? 0 : _replayCreditedDebit(r, i, d - off, credit);
                if (debt[i] < d) changed = true;
            }
            if (!changed) break;
        }
    }

    /// @dev settledMargin while the position's funding cannot be settled (quote oracle down): the
    ///      backed margin plus the pending credit up to the pot, less the holding fee and the carried
    ///      debt, which stays unless the credit covers it.
    function _unsettledMargin(
        FundingReplay memory r,
        IClearingHouse.PositionView storage pos,
        bytes32 marketId,
        int256 targetFunding,
        uint256 targetFee
    ) internal view returns (uint256, int256) {
        if (targetFunding > 0) {
            uint256 potX18 = Calculations.mulDiv(fundingPot[marketId], 1e18, _baseUnitOf(r.quote));
            if (uint256(targetFunding) > potX18) targetFunding = int256(potX18);
        }
        return (
            targetFee == 0 && targetFunding - int256(pos.fundingDebt) >= 0 ? 0 : pos.fundingDebt,
            int256(_backedMargin(r, pos.margin)) + targetFunding - int256(targetFee) - int256(pos.fundingDebt)
        );
    }

    /// @dev True if every open position of the account on `quoteToken` was settled at this timestamp
    ///      earlier in this transaction (_settledNow) and carries no funding debt and no claim the
    ///      market's pot could pay now: a claim below one token unit, or with an empty pot, is paid
    ///      nothing by a settlement, so it changes nothing replayed.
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

    /// @dev Replays ClearingHouseFunding._payFromPot of `dueX18` against market `i` with pot `pot`:
    ///      returns the surplus share the payment leaves uncovered and the claim it leaves.
    function _replayPotPayment(FundingReplay memory r, uint256 i, uint256 dueX18, uint256 surplusX18, uint256 pot)
        internal
        view
        returns (uint256, uint256)
    {
        uint256 paid = Calculations.mulDiv(dueX18, r.baseUnit, 1e18);
        if (paid > pot) paid = pot;
        if (paid == 0) return (surplusX18, dueX18);
        uint256 paidX18 = Calculations.mulDiv(paid, 1e18, r.baseUnit);
        // The surplus share in whole units, rounded down; the fraction left stays uncovered.
        uint256 toSurplus = Calculations.mulDiv(paidX18 < surplusX18 ? paidX18 : surplusX18, r.baseUnit, 1e18);
        uint256 toSurplusX18 = Calculations.mulDiv(toSurplus, 1e18, r.baseUnit);
        uint256 credit = paid - toSurplus;
        if (credit != 0) {
            // Margin is the value of what the balance grew by, as ClearingHouseLogicBase._credit measures it.
            uint256 before = r.bal;
            _replayVaultMove(r, credit, true);
            uint256 v = _creditValueX18(r.quote, r.bal - before);
            r.margin[i] += v;
            r.reserved += v;
        }
        return (surplusX18 - toSurplusX18, dueX18 - paidX18);
    }

    /// @dev Funding surplus share accrued on the position since its last settlement (the surplus
    ///      index of its side, as the next accrual would leave it), on the market's vAMM `vammAddr`.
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

    /// @dev Replays CollateralVault.settlePnL of `units` for the account: a credit mints shares
    ///      rounded down, a debit burns them rounded up (capped at the holder's), and the balance is
    ///      the shares at the loss index rounded down, exactly as CollateralVault._credit, _debit and
    ///      _balanceOf. Tracking the shares, not the balance, keeps a sequence of moves exact. As in
    ///      _debit, a move of 0 changes nothing, and a debit that leaves the balance at 0 burns the
    ///      sub-unit shares left too, so a later credit does not add onto them.
    function _replayVaultMove(FundingReplay memory r, uint256 units, bool credit) internal pure {
        if (units == 0) return;
        // At the full index (RAY) both conversions are exact, as the vault's shortcut there.
        uint256 s =
            credit ? Calculations.mulDiv(units, 1e27, r.idx) : Calculations.mulDivRoundingUp(units, 1e27, r.idx);
        r.sh = credit ? r.sh + s : (s < r.sh ? r.sh - s : 0);
        r.bal = Calculations.mulDiv(r.sh, r.idx, 1e27);
        if (!credit && r.bal == 0) r.sh = 0;
    }

    /// @dev State of the funding settlement settledMargin replays.
    struct FundingReplay {
        address quote;
        uint256 bal;
        uint256 sh;
        uint256 idx;
        uint256 reserved;
        uint256 baseUnit;
        // Penalty share units owed on the quote token (ClearingHouseLogicBase._owedUnits)
        uint256 owed;
        // What the last uncapped replayed debit paid beyond the debit (_replayDebit)
        uint256 excess;
        // Markets (bit i) whose debit the owed units bound has paid at this timestamp
        // (PositionView.sharedDebitAt): they pay nothing more of it.
        uint256 once;
        uint256[] margin;
    }

    /// @dev Pending funding of a position without the holding fee, and the holding fee: the two
    ///      debits ClearingHouseFunding._settleFundingInternal charges separately. _pendingFunding folds
    ///      the fee into the funding. `m` is the market's registry entry.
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

    /// @dev Replays ClearingHouseLogicBase._chargeToPot of `debit` against market `i`: the market's
    ///      funding rounding credit `credit[i]` is taken off the debit first, and what the debit's
    ///      rounding up to token units takes beyond it becomes the credit. Returns the part unpaid.
    function _replayCreditedDebit(FundingReplay memory r, uint256 i, uint256 debit, uint256[] memory credit)
        internal
        view
        returns (uint256 unpaid)
    {
        uint256 used = credit[i] < debit ? credit[i] : debit;
        r.excess = 0;
        unpaid = _replayDebit(r, i, debit - used);
        credit[i] = credit[i] - used + r.excess;
    }

    /// @dev Replays ClearingHouseLogicBase._chargeFunding of `debit` against market `i` (repeated while a
    ///      capped debit still pays and the margin's own share binds) and returns the part left
    ///      unpaid: the same cap on what the unowed part of the balance keeps (_capUnits) bounds the
    ///      drop, which share rounding can make a unit larger than the debit
    ///      (Calculations.fitDebit); the debit is paid in tokens at par; the margin is cut by the
    ///      nominal margin of the value the debit removed (_marginUsed), or wholly when the cap
    ///      bounds the debit and the owed units do not leave the rest short of the reserved margin.
    function _replayDebit(FundingReplay memory r, uint256 i, uint256 debit) internal view returns (uint256) {
        uint256 balanceValue = r.bal == 0 ? 0 : _quoteValueX18(r.quote, r.bal);
        uint256 value = _netOfOwed(r.quote, r.bal, balanceValue, r.owed);
        uint256 units = Calculations.mulDivRoundingUp(debit, r.baseUnit, 1e18);
        (uint256 paid,) = Calculations.fitDebit(
            r.sh, r.idx, units, _capUnits(r.quote, _capX18(r.margin[i], value, r.reserved), r.bal, value, r.owed)
        );
        if (paid == 0) return debit;
        bool shared = r.owed != 0 && value < r.reserved;
        if (shared && paid < units) {
            if (r.once >> i & 1 != 0) return debit;
            r.once |= 1 << i;
        }
        _replayVaultMove(r, paid, false);
        uint256 cut = paid < units && !shared
            ? r.margin[i]
            : _marginUsed(balanceValue, r.bal == 0 ? 0 : _quoteValueX18(r.quote, r.bal), r.reserved);
        if (cut > r.margin[i]) cut = r.margin[i];
        r.margin[i] -= cut;
        r.reserved = r.reserved > cut ? r.reserved - cut : 0;
        uint256 paidX18 = Calculations.mulDiv(paid, 1e18, r.baseUnit);
        if (paid < units) {
            // A capped debit that paid something is charged again on the backing it left, unless the
            // owed units bound it (it then pays once, as _chargeFunding).
            return shared ? debit - paidX18 : _replayDebit(r, i, debit - paidX18);
        }
        // The units paid beyond the debit (ClearingHouseLogicBase._roundingExcessX18)
        r.excess = paidX18 > debit ? paidX18 - debit : 0;
        return 0;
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

    /// @notice Takes up to `need` token units of surplus margin from the account's positions in
    ///         `quoteToken` (except `skipMarket`) into free collateral; see _drawSurplusMargin.
    /// @dev Reached through ClearingHouse.delegateView (ClearingHouseLiquidation._collectQuote runs
    ///      _drawSurplusMargin directly).
    function drawSurplusMargin(address account, address quoteToken, uint256 need, uint256 balanceLeft, bytes32 skipMarket)
        external
        returns (uint256)
    {
        return _drawSurplusMargin(account, quoteToken, need, balanceLeft, skipMarket);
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
    ///      (rounded up, then to whole token units as it is collected), at the rate read in this transaction, so a fee raised before the trade
    ///      executes refuses it instead of charging past the limit. A limit is a total for `size`,
    ///      scaled to the filled size if a reserve floor clamps the fill, as the vAMM scales it.
    ///      Returns the trade deltas, the closing swap quote of a flip (else 0) and the average price.
    function fillOpen(address account, bytes32 marketId, bool isLong, uint128 size, uint256 amountLimit)
        external
        returns (int256 baseDelta, int256 quoteDelta, uint256 closeQuote, uint256 avgPriceX18)
    {
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        IVAMM vamm = IVAMM(m.vamm);
        int256 s0 = positions[account][marketId].size;
        uint256 absS0 = uint256(s0 >= 0 ? s0 : -s0);
        bool adds = s0 == 0 || (s0 > 0) == isLong;
        if (adds) {
            // New exposure on a reserve already below its floor may trade on through it toward the
            // index, never past it (band 0): an open that restores a mark a capped liquidation left
            // out of the band is not refused because that liquidation left the reserve below its
            // floor. A reserve at or above its floor still clamps an open at the floor.
            (baseDelta, quoteDelta, avgPriceX18,) = _reduceSwap(vamm, m.oracle, 0, isLong, size);
        } else if (uint256(size) <= absS0) {
            (baseDelta, quoteDelta, avgPriceX18,) = _reduceSwap(vamm, m.oracle, _bandBps(marketId), isLong, size);
        } else {
            bool crossed;
            (baseDelta, quoteDelta,, crossed) =
                _reduceSwap(vamm, m.oracle, _bandBps(marketId), isLong, uint128(absS0));
            closeQuote = uint256(quoteDelta >= 0 ? quoteDelta : -quoteDelta);
            // A closing swap that crossed a floor left the reserve below it, where the opening swap
            // (new exposure) cannot fill: the flip ends at the close, as a clamped one does.
            if (!crossed && uint256(baseDelta >= 0 ? baseDelta : -baseDelta) == absS0) {
                (int256 b2, int256 q2,) = _swap(vamm, isLong, size - uint128(absS0), 0);
                baseDelta += b2;
                quoteDelta += q2;
            }
        }
        uint256 filled = uint256(baseDelta >= 0 ? baseDelta : -baseDelta);
        uint256 totalQuote = uint256(quoteDelta >= 0 ? quoteDelta : -quoteDelta);
        if (amountLimit != 0) {
            // The trade fee ClearingHouseLogic._applyTrade charges on this quote, as _routeTradeFee
            // collects it: rounded up to whole token units (_feeCollectedX18).
            uint256 fee =
                _feeCollectedX18(Calculations.mulDivRoundingUp(totalQuote, m.feeBps, BPS_DENOMINATOR), m.quoteToken);
            require(
                isLong
                    ? totalQuote + fee <= Calculations.mulDiv(amountLimit, filled, size)
                    : totalQuote > fee && totalQuote - fee >= Calculations.mulDivRoundingUp(amountLimit, filled, size),
                "slippage"
            );
        }
        if (closeQuote != 0) avgPriceX18 = Calculations.mulDiv(totalQuote, 1e18, filled);
    }

    function _swap(IVAMM vamm, bool isLong, uint128 size, uint256 limit)
        internal
        returns (int256, int256, uint256)
    {
        return isLong ? vamm.buyBase(size, limit) : vamm.sellBase(size, limit);
    }

    /// @dev Swap that reduces a position by `size` (with `band` the market's price band), or that
    ///      adds exposure (with `band` 0, and only through a reserve already below its floor);
    ///      `crossed` when it traded through a reserve floor.
    ///      A reserve on its floor must not trap a position: later trades and index moves can bring a
    ///      reserve down to the floor with the mark at the index, so no arbitrage refills it, and the
    ///      floored swap would then clamp every close on that side to nothing. Nor may it refuse the
    ///      open that brings a mark back toward the index: a capped liquidation can leave the mark
    ///      out of the band with a reserve still below its floor, and only an order on the other
    ///      side then restores it. Here B = min(size, the largest size after which the mark is still
    ///      inside `band` around the index (_maxBandMarkBase); with band 0, not past the index). If a fill of B would take a reserve below its floor, B is traded
    ///      through the floors (vAMM.liquidationSwap), which fills more than the floored swap could;
    ///      otherwise the floored swap of `size` fills at least B. With no floor set, or while the
    ///      index cannot be read, or with the mark already past the band against the position, it is
    ///      the floored swap. So a reduction leaves the reserves below a floor only as far as a mark
    ///      inside the band: it never moves the mark out of the band (which would also hold up
    ///      liquidations on that side, ClearingHouseLiquidation._checkLiquidationMark), and its
    ///      average fill, between the marks before and after, is inside the band too. A larger
    ///      position closes in band-sized parts as arbitrage brings the mark back toward the index.
    function _reduceSwap(IVAMM vamm, address indexOracle, uint256 band, bool isLong, uint128 size)
        internal
        returns (int256 baseDelta, int256 quoteDelta, uint256 avgPriceX18, bool crossed)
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
                uint256 b = _maxBandMarkBase(x, y, band, isLong, indexX18);
                if (b > size) b = size;
                // The vAMM swap fee is fixed at 0: buying b leaves x - b base; selling b pays out
                // floor(y * b / (x + b)) quote.
                // New exposure (band 0) trades through only a reserve already below its floor.
                if (
                    b != 0 && (band != 0 || (isLong ? x < floor : y < floor))
                        && (isLong ? x < floor + b : y - (y * b) / (x + b) < floor)
                ) {
                    (baseDelta, quoteDelta, avgPriceX18) = vamm.liquidationSwap(isLong, uint128(b), 0);
                    return (baseDelta, quoteDelta, avgPriceX18, true);
                }
            }
        }
        (baseDelta, quoteDelta, avgPriceX18) = _swap(vamm, isLong, size, 0);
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
        // Unrealized PnL is taken at the index only: the vAMM mark can be moved for one call by a
        // second account, so it must not decide how much margin leaves. Profit never counts towards
        // the initial margin below.
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        // Margin stays while liquidations wait for the quote price (reaction window)
        _checkReactionWindow(m.quoteToken);
        uint256 riskPrice = _getRiskPrice(m);
        int256 unrealizedPnL = _computeUnrealizedPnL(position, riskPrice);
        uint256 absSize = uint256(position.size > 0 ? position.size : -position.size);
        uint256 riskNotional = Calculations.mulDivRoundingUp(absSize, riskPrice, 1e18);
        IClearingHouse.MarketRiskParams storage rp = marketRiskParams[marketId];
        uint256 maintenanceMargin = Calculations.mulDivRoundingUp(riskNotional, rp.mmrBps, BPS_DENOMINATOR);
        // Use real-time collateral value for the margin component
        uint256 nominalAfter = position.margin - amount;
        uint256 marginValueAfter = nominalAfter;
        uint256 locked = marginLocks[msg.sender][marketId].amount;
        {
            // Value the post-removal state: `amount` leaves the reserved sum together with the margin.
            uint256 reserved = _reservedMarginForToken(msg.sender, m.quoteToken);
            if (_isMarketActive[msg.sender][marketId]) reserved -= amount;
            if (reserved > 0) {
                // Without the penalty share units still owed on the token, which back no margin.
                uint256 vaultBal = _spendableUnits(
                    msg.sender, m.quoteToken, marketId, ICollateralVault(vault).balanceOf(msg.sender, m.quoteToken)
                );
                uint256 vaultValX18 = _quoteValueX18(m.quoteToken, vaultBal);
                if (vaultValX18 < reserved) {
                    marginValueAfter = Calculations.mulDiv(nominalAfter, vaultValX18, reserved);
                    // The lock is backed in the same ratio as the margin it is part of.
                    locked = Calculations.mulDivRoundingUp(locked, vaultValX18, reserved);
                }
            }
        }
        // A position left carrying funding debt by the settlement is liquidatable (as
        // ClearingHouse._isLiquidatable reads it) and keeps its margin.
        if (position.fundingDebt != 0) revert WouldBeLiquidatable();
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
            if (!(imrEquity - int256(locked) >= int256(requiredMargin))) {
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
            fundingPot[marketId] += units - uncovered;
        } else {
            st.uncovered += uncovered;
            // Taken off the realized profits of the wiped-out book (ClearingHouseLogic._settleTradePnL).
            if (uncovered != 0) uncoveredLeft[m.quoteToken] += uncovered;
        }
        totalBadDebt += socialized + uncovered;
        emit IClearingHouse.ShortfallCovered(
            marketId, account, units, fromInsurance, fromSurplus, socialized, uncovered, toPot
        );
    }

    /// @notice Adds a depositMargin top-up to the position's margin, then bounds and locks it. Returns
    ///         the margin added.
    /// @dev Delegatecall target of ClearingHouse.depositMargin, after the vault credited the deposit;
    ///      `balanceBefore` is the balance ClearingHouseLogic.applyMarginDeposit returned, after the
    ///      deposit paid the position's funding debt. The margin added is
    ///      the value of what the balance grew by: after a socialization (index below RAY) the vault
    ///      mints the deposit's shares rounded down, so the balance can grow by one unit less than it
    ///      received, and reserving the received amount would leave the other margins short of
    ///      backing. The position's equity after the top-up
    ///      (margin as funding settlement leaves it, plus min(unrealized PnL at the index, 0)) may not
    ///      exceed its initial margin at the index, unless nothing was added. The index is used alone: the vAMM mark can be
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
        (, int256 equityAfter) = settledMargin(account, marketId);
        int256 unrealizedPnL = _computeUnrealizedPnL(position, riskPrice);
        if (unrealizedPnL < 0) equityAfter += unrealizedPnL;
        uint256 absSize = uint256(position.size > 0 ? position.size : -position.size);
        uint256 imrMargin =
            Calculations.mulDiv(Calculations.mulDiv(absSize, riskPrice, 1e18), rateBps, BPS_DENOMINATOR);
        // A deposit that only paid funding debt (ClearingHouseLogic.applyMarginDeposit) adds nothing.
        if (valueX18 != 0 && equityAfter > int256(imrMargin)) revert ExceedsMarginTopUp();
        IClearingHouse.MarginLock storage lock = marginLocks[account][marketId];
        lock.amount += valueX18;
        lock.size = absSize;
    }
}
