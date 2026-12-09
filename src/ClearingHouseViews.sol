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
    error MarketNotActive();
    error InsufficientMargin();
    error WouldBeLiquidatable();
    error MarginBelowPenalty();
    error MarginTopUpLocked();
    error ExceedsMarginTopUp();

    event FundingSurplusSwept(bytes32 indexed marketId, address indexed insuranceFund, uint256 amount);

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
        // The liquidation fill bound is index * (1 -/+ (mmr - penalty)): the gap must stay below 100%
        // for the long-side floor price to be positive (liquidationFill divides by it).
        if (!(mmrBps < BPS_DENOMINATOR + liquidationPenaltyBps)) revert InvalidLiquidationPriceBand();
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
        public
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
    ///      cannot be settled now (quote or own index oracle down), nothing is replayed: `margin` is
    ///      the backed margin plus pending funding (a credit counted only up to the market's pot, net
    ///      of the holding fee) minus carried debt, and debt is left only if the position carries
    ///      debt that cannot be settled.
    ///      Otherwise replays settleAccountFunding over the account's markets on the same quote token,
    ///      in the same order and with the same rules (ClearingHouseLogic._settleFundingInternal),
    ///      leaving out the markets whose index oracle cannot be read, which the settlement skips
    ///      (finding 61). For each market, the set-off with its pot: what the pot owes the position
    ///      (pending credit plus claim) less what it owes the pot (pending debit and carried debt,
    ///      net of the surplus share). A net credit is paid only up to the market's pot, the surplus
    ///      share first, and adds the tokens to the balance and their value to that market's margin;
    ///      a surplus share the payment does not cover, or a net debit plus the surplus share, is
    ///      paid up to the backed part of the paying market's margin plus the free collateral value
    ///      net of the protocol penalty shares still owed on the quote token (_unowedBacking), the
    ///      rest staying as debt. Then that market's holding fee, as a separate debit under the same
    ///      rules (finding 26). Then markets left in debt are retried. Pending funding, surplus and
    ///      the holding fee are read from the vAMMs' current indices.
    function settledMargin(address account, bytes32 marketId) public view returns (uint256 debtLeft, int256 margin) {
        FundingReplay memory r;
        {
            IClearingHouse.PositionView storage pos = positions[account][marketId];
            IMarketRegistry.Market memory own = IMarketRegistry(marketRegistry).getMarket(marketId);
            (int256 targetFunding, uint256 targetFee) = _pendingFundingAndFee(account, marketId, own);
            r.quote = own.quoteToken;
            r.bal = ICollateralVault(vault).balanceOf(account, r.quote);
            r.reserved = _reservedMarginForToken(account, r.quote);
            // The account's only position, with nothing to settle: the stored margin stands.
            if (
                targetFee == 0 && targetFunding == int256(pos.fundingDebt) && pos.fundingDebtSurplus == 0
                    && fundingClaims[account][marketId] == 0 && _pendingSurplus(account, marketId, own.vamm) == 0
                    && _userActiveMarkets[account].length <= 1
            ) {
                return (0, int256(_backedMargin(r, pos.margin)));
            }
            // Funding is not settled while the quote oracle or the position's own index oracle is
            // down: the carried debt stays as it is. A pending credit counts only up to the pot.
            if (!_quoteOracleLive(r.quote) || !_indexReadable(own.oracle)) {
                if (targetFunding > 0) {
                    uint256 potX18 = Calculations.mulDiv(
                        fundingPot[marketId], 1e18, ICollateralVault(vault).getConfig(r.quote).baseUnit
                    );
                    if (uint256(targetFunding) > potX18) targetFunding = int256(potX18);
                }
                return (
                    targetFee == 0 && targetFunding - int256(pos.fundingDebt) >= 0 ? 0 : pos.fundingDebt,
                    int256(_backedMargin(r, pos.margin)) + targetFunding - int256(targetFee) - int256(pos.fundingDebt)
                );
            }
        }

        bytes32[] memory markets = _userActiveMarkets[account];
        uint256 n = markets.length;
        r.margin = new uint256[](n);
        r.baseUnit = ICollateralVault(vault).getConfig(r.quote).baseUnit;
        // The balance is replayed as the vault keeps it, in shares at the loss index
        // (_replayVaultMove), so every debit and credit rounds as CollateralVault's does.
        r.idx = ICollateralVault(vault).lossIndex(r.quote);
        r.sh = ICollateralVault(vault).sharesOf(account, r.quote);
        // Owed protocol penalty shares are kept out of every debit, as in ClearingHouseLogic._chargeFunding
        // (_unowedBacking): they are not free collateral that can pay funding.
        r.owed = _owedPenaltyShares(account, r.quote, marketId);
        // Debt each market carries after the first pass: its unpaid funding plus its unpaid holding fee.
        uint256[] memory debt = new uint256[](n);
        bool[] memory sameQuote = new bool[](n);
        IMarketRegistry.Market[] memory mks = new IMarketRegistry.Market[](n);
        uint256 target;
        for (uint256 i = 0; i < n; i++) {
            IMarketRegistry.Market memory mk = IMarketRegistry(marketRegistry).getMarket(markets[i]);
            mks[i] = mk;
            // A market whose index cannot be read is skipped by the settlement (finding 61): its margin
            // stays in the reserved total, and neither its debt is paid nor its credit applied.
            if (mk.quoteToken != r.quote || !_indexReadable(mk.oracle)) continue;
            sameQuote[i] = true;
            r.margin[i] = positions[account][markets[i]].margin;
            if (markets[i] == marketId) target = i;
        }
        for (uint256 i = 0; i < n; i++) {
            if (!sameQuote[i]) continue;
            IClearingHouse.PositionView storage p = positions[account][markets[i]];
            (int256 funding, uint256 fee) = _pendingFundingAndFee(account, markets[i], mks[i]);
            uint256 newSurplus = _pendingSurplus(account, markets[i], mks[i].vamm);
            uint256 surplus = newSurplus + p.fundingDebtSurplus;
            int256 x = funding + int256(newSurplus) + int256(fundingClaims[account][markets[i]])
                - int256(p.fundingDebt) + int256(p.fundingDebtSurplus);
            if (x > 0) {
                surplus = _replayPotPayment(r, i, uint256(x), surplus, fundingPot[markets[i]]);
                if (surplus != 0) debt[i] = _replayDebit(r, i, surplus);
            } else if (uint256(-x) + surplus != 0) {
                debt[i] = _replayDebit(r, i, uint256(-x) + surplus);
            }
            if (fee != 0) debt[i] += _replayDebit(r, i, fee);
        }
        // The retry of the markets left in debt.
        for (uint256 i = 0; i < n; i++) {
            if (debt[i] != 0) debt[i] = _replayDebit(r, i, debt[i]);
        }
        debtLeft = debt[target];
        margin = int256(_backedMargin(r, r.margin[target])) - int256(debt[target]);
    }

    /// @dev Replays ClearingHouseLogic._payFromPot of `dueX18` against market `i` with pot `pot`:
    ///      returns the surplus share the payment leaves uncovered.
    function _replayPotPayment(FundingReplay memory r, uint256 i, uint256 dueX18, uint256 surplusX18, uint256 pot)
        internal
        view
        returns (uint256)
    {
        uint256 paid = Calculations.mulDiv(dueX18, r.baseUnit, 1e18);
        if (paid > pot) paid = pot;
        if (paid == 0) return surplusX18;
        uint256 paidX18 = Calculations.mulDiv(paid, 1e18, r.baseUnit);
        uint256 toSurplusX18 = paidX18 < surplusX18 ? paidX18 : surplusX18;
        uint256 toSurplus = Calculations.mulDivRoundingUp(toSurplusX18, r.baseUnit, 1e18);
        uint256 credit = toSurplus < paid ? paid - toSurplus : 0;
        if (credit != 0) {
            uint256 v = _creditValueX18(r.quote, credit);
            _replayVaultMove(r, credit, true);
            r.margin[i] += v;
            r.reserved += v;
        }
        return surplusX18 - toSurplusX18;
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
        uint256 owed;
        uint256[] margin;
    }

    /// @dev Pending funding of a position without the holding fee, and the holding fee: the two
    ///      debits ClearingHouseLogic._settleFundingInternal charges separately. _pendingFunding folds
    ///      the fee into the funding. `m` is the market's registry entry.
    function _pendingFundingAndFee(address account, bytes32 marketId, IMarketRegistry.Market memory m)
        internal
        view
        returns (int256 funding, uint256 fee)
    {
        IClearingHouse.PositionView storage p = positions[account][marketId];
        if (p.size == 0) return (0, 0);
        funding = _pendingFundingRaw(p, m.vamm);
        fee = _holdingFeeDue(p, m.oracle, _holdingFeeIndex(marketId, m.vamm));
    }

    /// @dev Replays ClearingHouseLogic._chargeFunding of `debit` against market `i` (repeated while a
    ///      capped debit still pays) and returns the part left unpaid.
    function _replayDebit(FundingReplay memory r, uint256 i, uint256 debit) internal view returns (uint256) {
        uint256 balanceValue = r.bal == 0 ? 0 : _quoteValueX18(r.quote, r.bal);
        uint256 value = balanceValue;
        if (value > r.reserved) value -= r.owed < value - r.reserved ? r.owed : value - r.reserved;
        // Below the reserved margin each margin is backed only in the ratio value / reserved.
        uint256 cap = value >= r.reserved
            ? r.margin[i] + (value - r.reserved)
            : Calculations.mulDiv(r.margin[i], value, r.reserved);
        // Mirrors ClearingHouseLogic._chargeFunding: the value cap is spent as tokens at the
        // balance's own rate, and the debit is paid in tokens at par. The margin is cut by the
        // nominal margin the balance drop used (ClearingHouseLogic._unitsToMargin, on the balance
        // before the debit), or wholly when the cap bounds the debit. The cap bounds the drop, which
        // share rounding can make a unit larger than the debit (Calculations.fitDebit).
        uint256 capUnits = balanceValue == 0 ? 0 : Calculations.mulDiv(cap, r.bal, balanceValue);
        uint256 units = Calculations.mulDivRoundingUp(debit, r.baseUnit, 1e18);
        (uint256 paid, uint256 drop) = Calculations.fitDebit(r.sh, r.idx, units, capUnits);
        uint256 paidX18 = debit;
        uint256 cut = r.margin[i];
        if (paid < units) {
            paidX18 = Calculations.mulDiv(paid, 1e18, r.baseUnit);
        } else {
            cut = Calculations.mulDivRoundingUp(drop, value < r.reserved ? r.reserved : balanceValue, r.bal);
        }
        if (paid == 0) cut = 0;
        _replayVaultMove(r, paid, false);
        if (cut > r.margin[i]) cut = r.margin[i];
        r.margin[i] -= cut;
        r.reserved = r.reserved > cut ? r.reserved - cut : 0;
        // A capped debit that paid something is charged again on the backing it left.
        if (paid != 0 && paid < units) return _replayDebit(r, i, debit - paidX18);
        return debit - paidX18;
    }

    /// @notice Reverts while liquidations of positions on `quoteToken` wait for traders to top up:
    ///         until LIQUIDATION_REACTION_WINDOW after the vault oracle's post-restart sequencer grace
    ///         period ends (sequencerGraceEndsAt), and after the round that made the token's price
    ///         readable again after it was stale (priceResumedAt). addMargin and depositMargin cannot
    ///         value collateral while the quote price is unreadable, so they need that time first.
    /// @dev Delegatecall target of ClearingHouse.liquidate. Each time is probed with a low-level
    ///      staticcall: a failed call or short return data (an oracle without the function) reads as
    ///      0, which leaves liquidation open. A call that fails for lack of gas reverts instead.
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
        uint256 g = gasleft();
        (bool ok, bytes memory ret) = target.staticcall(data);
        if (!ok) _probeGas(g);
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
    ///      split over several calls pays no more than one done at once. Returns the keeper's share in
    ///      token units and the protocol's share in value, which it adds to the position's owed share. Free collateral (which holds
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
    ) external returns (uint256 notional, uint256 penalty, uint256 keeperUnits, uint256 routeX18) {
        notional = Calculations.mulDivRoundingUp(filled, riskPrice, 1e18);
        IClearingHouse.MarketRiskParams storage rp = marketRiskParams[marketId];
        penalty = Calculations.mulDivRoundingUp(notional, rp.liquidationPenaltyBps, BPS_DENOMINATOR);
        IClearingHouse.PositionView storage position = positions[account][marketId];
        uint256 charged = position.liquidationPenaltyCharged;
        if (rp.penaltyCap > 0) {
            uint256 left = rp.penaltyCap > charged ? rp.penaltyCap - charged : 0;
            if (penalty > left) penalty = left;
        }
        position.liquidationPenaltyCharged = charged + penalty;
        // The capped penalty is converted to token units once, as the growth of the episode's running
        // total in units, so the calls of an episode sum to the units of its (capped) total. Those
        // units are then divided between the keeper and the protocol.
        uint256 units =
            _notionalToQuoteUnits(charged + penalty, quoteToken) - _notionalToQuoteUnits(charged, quoteToken);
        keeperUnits = units;
        if (IMarketRegistry(marketRegistry).getMarket(marketId).feeRouter != address(0)) {
            keeperUnits = units - units / 2;
            // Booked in value, rounded down, so collecting it later (rounded up) takes no more than
            // the units allocated here.
            ICollateralVault.CollateralConfig memory cfg = ICollateralVault(vault).getConfig(quoteToken);
            routeX18 = Calculations.mulDiv(
                units / 2, IOracle(ICollateralVault(vault).oracle()).getPrice(cfg.oracleSymbol), cfg.baseUnit
            );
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
                if (penalty > freeValue) _reduceMargin(account, position, penalty - freeValue);
            }
        }
        // The protocol's share stays owed until the episode ends (ClearingHouse._endPenaltyEpisode), so
        // while size stays open the account's collateral first covers the loss of the later calls.
        position.liquidationPenaltyOwed += routeX18;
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

    // Trade and margin steps moved from ClearingHouse and ClearingHouseLogic for size.

    /// @notice Fills an openPosition trade on the vAMM; ClearingHouse then applies it with applyTrade.
    /// @dev Delegatecall target of ClearingHouse.openPosition. A flip (an opposite-side trade larger
    ///      than the position) is filled as two swaps, the closing size first and then the rest, so
    ///      the closed position is realized at the closing swap's price and the new position entered
    ///      at the opening swap's price, as closePosition followed by openPosition would. The caller's
    ///      amountLimit applies to the summed quote (scaled to the filled size if a reserve floor
    ///      clamps a leg); if the closing swap is clamped, the opening one is skipped.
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
        if (adds || uint256(size) <= absS0) {
            (baseDelta, quoteDelta, avgPriceX18) = _swap(vamm, isLong, size, amountLimit);
        } else {
            (baseDelta, quoteDelta,) = _swap(vamm, isLong, uint128(absS0), 0);
            closeQuote = uint256(quoteDelta >= 0 ? quoteDelta : -quoteDelta);
            if (uint256(baseDelta >= 0 ? baseDelta : -baseDelta) == absS0) {
                (int256 b2, int256 q2,) = _swap(vamm, isLong, size - uint128(absS0), 0);
                baseDelta += b2;
                quoteDelta += q2;
            }
            uint256 filled = uint256(baseDelta >= 0 ? baseDelta : -baseDelta);
            uint256 totalQuote = uint256(quoteDelta >= 0 ? quoteDelta : -quoteDelta);
            if (amountLimit != 0) {
                // Same rule as the vAMM: a total for `size`, scaled to the filled size.
                require(
                    isLong
                        ? totalQuote <= Calculations.mulDiv(amountLimit, filled, size)
                        : totalQuote >= Calculations.mulDivRoundingUp(amountLimit, filled, size),
                    "slippage"
                );
            }
            avgPriceX18 = Calculations.mulDiv(totalQuote, 1e18, filled);
        }
    }

    function _swap(IVAMM vamm, bool isLong, uint128 size, uint256 limit)
        internal
        returns (int256, int256, uint256)
    {
        return isLong ? vamm.buyBase(size, limit) : vamm.sellBase(size, limit);
    }

    /// @notice Moves a market's booked funding surplus out of the vault to the market's insurance fund.
    /// @dev Delegatecall target of ClearingHouse.sweepFundingSurplus (which holds the reentrancy guard).
    function sweepFundingSurplus(bytes32 marketId) external {
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        if (!(m.vamm != address(0))) revert MarketNotFound();
        uint256 amount = fundingSurplus[marketId];
        if (amount == 0) revert AmountZero();
        if (m.insuranceFund == address(0)) revert ZeroAddress();
        fundingSurplus[marketId] = 0;

        // The payers' excess debits sit in the vault with no owner: they are sent straight to the
        // fund (withdrawWithin with no account, so no share balance rounds them), which books what
        // arrived (onSurplusReceived). The transfer stays within the booked amount: with a quote
        // token that takes a surcharge from the sender less is sent, and what the vault did not lose
        // stays booked as surplus.
        (uint256 received, uint256 debited) =
            ICollateralVault(vault).withdrawWithin(address(0), m.quoteToken, amount, m.insuranceFund);
        fundingSurplus[marketId] = amount - debited;
        // The fund must book all of it: one that cannot (it holds another token) is not paid.
        if (IInsuranceFund(m.insuranceFund).onSurplusReceived(received) != received) revert SurplusNotBooked();
        emit FundingSurplusSwept(marketId, m.insuranceFund, received);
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
        // Funding debt the position carries counts against the margin left.
        int256 debt = int256(position.fundingDebt);
        int256 effectiveMarginAfter = int256(marginValueAfter) + unrealizedPnL - debt;
        if (!(effectiveMarginAfter >= int256(maintenanceMargin))) revert WouldBeLiquidatable();

        if (position.size != 0) {
            // Enforce minimum margin floor: position margin must always cover the liquidation penalty
            uint256 minMargin = Calculations.mulDivRoundingUp(riskNotional, rp.liquidationPenaltyBps, BPS_DENOMINATOR);
            if (rp.penaltyCap > 0 && minMargin > rp.penaltyCap) minMargin = rp.penaltyCap;
            if (!(nominalAfter >= minMargin)) revert MarginBelowPenalty();

            // The margin left plus min(unrealized PnL at the index, 0), net of funding debt, must meet
            // the initial margin of the whole position at max(mark, index), the price and rate of an
            // open or increase. Moving the mark can only raise this requirement.
            uint256 markPrice = IVAMM(m.vamm).getMarkPrice();
            uint256 imrPrice = markPrice > riskPrice ? markPrice : riskPrice;
            uint256 requiredMargin = Calculations.mulDiv(
                Calculations.mulDiv(absSize, imrPrice, 1e18), rp.imrBps, BPS_DENOMINATOR
            );
            int256 imrEquity = int256(marginValueAfter) + (unrealizedPnL < 0 ? unrealizedPnL : int256(0)) - debt;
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

    /// @notice Size and quote limit a liquidation trades: `size`, or the largest size whose average fill
    ///         stays inside the fill bound (_maxLiquidationBase) when `size` reaches it, with
    ///         `amountLimit` scaled to the capped size so it keeps the same average price.
    /// @dev Delegatecall target of ClearingHouse.liquidate, before the trade. Reverts if the mark is
    ///      outside the market's band around the index (_checkLiquidationMark) or nothing can be filled.
    function liquidationFill(bytes32 marketId, bool closingLong, uint128 size, uint256 amountLimit, uint256 riskPrice)
        external
        view
        returns (uint128 tradeSize, uint256 limit, bool capped)
    {
        IVAMM vamm = IVAMM(IMarketRegistry(marketRegistry).getMarket(marketId).vamm);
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

    /// @dev Effective liquidation price band of a market (ClearingHouse.liquidationPriceBandBps).
    function _bandBps(bytes32 marketId) internal view returns (uint256) {
        uint256 band = _liquidationPriceBandBps[marketId];
        if (band == 0) band = DEFAULT_LIQUIDATION_PRICE_BAND_BPS;
        IClearingHouse.MarketRiskParams storage rp = marketRiskParams[marketId];
        uint256 maxBand = rp.mmrBps > rp.liquidationPenaltyBps ? rp.mmrBps - rp.liquidationPenaltyBps : 0;
        return band < maxBand ? band : maxBand;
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
        }
        totalBadDebt += socialized + uncovered;
        emit IClearingHouse.ShortfallCovered(
            marketId, account, units, fromInsurance, fromSurplus, socialized, uncovered, toPot
        );
    }

    /// @notice Bounds and locks a depositMargin top-up of `valueX18` already added to the position.
    /// @dev Delegatecall target of ClearingHouse.depositMargin. The position's equity after the top-up
    ///      (margin as funding settlement leaves it, plus min(unrealized PnL at the index, 0)) may not
    ///      exceed its initial margin at the index. The index is used alone: the vAMM mark can be
    ///      pushed up for one block by a second account, which would enlarge the shortfall of every
    ///      holder and let them deposit past the vault's pause and caps. The amount is then added to
    ///      the position's MarginLock, which every later reduction of the position scales down with
    ///      its size (ClearingHouseLogic._applyTrade).
    function lockMarginTopUp(address account, bytes32 marketId, uint256 valueX18) external {
        IClearingHouse.PositionView storage position = positions[account][marketId];
        uint256 riskPrice = _getRiskPrice(IMarketRegistry(marketRegistry).getMarket(marketId));
        (, int256 equityAfter) = settledMargin(account, marketId);
        int256 unrealizedPnL = _computeUnrealizedPnL(position, riskPrice);
        if (unrealizedPnL < 0) equityAfter += unrealizedPnL;
        uint256 absSize = uint256(position.size > 0 ? position.size : -position.size);
        uint256 imrMargin = Calculations.mulDiv(
            Calculations.mulDiv(absSize, riskPrice, 1e18), marketRiskParams[marketId].imrBps, BPS_DENOMINATOR
        );
        if (equityAfter > int256(imrMargin)) revert ExceedsMarginTopUp();
        IClearingHouse.MarginLock storage lock = marginLocks[account][marketId];
        lock.amount += valueX18;
        lock.size = absSize;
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
        uint256 tradeFees = pendingTradeFees[fromRouter][token];
        uint256 liqPenalties = pendingLiqPenalties[fromRouter][token];
        if (tradeFees + liqPenalties == 0) revert AmountZero();
        delete pendingTradeFees[fromRouter][token];
        delete pendingLiqPenalties[fromRouter][token];
        // A socialized shortfall may have cut the router's balance below what is booked: only what is
        // left moves, and the rest of the booking is dropped.
        {
            uint256 live = ICollateralVault(vault).balanceOf(fromRouter, token);
            if (tradeFees + liqPenalties > live) {
                if (tradeFees > live) tradeFees = live;
                liqPenalties = live - tradeFees;
            }
        }
        pendingTradeFees[toRouter][token] += tradeFees;
        pendingLiqPenalties[toRouter][token] += liqPenalties;
        if (tradeFees + liqPenalties != 0) ICollateralVault(vault).seize(fromRouter, toRouter, token, tradeFees + liqPenalties);
        emit IClearingHouse.PendingFeesRerouted(fromRouter, toRouter, token, tradeFees, liqPenalties);
    }
}
