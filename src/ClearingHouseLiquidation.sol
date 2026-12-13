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
    ///      loss of the position in `unmeasured` cannot be measured. `known` is false when not read yet.
    struct LossRoom {
        bool known;
        uint256 need;
        bytes32 unmeasured;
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
        // The keeper's share comes back in token units and the protocol's (deferred) share in value:
        // the capped penalty is converted to units once and then divided, and the protocol's share
        // is collected at most at the units allocated to it (_endPenaltyEpisode), so the two shares
        // never collect more than it.
        (uint256 notional, uint256 penalty, uint256 liqIncentiveInQuote, uint256 routeUnits) =
            _chargeLiquidationPenalty(account, marketId, m.quoteToken, m.feeRouter, filled, riskPrice, absSizeBefore);
        // The protocol's share in value, as booked (_quoteValueX18 of its units).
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
        // The penalty shares earlier calls of the account's episodes left owed stay in free collateral
        // for those episodes' ends: the keeper is paid only from free collateral above their units.
        // This call's own protocol share is booked on the position only while size stays open.
        LossRoom memory room = _lossRoom(account, m.quoteToken);
        if (room.need == type(uint256).max) {
            // A sibling's loss cannot be measured (its index is down): the keeper's share is deferred
            // instead of paid, and kept in free collateral like an owed protocol share until it is
            // paid to the keeper once every loss on the token can be measured (by the account's next
            // settlement on the token or claimKeeperShare, capped as above) or released at its
            // expiry (_settleKeeperShare). The keeper keeps its incentive to liquidate during the
            // outage, and a bankrupt sibling's loss still comes first.
            _deferKeeperShare(account, m.quoteToken, liqIncentiveInQuote);
        } else if (liqIncentiveInQuote != 0) {
            _collectQuote(
                account,
                msg.sender,
                m.quoteToken,
                _capToRoom(account, m.quoteToken, room.need, liqIncentiveInQuote),
                _owedPenaltyShares(account, m.quoteToken, marketId) - (position.size != 0 ? routeAmount : 0)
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
        // collected and the next episode gets a full cap. A call that closes the position passes its
        // own share's units here instead of booking them (_chargeLiquidationPenalty).
        _endPenaltyEpisode(account, marketId, 0, m, room, position.size != 0 ? 0 : routeUnits);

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
    ///      repeated after an unobserved recovery, pay no more than one done at once. Returns the keeper's share in
    ///      token units and the protocol's share in value, which it adds to the position's owed share. Free collateral (which holds
    ///      the closed slice's released margin) pays first, except the protocol shares earlier calls
    ///      of the account's episodes left owed, which stay there until those episodes end. What it cannot cover is drawn from surplus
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
        uint256 routeX18;
        if (feeRouter != address(0)) {
            keeperUnits = units - units / 2;
            routeUnits = units / 2;
            // Booked at the value the balance checks give those units (_quoteValueX18: the haircut,
            // par-capped value), so every check that keeps the owed share out of free collateral
            // reserves exactly what its units are worth there. The units are booked too: the episode
            // end collects the fewest units worth the share (_unitsWorth), but never more than the
            // units allocated here, which a quote price that fell since would otherwise exceed.
            routeX18 = _quoteValueX18(quoteToken, routeUnits);
        }
        // The protocol's shares earlier calls left owed stay in free collateral for the episode's end,
        // so the penalty is covered when the balance is worth the reserved margin, those shares and
        // the penalty. What it is short of that is released from the siblings' surplus margin.
        if (penalty != 0) {
            (uint256 value, uint256 reserved) = _quoteBacking(account, quoteToken);
            uint256 shortX18 = penalty + _owedPenaltyShares(account, quoteToken, marketId) + reserved;
            if (shortX18 > value) {
                shortX18 -= value;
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
                    uint256 balance = ICollateralVault(vault).balanceOf(account, quoteToken);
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
        if (position.size != 0 && routeX18 != 0) {
            position.liquidationPenaltyOwed += routeX18;
            liquidationPenaltyOwedUnits[account][marketId] += routeUnits;
        }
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
    ///      of the episode's penalties is collected (_routeLiqPenalty). A public settlement (`kind` 1 or
    ///      2) always resets the running total, so the next liquidation pays a full penalty, but leaves
    ///      the owed share for the account's next action when the account still has funding debt
    ///      (`kind` 2) or the share would draw surplus margin (more units than the free collateral).
    ///      `kind` 3 is a voluntary close of the whole position (ClearingHouseLogic._applyTrade), run
    ///      just before the position leaves the active markets.
    ///      An open position whose quote price cannot be read (the oracle reverts or returns 0) keeps
    ///      its owed share for a later call, as a funding settlement skips the outage: the share
    ///      cannot be sized, and nothing it backs can leave meanwhile (withdraw keeps owed shares
    ///      backed). A position about to close, or closed, has no later call to keep it for: a
    ///      voluntary close then reverts (QuoteOracleUnavailable), and so does a liquidation's own
    ///      close, which needs the price anyway.
    ///      Units of the protocol's share (1e18 quote value) are capped, as the keeper's share, at
    ///      the balance above what the account's open positions on the quote token would lose at
    ///      their liquidation fill bound plus their funding debt (_lossRoom), so a bankrupt sibling's
    ///      losses never pay it; 0 without a fee router. While a sibling's loss cannot be measured
    ///      (its index is down) an open position keeps its owed share for a later episode end, and a
    ///      position that closes (voluntarily or by liquidation) moves it onto that sibling, which is
    ///      open on the same quote token: it stays owed and backed there, junior to that sibling's
    ///      loss, and is collected (capped as above) when that sibling's episode ends. So the share
    ///      neither blocks the close nor is forgiven by closing during the outage.
    ///      `m` is the market when the caller has read it already, else empty (read here when needed);
    ///      `room` likewise (`known`). `extraUnits` are the units of a share the caller's liquidation
    ///      has charged but not booked on the position, because the call closed it.
    ///      The share is collected as the fewest units worth its value now (_unitsWorth), never more
    ///      than the units it was booked from (liquidationPenaltyOwedUnits): if the quote price fell
    ///      since, the protocol gets those units, so the two shares of a penalty never take more than
    ///      the units the penalty was converted to. A share booked before the units were recorded
    ///      (no units booked with it) is not capped this way.
    function _endPenaltyEpisode(
        address account,
        bytes32 marketId,
        uint256 kind,
        IMarketRegistry.Market memory m,
        LossRoom memory room,
        uint256 extraUnits
    ) internal {
        uint256 g = gasleft();
        try IClearingHouse(address(this)).isLiquidatable(account, marketId) returns (bool liquidatable) {
            if (liquidatable) return;
        } catch {
            // A check the caller starved of gas is not an unreadable state.
            if (gasleft() < g / 2) revert OracleProbeOutOfGas();
            return;
        }
        IClearingHouse.PositionView storage position = positions[account][marketId];
        if (position.liquidationPenaltyCharged != 0) position.liquidationPenaltyCharged = 0;
        uint256 booked = position.liquidationPenaltyOwed;
        if (kind == 2 || (booked == 0 && extraUnits == 0)) return;
        if (m.quoteToken == address(0)) m = IMarketRegistry(marketRegistry).getMarket(marketId);
        uint256 bookedUnits = booked == 0 ? 0 : liquidationPenaltyOwedUnits[account][marketId];
        // A share booked without its units (before they were recorded) is not capped by them.
        uint256 maxUnits = booked != 0 && bookedUnits == 0 ? type(uint256).max : bookedUnits + extraUnits;
        uint256 owed = booked;
        if (extraUnits != 0) owed += _quoteValueX18(m.quoteToken, extraUnits);
        bool open = position.size != 0 && kind != 3;
        uint256 units;
        if (m.feeRouter != address(0)) {
            (bool hit,,, uint256 px) = _cachedQuote(m.quoteToken);
            if (!hit || px == 0) {
                ICollateralVault.CollateralConfig memory cfg = ICollateralVault(vault).getConfig(m.quoteToken);
                g = gasleft();
                try IOracle(ICollateralVault(vault).oracle()).getPrice(cfg.oracleSymbol) returns (uint256 p) {
                    px = p;
                } catch {
                    // A probe the caller starved of gas is not an outage.
                    if (gasleft() < g / 2) revert OracleProbeOutOfGas();
                }
            }
            if (px == 0) {
                if (open) return;
                revert QuoteOracleUnavailable();
            }
            if (!room.known) room = _lossRoom(account, m.quoteToken);
            if (room.need == type(uint256).max) {
                // A sibling's loss cannot be measured: an open position keeps its share for a later
                // episode end; a closing one moves it onto that sibling.
                if (open) return;
                if (booked != 0) _clearOwed(account, marketId, position, bookedUnits);
                IClearingHouse.PositionView storage to = positions[account][room.unmeasured];
                // The units move with the value, unless the sibling holds a share booked without
                // units, which stays uncapped.
                if (to.liquidationPenaltyOwed == 0 || liquidationPenaltyOwedUnits[account][room.unmeasured] != 0) {
                    liquidationPenaltyOwedUnits[account][room.unmeasured] +=
                        maxUnits == type(uint256).max ? 0 : maxUnits;
                }
                to.liquidationPenaltyOwed += owed;
                emit IClearingHouse.PenaltyShareMoved(account, marketId, room.unmeasured, owed);
                return;
            }
            // The fewest units the balance checks value at the owed share (booked at that value), at
            // most the units it was booked from.
            units = _unitsWorth(m.quoteToken, owed);
            if (units > maxUnits) units = maxUnits;
            units = _capToRoom(account, m.quoteToken, room.need, units);
            if (
                kind == 1
                    && units > _unowedFreeUnits(account, m.quoteToken, _owedPenaltyShares(account, m.quoteToken, marketId) - booked)
            ) return;
        }
        if (booked != 0) _clearOwed(account, marketId, position, bookedUnits);
        _routeLiqPenalty(account, marketId, units, m);
    }

    /// @dev Clears the position's owed protocol share and the units it was booked from.
    function _clearOwed(
        address account,
        bytes32 marketId,
        IClearingHouse.PositionView storage position,
        uint256 bookedUnits
    ) private {
        position.liquidationPenaltyOwed = 0;
        if (bookedUnits != 0) liquidationPenaltyOwedUnits[account][marketId] = 0;
    }

    /// @notice Pays `keeper` its share of `account`'s liquidations on `quoteToken` that was deferred
    ///         because a sibling's loss could not be measured (_deferKeeperShare).
    /// @dev Delegatecall target of ClearingHouse.claimKeeperShare (which holds the reentrancy guard).
    ///      Callable by anyone, the payout always goes to the keeper (_settleKeeperShare). Reverts
    ///      (LossNotMeasurable) while a position's loss on the token still cannot be measured and the
    ///      share has not expired.
    function claimKeeperShare(address account, address quoteToken, address keeper) external {
        if (deferredKeeperShares[account][quoteToken][keeper].valueX18 == 0) revert AmountZero();
        if (!_settleKeeperShare(account, quoteToken, keeper, _lossRoom(account, quoteToken))) {
            revert LossNotMeasurable();
        }
    }

    /// @notice Pays, or releases once expired, every keeper share of `account` deferred on `quoteToken`.
    /// @dev Delegatecall target of ClearingHouse.settleKeeperShares (self-call only, checked there), run
    ///      by the account's settlements (ClearingHouseFunding.settleAccountFunding). The open losses
    ///      are read once: paying a share lowers the balance, not what the losses need.
    function settleKeeperShares(address account, address quoteToken) external {
        address[] storage keepers = _deferredKeepers[account][quoteToken];
        uint256 n = keepers.length;
        if (n == 0) return;
        LossRoom memory room = _lossRoom(account, quoteToken);
        // From the end, as a settled keeper is removed by moving the last one into its place.
        for (uint256 i = n; i > 0; i--) {
            _settleKeeperShare(account, quoteToken, keepers[i - 1], room);
        }
    }

    /// @dev Settles `keeper`'s deferred share of `account` on `quoteToken`, given the open losses
    ///      (`room`, _lossRoom). False, changing nothing, while a loss cannot be measured and the share
    ///      has not expired. Otherwise the share is paid as a protocol share at an episode end: the
    ///      fewest units its booked value is worth now, at most the units it was booked from, capped
    ///      at the balance above the open losses at their fill bound, their funding debt and their
    ///      pending funding debits (_capToRoom), from free collateral first (net of the other owed
    ///      shares), then surplus margin. What the cap or the collection leaves unpaid stays deferred,
    ///      at its remaining units and value, so whoever triggers the payment (anyone may) cannot make
    ///      the keeper lose it by picking a moment when the losses leave little room. An expired share
    ///      (DEFERRED_KEEPER_SHARE_EXPIRY after it was last added to) is paid what the room allows if
    ///      the losses can be measured, and the rest is released to the account (KeeperShareReleased),
    ///      so the reservation never outlives the keeper's interest in claiming it.
    function _settleKeeperShare(address account, address quoteToken, address keeper, LossRoom memory room)
        internal
        returns (bool)
    {
        IClearingHouse.KeeperShare storage share = deferredKeeperShares[account][quoteToken][keeper];
        uint256 value = share.valueX18;
        if (value == 0) return true;
        bool expired = block.timestamp >= uint256(share.deferredAt) + DEFERRED_KEEPER_SHARE_EXPIRY;
        if (room.need == type(uint256).max && !expired) return false;
        // The share no longer keeps itself out of the collateral it is paid from.
        _deferredKeeperTotal[account][quoteToken] -= value;
        uint256 units;
        uint256 paid;
        if (room.need != type(uint256).max) {
            units = _unitsWorth(quoteToken, value);
            if (units > share.units) units = share.units;
            (paid,) = _collectQuote(
                account,
                keeper,
                quoteToken,
                _capToRoom(account, quoteToken, room.need, units),
                _owedPenaltyShares(account, quoteToken, bytes32(0))
            );
            if (paid != 0) emit IClearingHouse.KeeperShareClaimed(account, quoteToken, keeper, paid);
        }
        if (paid < units && !expired) {
            // The rest stays deferred: its value in proportion to the units left (rounded up).
            uint256 rest = value - Calculations.mulDiv(value, paid, units);
            share.valueX18 = uint128(rest);
            share.units = uint128(units - paid);
            _deferredKeeperTotal[account][quoteToken] += rest;
            return true;
        }
        if (paid < units || room.need == type(uint256).max) {
            emit IClearingHouse.KeeperShareReleased(
                account, quoteToken, keeper, units == 0 ? value : value - Calculations.mulDiv(value, paid, units)
            );
        }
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
        return true;
    }

    /// @dev Books `units` of a keeper's share for the liquidating keeper (msg.sender) instead of paying
    ///      it, at the value the balance checks give those units (_quoteValueX18), so every check that
    ///      keeps owed shares out of free collateral (_owedPenaltyShares) reserves it until it is paid
    ///      or released (_settleKeeperShare). Adding to a share restarts its expiry.
    function _deferKeeperShare(address account, address quoteToken, uint256 units) internal {
        if (units == 0) return;
        uint256 valueX18 = _quoteValueX18(quoteToken, units);
        if (valueX18 == 0) return;
        IClearingHouse.KeeperShare storage share = deferredKeeperShares[account][quoteToken][msg.sender];
        if (share.valueX18 == 0) _deferredKeepers[account][quoteToken].push(msg.sender);
        share.valueX18 += uint128(valueX18);
        share.units += uint128(units);
        share.deferredAt = uint64(block.timestamp);
        _deferredKeeperTotal[account][quoteToken] += valueX18;
        emit IClearingHouse.KeeperShareDeferred(account, quoteToken, msg.sender, valueX18, units);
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
    ///      that cannot be measured: `need` is type(uint256).max and `unmeasured` names its market.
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
                r.unmeasured = id;
                return r;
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
        r.need = _pnlToQuoteUnits(lossX18, quoteToken, true);
    }

    /// @dev Attempt to seize quote collateral up to `amount` for a recipient. Returns actual received and shortfall.
    ///      Free collateral pays first, except the units worth `keepX18` (protocol penalty shares
    ///      other episodes still owe, which stay free until those episodes end); then surplus margin.
    function _collectQuote(
        address account,
        address recipient,
        address quoteToken,
        uint256 amount,
        uint256 keepX18
    ) internal returns (uint256 actualReceived, uint256 shortfall) {
        if (amount == 0) {
            return (0, 0);
        }

        uint256 balance = ICollateralVault(vault).balanceOf(account, quoteToken);
        uint256 available = _unowedFreeUnits(account, quoteToken, keepX18);
        uint256 seized = amount <= available ? amount : available;
        if (seized < amount) {
            seized += _drawSurplusMargin(account, quoteToken, amount - seized, balance - seized, bytes32(0));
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
        uint256 balance = ICollateralVault(vault).balanceOf(account, quoteToken);
        if (balance == 0) return 0;
        uint256 reserved = _reservedMarginForToken(account, quoteToken);
        if (reserved == 0) return balance;
        (uint256 bu, uint256 h, uint256 px) = _quoteParams(quoteToken);
        uint256 keep = Calculations.mulDivRoundingUp(
            Calculations.mulDivRoundingUp(reserved, BPS_DENOMINATOR, BPS_DENOMINATOR - h), bu, px < 1e18 ? px : 1e18
        );
        return balance > keep ? balance - keep : 0;
    }

    /// @dev _freeUnits less the fewest units worth `keepX18` (_unitsWorth, as an episode end collects
    ///      an owed share), floored at zero.
    function _unowedFreeUnits(address account, address quoteToken, uint256 keepX18) internal view returns (uint256) {
        uint256 free = _freeUnits(account, quoteToken);
        if (keepX18 == 0 || free == 0) return free;
        uint256 keep = _unitsWorth(quoteToken, keepX18);
        return free > keep ? free - keep : 0;
    }

    /// @notice Collects `penaltyInQuoteDecimals` units of a liquidation penalty's protocol share
    ///         (sized in _endPenaltyEpisode) for the market's fee router.
    /// @dev Free collateral first, then surplus margin on the account's positions (_collectQuote).
    ///      The part the cap or the collection drops is forgiven (the caller has already cleared the
    ///      owed total): it is protocol income, never insured, socialized or owed.
    function _routeLiqPenalty(
        address account,
        bytes32 marketId,
        uint256 penaltyInQuoteDecimals,
        IMarketRegistry.Market memory m
    ) internal {
        if (penaltyInQuoteDecimals == 0) return;

        // The shares the account's other episodes still owe stay backed for their own ends.
        (uint256 seized,) = _collectQuote(
            account, m.feeRouter, m.quoteToken, penaltyInQuoteDecimals, _owedPenaltyShares(account, m.quoteToken, marketId)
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
