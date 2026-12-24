// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {vAMM} from "../src/vAMM.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {IVAMM} from "../src/Interfaces/IVAMM.sol";
import {SeedLimits} from "./SeedLimits.sol";
import {ChainGuard} from "./ChainGuard.sol";
import {IndexWiring} from "./IndexWiring.sol";
import {SafeOiCaps} from "./SafeOiCaps.sol";

interface IMintableERC20 is IERC20 {
    function mint(address to, uint256 amount) external;
}

/// @notice Phase A: repair/complete Sepolia market registration and recommit prices.
/// @dev Run this first, wait at least one block, then run CompleteSepoliaMarketsSeed.
/// @dev NOTE (R4-S-8): The hardcoded Sepolia constants below point at an older Sepolia deployment whose
///      CuOracle predates 3-arg `commitPrice`. Before running against a fresh Sepolia stack, redeploy
///      with current `DeploySepoliaH100` and update these constants from the refreshed `deployments/sepolia.json`.
contract CompleteSepoliaMarkets is Script {
    address constant CU_ORACLE      = 0x97f557594bA32e51c0eA215B1886111F24E957af;
    address constant REGISTRY       = 0x236b75D39203506ee3180Ef2E1c7460a188C43c6;
    address constant CH             = 0xDf4DDD4019097B335dD507f916984A1A53E40a0d;
    address constant USDC           = 0x947Cc17D8CbC0Fc1E64de138eE4947d3AF9C26EE;
    address constant FEE_ROUTER     = 0xBCEA366b30eb1dcAC6968AECcc215E8797553a5e;
    address constant INSURANCE_FUND = 0x132Ba3d3073FDa7440fb0594210C47eC19087eaD;
    address constant VAMM_IMPL      = 0xC943C963DAFc8043E349a9191D4c567f2CB693AA;
    address constant DUMMY_BASE     = 0x0000000000000000000000000000000000000001;
    bytes32 constant H100_ASSET_ID  = keccak256("H100");
    uint256 constant H100_PRICE_X18 = 422e16;
    string constant PENDING_PATH    = "./deployments/sepolia-complete-pending.json";

    uint256 constant INITIAL_BASE_RESERVE = 10_000e18;
    uint128 constant LIQUIDITY = 1e24;
    uint16 constant FEE_BPS = 20; // market fee; the vAMM fee is fixed at 0 and its 10 bps moved here
    uint256 constant FR_MAX_BPS_PER_HOUR = 100;
    uint256 constant K_FUNDING_X18 = 1e18;
    // NOTE (CuOracle cadence): on a MarketRegistry deployed from the current sources, a CuOracleAdapter
    // with a non-zero maxAge is only accepted when its CuOracle names that registry
    // (CuOracle.setMarketRegistry, oracle owner) and
    // max(minTimeInterval, minCommitRevealDelay) + minCommitRevealDelay <= maxAge, and
    // 2 * minCommitRevealDelay < min(handoverPriceBound(), maxAge / 2) (the anchor publisher's reveal window).
    // Run that wiring before this script; the registry call below reverts otherwise.
    uint256 constant CU_ORACLE_MAX_AGE = 12 hours;

    struct Spec {
        string name;
        string assetSymbol;
        uint256 priceX18;
        uint256 imrBps;
        uint256 mmrBps;
        uint256 liqPenaltyBps;
        uint256 penaltyCap;
        bool replacement;
    }

    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        bytes32 nonceBase = vm.envBytes32("NONCE_BASE");
        require(nonceBase != bytes32(0), "NONCE_BASE=0");

        Spec[] memory specs = _buildSpecs();

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();

        _pauseBrokenOriginals();

        // Commit H100 refresh to match CompleteSepoliaMarketsSeed's Phase B reveal.
        bytes32 h100Nonce = _h100Nonce(nonceBase);
        CuOracle(CU_ORACLE).commitPrice(
            H100_ASSET_ID, keccak256(abi.encodePacked(H100_PRICE_X18, h100Nonce)), block.timestamp + 15 minutes
        );

        string memory serializedPending;
        bool hasPending;
        for (uint256 i = 0; i < specs.length; i++) {
            (address adapter, address vammProxy) = _prepareMarket(specs[i], nonceBase);
            if (adapter != address(0)) {
                vm.serializeAddress("pending", string.concat(specs[i].name, "_adapter"), adapter);
                serializedPending = vm.serializeAddress("pending", string.concat(specs[i].name, "_vamm"), vammProxy);
                hasPending = true;
            }
        }

        vm.stopBroadcast();

        if (hasPending) {
            vm.writeJson(serializedPending, PENDING_PATH);
            console.log("Wrote pending unlisted market addresses to:", PENDING_PATH);
        }

        console.log("Phase A complete: markets prepared/paused and oracle prices committed.");
        console.log("Wait >= CuOracle.minCommitRevealDelay on-chain, then run CompleteSepoliaMarketsSeed.");
    }

    function _pauseBrokenOriginals() internal {
        _pauseIfBroken("B200-PERP");
        _pauseIfBroken("H200-PERP");
        _pauseIfBroken("H100-non-HyperScalers-PERP");
    }

    function _pauseIfBroken(string memory name) internal {
        bytes32 marketId = keccak256(bytes(name));
        IMarketRegistry.Market memory market = MarketRegistry(REGISTRY).getMarket(marketId);
        if (market.vamm == address(0)) return;
        if (_hasCode(market.vamm)) return;
        console.log("Broken market cannot be paused through registry:", name);
    }

    function _prepareMarket(Spec memory spec, bytes32 nonceBase) internal returns (address adapter, address vammProxy) {
        bytes32 marketId = keccak256(bytes(spec.name));
        bytes32 assetId = keccak256(bytes(spec.assetSymbol));

        IMarketRegistry.Market memory existing = MarketRegistry(REGISTRY).getMarket(marketId);
        bool exists = existing.vamm != address(0);

        if (exists) {
            require(_hasCode(existing.vamm), "existing vAMM has no code");
            if (!existing.paused) {
                MarketRegistry(REGISTRY).pauseMarket(marketId, true);
            }
        } else {
            SafeOiCaps.requireSafePriceStep(CuOracle(CU_ORACLE), spec.mmrBps, spec.liqPenaltyBps);
            SafeOiCaps.requireSafeOracleCadence(CU_ORACLE, CU_ORACLE_MAX_AGE);
            _registerAssetIfNeeded(assetId);
            adapter = address(new CuOracleAdapter(CU_ORACLE, assetId, CU_ORACLE_MAX_AGE));
            vammProxy = _deployVamm(adapter, spec.priceX18);
            vAMM(vammProxy).setRegistry(REGISTRY);
            // L-14: addMarket requires a live revealed index price within 5% of initial mark.
            // Listing, pause, and setRiskParams run in CompleteSepoliaMarketsSeed right after reveal.
            console.log("Prepared unlisted market (listing deferred to Phase B after reveal):", spec.name);
        }

        bytes32 nonce = _nonce(nonceBase, marketId, assetId);
        CuOracle(CU_ORACLE).commitPrice(assetId, keccak256(abi.encodePacked(spec.priceX18, nonce)), block.timestamp + 15 minutes);
        console.log("Committed price:", spec.name);
    }

    function _registerAssetIfNeeded(bytes32 assetId) internal {
        if (!CuOracle(CU_ORACLE).supportedAssets(assetId)) {
            CuOracle(CU_ORACLE).registerAsset(assetId);
        }
    }

    function _deployVamm(address adapter, uint256 priceX18) internal returns (address) {
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (CH, adapter, priceX18, INITIAL_BASE_RESERVE, LIQUIDITY, 0, FR_MAX_BPS_PER_HOUR, K_FUNDING_X18)
        );
        return address(new ERC1967Proxy(VAMM_IMPL, init));
    }

    function _hasCode(address target) internal view returns (bool ok) {
        uint256 size;
        assembly {
            size := extcodesize(target)
        }
        ok = size > 0;
    }

    function _nonce(bytes32 nonceBase, bytes32 marketId, bytes32 assetId) internal pure returns (bytes32) {
        return keccak256(abi.encode(nonceBase, marketId, assetId, "bytestrike-sepolia-complete-v1"));
    }

    function _h100Nonce(bytes32 nonceBase) internal pure returns (bytes32) {
        return keccak256(abi.encode(nonceBase, H100_ASSET_ID, "bytestrike-sepolia-h100-refresh-v1"));
    }

    function _buildSpecs() internal pure returns (Spec[] memory s) {
        s = new Spec[](19);
        s[0] = Spec("A100-PERP", "A100", 176e16, 1000, 500, 250, 1000e18, false);
        s[1] = Spec("AWS-H100-PERP", "AWS-H100", 385e16, 1000, 500, 250, 1000e18, false);
        s[2] = Spec("AWS-H200-PERP", "AWS-H200", 404e16, 1000, 500, 250, 1000e18, false);
        s[3] = Spec("AZURE-H100-PERP", "AZURE-H100", 212e16, 1000, 500, 250, 1000e18, false);
        s[4] = Spec("COREWEAVE-H200-PERP", "COREWEAVE-H200", 1453e16, 1000, 500, 250, 1000e18, false);
        s[5] = Spec("GCP-H100-PERP", "GCP-H100", 388e16, 1000, 500, 250, 1000e18, false);
        s[6] = Spec("GCP-H200-PERP", "GCP-H200", 660e16, 1000, 500, 250, 1000e18, false);
        s[7] = Spec("ORACLE-H200-PERP", "ORACLE-H200", 647e16, 1000, 500, 250, 1000e18, false);
        s[8] = Spec("T4-PERP", "T4", 45e16, 1000, 500, 250, 1000e18, false);
        // MMR 3.5%: MMR - penalty must be at least ClearingHouse.MIN_LIQUIDATION_BAND_BPS (1%)
        s[9] = Spec("H100-GPU-PERP", "H100-GPU", 375e16, 1000, 350, 200, 10000e18, false);
        s[10] = Spec("H100-HyperScalers-PERP", "H100-HyperScalers", 420e16, 1000, 500, 250, 1000e18, false);
        s[11] = Spec("ORACLE-H200-PERPETUAL", "ORACLE_H200_HOUR", 292e16, 1000, 500, 250, 1000e18, false);
        s[12] = Spec("AWS-H200-PERPETUAL", "AWS_H200_HOUR", 265e16, 1000, 500, 250, 1000e18, false);
        s[13] = Spec("COREWEAVE-H200-PERPETUAL", "COREWEAVE_H200_HOUR", 257e16, 1000, 500, 250, 1000e18, false);
        s[14] = Spec("GCP-H200-PERPETUAL", "GCP_H200_HOUR", 455e16, 1000, 500, 250, 1000e18, false);
        s[15] = Spec("AZURE-H200-PERPETUAL", "AZURE_H200_HOUR", 505e16, 1000, 500, 250, 1000e18, false);
        s[16] = Spec("B200-PERP-V2", "B200", 715e16, 1000, 500, 250, 1000e18, true);
        s[17] = Spec("H200-PERP-V2", "H200", 353e16, 1000, 500, 250, 1000e18, true);
        s[18] = Spec("H100-non-HyperScalers-PERP-V2", "H100-non-HyperScalers", 295e16, 1000, 500, 250, 1000e18, true);
    }
}

