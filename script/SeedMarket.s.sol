// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {IVAMM} from "../src/Interfaces/IVAMM.sol";
import {IOracle} from "../src/Interfaces/IOracle.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";
import {SafeOiCaps} from "./SafeOiCaps.sol";
import {SeedLimits} from "./SeedLimits.sol";

/// @title SeedMarket
/// @notice Seeds a newly registered market with a minimal paired long+short position and extra margin
///         on both legs, sizing dynamically against `[minPositionSize, maxPositionSize]` and live OI
///         cap headroom and computing conservative post-fill collateral per leg.
///
/// @dev Required environment variables:
///      SEED_LONG_PK     — Seed long wallet private key
///      SEED_SHORT_PK    — Seed short wallet private key
///
/// @dev Required configuration (update constants below before running):
///      CLEARING_HOUSE   — ClearingHouse proxy address
///      COLLATERAL_VAULT — CollateralVault address (non-proxy contract)
///      USDC             — Quote token (USDC) address
///      MARKET_ID        — keccak256 market identifier
///
/// Usage:
///      forge script script/SeedMarket.s.sol --rpc-url $RPC_URL --account <admin-keystore> --sender <admin> --broadcast
contract SeedMarket is Script {

    // =========== Configure before running ===========

    address constant CLEARING_HOUSE   = address(0); // TODO: set proxy address
    address constant COLLATERAL_VAULT = address(0); // TODO: set CollateralVault address (non-proxy)
    address constant USDC             = address(0); // TODO: set USDC address
    bytes32 constant MARKET_ID        = keccak256("ETH-PERP"); // TODO: set target market

    // Default requested seed position size (automatically lifted to live `minPositionSize` and
    // bounded by live OI cap headroom).
    uint128 constant SEED_SIZE = 0.001 ether; // 1e15 base units

    // Minimum extra margin buffer added on top of opening IMR (20% of conservative notional).
    uint256 constant EXTRA_MARGIN_BPS = 2_000;

    // Deposit-only buffer (3% of conservative notional) absorbing an intermediate oracle price step
    // (up to 1.9% even at 25% IMR) between pre-broadcast computation and execution.
    uint256 internal constant DEPOSIT_BUFFER_BPS = 300;

    // ================================================

    struct SeedParams {
        address chAddr;
        address vaultAddr;
        address quoteToken;
        bytes32 marketId;
        uint128 requestedSize;
        uint256 seedLongPk;
        uint256 seedShortPk;
        bool broadcast;
    }

    function run() external {
        uint256 seedLongPk  = vm.envUint("SEED_LONG_PK");
        uint256 seedShortPk = vm.envUint("SEED_SHORT_PK");

        require(CLEARING_HOUSE   != address(0), "SeedMarket: CLEARING_HOUSE not set");
        require(COLLATERAL_VAULT != address(0), "SeedMarket: COLLATERAL_VAULT not set");
        require(USDC             != address(0), "SeedMarket: USDC not set");

        execute(
            SeedParams({
                chAddr: CLEARING_HOUSE,
                vaultAddr: COLLATERAL_VAULT,
                quoteToken: USDC,
                marketId: MARKET_ID,
                requestedSize: SEED_SIZE,
                seedLongPk: seedLongPk,
                seedShortPk: seedShortPk,
                broadcast: true
            })
        );
    }

    /// @notice Computes the conservative per-leg collateral deposit (in quote token raw units) and
    ///         extra WAD margin top-up (`addMargin`) required so BOTH the long and short legs succeed
    ///         at `seedSize`, including post-fill `markAfterLong`, directional constant-product slice
    ///         loss, a 3% deposit-only price-move buffer (`DEPOSIT_BUFFER_BPS`), separate upward
    ///         rounding of `tradeFeeWad`, and a 2 quote-unit rounding cushion.
    function computeSeedCollateral(
        ClearingHouse ch,
        address vaultAddr,
        address quoteToken,
        bytes32 marketId,
        uint128 seedSize
    ) public view returns (uint256 depositQuoteUnits, uint256 extraMarginWad) {
        address registry = ch.marketRegistry();
        address vammAddr = SeedLimits.vammOf(registry, marketId);
        (uint256 imrBps,,,,,) = ch.marketRiskParams(marketId);
        uint256 feeBps = SeedLimits.feeBpsOf(registry, marketId);
        (uint256 baseRes, uint256 quoteRes) = IVAMM(vammAddr).getReserves();
        require(baseRes > seedSize, "SeedMarket: seedSize >= baseReserve");
        uint256 indexPriceX18 = IOracle(IVAMM(vammAddr).oracle()).getPrice();

        // Exact 512-bit constant-product directional fills (zero vAMM fee; avoids baseRes * quoteRes overflow)
        uint256 quoteAfterLong = Calculations.mulDivRoundingUp(baseRes, quoteRes, baseRes - seedSize);
        uint256 quotePaidLong = quoteAfterLong - quoteRes;
        uint256 quoteAfterShort = Calculations.mulDivRoundingUp(baseRes, quoteRes, baseRes + seedSize);
        uint256 quoteRecShort = quoteRes - quoteAfterShort;

        // `refPrice = max(markAfterLong, indexPriceX18)` bounds `ClearingHouseLogic._imrPrice` (used in `_applyTrade`) for both legs.
        uint256 markAfterLong = Calculations.mulDivRoundingUp(quoteAfterLong, 1e18, baseRes - seedSize);
        uint256 refPrice = markAfterLong > indexPriceX18 ? markAfterLong : indexPriceX18;

        // Exact directional immediate slice loss against `indexNotional`
        uint256 indexNotional = Calculations.mulDivRoundingUp(seedSize, indexPriceX18, 1e18);
        uint256 longSliceLoss = quotePaidLong > indexNotional ? quotePaidLong - indexNotional : 0;
        uint256 shortSliceLoss = indexNotional > quoteRecShort ? indexNotional - quoteRecShort : 0;
        uint256 sliceLoss = longSliceLoss > shortSliceLoss ? longSliceLoss : shortSliceLoss;

        uint256 notional = Calculations.mulDivRoundingUp(seedSize, refPrice, 1e18);
        uint256 imrMargin = Calculations.mulDivRoundingUp(notional, imrBps, 10_000);
        uint256 tradeFeeWad = Calculations.mulDivRoundingUp(notional, feeBps, 10_000);

        extraMarginWad = Calculations.mulDivRoundingUp(notional, EXTRA_MARGIN_BPS, 10_000);
        uint256 priceMoveBufferWad = Calculations.mulDivRoundingUp(notional, DEPOSIT_BUFFER_BPS, 10_000);

        // Mirror ClearingHouse collateral valuation:
        // - Margin backing (`_unitsWorth`): oracle price capped at $1 par (`min(px, 1e18)`), less `haircutBps`.
        // - Trade fees (`_pnlToQuoteUnits`): converted at $1 par (`1e18`) separately from margin.
        ICollateralVault.CollateralConfig memory cfg = ICollateralVault(vaultAddr).getConfig(quoteToken);
        uint256 quotePriceX18 = IOracle(ICollateralVault(vaultAddr).oracle()).getPrice(cfg.oracleSymbol);
        require(quotePriceX18 > 0 && cfg.baseUnit > 0 && cfg.haircutBps < 10_000, "SeedMarket: invalid quote collateral config");
        uint256 effQuotePx = quotePriceX18 < 1e18 ? quotePriceX18 : 1e18;
        uint256 marginWadGross = Calculations.mulDivRoundingUp(
            imrMargin + sliceLoss + extraMarginWad + priceMoveBufferWad, 10_000, 10_000 - cfg.haircutBps
        );
        uint256 marginUnits = Calculations.mulDivRoundingUp(marginWadGross, cfg.baseUnit, effQuotePx);
        uint256 feeUnits = Calculations.mulDivRoundingUp(tradeFeeWad, cfg.baseUnit, 1e18);
        // 2 quote-unit cushion per leg absorbs discrete rounding across open + addMargin.
        depositQuoteUnits = feeUnits + marginUnits + 2;
    }

    /// @notice Executes the full seed flow (exposed for regression testing without hardcoded addresses),
    ///         reconciling deposit, open, and margin top-up independently per leg so interrupted reruns
    ///         never duplicate deposits/opens and always restore missing margin.
    function execute(SeedParams memory p)
        public
        returns (uint128 seedSize, uint256 depositQuoteUnits, uint256 extraMarginWad)
    {
        ClearingHouse ch = ClearingHouse(payable(p.chAddr));
        address seedLong = vm.addr(p.seedLongPk);
        address seedShort = vm.addr(p.seedShortPk);
        require(seedLong != seedShort, "SeedMarket: seed wallets must differ");

        IClearingHouse.PositionView memory longBefore = ch.getPosition(seedLong, p.marketId);
        IClearingHouse.PositionView memory shortBefore = ch.getPosition(seedShort, p.marketId);
        bool needLongOpen = longBefore.size == 0;
        bool needShortOpen = shortBefore.size == 0;

        seedSize = (needLongOpen || needShortOpen)
            ? _resolveSeedSize(ch, p.marketId, p.requestedSize, longBefore.size, shortBefore.size)
            : uint128(uint256(longBefore.size > 0 ? longBefore.size : -longBefore.size));
        (depositQuoteUnits, extraMarginWad) =
            computeSeedCollateral(ch, p.vaultAddr, p.quoteToken, p.marketId, seedSize);

        (uint256 longTransferUnits, uint256 longDepositDelta, bool needLongMargin, uint256 longTarget) =
            _legRequirements(ch, p.vaultAddr, p.quoteToken, p.marketId, seedLong, longBefore, true, depositQuoteUnits, extraMarginWad);
        (uint256 shortTransferUnits, uint256 shortDepositDelta, bool needShortMargin, uint256 shortTarget) =
            _legRequirements(ch, p.vaultAddr, p.quoteToken, p.marketId, seedShort, shortBefore, false, depositQuoteUnits, extraMarginWad);

        if (!needLongOpen && !needShortOpen && !needLongMargin && !needShortMargin) {
            return (0, 0, extraMarginWad);
        }

        if (longTransferUnits != 0 || shortTransferUnits != 0) {
            if (p.broadcast) vm.startBroadcast();
            if (longTransferUnits != 0) IERC20(p.quoteToken).transfer(seedLong, longTransferUnits);
            if (shortTransferUnits != 0) IERC20(p.quoteToken).transfer(seedShort, shortTransferUnits);
            if (p.broadcast) vm.stopBroadcast();
        }

        if (needLongOpen || needLongMargin) {
            _reconcileSeedLeg(
                p, seedLong, p.seedLongPk, true, seedSize, needLongOpen, longDepositDelta, extraMarginWad, longTarget
            );
        }
        if (needShortOpen || needShortMargin) {
            _reconcileSeedLeg(
                p, seedShort, p.seedShortPk, false, seedSize, needShortOpen, shortDepositDelta, extraMarginWad, shortTarget
            );
        }

        console.log("SeedMarket complete; seedSize:", uint256(seedSize));
        console.log("  depositQuoteUnits per leg:", depositQuoteUnits);
        console.log("  extraMarginWad per leg:   ", extraMarginWad);
    }

    function _reservedMarginForQuote(ClearingHouse ch, address seedWallet, address quoteToken)
        internal
        view
        returns (uint256 reservedWad)
    {
        bytes32[] memory ids = IMarketRegistry(ch.marketRegistry()).marketIdsForQuote(quoteToken);
        for (uint256 i = 0; i < ids.length; i++) {
            reservedWad += ch.getPosition(seedWallet, ids[i]).margin;
        }
    }

    function _marginUnitsForWad(uint256 wad, ICollateralVault.CollateralConfig memory cfg, uint256 effQuotePx)
        internal
        pure
        returns (uint256)
    {
        if (wad == 0) return 0;
        uint256 grossWad = Calculations.mulDivRoundingUp(wad, 10_000, 10_000 - cfg.haircutBps);
        return Calculations.mulDivRoundingUp(grossWad, cfg.baseUnit, effQuotePx);
    }

    function _legRequirements(
        ClearingHouse ch,
        address vaultAddr,
        address quoteToken,
        bytes32 marketId,
        address seedWallet,
        IClearingHouse.PositionView memory pos,
        bool isLong,
        uint256 fullDepositUnits,
        uint256 extraMarginWad
    ) internal view returns (uint256 transferUnits, uint256 depositDelta, bool needMargin, uint256 targetMargin) {
        uint256 vaultBal = ICollateralVault(vaultAddr).balanceOf(seedWallet, quoteToken);
        uint256 reservedWad = _reservedMarginForQuote(ch, seedWallet, quoteToken);
        ICollateralVault.CollateralConfig memory cfg = ICollateralVault(vaultAddr).getConfig(quoteToken);
        uint256 quotePriceX18 = IOracle(ICollateralVault(vaultAddr).oracle()).getPrice(cfg.oracleSymbol);
        uint256 effQuotePx = quotePriceX18 < 1e18 ? quotePriceX18 : 1e18;

        if (pos.size == 0) {
            uint256 needOpenUnits = _marginUnitsForWad(reservedWad, cfg, effQuotePx) + fullDepositUnits;
            depositDelta = vaultBal < needOpenUnits ? needOpenUnits - vaultBal : 0;
            uint256 walletBal = IERC20(quoteToken).balanceOf(seedWallet);
            transferUnits = walletBal < depositDelta ? depositDelta - walletBal : 0;
            return (transferUnits, depositDelta, true, extraMarginWad);
        }
        address vammAddr = SeedLimits.vammOf(ch.marketRegistry(), marketId);
        uint256 refPx = IVAMM(vammAddr).getMarkPrice();
        (uint256 imrBps,,,,,) = ch.marketRiskParams(marketId);
        targetMargin = SafeOiCaps.seedMarginTarget(pos, isLong, refPx, imrBps, extraMarginWad);
        needMargin = pos.margin < targetMargin;
        if (!needMargin) return (0, 0, false, targetMargin);
        uint256 missingWad = targetMargin - pos.margin;
        // `reservedWad` already includes `pos.margin` plus margin reserved by any other same-quote markets.
        uint256 needTopUpUnits = _marginUnitsForWad(reservedWad + missingWad, cfg, effQuotePx) + 2;
        depositDelta = vaultBal < needTopUpUnits ? needTopUpUnits - vaultBal : 0;
        uint256 walletBal2 = IERC20(quoteToken).balanceOf(seedWallet);
        transferUnits = walletBal2 < depositDelta ? depositDelta - walletBal2 : 0;
    }

    function _resolveSeedSize(
        ClearingHouse ch,
        bytes32 marketId,
        uint128 requestedSize,
        int256 longSizeBefore,
        int256 shortSizeBefore
    ) internal view returns (uint128 seedSize) {
        (,,,, uint256 maxPos, uint256 minPos) = ch.marketRiskParams(marketId);
        uint128 desired = requestedSize;
        if (minPos > desired) {
            require(minPos <= type(uint128).max, "SeedMarket: minPositionSize overflow");
            desired = uint128(minPos);
        }
        if (maxPos != 0 && desired > maxPos) {
            desired = uint128(maxPos);
        }

        if (longSizeBefore == 0 && shortSizeBefore == 0) {
            seedSize = SafeOiCaps.pairedSeedSize(ch, marketId, desired);
            SafeOiCaps.requireSeedSizeBounds(ch, marketId, seedSize);
        } else if (longSizeBefore == 0) {
            seedSize = SafeOiCaps.matchExistingLegSeedSize(ch, marketId, true, shortSizeBefore);
        } else {
            seedSize = SafeOiCaps.matchExistingLegSeedSize(ch, marketId, false, longSizeBefore);
        }
    }

    function _reconcileSeedLeg(
        SeedParams memory p,
        address seedWallet,
        uint256 seedPk,
        bool isLong,
        uint128 seedSize,
        bool needOpen,
        uint256 depositDelta,
        uint256 extraMarginWad,
        uint256 targetMargin
    ) internal {
        ClearingHouse ch = ClearingHouse(payable(p.chAddr));
        address registry = ch.marketRegistry();
        address vamm = SeedLimits.vammOf(registry, p.marketId);
        uint256 feeBps = SeedLimits.feeBpsOf(registry, p.marketId);

        if (p.broadcast) vm.startBroadcast(seedPk);
        else vm.startPrank(seedWallet);
        if (depositDelta != 0) {
            IERC20(p.quoteToken).approve(p.vaultAddr, depositDelta);
            ch.deposit(p.quoteToken, depositDelta);
        }
        if (needOpen) {
            uint256 limit = isLong
                ? SeedLimits.longMaxQuoteIn(vamm, seedSize, feeBps)
                : SeedLimits.shortMinQuoteOut(vamm, seedSize, feeBps);
            ch.openPosition(p.marketId, isLong, seedSize, limit, SeedLimits.deadline());
            if (extraMarginWad != 0) ch.addMargin(p.marketId, extraMarginWad);
        } else {
            IClearingHouse.PositionView memory cur = ch.getPosition(seedWallet, p.marketId);
            if (cur.margin < targetMargin) {
                ch.addMargin(p.marketId, targetMargin - cur.margin);
            }
        }
        if (p.broadcast) vm.stopBroadcast();
        else vm.stopPrank();
    }
}
