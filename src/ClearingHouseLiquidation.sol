// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IClearingHouse} from "./Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "./Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "./Interfaces/IMarketRegistry.sol";
import {IVAMM} from "./Interfaces/IVAMM.sol";
import {IOracle} from "./Interfaces/IOracle.sol";
import {Calculations} from "./Libraries/Calculations.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ClearingHouseLogicBase} from "./ClearingHouseLogicBase.sol";

/// @notice Liquidation of ClearingHouse positions (liquidate and the penalty episode end), moved out of ClearingHouse, ClearingHouseLogic and
///         ClearingHouseViews for contract size.
/// @dev Deployed by ClearingHouse's constructor and intended to be reached by delegatecall from
///      ClearingHouse in ClearingHouse's storage context (direct calls operate only on this module's
///      own empty storage); ClearingHouse checks the access modifiers and holds the reentrancy guard.
///      Storage layout comes from ClearingHouseLogicBase (script/check-storage-layout.sh). Funding
///      settlement is delegated to ClearingHouseFunding and the trade to ClearingHouseLogic (whose
///      fallback reaches ClearingHouseViews).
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
    error ExceedsMarginTopUp();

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
    function liquidate(address account, bytes32 marketId, uint128 size, uint256 amountLimit)
        external
        returns (uint256 normX18)
    {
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
            m = _readMarket(marketId);
            if (!(m.vamm != address(0))) revert MarketNotFound();
            riskPrice = _getRiskPrice(m);
            uint256 maintenanceMargin;
            (effectiveMarginBefore, maintenanceMargin) = _marginAt(position, marketId, margin, riskPrice);
            if (!(effectiveMarginBefore < int256(maintenanceMargin) || debtLeft != 0)) revert NotLiquidatable();
        }
        if (!(_marketActive(marketId))) revert MarketNotActive();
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
        uint256 preX;
        bool capped;
        {
            bool closingLong = position.size > 0;
            uint128 tradeSize;
            (tradeSize, amountLimit, capped, preX) =
                _liquidationFill(marketId, m.vamm, closingLong, size, amountLimit, riskPrice);
            if (!capped && uint256(tradeSize) < absSizeBefore) {
                if (effectiveMarginBefore <= 0 && _vaultBalance(account, m.quoteToken) == 0) revert MustLiquidateMore();
                uint256 minSize = marketRiskParams[marketId].minPositionSize;
                if (
                    (minSize != 0 && uint256(tradeSize) < minSize) || tradeSize <= 1
                        || uint256(tradeSize) * BPS_DENOMINATOR < absSizeBefore
                ) revert RemainingBelowMinLiquidateFull();
            }
            // Measured against the lowest base reserve any swap of this block started from when that
            // is smaller, so a same-block front-run cannot dilute the volume, even after a buy that
            // shrank the reserve ahead of it. Any earlier swap in this block in
            // the fill's direction (a liquidation sells base when closing a long) is flagged in bit
            // 255 for ClearingHouse.liquidate, whatever flowed the other way.
            (uint256 xs, bool sold, bool bought) = IVAMM(m.vamm).blockStartState();
            if (closingLong ? sold : bought) normX18 = 1 << 255;
            if (xs < preX) preX = xs;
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
            // Scaled so the block lock's 1e15 (0.1%) trips at half the fee's share of the reserve
            // (feeBps / 20_000) on a market with a fee below 20 bps, and at once on a zero-fee market.
            // Below that, a sandwich around the fill does not pay its two fees from the fill's impact.
            normX18 |= preX == 0 || m.feeBps == 0
                ? 1e18
                : Calculations.mulDiv(filled, m.feeBps < 20 ? 2e19 / m.feeBps : 1e18, preX);
        }

        // Hoist _lossRoom above _chargeLiquidationPenalty so penalty margin releases are room-bounded.
        LossRoom memory room = _lossRoom(account, m.quoteToken);

        (uint256 notional, uint256 penalty, uint256 liqIncentiveInQuote, uint256 routeUnits) = _chargeLiquidationPenalty(
            account,
            marketId,
            m.quoteToken,
            m.feeRouter,
            filled,
            riskPrice,
            absSizeBefore,
            room.need,
            effectiveMarginBefore
        );
        uint256 bu = _baseUnitOf(m.quoteToken);
        uint256 routeAmount = Calculations.mulDiv(routeUnits, 1e18, bu);
        uint256 liqIncentive = Calculations.mulDiv(liqIncentiveInQuote, 1e18, bu);

        bool early = position.size == 0 && _owedOf(account, marketId, m.quoteToken) != 0;
        if (early) _endPenaltyEpisode(account, marketId, 0, m, room, routeUnits);
        if (liqIncentiveInQuote != 0) {
            _collectQuote(
                account,
                msg.sender,
                m.quoteToken,
                liqIncentiveInQuote,
                _owedUnits(account, m.quoteToken, marketId) - (position.size != 0 ? routeUnits : 0),
                room.need,
                position.size != 0 ? marketId : bytes32(0)
            );
        }

        // A partial liquidation must not leave the remainder with a worse margin ratio than the
        // position had before (effective margin per unit of size; the index is unchanged), with
        // 1 wei of slack for the rounding of the released slice margin and of unrealized PnL, and
        // must not leave an underwater remainder (`effectiveMarginAfter <= 0`) when the account has
        // zero vault balance. The ratio comparison uses checked `int256` cross-multiplication (safe
        // for realistic sizes and margins; would revert on overflow only for extreme `int256`
        // magnitudes). A fill capped by the fill bound is exempt, so the rest can be liquidated once
        // the mark allows.
        if (position.size != 0 && !capped) {
            uint256 absSizeAfter = uint256(position.size > 0 ? position.size : -position.size);
            (, int256 marginAfter) = _settledMargin(account, marketId);
            (int256 effectiveMarginAfter,) = _marginAt(position, marketId, marginAfter, _getRiskPrice(m));
            if (
                (effectiveMarginAfter + 1) * int256(absSizeBefore) < effectiveMarginBefore * int256(absSizeAfter)
                    || (effectiveMarginAfter <= 0 && _vaultBalance(account, m.quoteToken) == 0)
            ) {
                revert MustLiquidateMore();
            }
        }

        if (!early) _endPenaltyEpisode(account, marketId, 0, m, room, position.size != 0 ? 0 : routeUnits);

        // Note: `penalty`, `liqIncentive` (`liquidatorReward`), and `routeAmount` (`protocolFee`)
        // report the charged amounts computed from the fill; actual collected keeper and protocol
        // amounts may be lower under bad debt or shortfall room caps.
        emit IClearingHouse.LiquidationExecuted(
            marketId,
            msg.sender,
            account,
            uint128(filled),
            notional,
            penalty,
            liqIncentive,
            routeAmount,
            shortfallStats[m.quoteToken].fromInsurance - insuranceBefore
        );
        // Pure reductions trade fee-free during a wipe-out, so any fill then locks the block.
        if (_wipedOut(m.quoteToken)) normX18 |= 1e18;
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
        returns (uint128 tradeSize, uint256 limit, bool capped, uint256 preX)
    {
        IVAMM vamm = IVAMM(vammAddr);
        _checkLiquidationMark(marketId, closingLong, _markPrice(vamm), riskPrice);
        IClearingHouse.MarketRiskParams storage rp = marketRiskParams[marketId];
        uint256 maxBase;
        (maxBase, preX) = _maxBandFillBase(
            vamm, _subFloor(rp.mmrBps, rp.liquidationPenaltyBps), closingLong, riskPrice
        );
        if (maxBase == 0) revert LiquidationPriceOutOfBand(_markPrice(vamm), riskPrice);
        tradeSize = size;
        limit = amountLimit;
        if (uint256(size) >= maxBase) {
            capped = true;
            tradeSize = uint128(maxBase);
            // A long's limit is a minimum quote out and rounds up; a short's is a maximum in and rounds down.
            limit = closingLong
                ? Calculations.mulDivRoundingUp(amountLimit, maxBase, size)
                : Calculations.mulDiv(amountLimit, maxBase, size);
            require(amountLimit == 0 || limit != 0, "slippage");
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

    /// @notice Reverts while liquidations (and non-pure-reduction `ClearingHouse.openPosition` /
    ///         `removeMargin`) on `quoteToken` wait for traders to top up: until LIQUIDATION_REACTION_WINDOW after the
    ///         vault oracle's post-restart sequencer grace period ends (sequencerGraceEndsAt), after
    ///         the round that made the token's price readable again after it was stale
    ///         (priceResumedAt), and after an oracle recovery or symbol migration recorded in
    ///         `CollateralVault.quoteOracleRestoredAt`. addMargin and depositMargin cannot value
    ///         collateral while the quote price is unreadable, so they need that time first.
    /// @dev Delegates to `_checkLiquidationWindow`. Each time is probed with a low-level staticcall:
    ///      a failed call or short return data (an oracle without the function) reads as 0, which
    ///      leaves liquidation open. A call that fails for lack of gas reverts instead.
    function checkLiquidationWindow(address quoteToken) external view {
        _checkLiquidationWindow(quoteToken);
    }

    /// @notice Value of the account's quote balance without owed penalty units, above reserved margin.
    function unowedFreeValue(address account, address quoteToken, bytes32 marketId) external view returns (uint256) {
        return _unowedFreeValue(account, quoteToken, marketId);
    }

    function _checkLiquidationWindow(address quoteToken) internal view {
        if (!_quoteOracleLive(quoteToken)) revert QuoteOracleUnavailable();
        address quoteOracle = ICollateralVault(vault).oracle();
        uint256 opensAt = _probeTime(quoteOracle, abi.encodeWithSignature("sequencerGraceEndsAt()"));
        uint256 resumedAt = _probeTime(
            quoteOracle,
            abi.encodeWithSignature(
                "priceResumedAt(string,uint256)",
                _vaultConfig(quoteToken).oracleSymbol,
                LIQUIDATION_REACTION_WINDOW
            )
        );
        if (resumedAt > opensAt) opensAt = resumedAt;
        uint256 vaultRestored = _probeTime(vault, abi.encodeWithSignature("quoteOracleRestoredAt(address)", quoteToken));
        if (vaultRestored > opensAt) opensAt = vaultRestored;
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
    /// @dev Step of liquidate, after the trade. Calculates the percentage penalty on filled size at the
    ///      pre-trade risk price with upward rounding; if `penaltyCap > 0` (`0` disables the cap), also
    ///      limits the WAD `penalty` to the incremental pro-rata cap over
    ///      `PositionView.liquidationSizeRef` (size at first liquidation since last trade), so cumulative
    ///      WAD penalties across split/repeated liquidations between two owner trades never exceed
    ///      `penaltyCap` while `penaltyCap` remains unchanged (`setRiskParams` does not re-base prior
    ///      calls). Total raw quote-token units collected are not settlement-independent, however:
    ///      each episode end while the position is healthy (e.g., settling a recovered position)
    ///      resets `liquidationPenaltyCharged`, restarting the cumulative WAD-to-unit conversion and
    ///      allowing up to 1 additional raw quote unit of upward rounding per settled recovery beyond
    ///      the raw units of `penaltyCap` (`I-3`).
    ///      Returns the keeper's and protocol's shares in token units, adding the protocol's to owed
    ///      units while size stays open; during an active quote-token wipe-out, partial liquidations
    ///      waive the new protocol share (`routeUnits = 0`) after computing the keeper share (keeper
    ///      remains subject to collection limits). Free collateral (including the closed slice's
    ///      released margin) pays first, except penalty share units already owed, which stay in the
    ///      balance until paid. What it cannot cover is drawn from surplus margin on the account's
    ///      other positions, and the rest is cut from the remaining position's margin only as far as
    ///      the remainder keeps its pre-liquidation margin ratio (`_releasePartialPenaltyMargin`);
    ///      any uncollectable keeper share is forgiven.
    function _chargeLiquidationPenalty(
        address account,
        bytes32 marketId,
        address quoteToken,
        address feeRouter,
        uint256 filled,
        uint256 riskPrice,
        uint256 absSizeBefore,
        uint256 need,
        int256 effectiveMarginBefore
    ) internal returns (uint256 notional, uint256 penalty, uint256 keeperUnits, uint256 routeUnits) {
        notional = Calculations.mulDivRoundingUp(filled, riskPrice, 1e18);
        IClearingHouse.MarketRiskParams storage rp = marketRiskParams[marketId];
        penalty = Calculations.mulDivRoundingUp(notional, rp.liquidationPenaltyBps, BPS_DENOMINATOR);
        IClearingHouse.PositionView storage position = positions[account][marketId];
        uint256 charged = position.liquidationPenaltyCharged;
        uint256 ref = position.liquidationSizeRef;
        if (ref == 0) {
            ref = absSizeBefore;
            if (position.size != 0) position.liquidationSizeRef = ref;
        }
        if (rp.penaltyCap > 0) {
            uint256 absSizeAfter = absSizeBefore - filled;
            uint256 left = Calculations.mulDiv(rp.penaltyCap, ref - absSizeAfter, ref)
                - Calculations.mulDiv(rp.penaltyCap, ref - absSizeBefore, ref);
            if (penalty > left) penalty = left;
        }
        if (position.size != 0) position.liquidationPenaltyCharged = charged + penalty;
        // Par conversion (#7 SW-04a) and cumulative 50/50 split (#74 SW-11).
        uint256 beforeUnits = _pnlToQuoteUnits(charged, quoteToken, true);
        uint256 totalUnits = _pnlToQuoteUnits(charged + penalty, quoteToken, true);
        uint256 units = totalUnits - beforeUnits;
        routeUnits = feeRouter == address(0) ? 0 : totalUnits / 2 - beforeUnits / 2;
        keeperUnits = units - routeUnits;
        // L-2: during an active quote-token wipe-out, waive new owed protocol penalty shares on partial
        // liquidations so recovered healthy multi-market traders are never trapped by unpayable owed shares
        // while deposits are paused (and keep the subsequent `_collectQuote` owed-units subtraction underflow-safe).
        if (position.size != 0 && _wipedOut(quoteToken)) routeUnits = 0;
        // On a full close (position.size == 0), release 0 margin here (_collectQuote draws room-bounded
        // sibling surplus). On a partial liquidation, release only for room-bounded payable units and
        // never cut own margin below the nominal margin needed to preserve pre-liquidation ratio.
        if (position.size != 0 && units != 0) {
            _releasePartialPenaltyMargin(
                account, marketId, quoteToken, position, keeperUnits, routeUnits, need, riskPrice, absSizeBefore, effectiveMarginBefore
            );
        }
        if (position.size != 0 && routeUnits != 0) {
            if (_owedUnits(account, quoteToken, marketId) == 0) {
                _clearUnowedSpend(account, quoteToken);
            }
            _setOwed(account, marketId, quoteToken, _owedOf(account, marketId, quoteToken) + routeUnits);
        }
    }

    function _releasePartialPenaltyMargin(
        address account,
        bytes32 marketId,
        address quoteToken,
        IClearingHouse.PositionView storage position,
        uint256 keeperUnits,
        uint256 routeUnits,
        uint256 need,
        uint256 riskPrice,
        uint256 absSizeBefore,
        int256 effectiveMarginBefore
    ) internal {
        uint256 balance = _vaultBalance(account, quoteToken);
        uint256 owed = _owedUnits(account, quoteToken, marketId);
        uint256 roomAbove = _subFloor(balance, need);
        roomAbove = _subFloor(roomAbove, owed);
        uint256 pay = keeperUnits + routeUnits;
        if (pay > roomAbove) pay = roomAbove;
        if (pay == 0) return;
        _releaseReserved(account, quoteToken, balance, owed + pay, marketId);
        if (_unowedFreeUnits(account, quoteToken, owed) >= pay) return;
        uint256 minKeep;
        {
            uint256 absSizeAfter = uint256(position.size > 0 ? position.size : -position.size);
            int256 reqEff = effectiveMarginBefore > 0
                ? int256(Calculations.mulDivRoundingUp(uint256(effectiveMarginBefore), absSizeAfter, absSizeBefore))
                : -int256(Calculations.mulDiv(uint256(-effectiveMarginBefore), absSizeAfter, absSizeBefore));
            int256 reqBacked = reqEff - 1 - _computeUnrealizedPnL(position, riskPrice) + int256(position.fundingDebt);
            uint256 minKeepBacked = reqBacked > 0 ? uint256(reqBacked) : 0;
            if (minKeepBacked != 0) {
                uint256 R = _reservedMarginForToken(account, quoteToken);
                uint256 kEst = keeperUnits < pay ? keeperUnits : pay;
                uint256 balPost = kEst == 0 ? balance : (balance > kEst ? balance - kEst - 1 : 0);
                uint256 vPost = balPost == 0 ? 0 : _quoteValueX18(quoteToken, balPost);
                if (vPost >= R) {
                    minKeep = minKeepBacked;
                } else if (Calculations.mulDiv(position.margin, vPost, R) <= minKeepBacked) {
                    minKeep = position.margin;
                } else {
                    uint256 q = Calculations.mulDivRoundingUp(
                        minKeepBacked, R - position.margin, vPost - minKeepBacked
                    );
                    minKeep = (q > minKeepBacked ? q : minKeepBacked) + 1;
                }
            }
        }
        uint256 ownBudget = _subFloor(position.margin, minKeep);
        if (ownBudget == 0) return;
        uint256 r = _reservedMarginForToken(account, quoteToken);
        uint256 unowedAfterPay = balance > owed + pay ? balance - owed - pay : 0;
        uint256 target = unowedAfterPay == 0 ? 0 : _quoteValueX18(quoteToken, unowedAfterPay);
        uint256 cut = _subFloor(r, target);
        if (cut > ownBudget) cut = ownBudget;
        if (cut == 0) return;
        uint256 freeAfterU = _freeUnitsAbove(balance, quoteToken, _subFloor(r, cut));
        freeAfterU = _subFloor(freeAfterU, owed);
        (uint256 kFit,) = _fitDebit(account, quoteToken, keeperUnits, freeAfterU < roomAbove ? freeAfterU : roomAbove);
        if (kFit != 0) {
            uint256 oldM = position.margin;
            if (oldM != 0) _scaleSpent(account, marketId, oldM, _subFloor(oldM, cut));
            _reduceMargin(account, marketId, position, cut);
        }
    }

    function _settledMargin(address account, bytes32 marketId) internal returns (uint256, int256) {
        return abi.decode(
            _delegateTo(_logic, abi.encodeWithSignature("settledMargin(address,bytes32)", account, marketId)),
            (uint256, int256)
        );
    }

    function _settledMarginProjected(address account, bytes32 marketId) internal returns (uint256, int256) {
        return abi.decode(
            _delegateTo(_logic, abi.encodeWithSignature("settledMarginProjected(address,bytes32)", account, marketId)),
            (uint256, int256)
        );
    }

    /// @notice Adds a depositMargin top-up to the position's margin, rebasing underbacked par margins,
    ///         enforcing the IMR or debt-cure bound, and locking the top-up against removeMargin.
    function lockMarginTopUp(address account, bytes32 marketId, uint256 balanceBefore)
        external
        returns (uint256 valueX18)
    {
        IClearingHouse.PositionView storage position = positions[account][marketId];
        IMarketRegistry.Market memory m = _readMarket(marketId);
        if (!_quoteOracleLive(m.quoteToken)) revert QuoteOracleUnavailable();
        uint256 riskPrice = _tryPrice(m.oracle);
        uint256 debtPaid = riskPrice == 0
            ? 0
            : abi.decode(
                _delegateTo(
                    _funding,
                    abi.encodeWithSignature("payTopUpDebt(address,bytes32,uint256)", account, marketId, balanceBefore)
                ),
                (uint256)
            );
        uint256 balAfter = _vaultBalance(account, m.quoteToken);
        uint256 grown = _subFloor(balAfter, balanceBefore);
        _rebaseMargins(account, m.quoteToken, balanceBefore);
        uint256 r0 = _reservedMarginForToken(account, m.quoteToken);
        uint256 v0 = balanceBefore == 0 ? 0 : _quoteValueX18(m.quoteToken, balanceBefore);
        uint256 v1 = balAfter == 0 ? 0 : _quoteValueX18(m.quoteToken, balAfter);
        uint256 dV = _subFloor(v1, v0);
        if (v0 == 0 || v0 >= r0) {
            valueX18 = dV;
        } else {
            uint256 parGrown = _parAtOne(m.quoteToken, grown);
            uint256 nonDiluting = Calculations.mulDiv(dV, r0, v0);
            valueX18 = parGrown < nonDiluting ? parGrown : nonDiluting;
        }
        position.margin += valueX18;
        _totalReservedMargin[account] += valueX18;

        uint256 rateBps = marketRiskParams[marketId].imrBps;
        if (riskPrice == 0) {
            riskPrice = _vammUint(m.vamm, IVAMM.cachedIndexPrice.selector);
            if (riskPrice == 0) revert OraclePriceZero();
            rateBps = BPS_DENOMINATOR;
        }
        (, int256 equityAfter) = _settledMarginProjected(account, marketId);
        int256 unrealizedPnL = _computeUnrealizedPnL(position, riskPrice);
        if (unrealizedPnL < 0) equityAfter += unrealizedPnL;
        uint256 absSize = uint256(position.size > 0 ? position.size : -position.size);
        uint256 imrMargin =
            Calculations.mulDiv(Calculations.mulDiv(absSize, riskPrice, 1e18), rateBps, BPS_DENOMINATOR);
        if (equityAfter > int256(imrMargin)) {
            uint256 slack = _vaultIndex(m.quoteToken) < 1e27 ? 1 : 0;
            if (debtPaid == 0 || grown > slack) revert ExceedsMarginTopUp();
        }
        IClearingHouse.MarginLock storage lock = marginLocks[account][marketId];
        lock.amount += valueX18;
        lock.size = absSize;
    }

    function _parAtOne(address quoteToken, uint256 units) internal view returns (uint256) {
        ICollateralVault.CollateralConfig memory cfg = _vaultConfig(quoteToken);
        return Calculations.mulDiv(
            Calculations.mulDiv(units, 1e18, cfg.baseUnit), BPS_DENOMINATOR - cfg.haircutBps, BPS_DENOMINATOR
        );
    }

    function _rebaseMargins(address account, address quoteToken, uint256 balanceBefore) internal {
        uint256 reserved = _reservedMarginForToken(account, quoteToken);
        if (reserved == 0) return;
        uint256 parValue = _parAtOne(quoteToken, balanceBefore);
        if (parValue >= reserved) return;
        bytes32[] memory markets = _userActiveMarkets[account];
        uint256 newReserved;
        for (uint256 i = 0; i < markets.length; i++) {
            bytes32 id = markets[i];
            if (_quoteOf(id) != quoteToken) continue;
            IClearingHouse.PositionView storage p = positions[account][id];
            uint256 oldM = p.margin;
            if (oldM == 0) continue;
            uint256 newM = Calculations.mulDiv(oldM, parValue, reserved);
            p.margin = newM;
            newReserved += newM;
            IClearingHouse.MarginLock storage lk = marginLocks[account][id];
            if (lk.amount != 0) {
                uint256 newLk = Calculations.mulDivRoundingUp(lk.amount, parValue, reserved);
                lk.amount = newLk > newM ? newM : newLk;
            }
            _scaleSpent(account, id, oldM, newM);
        }
        _totalReservedMargin[account] -= reserved - newReserved;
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

    /// @notice Total account equity in USD (1e18): haircut-adjusted vault collateral (disabled tokens
    ///         excluded by CollateralVault.getAccountCollateralValueX18, counted here only while the
    ///         account has an open position quoted in them via `_quoteValueDelta`) net of owed
    ///         penalties + open positions' uPnL, claims, pending funding (net of holding fee) and
    ///         funding debt converted at the uncapped quote oracle price. Omits unrealized PnL for any
    ///         open position whose market index oracle is currently unreadable (`_tryPrice == 0`).
    ///         Reverts QuoteOracleUnavailable if a nonzero position delta cannot be priced in USD.
    ///         Never subtracts reserved margin.
    function accountValue(address account) external view returns (int256 v) {
        v = SafeCast.toInt256(ICollateralVault(vault).getAccountCollateralValueX18(account));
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
                delta -= SafeCast.toInt256(oldVal);
            } catch {
                _probeGas(g);
            }
        }
        if (_quoteOracleLive(q)) {
            uint256 owed = _owedUnits(account, q, id);
            if (owed > bal) owed = bal;
            uint256 net = bal - owed;
            if (net != 0) delta += SafeCast.toInt256(cv.getTokenValueX18(q, net));
        }
    }

    function _positionValueDelta(address account, bytes32 id) internal view returns (int256 delta) {
        IClearingHouse.PositionView storage p = positions[account][id];
        if (p.size == 0) return 0;
        IMarketRegistry.Market memory m = _readMarket(id);
        EffectivePos memory ep = _effectivePosition(account, id, p);
        int256 quoteDelta =
            SafeCast.toInt256(ep.claim) - SafeCast.toInt256(ep.debt) + _pendingFundingOf(account, p, id, m);
        uint256 px = _tryPrice(m.oracle);
        if (px > 0) quoteDelta += _computeUnrealizedPnL(p, px);
        if (quoteDelta == 0) return 0;
        if (!_quoteOracleLive(m.quoteToken)) revert QuoteOracleUnavailable();
        (,, uint256 quotePx) = _quoteParams(m.quoteToken);
        uint256 absDelta = uint256(quoteDelta > 0 ? quoteDelta : -quoteDelta);
        uint256 usdDelta = Calculations.mulDiv(absDelta, quotePx, 1e18);
        delta = quoteDelta > 0 ? SafeCast.toInt256(usdDelta) : -SafeCast.toInt256(usdDelta);
    }

    /// @notice Ends a position's liquidation penalty episode if it is no longer liquidatable.
    /// @dev Delegatecall target of ClearingHouse.endPenaltyEpisode (self-call only, checked there) and
    ///      of ClearingHouse's own episode end (`addMargin`; `depositMargin` does not call
    ///      `endPenaltyEpisode` directly and instead ends episodes via `_settleAccountFunding` ->
    ///      `ClearingHouseFunding._endPenaltyEpisodeIfOpen`); see _endPenaltyEpisode.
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
    ///      Outside a quote-token wipe-out (which advances `_wipeoutState[q].epoch` and invalidates
    ///      prior-epoch owed shares even while open), a position that stays open never has its share
    ///      forgiven: what the room or the collection leaves stays owed on the position, out of free
    ///      collateral, for its next episode end. The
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
    ///      A position that closes to zero (`size == 0`) ends its episode with the close and never
    ///      keeps a share (a flip leaves `size != 0`, so any uncollected owed share survives onto the
    ///      flipped position on `marketId`):
    ///      - a voluntary close of the whole position (`kind` 3, ClearingHouseLogic._applyTrade, run
    ///        after the trade has realized its PnL, released its margin and left the active markets)
    ///        while the account still holds another open position on the quote token must collect the
    ///        share in full (or up to 1 raw unit less after a socialized loss, when `_vaultIndex < 1e27`,
    ///        due to share-index rounding), or it reverts with PenaltyShareNotCovered; this holds during
    ///        that sibling's index outage too (nothing can be collected past an unmeasurable loss, so the
    ///        close reverts). The test is on the units actually collected, not on an estimate, so
    ///        (beyond that 1-unit sub-RAY tolerance) no quote price, haircut, socialization or sibling
    ///        state the owner picks can make the close collect less. On an underbacked account the
    ///        margin the close released backs the other positions first, so the close can revert
    ///        although the balance holds the share's units; depositing or closing the other positions
    ///        first lets it through. Top-ups, deposits, and liquidations are never blocked by it,
    ///        whereas outside an active wipe-out a reduction at a loss (or one with a trade fee not
    ///        covered by realized profit) reverts when the account's quote balance does not exceed the
    ///        owed penalty share (or cannot cover the loss/fee above the owed share); the close goes
    ///        through once the balance pays the share (or once the account's other positions on the
    ///        quote token are closed);
    ///      - a voluntary close of the account's last open position on the quote token collects
    ///        what the whole remaining balance pays (no margin is reserved on it and no other share
    ///        is owed in it, so every unit counts at its face, without a quote price) and forgives
    ///        only what the balance does not hold: no other position's state enters the amount;
    ///      - a liquidation that closes the position pays what the room allows and forgives the
    ///        rest, also during a same-quote sibling's index outage (no room: nothing is paid). The
    ///        moment is chosen by a whitelisted keeper (note that a whitelisted liquidator can
    ///        self-liquidate its own position or act via a second wallet); this is the outage trade-off.
    ///      Outside a quote-token wipe-out (which invalidates prior-epoch owed shares), an open
    ///      position keeps its share.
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
        address q = m.quoteToken == address(0) ? _quoteOf(marketId) : m.quoteToken;
        uint256 booked = _owedOf(account, marketId, q);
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
        if (m.quoteToken == address(0)) m = _readMarket(marketId);
        uint256 units;
        // A voluntary close beside another open position on the quote token must pay the share in
        // full (or up to 1 raw unit less when `_vaultIndex < 1e27`, checked on what is collected,
        // below); only the account's last such position may have what its whole balance cannot pay
        // forgiven.
        bool mustPay = kind == 3 && m.feeRouter != address(0) && _hasOpenOnQuote(account, m.quoteToken);
        if (m.feeRouter != address(0)) {
            if (!room.known) room = _lossRoom(account, m.quoteToken);
            if (room.need != type(uint256).max && (_quoteOracleLive(m.quoteToken) || (kind == 3 && !mustPay))) {
                units = owed;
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
        bool keep = !closing && m.feeRouter != address(0);
        if (keep && units == 0) return;
        if (booked != 0) _setOwed(account, marketId, m.quoteToken, 0);
        uint256 drop = _routeLiqPenalty(account, marketId, units, room.need, m);
        if (keep && drop < owed) _setOwed(account, marketId, m.quoteToken, owed - drop);
        if (
            mustPay && drop < owed
                && (owed - drop > 1 || _vaultIndex(m.quoteToken) >= 1e27)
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
            lossX18 += _effectivePosition(account, id, p).debt;
            if (p.size == 0) continue;
            IMarketRegistry.Market memory mk = _readMarket(id);
            uint256 px = _tryPrice(mk.oracle);
            if (px == 0) {
                r.need = type(uint256).max;
                return r;
            }
            // A position settled at this timestamp in this transaction (as every sibling is by a
            // liquidation's own settlement) has nothing pending.
            if (!_settledNow(account, id)) {
                int256 pending = _pendingFundingOf(account, p, id, mk);
                if (pending < 0) lossX18 += uint256(-pending);
            }
            IClearingHouse.MarketRiskParams storage rp = marketRiskParams[id];
            uint256 d = _subFloor(rp.mmrBps, rp.liquidationPenaltyBps);
            px = p.size > 0
                ? Calculations.mulDiv(px, BPS_DENOMINATOR - d, BPS_DENOMINATOR)
                : Calculations.mulDivRoundingUp(px, BPS_DENOMINATOR + d, BPS_DENOMINATOR);
            int256 u = _computeUnrealizedPnL(p, px);
            if (u < 0) lossX18 += uint256(-u);
        }
        r.need = _pnlToQuoteUnits(lossX18, quoteToken, true);
    }

    function _releaseReserved(
        address account,
        address quoteToken,
        uint256 balance,
        uint256 reserveUnits,
        bytes32 skipMarket
    ) internal {
        uint256 target = balance > reserveUnits ? _quoteValueX18(quoteToken, balance - reserveUnits) : 0;
        for (uint256 pass = 0; pass < 3; pass++) {
            uint256 reserved = _reservedMarginForToken(account, quoteToken);
            if (reserved <= target) break;
            uint256 value = _quoteValueX18(quoteToken, balance);
            if (value == 0) break;
            uint256 needMargin = reserved - target;
            uint256 backed = value < reserved ? value : reserved;
            uint256 x = Calculations.mulDivRoundingUp(needMargin, backed, reserved);
            if (x > value) x = value;
            uint256 keepUnits = _unitsWorth(quoteToken, _subFloor(value, x));
            uint256 reqUnits = balance > keepUnits ? balance - keepUnits + pass : pass;
            if (reqUnits > balance) reqUnits = balance;
            if (reqUnits == 0) reqUnits = 1;
            uint256 drawn = _drawSurplusMargin(account, quoteToken, reqUnits, balance, skipMarket);
            if (drawn == 0 && _reservedMarginForToken(account, quoteToken) == reserved) break;
        }
    }

    /// @dev Attempt to seize quote collateral up to `amount` for a recipient, capped at the balance
    ///      above `need` + `keepUnits` token units (read from the same balance; `keepUnits` are the
    ///      penalty share units the account still owes elsewhere, which stay in the balance until
    ///      paid). Returns `(seized, drop)`: the tokens transferred to `recipient` and the payer's
    ///      actual vault balance decrease (`drop >= seized` under share rounding). Free collateral
    ///      beyond `keepUnits` pays first, then surplus margin, within the same cap.
    function _collectQuote(
        address account,
        address recipient,
        address quoteToken,
        uint256 amount,
        uint256 keepUnits,
        uint256 need,
        bytes32 skipMarket
    ) internal returns (uint256 seized, uint256 drop) {
        uint256 balance = _vaultBalance(account, quoteToken);
        uint256 cap = _subFloor(balance, need);
        cap = _subFloor(cap, keepUnits);
        uint256 want = amount < cap ? amount : cap;
        if (want == 0) return (0, 0);
        uint256 free = _freeUnitsAbove(balance, quoteToken, _reservedMarginForToken(account, quoteToken));
        uint256 avail = _subFloor(free, keepUnits);
        seized = want <= avail ? want : avail;
        uint256 room = cap;
        if (seized < want) {
            if (keepUnits == 0) {
                seized += _drawSurplusMargin(account, quoteToken, want - seized, balance - seized, skipMarket);
                if (seized < room) room = seized;
            } else {
                _releaseReserved(account, quoteToken, balance, want + keepUnits, skipMarket);
                free = _freeUnitsAbove(balance, quoteToken, _reservedMarginForToken(account, quoteToken));
                avail = _subFloor(free, keepUnits);
                seized = want <= avail ? want : avail;
                if (avail < room) room = avail;
            }
        } else if (avail < room) {
            room = avail;
        }
        if (seized > 0) {
            if (room < seized) room = seized;
            (seized, drop) = _fitDebit(account, quoteToken, seized, room);
            if (seized > 0) ICollateralVault(vault).seize(account, recipient, quoteToken, seized);
        }
    }

    /// @dev Token units of the account's balance in `quoteToken` above the fewest units still worth
    ///      the margin reserved on it (_unitsWorth): what can leave while the
    ///      balance, as the margin, withdrawal and health checks value it, keeps backing every margin.
    ///      An empty balance has none, without reading the quote price.
    function _freeUnits(address account, address quoteToken) internal view returns (uint256) {
        return _freeUnitsAbove(
            _vaultBalance(account, quoteToken),
            quoteToken,
            _reservedMarginForToken(account, quoteToken)
        );
    }

    /// @dev _freeUnits of a balance of `balance` units with `reserved` margin on it.
    function _freeUnitsAbove(uint256 balance, address quoteToken, uint256 reserved) internal view returns (uint256) {
        if (balance == 0) return 0;
        return _subFloor(balance, _unitsWorth(quoteToken, reserved));
    }

    /// @dev _freeUnits less `keepUnits` (owed penalty share units), floored at zero.
    function _unowedFreeUnits(address account, address quoteToken, uint256 keepUnits) internal view returns (uint256) {
        uint256 free = _freeUnits(account, quoteToken);
        return _subFloor(free, keepUnits);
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
    ) internal returns (uint256 drop) {
        if (penaltyInQuoteDecimals == 0) return 0;

        uint256 shBefore = _vaultShares(m.feeRouter, m.quoteToken);
        uint256 balBefore = _vaultBalance(m.feeRouter, m.quoteToken);
        uint256 seized;
        (seized, drop) = _collectQuote(
            account,
            m.feeRouter,
            m.quoteToken,
            penaltyInQuoteDecimals,
            _owedUnits(account, m.quoteToken, marketId),
            need,
            marketId
        );
        if (seized > 0) _pushOrBook(m.feeRouter, m.quoteToken, shBefore, balBefore, true);
    }

    /// @notice Transfers up to `amount` of `quoteToken` into the vault to cover an unfunded wipe-out
    ///         hole or recognized custody deficit while `wipedOut` is active.
    /// @dev Delegatecall target of ClearingHouse.coverWipeoutHole (which holds the reentrancy guard).
    function coverWipeoutHole(address quoteToken, uint256 amount) external returns (uint256 applied) {
        if (amount == 0) revert AmountZero();
        ICollateralVault cv = ICollateralVault(vault);
        if (!_wipedOut(quoteToken)) revert AmountZero();
        int256 rawHole = _wipeoutState[quoteToken].hole;
        uint256 hole = rawHole > 0 ? uint256(rawHole) : 0;
        bytes32[] memory ids = _marketIds(quoteToken);
        uint256 claims = cv.totalBalances(quoteToken);
        bool anyOI;
        for (uint256 i = 0; i < ids.length; i++) {
            claims += fundingPot[ids[i]] + fundingSurplus[ids[i]];
            if (totalLongOI[ids[i]] != 0 || totalShortOI[ids[i]] != 0) anyOI = true;
        }
        uint256 held = _recognizedCustody(quoteToken);
        uint256 deficit = _subFloor(claims, held);
        uint256 needed = anyOI ? deficit + hole : deficit;
        if (needed == 0) revert AmountZero();
        uint256 take = amount < needed ? amount : needed;
        uint256 beforeBal = cv.totalOf(quoteToken);
        _safeTransferFrom(quoteToken, msg.sender, vault, take);
        uint256 afterBal = cv.totalOf(quoteToken);
        uint256 received = _subFloor(afterBal, beforeBal);
        if (received == 0) revert AmountZero();
        cv.recordIn(quoteToken, received);
        uint256 holeDrop = anyOI ? _subFloor(received, deficit) : 0;
        if (holeDrop > hole) holeDrop = hole;
        applied = received;
        uint256 remaining = hole - holeDrop;
        if (holeDrop != 0) {
            _wipeoutState[quoteToken].hole = int128(int256(remaining));
            IClearingHouse.ShortfallStats storage st = shortfallStats[quoteToken];
            uint256 absorb = holeDrop < st.uncovered ? holeDrop : st.uncovered;
            st.uncovered -= absorb;
            st.socialized += absorb;
        }
        emit IClearingHouse.WipeoutHoleCovered(quoteToken, msg.sender, applied, remaining);
    }
}