/// @notice Phase B: reveal prices, seed balanced OI, and unpause the completed markets.
contract CompleteSepoliaMarketsSeed is Script {
    address constant CU_ORACLE = 0x97f557594bA32e51c0eA215B1886111F24E957af;
    address constant REGISTRY = 0x236b75D39203506ee3180Ef2E1c7460a188C43c6;
    address constant CH = 0xDf4DDD4019097B335dD507f916984A1A53E40a0d;
    address constant USDC = 0x947Cc17D8CbC0Fc1E64de138eE4947d3AF9C26EE;
    address constant VAULT = 0x44345dFCD97973329A88aaE8c1432ea90525Ed13;
    address constant FEE_ROUTER = 0xBCEA366b30eb1dcAC6968AECcc215E8797553a5e;
    address constant INSURANCE_FUND = 0x132Ba3d3073FDa7440fb0594210C47eC19087eaD;
    address constant DUMMY_BASE = 0x0000000000000000000000000000000000000001;
    uint16 constant FEE_BPS = 20;
    string constant PENDING_PATH = "./deployments/sepolia-complete-pending.json";
    bytes32 constant H100_ASSET_ID = keccak256("H100");
    uint256 constant H100_PRICE_X18 = 422e16;

    uint128 constant SEED_SIZE = 100e18;
    uint256 constant SEED_MARGIN_X18 = 300e18;
    uint256 constant DEPOSIT_USDC = 10_000e6;
    // Seed slippage limits come from SeedLimits (10 bps = SEED_SLIPPAGE_BPS, finding 65): a preceding
    // trade that moves the fee-adjusted fill beyond the 10-bps tolerance causes the seed trade to revert;
    // fills within tolerance remain executable.

    struct SeedSpec {
        string name;
        string assetSymbol;
        uint256 priceX18;
        uint256 imrBps;
        uint256 mmrBps;
        uint256 liqPenaltyBps;
        uint256 penaltyCap;
    }

    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        uint256 seedLongPk = vm.envUint("SEED_LONG_PK");
        uint256 seedShortPk = vm.envUint("SEED_SHORT_PK");
        uint256 seedLongPk2 = vm.envUint("SEED_LONG_PK_2");
        uint256 seedShortPk2 = vm.envUint("SEED_SHORT_PK_2");
        bytes32 nonceBase = vm.envBytes32("NONCE_BASE");
        require(nonceBase != bytes32(0), "NONCE_BASE=0");

        SeedSpec[] memory specs = _buildSpecs();
        ClearingHouse ch = ClearingHouse(payable(CH));
        address seedLong = vm.addr(seedLongPk);
        address seedShort = vm.addr(seedShortPk);
        address seedLong2 = vm.addr(seedLongPk2);
        address seedShort2 = vm.addr(seedShortPk2);
        require(
            seedLong != seedShort && seedLong != seedLong2 && seedLong != seedShort2
                && seedShort != seedLong2 && seedShort != seedShort2 && seedLong2 != seedShort2,
            "CompleteSepoliaMarketsSeed: seed wallets must be distinct"
        );

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();
        address h100Adapter = MarketRegistry(REGISTRY).getMarket(keccak256("H100-PERP")).oracle;
        if (SafeOiCaps.shouldReveal(CuOracle(CU_ORACLE), h100Adapter, H100_ASSET_ID, H100_PRICE_X18, _h100Nonce(nonceBase))) {
            CuOracle(CU_ORACLE).updatePrices(H100_ASSET_ID, H100_PRICE_X18, _h100Nonce(nonceBase));
        }
        for (uint256 i = 0; i < specs.length; i++) {
            _revealOne(specs[i], nonceBase);
        }
        for (uint256 i = 0; i < specs.length; i++) {
            _listOrReconcile(specs[i]);
        }
        vm.stopBroadcast();
        console.log("Prices revealed and markets listed/reconciled.");

        bytes32[] memory planL1 = new bytes32[](specs.length);
        bytes32[] memory planS1 = new bytes32[](specs.length);
        bytes32[] memory planL2 = new bytes32[](specs.length);
        bytes32[] memory planS2 = new bytes32[](specs.length);
        uint256 nL1; uint256 nS1; uint256 nL2; uint256 nS2;
        bool needL1; bool needS1; bool needL2; bool needS2;
        for (uint256 i = 0; i < specs.length; i++) {
            bytes32 marketId = keccak256(bytes(specs[i].name));
            (, address lAddr) = SafeOiCaps.resolveSeedWallet(ch, marketId, seedLongPk, seedLong, seedLongPk2, seedLong2);
            (, address sAddr) = SafeOiCaps.resolveSeedWallet(ch, marketId, seedShortPk, seedShort, seedShortPk2, seedShort2);
            if (ch.getPosition(lAddr, marketId).size == 0) {
                if (lAddr == seedLong) { planL1[nL1++] = marketId; needL1 = true; }
                else { planL2[nL2++] = marketId; needL2 = true; }
            }
            if (ch.getPosition(sAddr, marketId).size == 0) {
                if (sAddr == seedShort) { planS1[nS1++] = marketId; needS1 = true; }
                else { planS2[nS2++] = marketId; needS2 = true; }
            }
        }
        SafeOiCaps.requireSeedSlotCapacity(ch, MarketRegistry(REGISTRY), seedLong, planL1, nL1);
        SafeOiCaps.requireSeedSlotCapacity(ch, MarketRegistry(REGISTRY), seedShort, planS1, nS1);
        SafeOiCaps.requireSeedSlotCapacity(ch, MarketRegistry(REGISTRY), seedLong2, planL2, nL2);
        SafeOiCaps.requireSeedSlotCapacity(ch, MarketRegistry(REGISTRY), seedShort2, planS2, nS2);

        if (needL1) _topUpCompleteWallet(ch, seedLongPk, seedLong);
        if (needS1) _topUpCompleteWallet(ch, seedShortPk, seedShort);
        if (needL2) _topUpCompleteWallet(ch, seedLongPk2, seedLong2);
        if (needS2) _topUpCompleteWallet(ch, seedShortPk2, seedShort2);

        for (uint256 i = 0; i < specs.length; i++) {
            bytes32 marketId = keccak256(bytes(specs[i].name));
            (uint256 lPk,) = SafeOiCaps.resolveSeedWallet(ch, marketId, seedLongPk, seedLong, seedLongPk2, seedLong2);
            (uint256 sPk,) = SafeOiCaps.resolveSeedWallet(ch, marketId, seedShortPk, seedShort, seedShortPk2, seedShort2);
            _seedOne(specs[i], lPk, sPk);
        }

        console.log("Phase B complete: markets seeded and unpaused.");
    }

    function _topUpCompleteWallet(ClearingHouse ch, uint256 pk, address wallet) internal {
        uint256 bal = ICollateralVault(VAULT).balanceOf(wallet, USDC);
        if (bal < DEPOSIT_USDC) {
            uint256 delta = DEPOSIT_USDC - bal;
            ChainGuard.requireChain(ChainGuard.SEPOLIA);
            vm.startBroadcast(pk);
            IERC20(USDC).approve(VAULT, delta);
            ch.deposit(USDC, delta);
            vm.stopBroadcast();
        }
    }

    function _revealOne(SeedSpec memory spec, bytes32 nonceBase) internal {
        bytes32 marketId = keccak256(bytes(spec.name));
        bytes32 assetId = keccak256(bytes(spec.assetSymbol));
        bytes32 nonce = _nonce(nonceBase, marketId, assetId);
        address adapter = MarketRegistry(REGISTRY).getMarket(marketId).oracle;
        if (adapter == address(0)) {
            string memory pendingJson = vm.readFile(PENDING_PATH);
            adapter = vm.parseJsonAddress(pendingJson, string.concat("$['", spec.name, "_adapter']"));
        }
        if (SafeOiCaps.shouldReveal(CuOracle(CU_ORACLE), adapter, assetId, spec.priceX18, nonce)) {
            CuOracle(CU_ORACLE).updatePrices(assetId, spec.priceX18, nonce);
        }
    }

    function _listOrReconcile(SeedSpec memory spec) internal {
        bytes32 marketId = keccak256(bytes(spec.name));
        ClearingHouse ch = ClearingHouse(payable(CH));
        IMarketRegistry.Market memory existing = MarketRegistry(REGISTRY).getMarket(marketId);
        if (existing.vamm != address(0)) {
            (uint256 liveImr, uint256 liveMmr, uint256 livePen,,,) = ch.marketRiskParams(marketId);
            require(liveMmr > 0, "CompleteSepoliaMarketsSeed: live risk params unset");
            SafeOiCaps.requireSafeIndexOracleStep(existing.oracle, liveMmr, livePen);
            SafeOiCaps.reconcileSafeOiCaps(ch, marketId, IVAMM(existing.vamm), liveImr, livePen);
            return;
        }
        string memory pendingJson = vm.readFile(PENDING_PATH);
        address adapter = vm.parseJsonAddress(pendingJson, string.concat("$['", spec.name, "_adapter']"));
        address vammProxy = vm.parseJsonAddress(pendingJson, string.concat("$['", spec.name, "_vamm']"));
        require(adapter.code.length != 0 && vammProxy.code.length != 0, "pending market contract has no code");
        SafeOiCaps.requireSafePriceStep(CuOracle(CU_ORACLE), spec.mmrBps, spec.liqPenaltyBps);
        SafeOiCaps.requireSafeAdapterCadence(CU_ORACLE, adapter);
        IndexWiring.requireListable(adapter, REGISTRY);
        MarketRegistry(REGISTRY).addMarket(IMarketRegistry.AddMarketConfig({
            marketId: marketId,
            vamm: vammProxy,
            oracle: adapter,
            baseAsset: DUMMY_BASE,
            quoteToken: USDC,
            baseUnit: 1e18,
            feeBps: FEE_BPS,
            feeRouter: FEE_ROUTER,
            insuranceFund: INSURANCE_FUND
        }));
        MarketRegistry(REGISTRY).pauseMarket(marketId, true);
        SafeOiCaps.configureSafeOiCaps(ch, marketId, IVAMM(vammProxy), spec.imrBps, spec.liqPenaltyBps);
        ch.setRiskParams(
            marketId,
            spec.imrBps,
            spec.mmrBps,
            spec.liqPenaltyBps,
            spec.penaltyCap,
            0,
            1e18
        );
        console.log("Listed market after reveal:", spec.name);
    }

    function _seedOne(SeedSpec memory spec, uint256 seedLongPk, uint256 seedShortPk) internal {
        bytes32 marketId = keccak256(bytes(spec.name));
        address seedVamm = SeedLimits.vammOf(REGISTRY, marketId);
        ClearingHouse ch = ClearingHouse(payable(CH));
        address seedLong = vm.addr(seedLongPk);
        address seedShort = vm.addr(seedShortPk);

        if (!MarketRegistry(REGISTRY).isActive(marketId)) {
            ChainGuard.requireChain(ChainGuard.SEPOLIA);
            vm.startBroadcast();
            MarketRegistry(REGISTRY).pauseMarket(marketId, false);
            vm.stopBroadcast();
        }

        (uint256 liveImr,,,,,) = ch.marketRiskParams(marketId);
        IClearingHouse.PositionView memory lPos = ch.getPosition(seedLong, marketId);
        IClearingHouse.PositionView memory sPos = ch.getPosition(seedShort, marketId);
        uint128 longSize;
        uint128 shortSize;
        if (lPos.size == 0 && sPos.size == 0) {
            uint128 paired = SafeOiCaps.pairedSeedSize(ch, marketId, SEED_SIZE);
            SafeOiCaps.requireSeedSizeBounds(ch, marketId, paired);
            longSize = paired;
            shortSize = paired;
        } else if (lPos.size == 0) {
            uint128 matchS = uint128(uint256(sPos.size > 0 ? sPos.size : -sPos.size));
            longSize = SafeOiCaps.singleLegSeedSize(ch, marketId, true, matchS);
            require(longSize == matchS, "SepoliaSeedBase: insufficient cap headroom to match existing short leg");
            SafeOiCaps.requireSeedSizeBounds(ch, marketId, longSize);
        } else if (sPos.size == 0) {
            uint128 matchL = uint128(uint256(lPos.size > 0 ? lPos.size : -lPos.size));
            shortSize = SafeOiCaps.singleLegSeedSize(ch, marketId, false, matchL);
            require(shortSize == matchL, "SepoliaSeedBase: insufficient cap headroom to match existing long leg");
            SafeOiCaps.requireSeedSizeBounds(ch, marketId, shortSize);
        }
        _seedSideComplete(ch, marketId, seedVamm, spec.priceX18, liveImr, seedLongPk, seedLong, true, longSize);
        _seedSideComplete(ch, marketId, seedVamm, spec.priceX18, liveImr, seedShortPk, seedShort, false, shortSize);

        console.log("Seeded/skipped:", spec.name);
    }

    function _seedSideComplete(
        ClearingHouse ch,
        bytes32 marketId,
        address seedVamm,
        uint256 refPriceX18,
        uint256 liveImr,
        uint256 seedPk,
        address seedAddr,
        bool isLong,
        uint128 openSize
    ) internal {
        IClearingHouse.PositionView memory pos = ch.getPosition(seedAddr, marketId);
        uint256 target = SafeOiCaps.seedMarginTarget(pos, isLong, refPriceX18, liveImr, SEED_MARGIN_X18);
        bool needOpen = pos.size == 0;
        bool needMargin = needOpen || pos.margin < target;
        if (!needOpen && !needMargin) return;

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast(seedPk);
        if (needOpen) {
            uint256 feeBps = SeedLimits.feeBpsOf(REGISTRY, marketId);
            uint256 limit = isLong
                ? SeedLimits.longMaxQuoteIn(seedVamm, openSize, feeBps)
                : SeedLimits.shortMinQuoteOut(seedVamm, openSize, feeBps);
            ch.openPosition(marketId, isLong, openSize, limit, SeedLimits.deadline());
        }
        IClearingHouse.PositionView memory afterOpen = ch.getPosition(seedAddr, marketId);
        uint256 want = needOpen ? afterOpen.margin + SEED_MARGIN_X18 : target;
        if (afterOpen.margin < want) {
            ch.addMargin(marketId, want - afterOpen.margin);
        }
        vm.stopBroadcast();
    }

    function _nonce(bytes32 nonceBase, bytes32 marketId, bytes32 assetId) internal pure returns (bytes32) {
        return keccak256(abi.encode(nonceBase, marketId, assetId, "bytestrike-sepolia-complete-v1"));
    }

    function _h100Nonce(bytes32 nonceBase) internal pure returns (bytes32) {
        return keccak256(abi.encode(nonceBase, H100_ASSET_ID, "bytestrike-sepolia-h100-refresh-v1"));
    }

    function _buildSpecs() internal pure returns (SeedSpec[] memory s) {
        s = new SeedSpec[](19);
        s[0] = SeedSpec("A100-PERP", "A100", 176e16, 1000, 500, 250, 1000e18);
        s[1] = SeedSpec("AWS-H100-PERP", "AWS-H100", 385e16, 1000, 500, 250, 1000e18);
        s[2] = SeedSpec("AWS-H200-PERP", "AWS-H200", 404e16, 1000, 500, 250, 1000e18);
        s[3] = SeedSpec("AZURE-H100-PERP", "AZURE-H100", 212e16, 1000, 500, 250, 1000e18);
        s[4] = SeedSpec("COREWEAVE-H200-PERP", "COREWEAVE-H200", 1453e16, 1000, 500, 250, 1000e18);
        s[5] = SeedSpec("GCP-H100-PERP", "GCP-H100", 388e16, 1000, 500, 250, 1000e18);
        s[6] = SeedSpec("GCP-H200-PERP", "GCP-H200", 660e16, 1000, 500, 250, 1000e18);
        s[7] = SeedSpec("ORACLE-H200-PERP", "ORACLE-H200", 647e16, 1000, 500, 250, 1000e18);
        s[8] = SeedSpec("T4-PERP", "T4", 45e16, 1000, 500, 250, 1000e18);
        s[9] = SeedSpec("H100-GPU-PERP", "H100-GPU", 375e16, 1000, 350, 200, 10000e18);
        s[10] = SeedSpec("H100-HyperScalers-PERP", "H100-HyperScalers", 420e16, 1000, 500, 250, 1000e18);
        s[11] = SeedSpec("ORACLE-H200-PERPETUAL", "ORACLE_H200_HOUR", 292e16, 1000, 500, 250, 1000e18);
        s[12] = SeedSpec("AWS-H200-PERPETUAL", "AWS_H200_HOUR", 265e16, 1000, 500, 250, 1000e18);
        s[13] = SeedSpec("COREWEAVE-H200-PERPETUAL", "COREWEAVE_H200_HOUR", 257e16, 1000, 500, 250, 1000e18);
        s[14] = SeedSpec("GCP-H200-PERPETUAL", "GCP_H200_HOUR", 455e16, 1000, 500, 250, 1000e18);
        s[15] = SeedSpec("AZURE-H200-PERPETUAL", "AZURE_H200_HOUR", 505e16, 1000, 500, 250, 1000e18);
        s[16] = SeedSpec("B200-PERP-V2", "B200", 715e16, 1000, 500, 250, 1000e18);
        s[17] = SeedSpec("H200-PERP-V2", "H200", 353e16, 1000, 500, 250, 1000e18);
        s[18] = SeedSpec("H100-non-HyperScalers-PERP-V2", "H100-non-HyperScalers", 295e16, 1000, 500, 250, 1000e18);
    }
}

