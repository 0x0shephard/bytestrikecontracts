// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IVAMM} from "../src/Interfaces/IVAMM.sol";
import {IndexWiring} from "./IndexWiring.sol";
import {SafeOiCaps} from "./SafeOiCaps.sol";
import {SeedLimits} from "./SeedLimits.sol";
import {ChainGuard} from "./ChainGuard.sol";

/// @title SeedMoreMarkets
/// @notice Phase B for the batch market deployment: reveals every CuOracle price,
///         opens a paired seed long + short on every market (audit M-12), and
///         unpauses each market.
///
/// @dev Sequence (minimises race window):
///        1. For each market, deployer reveals its price, then (if unlisted) lists it
///           (`addMarket`), pauses it (`pauseMarket`), and sets its risk params (`setRiskParams`).
///        2. seed_long does one big USDC.approve + ClearingHouse.deposit.
///        3. seed_short same.
///        4. For each market: deployer.unpause -> seed_long opens long + addMargin -> seed_short opens short + addMargin.
///
/// @dev Sign as the deployer via `--account <keystore-name>`. Required env: SEED_LONG_PK, SEED_SHORT_PK, NONCE_BASE
/// @dev NOTE (R4-S-8): The hardcoded Sepolia constants below point at an older Sepolia deployment whose
///      CuOracle predates 3-arg `commitPrice`. Before running against a fresh Sepolia stack, redeploy
///      with current `DeploySepoliaH100` and update these constants from the refreshed `deployments/sepolia.json`.
contract SeedMoreMarkets is Script {

    address constant CU_ORACLE       = 0x97f557594bA32e51c0eA215B1886111F24E957af;
    address constant REGISTRY        = 0x236b75D39203506ee3180Ef2E1c7460a188C43c6;
    address constant CH              = 0xDf4DDD4019097B335dD507f916984A1A53E40a0d;
    address constant USDC            = 0x947Cc17D8CbC0Fc1E64de138eE4947d3AF9C26EE;
    address constant VAULT           = 0x44345dFCD97973329A88aaE8c1432ea90525Ed13;
    address constant FEE_ROUTER      = 0xBCEA366b30eb1dcAC6968AECcc215E8797553a5e;
    address constant INSURANCE_FUND  = 0x132Ba3d3073FDa7440fb0594210C47eC19087eaD;
    address constant H100_DUMMY_BASE = 0x0000000000000000000000000000000000000001;
    uint16  constant FEE_BPS         = 20;

    uint128 constant SEED_SIZE       = 100e18;          // 100 base units per side per market
    uint256 constant SEED_MARGIN_X18 = 300e18;          // $300 margin per market per side
    uint256 constant DEPOSIT_USDC    = 7_000 * 1e6;     // 7,000 USDC per seed wallet (~$5,700 addMargin + ~$931 open IMR + ~$17 fees across 19 markets on the long seed wallet, which opens first; ~$352 nominal buffer, ~$282 after 1% USDC haircut; higher buffer on the short wallet)

    // Slippage limits: SeedLimits, SEED_SLIPPAGE_BPS from the fill expected at the reserves when each
    // seed trade is sent, so a trade sequenced ahead of it makes it revert instead of filling at a loss.

    struct SeedSpec {
        string  name;
        string  assetSymbol;
        uint256 priceX18;
    }

    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        uint256 seedLongPk  = vm.envUint("SEED_LONG_PK");
        uint256 seedShortPk = vm.envUint("SEED_SHORT_PK");
        bytes32 nonceBase   = vm.envBytes32("NONCE_BASE");

        SeedSpec[] memory s = _buildSpecs();

        console.log("============================================");
        console.log(" Batch seed: ", s.length, "markets");
        console.log("============================================");

        // ── Phase A: for each market, verify L-4 price step, reveal (preserving intentional refreshes,
        //    skipping consumed fresh commits), list & pause unlisted markets with safe H-1 OI caps before
        //    setRiskParams, and reconcile live caps on existing listings.
        //    Note: Sepolia batch seed scripts do not enforce mainnet liquidator/floor launch readiness here. ──
        string memory batchJson = vm.readFile("./deployments/sepolia-batch.json");
        ClearingHouse ch = ClearingHouse(payable(CH));
        address seedLong = vm.addr(seedLongPk);
        address seedShort = vm.addr(seedShortPk);

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();
        for (uint256 i = 0; i < s.length; i++) {
            bytes32 assetId  = keccak256(bytes(s[i].assetSymbol));
            bytes32 nonce    = keccak256(abi.encode(nonceBase, assetId));
            bytes32 marketId = keccak256(bytes(s[i].name));
            IMarketRegistry.Market memory existing = MarketRegistry(REGISTRY).getMarket(marketId);

            if (existing.vamm == address(0)) {
                (
                    address adapter,
                    address vammProxy,
                    uint256 imrBps,
                    uint256 mmrBps,
                    uint256 liqPenaltyBps,
                    uint256 penaltyCap
                ) = _parseBatchMarket(batchJson, i);
                SafeOiCaps.requireSafePriceStep(CuOracle(CU_ORACLE), mmrBps, liqPenaltyBps);
                if (SafeOiCaps.shouldReveal(CuOracle(CU_ORACLE), adapter, assetId, s[i].priceX18, nonce)) {
                    CuOracle(CU_ORACLE).updatePrices(assetId, s[i].priceX18, nonce);
                }
                IndexWiring.requireListable(adapter, REGISTRY);
                MarketRegistry(REGISTRY).addMarket(IMarketRegistry.AddMarketConfig({
                    marketId:      marketId,
                    vamm:          vammProxy,
                    oracle:        adapter,
                    baseAsset:     H100_DUMMY_BASE,
                    quoteToken:    USDC,
                    baseUnit:      1e18,
                    feeBps:        FEE_BPS,
                    feeRouter:     FEE_ROUTER,
                    insuranceFund: INSURANCE_FUND
                }));
                MarketRegistry(REGISTRY).pauseMarket(marketId, true);
                SafeOiCaps.configureSafeOiCaps(ch, marketId, IVAMM(vammProxy), imrBps, liqPenaltyBps);
                ch.setRiskParams(marketId, imrBps, mmrBps, liqPenaltyBps, penaltyCap, 0, 1e18);
            } else {
                (uint256 liveImr, uint256 liveMmr, uint256 livePen,,,) = ch.marketRiskParams(marketId);
                require(liveMmr > 0, "SeedMoreMarkets: live risk params unset");
                SafeOiCaps.requireSafeIndexOracleStep(existing.oracle, liveMmr, livePen);
                if (SafeOiCaps.shouldReveal(CuOracle(CU_ORACLE), existing.oracle, assetId, s[i].priceX18, nonce)) {
                    CuOracle(CU_ORACLE).updatePrices(assetId, s[i].priceX18, nonce);
                }
                SafeOiCaps.reconcileSafeOiCaps(ch, marketId, IVAMM(existing.vamm), liveImr, livePen);
            }
        }
        vm.stopBroadcast();
        console.log("Phase A complete: oracle prices revealed, markets listed/reconciled with safe OI caps");

        bool anyLongPending;
        bool anyShortPending;
        for (uint256 i = 0; i < s.length; i++) {
            bytes32 marketId = keccak256(bytes(s[i].name));
            if (ch.getPosition(seedLong, marketId).size == 0) anyLongPending = true;
            if (ch.getPosition(seedShort, marketId).size == 0) anyShortPending = true;
        }

        // ── Phase B: seed_long tops up USDC only if seeding remains and vault balance < DEPOSIT_USDC ──
        if (anyLongPending) {
            uint256 longBal = ICollateralVault(VAULT).balanceOf(seedLong, USDC);
            if (longBal < DEPOSIT_USDC) {
                uint256 delta = DEPOSIT_USDC - longBal;
                ChainGuard.requireChain(ChainGuard.SEPOLIA);
                vm.startBroadcast(seedLongPk);
                IERC20(USDC).approve(VAULT, delta);
                ch.deposit(USDC, delta);
                vm.stopBroadcast();
                console.log("Phase B complete: seed_long topped up USDC:", delta);
            }
        }

        // ── Phase C: seed_short tops up USDC only if seeding remains and vault balance < DEPOSIT_USDC ──
        if (anyShortPending) {
            uint256 shortBal = ICollateralVault(VAULT).balanceOf(seedShort, USDC);
            if (shortBal < DEPOSIT_USDC) {
                uint256 delta = DEPOSIT_USDC - shortBal;
                ChainGuard.requireChain(ChainGuard.SEPOLIA);
                vm.startBroadcast(seedShortPk);
                IERC20(USDC).approve(VAULT, delta);
                ch.deposit(USDC, delta);
                vm.stopBroadcast();
                console.log("Phase C complete: seed_short topped up USDC:", delta);
            }
        }

        // ── Phase D: per-market unpause + seed long + seed short ──────────────
        for (uint256 i = 0; i < s.length; i++) {
            _seedOne(s[i], seedLongPk, seedShortPk);
        }

        console.log("============================================");
        console.log(" Batch seed complete. All markets active.");
        console.log("============================================");
    }

    function _seedOne(
        SeedSpec memory spec,
        uint256 seedLongPk,
        uint256 seedShortPk
    ) internal {
        bytes32 marketId = keccak256(bytes(spec.name));
        address vamm = SeedLimits.vammOf(REGISTRY, marketId);
        ClearingHouse ch = ClearingHouse(payable(CH));
        address seedLong = vm.addr(seedLongPk);
        address seedShort = vm.addr(seedShortPk);

        // 1. Deployer unpauses the market if paused (caps already reconciled in Phase A).
        if (!MarketRegistry(REGISTRY).isActive(marketId)) {
            ChainGuard.requireChain(ChainGuard.SEPOLIA);
            vm.startBroadcast();
            MarketRegistry(REGISTRY).pauseMarket(marketId, false);
            vm.stopBroadcast();
        }

        // 2. Seed long & short (idempotent per side; reconciles open and margin independently).
        (uint256 liveImr,,,,,) = ch.marketRiskParams(marketId);
        _seedSide(ch, marketId, vamm, spec.priceX18, liveImr, seedLongPk, seedLong, true);
        _seedSide(ch, marketId, vamm, spec.priceX18, liveImr, seedShortPk, seedShort, false);

        console.log(spec.name);
    }

    function _seedSide(
        ClearingHouse ch,
        bytes32 marketId,
        address vamm,
        uint256 refPriceX18,
        uint256 liveImr,
        uint256 seedPk,
        address seedAddr,
        bool isLong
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
                ? SeedLimits.longMaxQuoteIn(vamm, SEED_SIZE, feeBps)
                : SeedLimits.shortMinQuoteOut(vamm, SEED_SIZE, feeBps);
            ch.openPosition(marketId, isLong, SEED_SIZE, limit, SeedLimits.deadline());
        }
        IClearingHouse.PositionView memory afterOpen = ch.getPosition(seedAddr, marketId);
        uint256 want = needOpen ? afterOpen.margin + SEED_MARGIN_X18 : target;
        if (afterOpen.margin < want) {
            ch.addMargin(marketId, want - afterOpen.margin);
        }
        vm.stopBroadcast();
    }

    /// @dev Must mirror DeployMoreMarkets._buildSpecs (name, assetSymbol, priceX18).
    function _buildSpecs() internal pure returns (SeedSpec[] memory s) {
        s = new SeedSpec[](19);
        s[0]  = SeedSpec("A100-PERP",                  "A100",                  176e16);
        s[1]  = SeedSpec("AWS-H100-PERP",              "AWS-H100",              385e16);
        s[2]  = SeedSpec("AWS-H200-PERP",              "AWS-H200",              404e16);
        s[3]  = SeedSpec("AZURE-H100-PERP",            "AZURE-H100",            212e16);
        s[4]  = SeedSpec("B200-PERP",                  "B200",                  715e16);
        s[5]  = SeedSpec("COREWEAVE-H200-PERP",        "COREWEAVE-H200",        1453e16);
        s[6]  = SeedSpec("GCP-H100-PERP",              "GCP-H100",              388e16);
        s[7]  = SeedSpec("GCP-H200-PERP",              "GCP-H200",              660e16);
        s[8]  = SeedSpec("H200-PERP",                  "H200",                  353e16);
        s[9]  = SeedSpec("H100-HyperScalers-PERP",     "H100-HyperScalers",     420e16);
        s[10] = SeedSpec("H100-non-HyperScalers-PERP", "H100-non-HyperScalers", 295e16);
        s[11] = SeedSpec("ORACLE-H200-PERP",           "ORACLE-H200",           647e16);
        s[12] = SeedSpec("T4-PERP",                    "T4",                     45e16);
        s[13] = SeedSpec("H100-GPU-PERP",              "H100-GPU",              375e16);
        s[14] = SeedSpec("ORACLE-H200-PERPETUAL",      "ORACLE_H200_HOUR",      292e16);
        s[15] = SeedSpec("AWS-H200-PERPETUAL",         "AWS_H200_HOUR",         265e16);
        s[16] = SeedSpec("COREWEAVE-H200-PERPETUAL",   "COREWEAVE_H200_HOUR",   257e16);
        s[17] = SeedSpec("GCP-H200-PERPETUAL",         "GCP_H200_HOUR",         455e16);
        s[18] = SeedSpec("AZURE-H200-PERPETUAL",       "AZURE_H200_HOUR",       505e16);
    }

    function _parseBatchMarket(string memory batchJson, uint256 index)
        internal
        pure
        returns (
            address adapter,
            address vammProxy,
            uint256 imrBps,
            uint256 mmrBps,
            uint256 liqPenaltyBps,
            uint256 penaltyCap
        )
    {
        string memory p = string.concat("$['", vm.toString(index), "']");
        adapter = vm.parseJsonAddress(batchJson, string.concat(p, ".adapter"));
        vammProxy = vm.parseJsonAddress(batchJson, string.concat(p, ".vamm"));
        imrBps = vm.parseJsonUint(batchJson, string.concat(p, ".imrBps"));
        mmrBps = vm.parseJsonUint(batchJson, string.concat(p, ".mmrBps"));
        liqPenaltyBps = vm.parseJsonUint(batchJson, string.concat(p, ".liqPenaltyBps"));
        penaltyCap = vm.parseJsonUint(batchJson, string.concat(p, ".penaltyCap"));
    }
}
