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

interface IClearingHouseSelfCalls {
    function endPenaltyEpisode(address account, bytes32 marketId, uint256 kind) external;
    function activeOwner() external view returns (address);
}

/// @notice Funding settlement of ClearingHouse (per market and per account), the holding fee rate
///         setter, the funding surplus sweep and the rarely used admin setters (risk parameters, OI
///         caps, liquidation price band, pending fee reroute) and the fee pushes and sweeps
///         (pushFee, sweepFees), moved out of ClearingHouse, ClearingHouseLiquidation,
///         ClearingHouseLogic and ClearingHouseViews for contract size.
/// @dev Deployed on its own and passed to ClearingHouse's constructor; intended to be reached by
///      delegatecall from ClearingHouse and ClearingHouseLiquidation in ClearingHouse's storage
///      context (direct calls operate only on this module's own empty storage). Storage layout
///      comes from ClearingHouseLogicBase (script/check-storage-layout.sh).
contract ClearingHouseFunding is ClearingHouseLogicBase {
    /// @dev Same signature as ClearingHouse.FeesSwept.
    event FeesSwept(address indexed feeRouter, address indexed token, uint256 tradeFees, uint256 liqPenalties);
    /// @dev Same signature as ClearingHouse.FeeSweepFailed.
    event FeeSweepFailed(
        address indexed feeRouter, address indexed token, bool isLiquidationPenalty, uint256 amount, bytes reason
    );

    /// @dev Highest holding fee rate: 100% of notional per year.
    uint256 private constant MAX_HOLDING_FEE_BPS_PER_YEAR = 10_000;

    // Events: signatures match IClearingHouse / ClearingHouse, so they decode from the ClearingHouse ABI.
    event FundingSettled(bytes32 indexed marketId, address indexed account, int256 fundingPayment);
    event HoldingFeeRateSet(bytes32 indexed marketId, uint256 rateBpsPerYear);
    event FundingSurplusSwept(bytes32 indexed marketId, address indexed insuranceFund, uint256 amount);

    // Errors of the admin setters: same signatures as ClearingHouse's.
    error IMRBelowMMR();
    error InvalidRiskParams();
    error MMRZero();
    error MinExceedsMax();
    error InvalidLiquidationPriceBand();
    error InvalidOpenInterestCaps();

    /// @notice Positive marker probed by ClearingHouse constructor to confirm a compatible funding module.
    function fundingModuleV4() external pure returns (bool) {
        return true;
    }

    /// @notice Sets a market's holding fee rate, in bps of notional per year.
    /// @dev Delegatecall target of ClearingHouse.setHoldingFeeRate (owner only). The market's funding
    ///      clock is first brought up to now as a settlement does (accrued while funding can be settled,
    ///      skipped while the market is paused or while oracle history reflects an outage—note that
    ///      outage time can still be charged when the feed call reverted or stopped answering while
    ///      history still reported live, matching vAMM) and the old rate accrued over it, so a change
    ///      applies from this moment on and charges no paused time (and no history-reflected outage time).
    function setHoldingFeeRate(bytes32 marketId, uint256 rateBpsPerYear) external {
        if (rateBpsPerYear > MAX_HOLDING_FEE_BPS_PER_YEAR) revert InvalidHoldingFeeRate();
        _settleFundingInternal(marketId, address(0));
        IClearingHouse.HoldingFee storage h = holdingFees[marketId];
        // A market without a rate does not move its holding fee clock (_accrueHoldingFee): it is
        // brought to the vAMM's clock (just poked by the settlement) before a rate applies, so the
        // new rate is never charged for the time the market had none.
        if (h.rateBpsPerYear == 0) {
            IMarketRegistry.Market memory m = _readMarket(marketId);
            (bool ok, uint256 live) = _liveIndexSeconds(m.vamm, false);
            if (ok && live > holdingFeeIndexSecondsAt[marketId]) holdingFeeIndexSecondsAt[marketId] = live;
            h.updatedAt = block.timestamp;
        }
        h.rateBpsPerYear = rateBpsPerYear;
        emit HoldingFeeRateSet(marketId, rateBpsPerYear);
    }

    /// @notice Moves a market's booked funding surplus out of the vault to the market's insurance fund.
    /// @dev Delegatecall target of ClearingHouse.sweepFundingSurplus (which holds the reentrancy guard).
    function sweepFundingSurplus(bytes32 marketId) external {
        IMarketRegistry.Market memory m = _readMarket(marketId);
        if (!(m.vamm != address(0))) revert MarketNotFound();
        uint256 amount = fundingSurplus[marketId];
        if (amount == 0) revert AmountZero();
        if (m.insuranceFund == address(0)) revert ZeroAddress();

        // Senior custody guard: never sweep tokens needed to back vault liabilities or funding pots,
        // and hold booked surplus inside the vault as Step-2 junior cover while wipedOut is active.
        uint256 held = _recognizedCustody(m.quoteToken);
        uint256 senior = ICollateralVault(vault).totalBalances(m.quoteToken);
        bytes32[] memory ids = _marketIds(m.quoteToken);
        for (uint256 i = 0; i < ids.length; i++) senior += fundingPot[ids[i]];
        uint256 sweep = held > senior && !_wipedOut(m.quoteToken) ? held - senior : 0;
        if (sweep > amount) sweep = amount;
        if (sweep == 0) {
            emit FundingSurplusSwept(marketId, m.insuranceFund, 0);
            return;
        }
        fundingSurplus[marketId] = amount - sweep;

        // The payers' excess debits sit in the vault with no owner: they are sent straight to the
        // fund (withdrawWithin with no account, so no share balance rounds them), which books what
        // arrived (onSurplusReceived). The transfer stays within the booked amount: with a quote
        // token that takes a surcharge from the sender less is sent, and what the vault did not lose
        // stays booked as surplus.
        (uint256 received, uint256 debited) =
            ICollateralVault(vault).withdrawWithin(address(0), m.quoteToken, sweep, m.insuranceFund);
        _checkSweepLoss(debited, received);
        if (debited < sweep) fundingSurplus[marketId] += sweep - debited;
        // The fund must book all of it: one that cannot (it holds another token) is not paid.
        if (IInsuranceFund(m.insuranceFund).onSurplusReceived(received) != received) revert SurplusNotBooked();
        emit FundingSurplusSwept(marketId, m.insuranceFund, received);
    }

    function settleFundingInternal(bytes32 marketId, address account) external {
        _settleFundingInternal(marketId, account);
    }

    /// @notice Pays `account`'s carried fundingDebt in `marketId` from newly deposited balance above
    ///         `balanceBefore` (sized via `_fitDebit` so sub-RAY burning never drops below `balanceBefore`).
    /// @dev Delegatecall target of ClearingHouseLiquidation.lockMarginTopUp.
    function payTopUpDebt(address account, bytes32 marketId, uint256 balanceBefore) external returns (uint256 paid) {
        IClearingHouse.PositionView storage pos = positions[account][marketId];
        _syncFundingEpoch(account, marketId, pos);
        uint256 debt = pos.fundingDebt;
        if (debt == 0) return 0;
        address q = _quoteOf(marketId);
        uint256 credit = pos.fundingRoundCreditX18;
        uint256 used = credit < debt ? credit : debt;
        uint256 netDebt = debt - used;
        uint256 units = _pnlToQuoteUnits(netDebt, q, true);
        uint256 bal = _vaultBalance(account, q);
        uint256 room = _subFloor(bal, balanceBefore);
        (paid,) = _fitDebit(account, q, units, room);
        if (paid == 0 && used == 0) return 0;
        if (paid != 0) ICollateralVault(vault).settlePnL(account, q, -int256(paid));
        uint256 unpaidX18;
        if (paid < units) {
            uint256 paidX18 = Calculations.mulDiv(paid, 1e18, _baseUnitOf(q));
            unpaidX18 = _subFloor(netDebt, paidX18);
        }
        uint256 surplusX18 = pos.fundingDebtSurplus;
        uint256 payingSurplus = surplusX18 < netDebt ? surplusX18 : netDebt;
        uint256 carried = payingSurplus < unpaidX18 ? payingSurplus : unpaidX18;
        pos.fundingDebt = unpaidX18;
        pos.fundingDebtSurplus = carried;
        uint256 newCredit = credit - used + _roundingExcessX18(paid, netDebt, unpaidX18, q);
        _setRoundCredit(marketId, pos, newCredit);
        _bookPot(account, marketId, q, surplusX18 - carried, paid);
    }

    /// @notice Settles funding for `account` in its active markets and in `marketId` (skipped when 0).
    /// @dev `mode` 0 (withdraw, openPosition) settles every market and ends the penalty episode of
    ///      every settled position that is no longer liquidatable; 1 (closePosition, addMargin,
    ///      depositMargin, removeMargin), 3 (liquidate) and 2 (settleFunding) settle only the markets
    ///      sharing `marketId`'s quote token, so markets on other quote tokens cannot block a close,
    ///      margin change, or liquidation, and (in mode 1, including `removeMargin`) end `marketId`'s
    ///      penalty episode and collect the owed share from free collateral when healthy. Mode 3 (liquidate) is mode 1 without
    ///      ending `marketId`'s episode: the liquidation needs it open, and reverts if the settled
    ///      position is healthy, so trying to end it would only repeat the health check. Markets
    ///      left carrying funding debt are
    ///      settled again afterwards with the free collateral left at the end. A credit in another
    ///      market is reserved as that market's margin and does not pay the debt (finding 61).
    ///      Ending an episode collects the protocol's owed share as far as the loss room allows,
    ///      from free collateral only (net of the other owed shares) for a position that stays open,
    ///      so no margin is released for it; the position keeps the rest owed, which funding debits
    ///      leave alone until then. In modes 0 and 1 the two steps feed each other: a share a
    ///      collection clears can change what a debt can use, and a paid debt can make a position
    ///      healthy, whose episode must then end. They are repeated until a round ends no episode and
    ///      pays no debt (a further round needs an episode ended or a debt paid in the round before,
    ///      bounded by the active markets), so no healthy position the mode covers is left with its
    ///      episode open. A public settlement (mode 2) must change nothing
    ///      ClearingHouseViews.settledMargin does not replay: up to `n + 2` fixpoint debt-retry rounds,
    ///      with no episode ended before them.
    ///      It always resets a healthy `marketId`'s running penalty total (the view never reads it),
    ///      but collects the owed share only once no market on the quote token carries funding debt,
    ///      and only from free collateral, up to what the loss room allows
    ///      (ClearingHouseLiquidation._endPenaltyEpisode, `kind` 1 or 2): paying owed units from free
    ///      collateral leaves the balance net of them unchanged, no margin is drawn, and nothing is
    ///      forgiven. What it does not collect stays owed for the position's next episode end. A second
    ///      settlement in the same block accrues no new funding, but can still pay an unpaid funding
    ///      claim if the market's pot has since been funded (or collect remaining debt/owed units if
    ///      free collateral increased).
    ///      Mode 4 (withdraw) is mode 0; `marketId` then carries the withdrawn token and is ignored.
    function settleAccountFunding(address account, bytes32 marketId, uint256 mode) external {
        address quote;
        if (mode == 4) {
            marketId = bytes32(0);
            mode = 0;
        } else if (mode != 0 || marketId != bytes32(0)) {
            quote = _quoteOfCaching(marketId);
        }
        bytes32[] memory markets = _userActiveMarkets[account];
        uint256 n = markets.length;
        bool[] memory settled = new bool[](n);
        for (uint256 i = 0; i < n; i++) {
            // Each market's quote token is cached for the rest of the transaction (_quoteOf).
            if (_quoteOfCaching(markets[i]) == quote || mode == 0) {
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
            if (!changed) break;
        }
        if (mode == 2 && _isMarketActive[account][marketId]) _endPenaltyEpisodeIfOpen(account, marketId, debt ? 2 : 1);
    }

    /// @dev ClearingHouse.endPenaltyEpisode (a self-call) for a position in a penalty episode
    ///      (anything charged or owed). True if the episode's owed share was settled.
    function _endPenaltyEpisodeIfOpen(address account, bytes32 marketId, uint256 kind) internal returns (bool) {
        IClearingHouse.PositionView storage position = positions[account][marketId];
        address q = _quoteOf(marketId);
        uint256 owed = _owedOf(account, marketId, q);
        if (position.liquidationPenaltyCharged != 0 || owed != 0) {
            IClearingHouseSelfCalls(address(this)).endPenaltyEpisode(account, marketId, kind);
        }
        return owed != 0 && _owedOf(account, marketId, q) == 0;
    }

    /// @dev Brings the market's holding fee index up to the vAMM's funding clock: the current rate is
    ///      accrued over the index-weighted seconds funding has accrued since the last call
    ///      (vAMM.liveIndexSeconds: each live second times the index current in it, as funding
    ///      prices it), so continuously the WAD fee per unit of base is the rate times the index
    ///      integrated over time (in discrete integer arithmetic, settlement frequency can still
    ///      affect rounded WAD accrual slightly via floor truncation in `_holdingFeeGrowth` and
    ///      per-settlement round-up in `_holdingFeeAccrued` in `ClearingHouseLogicBase`, in addition
    ///      to up-to-1-raw-unit vault share-burn rounding per settlement after a socialized loss cut). Time funding skips (market paused, gaps past the 1 hour cap,
    ///      and oracle outages reflected in oracle history—note that outage time can still be charged
    ///      when the feed call reverted or stopped answering while history still reported live) is not
    ///      charged, and the live time a pause or other vAMM flush accrued before it is. Call after the vAMM's clock
    ///      was moved. Returns the index.
    ///      A vAMM that does not implement liveIndexSeconds yet (not upgraded) grows the index by
    ///      nothing and leaves the clock where it is, so funding and trading go on, and the fee
    ///      accrues from the clock's value once the vAMM is upgraded (_liveIndexSeconds).
    ///      While the rate is 0 the index cannot grow, and nothing is read or written (the clock is
    ///      brought forward when a rate is set, setHoldingFeeRate), which keeps a settlement on a market
    ///      without a holding fee from paying for the clock.
    function _accrueHoldingFee(bytes32 marketId, address vamm) internal returns (uint256) {
        IClearingHouse.HoldingFee storage h = holdingFees[marketId];
        if (h.rateBpsPerYear == 0) return h.cumulativeX18;
        (bool ok, uint256 live) = _liveIndexSeconds(vamm, false);
        uint256 at = holdingFeeIndexSecondsAt[marketId];
        if (ok && live > at) {
            h.cumulativeX18 = _holdingFeeGrowth(h, live, at);
            holdingFeeIndexSecondsAt[marketId] = live;
        }
        h.updatedAt = block.timestamp;
        return h.cumulativeX18;
    }

    /// @dev Charges a position's holding fee like a funding debit: paid up to its margin plus the free
    ///      collateral, the units debited credited to the market's fee router (booked for sweepFees)
    ///      or, without a router, to the funding surplus for the insurance fund. The unpaid part becomes
    ///      funding debt (`fundingDebt` / `fundingDebtSurplus`); when later settled, it can be booked as
    ///      `fundingSurplus` (subject to `_bookPot` limits) to cover shortfalls or flow to the insurance
    ///      fund, with no share going to the fee router.
    ///      The position's holding fee rounding credit (what earlier fee debits' rounding up to whole
    ///      token units took beyond the fee, already at the destination) is taken off the fee first,
    ///      and what this debit's rounding takes beyond it becomes the credit, so repeated settlements
    ///      take the whole-token round-up once in total; however, settlement frequency can still
    ///      affect rounded WAD accrual slightly via integer floor truncation in `_holdingFeeGrowth`
    ///      and per-settlement round-up in `_holdingFeeAccrued` (`ClearingHouseLogicBase`), and after
    ///      a socialized loss cut (`_vaultIndex < 1e27`), vault share-burn rounding in `_chargeFunding`
    ///      (`_fitDebit`) can still cost up to 1 extra raw unit of balance drop per settlement.
    function _chargeHoldingFee(
        address account,
        bytes32 marketId,
        IClearingHouse.PositionView storage position,
        IMarketRegistry.Market memory m,
        uint256 feeX18
    ) internal {
        uint256 credit = position.holdingFeeRoundCreditX18;
        if (credit != 0) {
            uint256 used = credit < feeX18 ? credit : feeX18;
            credit -= used;
            feeX18 -= used;
        }
        // The fee's destination is credited the token units the payer was debited (rounded up, and
        // clamped to its balance); after a socialization, vault share rounding can still leave up to
        // 1 raw unit per charge unowned in custody.
        (uint256 units, uint256 unpaidX18) = _chargeFunding(account, marketId, position, m.quoteToken, feeX18);
        credit += _roundingExcessX18(units, feeX18, unpaidX18, m.quoteToken);
        if (credit != position.holdingFeeRoundCreditX18) position.holdingFeeRoundCreditX18 = credit;
        position.fundingDebt += unpaidX18;
        position.fundingDebtSurplus += unpaidX18;
        if (units == 0) return;
        if (m.feeRouter == address(0)) {
            fundingSurplus[marketId] += units;
        } else {
            uint256 grown = _credit(m.feeRouter, m.quoteToken, units);
            _bookPending(m.feeRouter, m.quoteToken, grown, false);
        }
    }

    function _settleFundingInternal(bytes32 marketId, address account) internal {
        IMarketRegistry.Market memory m = _readMarket(marketId);
        if (!(m.vamm != address(0))) revert MarketNotFound();

        IVAMM vamm = IVAMM(m.vamm);

        // No funding accrues while the market is not active (traders cannot open/close, though margin top-ups remain open).
        // What the pause flushed (debit or credit) is still settled below, so a liquidation's own
        // settlement books a paused sibling's flushed funding; the paused time itself stays uncharged.
        if (!_marketActive(marketId)) {
            vamm.skipFunding(0);
            _accrueHoldingFee(marketId, m.vamm);
        }

        // Funding accrues over time that oracle history reports as live: both the quote token's price
        // (stale round, sequencer down or in its grace period) and the market's index (the risk
        // price, without which positions can be neither closed nor liquidated) were readable. Note
        // that outage time can still be charged when the feed call reverted or stopped answering
        // while oracle history still reported live (matching vAMM). The vAMM counts those seconds
        // since its last accrual from the oracles' own history, accrues them and moves its clock past
        // the rest, wherever the outage lay in the interval and whether or not it is over; it reads
        // the market's quote token for that. The holding fee index follows the same clock.
        if (vamm.quoteToken() == address(0)) vamm.bindQuoteToken(m.quoteToken);
        // While a price is down nothing can be settled
        bool down = !_indexOracleLive(m.oracle) || !_quoteOracleLive(m.quoteToken);

        (uint256 longPay, uint256 longReceive, uint256 shortPay, uint256 shortReceive) = vamm.pokeFunding();
        uint256 feeIndex = _accrueHoldingFee(marketId, m.vamm);
        IClearingHouse.PositionView storage position = positions[account][marketId];
        if (down && position.size != 0) return;
        _syncFundingEpoch(account, marketId, position);

        uint256 currentPay;
        uint256 currentReceive;
        uint256 currentSurplus;
        if (position.size > 0) {
            currentPay = longPay;
            currentReceive = longReceive;
            currentSurplus = _vammUint(m.vamm, IVAMM.cumulativeLongSurplusPerUnitX18.selector);
        } else if (position.size < 0) {
            currentPay = shortPay;
            currentReceive = shortReceive;
            currentSurplus = _vammUint(m.vamm, IVAMM.cumulativeShortSurplusPerUnitX18.selector);
        } else {
            position.lastFundingPayIndex = 0;
            position.lastFundingReceiveIndex = 0;
            position.lastFundingSurplusIndex = 0;
            // A position opened next is charged the holding fee from now on.
            position.lastHoldingFeeIndexX18 = feeIndex;
            // A claim left from a closed position is paid from the pot to the free balance (even during outages).
            uint256 claimLeft = _fundingClaimsRaw[account][marketId];
            if (claimLeft != 0) _payFromPot(account, marketId, position, m.quoteToken, claimLeft);
            return;
        }

        uint256 payDelta = _subFloor(currentPay, position.lastFundingPayIndex);
        uint256 receiveDelta =
            _subFloor(currentReceive, position.lastFundingReceiveIndex);
        uint256 debt = position.fundingDebt;
        uint256 claim = _fundingClaimsRaw[account][marketId];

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
            uint256 surpDelta =
                _subFloor(currentSurplus, position.lastFundingSurplusIndex);
            uint256 newSurplusX18 = Calculations.mulDiv(surpDelta, absSize, 1e18);
            uint256 surplusX18 = position.fundingDebtSurplus + newSurplusX18;
            // Unified funding net set-off: funding alone never bills a net receiver from margin or
            // leaves both a claim and a funding debt simultaneously; however, the holding fee charged
            // below can still debit margin or create funding debt alongside an unpaid claim until the
            // next full settlement.
            int256 net = fundingPayment + int256(claim) - int256(debt);
            position.fundingDebt = 0;
            position.fundingDebtSurplus = 0;
            if (claim != 0) _fundingClaimsRaw[account][marketId] = 0;
            _chargeToPot(account, marketId, position, m.quoteToken, net < 0 ? uint256(-net) : 0, surplusX18);
            if (net > 0) _payFromPot(account, marketId, position, m.quoteToken, uint256(net));

            if (payDelta != 0 || receiveDelta != 0) emit FundingSettled(marketId, account, fundingPayment);
        }

        // The holding fee accrued since the last settlement, charged after funding (finding 26).
        {
            uint256 feeX18 = _holdingFeeAccrued(position, feeIndex);
            position.lastHoldingFeeIndexX18 = feeIndex;
            if (feeX18 != 0) _chargeHoldingFee(account, marketId, position, m, feeX18);
        }

        position.lastFundingPayIndex = currentPay;
        position.lastFundingReceiveIndex = currentReceive;
        position.lastFundingSurplusIndex = currentSurplus;
        _markSettled(account, marketId);
    }

    /// @dev Pays up to `dueX18` of funding owed to the account in `marketId` from the market's pot
    ///      (rounded down to token units), reserving aggregate rounding credits and unprotected carry
    ///      so receivers never drain rounding reserves or convert protected socialized pot units.
    function _payFromPot(
        address account,
        bytes32 marketId,
        IClearingHouse.PositionView storage position,
        address quoteToken,
        uint256 dueX18
    ) internal {
        if (fundingSurplusCarryX18[marketId] != 0) _bookPot(account, marketId, quoteToken, 0, 0);
        uint256 payableUnits = _payablePotUnits(marketId, quoteToken);
        uint256 paid = _pnlToQuoteUnits(dueX18, quoteToken, false);
        if (paid > payableUnits) paid = payableUnits;
        uint256 paidX18 = Calculations.mulDiv(paid, 1e18, _baseUnitOf(quoteToken));
        _fundingClaimsRaw[account][marketId] = dueX18 - paidX18;
        if (paid == 0) return;
        fundingPot[marketId] -= paid;
        IClearingHouse.FundingState storage fs = _fundingState[marketId];
        if (fs.protectedPotUnits != 0) {
            fs.protectedPotUnits = _subFloor(fs.protectedPotUnits, paid);
        }
        uint256 grown = _credit(account, quoteToken, paid);
        if (position.size != 0) {
            uint256 creditValue = _creditValueX18(quoteToken, grown);
            position.margin += creditValue;
            _totalReservedMargin[account] += creditValue;
        }
        emit IClearingHouse.FundingPotMoved(marketId, account, -int256(paid), dueX18 - paidX18);
    }

    /// @dev True when the market's index oracle is set and returns a non-zero price.
    function _indexOracleLive(address oracle) internal view returns (bool) {
        return _tryPrice(oracle) > 0;
    }

    // =========================================================================
    // Admin setters (ClearingHouse checks onlyAdmin and forwards)
    // =========================================================================

    /// @notice Sets the risk parameters for a market. Delegatecall target of ClearingHouse.setRiskParams
    ///         (owner only).
    function setRiskParams(
        bytes32 marketId,
        uint256 imrBps,
        uint256 mmrBps,
        uint256 liquidationPenaltyBps,
        uint256 penaltyCap,
        uint256 maxPositionSize,
        uint256 minPositionSize
    ) external {
        if (!(_readMarket(marketId).vamm != address(0))) revert MarketNotFound();
        if (!(imrBps > mmrBps)) revert IMRBelowMMR();
        if (!(mmrBps > 0)) revert MMRZero();
        if (imrBps > BPS_DENOMINATOR || mmrBps > BPS_DENOMINATOR / 2) revert InvalidRiskParams();
        // The liquidation fill bound in `_liquidationFill` is index * (1 -/+ (mmr - penalty)): the gap
        // must stay below 100% for the long-side floor price to be positive (`_maxBandFillBase` divides
        // by it). The check below is defensive (unreachable under the `mmrBps <= BPS_DENOMINATOR / 2`
        // bound above).
        if (!(mmrBps < BPS_DENOMINATOR + liquidationPenaltyBps)) revert InvalidLiquidationPriceBand();
        if (minPositionSize > type(uint128).max) revert InvalidRiskParams();
        if (!(minPositionSize <= maxPositionSize || maxPositionSize == 0)) revert MinExceedsMax();
        // A liquidation inside the band must leave a position at the maintenance threshold enough
        // margin to fund the penalty: band + penalty <= mmr. An unset band is capped by the getter
        // at mmr - penalty, which must itself leave at least the minimum band.
        {
            uint256 band = _liquidationPriceBandBps[marketId];
            if (band < MIN_LIQUIDATION_BAND_BPS) band = MIN_LIQUIDATION_BAND_BPS;
            if (!(band + liquidationPenaltyBps <= mmrBps)) revert InvalidLiquidationPriceBand();
        }

        marketRiskParams[marketId] = IClearingHouse.MarketRiskParams({
            imrBps: imrBps,
            mmrBps: mmrBps,
            liquidationPenaltyBps: liquidationPenaltyBps,
            penaltyCap: penaltyCap,
            maxPositionSize: maxPositionSize,
            minPositionSize: minPositionSize
        });

        emit IClearingHouse.RiskParamsSet(
            marketId, imrBps, mmrBps, liquidationPenaltyBps, penaltyCap, maxPositionSize, minPositionSize
        );
    }

    /// @notice Sets the aggregate open-interest caps for a market. 0 disables a cap.
    /// @dev Lowering a cap below current OI never traps positions: closes, pure reductions and
    ///      liquidations are never capped. When `maxGrossOI != 0`, let `side` be the post-trade OI of
    ///      the actually growing side when `maxNetOI != 0` (`longOIAfter` if `longOIAfter > longOIBefore`,
    ///      else `shortOIAfter` if `shortOIAfter > shortOIBefore`, else `0`), or `0` when
    ///      `maxNetOI == 0`. The toward-index check applies whenever `gross > maxGrossOI` OR
    ///      `(side > maxNetOI && 2 * side > maxGrossOI)` (capping non-toward opens on any growing side
    ///      at `T = max(floor(maxGrossOI / 2), maxNetOI)` when `maxNetOI != 0`; when `maxNetOI == 0`,
    ///      `side == 0`, so only `gross > maxGrossOI` triggers the check): in that branch, a trade is
    ///      accepted only if it moves the vAMM mark strictly toward the index without crossing it AND
    ///      satisfies the growing-side bound `2 * side <= maxGrossOI + maxNetOI` (checking `side`
    ///      directly against `B = floor((maxGrossOI + maxNetOI) / 2)`, preserving toward-index
    ///      arbitrage up to `B`).
    ///      For net OI, a trade may increase or flip net OI whenever `netAfter <= maxNetOI`; only when
    ///      `netAfter > maxNetOI` must net OI not rise and stay on the same side (see
    ///      ClearingHouseViews.checkOpenInterestCaps).
    /// @param maxGrossOI Cap on long OI + short OI, in base units (1e18).
    /// @param maxNetOI Cap on |long OI - short OI|, in base units (1e18). Limits new one-sided exposure only;
    ///        closes can still leave net OI above it. Requires a non-zero maxGrossOI.
    ///      Delegatecall target of ClearingHouse.setOpenInterestCaps (owner only).
    function setOpenInterestCaps(bytes32 marketId, uint128 maxGrossOI, uint128 maxNetOI) external {
        if (!(_readMarket(marketId).vamm != address(0))) revert MarketNotFound();
        // Net OI can be pushed past its cap by building both sides and then closing one, so net OI
        // caps pair with a non-zero gross OI cap (which still permits toward-index arbitrage trades).
        if (maxNetOI != 0 && (maxGrossOI == 0 || maxNetOI > maxGrossOI)) revert InvalidOpenInterestCaps();

        openInterestCaps[marketId] = IClearingHouse.OpenInterestCaps({maxGrossOI: maxGrossOI, maxNetOI: maxNetOI});
        emit IClearingHouse.OpenInterestCapsSet(marketId, maxGrossOI, maxNetOI);
    }

    /// @notice Sets how far the pre-trade mark may be worse than the index for a liquidation.
    ///         0 restores the default (5%, capped at mmrBps - liquidationPenaltyBps).
    /// @param bandBps Band in bps; at least MIN_LIQUIDATION_BAND_BPS, and bandBps + liquidationPenaltyBps
    ///        must not exceed mmrBps, so the market's risk parameters must be set first.
    ///        Delegatecall target of ClearingHouse.setLiquidationPriceBand (owner only).
    function setLiquidationPriceBand(bytes32 marketId, uint256 bandBps) external {
        if (!(_readMarket(marketId).vamm != address(0))) revert MarketNotFound();
        IClearingHouse.MarketRiskParams storage rp = marketRiskParams[marketId];
        if (bandBps != 0 && (bandBps < MIN_LIQUIDATION_BAND_BPS || bandBps + rp.liquidationPenaltyBps > rp.mmrBps)) {
            revert InvalidLiquidationPriceBand();
        }
        _liquidationPriceBandBps[marketId] = bandBps;
        emit IClearingHouse.LiquidationPriceBandSet(marketId, bandBps);
    }

    /// @notice Moves the fees and penalty shares pending for `fromRouter` in `token`, and the vault
    ///         balance booked for them, to `toRouter`.
    /// @dev Delegatecall target of ClearingHouse.reroutePendingFees (owner only). The new router must
    ///      route `token` and be bound to this clearing house (probed with a staticcall, so a router
    ///      without the getter is refused), so sweepFees can push to it.
    function reroutePendingFees(address fromRouter, address toRouter, address token) external {
        (bool ok, bytes memory ret) = toRouter.staticcall(abi.encodeWithSignature("clearinghouse()"));
        if (
            toRouter == fromRouter || !ok || ret.length < 32 || abi.decode(ret, (address)) != address(this)
                || IFeeRouter(toRouter).quoteToken() != token
        ) revert InvalidFeeRoute();
        // A socialized shortfall may have cut the router's balance below what is booked: only what is
        // left moves, shared by the two ledgers pro rata (each booking already charged earlier cuts
        // to the ledgers present then), and the rest of the booking is dropped.
        uint256 rawTrade = pendingTradeFees[fromRouter][token];
        uint256 rawTotal = rawTrade + pendingLiqPenalties[fromRouter][token];
        if (rawTotal == 0) revert AmountZero();
        (uint256 tradeFees, uint256 liqPenalties,) = _livePending(fromRouter, token, 0);
        delete pendingTradeFees[fromRouter][token];
        delete pendingLiqPenalties[fromRouter][token];
        uint256 destBefore = _vaultBalance(toRouter, token);
        uint256 movedTotal = tradeFees + liqPenalties;
        if (movedTotal != 0) ICollateralVault(vault).seize(fromRouter, toRouter, token, movedTotal);
        uint256 destGrown = _vaultBalance(toRouter, token) - destBefore;
        if (destGrown < movedTotal) {
            tradeFees = Calculations.mulDiv(destGrown, rawTrade, rawTotal);
            liqPenalties = destGrown - tradeFees;
        }
        // The new router's own ledgers take the cuts made to them so far before the moved amounts
        // join them.
        _syncPending(toRouter, token, destGrown);
        pendingTradeFees[toRouter][token] += tradeFees;
        pendingLiqPenalties[toRouter][token] += liqPenalties;
        emit IClearingHouse.PendingFeesRerouted(fromRouter, toRouter, token, tradeFees, liqPenalties);
    }

    // =========================================================================
    // Fee pushes (moved from ClearingHouseLiquidation for size)
    // =========================================================================

    /// @notice Pushes trade fees and liquidation penalty shares that stayed booked in the vault to
    ///         their fee router, which splits them.
    /// @dev Delegatecall target of ClearingHouse.sweepFees (which holds the reentrancy guard).
    ///      Permissionless when no tokens are burned in transit (`vaultLoss == received`); the amounts
    ///      can only go to the router. When transit burn is nonzero (`vaultLoss > received`, e.g., on
    ///      sender-surcharge / fee-burning tokens), only `activeOwner()` may sweep (others revert
    ///      `SweepBurnsRevenue()`); during an ownership handover `activeOwner()` is zero, so nobody
    ///      can sweep such tokens until the handover ends. Exception: in the post-socialization
    ///      dual-ledger `(1, 1)` dust escape below, the combined 2-unit withdrawal requires
    ///      `rec == 2 && deb == 2` and zero remaining balance, so even `activeOwner()` still reverts
    ///      `SweepBurnsRevenue()` in that dust case if the transfer burns or delivers fewer than 2 units.
    ///      A socialized cut of the router's vault
    ///      balance is shared pro rata by the ledgers it cut (_livePending, _bookPending). With a quote
    ///      token that takes a surcharge from the sender, the part of the booked amount the surcharge
    ///      did not leave room to send stays booked (_sendFee).
    ///      Normally, each ledger is pushed in its own self-call (ClearingHouse.pushFee), so the
    ///      failure of one (e.g. a dust ledger whose fund share the router cannot prove too small to
    ///      send) cannot hold back the other. Exception: after a socialized loss cut, when each ledger
    ///      holds 1 raw unit, the router's balance is 2 raw units, and 1 unit cannot be withdrawn
    ///      alone (`_fitDebit(..., 1, 1) == 0`), the combined 2-unit dust escape withdraws both units
    ///      and invokes both callbacks directly without isolating the two ledgers. A ledger whose push fails stays booked in full and is reported with
    ///      FeeSweepFailed and the push's revert data. When no ledger moved anything and a push failed,
    ///      the sweep reverts with the first failure, keeping both booked: a pause, a deny list or a
    ///      refusing fund fails both pushes when both ledgers send the fund a share, so it still
    ///      reverts. Outside the combined `(1, 1)` dust escape above (where both callbacks run
    ///      directly so either rejection reverts both), when one ledger's total fund target (`target =
    ///      oldOwed + newShare` in `FeeRouter._route`) is 0 — i.e., no prior owed balance on that ledger
    ///      and its new share is 0 (too small for the split, or `tradeToFundBps == 0`) — that push does
    ///      not touch the fund and goes through, and the ledger the fund refused stays booked and backed,
    ///      reported by FeeSweepFailed: nothing is lost. The event carries what left the vault balance
    ///      for each ledger.
    function sweepFees(address feeRouter, address token) external {
        (uint256 tradeFees, uint256 liqPenalties,) = _livePending(feeRouter, token, 0);
        delete pendingTradeFees[feeRouter][token];
        delete pendingLiqPenalties[feeRouter][token];
        // Post-socialization dual-ledger (1, 1) dust escape: when burning 1 unit drops balance by 2,
        // each ledger individually fits 0; withdraw 2 in one transfer and invoke both callbacks.
        if (tradeFees == 1 && liqPenalties == 1 && _vaultBalance(feeRouter, token) == 2) {
            (uint256 s1,) = _fitDebit(feeRouter, token, 1, 1);
            if (s1 == 0) {
                ICollateralVault cv = ICollateralVault(vault);
                uint256 vBefore = cv.totalOf(token);
                (uint256 rec, uint256 deb) = cv.withdrawWithin(feeRouter, token, 2, feeRouter);
                uint256 vAfter = cv.totalOf(token);
                uint256 vLoss = _subFloor(vBefore, vAfter);
                _checkSweepLoss(_subFloor(vLoss, rec), 0);
                if (rec == 2 && deb == 2 && _vaultBalance(feeRouter, token) == 0) {
                    IFeeRouter(feeRouter).onTradeFee(1);
                    IFeeRouter(feeRouter).onLiquidationPenalty(1);
                    emit FeesSwept(feeRouter, token, 1, 1);
                    return;
                }
                // Even activeOwner() reverts here: the (1, 1) dust escape requires a clean 2-unit
                // delivery (`rec == 2 && deb == 2`) and zero remaining balance to credit 1 unit to
                // each ledger callback.
                revert SweepBurnsRevenue();
            }
        }
        bool tradeFailed;
        bool liqFailed;
        bytes memory tradeErr;
        bytes memory liqErr;
        (tradeFees, tradeFailed, tradeErr) = _sweepLedger(feeRouter, token, tradeFees, false);
        (liqPenalties, liqFailed, liqErr) = _sweepLedger(feeRouter, token, liqPenalties, true);
        if ((tradeFailed || liqFailed) && tradeFees + liqPenalties == 0) {
            bytes memory err = tradeFailed ? tradeErr : liqErr;
            assembly ("memory-safe") { revert(add(err, 32), mload(err)) }
        }
        emit FeesSwept(feeRouter, token, tradeFees, liqPenalties);
    }

    /// @dev Pushes one ledger of `amount` through the ClearingHouse.pushFee self-call and returns
    ///      what left the router's vault balance. A failed push books `amount` again, emits
    ///      FeeSweepFailed and returns its revert data.
    function _sweepLedger(address feeRouter, address token, uint256 amount, bool isLiquidationPenalty)
        internal
        returns (uint256 debited, bool failed, bytes memory err)
    {
        if (amount == 0) return (0, false, err);
        uint256 before = _vaultBalance(feeRouter, token);
        bool ok;
        (ok, err) = address(this).call(
            abi.encodeWithSignature("pushFee(address,address,uint256,bool)", feeRouter, token, amount, isLiquidationPenalty)
        );
        if (ok) {
            _checkSweepLoss(abi.decode(err, (uint256)), 0);
            return (before - _vaultBalance(feeRouter, token), false, err);
        }
        _bookPending(feeRouter, token, amount, isLiquidationPenalty);
        emit FeeSweepFailed(feeRouter, token, isLiquidationPenalty, amount, err);
        return (0, true, err);
    }

    function _checkSweepLoss(uint256 lost, uint256 received) private view {
        if (lost > received && msg.sender != IClearingHouseSelfCalls(address(this)).activeOwner()) {
            revert SweepBurnsRevenue();
        }
    }

    /// @notice Withdraws a fee booked on a fee router's vault balance to the router and runs its split.
    /// @dev Delegatecall target of ClearingHouse.pushFee (self-call only, checked there), so a failing
    ///      withdrawal or split reverts both and the fee stays booked. Returns ERC-20 tokens burned in
    ///      transit (vault token loss minus router receipt), independent of vault share rounding.
    function pushFee(address feeRouter, address token, uint256 amount, bool isLiquidationPenalty)
        external
        returns (uint256 burned)
    {
        return _sendFee(feeRouter, token, amount, isLiquidationPenalty);
    }

    /// @notice Eager fee push during trade/liquidation: reverts SweepBurnsRevenue on any single-hop
    ///         transit burn (sender surcharge or recipient fee on vault-to-router transfer), keeping
    ///         the fee booked for explicit sweepFees.
    function pushFeeEager(address feeRouter, address token, uint256 amount, bool isLiquidationPenalty)
        external
        returns (uint256 burned)
    {
        burned = _sendFee(feeRouter, token, amount, isLiquidationPenalty);
        if (burned != 0) revert SweepBurnsRevenue();
    }

    /// @dev Withdraws `amount` booked on the router's vault balance within that amount, measuring actual
    ///      router balance drop (`balDrop`) for rebooking and actual ERC-20 custody burn (`vaultLoss -
    ///      received`) for loss-conditional sweep gating.
    function _sendFee(address feeRouter, address token, uint256 amount, bool isLiquidationPenalty)
        internal
        returns (uint256 burned)
    {
        uint256 live = _vaultBalance(feeRouter, token);
        if (amount > live) amount = live;
        if (amount == 0) return 0;
        (uint256 send,) = _fitDebit(feeRouter, token, amount, amount);
        if (send == 0) {
            _bookPending(feeRouter, token, amount, isLiquidationPenalty);
            return 0;
        }
        ICollateralVault cv = ICollateralVault(vault);
        uint256 vaultBefore = cv.totalOf(token);
        (uint256 received,) = cv.withdrawWithin(feeRouter, token, send, feeRouter);
        uint256 vaultAfter = cv.totalOf(token);
        uint256 vaultLoss = _subFloor(vaultBefore, vaultAfter);
        burned = _subFloor(vaultLoss, received);
        uint256 balDrop = live - _vaultBalance(feeRouter, token);
        if (balDrop < amount) _bookPending(feeRouter, token, amount - balDrop, isLiquidationPenalty);
        if (received == 0) return burned;
        if (isLiquidationPenalty) IFeeRouter(feeRouter).onLiquidationPenalty(received);
        else IFeeRouter(feeRouter).onTradeFee(received);
    }
}
