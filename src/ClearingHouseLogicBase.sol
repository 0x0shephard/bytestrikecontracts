// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IClearingHouse} from "./Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "./Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "./Interfaces/IMarketRegistry.sol";
import {IOracle} from "./Interfaces/IOracle.sol";
import {IVAMM} from "./Interfaces/IVAMM.sol";
import {IInsuranceFund} from "./Interfaces/IInsuranceFund.sol";
import {Calculations} from "./Libraries/Calculations.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Storage layout and shared helpers of the ClearingHouse delegatecall targets
///         (ClearingHouseLogic and ClearingHouseViews).
/// @dev Storage layout MUST mirror ClearingHouse exactly (slots 11-12 are placeholders).
///      Any addition/removal of storage variables in ClearingHouse must be reflected here.
abstract contract ClearingHouseLogicBase {
    // =========================================================================
    // Storage layout — must mirror ClearingHouse exactly
    // =========================================================================

    address public vault;           // slot 0
    address public marketRegistry;  // slot 1
    mapping(address => bool) public whitelistedLiquidators; // slot 2
    mapping(address => mapping(bytes32 => IClearingHouse.PositionView)) internal positions; // slot 3
    mapping(address => uint256) internal _totalReservedMargin; // slot 4
    mapping(bytes32 => IClearingHouse.MarketRiskParams) internal marketRiskParams; // slot 5
    mapping(address => bytes32[]) internal _userActiveMarkets; // slot 6
    mapping(address => mapping(bytes32 => bool)) internal _isMarketActive; // slot 7
    uint256 internal totalBadDebt; // slot 8
    mapping(bytes32 => uint256) internal totalLongOI; // slot 9
    mapping(bytes32 => uint256) internal totalShortOI; // slot 10
    // Slots 11-12 are set by ClearingHouse only; they are held here so the slots after them line up.
    address private _slot11AllowlistManager; // slot 11
    bool private _slot11AllowlistEnforced; // slot 11 (packed)
    mapping(address => bool) private _slot12AllowedTraders; // slot 12
    mapping(bytes32 => IClearingHouse.OpenInterestCaps) internal openInterestCaps; // slot 13 (read by checkOpenInterestCaps)
    mapping(bytes32 => uint256) internal _liquidationPriceBandBps; // slot 14 (set by ClearingHouseViews.setLiquidationPriceBand)
    mapping(bytes32 => uint256) internal fundingSurplus; // slot 15
    mapping(address => mapping(address => uint256)) internal pendingTradeFees; // slot 16
    mapping(address => mapping(address => uint256)) internal pendingLiqPenalties; // slot 17
    mapping(bytes32 => IClearingHouse.HoldingFee) internal holdingFees; // slot 18
    mapping(bytes32 => uint256) internal holdingFeeLiveSecondsAt; // slot 19
    mapping(address => mapping(address => IClearingHouse.LiquidationDebt)) internal liquidationDebts; // slot 20

    mapping(address => mapping(bytes32 => IClearingHouse.MarginLock)) internal marginLocks; // slot 21
    mapping(address => mapping(address => IClearingHouse.OwedLiquidationDebt)) internal liquidationDebtsOwedTo; // slot 22
    mapping(address => mapping(address => address[])) internal liquidationDebtRecipients; // slot 23
    mapping(address => mapping(address => uint256)) internal recoveredAdvances; // slot 24
    address internal backstopAccount; // slot 25
    mapping(address => mapping(bytes32 => IClearingHouse.FundingAdvance)) internal fundingAdvances; // slot 26

    /// @dev `closeQuote` values of ClearingHouseLogic.applyTrade that mark the legs of a transfer of
    ///      a position between two accounts at the index (ClearingHouseSettlement.settleDebt). No swap
    ///      took place, so no trade fee is charged, and no such leg flips a position. OFF_CURVE is the
    ///      giving account's reduction. OFF_CURVE_TAKER is a leg of the receiving (backstop) account:
    ///      it reserves initial margin at the index alone, so a pushed mark cannot raise it, and tops
    ///      the position up to initial margin from the account's free collateral instead of reverting.
    uint256 internal constant OFF_CURVE = type(uint256).max;
    uint256 internal constant OFF_CURVE_TAKER = type(uint256).max - 1;

    uint256 internal constant BPS_DENOMINATOR = 10_000;

    // =========================================================================
    // Errors — must match ClearingHouse custom errors exactly
    // =========================================================================

    error OracleNotSet();
    error OracleProbeOutOfGas();
    error OraclePriceZero();
    error MarketNotFound();
    error QuoteTokenValuationUnavailable();
    error QuoteOracleUnavailable();
    error InsufficientQuoteCollateral();
    error InsufficientQuoteForFee();
    error IMRBreach();
    error ImmediatelyLiquidatable();
    error AmountZero();
    error ZeroAddress();
    error ExceedsMaxGrossOI();
    error ExceedsMaxNetOI();
    error InvalidHoldingFeeRate();
    error BackingRatioLowered();
    error LiquidationDebtOutstanding();
    error SurplusNotBooked();
    error InvalidFeeRoute();
    error InvalidBackstop();
    error NoLiquidationDebt();
    error NoProfitAtIndex();
    error HasLiquidatablePosition();

    // =========================================================================
    // Shared helpers
    // =========================================================================

    /// @dev Adds to what a liquidated account owes on `quoteToken` (IClearingHouse.LiquidationDebt) and
    ///      to the part of it owed for `marketId`, which joins the account's list of markets owed on
    ///      the token with its first unit.
    function _recordLiquidationDebt(
        address account,
        address quoteToken,
        bytes32 marketId,
        address recipient,
        uint256 insuranceUnits,
        uint256 penaltyUnits
    ) internal {
        IClearingHouse.LiquidationDebt storage d = liquidationDebts[account][quoteToken];
        d.insurance += insuranceUnits;
        d.penalty += penaltyUnits;
        d.marketId = marketId;
        IClearingHouse.OwedLiquidationDebt storage od = liquidationDebtsOwedTo[account][recipient];
        if (od.insurance == 0 && od.penalty == 0) liquidationDebtRecipients[account][quoteToken].push(recipient);
        od.insurance += insuranceUnits;
        od.penalty += penaltyUnits;
        emit IClearingHouse.LiquidationDebtRecorded(account, quoteToken, marketId, insuranceUnits, penaltyUnits);
    }

    /// @dev Pays up to `amount` quote tokens from the market's insurance fund into the vault, capped
    /// at the fund's tracked balance (what payout enforces). Returns the amount the vault received
    /// (its balance delta, net of any transfer fee); 0 if the fund
    /// is unset, holds a different token, is empty, or the payout reverts.
    function _drawInsurance(IMarketRegistry.Market memory m, uint256 amount) internal returns (uint256 paid) {
        if (m.insuranceFund == address(0)) return 0;
        IInsuranceFund fund = IInsuranceFund(m.insuranceFund);
        if (fund.quoteToken() != m.quoteToken) return 0;
        uint256 tracked = fund.totalReceived() - fund.totalPaid();
        paid = amount < tracked ? amount : tracked;
        if (paid == 0) return 0;
        // Only what the vault actually received backs the loss: a quote token with a transfer fee
        // delivers less than the payout, and the shortfall must stay in the bad debt.
        uint256 before = IERC20(m.quoteToken).balanceOf(vault);
        try fund.payout(vault, paid) {} catch {
            return 0;
        }
        uint256 received = IERC20(m.quoteToken).balanceOf(vault) - before;
        if (received < paid) paid = received;
    }

    /// @dev The market's holding fee index brought up to now at its current rate, over the funding
    ///      seconds the vAMM would have accrued by now (IVAMM.currentLiveFundingSeconds).
    function _holdingFeeIndex(bytes32 marketId, address vamm) internal view returns (uint256) {
        IClearingHouse.HoldingFee storage h = holdingFees[marketId];
        uint256 live = IVAMM(vamm).currentLiveFundingSeconds();
        uint256 at = holdingFeeLiveSecondsAt[marketId];
        return live > at ? h.cumulativeX18 + h.rateBpsPerYear * 1e14 * (live - at) / 365 days : h.cumulativeX18;
    }

    /// @dev Holding fee a position owes up to index `feeIndex`: its absolute notional at the index
    ///      times the index's growth since the position's snapshot, rounded up. 0 if the index price
    ///      cannot be read (funding settlement is then skipped as well).
    function _holdingFeeDue(IClearingHouse.PositionView storage position, address oracle, uint256 feeIndex)
        internal
        view
        returns (uint256)
    {
        if (feeIndex == position.lastHoldingFeeIndexX18 || position.size == 0) return 0;
        uint256 indexPrice;
        uint256 g = gasleft();
        try IOracle(oracle).getPrice() returns (uint256 p) {
            indexPrice = p;
        } catch {
            _probeGas(g);
            return 0;
        }
        uint256 notional = Calculations.mulDivRoundingUp(
            uint256(position.size > 0 ? position.size : -position.size), indexPrice, 1e18
        );
        return Calculations.mulDivRoundingUp(notional, feeIndex - position.lastHoldingFeeIndexX18, 1e18);
    }

    /// @dev Funding not yet settled for a position, from the vAMM's current (accrued) indices, minus
    ///      the holding fee accrued since its last settlement.
    function _pendingFunding(address account, bytes32 marketId) internal view returns (int256) {
        IClearingHouse.PositionView storage position = positions[account][marketId];
        if (position.size == 0) return 0;
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        IVAMM vamm = IVAMM(m.vamm);
        uint256 payDelta;
        uint256 receiveDelta;
        if (position.size > 0) {
            payDelta = vamm.currentCumulativeLongPayPerUnitX18() - position.lastFundingPayIndex;
            receiveDelta = vamm.currentCumulativeLongReceivePerUnitX18() - position.lastFundingReceiveIndex;
        } else {
            payDelta = vamm.currentCumulativeShortPayPerUnitX18() - position.lastFundingPayIndex;
            receiveDelta = vamm.currentCumulativeShortReceivePerUnitX18() - position.lastFundingReceiveIndex;
        }
        uint256 absSize = uint256(position.size > 0 ? position.size : -position.size);
        return (
            receiveDelta >= payDelta
                ? int256(Calculations.mulDiv(receiveDelta - payDelta, absSize, 1e18))
                : -int256(Calculations.mulDivRoundingUp(payDelta - receiveDelta, absSize, 1e18))
        ) - int256(_holdingFeeDue(position, m.oracle, _holdingFeeIndex(marketId, m.vamm)));
    }

    function _reservedMarginForToken(address account, address quoteToken) internal view returns (uint256 reserved) {
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i = 0; i < markets.length; i++) {
            IMarketRegistry.Market memory mkt = IMarketRegistry(marketRegistry).getMarket(markets[i]);
            if (mkt.quoteToken == quoteToken) {
                reserved += positions[account][markets[i]].margin;
            }
        }
    }

    /// @dev True when the vault's oracle returns a non-zero price for the quote token.
    function _quoteOracleLive(address quoteToken) internal view returns (bool) {
        ICollateralVault.CollateralConfig memory cfg = ICollateralVault(vault).getConfig(quoteToken);
        uint256 g = gasleft();
        try IOracle(ICollateralVault(vault).oracle()).getPrice(cfg.oracleSymbol) returns (uint256 priceX18) {
            return priceX18 > 0;
        } catch {
            _probeGas(g);
            return false;
        }
    }

    /// @dev Called first in the catch block of an oracle probe, with the gas left before the call. A
    ///      probe that fails because the caller gave too little gas leaves almost none of it; taking
    ///      that for an oracle outage would let a caller pick the outcome through its gas limit, so
    ///      the transaction reverts instead.
    function _probeGas(uint256 gasBefore) internal view {
        if (gasleft() < gasBefore / 2) revert OracleProbeOutOfGas();
    }

    /// @dev Value of a quote-token amount as margin: the vault's haircut oracle value, with the token
    ///      price capped at par (1e18 per whole token, before the haircut). Realized PnL and funding
    ///      are debited at par, so a token must not back more margin than it pays at that rate.
    ///      A balance the vault values at 0 while a whole token still has a value is dust and is
    ///      valued at 0; only a token that cannot be priced reverts.
    function _quoteValueX18(address quoteToken, uint256 amount) internal view returns (uint256) {
        return _parValueX18(quoteToken, amount, true);
    }

    /// @dev Value of credited tokens (realized profit or funding credit) as margin: the same par-capped
    ///      value, but a credit the vault values at zero (dust after the haircut) backs no margin
    ///      instead of reverting, so a dust credit cannot block the settlement that carries it.
    function _creditValueX18(address quoteToken, uint256 amount) internal view returns (uint256) {
        return _parValueX18(quoteToken, amount, false);
    }

    function _parValueX18(address quoteToken, uint256 amount, bool strict) private view returns (uint256) {
        if (amount == 0) return 0;
        uint256 v = ICollateralVault(vault).getTokenValueX18(quoteToken, amount);
        ICollateralVault.CollateralConfig memory cfg = ICollateralVault(vault).getConfig(quoteToken);
        if (v == 0) {
            if (strict && ICollateralVault(vault).getTokenValueX18(quoteToken, cfg.baseUnit) == 0) {
                revert QuoteTokenValuationUnavailable();
            }
            return 0;
        }
        uint256 par = Calculations.mulDiv(
            Calculations.mulDiv(1e18, amount, cfg.baseUnit), BPS_DENOMINATOR - cfg.haircutBps, BPS_DENOMINATOR
        );
        return v < par ? v : par;
    }

    function _getRiskPrice(IMarketRegistry.Market memory m) internal view returns (uint256) {
        if (!(m.oracle != address(0))) revert OracleNotSet();
        uint256 indexPrice = IOracle(m.oracle).getPrice();
        if (!(indexPrice > 0)) revert OraclePriceZero();
        return indexPrice;
    }

    // Moved from ClearingHouseLogic for size: shared by Logic and Views.

    /// @dev Value of the account's quote-token balance above the margin reserved on that token.
    function _freeQuoteValue(address account, address quoteToken) internal view returns (uint256) {
        (uint256 value, uint256 reserved) = _quoteBacking(account, quoteToken);
        return value > reserved ? value - reserved : 0;
    }

    /// @dev Protocol penalty shares the account's positions on `quoteToken` still owe
    ///      (PositionView.liquidationPenaltyOwed, collected when their liquidation episode ends).
    ///      `marketId`'s share is counted even when the position has just left the active markets.
    function _owedPenaltyShares(address account, address quoteToken, bytes32 marketId)
        internal
        view
        returns (uint256 owed)
    {
        owed = positions[account][marketId].liquidationPenaltyOwed;
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i = 0; i < markets.length; i++) {
            if (markets[i] != marketId && IMarketRegistry(marketRegistry).getMarket(markets[i]).quoteToken == quoteToken) {
                owed += positions[account][markets[i]].liquidationPenaltyOwed;
            }
        }
    }

    /// @dev _quoteBacking with the balance value cut by the protocol penalty shares still owed on the
    ///      quote token (_owedPenaltyShares), up to the value above the reserved margin: what a voluntary
    ///      loss or a funding or holding-fee debit may spend leaves the owed shares free until their
    ///      episode ends. Below the reserved margin nothing is cut.
    function _unowedBacking(address account, address quoteToken, bytes32 marketId)
        internal
        view
        returns (uint256 value, uint256 reserved)
    {
        (value, reserved) = _quoteBacking(account, quoteToken);
        if (value > reserved) {
            uint256 owed = _owedPenaltyShares(account, quoteToken, marketId);
            value -= owed < value - reserved ? owed : value - reserved;
        }
    }

    /// @dev Value of the account's quote-token balance and the margin reserved on that token.
    function _quoteBacking(address account, address quoteToken)
        internal
        view
        returns (uint256 value, uint256 reserved)
    {
        uint256 balance = ICollateralVault(vault).balanceOf(account, quoteToken);
        value = balance == 0 ? 0 : _quoteValueX18(quoteToken, balance);
        reserved = _reservedMarginForToken(account, quoteToken);
    }

    /// @dev Lowers a position's margin and the account's reserved margin by `amount`, floored at zero.
    function _reduceMargin(address account, IClearingHouse.PositionView storage position, uint256 amount) internal {
        uint256 cut = amount < position.margin ? amount : position.margin;
        position.margin -= cut;
        _totalReservedMargin[account] = _totalReservedMargin[account] > cut ? _totalReservedMargin[account] - cut : 0;
    }

    function _notionalToQuoteUnits(uint256 notionalX18, address quoteToken) internal view returns (uint256) {
        if (notionalX18 == 0) return 0;
        ICollateralVault.CollateralConfig memory cfg = ICollateralVault(vault).getConfig(quoteToken);
        uint256 priceX18 = IOracle(ICollateralVault(vault).oracle()).getPrice(cfg.oracleSymbol);
        if (!(priceX18 > 0)) revert QuoteOracleUnavailable();
        return Calculations.mulDivRoundingUp(notionalX18, cfg.baseUnit, priceX18);
    }

    function _computeUnrealizedPnL(IClearingHouse.PositionView storage position, uint256 priceX18) internal view returns (int256) {
        int256 size = position.size;
        uint256 entryPrice = position.entryPriceX18;
        if (priceX18 == 0 || size == 0 || entryPrice == 0) {
            return 0;
        }

        uint256 absSize = uint256(size > 0 ? size : -size);
        if (size > 0) {
            return (int256(priceX18) - int256(entryPrice)) * int256(absSize) / 1e18;
        } else {
            return (int256(entryPrice) - int256(priceX18)) * int256(absSize) / 1e18;
        }
    }

    /// @dev Takes up to `need` token units from margin the account's open positions in `quoteToken` hold
    ///      above both their maintenance requirement (equity net of funding debt and of pending funding
    ///      owed) and their liquidation penalty floor, lowering those margins so reserved margin stays
    ///      backed by the balance. A market whose index cannot be read keeps its margin instead of
    ///      reverting the liquidation.
    ///      `skipMarket` (the market being liquidated, or 0) is never drawn from.
    function _drawSurplusMargin(
        address account,
        address quoteToken,
        uint256 need,
        uint256 balanceLeft,
        bytes32 skipMarket
    ) internal returns (uint256 drawn) {
        if (balanceLeft == 0) return 0;
        if (need > balanceLeft) need = balanceLeft;
        uint256 reserved = _reservedMarginForToken(account, quoteToken);
        if (reserved == 0) return 0;
        uint256 valueX18 = _quoteValueX18(quoteToken, balanceLeft);
        // A dust balance worth nothing backs no margin, so there is no value to draw.
        if (valueX18 == 0) return 0;
        // A balance worth less than the reserved margin backs each margin only in that ratio.
        uint256 backedX18 = valueX18 < reserved ? valueX18 : reserved;
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i = 0; i < markets.length && drawn < need; i++) {
            IMarketRegistry.Market memory mkt = IMarketRegistry(marketRegistry).getMarket(markets[i]);
            if (markets[i] == skipMarket || mkt.quoteToken != quoteToken || mkt.oracle == address(0)) continue;
            IClearingHouse.PositionView storage p = positions[account][markets[i]];
            if (p.size == 0 || p.margin == 0) continue;
            uint256 riskPrice;
            uint256 g = gasleft();
            try IOracle(mkt.oracle).getPrice() returns (uint256 price) {
                riskPrice = price;
            } catch {
                _probeGas(g);
                continue;
            }
            if (riskPrice == 0) continue;
            IClearingHouse.MarketRiskParams storage rp = marketRiskParams[markets[i]];
            uint256 notional = Calculations.mulDivRoundingUp(uint256(p.size > 0 ? p.size : -p.size), riskPrice, 1e18);
            uint256 penaltyFloor = Calculations.mulDivRoundingUp(notional, rp.liquidationPenaltyBps, BPS_DENOMINATOR);
            if (rp.penaltyCap > 0 && penaltyFloor > rp.penaltyCap) penaltyFloor = rp.penaltyCap;
            if (p.margin <= penaltyFloor) continue;
            uint256 mm = Calculations.mulDivRoundingUp(notional, rp.mmrBps, BPS_DENOMINATOR);
            uint256 backedMargin = Calculations.mulDiv(p.margin, backedX18, reserved);
            int256 equity = int256(backedMargin) + _computeUnrealizedPnL(p, riskPrice) - int256(p.fundingDebt);
            // Funding it still owes (unsettled, e.g. flushed when its market was paused) is charged at its
            // next settlement, so it is not surplus either; pending credits are not counted.
            {
                int256 pending = _pendingFunding(account, markets[i]);
                if (pending < 0) equity += pending;
            }
            if (equity <= int256(mm)) continue;
            // Value that can leave: above maintenance, within the backed margin, and leaving the
            // position at least its penalty floor (taken in nominal margin below).
            uint256 x = uint256(equity - int256(mm));
            if (x > backedMargin) x = backedMargin;
            uint256 wantX18 = Calculations.mulDivRoundingUp(need - drawn, valueX18, balanceLeft);
            uint256 units;
            if (x >= wantX18) {
                x = wantX18;
                units = need - drawn;
            } else {
                units = Calculations.mulDiv(x, balanceLeft, valueX18);
            }
            uint256 take = Calculations.mulDivRoundingUp(x, reserved, backedX18);
            uint256 maxTake = p.margin - penaltyFloor;
            if (take > maxTake) {
                // Scale the draw down to what the penalty floor allows.
                units = Calculations.mulDiv(units, maxTake, take);
                take = maxTake;
            }
            p.margin -= take;
            _totalReservedMargin[account] = _totalReservedMargin[account] >= take ? _totalReservedMargin[account] - take : 0;
            drawn += units;
        }
    }

}
