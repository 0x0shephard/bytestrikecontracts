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
    /// @dev Delegatecall target of ClearingHouse._checkReduction, for a close that skips another
    ///      position of the account that no keeper can liquidate yet: neither a mark pushed by a
    ///      second account nor the trade's own price impact may move the collateral that the
    ///      liquidation will draw on out through the fill. The band is
    ///      ClearingHouse.liquidationPriceBandBps; a fill better than the index is never refused.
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

    /// @notice Plans ClearingHouse.settleDebtFromPosition: the part of `account`'s position in
    ///         `marketId` that moves to the backstop account at the index to clear its liquidation debt.
    /// @dev Called after both accounts' funding was settled and the account's free balance was
    ///      collected. Moving `size` of the position at the index realizes that share of its profit
    ///      at the index and releases that share of its margin; `size` is the smallest whose two
    ///      shares cover the debt left plus whatever the account's balance is short of its reserved
    ///      margin, rounded up (two token units are added for the rounding of the credit). It is the
    ///      whole position when that is not enough, or when the remainder would be under the
    ///      market's minimum size. `quote` is the size at the index, rounded against the account
    ///      (down for a long, up for a short). `firstLeg` is the part of `size` that closes an opposite
    ///      position of the backstop, when that position is smaller than `size`; else `size`.
    ///      Reverts if the market is not active, the index cannot be read, no backstop is set or it
    ///      is the account, owes debt itself or has a liquidatable position, the account owes
    ///      nothing or has a liquidatable position on the token, or the position has no profit at
    ///      the index.
    function debtSettlement(address account, bytes32 marketId)
        external
        view
        returns (address backstop, bool isLong, uint256 size, uint256 quote, uint256 firstLeg, uint256 priceX18)
    {
        if (!IMarketRegistry(marketRegistry).isActive(marketId)) revert MarketNotActive();
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        address token = m.quoteToken;
        backstop = backstopAccount;
        {
            IClearingHouse.LiquidationDebt storage own = liquidationDebts[backstop][token];
            if (
                backstop == address(0) || backstop == account || own.insurance != 0 || own.penalty != 0
                    || hasLiquidatable(backstop, token, bytes32(0), 0) != 0
            ) revert InvalidBackstop();
        }
        IClearingHouse.LiquidationDebt storage d = liquidationDebts[account][token];
        uint256 debt = d.insurance + d.penalty;
        if (debt == 0) revert NoLiquidationDebt();
        if (hasLiquidatable(account, token, bytes32(0), 0) != 0) revert HasLiquidatablePosition();

        IClearingHouse.PositionView storage position = positions[account][marketId];
        priceX18 = _getRiskPrice(m);
        int256 pnl = _computeUnrealizedPnL(position, priceX18);
        if (pnl <= 0) revert NoProfitAtIndex();
        isLong = position.size > 0;
        uint256 absSize = uint256(isLong ? position.size : -position.size);

        // value the account must gain: the debt, and what its balance is short of its reserved margin
        uint256 need = _quoteValueX18(token, debt + 2) + _reservedMarginForToken(account, token)
            + _owedPenaltyShares(account, token, bytes32(0));
        uint256 value = _quoteValueX18(token, ICollateralVault(vault).balanceOf(account, token));
        need = need > value ? need - value : 0;
        // value the whole position gives: its profit as credited, and its margin
        uint256 gives = position.margin
            + _creditValueX18(
                token, Calculations.mulDiv(uint256(pnl), ICollateralVault(vault).getConfig(token).baseUnit, 1e18)
            );
        size = gives == 0 ? absSize : Calculations.mulDivRoundingUp(need, absSize, gives);
        if (size >= absSize || absSize - size < marketRiskParams[marketId].minPositionSize) size = absSize;
        quote = isLong
            ? Calculations.mulDiv(size, priceX18, 1e18)
            : Calculations.mulDivRoundingUp(size, priceX18, 1e18);

        firstLeg = size;
        int256 held = positions[backstop][marketId].size;
        if (held != 0 && (held > 0) != isLong) {
            uint256 absHeld = uint256(held > 0 ? held : -held);
            if (absHeld < size) firstLeg = absHeld;
        }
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
    function settledMargin(address account, bytes32 marketId) public view returns (bool debtLeft, int256 margin) {
        FundingReplay memory r;
        {
            IClearingHouse.PositionView storage pos = positions[account][marketId];
            (int256 targetFunding, uint256 targetFee) = _pendingFundingAndFee(account, marketId);
            IMarketRegistry.Market memory own = IMarketRegistry(marketRegistry).getMarket(marketId);
            r.quote = own.quoteToken;
            r.bal = ICollateralVault(vault).balanceOf(account, r.quote);
            r.reserved = _reservedMarginForToken(account, r.quote);
            bool noDebit = targetFee == 0 && targetFunding - int256(pos.fundingDebt) >= 0;
            // The account's only position, with nothing to settle: the stored margin stands.
            if (
                targetFee == 0 && targetFunding == int256(pos.fundingDebt)
                    && _userActiveMarkets[account].length <= 1
            ) {
                return (false, int256(_backedMargin(r, pos.margin)));
            }
            // Funding is not settled while the quote oracle or the position's own index oracle is
            // down: the carried debt stays as it is. A pending credit is replayed like a debit, since
            // the settlement books it at its haircut value, not at par.
            if (!_quoteOracleLive(r.quote) || !_indexReadable(own.oracle)) {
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
    ///      While the account owes liquidation debt on the market's quote token it may only reduce:
    ///      an open, an increase or a flip reverts (LiquidationDebtOutstanding), since the margin a
    ///      flip keeps would carry a realized profit past the debt into a new position. The fill of
    ///      a reduction that leaves debt is refused by the caller (ClearingHouse._checkReduction).
    ///      Returns the trade deltas, the closing swap quote of a flip (else 0) and the average price.
    function fillOpen(address account, bytes32 marketId, bool isLong, uint128 size, uint256 amountLimit)
        external
        returns (int256 baseDelta, int256 quoteDelta, uint256 closeQuote, uint256 avgPriceX18)
    {
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        IVAMM vamm = IVAMM(m.vamm);
        int256 s0 = positions[account][marketId].size;
        uint256 absS0 = uint256(s0 >= 0 ? s0 : -s0);
        // Whether the account still owes liquidation debt on the quote token after its free balance
        // was collected (ClearingHouse._recoup, before this call).
        bool owes;
        {
            IClearingHouse.LiquidationDebt storage d = liquidationDebts[account][m.quoteToken];
            owes = d.insurance != 0 || d.penalty != 0;
        }
        bool adds = s0 == 0 || (s0 > 0) == isLong;
        if (owes) {
            if (adds || uint256(size) > absS0) revert LiquidationDebtOutstanding();
        }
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

        // The payers' excess debits sit in the vault with no owner: book them to the clearing house
        // and withdraw them straight to the fund, which books what arrived (onSurplusReceived). The
        // withdrawal stays within the booked amount: with a quote token that takes a surcharge from
        // the sender less is sent, and what the vault did not debit stays booked as surplus.
        ICollateralVault(vault).settlePnL(address(this), m.quoteToken, int256(amount));
        (uint256 received, uint256 debited) =
            ICollateralVault(vault).withdrawWithin(address(this), m.quoteToken, amount, m.insuranceFund);
        fundingSurplus[marketId] = amount - debited;
        if (debited < amount) {
            ICollateralVault(vault).settlePnL(address(this), m.quoteToken, -int256(amount - debited));
        }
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

    /// @notice Collects what a liquidated account owes on `quoteToken` (IClearingHouse.LiquidationDebt)
    ///         from its free balance: the share of the balance whose value exceeds the margin reserved
    ///         on the token plus the protocol penalty shares its open episodes still owe.
    /// @dev Delegatecall target of ClearingHouse._recoup, after the account's funding was settled.
    ///      Reserved margin is never touched, and nothing is taken while a position of the account on
    ///      the token is liquidatable, so a top-up first supports the live positions. The debt is kept
    ///      per recipient (IClearingHouse.OwedLiquidationDebt): the insurance fund that made an advance
    ///      and the fee router owed a penalty share, as the liquidated market had them when the debt
    ///      arose. Each unit recovered goes to its recipient, not to the fund or router the market has
    ///      now. The advances are repaid first, oldest recipient first, then the penalty shares, which
    ///      come off totalBadDebt, where they were recorded. The units only move inside the vault, to
    ///      the recipient's balance, and are booked for sweepRecoveredAdvances (a fund) or sweepFees
    ///      (a router), so a recipient that cannot be paid never blocks the account's own call.
    function recoupLiquidationDebt(address account, address quoteToken) external {
        uint256 free = _recoupableUnits(account, quoteToken);
        IClearingHouse.LiquidationDebt storage total = liquidationDebts[account][quoteToken];
        address[] storage owing = liquidationDebtRecipients[account][quoteToken];
        uint256 n = owing.length;
        for (uint256 pass = 0; pass < 2; pass++) {
            for (uint256 i = 0; i < n && free != 0; i++) {
                address to = owing[i];
                IClearingHouse.OwedLiquidationDebt storage d = liquidationDebtsOwedTo[account][to];
                uint256 units = pass == 0 ? d.insurance : d.penalty;
                if (units > free) units = free;
                if (units == 0) continue;
                free -= units;
                if (pass == 0) {
                    d.insurance -= units;
                    total.insurance -= units;
                    recoveredAdvances[to][quoteToken] += units;
                    emit IClearingHouse.LiquidationDebtRecouped(account, quoteToken, to, units, 0);
                } else {
                    d.penalty -= units;
                    total.penalty -= units;
                    totalBadDebt -= units < totalBadDebt ? units : totalBadDebt;
                    pendingLiqPenalties[to][quoteToken] += units;
                    emit IClearingHouse.LiquidationDebtRecouped(account, quoteToken, to, 0, units);
                }
                ICollateralVault(vault).seize(account, to, quoteToken, units);
            }
        }
        // The recipients repaid in full leave the list; the rest keep their order.
        uint256 kept;
        for (uint256 i = 0; i < n; i++) {
            address to = owing[i];
            IClearingHouse.OwedLiquidationDebt storage d = liquidationDebtsOwedTo[account][to];
            if (d.insurance != 0 || d.penalty != 0) owing[kept++] = to;
        }
        for (; n > kept; n--) owing.pop();
    }

    /// @dev Token units of the account's balance that are free to repay a liquidation debt: all of it
    ///      when nothing is reserved on the token, else the share whose value exceeds the reserved
    ///      margin plus the owed penalty shares, and nothing while a position is liquidatable.
    function _recoupableUnits(address account, address quoteToken) internal view returns (uint256 free) {
        free = ICollateralVault(vault).balanceOf(account, quoteToken);
        if (free == 0) return 0;
        uint256 reserved =
            _reservedMarginForToken(account, quoteToken) + _owedPenaltyShares(account, quoteToken, bytes32(0));
        if (reserved == 0) return free;
        if (hasLiquidatable(account, quoteToken, bytes32(0), 1) == 1) return 0;
        uint256 value = _quoteValueX18(quoteToken, free);
        return value > reserved ? Calculations.mulDiv(free, value - reserved, value) : 0;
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
        pendingTradeFees[toRouter][token] += tradeFees;
        pendingLiqPenalties[toRouter][token] += liqPenalties;
        ICollateralVault(vault).seize(fromRouter, toRouter, token, tradeFees + liqPenalties);
        emit IClearingHouse.PendingFeesRerouted(fromRouter, toRouter, token, tradeFees, liqPenalties);
    }
}
