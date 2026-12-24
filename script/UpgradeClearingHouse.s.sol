// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";
import {vAMM} from "../src/vAMM.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {IVAMM} from "../src/Interfaces/IVAMM.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {IndexWiring} from "./IndexWiring.sol";
import {SafeOiCaps} from "./SafeOiCaps.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";

interface IMarketCount {
    function marketCount() external view returns (uint256);
    function marketIds(uint256 index) external view returns (bytes32);
}

/**
 * @title UpgradeClearingHouse
 * @notice Upgrades a live ClearingHouse proxy, and every listed market's vAMM before it, to the
 *         current source. Every active ClearingHouse upgrade script runs this procedure (the
 *         deprecated `MigrateToNewVault` script upgrades ClearingHouse without following it).
 * @dev Scope limit (I-32): a live ClearingHouse proxy's `vault` and `marketRegistry` bindings are
 *      immutable after `initialize` and CANNOT be replaced in-place by an upgrade. If the bound
 *      `CollateralVault` lacks required functions (such as `accounted`/`quoteOracleRestoredAt`) or
 *      if `vault` or `marketRegistry` must be replaced, a fresh ClearingHouse proxy deployment is
 *      required instead of an in-place upgrade.
 * @dev Order and checks:
 *  1. Preflights legacy holding-fee storage (`holdingFees` slot 18, `holdingFeeLiveSecondsAt` slot 19,
 *     and `holdingFeeIndexSecondsAt` slot 24, read raw because older implementations lack getters):
 *     refuses legacy v1 holding-fee state where slot 24 is 0 and either `cumulativeX18 != 0` or
 *     (`rateBpsPerYear != 0 && slot 19 != 0`), while allowing v2 markets (`slot 24 != 0`) and unused
 *     markets (`slot 24 == 0 && cumulativeX18 == 0 && (rateBpsPerYear == 0 || slot 19 == 0)`). Also
 *     refuses any market whose vAMM still carries a nonzero `feeBps` (S-20; clear via `setParams`
 *     first) and refuses any quote token whose legacy unsigned `WipeoutState.hole` (slot 32 upper
 *     128 bits) exceeds `type(int128).max` before switching to signed `int128`.
 *  2. Script preflight (`IndexWiring.requireWired`, run before broadcasting) refuses the upgrade
 *     unless every market reads an index the current vAMM can price: one that lists its price
 *     history (`IOracleHistory.priceUpdateCount()`), whose publisher names the registry, and a
 *     registry supporting `onIndexPublish` that pokes the market's vAMM on every publish. A
 *     getPrice-only index would accrue no funding and no holding fee after the upgrade; a registry
 *     lacking `onIndexPublish` would skip per-publish pokes, leaving settlements to recover at most
 *     `MAX_INDEX_UPDATES_PER_ACCRUAL` (8) newest listed updates per accrual (dropping older unpoked
 *     updates). On an
 *     already-current registry (one with onIndexPublish), switch a getPrice-only market to a
 *     listable index via MarketRegistry.setOracle before upgrading. However, a live ClearingHouse's
 *     `vault` and `marketRegistry` are fixed at `initialize` and cannot be changed in place: if the
 *     bound registry predates onIndexPublish (or if `vault` must be replaced), migrating to a new
 *     registry or vault requires a full redeployment and cutover rather than an in-place upgrade.
 *     Separately, each vAMM's on-chain `upgradeToAndCall` invokes `vAMM.requireIndexHistory()`,
 *     which checks only that the oracle implements `priceUpdateCount()`; thus the upgrade
 *     transaction itself (including the calldata printed for a multisig) reverts on a getPrice-only
 *     index, whereas `onIndexPublish` and publisher/registry wiring are enforced only by the
 *     script's pre-broadcast `IndexWiring` preflight.
 *  3. Upgrades every market's vAMM (read directly from MarketRegistry.marketIds; optional MARKET_IDS
 *     only cross-checks that list against MarketRegistry.marketCount and getMarket) to a
 *     new vAMM implementation, so vAMM.liveIndexSeconds, which the ClearingHouse's holding fee reads,
 *     exists before the ClearingHouse reads it. (The ClearingHouse also tolerates a vAMM without it:
 *     it then accrues no holding fee for that market, see ClearingHouseFunding._accrueHoldingFee.)
 *  4. Deploys fresh ClearingHouseLogic and ClearingHouseFunding modules with the implementation (an
 *     implementation only works with modules built from the same source; ClearingHouse deploys
 *     ClearingHouseLiquidation itself) and upgrades the proxy.
 *  5. Checkpoints each market's holding fee clock (`settleFunding(marketId, address(0))`, which
 *     settles no account) for markets with a non-zero holding-fee rate so the new index starts from
 *     the vAMM's clock at the upgrade (markets whose holding-fee rate is 0 skip the clock write in
 *     `_accrueHoldingFee` and have their clock initialized whenever `setHoldingFeeRate` is next
 *     called while `rateBpsPerYear == 0`, regardless of whether the new rate is zero or non-zero).
 *  6. Reconciles OI caps and runs post-upgrade readiness checks (`_reconcileAndCheckCaps`): if
 *     `tryComputeSafeCaps` fails (invalid/unreadable risk or vAMM params, overflow, or
 *     `safeNet == 0`), it logs a readiness warning and skips that market entirely (no cap
 *     reconciliation, no `setOpenInterestCaps` calldata, and no OI checks). Otherwise: when
 *     `chDone`, reconciles unsafe/unset OI caps via `SafeOiCaps.reconcileSafeOiCaps` (or logs a
 *     non-reverting warning and skips reconciliation if `openInterestCaps` is unreadable); when
 *     `!chDone`, prints `ClearingHouse.setOpenInterestCaps` calldata if `openInterestCaps` is
 *     unreadable or fails the sweep bound; and in both cases emits non-reverting readiness warnings
 *     when live OI exceeds the custody bound `M`, ClearingHouse and vAMM OI counters disagree, or
 *     ClearingHouse OI getters are unreadable.
 *  If the broadcaster does not own a vAMM proxy, that vAMM is skipped and its upgrade calldata is
 *  printed, while later vAMMs still owned by the broadcaster are still upgraded in the same loop.
 *  The ClearingHouse proxy upgrade and holding-fee checkpoints are withheld unless every vAMM was
 *  upgraded and the broadcaster owns the ClearingHouse; otherwise the script prints the
 *  ClearingHouse `upgradeToAndCall` calldata for the owner multisig to execute after the remaining
 *  vAMM upgrades, followed by a textual instruction to call `settleFunding(marketId, address(0))`
 *  for each market's holding-fee checkpoint (it does not encode individual checkpoint calldata),
 *  and calls `_reconcileAndCheckCaps(..., false)` to print any required `setOpenInterestCaps`
 *  calldata and non-reverting OI readiness warnings.
 *
 *  Sign with --account <keystore-name> --sender <address> (or --ledger).
 *  Env: CLEARING_HOUSE_PROXY (required; no default address); MARKET_IDS (optional comma-separated
 *  bytes32 cross-check — the script reads the authoritative market list from MarketRegistry, and
 *  when MARKET_IDS is set it must match every market listed in the registry).
 */
