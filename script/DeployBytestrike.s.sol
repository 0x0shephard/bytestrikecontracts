// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import "forge-std/Script.sol";
import {DeployConfig} from "./DeployConfig.sol";
import {SafeOiCaps} from "./SafeOiCaps.sol";
import {Oracle} from "../src/Oracle/Oracle.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {vAMM} from "../src/vAMM.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {IOracle} from "../src/Interfaces/IOracle.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @title DeployBytestrike
/// @notice Core deployment of the ByteStrike protocol for the chains DeployConfig configures (Sepolia,
///         Arbitrum One)
/// @dev Deploys, in dependency order, the collateral Oracle, MarketRegistry, CollateralVault, the
///      ClearingHouse (logic, funding module, implementation and UUPS proxy), an InsuranceFund and a
///      FeeRouter for QUOTE_TOKEN, and one vAMM proxy, and wires them to each other. It registers no
///      collateral and adds no market: those steps are listed at the end of the run.
///      Required env: QUOTE_TOKEN (the market quote token; no placeholder is used) and
///      INDEX_ORACLE (a deployed listable IOracle + IOracleHistory adapter for the vAMM market).
///      Optional env: BASE_RESERVE (1e18-scaled WAD initial virtual base reserve; defaults to
///      DeployConfig.getDefaultVAMMParams().initialBaseReserve).
contract DeployBytestrike is Script, DeployConfig {

    // Deployed contract addresses
    Oracle public oracle;
    MarketRegistry public marketRegistry;
    CollateralVault public collateralVault;
    InsuranceFund public insuranceFund;
    FeeRouter public feeRouter;
    vAMM public vammImplementation;
    ERC1967Proxy public vammProxy;
    vAMM public vammProxied;
    ClearingHouse public clearingHouse;

    function run() external {
        // Get configuration
        // Selected by chain id; reverts on a chain without a configuration, and on an L2 whose
        // configured sequencer uptime feed is zero
        Config memory config = getConfigForChain(block.chainid);
        address quoteToken = vm.envAddress("QUOTE_TOKEN");
        require(quoteToken.code.length != 0, "QUOTE_TOKEN has no code");
        address indexOracle = vm.envAddress("INDEX_ORACLE");
        require(indexOracle.code.length != 0, "INDEX_ORACLE has no code");
        TradingParams memory tradingParams = getDefaultTradingParams();
        VAMMParams memory vammParams = getDefaultVAMMParams();
        uint256 baseReserve = vm.envOr("BASE_RESERVE", vammParams.initialBaseReserve);
        _validateBaseReserve(baseReserve);

        console.log("Starting ByteStrike deployment, chain id:", block.chainid);

        if (config.usdc != address(0) && quoteToken != config.usdc) {
            console.log("WARNING: QUOTE_TOKEN differs from configured canonical USDC");
            console.log("  QUOTE_TOKEN:", quoteToken);
            console.log("  Expected USDC:", config.usdc);
        }

        vm.startBroadcast();

        // ===== 1. Deploy Oracle =====
        console.log("\n=== Deploying Oracle ===");
        oracle = _deployOracle(config);
        address deployer = oracle.owner();
        console.log("Oracle deployed at:", address(oracle));
        console.log("Deployer:", deployer);

        // Default unset admin addresses to the actual broadcast deployer (preserving any nonzero config values)
        if (config.deployer == address(0)) config.deployer = deployer;
        if (config.treasuryAdmin == address(0)) config.treasuryAdmin = deployer;
        if (config.pauseGuardian == address(0)) config.pauseGuardian = deployer;
        if (config.marketAdmin == address(0)) config.marketAdmin = deployer;
        if (config.paramAdmin == address(0)) config.paramAdmin = deployer;

        // ===== 2. Deploy MarketRegistry =====
        console.log("\n=== Deploying MarketRegistry ===");
        marketRegistry = new MarketRegistry();
        console.log("MarketRegistry deployed at:", address(marketRegistry));

        // Grant roles
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), config.marketAdmin);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), config.paramAdmin);
        marketRegistry.grantRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), config.pauseGuardian);
        console.log("Roles granted");

        // ===== 3. Deploy CollateralVault =====
        console.log("\n=== Deploying CollateralVault ===");
        collateralVault = new CollateralVault();
        console.log("CollateralVault deployed at:", address(collateralVault));

        // Set oracle
        collateralVault.setOracle(address(oracle));
        console.log("Oracle set in CollateralVault");

        // Grant vault admin role
        collateralVault.grantRole(collateralVault.VAULT_ADMIN_ROLE(), deployer);
        console.log("Vault admin role granted");

        // ===== 4. Deploy ClearingHouse (UUPS proxy) and bind vault and registry to it =====
        console.log("\n=== Deploying ClearingHouse ===");
        ClearingHouse chImpl = new ClearingHouse(address(new ClearingHouseLogic()), address(new ClearingHouseFunding()));
        clearingHouse = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(chImpl),
                    abi.encodeCall(ClearingHouse.initialize, (address(collateralVault), address(marketRegistry), deployer))
                )
            )
        );
        collateralVault.setClearinghouse(address(clearingHouse));
        marketRegistry.setClearingHouse(address(clearingHouse));
        console.log("ClearingHouse proxy deployed at:", address(clearingHouse));

        // ===== 5. Deploy InsuranceFund for the quote token =====
        console.log("\n=== Deploying InsuranceFund ===");
        console.log("Using quote token:", quoteToken);

        // Constructed with the ClearingHouse, which it records and authorizes for payouts
        insuranceFund = new InsuranceFund(quoteToken, address(clearingHouse));
        console.log("InsuranceFund deployed at:", address(insuranceFund));

        // ===== 6. Deploy FeeRouter =====
        console.log("\n=== Deploying FeeRouter ===");
        feeRouter = new FeeRouter(
            quoteToken,
            address(insuranceFund),
            config.treasuryAdmin,
            address(clearingHouse),
            tradingParams.tradeToFundBps,
            tradingParams.liqToFundBps
        );
        console.log("FeeRouter deployed at:", address(feeRouter));

        // Configure InsuranceFund to accept fees from router
        insuranceFund.setFeeRouter(address(feeRouter), true);
        console.log("FeeRouter authorized in InsuranceFund");

        // ===== 7. Deploy vAMM (UUPS Proxy) =====
        console.log("\n=== Deploying vAMM ===");

        // Deploy implementation
        vammImplementation = new vAMM();
        console.log("vAMM implementation deployed at:", address(vammImplementation));

        // Prepare initialization data (S-6 / R4-S-5: vAMM uses a listable IOracle/IOracleHistory index
        // adapter initialized at the adapter's live index price so addMarket sees <= 5% mark/index gap).
        // I-7 / I-10: BASE_RESERVE (1e18-scaled WAD) was validated above via _validateBaseReserve.
        uint256 initialPriceX18 = IOracle(indexOracle).getPrice();
        require(initialPriceX18 > 0, "INDEX_ORACLE price=0");
        try oracle.getPrice("ETH") returns (uint256 ethPrice) {
            uint256 absDiff =
                initialPriceX18 > ethPrice ? initialPriceX18 - ethPrice : ethPrice - initialPriceX18;
            if (absDiff > ethPrice / 20) {
                console.log("WARNING: INDEX_ORACLE price diverges >5% from collateral ETH feed");
                console.log("  INDEX_ORACLE price (1e18):", initialPriceX18);
                console.log("  Collateral ETH price (1e18):", ethPrice);
            }
        } catch {}
        bytes memory initData = abi.encodeWithSelector(
            vAMM.initialize.selector,
            address(clearingHouse),
            indexOracle,
            initialPriceX18,
            baseReserve,
            vammParams.liquidity,
            0, // vAMM fee is fixed at 0; the trading fee is the market fee
            tradingParams.frMaxBpsPerHour,
            tradingParams.kFundingX18
        );

        // Deploy proxy
        vammProxy = new ERC1967Proxy(
            address(vammImplementation),
            initData
        );
        console.log("vAMM proxy deployed at:", address(vammProxy));

        // Get proxied instance
        vammProxied = vAMM(address(vammProxy));
        vammProxied.setRegistry(address(marketRegistry));
        console.log("vAMM initialized with:");
        console.log("  - Initial price (1e18):", initialPriceX18);
        console.log("  - Base reserve (1e18):", baseReserve);
        console.log("  - vAMM fee: 0 (trading fee is the market fee)");

        vm.stopBroadcast();

        // ===== Post-deployment summary =====
        console.log("\n========================================");
        console.log("ByteStrike Deployment Complete!");
        console.log("========================================");
        console.log("Core Contracts:");
        console.log("  Oracle:           ", address(oracle));
        console.log("  MarketRegistry:   ", address(marketRegistry));
        console.log("  CollateralVault:  ", address(collateralVault));
        console.log("  ClearingHouse:    ", address(clearingHouse));
        console.log("  InsuranceFund:    ", address(insuranceFund));
        console.log("  FeeRouter:        ", address(feeRouter));
        console.log("  vAMM (proxy):     ", address(vammProxy));
        console.log("  vAMM (impl):      ", address(vammImplementation));
        console.log("\nAdmin Addresses:");
        console.log("  Treasury Admin:   ", config.treasuryAdmin);
        console.log("  Market Admin:     ", config.marketAdmin);
        console.log("  Param Admin:      ", config.paramAdmin);
        console.log("  Pause Guardian:   ", config.pauseGuardian);
        console.log("\n IMPORTANT POST-DEPLOYMENT STEPS:");
        console.log("1. Register collateral tokens in CollateralVault");
        console.log("2. Add markets to MarketRegistry (addMarket), set safe OI caps (SafeOiCaps) and vAMM reserve floors, then set risk params and liquidation price band on ClearingHouse");
        console.log("3. WARNING: No liquidator is whitelisted yet; call setWhitelistedLiquidator before public trading (or run MultisigKeyCutover)");
        console.log("4. Hand admin authority to the multisigs (MultisigKeyCutover)");
        console.log("========================================\n");

        // Save deployment addresses to file
        _saveDeploymentAddresses();
    }

    /// @dev Deploys the collateral Oracle with the chain's price feeds, base units, stale periods and
    ///      sequencer uptime feed. The uptime feed is set whenever the configuration has one and the
    ///      deployment reverts unless the Oracle then reads it, so an L2 deployment always has the
    ///      sequencer gate, the post-restart grace period and the liquidation reaction window.
    function _deployOracle(Config memory config) internal returns (Oracle o) {
        requireSequencerFeed(block.chainid, config.priceFeeds.sequencerUptimeFeed);
        o = new Oracle();

        o.setPriceFeed("ETH", config.priceFeeds.ethUsd);
        o.setPriceFeed("USDC", config.priceFeeds.usdcUsd);
        o.setPriceFeed("BTC", config.priceFeeds.btcUsd);

        o.setBaseUnit("ETH", 1e18);
        o.setBaseUnit("USDC", 1e6);
        o.setBaseUnit("BTC", 1e8);

        // Stale period per feed; there is no default and an unset feed cannot be read.
        o.setPriceStalePeriodForToken("ETH", config.priceFeeds.ethStalePeriod);
        o.setPriceStalePeriodForToken("USDC", config.priceFeeds.usdcStalePeriod);
        o.setPriceStalePeriodForToken("BTC", config.priceFeeds.btcStalePeriod);

        if (config.priceFeeds.sequencerUptimeFeed != address(0)) {
            o.setSequencerUptimeFeed(config.priceFeeds.sequencerUptimeFeed);
        }
        require(
            address(o.sequencerUptimeFeed()) == config.priceFeeds.sequencerUptimeFeed, "sequencer uptime feed not set"
        );
        console.log("Price feeds, base units and stale periods configured");
        if (config.priceFeeds.sequencerUptimeFeed != address(0)) {
            console.log("Sequencer uptime feed configured");
        } else {
            console.log("No sequencer uptime feed (L1/testnet)");
        }
    }

    /// @dev Validates BASE_RESERVE (1e18-scaled WAD): enforces >= 1e18, <= type(uint128).max / 2, and
    ///      that the derived default safeNet at 1000 bps IMR / 200 bps penalty is >= 1e15 (minPositionSize).
    function _validateBaseReserve(uint256 baseReserve) internal pure {
        require(baseReserve >= 1e18, "DeployBytestrike: BASE_RESERVE must be >= 1e18 (18-dec WAD)");
        require(baseReserve <= type(uint128).max / 2, "DeployBytestrike: BASE_RESERVE exceeds max safe depth");
        require(
            (2 * uint256(SafeOiCaps.computeSafeMaxOneSideOI(baseReserve, 1000, 200))) / 3 >= 1e15,
            "DeployBytestrike: BASE_RESERVE yields safeNet < minPositionSize"
        );
    }

    function _saveDeploymentAddresses() internal virtual {
        string memory json = "deployment";

        vm.serializeAddress(json, "oracle", address(oracle));
        vm.serializeAddress(json, "marketRegistry", address(marketRegistry));
        vm.serializeAddress(json, "collateralVault", address(collateralVault));
        vm.serializeAddress(json, "clearingHouse", address(clearingHouse));
        vm.serializeAddress(json, "insuranceFund", address(insuranceFund));
        vm.serializeAddress(json, "feeRouter", address(feeRouter));
        vm.serializeAddress(json, "vammProxy", address(vammProxy));
        string memory finalJson = vm.serializeAddress(json, "vammImplementation", address(vammImplementation));

        string memory path = string.concat("./deployments/deployment-", vm.toString(block.chainid), ".json");
        vm.writeJson(finalJson, path);
        console.log("\nDeployment addresses saved to:", path);
    }
}
