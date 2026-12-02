// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IClearingHouse} from "./Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "./Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "./Interfaces/IMarketRegistry.sol";
import {IVAMM} from "./Interfaces/IVAMM.sol";
import {IOracle} from "./Interfaces/IOracle.sol";
import {Calculations} from "./Libraries/Calculations.sol";
import {ClearingHouseLogicBase} from "./ClearingHouseLogicBase.sol";

/// @notice ClearingHouse views moved out of ClearingHouseLogic for contract size.
/// @dev Deployed by ClearingHouseLogic's constructor and reached through its fallback, i.e. always by
///      delegatecall in ClearingHouse's storage context.
contract ClearingHouseViews is ClearingHouseLogicBase {
    /// @dev Mirrors ClearingHouse.DEFAULT_LIQUIDATION_PRICE_BAND_BPS and MIN_LIQUIDATION_BAND_BPS.
    uint256 internal constant DEFAULT_LIQUIDATION_PRICE_BAND_BPS = 500;
    uint256 internal constant MIN_LIQUIDATION_BAND_BPS = 100;
    /// @dev Mirrors ClearingHouse.LIQUIDATION_REACTION_WINDOW.
    uint256 internal constant LIQUIDATION_REACTION_WINDOW = 30 minutes;

    error IMRBelowMMR();
    error MMRZero();
    error MinExceedsMax();
    error InvalidLiquidationPriceBand();
    error InvalidOpenInterestCaps();
    error LiquidationReactionWindow();
    error LiquidationPriceOutOfBand(uint256 markPriceX18, uint256 indexPriceX18);

    // Admin setters, moved from ClearingHouse for size (ClearingHouse checks onlyAdmin and forwards).

    /// @notice Sets the risk parameters for a market. Delegatecall target of ClearingHouse.setRiskParams.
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
        if (!(imrBps >= mmrBps)) revert IMRBelowMMR();
        if (!(mmrBps > 0)) revert MMRZero();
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
    /// @dev Delegatecall target of ClearingHouse.setOpenInterestCaps. Lowering a cap below current OI
    ///      never traps positions: closes, pure reductions and liquidations are never capped. Above the
    ///      gross cap, a trade is accepted only if it moves the vAMM mark toward the index without
    ///      crossing it, so a pushed premium can always be traded back (see checkOpenInterestCaps).
    /// @param maxGrossOI Cap on long OI + short OI, in base units (1e18).
    /// @param maxNetOI Cap on |long OI - short OI|, in base units (1e18). Limits new one-sided exposure only;
    ///        closes can still leave net OI above it. Requires a non-zero maxGrossOI.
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
    /// @dev Delegatecall target of ClearingHouse.setLiquidationPriceBand.
    /// @param bandBps Band in bps; at least MIN_LIQUIDATION_BAND_BPS, and bandBps + liquidationPenaltyBps
    ///        must not exceed mmrBps, so the market's risk parameters must be set first.
    function setLiquidationPriceBand(bytes32 marketId, uint256 bandBps) external {
        if (!(IMarketRegistry(marketRegistry).getMarket(marketId).vamm != address(0))) revert MarketNotFound();
        IClearingHouse.MarketRiskParams storage rp = marketRiskParams[marketId];
        if (bandBps != 0 && (bandBps < MIN_LIQUIDATION_BAND_BPS || bandBps + rp.liquidationPenaltyBps > rp.mmrBps)) {
            revert InvalidLiquidationPriceBand();
        }
        _liquidationPriceBandBps[marketId] = bandBps;
        emit IClearingHouse.LiquidationPriceBandSet(marketId, bandBps);
    }

    /// @notice 1 if a position of the account on `quoteToken`, other than the one in `skip`, is
    ///         liquidatable (ClearingHouse.isLiquidatable); otherwise 2 if `mode` skipped a position,
    ///         else 0.
    /// @dev Delegatecall target of ClearingHouse._hasLiquidatable. Mode 0 (withdraw, openPosition)
    ///      reads every position and reverts if an index cannot be read. Mode 1 (addMargin) skips a
    ///      position whose index cannot be read; mode 2 (closePosition) also skips a liquidatable
    ///      position on a paused market. No keeper can liquidate a skipped position until its index or
    ///      market is back, so it does not block the call.
    function hasLiquidatable(address account, address quoteToken, bytes32 skip, uint256 mode)
        external
        view
        returns (uint256 result)
    {
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i = 0; i < markets.length; i++) {
            if (markets[i] == skip) continue;
            IMarketRegistry.Market memory mk = IMarketRegistry(marketRegistry).getMarket(markets[i]);
            if (mk.quoteToken != quoteToken) continue;
            if (mode != 0 && !_indexReadable(mk.oracle)) {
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
    /// @dev Delegatecall target of ClearingHouse.closePosition while it skips another position of the
    ///      account that no keeper can liquidate yet, so a mark pushed by a second account cannot move
    ///      the collateral that liquidation will draw on out through the close. The band is
    ///      ClearingHouse.liquidationPriceBandBps.
    function checkCloseFill(bytes32 marketId, bool closingLong, int256 baseDelta, int256 quoteDelta) external view {
        uint256 absBase = uint256(baseDelta >= 0 ? baseDelta : -baseDelta);
        if (absBase == 0) return;
        uint256 fillX18 = Calculations.mulDiv(uint256(quoteDelta >= 0 ? quoteDelta : -quoteDelta), 1e18, absBase);
        uint256 indexX18 = _getRiskPrice(IMarketRegistry(marketRegistry).getMarket(marketId));
        uint256 band = _liquidationPriceBandBps[marketId];
        if (band == 0) band = DEFAULT_LIQUIDATION_PRICE_BAND_BPS;
        IClearingHouse.MarketRiskParams storage rp = marketRiskParams[marketId];
        uint256 maxBand = rp.mmrBps > rp.liquidationPenaltyBps ? rp.mmrBps - rp.liquidationPenaltyBps : 0;
        if (band > maxBand) band = maxBand;
        if (
            closingLong
                ? fillX18 < Calculations.mulDiv(indexX18, BPS_DENOMINATOR - band, BPS_DENOMINATOR)
                : fillX18 > Calculations.mulDiv(indexX18, BPS_DENOMINATOR + band, BPS_DENOMINATOR)
        ) revert LiquidationPriceOutOfBand(fillX18, indexX18);
    }

    function _indexReadable(address indexOracle) internal view returns (bool) {
        if (indexOracle == address(0)) return false;
        try IOracle(indexOracle).getPrice() returns (uint256 price) {
            return price > 0;
        } catch {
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

    /// @notice The position's margin as funding settlement would leave it, and whether settlement would
    ///         leave it carrying funding debt.
    /// @dev View behind ClearingHouse._marginState and _isLiquidatable (reached through
    ///      ClearingHouse.delegateView). `margin` is the margin valued at the backing collateral
    ///      (margin * value / reserved when the quote balance is worth less than the reserved margin),
    ///      minus the funding debt left (finding 59): a pending debit above the margin is paid from
    ///      the free collateral first, as ClearingHouseLogic._chargeFunding pays it.
    ///      When the position has no pending debit and no holding fee due, or its funding cannot be
    ///      settled now (quote or own index oracle down), nothing is replayed: `margin` is the backed
    ///      margin plus pending funding (net of the holding fee) minus carried debt, and debt is left
    ///      only if the position carries debt that cannot be settled.
    ///      Otherwise replays settleAccountFunding over the account's markets on the same quote token,
    ///      in the same order and with the same rules, leaving out the markets whose index oracle
    ///      cannot be read, which the settlement skips (finding 61). For each market, its funding net
    ///      of carried debt: a credit adds its tokens to the balance and their value to that market's
    ///      margin; a debit is paid up to the backed part of the paying market's margin plus the free
    ///      collateral value net of the protocol penalty shares still owed on the quote token
    ///      (_unowedBacking) and the balance (cutting paid * reserved / value of nominal margin when
    ///      the balance is worth less than the reserve), the rest staying as debt. Then that market's
    ///      holding fee, as a separate debit under the same rules (finding 26). Then markets left in
    ///      debt are retried. Each debit is paid at par but lowers the balance value by less when a
    ///      token is worth less than par as margin, so the debits are replayed one by one as the
    ///      settlement charges them. Pending funding and the holding fee are read from the vAMMs'
    ///      current indices.
    function settledMargin(address account, bytes32 marketId) external view returns (bool debtLeft, int256 margin) {
        FundingReplay memory r;
        {
            IClearingHouse.PositionView storage pos = positions[account][marketId];
            (int256 targetFunding, uint256 targetFee) = _pendingFundingAndFee(account, marketId);
            IMarketRegistry.Market memory own = IMarketRegistry(marketRegistry).getMarket(marketId);
            r.quote = own.quoteToken;
            r.bal = ICollateralVault(vault).balanceOf(account, r.quote);
            r.reserved = _reservedMarginForToken(account, r.quote);
            bool noDebit = targetFee == 0 && targetFunding - int256(pos.fundingDebt) >= 0;
            // Funding is not settled while the quote oracle or the position's own index oracle is
            // down: the carried debt stays as it is.
            if (noDebit || !_quoteOracleLive(r.quote) || !_indexReadable(own.oracle)) {
                return (
                    !noDebit && pos.fundingDebt != 0,
                    int256(_backedMargin(r, pos.margin)) + targetFunding - int256(targetFee) - int256(pos.fundingDebt)
                );
            }
        }

        bytes32[] memory markets = _userActiveMarkets[account];
        uint256 n = markets.length;
        int256[] memory net = new int256[](n);
        uint256[] memory fee = new uint256[](n);
        r.margin = new uint256[](n);
        bool[] memory sameQuote = new bool[](n);
        uint256 target;
        for (uint256 i = 0; i < n; i++) {
            IMarketRegistry.Market memory mk = IMarketRegistry(marketRegistry).getMarket(markets[i]);
            // A market whose index cannot be read is skipped by the settlement (finding 61): its margin
            // stays in the reserved total, and neither its debt is paid nor its credit applied.
            if (mk.quoteToken != r.quote || !_indexReadable(mk.oracle)) continue;
            sameQuote[i] = true;
            IClearingHouse.PositionView storage p = positions[account][markets[i]];
            (int256 funding, uint256 f) = _pendingFundingAndFee(account, markets[i]);
            net[i] = funding - int256(p.fundingDebt);
            fee[i] = f;
            r.margin[i] = p.margin;
            if (markets[i] == marketId) target = i;
        }

        r.baseUnit = ICollateralVault(vault).getConfig(r.quote).baseUnit;
        // Owed protocol penalty shares are kept out of every debit, as in ClearingHouseLogic._chargeFunding
        // (_unowedBacking): they are not free collateral that can pay funding.
        r.owed = _owedPenaltyShares(account, r.quote, marketId);
        // Debt each market carries after the first pass: its unpaid funding plus its unpaid holding fee.
        uint256[] memory debt = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            if (!sameQuote[i]) continue;
            int256 x = net[i];
            if (x > 0) {
                uint256 units = Calculations.mulDiv(uint256(x), r.baseUnit, 1e18);
                uint256 v = _creditValueX18(r.quote, units);
                r.bal += units;
                r.margin[i] += v;
                r.reserved += v;
            } else if (x < 0) {
                debt[i] = _replayDebit(r, i, uint256(-x));
            }
            if (fee[i] != 0) debt[i] += _replayDebit(r, i, fee[i]);
        }
        // The retry of the markets left in debt.
        for (uint256 i = 0; i < n; i++) {
            if (debt[i] != 0) debt[i] = _replayDebit(r, i, debt[i]);
        }
        debtLeft = debt[target] != 0;
        margin = int256(_backedMargin(r, r.margin[target])) - int256(debt[target]);
    }

    /// @dev Part of `nominal` margin the quote balance backs: all of it, or nominal * value / reserved
    ///      when the balance is worth less than the reserved margin.
    function _backedMargin(FundingReplay memory r, uint256 nominal) internal view returns (uint256) {
        if (r.reserved == 0) return nominal;
        uint256 value = r.bal == 0 ? 0 : _quoteValueX18(r.quote, r.bal);
        return value < r.reserved ? Calculations.mulDiv(nominal, value, r.reserved) : nominal;
    }

    /// @dev State of the funding settlement settledMargin replays.
    struct FundingReplay {
        address quote;
        uint256 bal;
        uint256 reserved;
        uint256 baseUnit;
        uint256 owed;
        uint256[] margin;
    }

    /// @dev Pending funding of a position without the holding fee, and the holding fee: the two
    ///      debits ClearingHouseLogic._settleFundingInternal charges separately. _pendingFunding folds
    ///      the fee into the funding.
    function _pendingFundingAndFee(address account, bytes32 marketId)
        internal
        view
        returns (int256 funding, uint256 fee)
    {
        IClearingHouse.PositionView storage p = positions[account][marketId];
        if (p.size == 0) return (0, 0);
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        fee = _holdingFeeDue(p, m.oracle, _holdingFeeIndex(marketId, m.vamm));
        funding = _pendingFunding(account, marketId) + int256(fee);
    }

    /// @dev Replays ClearingHouseLogic._chargeFunding of `debit` against market `i` and returns the
    ///      part left unpaid.
    function _replayDebit(FundingReplay memory r, uint256 i, uint256 debit) internal view returns (uint256) {
        uint256 value = r.bal == 0 ? 0 : _quoteValueX18(r.quote, r.bal);
        if (value > r.reserved) value -= r.owed < value - r.reserved ? r.owed : value - r.reserved;
        // Below the reserved margin each margin is backed only in the ratio value / reserved.
        uint256 cap = value >= r.reserved
            ? r.margin[i] + (value - r.reserved)
            : Calculations.mulDiv(r.margin[i], value, r.reserved);
        uint256 paidX18 = debit < cap ? debit : cap;
        uint256 units = Calculations.mulDivRoundingUp(paidX18, r.baseUnit, 1e18);
        if (units > r.bal) {
            units = r.bal;
            paidX18 = Calculations.mulDiv(r.bal, 1e18, r.baseUnit);
        }
        r.bal -= units;
        uint256 cut = paidX18 == 0 || value >= r.reserved
            ? paidX18
            : Calculations.mulDivRoundingUp(paidX18, r.reserved, value);
        if (cut > r.margin[i]) cut = r.margin[i];
        r.margin[i] -= cut;
        r.reserved = r.reserved > cut ? r.reserved - cut : 0;
        return debit - paidX18;
    }

    /// @notice Reverts while liquidations of positions on `quoteToken` wait for traders to top up:
    ///         until LIQUIDATION_REACTION_WINDOW after the vault oracle's post-restart sequencer grace
    ///         period ends (sequencerGraceEndsAt), and after the round that made the token's price
    ///         readable again after it was stale (priceResumedAt). addMargin and depositMargin cannot
    ///         value collateral while the quote price is unreadable, so they need that time first.
    /// @dev Delegatecall target of ClearingHouse.liquidate. Each time is probed with a low-level
    ///      staticcall: a failed call or short return data (an oracle without the function) reads as
    ///      0, which leaves liquidation open.
    function checkLiquidationWindow(address quoteToken) external view {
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
        (bool ok, bytes memory ret) = target.staticcall(data);
        return ok && ret.length >= 32 ? abi.decode(ret, (uint256)) : 0;
    }

    // Liquidation penalty steps, moved from ClearingHouseLogic for size (reached through its fallback).

    /// @notice Takes up to `need` token units of surplus margin from the account's positions in
    ///         `quoteToken` (except `skipMarket`) into free collateral; see _drawSurplusMargin.
    /// @dev Delegatecall target of ClearingHouse._collectQuote.
    function drawSurplusMargin(address account, address quoteToken, uint256 need, uint256 balanceLeft, bytes32 skipMarket)
        external
        returns (uint256)
    {
        return _drawSurplusMargin(account, quoteToken, need, balanceLeft, skipMarket);
    }

    /// @notice Makes a liquidation penalty of `penalty` (1e18 quote value) collectable from the account.
    /// @dev Delegatecall target of ClearingHouse.liquidate, after the trade. The penalty is charged on
    ///      the filled size at the pre-trade risk price, and the penalties of one liquidatable episode
    ///      are capped at penaltyCap in total (PositionView.liquidationPenaltyCharged), so a liquidation
    ///      split over several calls pays no more than one done at once. Free collateral (which holds
    ///      the closed slice's released margin) pays first, except the protocol shares earlier calls
    ///      of the account's episodes left owed, which stay there until those episodes end. What it cannot cover is drawn from surplus
    ///      margin on the account's other positions, and only the rest is cut from the margin of the
    ///      liquidated position's remaining size, so a partial liquidation's remainder keeps its margin
    ///      whenever the account holds surplus elsewhere.
    function chargeLiquidationPenalty(
        address account,
        bytes32 marketId,
        address quoteToken,
        uint256 filled,
        uint256 riskPrice
    ) external returns (uint256 notional, uint256 penalty) {
        notional = Calculations.mulDivRoundingUp(filled, riskPrice, 1e18);
        IClearingHouse.MarketRiskParams storage rp = marketRiskParams[marketId];
        penalty = Calculations.mulDivRoundingUp(notional, rp.liquidationPenaltyBps, BPS_DENOMINATOR);
        IClearingHouse.PositionView storage position = positions[account][marketId];
        if (rp.penaltyCap > 0) {
            uint256 charged = position.liquidationPenaltyCharged;
            uint256 left = rp.penaltyCap > charged ? rp.penaltyCap - charged : 0;
            if (penalty > left) penalty = left;
            position.liquidationPenaltyCharged = charged + penalty;
        }
        // The protocol's shares earlier calls left owed stay in free collateral for the episode's end.
        uint256 freeValue = _unowedFreeValue(account, quoteToken, marketId);
        if (penalty > freeValue) {
            // The siblings' backing is measured on the whole live balance: _drawSurplusMargin applies the
            // haircut and caps the backed value at the reserved margin itself, so a balance cut to the
            // reserved margin's units first would be haircut twice and hide surplus that is there.
            _drawSurplusMargin(
                account,
                quoteToken,
                _notionalToQuoteUnits(penalty - freeValue, quoteToken),
                ICollateralVault(vault).balanceOf(account, quoteToken),
                marketId
            );
            freeValue = _unowedFreeValue(account, quoteToken, marketId);
        }
        if (penalty > freeValue) _reduceMargin(account, position, penalty - freeValue);
    }

    /// @notice Free quote value the account can spend or move into margin: the value of its balance
    ///         above the margin reserved on `quoteToken`, less the protocol penalty shares its positions
    ///         on that token still owe (PositionView.liquidationPenaltyOwed, collected when their
    ///         liquidation episode ends). Delegatecall target of ClearingHouse.addMargin.
    /// @dev `marketId`'s owed share is counted even when the position has just been closed and left
    ///      the account's active markets.
    function unowedFreeValue(address account, address quoteToken, bytes32 marketId) external view returns (uint256) {
        return _unowedFreeValue(account, quoteToken, marketId);
    }

    function _unowedFreeValue(address account, address quoteToken, bytes32 marketId) internal view returns (uint256) {
        uint256 owed = _owedPenaltyShares(account, quoteToken, marketId);
        uint256 free = _freeQuoteValue(account, quoteToken);
        return free > owed ? free - owed : 0;
    }

}
