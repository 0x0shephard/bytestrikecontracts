// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IClearingHouse} from "./Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "./Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "./Interfaces/IMarketRegistry.sol";
import {IVAMM} from "./Interfaces/IVAMM.sol";
import {IOracle} from "./Interfaces/IOracle.sol";
import {Calculations} from "./Libraries/Calculations.sol";
import {ClearingHouseLogicBase} from "./ClearingHouseLogicBase.sol";

/// @notice Liquidation of ClearingHouse positions (liquidate, the penalty episode end and the
///         deferred keeper shares), moved out of ClearingHouse, ClearingHouseLogic and
///         ClearingHouseViews for contract size.
/// @dev Deployed by ClearingHouse's constructor and reached only by delegatecall from ClearingHouse,
///      i.e. always in ClearingHouse's storage context; ClearingHouse checks the access modifiers and
///      holds the reentrancy guard. Storage layout comes from ClearingHouseLogicBase
///      (script/check-storage-layout.sh). Funding settlement is delegated to ClearingHouseFunding and
///      the trade to ClearingHouseLogic (whose fallback reaches ClearingHouseViews).
contract ClearingHouseLiquidation is ClearingHouseLogicBase {
    /// @dev Mirrors ClearingHouse.LIQUIDATION_REACTION_WINDOW.
    uint256 private constant LIQUIDATION_REACTION_WINDOW = 30 minutes;
    /// @dev Mirrors ClearingHouse.DEFERRED_KEEPER_SHARE_EXPIRY.
    uint256 private constant DEFERRED_KEEPER_SHARE_EXPIRY = 7 days;

    /// @dev ClearingHouseLogic (trade; its fallback reaches ClearingHouseViews).
    address private immutable _logic;
    /// @dev ClearingHouseFunding (funding settlement).
    address private immutable _funding;

    // Errors: same signatures as ClearingHouse's.
    error InvalidSize();
    error LossNotMeasurable();
    error LiquidationPriceOutOfBand(uint256 markPriceX18, uint256 indexPriceX18);
    error LiquidationReactionWindow();
    error MarketNotActive();
    error MustLiquidateMore();
    error NotLiquidatable();
    error RemainingBelowMinLiquidateFull();

    constructor(address logic, address funding) {
        _logic = logic;
        _funding = funding;
    }

    /// @dev What the account's open positions on a quote token need before a penalty share may be
    ///      paid from its balance (_lossRoom): `need` token units, or type(uint256).max while the
    ///      loss of a position cannot be measured. `floor` is what the positions whose loss can be
    ///      measured need (equal to `need` when every loss can be measured). `open` is true when the
    ///      account holds an open position on the token. `known` is false when not read yet.
    struct LossRoom {
        bool known;
        bool open;
        uint256 need;
        uint256 floor;
    }

    // =========================================================================
    // Liquidation
    // =========================================================================

    /// @notice Liquidates a position below its maintenance requirement (or carrying funding debt the
    ///         balance cannot pay). Delegatecall target of ClearingHouse.liquidate, which documents it
    ///         and checks the liquidator whitelist and the reentrancy guard.
    function liquidate(address account, bytes32 marketId, uint128 size, uint256 amountLimit) external {
        // The quote token's configuration and price, read many times below, are cached for this call.
        _cacheQuoteParams(_quoteOfCaching(marketId));
        // Mode 3: as closePosition's settlement (mode 1), without trying to end this position's own
        // episode, which a liquidation needs open (if it could end, the liquidation reverts anyway).
        _delegateTo(
            _funding, abi.encodeWithSignature("settleAccountFunding(address,bytes32,uint256)", account, marketId, 3)
        );
        IClearingHouse.PositionView storage position = positions[account][marketId];
        if (position.size == 0) revert NotLiquidatable();
        // Expired keeper shares go back to the account before anything counts them as owed, as at
        // every other settlement (_settleDeferredShares); this needs no price.
        _releaseExpiredShares(account, _quoteOf(marketId));
        // One settled-margin read gives both the liquidatable test (as ClearingHouse._isLiquidatable)
        // and the pre-trade effective margin; the market and its pre-trade risk price are read once
        // as well.
        IMarketRegistry.Market memory m;
        uint256 riskPrice;
        int256 effectiveMarginBefore;
        {
            (uint256 debtLeft, int256 margin) = _settledMargin(account, marketId);
            m = IMarketRegistry(marketRegistry).getMarket(marketId);
            if (!(m.vamm != address(0))) revert MarketNotFound();
            riskPrice = _getRiskPrice(m);
            uint256 maintenanceMargin;
            (effectiveMarginBefore, maintenanceMargin) = _marginAt(position, marketId, margin, riskPrice);
            if (!(effectiveMarginBefore < int256(maintenanceMargin) || debtLeft != 0)) revert NotLiquidatable();
        }
        if (!(IMarketRegistry(marketRegistry).isActive(marketId))) revert MarketNotActive();
        // Pre-trade size and effective margin, to compare the remainder of a partial liquidation with.
        uint256 absSizeBefore = uint256(position.size > 0 ? position.size : -position.size);
        {
            if (!(size > 0 && uint256(size) <= absSizeBefore)) revert InvalidSize();

            // Check remaining position meets min size (prevent dust after partial liquidation)
            uint256 remainingSize = absSizeBefore - uint256(size);
            uint256 minSize = marketRiskParams[marketId].minPositionSize;
            if (minSize > 0 && remainingSize > 0) {
                if (!(remainingSize >= minSize)) revert RemainingBelowMinLiquidateFull();
            }
        }

        // Closed for a reaction window after the quote price becomes readable again.
        _checkLiquidationWindow(m.quoteToken);

        // What the shortfall waterfall draws from the insurance fund in this call, for the event.
        uint256 insuranceBefore = shortfallStats[m.quoteToken].fromInsurance;

        // Close position via vAMM, ignoring its reserve floors. The fill is capped at the size whose
        // average price stays within the fill bound; the rest of `size` is then left for later calls
        // and the remainder check below does not apply.
        uint256 filled;
        bool capped;
        {
            bool closingLong = position.size > 0;
            uint128 tradeSize;
            (tradeSize, amountLimit, capped) =
                _liquidationFill(marketId, m.vamm, closingLong, size, amountLimit, riskPrice);
            (int256 baseDelta, int256 quoteDelta, ) =
                IVAMM(m.vamm).liquidationSwap(!closingLong, tradeSize, amountLimit);
            _delegateTo(
                _logic,
                abi.encodeWithSignature(
                    "applyTrade(address,bytes32,int256,int256,bool,uint256)",
                    account,
                    marketId,
                    baseDelta,
                    quoteDelta,
                    true,
                    uint256(0)
                )
            );
            filled = uint256(baseDelta >= 0 ? baseDelta : -baseDelta);
        }

        // Penalty on the filled size at the pre-trade risk price, capped at the filled share of
        // penaltyCap (PositionView.liquidationSizeRef). Free collateral pays first, then surplus margin on the account's other
        // positions; only the part neither covers is taken from the margin of the size that stays open.
        // Both shares come back in token units: the capped penalty is converted to units once and
        // then divided, and each share is paid at most its units, so the two never collect more.
        (uint256 notional, uint256 penalty, uint256 liqIncentiveInQuote, uint256 routeUnits) =
            _chargeLiquidationPenalty(account, marketId, m.quoteToken, m.feeRouter, filled, riskPrice, absSizeBefore);
        // The protocol's share in value, for the event only (_quoteValueX18 of its units).
        uint256 routeAmount = _quoteValueX18(m.quoteToken, routeUnits);
        // The keeper's share is paid only from what the account has left after the loss and the
        // funding; what it cannot pay is not owed and the insurance fund does not top it up.
        uint256 liqIncentive = penalty - routeAmount;
        // The keeper is paid only from the balance left above what the account's open positions on
        // the token would lose at their liquidation fill bound, plus their funding debt (in token
        // units at par, as a liquidation realizes them): a keeper splitting a bankrupt position into
        // capped parts, or liquidating one position of an account whose sibling is bankrupt, is
        // never paid out of collateral those losses need, which the waterfall would otherwise make
        // good. The protocol's share is capped the same way when the episode ends, from the same
        // reading (_lossRoom, read once per liquidation).
        // The penalty share units earlier calls of the account's episodes left owed stay in the
        // balance until paid: the keeper is paid only from free collateral above them. This call's
        // own protocol share is booked on the position only while size stays open.
        LossRoom memory room = _lossRoom(account, m.quoteToken);
        if (liqIncentiveInQuote != 0) {
            uint256 keep = _owedUnits(account, m.quoteToken, marketId) - (position.size != 0 ? routeUnits : 0);
            if (room.need == type(uint256).max) {
                // A sibling's loss cannot be measured (its index is down): the keeper's share is
                // deferred in token units instead of paid, and kept in the balance like an owed
                // protocol share until it is paid to the keeper once every loss on the token can be
                // measured (by the account's next settlement on the token or claimKeeperShare,
                // capped as above) or released at its expiry (_settleDeferredShares). Only what the
                // balance can pay now is deferred (_payableUnits: free collateral not owed
                // elsewhere, above the losses that can be measured; the same free units a payment
                // without the outage draws on), so a bankrupt account owes the keeper nothing and a
                // later deposit never pays a share its balance could not.
                uint256 payable_ = _payableUnits(account, m.quoteToken, room.floor, keep, 0);
                _deferKeeperShare(
                    account, m.quoteToken, liqIncentiveInQuote < payable_ ? liqIncentiveInQuote : payable_
                );
            } else {
                _collectQuote(account, msg.sender, m.quoteToken, liqIncentiveInQuote, keep, room.need);
            }
        }

        // A partial liquidation must not leave the remainder with a worse margin ratio than the
        // position had before (effective margin per unit of size; the index is unchanged), with
        // 1 wei of slack for the rounding of the released slice margin and of unrealized PnL. A fill
        // capped by the fill bound is exempt, so the rest can be liquidated once the mark allows.
        if (position.size != 0 && !capped) {
            uint256 absSizeAfter = uint256(position.size > 0 ? position.size : -position.size);
            (, int256 marginAfter) = _settledMargin(account, marketId);
            (int256 effectiveMarginAfter,) = _marginAt(position, marketId, marginAfter, _getRiskPrice(m));
            if ((effectiveMarginAfter + 1) * int256(absSizeBefore) < effectiveMarginBefore * int256(absSizeAfter)) {
                revert MustLiquidateMore();
            }
        }

        // The episode ends once the position is healthy again (or closed): the protocol's owed share is
        // collected and the next episode gets a full cap. A call that closes the position passes its
        // own share's units here instead of booking them (_chargeLiquidationPenalty); if they cannot
        // be collected now they stay owed to this market (_endPenaltyEpisode).
        _endPenaltyEpisode(account, marketId, 0, m, room, position.size != 0 ? 0 : routeUnits);
        // A liquidation that ends the account's last position on the token settles every share it
        // still owes on it at once: what the balance pays now is paid, the rest is dropped, so no
        // share ever waits for a later deposit.
        if (position.size == 0) _settleSharesIfFlat(account, m.quoteToken);

        emit IClearingHouse.LiquidationExecuted(
            marketId,
            msg.sender,
            account,
            size,
            notional,
            penalty,
            liqIncentive,
            routeAmount,
            shortfallStats[m.quoteToken].fromInsurance - insuranceBefore
        );
        _clearQuoteParams();
    }

    /// @notice Size and quote limit a liquidation trades: `size`, or the largest size whose average fill
    ///         stays inside the fill bound (_maxLiquidationBase) when `size` reaches it, with
    ///         `amountLimit` scaled to the capped size so it keeps the same average price.
    /// @dev Step of liquidate, before the trade. Reverts if the mark is
    ///      outside the market's band around the index (_checkLiquidationMark) or nothing can be filled.
    function _liquidationFill(
        bytes32 marketId,
        address vammAddr,
        bool closingLong,
        uint128 size,
        uint256 amountLimit,
        uint256 riskPrice
    )
        internal
        view
        returns (uint128 tradeSize, uint256 limit, bool capped)
    {
        IVAMM vamm = IVAMM(vammAddr);
        _checkLiquidationMark(marketId, closingLong, vamm.getMarkPrice(), riskPrice);
        uint256 maxBase = _maxLiquidationBase(vamm, marketRiskParams[marketId], closingLong, riskPrice);
        if (maxBase == 0) revert LiquidationPriceOutOfBand(vamm.getMarkPrice(), riskPrice);
        tradeSize = size;
        limit = amountLimit;
        if (uint256(size) >= maxBase) {
            capped = true;
            tradeSize = uint128(maxBase);
            // A long's limit is a minimum quote out and rounds up; a short's is a maximum in and rounds down.
            limit = closingLong
                ? Calculations.mulDivRoundingUp(amountLimit, maxBase, size)
                : Calculations.mulDiv(amountLimit, maxBase, size);
        }
    }

    /// @notice Reverts if the vAMM mark before a liquidation is worse than the index by more than the
    ///         market's band.
    /// @dev Stops an attacker from pushing the vAMM price just before a liquidation to turn the
    ///      victim's loss into bad debt. Only the side that hurts the protocol is checked: a mark below
    ///      the index when closing a long, or above it when closing a short. The close's own price
    ///      impact is bounded separately by capping the filled size (_maxLiquidationBase).
    function _checkLiquidationMark(
        bytes32 marketId,
        bool closingLong,
        uint256 markPriceX18,
        uint256 indexPriceX18
    ) internal view {
        uint256 band = _bandBps(marketId);

        if (closingLong) {
            uint256 floorPx = Calculations.mulDiv(indexPriceX18, BPS_DENOMINATOR - band, BPS_DENOMINATOR);
            if (markPriceX18 < floorPx) revert LiquidationPriceOutOfBand(markPriceX18, indexPriceX18);
        } else {
            uint256 ceilPx = Calculations.mulDiv(indexPriceX18, BPS_DENOMINATOR + band, BPS_DENOMINATOR);
            if (markPriceX18 > ceilPx) revert LiquidationPriceOutOfBand(markPriceX18, indexPriceX18);
        }
    }

    /// @notice Largest base size a liquidation can close from the current vAMM reserves with its
    ///         average fill no worse than index * (1 - d) closing a long, or index * (1 + d) closing
    ///         a short, where d = mmrBps - liquidationPenaltyBps.
    /// @dev Bounds the close's own price impact, so a position at the maintenance edge always keeps
    ///      enough margin for its loss and the penalty. Constant product with no swap fee (the vAMM
    ///      fee is fixed at 0): selling dx fills at y / (x + dx), buying dx at y / (x - dx). The size
    ///      allows for the vAMM's rounding of the quote, so the executed quote itself meets the bound.
    function _maxLiquidationBase(IVAMM vamm, IClearingHouse.MarketRiskParams memory rp, bool closingLong, uint256 indexPriceX18)
        internal
        view
        returns (uint256)
    {
        uint256 d = rp.mmrBps > rp.liquidationPenaltyBps ? rp.mmrBps - rp.liquidationPenaltyBps : 0;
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

    /// @notice Reverts while liquidations of positions on `quoteToken` wait for traders to top up:
    ///         until LIQUIDATION_REACTION_WINDOW after the vault oracle's post-restart sequencer grace
    ///         period ends (sequencerGraceEndsAt), and after the round that made the token's price
    ///         readable again after it was stale (priceResumedAt). addMargin and depositMargin cannot
    ///         value collateral while the quote price is unreadable, so they need that time first.
    /// @dev Step of liquidate. Each time is probed with a low-level
    ///      staticcall: a failed call or short return data (an oracle without the function) reads as
    ///      0, which leaves liquidation open. A call that fails for lack of gas reverts instead.
    function _checkLiquidationWindow(address quoteToken) internal view {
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

    /// @notice Makes a liquidation penalty of `penalty` (1e18 quote value) collectable from the account.
    /// @dev Step of liquidate, after the trade. The penalty is charged on
    ///      the filled size at the pre-trade risk price, and capped at penaltyCap times the filled
    ///      share of the size the position had at its first liquidation since its owner last traded
    ///      it (PositionView.liquidationSizeRef), so liquidations split over several calls, or
    ///      repeated after an unobserved recovery, pay no more than one done at once. Returns the
    ///      keeper's and the protocol's shares in token units, adding the protocol's to the position's
    ///      owed units while size stays open. Free collateral (which holds the closed slice's released
    ///      margin) pays first, except the penalty share units the account already owes, which stay
    ///      in the balance until paid. What it cannot cover is drawn from surplus
    ///      margin on the account's other positions, and only the rest is cut from the margin of the
    ///      liquidated position's remaining size, so a partial liquidation's remainder keeps its margin
    ///      whenever the account holds surplus elsewhere.
    function _chargeLiquidationPenalty(
        address account,
        bytes32 marketId,
        address quoteToken,
        address feeRouter,
        uint256 filled,
        uint256 riskPrice,
        uint256 absSizeBefore
    ) internal returns (uint256 notional, uint256 penalty, uint256 keeperUnits, uint256 routeUnits) {
        notional = Calculations.mulDivRoundingUp(filled, riskPrice, 1e18);
        IClearingHouse.MarketRiskParams storage rp = marketRiskParams[marketId];
        penalty = Calculations.mulDivRoundingUp(notional, rp.liquidationPenaltyBps, BPS_DENOMINATOR);
        IClearingHouse.PositionView storage position = positions[account][marketId];
        uint256 charged = position.liquidationPenaltyCharged;
        if (rp.penaltyCap > 0) {
            // penaltyCap is shared out over the size the position had at its first liquidation since
            // its owner last traded it, in proportion to the size each call fills: the liquidations
            // between two trades of the owner pay at most penaltyCap together, however a keeper
            // splits them and whether or not the position became healthy in between unobserved.
            uint256 ref = position.liquidationSizeRef;
            if (ref == 0) {
                ref = absSizeBefore;
                // A call that closes the position leaves no later call to share the cap with.
                if (position.size != 0) position.liquidationSizeRef = ref;
            }
            // The cap's share of the size closed since the reference, before and after this call, so
            // the shares of all the calls sum to exactly penaltyCap once the whole size is closed.
            uint256 absSizeAfter = absSizeBefore - filled;
            uint256 left = Calculations.mulDiv(rp.penaltyCap, ref - absSizeAfter, ref)
                - Calculations.mulDiv(rp.penaltyCap, ref - absSizeBefore, ref);
            if (penalty > left) penalty = left;
        }
        // A call that closes the position ends its episode in the same call, which resets the total.
        if (position.size != 0) position.liquidationPenaltyCharged = charged + penalty;
        // The capped penalty is converted to token units once, as the growth of the episode's running
        // total in units, so the calls of an episode sum to the units of its total. Those units are
        // then divided between the keeper and the protocol.
        uint256 units =
            _notionalToQuoteUnits(charged + penalty, quoteToken) - _notionalToQuoteUnits(charged, quoteToken);
        keeperUnits = units;
        if (feeRouter != address(0)) {
            keeperUnits = units - units / 2;
            // Owed in token units only: every check that keeps it out of free collateral values the
            // balance without them (_netOfOwed), and the episode end collects exactly these units.
            routeUnits = units / 2;
        }
        // The penalty share units the account already owes stay in the balance until paid, so the
        // penalty is covered when the balance without them is worth the reserved margin and the
        // penalty. What it is short of that is released from the siblings' surplus margin.
        if (penalty != 0) {
            uint256 balance = ICollateralVault(vault).balanceOf(account, quoteToken);
            uint256 value = balance == 0 ? 0 : _quoteValueX18(quoteToken, balance);
            uint256 reserved = _reservedMarginForToken(account, quoteToken);
            uint256 shortX18 = penalty + reserved;
            uint256 net = _netOfOwed(quoteToken, balance, value, 0, _owedUnits(account, quoteToken, marketId));
            if (shortX18 > net) {
                shortX18 -= net;
                // _drawSurplusMargin takes token units of the live balance and releases margin for
                // them: their haircut, par-capped value (value / balance per unit) while the balance
                // covers the reserved margin, and reserved / balance of nominal margin per unit while
                // it does not. The units are sized at that rate, not at the quote price, so the draw
                // is not short under a haircut or with the quote token above par.
                // While size stays open the whole shortfall is released, which includes what the
                // balance is worth less than the reserved margin: only then does the free value reach
                // the penalty and the remainder keep its margin. A full close has no remainder to
                // protect and draws the penalty's value, as before.
                bool open = position.size != 0;
                if (!open && shortX18 > penalty) shortX18 = penalty;
                uint256 perBalance = open && reserved > value ? reserved : value;
                if (perBalance != 0) {
                    _drawSurplusMargin(
                        account, quoteToken, Calculations.mulDivRoundingUp(shortX18, balance, perBalance), balance, marketId
                    );
                }
                uint256 freeValue = _unowedFreeValue(account, quoteToken, marketId);
                if (penalty > freeValue) _reduceMargin(account, marketId, position, penalty - freeValue);
            }
        }
        // The protocol's share stays owed until the episode ends (_endPenaltyEpisode), so
        // while size stays open the account's collateral first covers the loss of the later calls. A
        // call that closes the position ends the episode itself and passes the share there.
        if (position.size != 0 && routeUnits != 0) liquidationPenaltyOwedUnits[account][marketId] += routeUnits;
    }

    /// @dev The position's backed margin as settling the account's funding now would leave it, net of
    ///      the funding debt left, and that debt (ClearingHouseViews.settledMargin, a view reached
    ///      through ClearingHouseLogic's fallback).
    function _settledMargin(address account, bytes32 marketId) internal returns (uint256, int256) {
        return abi.decode(
            _delegateTo(_logic, abi.encodeWithSignature("settledMargin(address,bytes32)", account, marketId)),
            (uint256, int256)
        );
    }

    /// @dev Effective margin (`margin` plus unrealized PnL at `riskPrice`) and maintenance margin
    ///      (notional at `riskPrice` times mmrBps, rounded up) of an open position.
    function _marginAt(IClearingHouse.PositionView storage position, bytes32 marketId, int256 margin, uint256 riskPrice)
        internal
        view
        returns (int256 effectiveMargin, uint256 maintenanceMargin)
    {
        effectiveMargin = margin + _computeUnrealizedPnL(position, riskPrice);
        uint256 positionSize = uint256(position.size > 0 ? position.size : -position.size);
        uint256 notionalValue = Calculations.mulDivRoundingUp(positionSize, riskPrice, 1e18);
        maintenanceMargin =
            Calculations.mulDivRoundingUp(notionalValue, marketRiskParams[marketId].mmrBps, BPS_DENOMINATOR);
    }

    /// @dev Delegatecalls `target` with `data`, bubbling up any revert; returns its return data.
    function _delegateTo(address target, bytes memory data) internal returns (bytes memory ret) {
        bool ok;
        (ok, ret) = target.delegatecall(data);
        if (!ok) assembly ("memory-safe") { revert(add(ret, 32), mload(ret)) }
    }

    // =========================================================================
    // Penalty episode end and fee pushes
    // =========================================================================

    /// @notice Ends a position's liquidation penalty episode if it is no longer liquidatable.
    /// @dev Delegatecall target of ClearingHouse.endPenaltyEpisode (self-call only, checked there) and
    ///      of ClearingHouse's own episode ends (addMargin, depositMargin); see _endPenaltyEpisode.
    function endPenaltyEpisode(address account, bytes32 marketId, uint256 kind) external {
        IMarketRegistry.Market memory m;
        LossRoom memory room;
        _endPenaltyEpisode(account, marketId, kind, m, room, 0);
    }

    /// @dev While the position is liquidatable, or its state cannot be read (e.g. its index is down),
    ///      nothing changes. Otherwise the running penalty total is reset and the protocol's owed share
    ///      (liquidationPenaltyOwedUnits, token units) is collected (_routeLiqPenalty) to the market's
    ///      fee router. A public settlement (`kind` 1 or 2) always resets the running total, so the
    ///      next liquidation pays a full penalty, but leaves the owed share for the account's next
    ///      action when the account still has funding debt (`kind` 2) or the share would draw surplus
    ///      margin (more units than the free collateral). `kind` 3 is a voluntary close of the whole
    ///      position (ClearingHouseLogic._applyTrade), run just before the position leaves the active
    ///      markets. `extraUnits` are the units of a share the caller's liquidation has charged but not
    ///      booked on the position, because the call closed it; they join the owed units first.
    ///      The units collected are capped, as the keeper's share, at the balance above what the
    ///      account's open positions on the quote token would lose at their liquidation fill bound
    ///      plus their funding debt (_lossRoom), so a bankrupt sibling's losses never pay it; what the
    ///      cap or the collection leaves is forgiven with the episode. Without a fee router the share
    ///      is forgiven.
    ///      The share is collected only while every loss on the quote token can be measured and the
    ///      quote price can be read. Otherwise an open position keeps it for a later episode end, and
    ///      a position that closes (voluntarily or by liquidation) keeps it owed to its own market,
    ///      up to what the balance can pay now (_payableUnits; the rest is dropped):
    ///      the units stay in liquidationPenaltyOwedUnits and the market is listed in
    ///      _closedShareMarkets (PenaltyShareKept), so the account's later settlements on the token
    ///      pay it to this market's fee router (_payClosedShare), or settle it at once when the
    ///      account's last position on the token ends (_settleSharesIfFlat). The share neither blocks
    ///      the close nor is forgiven by closing during an outage beyond what the balance could not
    ///      pay anyway, and it never moves to another market.
    ///      `m` is the market when the caller has read it already, else empty (read here when needed);
    ///      `room` likewise (`known`).
    function _endPenaltyEpisode(
        address account,
        bytes32 marketId,
        uint256 kind,
        IMarketRegistry.Market memory m,
        LossRoom memory room,
        uint256 extraUnits
    ) internal {
        uint256 booked = liquidationPenaltyOwedUnits[account][marketId];
        uint256 left = _collectOwedShare(account, marketId, kind, m, room, booked, extraUnits);
        if (left != 0 && (kind == 3 || positions[account][marketId].size == 0)) {
            address quoteToken = _quoteOf(marketId);
            // Kept only up to what the balance can pay now (_payableUnits), as the keeper's deferred
            // share: what it cannot pay is dropped with the episode, as a collection now would
            // leave it, and never waits for a later deposit. A voluntary close (`kind` 3)
            // runs before its trade, so this position's margin, which the close releases, counts as
            // free.
            if (!room.known) room = _lossRoom(account, quoteToken);
            uint256 payable_ = _payableUnits(
                account,
                quoteToken,
                room.floor,
                _owedUnits(account, quoteToken, marketId) - booked,
                kind == 3 ? positions[account][marketId].margin : 0
            );
            if (left > payable_) left = payable_;
            if (left != booked) liquidationPenaltyOwedUnits[account][marketId] = left;
            if (left == 0) return;
            emit IClearingHouse.PenaltyShareKept(account, marketId, left);
            bytes32[] storage closed = _closedShareMarkets[account][quoteToken];
            for (uint256 i = 0; i < closed.length; i++) {
                if (closed[i] == marketId) return;
            }
            closed.push(marketId);
        }
    }

    /// @dev The collection step of _endPenaltyEpisode, for the `booked` owed units plus the
    ///      `extraUnits` not booked. Returns the units still owed: all of them while the share cannot
    ///      be collected, else 0 (collected, and the rest forgiven with the episode).
    function _collectOwedShare(
        address account,
        bytes32 marketId,
        uint256 kind,
        IMarketRegistry.Market memory m,
        LossRoom memory room,
        uint256 booked,
        uint256 extraUnits
    ) private returns (uint256 owed) {
        owed = booked + extraUnits;
        uint256 g = gasleft();
        try IClearingHouse(address(this)).isLiquidatable(account, marketId) returns (bool liquidatable) {
            if (liquidatable) return owed;
        } catch {
            // A check the caller starved of gas is not an unreadable state.
            if (gasleft() < g / 2) revert OracleProbeOutOfGas();
            return owed;
        }
        IClearingHouse.PositionView storage position = positions[account][marketId];
        if (position.liquidationPenaltyCharged != 0) position.liquidationPenaltyCharged = 0;
        if (kind == 2 || owed == 0) return owed;
        if (m.quoteToken == address(0)) m = IMarketRegistry(marketRegistry).getMarket(marketId);
        uint256 units;
        if (m.feeRouter != address(0)) {
            if (!room.known) room = _lossRoom(account, m.quoteToken);
            if (room.need == type(uint256).max || !_quoteOracleLive(m.quoteToken)) return owed;
            units = owed;
            if (
                kind == 1
                    && _capToRoom(account, m.quoteToken, room.need, owed)
                        > _unowedFreeUnits(account, m.quoteToken, _owedUnits(account, m.quoteToken, marketId) - booked)
            ) return owed;
        }
        // Cleared before the collection, which keeps every other owed unit in the balance.
        if (booked != 0) liquidationPenaltyOwedUnits[account][marketId] = 0;
        _routeLiqPenalty(account, marketId, units, room.need, m);
        return 0;
    }

    /// @notice Pays `keeper` its share of `account`'s liquidations on `quoteToken` that was deferred
    ///         because a sibling's loss could not be measured (_deferKeeperShare), or releases it once
    ///         expired. With `keeper` 0, settles every deferred share of the account on the token
    ///         (_settleDeferredShares): the keepers' and the protocol shares of its closed positions.
    /// @dev Delegatecall target of ClearingHouse.claimKeeperShare (which holds the reentrancy guard).
    ///      Callable by anyone, the payout always goes to the keeper, or to the market's fee router.
    ///      For one keeper it reverts (LossNotMeasurable) while a position's loss on the token still
    ///      cannot be measured and the share has not expired.
    function claimKeeperShare(address account, address quoteToken, address keeper) external {
        if (keeper == address(0)) return _settleDeferredShares(account, quoteToken);
        IClearingHouse.KeeperShare storage share = deferredKeeperShares[account][quoteToken][keeper];
        if (share.units == 0) revert AmountZero();
        // Expiry is checked before anything reads a price.
        if (_expired(share)) return _releaseKeeperShare(account, quoteToken, keeper);
        LossRoom memory room = _lossRoom(account, quoteToken);
        if (room.need == type(uint256).max) revert LossNotMeasurable();
        _payKeeperShare(account, quoteToken, keeper, room);
    }

    /// @notice Settles every share of `account` deferred on `quoteToken` (_settleDeferredShares).
    /// @dev Delegatecall target of ClearingHouse.settleKeeperShares (self-call only, checked there), run
    ///      by the account's settlements (ClearingHouseFunding.settleAccountFunding).
    function settleKeeperShares(address account, address quoteToken) external {
        _settleDeferredShares(account, quoteToken);
    }

    /// @dev Releases every expired keeper share of `account` on `quoteToken` to the account first,
    ///      before anything reads a price, so expiry never depends on an oracle. Then, once every loss
    ///      on the token can be measured (_lossRoom, read once: a payment lowers the balance, not what
    ///      the losses need), pays the keeper shares left and the protocol shares of closed positions.
    function _settleDeferredShares(address account, address quoteToken) internal {
        address[] storage keepers = _releaseExpiredShares(account, quoteToken);
        bytes32[] storage closed = _closedShareMarkets[account][quoteToken];
        if (keepers.length == 0 && closed.length == 0) return;
        LossRoom memory room = _lossRoom(account, quoteToken);
        if (room.need == type(uint256).max) return;
        for (uint256 i = keepers.length; i > 0; i--) {
            _payKeeperShare(account, quoteToken, keepers[i - 1], room);
        }
        for (uint256 i = closed.length; i > 0; i--) {
            _payClosedShare(account, quoteToken, i - 1, room);
        }
    }

    /// @dev Releases every expired keeper share of `account` on `quoteToken` (no price is read) and
    ///      returns the account's list of keepers on the token.
    function _releaseExpiredShares(address account, address quoteToken)
        internal
        returns (address[] storage keepers)
    {
        keepers = _deferredKeepers[account][quoteToken];
        // From the end, as a settled entry is removed by moving the last one into its place.
        for (uint256 i = keepers.length; i > 0; i--) {
            address k = keepers[i - 1];
            if (_expired(deferredKeeperShares[account][quoteToken][k])) _releaseKeeperShare(account, quoteToken, k);
        }
    }

    /// @dev Once the account holds no open position on `quoteToken`, settles every share it still
    ///      owes on the token (_settleDeferredShares): with no open position the losses need nothing
    ///      and no price is read, the balance pays what it can and the rest is dropped. Run whenever
    ///      a trade or a liquidation ends a position, so a position-free account never owes a share
    ///      and a later deposit can never pay one.
    function _settleSharesIfFlat(address account, address quoteToken) internal {
        if (_flatWithShares(account, quoteToken)) _settleDeferredShares(account, quoteToken);
    }

    /// @dev Units of the account's balance in `quoteToken` a penalty share booked now could be paid
    ///      from, as a payment now would be capped (_capToRoom and _collectQuote) without drawing on
    ///      a sibling whose loss cannot be measured: the free units (_freeUnits, with `released`
    ///      margin counted as free) not owed as other shares (`keep`), and no more than the balance
    ///      above the measurable open losses (`floor`). An empty balance gives 0 without a price.
    function _payableUnits(address account, address quoteToken, uint256 floor, uint256 keep, uint256 released)
        internal
        view
        returns (uint256)
    {
        uint256 bal = ICollateralVault(vault).balanceOf(account, quoteToken);
        if (bal <= floor) return 0;
        uint256 free = _freeUnitsAbove(bal, quoteToken, _reservedMarginForToken(account, quoteToken) - released);
        free = free > keep ? free - keep : 0;
        return free < bal - floor ? free : bal - floor;
    }

    /// @dev Pays `keeper`'s deferred share as many of its units as the balance above the open losses
    ///      (`room`, _capToRoom) and the collection allow, from free collateral first (keeping every
    ///      other owed unit), then surplus margin. Only the units paid leave the share: the rest stays
    ///      deferred, whatever the quote price, so whoever triggers the payment (anyone may) cannot
    ///      make the keeper lose units by picking its moment. Paid in full, the share is removed.
    ///      With no open position on the token (`room.open` false) nothing can free more room later
    ///      but a deposit, so the unpaid rest is released to the account (KeeperShareReleased).
    function _payKeeperShare(address account, address quoteToken, address keeper, LossRoom memory room) internal {
        IClearingHouse.KeeperShare storage share = deferredKeeperShares[account][quoteToken][keeper];
        uint256 units = share.units;
        (uint256 paid,) = _collectQuote(
            account, keeper, quoteToken, units, _owedUnits(account, quoteToken, bytes32(0)) - units, room.need
        );
        if (paid != 0) emit IClearingHouse.KeeperShareClaimed(account, quoteToken, keeper, paid);
        if (paid >= units) return _removeKeeper(account, quoteToken, keeper);
        share.units = uint128(units - paid);
        if (!room.open) _releaseKeeperShare(account, quoteToken, keeper);
    }

    /// @dev Pays the protocol share a closed position of `account` still owes (the market at `index` of
    ///      _closedShareMarkets) to that market's fee router (_routeLiqPenalty), capped as at an
    ///      episode end. What is left stays owed while the account holds an open position on the
    ///      token, whose losses may later leave room for it; with none, the balance has paid what it
    ///      can and the rest is forgiven, as protocol income is never a debt. A market whose position
    ///      was opened again is delisted: that position's episode holds the units now.
    function _payClosedShare(address account, address quoteToken, uint256 index, LossRoom memory room) internal {
        bytes32[] storage closed = _closedShareMarkets[account][quoteToken];
        bytes32 id = closed[index];
        uint256 owed = liquidationPenaltyOwedUnits[account][id];
        if (!_isMarketActive[account][id] && owed != 0) {
            IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(id);
            liquidationPenaltyOwedUnits[account][id] = 0;
            if (m.feeRouter != address(0)) {
                uint256 paid = _routeLiqPenalty(account, id, owed, room.need, m);
                if (paid < owed && room.open) {
                    liquidationPenaltyOwedUnits[account][id] = owed - paid;
                    return;
                }
            }
        }
        closed[index] = closed[closed.length - 1];
        closed.pop();
    }

    /// @dev True once DEFERRED_KEEPER_SHARE_EXPIRY has passed since the share was last added to.
    function _expired(IClearingHouse.KeeperShare storage share) internal view returns (bool) {
        return block.timestamp >= uint256(share.deferredAt) + DEFERRED_KEEPER_SHARE_EXPIRY;
    }

    /// @dev Releases what is left of `keeper`'s deferred share to the account (KeeperShareReleased).
    function _releaseKeeperShare(address account, address quoteToken, address keeper) internal {
        emit IClearingHouse.KeeperShareReleased(
            account, quoteToken, keeper, deferredKeeperShares[account][quoteToken][keeper].units
        );
        _removeKeeper(account, quoteToken, keeper);
    }

    /// @dev Deletes `keeper`'s deferred share and drops it from the account's list of keepers.
    function _removeKeeper(address account, address quoteToken, address keeper) internal {
        delete deferredKeeperShares[account][quoteToken][keeper];
        address[] storage keepers = _deferredKeepers[account][quoteToken];
        uint256 last = keepers.length - 1;
        for (uint256 i = 0; i < last; i++) {
            if (keepers[i] == keeper) {
                keepers[i] = keepers[last];
                break;
            }
        }
        keepers.pop();
    }

    /// @dev Books `units` of a keeper's share for the liquidating keeper (msg.sender) instead of paying
    ///      it. The units stay in the balance, kept out of free collateral by every check that values
    ///      the balance without the owed units (_owedUnits), until they are paid or the share is
    ///      released (_settleDeferredShares). Adding to a share restarts its expiry.
    function _deferKeeperShare(address account, address quoteToken, uint256 units) internal {
        if (units == 0) return;
        IClearingHouse.KeeperShare storage share = deferredKeeperShares[account][quoteToken][msg.sender];
        if (share.units == 0) _deferredKeepers[account][quoteToken].push(msg.sender);
        share.units += uint128(units);
        share.deferredAt = uint64(block.timestamp);
        emit IClearingHouse.KeeperShareDeferred(account, quoteToken, msg.sender, units);
    }

    /// @dev `amount` capped at the account's balance in `quoteToken` above `need` token units.
    function _capToRoom(address account, address quoteToken, uint256 need, uint256 amount)
        internal
        view
        returns (uint256)
    {
        if (amount == 0) return 0;
        uint256 bal = ICollateralVault(vault).balanceOf(account, quoteToken);
        uint256 room = bal > need ? bal - need : 0;
        return amount < room ? amount : room;
    }

    /// @dev Token units (at par, rounded up) the account's open positions on `quoteToken` would lose
    ///      if liquidated now, plus their funding debt and their pending (unsettled) funding debits;
    ///      unrealized profits are not counted against the losses. Each position's loss is taken at
    ///      its liquidation fill bound, the index moved against it by mmrBps - liquidationPenaltyBps
    ///      (_maxLiquidationBase): a fill capped by that bound leaves its remainder to later calls
    ///      that may fill as far from the index, so a share paid now must leave room for that loss,
    ///      not only the loss at the index. A penalty share (keeper's or protocol's) is paid only
    ///      from the balance above this, so it never comes out of collateral those losses need, which
    ///      the shortfall waterfall would otherwise make good.
    ///      A position whose index cannot be read (no oracle, a revert or a zero price) has a loss
    ///      that cannot be measured: `need` is type(uint256).max, and `floor` sums the others.
    ///      Each position's market and index are read once here (its pending funding and holding fee
    ///      reuse them); a liquidation reads this once and uses it for both the keeper's and the
    ///      protocol's share.
    function _lossRoom(address account, address quoteToken) internal view returns (LossRoom memory r) {
        r.known = true;
        bytes32[] memory markets = _userActiveMarkets[account];
        uint256 lossX18;
        for (uint256 i = 0; i < markets.length; i++) {
            bytes32 id = markets[i];
            if (_quoteOf(id) != quoteToken) continue;
            IClearingHouse.PositionView storage p = positions[account][id];
            lossX18 += p.fundingDebt;
            if (p.size == 0) continue;
            r.open = true;
            IMarketRegistry.Market memory mk = IMarketRegistry(marketRegistry).getMarket(id);
            uint256 px;
            if (mk.oracle != address(0)) {
                uint256 g = gasleft();
                try IOracle(mk.oracle).getPrice() returns (uint256 price) {
                    px = price;
                } catch {
                    _probeGas(g);
                }
            }
            if (px == 0) {
                r.need = type(uint256).max;
                continue;
            }
            // A position settled at this timestamp in this transaction (as every sibling is by a
            // liquidation's own settlement) has nothing pending.
            if (!_settledNow(account, id)) {
                int256 pending = _pendingFundingOf(p, id, mk, true);
                if (pending < 0) lossX18 += uint256(-pending);
            }
            IClearingHouse.MarketRiskParams storage rp = marketRiskParams[id];
            uint256 d = rp.mmrBps > rp.liquidationPenaltyBps ? rp.mmrBps - rp.liquidationPenaltyBps : 0;
            px = p.size > 0
                ? Calculations.mulDiv(px, BPS_DENOMINATOR - d, BPS_DENOMINATOR)
                : Calculations.mulDivRoundingUp(px, BPS_DENOMINATOR + d, BPS_DENOMINATOR);
            int256 u = _computeUnrealizedPnL(p, px);
            if (u < 0) lossX18 += uint256(-u);
        }
        r.floor = _pnlToQuoteUnits(lossX18, quoteToken, true);
        if (r.need == 0) r.need = r.floor;
    }

    /// @dev Attempt to seize quote collateral up to `amount` for a recipient, capped at the balance
    ///      above `need` token units (as _capToRoom, from the same balance read). Returns what was
    ///      received and what is left of `amount`. Free collateral pays first, except `keepUnits`
    ///      (penalty share units the account still owes elsewhere, which stay in the balance until
    ///      paid); then surplus margin.
    function _collectQuote(
        address account,
        address recipient,
        address quoteToken,
        uint256 amount,
        uint256 keepUnits,
        uint256 need
    ) internal returns (uint256 actualReceived, uint256 shortfall) {
        uint256 balance = ICollateralVault(vault).balanceOf(account, quoteToken);
        uint256 cap = balance > need ? balance - need : 0;
        uint256 want = amount < cap ? amount : cap;
        if (want == 0) return (0, amount);
        uint256 available = _freeUnitsAbove(balance, quoteToken, _reservedMarginForToken(account, quoteToken));
        available = available > keepUnits ? available - keepUnits : 0;
        uint256 seized = want <= available ? want : available;
        if (seized < want) {
            seized += _drawSurplusMargin(account, quoteToken, want - seized, balance - seized, bytes32(0));
        }
        // After a socialization the vault burns shares rounded up, so a seize can lower the balance by
        // one unit more than it moves; it is cut by that unit, so the account never loses more than
        // the recipient receives and the reserved margin and open losses keep their backing.
        if (seized > 0) {
            uint256 idx = ICollateralVault(vault).lossIndex(quoteToken);
            if (idx < 1e27) {
                (seized,) =
                    Calculations.fitDebit(ICollateralVault(vault).sharesOf(account, quoteToken), idx, seized, seized);
            }
            if (seized > 0) ICollateralVault(vault).seize(account, recipient, quoteToken, seized);
        }
        actualReceived = seized;
        shortfall = amount - seized;
    }

    /// @dev Token units of the account's balance in `quoteToken` above the fewest units still worth
    ///      the margin reserved on it (_unitsWorth): what can leave while the
    ///      balance, as the margin, withdrawal and health checks value it, keeps backing every margin.
    ///      An empty balance has none, without reading the quote price.
    function _freeUnits(address account, address quoteToken) internal view returns (uint256) {
        return _freeUnitsAbove(
            ICollateralVault(vault).balanceOf(account, quoteToken),
            quoteToken,
            _reservedMarginForToken(account, quoteToken)
        );
    }

    /// @dev _freeUnits of a balance of `balance` units with `reserved` margin on it.
    function _freeUnitsAbove(uint256 balance, address quoteToken, uint256 reserved) internal view returns (uint256) {
        if (balance == 0) return 0;
        if (reserved == 0) return balance;
        (uint256 bu, uint256 h, uint256 px) = _quoteParams(quoteToken);
        uint256 keep = Calculations.mulDivRoundingUp(
            Calculations.mulDivRoundingUp(reserved, BPS_DENOMINATOR, BPS_DENOMINATOR - h), bu, px < 1e18 ? px : 1e18
        );
        return balance > keep ? balance - keep : 0;
    }

    /// @dev _freeUnits less `keepUnits` (owed penalty share units), floored at zero.
    function _unowedFreeUnits(address account, address quoteToken, uint256 keepUnits) internal view returns (uint256) {
        uint256 free = _freeUnits(account, quoteToken);
        return free > keepUnits ? free - keepUnits : 0;
    }

    /// @notice Collects up to `penaltyInQuoteDecimals` units of a liquidation penalty's protocol
    ///         share (owed per _endPenaltyEpisode or _payClosedShare) for market `m`'s fee router, and
    ///         returns the units collected.
    /// @dev Free collateral first, then surplus margin on the account's positions (_collectQuote).
    ///      The caller has already cleared the share's owed units, and decides what becomes of the
    ///      part not collected: it is protocol income, never insured, socialized or owed by anyone
    ///      else.
    function _routeLiqPenalty(
        address account,
        bytes32 marketId,
        uint256 penaltyInQuoteDecimals,
        uint256 need,
        IMarketRegistry.Market memory m
    ) internal returns (uint256 seized) {
        if (penaltyInQuoteDecimals == 0) return 0;

        // The units the account still owes as other shares stay in the balance for their own payment;
        // capped at the balance above `need` (the open losses, _lossRoom).
        (seized,) = _collectQuote(
            account, m.feeRouter, m.quoteToken, penaltyInQuoteDecimals, _owedUnits(account, m.quoteToken, marketId), need
        );

        // Booked to the router's vault balance; pushed and split in one self-call, or left booked
        // for sweepFees if that fails, so the caller never reverts on the push.
        if (seized > 0) {
            (bool ok,) = address(this).call(
                abi.encodeWithSignature("pushFee(address,address,uint256,bool)", m.feeRouter, m.quoteToken, seized, true)
            );
            if (!ok) _bookPending(m.feeRouter, m.quoteToken, seized, true);
        }
    }
}