/// @notice Targeted recommit for the final replacement market if a partial broadcast
/// dropped its CuOracle commit.
contract CommitH100NonHyperScalersV2 is Script {
    address constant CU_ORACLE = 0x97f557594bA32e51c0eA215B1886111F24E957af;
    bytes32 constant MARKET_ID = keccak256("H100-non-HyperScalers-PERP-V2");
    bytes32 constant ASSET_ID = keccak256("H100-non-HyperScalers");
    uint256 constant PRICE_X18 = 295e16;

    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        bytes32 nonceBase = vm.envBytes32("NONCE_BASE");
        bytes32 nonce = keccak256(abi.encode(nonceBase, MARKET_ID, ASSET_ID, "bytestrike-sepolia-complete-v1"));
        bytes32 commitment = keccak256(abi.encodePacked(PRICE_X18, nonce));

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();
        CuOracle(CU_ORACLE).commitPrice(ASSET_ID, commitment, block.timestamp + 15 minutes);
        vm.stopBroadcast();
    }
}

/// @notice Refreshes the original H100 oracle so seed wallets with existing
/// H100-PERP positions can settle funding while new markets are seeded.
contract CommitH100Refresh is Script {
    address constant CU_ORACLE = 0x97f557594bA32e51c0eA215B1886111F24E957af;
    bytes32 constant H100_ASSET_ID = keccak256("H100");
    uint256 constant H100_PRICE_X18 = 422e16;

    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        bytes32 nonceBase = vm.envBytes32("NONCE_BASE");
        bytes32 nonce = keccak256(abi.encode(nonceBase, H100_ASSET_ID, "bytestrike-sepolia-h100-refresh-v1"));
        bytes32 commitment = keccak256(abi.encodePacked(H100_PRICE_X18, nonce));

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();
        CuOracle(CU_ORACLE).commitPrice(H100_ASSET_ID, commitment, block.timestamp + 15 minutes);
        vm.stopBroadcast();
    }
}

