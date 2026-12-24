// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ClearingHouse} from "../src/ClearingHouse.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {IVAMM} from "../src/Interfaces/IVAMM.sol";
import {IOracle, IIndexSource} from "../src/Interfaces/IOracle.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";

/// @title SafeOiCaps
/// @notice Shared deployment and operational preflight helpers enforcing:
///         - H-1 / M-1 global cross-book curve-unwind custody OI caps:
///           `M = safeMaxOneSideOI = floor(X0 * (r - 1) / (r + 1))` where
///           `r = sqrt((10_000 + imrBps) / (10_000 + liqPenaltyBps))` and
///           `X0 = reserveBase + totalLongOI - totalShortOI` is the zero-net-OI base reserve,
///           satisfying `(X0 + M)^2 * (10_000 + liqPenaltyBps) <= (X0 - M)^2 * (10_000 + imrBps)`;
///           paired with `maxNetOI = floor(2 * M / 3)` and `maxGrossOI = 2 * maxNetOI` so
///           `maxGrossOI + maxNetOI <= 2 * M` and `ClearingHouseViews.checkOpenInterestCaps`
///           enforces `max(L, S) <= M` globally across both books (bounding the ideal curve price
///           ratio across `[X0 - M, X0 + M]` to `(1 + IMR) / (1 + PEN)`). Operators who also require
///           zero custody gap after multi-hour funding erosion down to MMR (e.g., high-IMR/low-MMR
///           markets) may pass `mmrBps` in place of `imrBps` at the cost of a narrower mark-tracking
///           price band.
///         - L-4 exact short-side zero-shortfall single-step bound:
///           `CuOracle.maxPriceMoveBps * (10_000 + mmrBps - liqPenaltyBps) <= liqPenaltyBps * 10_000`
///           (and fail-closed `requireSafeIndexOracleStep` rejecting push oracles without
///           `maxPriceMoveBps()`).
///         - M-2 active-market cap (`MAX_ACTIVE_MARKETS = 12`) seed-wallet partitioning & preflight.
///         - I-7 launch-readiness checks (whitelisted liquidator, live IMR/MMR/penalty parity,
///           safe OI caps, and non-zero vAMM reserve floors) and refresh-safe reveal guards.
library SafeOiCaps {
    uint256 internal constant BPS = 10_000;
    /// @dev Mirrors private `ClearingHouseLogic.MAX_ACTIVE_MARKETS`.
    uint256 internal constant MAX_ACTIVE_MARKETS = 12;

    /// @notice Exact cross-book one-side OI bound `M = floor(X0 * (r - 1) / (r + 1))` where
    ///         `r = sqrt((10_000 + imrBps) / (10_000 + liqPenaltyBps))` and
    ///         `X0 = reserveBase + totalLongOI - totalShortOI`.
    ///         Satisfies `(X0 + M)^2 * (10_000 + liqPenaltyBps) <= (X0 - M)^2 * (10_000 + imrBps)`
    ///         so the ideal curve price ratio across `[X0 - M, X0 + M]` stays within
    ///         `(1 + IMR) / (1 + PEN)`.
    function safeMaxOneSideOI(IVAMM vamm, uint256 imrBps, uint256 liqPenaltyBps) internal view returns (uint128) {
        require(imrBps > liqPenaltyBps && imrBps <= BPS, "SafeOiCaps: invalid risk bps");
        (uint256 reserveBase,) = vamm.getReserves();
        uint256 longOI = vamm.totalLongOI();
        uint256 shortOI = vamm.totalShortOI();
        uint256 basePlusLong = reserveBase + longOI;
        require(basePlusLong > shortOI, "SafeOiCaps: invalid X0");
        uint256 x0 = basePlusLong - shortOI;
        require(x0 > 0 && x0 <= type(uint128).max / 2, "SafeOiCaps: x0 out of range");
        uint256 a = BPS + imrBps;
        uint256 b = BPS + liqPenaltyBps;
        uint256 y = Calculations.sqrtRatio(x0, x0 * b, a, true);
        uint256 m = Calculations.mulDiv(x0, x0 > y ? x0 - y : 0, x0 + y);
        while (
            m + 1 < x0
                && Calculations.sqrtRatio(x0 + m + 1, (x0 + m + 1) * b, a, true) <= x0 - m - 1
        ) {
            m += 1;
        }
        require(m > 0 && m <= type(uint128).max, "SafeOiCaps: cap out of range");
        return uint128(m);
    }

    /// @notice Exact penalty-covered `maxNetOI = floor(2 * safeMaxOneSideOI / 3)` paired with
    ///         `maxGrossOI = 2 * maxNetOI` so `maxGrossOI + maxNetOI <= 2 * safeMaxOneSideOI` and
    ///         `ClearingHouseViews.checkOpenInterestCaps` enforces `max(L, S) <= safeMaxOneSideOI`.
    function safeMaxNetOI(IVAMM vamm, uint256 imrBps, uint256 liqPenaltyBps) internal view returns (uint128) {
        uint256 cap = (2 * uint256(safeMaxOneSideOI(vamm, imrBps, liqPenaltyBps))) / 3;
        require(cap > 0 && cap <= type(uint128).max / 2, "SafeOiCaps: cap out of range");
        return uint128(cap);
    }

    /// @notice Configures `maxNetOI = safeMaxNetOI(...)` and `maxGrossOI = 2 * maxNetOI`.
    function configureSafeOiCaps(
        ClearingHouse ch,
        bytes32 marketId,
        IVAMM vamm,
        uint256 imrBps,
        uint256 liqPenaltyBps
    ) internal returns (uint128 maxGross, uint128 maxNet) {
        maxNet = safeMaxNetOI(vamm, imrBps, liqPenaltyBps);
        maxGross = maxNet * 2;
        ch.setOpenInterestCaps(marketId, maxGross, maxNet);
    }

    /// @notice Reconciles OI caps on an existing market whenever `netCap == 0`, `netCap > safeMaxOneSideOI`,
    ///         `grossCap < netCap`, or `grossCap + netCap > 2 * safeMaxOneSideOI`. Preserves stricter
    ///         operator-configured gross and net caps.
    function reconcileSafeOiCaps(
        ClearingHouse ch,
        bytes32 marketId,
        IVAMM vamm,
        uint256 imrBps,
        uint256 liqPenaltyBps
    ) internal returns (bool updated) {
        (uint128 curGross, uint128 curNet) = ch.openInterestCaps(marketId);
        uint128 maxOneSide = safeMaxOneSideOI(vamm, imrBps, liqPenaltyBps);
        if (
            curNet > 0 && curNet <= maxOneSide && curGross >= curNet
                && uint256(curGross) + uint256(curNet) <= 2 * uint256(maxOneSide)
        ) {
            return false;
        }
        uint128 safeNet = uint128((2 * uint256(maxOneSide)) / 3);
        require(safeNet > 0 && safeNet <= type(uint128).max / 2, "SafeOiCaps: cap out of range");
        uint128 targetNet = (curNet != 0 && curNet < safeNet) ? curNet : safeNet;
        uint256 maxAllowedGross = 2 * uint256(maxOneSide) - uint256(targetNet);
        uint256 defaultGross = curGross != 0 ? uint256(curGross) : uint256(safeNet) * 2;
        uint128 targetGross = uint128(defaultGross < maxAllowedGross ? defaultGross : maxAllowedGross);
        if (targetGross < targetNet) targetNet = targetGross;
        ch.setOpenInterestCaps(marketId, targetGross, targetNet);
        return true;
    }

    /// @notice Reverts unless non-zero OI caps satisfy the global cross-book sweep bound
    ///         `grossCap + netCap <= 2 * safeMaxOneSideOI`.
    function requireSafeOiCaps(
        ClearingHouse ch,
        bytes32 marketId,
        IVAMM vamm,
        uint256 imrBps,
        uint256 liqPenaltyBps
    ) internal view {
        (uint128 grossCap, uint128 netCap) = ch.openInterestCaps(marketId);
        uint128 maxOneSide = safeMaxOneSideOI(vamm, imrBps, liqPenaltyBps);
        require(netCap > 0 && netCap <= maxOneSide, "SafeOiCaps: netCap unsafe or unset");
        require(grossCap >= netCap, "SafeOiCaps: grossCap < netCap");
        require(
            uint256(grossCap) + uint256(netCap) <= 2 * uint256(maxOneSide),
            "SafeOiCaps: caps exceed sweep bound"
        );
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

    /// @notice Resolves the live publisher of `indexOracle` via `IIndexSource.indexSource()` and
    ///         fails closed unless it exposes `maxPriceMoveBps()` within the L-4 short-side step bound.
    function requireSafeIndexOracleStep(address indexOracle, uint256 mmrBps, uint256 liqPenaltyBps) internal view {
        (bool okSrc, bytes memory retSrc) = indexOracle.staticcall(abi.encodeCall(IIndexSource.indexSource, ()));
        require(okSrc && retSrc.length == 64, "SafeOiCaps: indexSource failed");
        (address pub,) = abi.decode(retSrc, (address, bytes32));
        require(pub != address(0), "SafeOiCaps: publisher=0");
        (bool okStep, bytes memory retStep) = pub.staticcall(abi.encodeWithSignature("maxPriceMoveBps()"));
        require(okStep && retStep.length == 32, "SafeOiCaps: index publisher lacks maxPriceMoveBps");
        requireSafePriceStep(CuOracle(pub), mmrBps, liqPenaltyBps);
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
    ///         Validates expected direction when non-zero. Used as a rerun heuristic: on unperturbed
    ///         fresh seeds, completed open+top-up runs normally satisfy `pos.margin >= target` while
    ///         interrupted open-only runs satisfy `pos.margin < target`, though later funding/fee
    ///         debits or margin rebasing can drop a completed position below `target` (triggering a
    ///         top-up), and a large open-time `_sliceLoss` reserve can put an open-only position at
    ///         or above `target`.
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

    /// @notice Deterministic market-ID partition shared by `SeedMoreMarkets` and `CompleteSepoliaMarketsSeed`
    ///         so fresh seeds stay within `MAX_ACTIVE_MARKETS = 12` regardless of script array order
    ///         (existing positions retain their wallet, and `requireSeedSlotCapacity` rejects planned new
    ///         opens exceeding 12).
    ///         Returns `true` for the 11 second-pair markets (10 active per script; V1+V2 union = 11 <= 12);
    ///         Pair 1 holds the remaining 9 active per script (+ optional H100-PERP = 10; V1+V2+H100 = 12 <= 12).
    function useSecondSeedPair(bytes32 marketId) internal pure returns (bool) {
        return marketId == keccak256("H100-HyperScalers-PERP")
            || marketId == keccak256("H100-non-HyperScalers-PERP")
            || marketId == keccak256("H100-non-HyperScalers-PERP-V2")
            || marketId == keccak256("ORACLE-H200-PERP")
            || marketId == keccak256("T4-PERP")
            || marketId == keccak256("H100-GPU-PERP")
            || marketId == keccak256("ORACLE-H200-PERPETUAL")
            || marketId == keccak256("AWS-H200-PERPETUAL")
            || marketId == keccak256("COREWEAVE-H200-PERPETUAL")
            || marketId == keccak256("GCP-H200-PERPETUAL")
            || marketId == keccak256("AZURE-H200-PERPETUAL");
    }

    /// @notice Resolves which seed wallet owns a given side of `marketId`: preserves any existing position
    ///         on either pair (so legacy single-pair reruns never double-seed), otherwise routes via `useSecondSeedPair`.
    function resolveSeedWallet(
        ClearingHouse ch,
        bytes32 marketId,
        uint256 pk1,
        address addr1,
        uint256 pk2,
        address addr2
    ) internal view returns (uint256 pk, address addr) {
        if (ch.getPosition(addr1, marketId).size != 0) return (pk1, addr1);
        if (ch.getPosition(addr2, marketId).size != 0) return (pk2, addr2);
        return useSecondSeedPair(marketId) ? (pk2, addr2) : (pk1, addr1);
    }

    /// @notice Counts active open positions held by `wallet` across all markets registered in `reg`.
    function countActiveMarkets(ClearingHouse ch, MarketRegistry reg, address wallet) internal view returns (uint256 count) {
        uint256 n = reg.marketCount();
        for (uint256 i = 0; i < n; i++) {
            if (ch.getPosition(wallet, reg.marketIds(i)).size != 0) count++;
        }
    }

    /// @notice Preflights active-market capacity before broadcasting opens: when `plannedNew` contains
    ///         at least one distinct market where `wallet` currently has `size == 0`, requires
    ///         `countActiveMarkets + newOpens <= MAX_ACTIVE_MARKETS`.
    function requireSeedSlotCapacity(
        ClearingHouse ch,
        MarketRegistry reg,
        address wallet,
        bytes32[] memory plannedNew,
        uint256 plannedLen
    ) internal view {
        uint256 newOpens;
        for (uint256 i = 0; i < plannedLen; i++) {
            bytes32 mid = plannedNew[i];
            if (ch.getPosition(wallet, mid).size != 0) continue;
            bool dup;
            for (uint256 j = 0; j < i; j++) {
                if (plannedNew[j] == mid) {
                    dup = true;
                    break;
                }
            }
            if (!dup) newOpens++;
        }
        if (newOpens == 0) return;
        require(
            countActiveMarkets(ch, reg, wallet) + newOpens <= MAX_ACTIVE_MARKETS,
            "SafeOiCaps: seed wallet would exceed MAX_ACTIVE_MARKETS (12)"
        );
    }
}
