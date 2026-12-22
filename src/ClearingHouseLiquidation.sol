// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IClearingHouse} from "./Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "./Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "./Interfaces/IMarketRegistry.sol";
import {IVAMM} from "./Interfaces/IVAMM.sol";
import {IOracle} from "./Interfaces/IOracle.sol";
import {Calculations} from "./Libraries/Calculations.sol";
import {ClearingHouseLogicBase} from "./ClearingHouseLogicBase.sol";

/// @notice Liquidation of ClearingHouse positions (liquidate and the penalty episode end), moved out of ClearingHouse, ClearingHouseLogic and
///         ClearingHouseViews for contract size.
/// @dev Deployed by ClearingHouse's constructor and reached only by delegatecall from ClearingHouse,
///      i.e. always in ClearingHouse's storage context; ClearingHouse checks the access modifiers and
///      holds the reentrancy guard. Storage layout comes from ClearingHouseLogicBase
///      (script/check-storage-layout.sh). Funding settlement is delegated to ClearingHouseFunding and
///      the trade to ClearingHouseLogic (whose fallback reaches ClearingHouseViews).
contract ClearingHouseLiquidation is ClearingHouseLogicBase {
    /// @dev Mirrors ClearingHouse.LIQUIDATION_REACTION_WINDOW.
    uint256 private constant LIQUIDATION_REACTION_WINDOW = 30 minutes;

    /// @dev ClearingHouseLogic (trade; its fallback reaches ClearingHouseViews).
    address private immutable _logic;
    /// @dev ClearingHouseFunding (funding settlement).
    address private immutable _funding;

    // Errors: same signatures as ClearingHouse's.
    error InvalidSize();
    error LiquidationPriceOutOfBand(uint256 markPriceX18, uint256 indexPriceX18);
    error LiquidationReactionWindow();
    error MarketNotActive();
    error MustLiquidateMore();
    error NotLiquidatable();
    error RemainingBelowMinLiquidateFull();
    error PenaltyShareNotCovered();

    constructor(address logic, address funding) {
        _logic = logic;
        _funding = funding;
    }

    /// @dev What the account's open positions on a quote token need before a penalty share may be
    ///      paid from its balance (_lossRoom): `need` token units, or type(uint256).max while the
    ///      loss of a position cannot be measured, which leaves no room at all. `known` is false when
    ///      not read yet.
    struct LossRoom {
        bool known;
        uint256 need;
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
        // The keeper is paid now or never: only from the balance left above what the account's open
        // positions on the token would lose at their liquidation fill bound, plus their funding debt
        // (in token units at par, as a liquidation realizes them), so a keeper splitting a bankrupt
        // position into capped parts, or liquidating one position of an account whose sibling is
        // bankrupt, is never paid out of collateral those losses need, which the waterfall would
        // otherwise make good. While a same-quote sibling's loss cannot be measured (its index is
        // down), nothing bounds what it may need, so there is no room and the keeper is paid
        // nothing. What the room cannot pay is forgiven: nothing is booked for later. The
        // protocol's share is capped the same way when the episode ends, from the same reading
        // (_lossRoom, read once per liquidation).
        // The protocol share units the account's open episodes still owe stay in the balance until
        // paid: the keeper is paid only from free collateral above them. This call's own protocol
        // share is booked on the position only while size stays open.
        LossRoom memory room = _lossRoom(account, m.quoteToken);
        // A call that closes a position whose earlier calls booked a share ends the episode before
        // the keeper is paid (both may need the same surplus margin of the siblings): the booked
        // share is collected first, then this call's own share, in one collection, so the keeper
        // never takes what the booked share needed and the close then forgives.
        bool early = position.size == 0 && liquidationPenaltyOwedUnits[account][marketId] != 0;
        if (early) _endPenaltyEpisode(account, marketId, 0, m, room, routeUnits);
        // What free collateral above the owed units cannot pay is released from the surplus margin
        // of any open position on the quote token, this one included (_collectQuote); on an
        // underbacked account the release can exceed what the keeper receives, and stays in the
        // balance as free collateral.
        if (liqIncentiveInQuote != 0) {
            _collectQuote(
                account,
                msg.sender,
                m.quoteToken,
                liqIncentiveInQuote,
                _owedUnits(account, m.quoteToken, marketId) - (position.size != 0 ? routeUnits : 0),
                room.need
            );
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
        // collected as far as the room allows (from free collateral only, the rest staying owed, while
        // size stays open) and liquidationPenaltyCharged is reset (the cap remains scaled to
        // liquidationSizeRef until a voluntary trade clears it). A call that closes the position passes
        // its own share's units here instead of booking them (_chargeLiquidationPenalty); what cannot be
        // collected now is forgiven with the position (_endPenaltyEpisode).
        if (!early) _endPenaltyEpisode(account, marketId, 0, m, room, position.size != 0 ? 0 : routeUnits);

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
    ///         stays inside the fill bound (_maxBandFillBase) when `size` reaches it, with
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
        IClearingHouse.MarketRiskParams storage rp = marketRiskParams[marketId];
        uint256 maxBase = _maxBandFillBase(
            vamm, rp.mmrBps > rp.liquidationPenaltyBps ? rp.mmrBps - rp.liquidationPenaltyBps : 0, closingLong, riskPrice
        );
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
    ///      impact is bounded separately by capping the filled size (_maxBandFillBase).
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
            // its owner last traded it, in proportion to the size each call fills: while penaltyCap is
            // unchanged, the liquidations between two trades of the owner pay at most penaltyCap
            // together, however a keeper splits them and whether or not the position became healthy in
            // between unobserved. Each call applies the cap in force when it runs and setRiskParams
            // does not re-base the shares already paid, so a cap changed between calls bounds only the
            // calls after the change (their share of the new cap), and the total can exceed the new cap.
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

    /// @notice Total account equity: non-active vault collateral + deduplicated par-capped active
    ///         quote collateral net of owed penalties + open positions' uPnL, claims, pending funding
    ///         (net of holding fee) and funding debt. Never subtracts reserved margin.
    function accountValue(address account) external view returns (int256 v) {
        v = int256(ICollateralVault(vault).getAccountCollateralValueX18(account));
        bytes32[] memory ids = _userActiveMarkets[account];
        uint256 n = ids.length;
        address[] memory seen = new address[](n);
        uint256 seenCount;
        for (uint256 i = 0; i < n; i++) {
            bytes32 id = ids[i];
            address q = _quoteOf(id);
            bool dup;
            for (uint256 j = 0; j < seenCount; j++) {
                if (seen[j] == q) {
                    dup = true;
                    break;
                }
            }
            if (!dup) {
                seen[seenCount++] = q;
                v += _quoteValueDelta(account, q, id);
            }
            v += _positionValueDelta(account, id);
        }
    }

    function _quoteValueDelta(address account, address q, bytes32 id) internal view returns (int256 delta) {
        ICollateralVault cv = ICollateralVault(vault);
        uint256 bal = cv.balanceOf(account, q);
        if (bal != 0 && cv.getConfig(q).enabled) {
            uint256 g = gasleft();
            try cv.getTokenValueX18(q, bal) returns (uint256 oldVal) {
                delta -= int256(oldVal);
            } catch {
                _probeGas(g);
            }
        }
        if (_quoteOracleLive(q)) {
            uint256 owed = _owedUnits(account, q, id);
            if (bal != 0) delta += int256(_creditValueX18(q, bal));
            if (owed != 0) delta -= int256(_creditValueX18(q, owed));
        }
    }

    function _positionValueDelta(address account, bytes32 id) internal view returns (int256 delta) {
        IClearingHouse.PositionView storage p = positions[account][id];
        if (p.size == 0) return 0;
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(id);
        delta = int256(fundingClaims[account][id]) - int256(p.fundingDebt) + _pendingFundingOf(p, id, m);
        if (m.oracle != address(0)) {
            uint256 g = gasleft();
            try IOracle(m.oracle).getPrice() returns (uint256 px) {
                if (px > 0) delta += _computeUnrealizedPnL(p, px);
            } catch {
                _probeGas(g);
            }
        }
    }

    /// @notice Ends a position's liquidation penalty episode if it is no longer liquidatable.
    /// @dev Delegatecall target of ClearingHouse.endPenaltyEpisode (self-call only, checked there) and
    ///      of ClearingHouse's own episode ends (addMargin, depositMargin); see _endPenaltyEpisode.
    function endPenaltyEpisode(address account, bytes32 marketId, uint256 kind) external {
        IMarketRegistry.Market memory m;
        LossRoom memory room;
        _endPenaltyEpisode(account, marketId, kind, m, room, 0);
    }

    /// @dev While an open position that is not closing is liquidatable, or its state cannot be read
    ///      (e.g. its index is down), nothing changes. Otherwise liquidationPenaltyCharged is reset (the
    ///      cap remains scaled to liquidationSizeRef until a voluntary trade clears it), and the
    ///      protocol's owed share (liquidationPenaltyOwedUnits, token units) is collected (_routeLiqPenalty)
    ///      to the market's fee router. The units collected are capped, as the keeper's share, at the balance above
    ///      what the account's open positions on the quote token would lose at their liquidation fill
    ///      bound plus their funding debt (_lossRoom), so a bankrupt sibling's losses never pay it.
    ///      A position that stays open never has its share forgiven: what the room or the collection
    ///      leaves stays owed on the position, out of free collateral, for its next episode end. The
    ///      room counts the siblings' losses at their fill bound, which may never be realized, so
    ///      forgiving what it cannot pay at one moment would let whoever chooses that moment (the
    ///      owner's top-up, anyone's settlement) decide what the protocol receives; keeping it owed
    ///      makes the total the protocol receives independent of the order of cures, rescues and
    ///      settlements. An open position's share (any `kind` that leaves it open: a top-up, a
    ///      settlement, the owner's trade or withdrawal, a liquidation that cures it) and a public
    ///      settlement (`kind` 1) are collected only from free collateral net of the other owed
    ///      shares, never from margin: no margin is released for them, neither from the position
    ///      itself nor from its siblings, so a curing top-up keeps its margin. `kind` 2 (funding
    ///      debt left) collects nothing. Only a closing position's share draws surplus margin (from
    ///      the open siblings, _collectQuote); a liquidation's penalty charge and keeper payment
    ///      also draw it (_chargeLiquidationPenalty, liquidate).
    ///      A position that closes ends its episode with the close and never keeps a share:
    ///      - a voluntary close of the whole position (`kind` 3, ClearingHouseLogic._applyTrade, run
    ///        after the trade has realized its PnL, released its margin and left the active markets)
    ///        while the account still holds another open position on the quote token must collect the
    ///        share in full, or it reverts with PenaltyShareNotCovered; this holds during that
    ///        sibling's index outage too (nothing can be collected past an unmeasurable loss, so the
    ///        close reverts). The test is on the units actually collected, not on an estimate, so
    ///        no quote price, haircut, socialization or sibling state the owner picks can make the
    ///        close collect less. On an underbacked account the margin the close released backs the
    ///        other positions first, so the close can revert although the balance holds the
    ///        share's units; depositing or closing the other positions first lets it through. Reductions to any size the market allows, top-ups, deposits and
    ///        liquidations are never blocked by it; the close goes through once the balance pays
    ///        the share (or once the account's other positions on the quote token are closed);
    ///      - a voluntary close of the account's last open position on the quote token collects
    ///        what the whole remaining balance pays (no margin is reserved on it and no other share
    ///        is owed in it, so every unit counts at its face, without a quote price) and forgives
    ///        only what the balance does not hold: no other position's state enters the amount;
    ///      - a liquidation that closes the position pays what the room allows and forgives the
    ///        rest, also during a same-quote sibling's index outage (no room: nothing is paid). The
    ///        moment is a whitelisted keeper's, never the owner's; this is the outage trade-off.
    ///      An open position keeps its share.
    ///      `extraUnits` are the units of a share the caller's liquidation has charged but not booked on
    ///      the position, because the call closed it; they join the owed units first. Without a fee
    ///      router the share is forgiven.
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
        IClearingHouse.PositionView storage position = positions[account][marketId];
        uint256 booked = liquidationPenaltyOwedUnits[account][marketId];
        uint256 owed = booked + extraUnits;
        bool closing = kind == 3 || position.size == 0;
        if (!closing) {
            uint256 g = gasleft();
            try IClearingHouse(address(this)).isLiquidatable(account, marketId) returns (bool liquidatable) {
                if (liquidatable) return;
            } catch {
                // A check the caller starved of gas is not an unreadable state.
                if (gasleft() < g / 2) revert OracleProbeOutOfGas();
                return;
            }
        }
        if (position.liquidationPenaltyCharged != 0) position.liquidationPenaltyCharged = 0;
        if (kind == 2 || owed == 0) return;
        if (m.quoteToken == address(0)) m = IMarketRegistry(marketRegistry).getMarket(marketId);
        uint256 units;
        // A voluntary close beside another open position on the quote token must pay the share in
        // full (checked on what is collected, below); only the account's last such position may
        // have what its whole balance cannot pay forgiven.
        bool mustPay = kind == 3 && m.feeRouter != address(0) && _hasOpenOnQuote(account, m.quoteToken);
        if (m.feeRouter != address(0)) {
            if (!room.known) room = _lossRoom(account, m.quoteToken);
            if (room.need != type(uint256).max && (_quoteOracleLive(m.quoteToken) || (kind == 3 && !mustPay))) {
                units = owed;
                // A position that stays open (and any public settlement) pays only from free
                // collateral net of the other owed shares, so no margin is released for it, not even
                // from the position itself (a curing top-up keeps its margin); the rest stays owed.
                if (kind == 1 || !closing) {
                    uint256 free = _unowedFreeUnits(
                        account, m.quoteToken, _owedUnits(account, m.quoteToken, marketId) - booked
                    );
                    if (units > free) units = free;
                }
            } else if (mustPay) {
                revert PenaltyShareNotCovered();
            } else if (!closing) {
                return;
            }
        }
        // An open position keeps what is not collected (only the absence of a fee router forgives).
        bool keep = !closing && m.feeRouter != address(0);
        if (keep && units == 0) return;
        // Cleared before the collection, which keeps every other owed unit in the balance.
        if (booked != 0) liquidationPenaltyOwedUnits[account][marketId] = 0;
        uint256 paid = _routeLiqPenalty(account, marketId, units, room.need, m);
        if (keep && paid < owed) liquidationPenaltyOwedUnits[account][marketId] = owed - paid;
        // After a socialization a seize may be cut by the one unit its share burn rounds up
        // (_collectQuote); that unit is the only shortfall a close beside an open position may leave.
        if (
            mustPay && paid < owed
                && (owed - paid > 1 || ICollateralVault(vault).lossIndex(m.quoteToken) >= 1e27)
        ) revert PenaltyShareNotCovered();
    }

    /// @dev Whether the account holds an open position (nonzero size) on `quoteToken`.
    function _hasOpenOnQuote(address account, address quoteToken) internal view returns (bool) {
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i = 0; i < markets.length; i++) {
            if (positions[account][markets[i]].size != 0 && _quoteOf(markets[i]) == quoteToken) return true;
        }
        return false;
    }

    /// @dev Token units (at par, rounded up) the account's open positions on `quoteToken` would lose
    ///      if liquidated now, plus their funding debt and their pending (unsettled) funding debits;
    ///      unrealized profits are not counted against the losses. Each position's loss is taken at
    ///      its liquidation fill bound, the index moved against it by mmrBps - liquidationPenaltyBps
    ///      (_maxBandFillBase): a fill capped by that bound leaves its remainder to later calls
    ///      that may fill as far from the index, so a share paid now must leave room for that loss,
    ///      not only the loss at the index. A penalty share (keeper's or protocol's) is paid only
    ///      from the balance above this, so it never comes out of collateral those losses need, which
    ///      the shortfall waterfall would otherwise make good.
    ///      A position whose index cannot be read (no oracle, a revert or a zero price) has a loss
    ///      that cannot be measured, and nothing a readable price could be bounds it (a short's loss
    ///      has no bound, and a long's pending funding and holding fee are priced from the index), so
    ///      `need` is type(uint256).max: no penalty share is paid from the balance until it can be.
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
                return r;
            }
            // A position settled at this timestamp in this transaction (as every sibling is by a
            // liquidation's own settlement) has nothing pending.
            if (!_settledNow(account, id)) {
                int256 pending = _pendingFundingOf(p, id, mk);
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
        r.need = _pnlToQuoteUnits(lossX18, quoteToken, true);
    }

    /// @dev Attempt to seize quote collateral up to `amount` for a recipient, capped at the balance
    ///      above `need` + `keepUnits` token units (read from the same balance; `keepUnits` are the
    ///      penalty share units the account still owes elsewhere, which stay in the balance until
    ///      paid). Returns what was received and what is left of `amount`. Free collateral beyond
    ///      `keepUnits` pays first, then surplus margin, within the same cap.
    function _collectQuote(
        address account,
        address recipient,
        address quoteToken,
        uint256 amount,
        uint256 keepUnits,
        uint256 need
    ) internal returns (uint256 actualReceived, uint256 shortfall) {
        uint256 balance = ICollateralVault(vault).balanceOf(account, quoteToken);
        // Capped above both the open losses (`need`) and the owed units (`keepUnits`), so neither the
        // free collateral nor the surplus margin drawn below can pay out units another share is owed.
        uint256 cap = balance > need ? balance - need : 0;
        cap = cap > keepUnits ? cap - keepUnits : 0;
        uint256 want = amount < cap ? amount : cap;
        if (want == 0) return (0, amount);
        uint256 reserved = _reservedMarginForToken(account, quoteToken);
        uint256 free = _freeUnitsAbove(balance, quoteToken, reserved);
        uint256 available = free > keepUnits ? free - keepUnits : 0;
        uint256 seized = want <= available ? want : available;
        if (seized < want) {
            if (keepUnits == 0) {
                seized += _drawSurplusMargin(account, quoteToken, want - seized, balance - seized, bytes32(0));
            } else {
                // The owed units must be free collateral after the seize, not only in the balance: the
                // reserved margin is lowered to what balance - want - keepUnits is worth, so want and
                // keepUnits both sit above the units still worth it (_freeUnitsAbove inverts
                // _quoteValueX18). The draw releases reserved / max(reserved, value) of margin per unit
                // of the balance left, which also covers what an underbacked balance is worth less
                // than the reserved margin. The seize is then read from the margin actually left, so
                // no unit is paid out unless keepUnits stay free.
                uint256 left = balance - seized;
                uint256 value = _quoteValueX18(quoteToken, left);
                uint256 target = _quoteValueX18(quoteToken, balance - want - keepUnits);
                if (reserved > target) {
                    _drawSurplusMargin(
                        account,
                        quoteToken,
                        Calculations.mulDivRoundingUp(reserved - target, left, reserved > value ? reserved : value),
                        left,
                        bytes32(0)
                    );
                }
                free = _freeUnitsAbove(balance, quoteToken, _reservedMarginForToken(account, quoteToken));
                available = free > keepUnits ? free - keepUnits : 0;
                seized = want <= available ? want : available;
            }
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
    ///         share (owed per _endPenaltyEpisode) for market `m`'s fee router, and
    ///         returns the units collected.
    /// @dev Free collateral first, then surplus margin on the account's positions (_collectQuote).
    ///      For a position that stays open _endPenaltyEpisode passes at most the free collateral net
    ///      of the other owed shares, so no margin is drawn; only a closing position's share draws
    ///      surplus margin, from the open siblings.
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
