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
    function owner() external view returns (address);
    function pendingOwner() external view returns (address);
    function handoverCooldownUntil() external view returns (uint256);
}

/// @notice Funding settlement of ClearingHouse (per market and per account), the holding fee rate
///         setter, the funding surplus sweep and the rarely used admin setters (risk parameters, OI
///         caps, liquidation price band, pending fee reroute) and the fee pushes and sweeps
///         (pushFee, sweepFees), moved out of ClearingHouse, ClearingHouseLiquidation,
///         ClearingHouseLogic and ClearingHouseViews for contract size.
/// @dev Deployed on its own and passed to ClearingHouse's constructor; reached only by delegatecall from ClearingHouse
///      and ClearingHouseLiquidation, i.e. always in ClearingHouse's storage context. Storage layout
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
    error MMRZero();
    error RiskParamsOutOfRange();
    error MinExceedsMax();
    error InvalidLiquidationPriceBand();
    error InvalidOpenInterestCaps();
    /// @notice A sweep or fee push whose transfer lost part of the amount to a token fee was not made by
    ///         the owner.
    error LossySweepNotOwner();

    /// @dev Transient slot holding the caller of the sweepFees in progress, read by the pushes it makes
    ///      (ClearingHouse.pushFee runs as a self-call, whose msg.sender is the ClearingHouse itself).
    bytes32 private constant _SWEEPER_SLOT = keccak256("ClearingHouseFunding.sweeper");

    /// @notice Sets a market's holding fee rate, in bps of notional per year.
    /// @dev Delegatecall target of ClearingHouse.setHoldingFeeRate (owner only). The market's funding
    ///      clock is first brought up to now as a settlement does (accrued while funding can be settled,
    ///      skipped while the market is paused or an oracle is down) and the old rate accrued over it,
    ///      so a change applies from this moment on and charges no paused or outage time.
    function setHoldingFeeRate(bytes32 marketId, uint256 rateBpsPerYear) external {
        if (rateBpsPerYear > MAX_HOLDING_FEE_BPS_PER_YEAR) revert InvalidHoldingFeeRate();
        _settleFundingInternal(marketId, address(0));
        IClearingHouse.HoldingFee storage h = holdingFees[marketId];
        // A market without a rate does not move its holding fee clock (_accrueHoldingFee): it is
        // brought to the vAMM's clock (just poked by the settlement) before a rate applies, so the
        // new rate is never charged for the time the market had none.
        if (h.rateBpsPerYear == 0) {
            IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
            (bool ok, uint256 live) = _liveIndexSeconds(m.vamm, false);
            if (ok && live > holdingFeeIndexSecondsAt[marketId]) holdingFeeIndexSecondsAt[marketId] = live;
            h.updatedAt = block.timestamp;
        }
        h.rateBpsPerYear = rateBpsPerYear;
        emit HoldingFeeRateSet(marketId, rateBpsPerYear);
    }

    /// @notice Moves a market's booked funding surplus out of the vault to the market's insurance fund.
    /// @dev Delegatecall target of ClearingHouse.sweepFundingSurplus (which holds the reentrancy guard).
    ///      Anyone may sweep while the transfer delivers all it costs the vault. A transfer that loses
    ///      part of the amount to a token fee (a sender surcharge, or a fee taken from the recipient)
    ///      may only be made by the owner (_requireLosslessOrOwner): with a flat fee per transfer, a
    ///      sweep every time the surplus reaches a few units would burn most of it, so only the owner
    ///      chooses when such a surplus is large enough to move.
    function sweepFundingSurplus(bytes32 marketId) external {
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        if (!(m.vamm != address(0))) revert MarketNotFound();
        uint256 booked = fundingSurplus[marketId];
        if (booked == 0) revert AmountZero();
        if (m.insuranceFund == address(0)) revert ZeroAddress();
        // Only what the vault holds beyond every balance (CollateralVault.totalBalances) is sent, so
        // depositors stay senior to the protocol's surplus: with nothing beyond them nothing moves
        // and the whole amount stays booked.
        uint256 amount;
        {
            uint256 held = ICollateralVault(vault).totalOf(m.quoteToken);
            uint256 owed = ICollateralVault(vault).totalBalances(m.quoteToken);
            amount = held > owed ? held - owed : 0;
            if (amount > booked) amount = booked;
        }
        fundingSurplus[marketId] = 0;

        // The payers' excess debits sit in the vault with no owner: they are sent straight to the
        // fund (withdrawWithin with no account, so no share balance rounds them), which books what
        // arrived (onSurplusReceived). The transfer stays within the booked amount: with a quote
        // token that takes a surcharge from the sender less is sent, and what the vault did not lose
        // stays booked as surplus.
        (uint256 received, uint256 debited) = amount == 0
            ? (uint256(0), uint256(0))
            : ICollateralVault(vault).withdrawWithin(address(0), m.quoteToken, amount, m.insuranceFund);
        fundingSurplus[marketId] = booked - debited;
        _requireLosslessOrOwner(received, debited, msg.sender);
        // The fund must book all it receives: one that cannot (it holds another token) is not paid.
        if (received != 0 && IInsuranceFund(m.insuranceFund).onSurplusReceived(received) != received) {
            revert SurplusNotBooked();
        }
        emit FundingSurplusSwept(marketId, m.insuranceFund, received);
    }

    /// @notice Settles funding for `account` in its active markets and in `marketId` (skipped when 0).
    /// @dev `mode` 0 (withdraw, openPosition) settles every market and ends the penalty episode of
    ///      every settled position that is no longer liquidatable; 1 (closePosition, addMargin,
    ///      depositMargin), 3 (liquidate) and 2 (settleFunding) settle only the markets sharing
    ///      `marketId`'s quote token, so markets on other quote tokens cannot block a close or
    ///      liquidation, and end only `marketId`'s episode. Mode 3 (liquidate) is mode 1 without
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
    ///      ClearingHouseViews.settledMargin does not replay: no episode is ended before its retries,
    ///      which are repeated, as the view's, until a round pays no debt. It always resets a healthy `marketId`'s running penalty total (the view never reads it),
    ///      but collects the owed share only once no market on the quote token carries funding debt,
    ///      and only from free collateral, up to what the loss room allows
    ///      (ClearingHouseLiquidation._endPenaltyEpisode, `kind` 1 or 2): paying owed units from free
    ///      collateral leaves the balance net of them unchanged, no margin is drawn, and nothing is
    ///      forgiven. What it does not collect stays owed for the position's next episode end. One
    ///      settlement is final: a second one in the same block changes nothing.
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
        // Owed penalty share units booked before a wipe-out are void (_voidStaleOwed), before any
        // settlement below keeps them out of what funding may spend.
        for (uint256 i = 0; i < n; i++) {
            _voidStaleOwed(account, markets[i]);
        }
        if (marketId != bytes32(0)) _voidStaleOwed(account, marketId);
        for (uint256 i = 0; i < n; i++) {
            // Each market's quote token is cached for the rest of the transaction (_quoteOf), in
            // every mode, so the reserved margin sums the settlements read find it cached.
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
        uint256 owed = liquidationPenaltyOwedUnits[account][marketId];
        if (position.liquidationPenaltyCharged != 0 || owed != 0) {
            IClearingHouseSelfCalls(address(this)).endPenaltyEpisode(account, marketId, kind);
        }
        return owed != 0 && liquidationPenaltyOwedUnits[account][marketId] == 0;
    }

    /// @dev Brings the market's holding fee index up to the vAMM's funding clock: the current rate is
    ///      accrued over the index-weighted seconds funding has accrued since the last call
    ///      (vAMM.liveIndexSeconds: each live second times the index current in it, as funding
    ///      prices it), so the fee per unit of base is the rate times the index integrated over time
    ///      and a position's fee does not depend on when it is settled. Time funding skips (market
    ///      paused, quote or index oracle down, gaps past the 1 hour cap) is never charged, and the
    ///      live time a pause or other vAMM flush accrued before it is. Call after the vAMM's clock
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
    ///      or, without a router, to the funding surplus for the insurance fund. The unpaid part is carried
    ///      as funding debt with a surplus share, so once paid it goes to the insurance fund.
    ///      The position's holding fee rounding credit (what earlier fee debits' rounding up to whole
    ///      token units took beyond the fee, already at the destination) is taken off the fee first,
    ///      and what this debit's rounding takes beyond it becomes the credit, so repeated settlements
    ///      take the round-up once in total.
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
        // clamped to its balance), so no unit leaves the payer without reaching the destination.
        (uint256 units, uint256 unpaidX18) = _chargeFunding(account, marketId, position, m.quoteToken, feeX18);
        credit += _roundingExcessX18(units, feeX18, unpaidX18, m.quoteToken);
        if (credit != position.holdingFeeRoundCreditX18) position.holdingFeeRoundCreditX18 = credit;
        position.fundingDebt += unpaidX18;
        position.fundingDebtSurplus += unpaidX18;
        if (units == 0) return;
        if (m.feeRouter == address(0)) {
            fundingSurplus[marketId] += units;
        } else {
            // Booked as what the router's balance can give back (_creditedUnits).
            (uint256 idx, uint256 sh) = _sharesBefore(m.feeRouter, m.quoteToken);
            ICollateralVault(vault).settlePnL(m.feeRouter, m.quoteToken, int256(units));
            _bookPending(m.feeRouter, m.quoteToken, _creditedUnits(m.feeRouter, m.quoteToken, idx, sh, units), false);
        }
    }

    function _settleFundingInternal(bytes32 marketId, address account) internal {
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        if (!(m.vamm != address(0))) revert MarketNotFound();

        IVAMM vamm = IVAMM(m.vamm);

        // No funding accrues while the market is not active: its traders cannot trade or close (they can
        // still add margin).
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
        IClearingHouse.PositionView storage position = positions[account][marketId];
        if (down) {
            // A claim left from a closed position needs no price: it is paid from the pot at par to
            // the free balance (_payFromPot values nothing for a closed position), so an outage
            // does not hold it.
            if (position.size == 0) {
                uint256 claimLeft = fundingClaims[account][marketId];
                if (claimLeft != 0) _payFromPot(account, marketId, position, m.quoteToken, claimLeft, 0);
            }
            return;
        }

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
                // The surplus share the payment did not cover is set off against the position's own
                // claim, which the pot owes it gross of that share: the claim is lowered by it and
                // the share is carried (fundingDebtSurplus, with no funding debt), so the next
                // payment from the pot books it to fundingSurplus first and a liquidation that
                // forgives it leaves no gross claim behind. Only a share beyond the claim is
                // charged to the balance.
                if (surplusX18 != 0) {
                    uint256 claimLeft = fundingClaims[account][marketId];
                    uint256 off = surplusX18 < claimLeft ? surplusX18 : claimLeft;
                    if (off != 0) {
                        fundingClaims[account][marketId] = claimLeft - off;
                        position.fundingDebtSurplus = off;
                        surplusX18 -= off;
                    }
                    if (surplusX18 != 0) {
                        _chargeToPot(account, marketId, position, m.quoteToken, surplusX18, surplusX18);
                    }
                }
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
        uint256 paidX18 = Calculations.mulDiv(paid, 1e18, _baseUnitOf(quoteToken));
        fundingClaims[account][marketId] = dueX18 - paidX18;
        if (paid == 0) return surplusX18;
        fundingPot[marketId] = pot - paid;
        // The surplus share is booked in whole units, rounded down; the fraction of a unit left is
        // returned with the share not covered, which the caller charges as a debit (_chargeToPot),
        // so its round-up is credited to the position instead of taken at every settlement.
        uint256 toSurplus = _pnlToQuoteUnits(paidX18 < surplusX18 ? paidX18 : surplusX18, quoteToken, false);
        uint256 toSurplusX18 = Calculations.mulDiv(toSurplus, 1e18, _baseUnitOf(quoteToken));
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

    // =========================================================================
    // Admin setters (ClearingHouse checks onlyAdmin and forwards)
    // =========================================================================

    /// @notice Sets the risk parameters for a market. Delegatecall target of ClearingHouse.setRiskParams
    ///         (owner only). Requires mmrBps > 0, mmrBps < imrBps <= BPS_DENOMINATOR and
    ///         band + liquidationPenaltyBps <= mmrBps.
    function setRiskParams(
        bytes32 marketId,
        uint256 imrBps,
        uint256 mmrBps,
        uint256 liquidationPenaltyBps,
        uint256 penaltyCap,
        uint256 maxPositionSize,
        uint256 minPositionSize
    ) external {
        if (!(IMarketRegistry(marketRegistry).getMarket(marketId).vamm != address(0))) revert MarketNotFound();
        // The initial margin must exceed maintenance, so a fresh position is not liquidatable on the
        // next wei of price or funding, and is at most 100% (1x leverage). Then mmr < 100% and the
        // penalty (at most mmr - band, below) stays under 100% of notional, and the liquidation fill
        // bound index * (1 -/+ (mmr - penalty)) keeps a positive long-side floor price
        // (liquidationFill divides by it).
        if (!(imrBps > mmrBps)) revert IMRBelowMMR();
        if (!(mmrBps > 0)) revert MMRZero();
        if (!(imrBps <= BPS_DENOMINATOR)) revert RiskParamsOutOfRange();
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
    ///      liquidations are never capped. Above the gross cap, a trade is accepted only if it moves the
    ///      vAMM mark toward the index without crossing it, so a pushed premium can always be traded
    ///      back (see ClearingHouseViews.checkOpenInterestCaps).
    /// @param maxGrossOI Cap on long OI + short OI, in base units (1e18).
    /// @param maxNetOI Cap on |long OI - short OI|, in base units (1e18). Limits new one-sided exposure only;
    ///        closes can still leave net OI above it. Requires a non-zero maxGrossOI.
    ///      Delegatecall target of ClearingHouse.setOpenInterestCaps (owner only).
    function setOpenInterestCaps(bytes32 marketId, uint128 maxGrossOI, uint128 maxNetOI) external {
        if (!(IMarketRegistry(marketRegistry).getMarket(marketId).vamm != address(0))) revert MarketNotFound();
        // Net OI can be pushed past its cap by building both sides and then closing one, so the
        // gross cap is the hard bound and a net cap is only accepted alongside one.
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
        if (!(IMarketRegistry(marketRegistry).getMarket(marketId).vamm != address(0))) revert MarketNotFound();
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
        if (pendingTradeFees[fromRouter][token] + pendingLiqPenalties[fromRouter][token] == 0) revert AmountZero();
        (uint256 tradeFees, uint256 liqPenalties,) = _livePending(fromRouter, token, 0);
        delete pendingTradeFees[fromRouter][token];
        delete pendingLiqPenalties[fromRouter][token];
        // The new router's own ledgers take the cuts made to them so far before the moved amounts
        // join them.
        _syncPending(toRouter, token, 0);
        pendingTradeFees[toRouter][token] += tradeFees;
        pendingLiqPenalties[toRouter][token] += liqPenalties;
        if (tradeFees + liqPenalties != 0) ICollateralVault(vault).seize(fromRouter, toRouter, token, tradeFees + liqPenalties);
        emit IClearingHouse.PendingFeesRerouted(fromRouter, toRouter, token, tradeFees, liqPenalties);
    }

    // =========================================================================
    // Fee pushes (moved from ClearingHouseLiquidation for size)
    // =========================================================================

    /// @notice Pushes trade fees and liquidation penalty shares that stayed booked in the vault to
    ///         their fee router, which splits them.
    /// @dev Delegatecall target of ClearingHouse.sweepFees (which holds the reentrancy guard). Callable
    ///      by anyone: the amounts can only go to the router. A socialized cut of the router's vault
    ///      balance is shared pro rata by the ledgers it cut (_livePending, _bookPending). With a quote
    ///      token that takes a surcharge from the sender, the part of the booked amount the surcharge
    ///      did not leave room to send stays booked (_sendFee).
    ///      Each ledger is pushed in its own self-call (ClearingHouse.pushFee), so the failure of one
    ///      (e.g. a dust ledger whose fund share the router cannot prove too small to send) cannot
    ///      hold back the other. A ledger whose push fails stays booked in full and is reported with
    ///      FeeSweepFailed and the push's revert data. When no ledger moved anything and a push failed,
    ///      the sweep reverts with the first failure, keeping both booked: a pause, a deny list or a
    ///      refusing fund fails both pushes when both ledgers send the fund a share, so it still
    ///      reverts. When one ledger's fund share is 0 (too small for the split, or tradeToFundBps 0),
    ///      that push does not touch the fund and goes through, and the ledger the fund refused stays
    ///      booked and backed, reported by FeeSweepFailed: nothing is lost. The event carries what left
    ///      the vault balance for each ledger.
    ///      Anyone may sweep a ledger whose transfer to the router delivers all it costs the vault; one
    ///      that loses part of it to a token fee (sender surcharge or recipient fee) is pushed only in
    ///      the owner's sweep and otherwise stays booked (_sendFee), so no caller can burn booked fees
    ///      in many small transfers under a flat fee.
    function sweepFees(address feeRouter, address token) external {
        bytes32 slot = _SWEEPER_SLOT;
        address sweeper = msg.sender;
        assembly ("memory-safe") {
            tstore(slot, sweeper)
        }
        (uint256 tradeFees, uint256 liqPenalties,) = _livePending(feeRouter, token, 0);
        delete pendingTradeFees[feeRouter][token];
        delete pendingLiqPenalties[feeRouter][token];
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
        assembly ("memory-safe") {
            tstore(slot, 0)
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
        uint256 before = ICollateralVault(vault).balanceOf(feeRouter, token);
        bool ok;
        (ok, err) = address(this).call(
            abi.encodeWithSignature("pushFee(address,address,uint256,bool)", feeRouter, token, amount, isLiquidationPenalty)
        );
        if (ok) return (before - ICollateralVault(vault).balanceOf(feeRouter, token), false, err);
        _bookPending(feeRouter, token, amount, isLiquidationPenalty);
        emit FeeSweepFailed(feeRouter, token, isLiquidationPenalty, amount, err);
        return (0, true, err);
    }

    /// @notice Withdraws a fee booked on a fee router's vault balance to the router and runs its split.
    /// @dev Delegatecall target of ClearingHouse.pushFee (self-call only, checked there), so a failing
    ///      withdrawal or split reverts both and the fee stays booked.
    function pushFee(address feeRouter, address token, uint256 amount, bool isLiquidationPenalty) external {
        _sendFee(feeRouter, token, amount, isLiquidationPenalty);
    }

    /// @dev Withdraws `amount` booked on the router's vault balance within that amount: with a quote
    ///      token that takes a surcharge from the sender, less is sent so that the vault's whole debit
    ///      fits (CollateralVault.withdrawWithin). What was not debited stays on the router's vault
    ///      balance and is booked as pending, so pending fees always have their balance behind them.
    ///      The amount is first capped at the router's live vault balance: a socialized liquidation
    ///      shortfall cuts that balance pro rata like any other (CollateralVault.socializeLoss), and
    ///      the part of the booked fees it took is dropped instead of making the push revert.
    ///      A receipt of zero skips the router hook. Returns the amount debited.
    ///      A withdrawal that lost part of what it cost the vault to a token fee reverts unless it runs
    ///      in the owner's sweepFees (_requireLosslessOrOwner): the caller then keeps the whole fee
    ///      booked (a trade's or liquidation's push books it as pending, sweepFees books it again), so
    ///      fees under such a token leave the vault only in amounts the owner chooses.
    function _sendFee(address feeRouter, address token, uint256 amount, bool isLiquidationPenalty)
        internal
        returns (uint256 debited)
    {
        uint256 live = ICollateralVault(vault).balanceOf(feeRouter, token);
        if (amount > live) amount = live;
        if (amount == 0) return 0;
        uint256 received;
        (received, debited) = ICollateralVault(vault).withdrawWithin(feeRouter, token, amount, feeRouter);
        if (received != debited) {
            bytes32 slot = _SWEEPER_SLOT;
            address sweeper;
            assembly ("memory-safe") {
                sweeper := tload(slot)
            }
            _requireLosslessOrOwner(received, debited, sweeper);
        }
        // What was not debited stays booked, as far as the router's balance still holds it (the last
        // share's burn can take a sub-unit remainder with it), so no booking is left unbacked.
        if (debited < amount) {
            uint256 rest = ICollateralVault(vault).balanceOf(feeRouter, token);
            _bookPending(feeRouter, token, amount - debited < rest ? amount - debited : rest, isLiquidationPenalty);
        }
        // A ledger the token delivers to the router as nothing (dust under a fee taken from the
        // recipient) has nothing to split: the hook is skipped, so it cannot revert the push or the
        // sweep of the router's other ledger.
        if (received == 0) return debited;
        if (isLiquidationPenalty) IFeeRouter(feeRouter).onLiquidationPenalty(received);
        else IFeeRouter(feeRouter).onTradeFee(received);
    }

    /// @dev Reverts when a transfer out of the vault delivered less than it cost the vault (`received`
    ///      below `debited`: a sender surcharge or a fee taken from the recipient) and `caller` is not
    ///      the owner. Under a flat fee per transfer, sweeping whenever a booked amount reaches a few
    ///      units would burn most of it (a fee of `s` on a sweep of `s + 1` delivers one unit), so
    ///      amounts under such a token move only when the owner sweeps them.
    /// @dev The owner must be the active one: while an ownership handover is pending or in its
    ///      cancel cooldown the owner levers are frozen, and so are lossy sweeps (the amount stays
    ///      booked and backed in the vault until the handover settles).
    function _requireLosslessOrOwner(uint256 received, uint256 debited, address caller) internal view {
        if (received == debited) return;
        IClearingHouseSelfCalls ch = IClearingHouseSelfCalls(address(this));
        if (
            caller != ch.owner() || ch.pendingOwner() != address(0)
                || block.timestamp < ch.handoverCooldownUntil()
        ) revert LossySweepNotOwner();
    }
}