/// @notice Recommits original H100 plus every completed market price in one short pass.
contract CommitAllSepoliaPrices is Script {
    address constant CU_ORACLE = 0x97f557594bA32e51c0eA215B1886111F24E957af;
    bytes32 constant H100_ASSET_ID = keccak256("H100");
    uint256 constant H100_PRICE_X18 = 422e16;

    struct SeedSpec {
        string name;
        string assetSymbol;
        uint256 priceX18;
        uint256 imrBps;
        uint256 mmrBps;
        uint256 liqPenaltyBps;
        uint256 penaltyCap;
    }

    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        bytes32 nonceBase = vm.envBytes32("NONCE_BASE");
        SeedSpec[] memory specs = _buildSpecs();

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();
        _commit(H100_ASSET_ID, H100_PRICE_X18, _h100Nonce(nonceBase));
        for (uint256 i = 0; i < specs.length; i++) {
            bytes32 marketId = keccak256(bytes(specs[i].name));
            bytes32 assetId = keccak256(bytes(specs[i].assetSymbol));
            _commit(assetId, specs[i].priceX18, _nonce(nonceBase, marketId, assetId));
        }
        vm.stopBroadcast();
    }

    function _commit(bytes32 assetId, uint256 priceX18, bytes32 nonce) internal {
        CuOracle(CU_ORACLE).commitPrice(assetId, keccak256(abi.encodePacked(priceX18, nonce)), block.timestamp + 15 minutes);
    }

    function _nonce(bytes32 nonceBase, bytes32 marketId, bytes32 assetId) internal pure returns (bytes32) {
        return keccak256(abi.encode(nonceBase, marketId, assetId, "bytestrike-sepolia-complete-v1"));
    }

    function _h100Nonce(bytes32 nonceBase) internal pure returns (bytes32) {
        return keccak256(abi.encode(nonceBase, H100_ASSET_ID, "bytestrike-sepolia-h100-refresh-v1"));
    }

    function _buildSpecs() internal pure returns (SeedSpec[] memory s) {
        s = new SeedSpec[](19);
        s[0] = SeedSpec("A100-PERP", "A100", 176e16, 1000, 500, 250, 1000e18);
        s[1] = SeedSpec("AWS-H100-PERP", "AWS-H100", 385e16, 1000, 500, 250, 1000e18);
        s[2] = SeedSpec("AWS-H200-PERP", "AWS-H200", 404e16, 1000, 500, 250, 1000e18);
        s[3] = SeedSpec("AZURE-H100-PERP", "AZURE-H100", 212e16, 1000, 500, 250, 1000e18);
        s[4] = SeedSpec("COREWEAVE-H200-PERP", "COREWEAVE-H200", 1453e16, 1000, 500, 250, 1000e18);
        s[5] = SeedSpec("GCP-H100-PERP", "GCP-H100", 388e16, 1000, 500, 250, 1000e18);
        s[6] = SeedSpec("GCP-H200-PERP", "GCP-H200", 660e16, 1000, 500, 250, 1000e18);
        s[7] = SeedSpec("ORACLE-H200-PERP", "ORACLE-H200", 647e16, 1000, 500, 250, 1000e18);
        s[8] = SeedSpec("T4-PERP", "T4", 45e16, 1000, 500, 250, 1000e18);
        s[9] = SeedSpec("H100-GPU-PERP", "H100-GPU", 375e16, 1000, 350, 200, 10000e18);
        s[10] = SeedSpec("H100-HyperScalers-PERP", "H100-HyperScalers", 420e16, 1000, 500, 250, 1000e18);
        s[11] = SeedSpec("ORACLE-H200-PERPETUAL", "ORACLE_H200_HOUR", 292e16, 1000, 500, 250, 1000e18);
        s[12] = SeedSpec("AWS-H200-PERPETUAL", "AWS_H200_HOUR", 265e16, 1000, 500, 250, 1000e18);
        s[13] = SeedSpec("COREWEAVE-H200-PERPETUAL", "COREWEAVE_H200_HOUR", 257e16, 1000, 500, 250, 1000e18);
        s[14] = SeedSpec("GCP-H200-PERPETUAL", "GCP_H200_HOUR", 455e16, 1000, 500, 250, 1000e18);
        s[15] = SeedSpec("AZURE-H200-PERPETUAL", "AZURE_H200_HOUR", 505e16, 1000, 500, 250, 1000e18);
        s[16] = SeedSpec("B200-PERP-V2", "B200", 715e16, 1000, 500, 250, 1000e18);
        s[17] = SeedSpec("H200-PERP-V2", "H200", 353e16, 1000, 500, 250, 1000e18);
        s[18] = SeedSpec("H100-non-HyperScalers-PERP-V2", "H100-non-HyperScalers", 295e16, 1000, 500, 250, 1000e18);
    }
}