contract UpgradeClearingHouse is Script {
    /// @dev Raw ClearingHouse storage slots read during preflight. Note: `script/check-storage-layout.sh`
    ///      only compares `ClearingHouse` against its delegatecall modules within a single source tree
    ///      (it has no saved baseline, so an identical shift across all modules passes). Operators must
    ///      also diff `ClearingHouse` storage layout against the deployed baseline commit before upgrading.
    uint256 internal constant HOLDING_FEES_SLOT = 18;
    uint256 internal constant HOLDING_FEE_LIVE_SECONDS_SLOT = 19;
    uint256 internal constant HOLDING_FEE_INDEX_SECONDS_SLOT = 24;
    uint256 internal constant WIPEOUT_STATE_SLOT = 32;

    function run() external virtual {
        address broadcaster = msg.sender;
        address proxyAddr = vm.envAddress("CLEARING_HOUSE_PROXY");
        require(proxyAddr.code.length != 0, "CLEARING_HOUSE_PROXY has no code");
        ClearingHouse proxy = ClearingHouse(proxyAddr);
        address registry = proxy.marketRegistry();
        require(IMarketRegistry(registry).clearingHouse() == proxyAddr, "MarketRegistry clearingHouse mismatch");
        address vaultAddr = proxy.vault();
        {
            (bool okAcc, bytes memory retAcc) = vaultAddr.staticcall(abi.encodeWithSignature("accounted(address)", address(0)));
            (bool okRes, bytes memory retRes) =
                vaultAddr.staticcall(abi.encodeWithSignature("quoteOracleRestoredAt(address)", address(0)));
            // Note: a live ClearingHouse's `vault` and `marketRegistry` are fixed at `initialize` and
            // cannot be replaced in place. If this check fails, migrating to an updated CollateralVault
            // requires a full redeployment and cutover rather than an in-place upgrade.
            require(
                okAcc && retAcc.length >= 32 && okRes && retRes.length >= 32,
                "CollateralVault incompatible: full redeployment and cutover required (missing accounted/quoteOracleRestoredAt)"
            );
        }
        uint256 count = IMarketCount(registry).marketCount();
        bytes32[] memory marketIds = new bytes32[](count);
        for (uint256 i = 0; i < count; i++) {
            marketIds[i] = IMarketCount(registry).marketIds(i);
        }
        bytes32[] memory envMarketIds = vm.envOr("MARKET_IDS", ",", new bytes32[](0));
        if (envMarketIds.length != 0) {
            require(envMarketIds.length == count, "MARKET_IDS must list every market");
            for (uint256 i = 0; i < envMarketIds.length; i++) {
                require(
                    IMarketRegistry(registry).getMarket(envMarketIds[i]).vamm != address(0),
                    "MARKET_IDS lists an unknown market"
                );
                for (uint256 j = 0; j < i; j++) {
                    require(envMarketIds[j] != envMarketIds[i], "MARKET_IDS contains duplicate market");
                }
            }
        }

        console.log("Proxy:", proxyAddr);
        console.log("Broadcaster:", broadcaster);

        // 1. Preflight every listed market and distinct quote token:
        //    (a) S-2: refuse legacy v1 holding-fee state (slot 24 == 0 with cumulativeX18 != 0 or
        //        rateBpsPerYear != 0 && slot 19 != 0). Note: a v2 market whose index-seconds checkpoint
        //        is still 0 because no live seconds ever accrued has the same zero slot 24, so settle
        //        once before upgrading if a rate is active.
        //    (b) HIGH-3: verify unsigned wipeout hole <= type(int128).max before signed int128 upgrade.
        //    (c) S-20: verify vAMM feeBps == 0.
        address[] memory vamms = new address[](marketIds.length);
        address[] memory quoteTokens = new address[](marketIds.length);
        uint256 quoteCount;
        for (uint256 i = 0; i < marketIds.length; i++) {
            bytes32 base = keccak256(abi.encode(marketIds[i], HOLDING_FEES_SLOT));
            uint256 rateBpsPerYear = uint256(vm.load(proxyAddr, base));
            uint256 cumulativeX18 = uint256(vm.load(proxyAddr, bytes32(uint256(base) + 1)));
            uint256 slot19 = uint256(vm.load(proxyAddr, keccak256(abi.encode(marketIds[i], HOLDING_FEE_LIVE_SECONDS_SLOT))));
            uint256 slot24 = uint256(vm.load(proxyAddr, keccak256(abi.encode(marketIds[i], HOLDING_FEE_INDEX_SECONDS_SLOT))));
            require(
                slot24 != 0 || (cumulativeX18 == 0 && (rateBpsPerYear == 0 || slot19 == 0)),
                "holding fee accrued in the old units: migrate it before upgrading"
            );
            IMarketRegistry.Market memory m = IMarketRegistry(registry).getMarket(marketIds[i]);
            vamms[i] = m.vamm;
            require(vamms[i] != address(0), "MARKET_IDS lists an unknown market");
            require(vAMM(vamms[i]).feeBps() == 0, "vAMM feeBps must be 0 before upgrade");
            // Track distinct quote tokens for signed int128 wipeout hole preflight
            bool seen;
            for (uint256 q = 0; q < quoteCount; q++) {
                if (quoteTokens[q] == m.quoteToken) {
                    seen = true;
                    break;
                }
            }
            if (!seen) {
                quoteTokens[quoteCount++] = m.quoteToken;
                uint256 wipeWord = uint256(vm.load(proxyAddr, keccak256(abi.encode(m.quoteToken, WIPEOUT_STATE_SLOT))));
                uint128 rawHole = uint128(wipeWord >> 128);
                verifySignedHolePreflight(proxyAddr, m.quoteToken, rawHole);
            }
            // 2. Every market reads an index the new vAMM can price, through a registry that pokes it.
            IndexWiring.requireWired(vamms[i], registry);
        }

        vm.startBroadcast();

        // 3. The vAMMs first, each upgrade reverting unless its index lists its history.
        vAMM vammImpl = new vAMM();
        bytes memory checkIndex = abi.encodeCall(vAMM.requireIndexHistory, ());
        console.log("New vAMM implementation:", address(vammImpl));
        bool vammsDone = true;
        for (uint256 i = 0; i < vamms.length; i++) {
            if (vAMM(vamms[i]).owner() == broadcaster) {
                vAMM(vamms[i]).upgradeToAndCall(address(vammImpl), checkIndex);
                vAMM(vamms[i]).liveIndexSeconds();
                console.log("vAMM upgraded:", vamms[i]);
            } else {
                vammsDone = false;
                console.log("Owner must upgrade vAMM:", vamms[i]);
                console.logBytes(abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (address(vammImpl), checkIndex)));
            }
        }

        // 4. Then the ClearingHouse.
        ClearingHouseLogic logic = new ClearingHouseLogic();
        ClearingHouseFunding funding = new ClearingHouseFunding();
        ClearingHouse newImpl = new ClearingHouse(address(logic), address(funding));
        console.log("New logic:", address(logic));
        console.log("New funding module:", address(funding));
        console.log("New implementation:", address(newImpl));
        bool chDone = vammsDone && proxy.owner() == broadcaster;
        if (chDone) {
            proxy.upgradeToAndCall(address(newImpl), "");
            console.log("ClearingHouse upgraded.");
            // 5. Checkpoint each market's holding fee clock (markets with a 0 holding-fee rate skip
            //    the clock write until `setHoldingFeeRate` is next called while `rateBpsPerYear == 0`).
            for (uint256 i = 0; i < marketIds.length; i++) {
                proxy.settleFunding(marketIds[i], address(0));
            }
            console.log("Holding fee clocks checkpointed.");
            // 6. Reconcile OI caps and audit legacy OI against custody bound M while broadcasting (L-1).
            _reconcileAndCheckCaps(proxy, marketIds, vamms, true);
        }
        vm.stopBroadcast();

        if (!chDone) {
            console.log("After every vAMM above is upgraded, submit from the ClearingHouse owner:");
            console.log("  to:", proxyAddr);
            console.logBytes(abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (address(newImpl), "")));
            console.log("Then call settleFunding(marketId, address(0)) on the proxy for every market.");
            _reconcileAndCheckCaps(proxy, marketIds, vamms, false);
        }
    }

    /// @notice Non-reverting safe OI cap calculator guarding all legacy-getter, risk-param, overflow,
    ///         and `x0 <= type(uint128).max / 2` preconditions so urgent upgrades never abort.
    function tryComputeSafeCaps(address proxyAddr, bytes32 marketId, address vammAddr)
        public
        view
        returns (
            bool ok,
            uint128 maxOneSide,
            uint128 targetGross,
            uint128 targetNet,
            uint256 vLong,
            uint256 vShort,
            uint256 imrBps,
            uint256 liqPenaltyBps
        )
    {
        if (proxyAddr.code.length == 0 || vammAddr.code.length == 0) return (false, 0, 0, 0, 0, 0, 0, 0);
        (bool okRisk, bytes memory retRisk) =
            proxyAddr.staticcall(abi.encodeWithSignature("marketRiskParams(bytes32)", marketId));
        if (!okRisk || retRisk.length != 32 * 6) return (false, 0, 0, 0, 0, 0, 0, 0);
        (imrBps,, liqPenaltyBps,,,) = abi.decode(retRisk, (uint256, uint256, uint256, uint256, uint256, uint256));
        if (!(imrBps > liqPenaltyBps && imrBps <= 10_000)) return (false, 0, 0, 0, 0, 0, imrBps, liqPenaltyBps);

        (bool okRes, bytes memory retRes) = vammAddr.staticcall(abi.encodeWithSignature("getReserves()"));
        (bool okVL, bytes memory retVL) = vammAddr.staticcall(abi.encodeWithSignature("totalLongOI()"));
        (bool okVS, bytes memory retVS) = vammAddr.staticcall(abi.encodeWithSignature("totalShortOI()"));
        if (!okRes || retRes.length != 64 || !okVL || retVL.length != 32 || !okVS || retVS.length != 32) {
            return (false, 0, 0, 0, 0, 0, imrBps, liqPenaltyBps);
        }
        (uint256 reserveBase,) = abi.decode(retRes, (uint256, uint256));
        vLong = abi.decode(retVL, (uint256));
        vShort = abi.decode(retVS, (uint256));
        if (reserveBase > type(uint256).max - vLong) return (false, 0, 0, 0, vLong, vShort, imrBps, liqPenaltyBps);
        uint256 basePlusLong = reserveBase + vLong;
        if (basePlusLong <= vShort) return (false, 0, 0, 0, vLong, vShort, imrBps, liqPenaltyBps);
        uint256 x0 = basePlusLong - vShort;
        if (x0 == 0 || x0 > type(uint128).max / 2) return (false, 0, 0, 0, vLong, vShort, imrBps, liqPenaltyBps);

        uint128 m128 = SafeOiCaps.computeSafeMaxOneSideOI(x0, imrBps, liqPenaltyBps);
        if (m128 == 0) return (false, 0, 0, 0, vLong, vShort, imrBps, liqPenaltyBps);
        uint256 m = uint256(m128);

        uint256 safeNet = (2 * m) / 3;
        if (safeNet == 0) return (false, m128, 0, 0, vLong, vShort, imrBps, liqPenaltyBps);
        maxOneSide = m128;

        (bool capsReadable, uint128 curGross, uint128 curNet) = _tryReadOiCaps(proxyAddr, marketId);
        if (!capsReadable) {
            curGross = 0;
            curNet = 0;
        }
        uint256 tNet = curNet != 0 && curNet < safeNet ? curNet : safeNet;
        uint256 maxAllowedGross = tNet == safeNet ? safeNet * 2 : 2 * m - tNet;
        uint256 defaultGross = curGross != 0 ? uint256(curGross) : safeNet * 2;
        uint256 tGross = defaultGross < maxAllowedGross ? defaultGross : maxAllowedGross;
        if (tGross < tNet) tNet = tGross;
        return (true, maxOneSide, uint128(tGross), uint128(tNet), vLong, vShort, imrBps, liqPenaltyBps);
    }

    function _tryReadOiCaps(address proxyAddr, bytes32 marketId)
        internal
        view
        returns (bool ok, uint128 curGross, uint128 curNet)
    {
        (bool callOk, bytes memory ret) =
            proxyAddr.staticcall(abi.encodeWithSignature("openInterestCaps(bytes32)", marketId));
        if (!callOk || ret.length != 64) return (false, 0, 0);
        (uint256 gWord, uint256 nWord) = abi.decode(ret, (uint256, uint256));
        if (gWord > type(uint128).max || nWord > type(uint128).max) return (false, 0, 0);
        return (true, uint128(gWord), uint128(nWord));
    }

    /// @notice Reconciles safe OI caps (when `execute` is true) or prints exact target calldata
    ///         (when `execute` is false), and emits non-reverting readiness warnings for any market
    ///         with legacy OI exceeding `M`, CH/vAMM OI mismatch, or unreadable/invalid cap params.
    function _reconcileAndCheckCaps(
        ClearingHouse proxy,
        bytes32[] memory marketIds,
        address[] memory vamms,
        bool execute
    ) internal {
        address proxyAddr = address(proxy);
        for (uint256 i = 0; i < marketIds.length; i++) {
            bytes32 mid = marketIds[i];
            (
                bool ok,
                uint128 maxOneSide,
                uint128 targetGross,
                uint128 targetNet,
                uint256 vLong,
                uint256 vShort,
                uint256 imrBps,
                uint256 liqPenaltyBps
            ) = tryComputeSafeCaps(proxyAddr, mid, vamms[i]);
            if (!ok) {
                console.log("WARNING: unable to compute safe OI caps for market (not launch-ready):", vm.toString(mid));
                continue;
            }
            (bool capsReadable, uint128 curGross, uint128 curNet) = _tryReadOiCaps(proxyAddr, mid);
            if (execute) {
                if (!capsReadable) {
                    console.log("WARNING: ClearingHouse openInterestCaps unreadable; skipping reconcileSafeOiCaps:", vm.toString(mid));
                } else {
                    bool updated = SafeOiCaps.reconcileSafeOiCaps(proxy, mid, IVAMM(vamms[i]), imrBps, liqPenaltyBps);
                    if (updated) {
                        console.log("Reconciled OI caps for market:", vm.toString(mid));
                    }
                }
            } else {
                bool capsSafe = capsReadable && curNet > 0 && curNet <= maxOneSide && curGross >= curNet
                    && uint256(curGross) + uint256(curNet) <= 2 * uint256(maxOneSide);
                if (!capsSafe) {
                    console.log("Owner must reconcile OI caps for market:", vm.toString(mid));
                    console.logBytes(abi.encodeCall(ClearingHouse.setOpenInterestCaps, (mid, targetGross, targetNet)));
                }
            }
            // Non-reverting readiness warnings: distinguish completed upgrade from public-trading readiness.
            (bool okCL, bytes memory retCL) =
                proxyAddr.staticcall(abi.encodeWithSignature("totalLongOI(bytes32)", mid));
            (bool okCS, bytes memory retCS) =
                proxyAddr.staticcall(abi.encodeWithSignature("totalShortOI(bytes32)", mid));
            if (!okCL || retCL.length != 32 || !okCS || retCS.length != 32) {
                console.log("WARNING: ClearingHouse OI getters unreadable; verify SafeOiCaps.requireSafeOiCaps after upgrade:", vm.toString(mid));
            } else {
                uint256 chLong = abi.decode(retCL, (uint256));
                uint256 chShort = abi.decode(retCS, (uint256));
                if (chLong != vLong || chShort != vShort) {
                    console.log("WARNING: CH/vAMM OI mismatch on market (NOT ready for public trading):", vm.toString(mid));
                }
            }
            if (vLong > maxOneSide || vShort > maxOneSide) {
                console.log(
                    execute
                        ? "WARNING: live OI exceeds custody bound M (upgrade succeeded, but keep market restricted until OI <= M and SafeOiCaps.requireSafeOiCaps passes):"
                        : "WARNING: live OI exceeds custody bound M (ClearingHouse upgrade NOT yet executed; keep market restricted until upgraded, OI <= M, and SafeOiCaps.requireSafeOiCaps passes):",
                    vm.toString(mid)
                );
            }
        }
    }

    /// @notice Verifies that a raw wipeout-hole word with bit 127 set is an already-signed negative
    ///         haircut credit (`wipeoutHole(quoteToken) == 0`) rather than a legacy unsigned overflow.
    function verifySignedHolePreflight(address proxyAddr, address quoteToken, uint128 rawHole) public view {
        if (rawHole > uint128(type(int128).max)) {
            (bool okHole, bytes memory retHole) =
                proxyAddr.staticcall(abi.encodeWithSignature("wipeoutHole(address)", quoteToken));
            require(
                okHole && retHole.length == 32 && abi.decode(retHole, (uint256)) == 0,
                "wipeout hole exceeds int128.max: cannot reinterpret as signed int128"
            );
        }
    }
}
