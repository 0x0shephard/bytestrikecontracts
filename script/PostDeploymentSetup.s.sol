// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import "forge-std/Script.sol";
import {DeployConfig} from "./DeployConfig.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {vAMM} from "../src/vAMM.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {IVAMM} from "../src/Interfaces/IVAMM.sol";
import {IndexWiring} from "./IndexWiring.sol";
import {SafeOiCaps} from "./SafeOiCaps.sol";

/// @title PostDeploymentSetup
/// @notice Configures ByteStrike protocol after initial deployment
/// @dev Run this after deploying all contracts and obtaining token addresses
contract PostDeploymentSetup is Script, DeployConfig {

    // Replace these with your deployed contract addresses
    address constant ORACLE = address(0); // Replace with deployed collateral Oracle
    address constant INDEX_ORACLE = address(0); // Replace with deployed listable index oracle adapter (IOracle + IOracleHistory); push oracles lacking maxPriceMoveBps() are rejected by SafeOiCaps.requireSafeIndexOracleStep
    address constant MARKET_REGISTRY = address(0); // Replace with deployed MarketRegistry
    address constant COLLATERAL_VAULT = address(0); // Replace with deployed CollateralVault
    address constant INSURANCE_FUND = address(0); // Replace with deployed InsuranceFund
    address constant FEE_ROUTER = address(0); // Replace with deployed FeeRouter
    address constant VAMM_PROXY = address(0); // Replace with deployed vAMM proxy

    // Replace these with your token addresses
    address constant USDC = address(0); // Replace with USDC address
    address constant WETH = address(0); // Replace with WETH address
    address constant WBTC = address(0); // Replace with WBTC address

    // Placeholder for ClearingHouse (deploy this first)
    address constant CLEARING_HOUSE = address(0); // Replace with deployed ClearingHouse

    function run() external {
        require(ORACLE != address(0), "Set ORACLE address");
        require(COLLATERAL_VAULT != address(0), "Set COLLATERAL_VAULT address");
        require(MARKET_REGISTRY != address(0), "Set MARKET_REGISTRY address");
        require(USDC != address(0), "Set USDC address");
        require(WETH != address(0), "Set WETH address");
        require(WBTC != address(0), "Set WBTC address");

        console.log("Starting post-deployment setup...");
        console.log("Caller:", msg.sender);

        CollateralVault vault = CollateralVault(COLLATERAL_VAULT);
        MarketRegistry registry = MarketRegistry(MARKET_REGISTRY);
        // I-7: verify configured ORACLE and ClearingHouse bindings BEFORE broadcasting any mutations
        require(ORACLE == vault.oracle(), "PostDeploymentSetup: ORACLE != vault.oracle()");
        if (CLEARING_HOUSE != address(0)) {
            _requireClearingHouseBindings(vault, registry, CLEARING_HOUSE);
        }

        vm.startBroadcast();

        // ===== 1. Register Collateral Tokens =====
        console.log("\n=== Registering Collateral Tokens ===");

        // Register USDC
        CollateralParams memory usdcParams = getUSDCCollateralParams();
        vault.registerCollateral(ICollateralVault.CollateralConfig({
            token: USDC,
            baseUnit: usdcParams.baseUnit,
            haircutBps: usdcParams.haircutBps,
            liqIncentiveBps: usdcParams.liqIncentiveBps,
            cap: usdcParams.cap,
            accountCap: usdcParams.accountCap,
            enabled: usdcParams.enabled,
            depositPaused: usdcParams.depositPaused,
            withdrawPaused: usdcParams.withdrawPaused,
            oracleSymbol: usdcParams.oracleSymbol
        }));
        console.log("USDC collateral registered");

        // Register WETH
        CollateralParams memory wethParams = getWETHCollateralParams();
        vault.registerCollateral(ICollateralVault.CollateralConfig({
            token: WETH,
            baseUnit: wethParams.baseUnit,
            haircutBps: wethParams.haircutBps,
            liqIncentiveBps: wethParams.liqIncentiveBps,
            cap: wethParams.cap,
            accountCap: wethParams.accountCap,
            enabled: wethParams.enabled,
            depositPaused: wethParams.depositPaused,
            withdrawPaused: wethParams.withdrawPaused,
            oracleSymbol: wethParams.oracleSymbol
        }));
        console.log("WETH collateral registered");

        // Register WBTC
        CollateralParams memory wbtcParams = getWBTCCollateralParams();
        vault.registerCollateral(ICollateralVault.CollateralConfig({
            token: WBTC,
            baseUnit: wbtcParams.baseUnit,
            haircutBps: wbtcParams.haircutBps,
            liqIncentiveBps: wbtcParams.liqIncentiveBps,
            cap: wbtcParams.cap,
            accountCap: wbtcParams.accountCap,
            enabled: wbtcParams.enabled,
            depositPaused: wbtcParams.depositPaused,
            withdrawPaused: wbtcParams.withdrawPaused,
            oracleSymbol: wbtcParams.oracleSymbol
        }));
        console.log("WBTC collateral registered");

        // ===== 2. Wire ClearingHouse and vAMM BEFORE addMarket (S-6) =====
        if (CLEARING_HOUSE != address(0)) {
            console.log("\n=== Setting ClearingHouse ===");
            if (vault.clearinghouse() == address(0)) {
                vault.setClearinghouse(CLEARING_HOUSE);
                console.log("ClearingHouse set in CollateralVault");
            }
            if (registry.clearingHouse() == address(0)) {
                registry.setClearingHouse(CLEARING_HOUSE);
                console.log("ClearingHouse set in MarketRegistry");
            }
        } else {
            console.log("\n  Skipping ClearingHouse setup - not deployed yet");
        }

        // ===== 3. Add Market (if ClearingHouse and vAMM are deployed) =====
        bool addedMarket;
        if (CLEARING_HOUSE != address(0) && VAMM_PROXY != address(0)) {
            console.log("\n=== Setting Up ETH-PERP Market ===");
            require(INDEX_ORACLE != address(0), "Set INDEX_ORACLE address");
            addedMarket = registry.getMarket(keccak256("ETH-PERP")).vamm == address(0);
            _setupMarket(
                registry,
                ClearingHouse(payable(CLEARING_HOUSE)),
                VAMM_PROXY,
                INDEX_ORACLE,
                FEE_ROUTER,
                INSURANCE_FUND,
                WETH,
                USDC,
                true
            );
            if (addedMarket) {
                console.log("ETH-PERP added");
            } else {
                // Note: "verified existing" is also logged when ETH-PERP was already listed without
                // risk parameters and `_setupMarket` just configured its risk params/caps; for an
                // existing market, oracle, feeRouter, and insuranceFund are not re-compared against env inputs.
                console.log("ETH-PERP verified existing");
            }
        } else {
            console.log("\n  Skipping market creation - ClearingHouse or vAMM not set");
        }

        vm.stopBroadcast();

        console.log("\n========================================");
        console.log("Post-Deployment Setup Complete!");
        console.log("========================================");
        console.log("Configured:");
        console.log("Collateral tokens registered (USDC, WETH, WBTC)");
        if (CLEARING_HOUSE != address(0)) {
            console.log("ClearingHouse configured");
            if (VAMM_PROXY != address(0)) {
                if (addedMarket) {
                    console.log("ETH-PERP added");
                } else {
                    // See note above: also covers a pre-listed market whose risk params/caps were just
                    // initialized, without re-checking oracle/feeRouter/insuranceFund against env inputs.
                    console.log("ETH-PERP verified existing");
                }
            }
        } else {
            console.log("ClearingHouse not configured (deploy it first)");
        }
        console.log("\n  Remember to:");
        console.log("1. Seed the InsuranceFund and set vAMM reserve floors (OI caps are configured automatically when ETH-PERP is added above; review/tighten if needed)");
        console.log("2. Whitelist liquidators (setWhitelistedLiquidator), start the funding keeper, verify launch readiness, and only then unpause ETH-PERP if paused");
        console.log("3. Test trading functionality");
        console.log("4. Hand ownership/admin authority to the multisigs (MultisigKeyCutover)");
        console.log("========================================\n");
    }

    /// @dev Preflight check: before broadcasting any mutations, verify vault and registry are either
    ///      unbound or already bound to `chAddr` so a mismatched CLEARING_HOUSE aborts cleanly.
    function _requireClearingHouseBindings(
        CollateralVault vault,
        MarketRegistry registry,
        address chAddr
    ) internal view {
        address vaultCh = vault.clearinghouse();
        require(
            vaultCh == address(0) || vaultCh == chAddr,
            "PostDeploymentSetup: vault.clearinghouse != CLEARING_HOUSE"
        );
        address regCh = registry.clearingHouse();
        require(
            regCh == address(0) || regCh == chAddr,
            "PostDeploymentSetup: registry.clearingHouse != CLEARING_HOUSE"
        );
    }

    /// @dev Wires vAMM, lists ETH-PERP on `registry`, configures safe H-1 OI caps BEFORE setting
    ///      risk params (1000/500/200 bps, $1,000 cap, 1e15 min position size) and 300 bps liquidation
    ///      price band (300 + 200 <= 500). Preserves the 8-argument signature for tests.
    function _setupMarket(
        MarketRegistry registry,
        ClearingHouse ch,
        address vammProxy,
        address indexOracle,
        address feeRouter,
        address insuranceFund,
        address weth,
        address usdc
    ) internal {
        _setupMarket(registry, ch, vammProxy, indexOracle, feeRouter, insuranceFund, weth, usdc, false);
    }

    /// @dev When `pauseIfNotReady` is true (used by `run()`), pauses the market immediately after
    ///      `addMarket` and BEFORE `setRiskParams` (zero tradable gap, since `mmrBps == 0` reverts
    ///      `RiskParamsNotSet`) whenever no liquidator is whitelisted or vAMM reserve floors are unset.
    function _setupMarket(
        MarketRegistry registry,
        ClearingHouse ch,
        address vammProxy,
        address indexOracle,
        address feeRouter,
        address insuranceFund,
        address weth,
        address usdc,
        bool pauseIfNotReady
    ) internal {
        if (vAMM(vammProxy).registry() == address(0)) {
            vAMM(vammProxy).setRegistry(address(registry));
        }
        TradingParams memory tradingParams = getDefaultTradingParams();
        bytes32 marketId = keccak256("ETH-PERP");
        IMarketRegistry.Market memory existing = registry.getMarket(marketId);
        if (existing.vamm == address(0)) {
            IndexWiring.requireListable(indexOracle, address(registry));
            SafeOiCaps.requireSafeIndexOracleStep(indexOracle, 500, 200);
            registry.addMarket(IMarketRegistry.AddMarketConfig({
                marketId: marketId,
                vamm: vammProxy,
                feeBps: tradingParams.feeBps,
                oracle: indexOracle,
                feeRouter: feeRouter,
                insuranceFund: insuranceFund,
                baseAsset: weth,
                quoteToken: usdc,
                baseUnit: 1e18
            }));
        } else {
            require(existing.vamm == vammProxy, "PostDeploymentSetup: existing market vAMM mismatch");
        }
        // I-7: handle interrupted reruns cleanly; only pause and install default risk params/caps while
        // `imrBps == 0` so rerunning on a live configured market never re-pauses or overwrites tuned params.
        (uint256 liveImr,,,,,) = ch.marketRiskParams(marketId);
        if (liveImr == 0) {
            if (
                pauseIfNotReady
                    && (
                        ch.whitelistedLiquidatorCount() == 0 || vAMM(vammProxy).minReserveBase() == 0
                            || vAMM(vammProxy).minReserveQuote() == 0
                    )
            ) {
                if (!registry.isPaused(marketId)) {
                    registry.pauseMarket(marketId, true);
                    console.log("  NOTE: ETH-PERP paused until liquidator and vAMM reserve floors are configured");
                }
            }
            SafeOiCaps.configureSafeOiCaps(ch, marketId, IVAMM(vammProxy), 1000, 200);
            ch.setRiskParams(marketId, 1000, 500, 200, 1000e18, 0, 1e15);
            ch.setLiquidationPriceBand(marketId, 300);
        }
        (uint256 liveImrAfter,, uint256 livePenAfter,,,) = ch.marketRiskParams(marketId);
        SafeOiCaps.requireSafeOiCaps(ch, marketId, IVAMM(vammProxy), liveImrAfter, livePenAfter);
    }
}