abstract contract SepoliaSeedBase is Script {
    address constant CU_ORACLE = 0x97f557594bA32e51c0eA215B1886111F24E957af;
    address constant REGISTRY = 0x236b75D39203506ee3180Ef2E1c7460a188C43c6;
    address constant CH = 0xDf4DDD4019097B335dD507f916984A1A53E40a0d;
    address constant USDC = 0x947Cc17D8CbC0Fc1E64de138eE4947d3AF9C26EE;
    address constant VAULT = 0x44345dFCD97973329A88aaE8c1432ea90525Ed13;
    bytes32 constant H100_ASSET_ID = keccak256("H100");
    uint256 constant H100_PRICE_X18 = 422e16;

    uint128 constant SEED_SIZE = 100e18;
    uint256 constant SEED_MARGIN_X18 = 300e18;
    uint256 constant TARGET_SEED_COLLATERAL_X18 = 10_000e18;
    // Seed slippage limits come from SeedLimits (10 bps = SEED_SLIPPAGE_BPS, finding 65): a preceding
    // trade that moves the fee-adjusted fill beyond the 10-bps tolerance causes the seed trade to revert;
    // fills within tolerance remain executable.

    struct SeedSpec {
        string name;
        string assetSymbol;
        uint256 priceX18;
        uint256 imrBps;
        uint256 mmrBps;
        uint256 liqPenaltyBps;
        uint256 penaltyCap;
    }

    function _revealAll(bytes32 nonceBase) internal {
        SeedSpec[] memory specs = _buildSpecs();
        address h100Adapter = MarketRegistry(REGISTRY).getMarket(keccak256("H100-PERP")).oracle;
        if (SafeOiCaps.shouldReveal(CuOracle(CU_ORACLE), h100Adapter, H100_ASSET_ID, H100_PRICE_X18, _h100Nonce(nonceBase))) {
            CuOracle(CU_ORACLE).updatePrices(H100_ASSET_ID, H100_PRICE_X18, _h100Nonce(nonceBase));
        }
        for (uint256 i = 0; i < specs.length; i++) {
            bytes32 marketId = keccak256(bytes(specs[i].name));
            bytes32 assetId = keccak256(bytes(specs[i].assetSymbol));
            bytes32 nonce = _nonce(nonceBase, marketId, assetId);
            address adapter = MarketRegistry(REGISTRY).getMarket(marketId).oracle;
            if (SafeOiCaps.shouldReveal(CuOracle(CU_ORACLE), adapter, assetId, specs[i].priceX18, nonce)) {
                CuOracle(CU_ORACLE).updatePrices(assetId, specs[i].priceX18, nonce);
            }
        }
    }

    function _ensureSeedDeposit(address user) internal {
        uint256 currentX18 = ICollateralVault(VAULT).getTokenValueX18(
            USDC,
            ICollateralVault(VAULT).balanceOf(user, USDC)
        );
        if (currentX18 >= TARGET_SEED_COLLATERAL_X18) return;

        uint256 shortfallX18 = TARGET_SEED_COLLATERAL_X18 - currentX18;
        uint256 depositAmount = (shortfallX18 * 1e6) / 1e18;
        if (depositAmount == 0) depositAmount = 1;

        IERC20(USDC).approve(VAULT, depositAmount);
        ClearingHouse(payable(CH)).deposit(USDC, depositAmount);
    }

    function _seedRange(
        uint256 start,
        uint256 end,
        uint256 seedLongPk,
        uint256 seedShortPk,
        uint256 seedLongPk2,
        uint256 seedShortPk2
    ) internal {
        SeedSpec[] memory specs = _buildSpecs();
        if (end > specs.length) end = specs.length;
        address l1 = vm.addr(seedLongPk);
        address s1 = vm.addr(seedShortPk);
        address l2 = vm.addr(seedLongPk2);
        address s2 = vm.addr(seedShortPk2);
        require(
            l1 != s1 && l1 != l2 && l1 != s2 && s1 != l2 && s1 != s2 && l2 != s2,
            "SepoliaSeedBase: seed wallets must be distinct"
        );
        ClearingHouse ch = ClearingHouse(payable(CH));
        uint256 len = end > start ? end - start : 0;
        bytes32[] memory planL1 = new bytes32[](len);
        bytes32[] memory planS1 = new bytes32[](len);
        bytes32[] memory planL2 = new bytes32[](len);
        bytes32[] memory planS2 = new bytes32[](len);
        uint256 nL1; uint256 nS1; uint256 nL2; uint256 nS2;
        for (uint256 i = start; i < end; i++) {
            bytes32 mid = keccak256(bytes(specs[i].name));
            (, address lAddr) = SafeOiCaps.resolveSeedWallet(ch, mid, seedLongPk, l1, seedLongPk2, l2);
            (, address sAddr) = SafeOiCaps.resolveSeedWallet(ch, mid, seedShortPk, s1, seedShortPk2, s2);
            if (lAddr == l1) planL1[nL1++] = mid; else planL2[nL2++] = mid;
            if (sAddr == s1) planS1[nS1++] = mid; else planS2[nS2++] = mid;
        }
        SafeOiCaps.requireSeedSlotCapacity(ch, MarketRegistry(REGISTRY), l1, planL1, nL1);
        SafeOiCaps.requireSeedSlotCapacity(ch, MarketRegistry(REGISTRY), s1, planS1, nS1);
        SafeOiCaps.requireSeedSlotCapacity(ch, MarketRegistry(REGISTRY), l2, planL2, nL2);
        SafeOiCaps.requireSeedSlotCapacity(ch, MarketRegistry(REGISTRY), s2, planS2, nS2);

        for (uint256 i = start; i < end; i++) {
            bytes32 mid = keccak256(bytes(specs[i].name));
            (uint256 lPk,) = SafeOiCaps.resolveSeedWallet(ch, mid, seedLongPk, l1, seedLongPk2, l2);
            (uint256 sPk,) = SafeOiCaps.resolveSeedWallet(ch, mid, seedShortPk, s1, seedShortPk2, s2);
            _seedOne(specs[i], lPk, sPk);
        }
    }

    function _seedOne(SeedSpec memory spec, uint256 seedLongPk, uint256 seedShortPk) internal {
        bytes32 marketId = keccak256(bytes(spec.name));
        IMarketRegistry.Market memory market = MarketRegistry(REGISTRY).getMarket(marketId);
        require(market.vamm != address(0), "missing market");
        address seedVamm = market.vamm;
        address seedLong = vm.addr(seedLongPk);
        address seedShort = vm.addr(seedShortPk);
        ClearingHouse ch = ClearingHouse(payable(CH));

        (uint256 liveImr, uint256 liveMmr, uint256 livePen,,,) = ch.marketRiskParams(marketId);
        require(liveMmr > 0, "SepoliaSeedBase: live risk params unset");
        SafeOiCaps.requireSafeIndexOracleStep(market.oracle, liveMmr, livePen);

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();
        SafeOiCaps.reconcileSafeOiCaps(ch, marketId, IVAMM(seedVamm), liveImr, livePen);
        if (!MarketRegistry(REGISTRY).isActive(marketId)) {
            MarketRegistry(REGISTRY).pauseMarket(marketId, false);
        }
        vm.stopBroadcast();

        (uint128 longSize, uint128 shortSize) = _resolveSepoliaSeedSizes(ch, marketId, seedLong, seedShort);

        _seedSideBase(ch, marketId, seedVamm, spec.priceX18, liveImr, seedLongPk, seedLong, true, longSize);
        _seedSideBase(ch, marketId, seedVamm, spec.priceX18, liveImr, seedShortPk, seedShort, false, shortSize);

        console.log("Seeded/skipped:", spec.name);
    }

    function _resolveSepoliaSeedSizes(ClearingHouse ch, bytes32 marketId, address seedLong, address seedShort)
        internal
        view
        returns (uint128 longSize, uint128 shortSize)
    {
        int256 lSize = ch.getPosition(seedLong, marketId).size;
        int256 sSize = ch.getPosition(seedShort, marketId).size;
        if (lSize == 0 && sSize == 0) {
            uint128 paired = SafeOiCaps.pairedSeedSize(ch, marketId, SEED_SIZE);
            SafeOiCaps.requireSeedSizeBounds(ch, marketId, paired);
            return (paired, paired);
        }
        if (lSize == 0) {
            uint128 matchS = uint128(uint256(sSize > 0 ? sSize : -sSize));
            longSize = SafeOiCaps.singleLegSeedSize(ch, marketId, true, matchS);
            require(longSize == matchS, "SepoliaSeedBase: insufficient cap headroom to match existing short leg");
            SafeOiCaps.requireSeedSizeBounds(ch, marketId, longSize);
        } else if (sSize == 0) {
            uint128 matchL = uint128(uint256(lSize > 0 ? lSize : -lSize));
            shortSize = SafeOiCaps.singleLegSeedSize(ch, marketId, false, matchL);
            require(shortSize == matchL, "SepoliaSeedBase: insufficient cap headroom to match existing long leg");
            SafeOiCaps.requireSeedSizeBounds(ch, marketId, shortSize);
        }
    }

    function _seedSideBase(
        ClearingHouse ch,
        bytes32 marketId,
        address seedVamm,
        uint256 refPriceX18,
        uint256 liveImr,
        uint256 seedPk,
        address seedAddr,
        bool isLong,
        uint128 openSize
    ) internal {
        IClearingHouse.PositionView memory pos = ch.getPosition(seedAddr, marketId);
        uint256 target = SafeOiCaps.seedMarginTarget(pos, isLong, refPriceX18, liveImr, SEED_MARGIN_X18);
        bool needOpen = pos.size == 0;
        bool needMargin = needOpen || pos.margin < target;
        if (!needOpen && !needMargin) return;

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast(seedPk);
        if (needOpen) {
            uint256 feeBps = SeedLimits.feeBpsOf(REGISTRY, marketId);
            uint256 limit = isLong
                ? SeedLimits.longMaxQuoteIn(seedVamm, openSize, feeBps)
                : SeedLimits.shortMinQuoteOut(seedVamm, openSize, feeBps);
            ch.openPosition(marketId, isLong, openSize, limit, SeedLimits.deadline());
        }
        IClearingHouse.PositionView memory afterOpen = ch.getPosition(seedAddr, marketId);
        uint256 want = needOpen ? afterOpen.margin + SEED_MARGIN_X18 : target;
        if (afterOpen.margin < want) {
            ch.addMargin(marketId, want - afterOpen.margin);
        }
        vm.stopBroadcast();
    }

    function _nonce(bytes32 nonceBase, bytes32 marketId, bytes32 assetId) internal pure returns (bytes32) {
        return keccak256(abi.encode(nonceBase, marketId, assetId, "bytestrike-sepolia-complete-v1"));
    }

    function _h100Nonce(bytes32 nonceBase) internal pure returns (bytes32) {
        return keccak256(abi.encode(nonceBase, H100_ASSET_ID, "bytestrike-sepolia-h100-refresh-v1"));
    }

    function _buildSpecs() internal pure returns (SeedSpec[] memory s) {
        s = new SeedSpec[](19);
        s[0] = SeedSpec("A100-PERP", "A100", 176e16, 1000, 500, 250, 1000e18);
        s[1] = SeedSpec("AWS-H100-PERP", "AWS-H100", 385e16, 1000, 500, 250, 1000e18);
        s[2] = SeedSpec("AWS-H200-PERP", "AWS-H200", 404e16, 1000, 500, 250, 1000e18);
        s[3] = SeedSpec("AZURE-H100-PERP", "AZURE-H100", 212e16, 1000, 500, 250, 1000e18);
        s[4] = SeedSpec("COREWEAVE-H200-PERP", "COREWEAVE-H200", 1453e16, 1000, 500, 250, 1000e18);
        s[5] = SeedSpec("GCP-H100-PERP", "GCP-H100", 388e16, 1000, 500, 250, 1000e18);
        s[6] = SeedSpec("GCP-H200-PERP", "GCP-H200", 660e16, 1000, 500, 250, 1000e18);
        s[7] = SeedSpec("ORACLE-H200-PERP", "ORACLE-H200", 647e16, 1000, 500, 250, 1000e18);
        s[8] = SeedSpec("T4-PERP", "T4", 45e16, 1000, 500, 250, 1000e18);
        s[9] = SeedSpec("H100-GPU-PERP", "H100-GPU", 375e16, 1000, 350, 200, 10000e18);
        s[10] = SeedSpec("H100-HyperScalers-PERP", "H100-HyperScalers", 420e16, 1000, 500, 250, 1000e18);
        s[11] = SeedSpec("ORACLE-H200-PERPETUAL", "ORACLE_H200_HOUR", 292e16, 1000, 500, 250, 1000e18);
        s[12] = SeedSpec("AWS-H200-PERPETUAL", "AWS_H200_HOUR", 265e16, 1000, 500, 250, 1000e18);
        s[13] = SeedSpec("COREWEAVE-H200-PERPETUAL", "COREWEAVE_H200_HOUR", 257e16, 1000, 500, 250, 1000e18);
        s[14] = SeedSpec("GCP-H200-PERPETUAL", "GCP_H200_HOUR", 455e16, 1000, 500, 250, 1000e18);
        s[15] = SeedSpec("AZURE-H200-PERPETUAL", "AZURE_H200_HOUR", 505e16, 1000, 500, 250, 1000e18);
        s[16] = SeedSpec("B200-PERP-V2", "B200", 715e16, 1000, 500, 250, 1000e18);
        s[17] = SeedSpec("H200-PERP-V2", "H200", 353e16, 1000, 500, 250, 1000e18);
        s[18] = SeedSpec("H100-non-HyperScalers-PERP-V2", "H100-non-HyperScalers", 295e16, 1000, 500, 250, 1000e18);
    }
}

