// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ClearingHouse} from "../src/ClearingHouse.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {IVAMM} from "../src/Interfaces/IVAMM.sol";
import {IOracle, IIndexSource} from "../src/Interfaces/IOracle.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";

/// @title SafeOiCaps
/// @notice Shared deployment and operational preflight helpers enforcing:
///         - H-1 curve-unwind custody net-OI cap:
///           `maxNetOI <= floor(X0 * (imrBps - liqPenaltyBps) / (10_000 + liqPenaltyBps))`
///           where `X0 = reserveBase + totalLongOI - totalShortOI` is the zero-net-OI base reserve,
///           paired with `maxGrossOI = 4 * maxNetOI` (preserving gross headroom for balanced trading
///           and owner `resetReserves` offsetting trades).
///         - L-4 exact short-side zero-shortfall single-step bound:
///           `CuOracle.maxPriceMoveBps * (10_000 + mmrBps - liqPenaltyBps) <= liqPenaltyBps * 10_000`.
///         - I-7 launch-readiness checks (whitelisted liquidator, live IMR/MMR/penalty parity,
///           safe OI caps, and non-zero vAMM reserve floors) and refresh-safe reveal guards.
library SafeOiCaps {
    uint256 internal constant BPS = 10_000;

    /// @notice Exact penalty-covered `maxNetOI` in 1e18 base units:
    ///         `floor(X0 * (imrBps - liqPenaltyBps) / (10_000 + liqPenaltyBps))`.
    function safeMaxNetOI(IVAMM vamm, uint256 imrBps, uint256 liqPenaltyBps) internal view returns (uint128) {
        require(imrBps > liqPenaltyBps, "SafeOiCaps: imr <= penalty");
        (uint256 reserveBase,) = vamm.getReserves();
        uint256 longOI = vamm.totalLongOI();
        uint256 shortOI = vamm.totalShortOI();
        uint256 basePlusLong = reserveBase + longOI;
        require(basePlusLong > shortOI, "SafeOiCaps: invalid X0");
        uint256 x0 = basePlusLong - shortOI;
        uint256 cap = Calculations.mulDiv(x0, imrBps - liqPenaltyBps, BPS + liqPenaltyBps);
        require(cap > 0 && cap <= type(uint128).max / 4, "SafeOiCaps: cap out of range");
        return uint128(cap);
    }

    /// @notice Configures `maxNetOI = safeMaxNetOI(...)` and `maxGrossOI = 4 * maxNetOI`.
    function configureSafeOiCaps(
        ClearingHouse ch,
        bytes32 marketId,
        IVAMM vamm,
        uint256 imrBps,
        uint256 liqPenaltyBps
    ) internal returns (uint128 maxGross, uint128 maxNet) {
        maxNet = safeMaxNetOI(vamm, imrBps, liqPenaltyBps);
        maxGross = maxNet * 4;
        ch.setOpenInterestCaps(marketId, maxGross, maxNet);
    }

    /// @notice Reconciles OI caps on an existing market whenever `netCap == 0`, `netCap > safeMaxNetOI`,
    ///         or `grossCap < netCap`. Preserves stricter operator-configured gross and net caps.
    function reconcileSafeOiCaps(
        ClearingHouse ch,
        bytes32 marketId,
        IVAMM vamm,
        uint256 imrBps,
        uint256 liqPenaltyBps
    ) internal returns (bool updated) {
        (uint128 curGross, uint128 curNet) = ch.openInterestCaps(marketId);
        uint128 safeNet = safeMaxNetOI(vamm, imrBps, liqPenaltyBps);
        if (curNet > 0 && curNet <= safeNet && curGross >= curNet) return false;
        uint128 safeGross = safeNet * 4;
        uint128 targetNet = (curNet != 0 && curNet < safeNet) ? curNet : safeNet;
        uint128 targetGross = (curGross != 0 && curGross < safeGross) ? curGross : safeGross;
        if (targetGross < targetNet) targetNet = targetGross;
        ch.setOpenInterestCaps(marketId, targetGross, targetNet);
        return true;
    }

    /// @notice Reverts unless non-zero OI caps are configured within the H-1 custody bound.
    function requireSafeOiCaps(
        ClearingHouse ch,
        bytes32 marketId,
        IVAMM vamm,
        uint256 imrBps,
        uint256 liqPenaltyBps
    ) internal view {
        (uint128 grossCap, uint128 netCap) = ch.openInterestCaps(marketId);
        uint128 maxSafe = safeMaxNetOI(vamm, imrBps, liqPenaltyBps);
        require(netCap > 0 && netCap <= maxSafe, "SafeOiCaps: netCap unsafe or unset");
        require(grossCap >= netCap, "SafeOiCaps: grossCap < netCap");
    }

    /// @notice Enforces the exact L-4 short-side zero-shortfall single-step bound:
    ///         `maxPriceMoveBps <= floor(liqPenaltyBps * 10_000 / (10_000 + mmrBps - liqPenaltyBps))`.
    function requireSafePriceStep(CuOracle cu, uint256 mmrBps, uint256 liqPenaltyBps) internal view {
        require(mmrBps >= liqPenaltyBps, "SafeOiCaps: mmr < penalty");
        uint256 step = cu.maxPriceMoveBps();
        require(
            step * (BPS + mmrBps - liqPenaltyBps) <= liqPenaltyBps * BPS,
            "SafeOiCaps: CuOracle maxPriceMoveBps exceeds short-side bound"
        );
    }

    /// @notice Resolves the live publisher of `indexOracle` via `IIndexSource.indexSource()` and, if it
    ///         exposes `maxPriceMoveBps()`, validates the L-4 short-side step bound.
    function requireSafeIndexOracleStep(address indexOracle, uint256 mmrBps, uint256 liqPenaltyBps) internal view {
        (bool okSrc, bytes memory retSrc) = indexOracle.staticcall(abi.encodeCall(IIndexSource.indexSource, ()));
        require(okSrc && retSrc.length == 64, "SafeOiCaps: indexSource failed");
        (address pub,) = abi.decode(retSrc, (address, bytes32));
        require(pub != address(0), "SafeOiCaps: publisher=0");
        (bool okStep, bytes memory retStep) = pub.staticcall(abi.encodeWithSignature("maxPriceMoveBps()"));
        if (okStep && retStep.length == 32) {
            requireSafePriceStep(CuOracle(pub), mmrBps, liqPenaltyBps);
        }
    }

    /// @notice Verifies public-launch readiness before releasing a market to public trading:
    ///         whitelisted liquidator, exact live IMR/MMR/penalty parity, safe OI caps against live
    ///         risk params, and non-zero vAMM reserve floors.
    function requireLaunchReady(
        ClearingHouse ch,
        bytes32 marketId,
        IVAMM vamm,
        uint256 expectedImrBps,
        uint256 expectedMmrBps,
        uint256 expectedLiqPenaltyBps
    ) internal view {
        require(ch.whitelistedLiquidatorCount() > 0, "SafeOiCaps: no whitelisted liquidator");
        (uint256 liveImr, uint256 liveMmr, uint256 livePen,,,) = ch.marketRiskParams(marketId);
        require(
            liveMmr > 0 && liveImr == expectedImrBps && liveMmr == expectedMmrBps
                && livePen == expectedLiqPenaltyBps,
            "SafeOiCaps: risk params mismatch"
        );
        requireSafeOiCaps(ch, marketId, vamm, liveImr, livePen);
        require(vamm.minReserveBase() > 0 && vamm.minReserveQuote() > 0, "SafeOiCaps: reserve floors unset");
    }

    /// @notice Safe low-level freshness probe (handles zero/EOA addresses cleanly without panicking).
    function alreadyFreshAtTarget(address oracle, uint256 expectedPriceX18) internal view returns (bool) {
        if (oracle.code.length == 0) return false;
        (bool ok, bytes memory ret) = oracle.staticcall(abi.encodeWithSignature("getPrice()"));
        return ok && ret.length == 32 && abi.decode(ret, (uint256)) == expectedPriceX18;
    }

    /// @notice Returns true if `updatePrices` should be called:
    ///         - Always true when a matching pending commitment exists on `cu` (preserves intentional
    ///           same-price refreshes even while the prior reading is still fresh);
    ///         - False when the commitment is already consumed AND `adapter` is fresh at `priceX18`
    ///           (or, when `adapter` is unlisted/uncode, `cu.latestPrices(assetId)` is already at
    ///           `priceX18` within the last hour), allowing idempotent reruns;
    ///         - True otherwise so `updatePrices` reverts clearly on missing commit + stale/wrong price.
    function shouldReveal(CuOracle cu, address adapter, bytes32 assetId, uint256 priceX18, bytes32 nonce)
        internal
        view
        returns (bool)
    {
        if (cu.priceCommits(assetId) == keccak256(abi.encodePacked(priceX18, nonce))) return true;
        if (adapter.code.length != 0) return !alreadyFreshAtTarget(adapter, priceX18);
        (uint256 latestPx, uint256 updatedAt) = cu.latestPrices(assetId);
        return !(latestPx == priceX18 && updatedAt > 0 && block.timestamp >= updatedAt && block.timestamp - updatedAt <= 1 hours);
    }

    /// @notice Deterministic minimum seed margin target for an existing seed position
    ///         (`baseImr + extraMarginX18` using `min(entryPriceX18, refPriceX18)` and live `imrBps`).
    ///         Validates expected direction when non-zero; guarantees completed opens+top-ups satisfy
    ///         `pos.margin >= target` on rerun while interrupted open-only runs satisfy `pos.margin < target`.
    function seedMarginTarget(
        IClearingHouse.PositionView memory pos,
        bool isLong,
        uint256 refPriceX18,
        uint256 imrBps,
        uint256 extraMarginX18
    ) internal pure returns (uint256) {
        if (pos.size == 0) return extraMarginX18;
        require(isLong ? pos.size > 0 : pos.size < 0, "SafeOiCaps: seed wallet has opposite position");
        uint256 absSize = uint256(pos.size > 0 ? pos.size : -pos.size);
        uint256 refPx = pos.entryPriceX18 < refPriceX18 ? pos.entryPriceX18 : refPriceX18;
        uint256 baseImr = Calculations.mulDiv(absSize, refPx, 1e18) * imrBps / BPS;
        return baseImr + extraMarginX18;
    }
}