contract SeedSepoliaMarketFreshByIndex is SepoliaSeedBase {
    uint256 constant SECP256K1_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
    uint256 constant GAS_FLOAT = 0.00001 ether;

    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        uint256 index = vm.envUint("SEED_INDEX");
        bytes32 nonceBase = vm.envBytes32("NONCE_BASE");

        SeedSpec[] memory specs = _buildSpecs();
        require(index < specs.length, "bad index");

        SeedSpec memory spec = specs[index];
        bytes32 marketId = keccak256(bytes(spec.name));
        IMarketRegistry.Market memory market = MarketRegistry(REGISTRY).getMarket(marketId);
        require(market.vamm != address(0), "missing market");
        ClearingHouse ch = ClearingHouse(payable(CH));
        (uint256 liveImr, uint256 liveMmr, uint256 livePen,,,) = ch.marketRiskParams(marketId);
        require(liveMmr > 0, "SeedSepoliaMarketFreshByIndex: live risk params unset");
        SafeOiCaps.requireSafeIndexOracleStep(market.oracle, liveMmr, livePen);

        bytes32 walletSalt = vm.envOr("SEED_WALLET_SALT", bytes32(0));
        if (walletSalt == bytes32(0)) {
            console.log("WARNING: SEED_WALLET_SALT unset; falling back to NONCE_BASE for fresh seed wallet derivation");
            walletSalt = nonceBase;
        }
        uint256 freshLongPk = _freshPk(walletSalt, index, true);
        uint256 freshShortPk = _freshPk(walletSalt, index, false);
        address freshLong = vm.addr(freshLongPk);
        address freshShort = vm.addr(freshShortPk);

        IClearingHouse.PositionView memory longPos = ch.getPosition(freshLong, marketId);
        IClearingHouse.PositionView memory shortPos = ch.getPosition(freshShort, marketId);
        uint256 longTarget = SafeOiCaps.seedMarginTarget(longPos, true, spec.priceX18, liveImr, SEED_MARGIN_X18);
        uint256 shortTarget = SafeOiCaps.seedMarginTarget(shortPos, false, spec.priceX18, liveImr, SEED_MARGIN_X18);
        bool needLongOpen = vAMM(market.vamm).totalLongOI() < SEED_SIZE && longPos.size == 0;
        bool needShortOpen = vAMM(market.vamm).totalShortOI() < SEED_SIZE && shortPos.size == 0;
        bool needLongMargin = needLongOpen || (longPos.size != 0 && longPos.margin < longTarget);
        bool needShortMargin = needShortOpen || (shortPos.size != 0 && shortPos.margin < shortTarget);

        if (!needLongOpen && !needShortOpen && !needLongMargin && !needShortMargin) {
            ChainGuard.requireChain(ChainGuard.SEPOLIA);
            vm.startBroadcast();
            SafeOiCaps.reconcileSafeOiCaps(ch, marketId, IVAMM(market.vamm), liveImr, livePen);
            if (!MarketRegistry(REGISTRY).isActive(marketId)) {
                MarketRegistry(REGISTRY).pauseMarket(marketId, false);
            }
            vm.stopBroadcast();
            console.log("Already seeded (reconciled/unpaused):", spec.name);
            return;
        }

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();
        SafeOiCaps.reconcileSafeOiCaps(ch, marketId, IVAMM(market.vamm), liveImr, livePen);
        if (needLongOpen || needLongMargin) _fundFreshWallet(freshLong);
        if (needShortOpen || needShortMargin) _fundFreshWallet(freshShort);
        if (!MarketRegistry(REGISTRY).isActive(marketId)) {
            MarketRegistry(REGISTRY).pauseMarket(marketId, false);
        }
        vm.stopBroadcast();

        address seedVamm = SeedLimits.vammOf(REGISTRY, marketId);
        uint128 longOpenSize;
        uint128 shortOpenSize;
        if (needLongOpen && needShortOpen) {
            uint128 paired = SafeOiCaps.pairedSeedSize(ch, marketId, SEED_SIZE);
            SafeOiCaps.requireSeedSizeBounds(ch, marketId, paired);
            longOpenSize = paired;
            shortOpenSize = paired;
        } else if (needLongOpen) {
            uint128 targetL = shortPos.size != 0
                ? uint128(uint256(shortPos.size > 0 ? shortPos.size : -shortPos.size))
                : SEED_SIZE;
            longOpenSize = SafeOiCaps.singleLegSeedSize(ch, marketId, true, targetL);
            if (shortPos.size != 0) {
                require(longOpenSize == targetL, "SeedSepoliaMarketFreshByIndex: insufficient cap headroom to match short leg");
            }
            SafeOiCaps.requireSeedSizeBounds(ch, marketId, longOpenSize);
        } else if (needShortOpen) {
            uint128 targetS = longPos.size != 0
                ? uint128(uint256(longPos.size > 0 ? longPos.size : -longPos.size))
                : SEED_SIZE;
            shortOpenSize = SafeOiCaps.singleLegSeedSize(ch, marketId, false, targetS);
            if (longPos.size != 0) {
                require(shortOpenSize == targetS, "SeedSepoliaMarketFreshByIndex: insufficient cap headroom to match long leg");
            }
            SafeOiCaps.requireSeedSizeBounds(ch, marketId, shortOpenSize);
        }

        if (needLongOpen || needLongMargin) {
            ChainGuard.requireChain(ChainGuard.SEPOLIA);
            vm.startBroadcast(freshLongPk);
            _ensureSeedDeposit(freshLong);
            if (needLongOpen) {
                ch.openPosition(marketId, true, longOpenSize, SeedLimits.longMaxQuoteIn(seedVamm, longOpenSize, SeedLimits.feeBpsOf(REGISTRY, marketId)), SeedLimits.deadline());
            }
            IClearingHouse.PositionView memory afterLong = ch.getPosition(freshLong, marketId);
            uint256 wantLong = needLongOpen ? afterLong.margin + SEED_MARGIN_X18 : longTarget;
            if (afterLong.margin < wantLong) ch.addMargin(marketId, wantLong - afterLong.margin);
            vm.stopBroadcast();
        }

        if (needShortOpen || needShortMargin) {
            ChainGuard.requireChain(ChainGuard.SEPOLIA);
            vm.startBroadcast(freshShortPk);
            _ensureSeedDeposit(freshShort);
            if (needShortOpen) {
                ch.openPosition(marketId, false, shortOpenSize, SeedLimits.shortMinQuoteOut(seedVamm, shortOpenSize, SeedLimits.feeBpsOf(REGISTRY, marketId)), SeedLimits.deadline());
            }
            IClearingHouse.PositionView memory afterShort = ch.getPosition(freshShort, marketId);
            uint256 wantShort = needShortOpen ? afterShort.margin + SEED_MARGIN_X18 : shortTarget;
            if (afterShort.margin < wantShort) ch.addMargin(marketId, wantShort - afterShort.margin);
            vm.stopBroadcast();
        }

        console.log("Fresh seeded:", spec.name);
        console.log("  long:", freshLong);
        console.log("  short:", freshShort);
    }

    function _fundFreshWallet(address wallet) internal {
        if (wallet.balance < GAS_FLOAT) {
            (bool ok,) = payable(wallet).call{value: GAS_FLOAT - wallet.balance}("");
            require(ok, "eth fund failed");
        }
        uint256 currentVaultX18 = ICollateralVault(VAULT).getTokenValueX18(
            USDC,
            ICollateralVault(VAULT).balanceOf(wallet, USDC)
        );
        if (currentVaultX18 < TARGET_SEED_COLLATERAL_X18) {
            uint256 needUsdc = ((TARGET_SEED_COLLATERAL_X18 - currentVaultX18) * 1e6) / 1e18;
            if (needUsdc == 0) needUsdc = 1;
            uint256 walletBal = IERC20(USDC).balanceOf(wallet);
            if (walletBal < needUsdc) {
                IMintableERC20(USDC).mint(wallet, needUsdc - walletBal);
            }
        }
    }

    function _freshPk(bytes32 walletSalt, uint256 index, bool isLong) internal pure returns (uint256) {
        uint256 raw = uint256(keccak256(abi.encode(walletSalt, index, isLong, "bytestrike-sepolia-fresh-seed-v1")));
        return (raw % (SECP256K1_N - 1)) + 1;
    }

    /// @notice Exposed deterministic seed-wallet key derivation (using `SEED_WALLET_SALT` when set,
    ///         falling back to `NONCE_BASE`) for regression verification.
    function deriveFreshPk(bytes32 walletSalt, bytes32 nonceBase, uint256 index, bool isLong)
        external
        pure
        returns (uint256)
    {
        return _freshPk(walletSalt != bytes32(0) ? walletSalt : nonceBase, index, isLong);
    }
}

contract RevealSepoliaPrices is SepoliaSeedBase {
    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        bytes32 nonceBase = vm.envBytes32("NONCE_BASE");

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();
        _revealAll(nonceBase);
        vm.stopBroadcast();
    }
}

contract RevealSepoliaReplacementPrices is SepoliaSeedBase {
    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        bytes32 nonceBase = vm.envBytes32("NONCE_BASE");

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();
        _revealOne(nonceBase, "B200-PERP-V2", "B200", 715e16);
        _revealOne(nonceBase, "H200-PERP-V2", "H200", 353e16);
        _revealOne(nonceBase, "H100-non-HyperScalers-PERP-V2", "H100-non-HyperScalers", 295e16);
        vm.stopBroadcast();
    }

    function _revealOne(bytes32 nonceBase, string memory marketName, string memory assetSymbol, uint256 priceX18) internal {
        bytes32 marketId = keccak256(bytes(marketName));
        bytes32 assetId = keccak256(bytes(assetSymbol));
        bytes32 nonce = _nonce(nonceBase, marketId, assetId);
        address adapter = MarketRegistry(REGISTRY).getMarket(marketId).oracle;
        if (SafeOiCaps.shouldReveal(CuOracle(CU_ORACLE), adapter, assetId, priceX18, nonce)) {
            CuOracle(CU_ORACLE).updatePrices(assetId, priceX18, nonce);
        }
    }
}

contract CommitRemainingSepoliaPrices is Script {
    address constant CU_ORACLE = 0x97f557594bA32e51c0eA215B1886111F24E957af;

    struct SeedSpec {
        string name;
        string assetSymbol;
        uint256 priceX18;
    }

    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        bytes32 nonceBase = vm.envBytes32("NONCE_BASE");
        SeedSpec[5] memory specs = _remainingSpecs();

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();
        for (uint256 i = 0; i < specs.length; i++) {
            bytes32 marketId = keccak256(bytes(specs[i].name));
            bytes32 assetId = keccak256(bytes(specs[i].assetSymbol));
            bytes32 nonce = _nonce(nonceBase, marketId, assetId);
            CuOracle(CU_ORACLE).commitPrice(assetId, keccak256(abi.encodePacked(specs[i].priceX18, nonce)), block.timestamp + 15 minutes);
        }
        vm.stopBroadcast();
    }

    function _remainingSpecs() internal pure returns (SeedSpec[5] memory s) {
        s[0] = SeedSpec("GCP-H200-PERPETUAL", "GCP_H200_HOUR", 455e16);
        s[1] = SeedSpec("AZURE-H200-PERPETUAL", "AZURE_H200_HOUR", 505e16);
        s[2] = SeedSpec("B200-PERP-V2", "B200", 715e16);
        s[3] = SeedSpec("H200-PERP-V2", "H200", 353e16);
        s[4] = SeedSpec("H100-non-HyperScalers-PERP-V2", "H100-non-HyperScalers", 295e16);
    }

    function _nonce(bytes32 nonceBase, bytes32 marketId, bytes32 assetId) internal pure returns (bytes32) {
        return keccak256(abi.encode(nonceBase, marketId, assetId, "bytestrike-sepolia-complete-v1"));
    }
}

contract RevealRemainingSepoliaPrices is Script {
    address constant CU_ORACLE = 0x97f557594bA32e51c0eA215B1886111F24E957af;
    address constant REGISTRY = 0x236b75D39203506ee3180Ef2E1c7460a188C43c6;

    struct SeedSpec {
        string name;
        string assetSymbol;
        uint256 priceX18;
    }

    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        bytes32 nonceBase = vm.envBytes32("NONCE_BASE");
        SeedSpec[5] memory specs = _remainingSpecs();

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();
        for (uint256 i = 0; i < specs.length; i++) {
            bytes32 marketId = keccak256(bytes(specs[i].name));
            bytes32 assetId = keccak256(bytes(specs[i].assetSymbol));
            bytes32 nonce = _nonce(nonceBase, marketId, assetId);
            address adapter = MarketRegistry(REGISTRY).getMarket(marketId).oracle;
            if (SafeOiCaps.shouldReveal(CuOracle(CU_ORACLE), adapter, assetId, specs[i].priceX18, nonce)) {
                CuOracle(CU_ORACLE).updatePrices(assetId, specs[i].priceX18, nonce);
            }
        }
        vm.stopBroadcast();
    }

    function _remainingSpecs() internal pure returns (SeedSpec[5] memory s) {
        s[0] = SeedSpec("GCP-H200-PERPETUAL", "GCP_H200_HOUR", 455e16);
        s[1] = SeedSpec("AZURE-H200-PERPETUAL", "AZURE_H200_HOUR", 505e16);
        s[2] = SeedSpec("B200-PERP-V2", "B200", 715e16);
        s[3] = SeedSpec("H200-PERP-V2", "H200", 353e16);
        s[4] = SeedSpec("H100-non-HyperScalers-PERP-V2", "H100-non-HyperScalers", 295e16);
    }

    function _nonce(bytes32 nonceBase, bytes32 marketId, bytes32 assetId) internal pure returns (bytes32) {
        return keccak256(abi.encode(nonceBase, marketId, assetId, "bytestrike-sepolia-complete-v1"));
    }
}

contract PrepareSepoliaSeedWallets is SepoliaSeedBase {
    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        uint256 seedLongPk = vm.envUint("SEED_LONG_PK");
        uint256 seedShortPk = vm.envUint("SEED_SHORT_PK");
        uint256 seedLongPk2 = vm.envUint("SEED_LONG_PK_2");
        uint256 seedShortPk2 = vm.envUint("SEED_SHORT_PK_2");

        address seedLong = vm.addr(seedLongPk);
        address seedShort = vm.addr(seedShortPk);
        address seedLong2 = vm.addr(seedLongPk2);
        address seedShort2 = vm.addr(seedShortPk2);
        require(
            seedLong != seedShort && seedLong != seedLong2 && seedLong != seedShort2
                && seedShort != seedLong2 && seedShort != seedShort2 && seedLong2 != seedShort2,
            "All 4 seed wallets (Pair 1 & Pair 2) must be distinct"
        );

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast(seedLongPk);
        _ensureSeedDeposit(seedLong);
        vm.stopBroadcast();

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast(seedShortPk);
        _ensureSeedDeposit(seedShort);
        vm.stopBroadcast();

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast(seedLongPk2);
        _ensureSeedDeposit(seedLong2);
        vm.stopBroadcast();

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast(seedShortPk2);
        _ensureSeedDeposit(seedShort2);
        vm.stopBroadcast();
    }
}

contract SeedSepoliaMarkets0_5 is SepoliaSeedBase {
    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        _seedRange(0, 5, vm.envUint("SEED_LONG_PK"), vm.envUint("SEED_SHORT_PK"), vm.envUint("SEED_LONG_PK_2"), vm.envUint("SEED_SHORT_PK_2"));
    }
}

contract SeedSepoliaMarketByIndex is SepoliaSeedBase {
    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        uint256 index = vm.envUint("SEED_INDEX");
        _seedRange(index, index + 1, vm.envUint("SEED_LONG_PK"), vm.envUint("SEED_SHORT_PK"), vm.envUint("SEED_LONG_PK_2"), vm.envUint("SEED_SHORT_PK_2"));
    }
}

contract SeedSepoliaMarkets5_10 is SepoliaSeedBase {
    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        _seedRange(5, 10, vm.envUint("SEED_LONG_PK"), vm.envUint("SEED_SHORT_PK"), vm.envUint("SEED_LONG_PK_2"), vm.envUint("SEED_SHORT_PK_2"));
    }
}

contract SeedSepoliaMarkets10_15 is SepoliaSeedBase {
    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        _seedRange(10, 15, vm.envUint("SEED_LONG_PK"), vm.envUint("SEED_SHORT_PK"), vm.envUint("SEED_LONG_PK_2"), vm.envUint("SEED_SHORT_PK_2"));
    }
}

contract SeedSepoliaMarkets15_19 is SepoliaSeedBase {
    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        _seedRange(15, 19, vm.envUint("SEED_LONG_PK"), vm.envUint("SEED_SHORT_PK"), vm.envUint("SEED_LONG_PK_2"), vm.envUint("SEED_SHORT_PK_2"));
    }
}
