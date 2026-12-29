// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { BCScript } from "battlechain-lib/BCScript.sol";
import { Contact, AgreementDetails } from "battlechain-lib/types/AgreementTypes.sol";
import { IAttackRegistry } from "battlechain-lib/interfaces/IAttackRegistry.sol";
import { console } from "forge-std/console.sol";

import { MockERC20 } from "./MockERC20.sol";
import { MockOracle } from "../test/mocks/MockOracle.sol";
import { CuOracle } from "../src/Oracle/CuOracle.sol";
import { CuOracleAdapter } from "../src/Oracle/CuOracleAdapter.sol";
import { SafeOiCaps } from "./SafeOiCaps.sol";
import { MarketRegistry } from "../src/MarketRegistry.sol";
import { CollateralVault } from "../src/CollateralVault.sol";
import { ClearingHouse } from "../src/ClearingHouse.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";
import { ClearingHouseLogic } from "../src/ClearingHouseLogic.sol";
import { InsuranceFund } from "../src/InsuranceFund.sol";
import { FeeRouter } from "../src/FeeRouter.sol";
import { vAMM } from "../src/vAMM.sol";
import { ICollateralVault } from "../src/Interfaces/ICollateralVault.sol";
import { IMarketRegistry } from "../src/Interfaces/IMarketRegistry.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ChainGuard} from "./ChainGuard.sol";
import {IndexWiring} from "./IndexWiring.sol";

/// @title DeployBytestrike_BattleChain
/// @notice Full ByteStrike protocol deployment for BattleChain testnet (chain 627).
///
/// Prerequisites:
///   - Set BATTLECHAIN_RPC_URL in your environment and import the deployer key into an
///     encrypted keystore (`cast wallet import <keystore-name> --interactive`).
///
/// Run:
///   forge script script/DeployBytestrike_BattleChain.s.sol \
///     --rpc-url battlechain_testnet \
///     --account <keystore-name> --sender <deployer-address> \
///     --broadcast \
///     --skip-simulation \
///     --legacy
///
/// Oracles:
///   - CollateralVault uses MockOracle with USDC price = 1e18 ($1.00).
///   - vAMM uses CuOracle (commit/reveal) + CuOracleAdapter. The deployer must
///     call commitPrice + updatePrices on CuOracle after deployment before trading.
///
/// @dev Uses `new Contract()` so the broadcaster EOA retains admin/ownership for
///      post-deployment wiring. BCScript is used for Safe Harbor + attack mode only.
contract DeployBytestrike_BattleChain is BCScript {
    // -------------------------------------------------------------------------
    // BCScript hooks
    // -------------------------------------------------------------------------

    function _protocolName() internal pure override returns (string memory) {
        return "ByteStrike";
    }

    function _contacts() internal pure override returns (Contact[] memory) {
        Contact[] memory contacts = new Contact[](1);
        contacts[0] = Contact({ name: "ByteStrike Security", contact: "security@bytestrike.io" });
        return contacts;
    }

    function _recoveryAddress() internal view override returns (address) {
        return msg.sender;
    }

    // -------------------------------------------------------------------------
    // Deployment parameters
    // -------------------------------------------------------------------------

    /// CU/USDC initial mark price: $3.00 per compute unit (1e18 format)
    uint256 constant INITIAL_CU_PRICE = 3e18;
    /// Virtual base reserve: 1,000 CU
    uint256 constant INITIAL_BASE_RESERVE = 1_000e18;
    /// vAMM liquidity denominator
    uint128 constant LIQUIDITY = 1e24;
    /// Market trade fee: 0.2% (the vAMM fee is fixed at 0)
    uint16 constant FEE_BPS = 20; // market fee: 0.2%, incl. the 10 bps formerly charged inside the vAMM
    /// Max funding rate per hour: 1%
    uint256 constant FR_MAX_BPS_PER_HOUR = 100;
    /// Funding scaling factor: 1.0
    uint256 constant K_FUNDING_X18 = 1e18;
    /// 50% of trade fees go to insurance fund
    uint16 constant TRADE_TO_FUND_BPS = 5_000;
    /// 30% of liquidation penalties go to insurance fund
    uint16 constant LIQ_TO_FUND_BPS = 3_000;
    /// Initial margin requirement: 5%
    uint256 constant IMR_BPS = 500;
    /// Maintenance margin requirement: 3.5% (MMR - penalty must be at least
    /// ClearingHouse.MIN_LIQUIDATION_BAND_BPS, 1%)
    uint256 constant MMR_BPS = 350;
    /// Liquidation penalty: 2%
    uint256 constant LIQ_PENALTY_BPS = 200;
    /// Liquidation penalty cap: $10,000
    // aderyn-ignore-next-line(large-numeric-literal)
    uint256 constant LIQ_PENALTY_CAP = 10_000e18;

    /// CU-PERP market identifier
    bytes32 constant CU_PERP = keccak256("CU-PERP");
    /// CuOracle asset identifier for GPU compute units
    bytes32 constant CU_ASSET_ID = keccak256("CU");

    // -------------------------------------------------------------------------
    // run()
    // -------------------------------------------------------------------------

    function run() external {
        // Prices collateral with a MockOracle anyone can set: BattleChain testnet only
        ChainGuard.requireChain(ChainGuard.BATTLECHAIN_TESTNET);
        address deployer = msg.sender;

        vm.startBroadcast();

        // ===== 1. Mock tokens =====
        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        console.log("USDC deployed at:", address(usdc));

        // Base asset token for CU-PERP — MarketRegistry requires baseAsset != address(0).
        MockERC20 cuToken = new MockERC20("Compute Unit", "CU", 18);
        console.log("CU token deployed at:", address(cuToken));

        // ===== 2. MockOracle (CollateralVault token pricing) =====
        // USDC = $1.00 in 1e18 format. CollateralVault calls getPrice("USDC").
        MockOracle vaultOracle = new MockOracle(1e18, 18);
        vaultOracle.setSymbolPrice("USDC", 1e18);
        console.log("VaultOracle (MockOracle) deployed at:", address(vaultOracle));

        // ===== 3. CuOracle (commit/reveal, GPU compute unit index price) =====
        // minTimeInterval = 1 second for testnet flexibility.
        CuOracle cuOracle = new CuOracle(deployer, 1);
        SafeOiCaps.requireSafePriceStep(cuOracle, MMR_BPS, LIQ_PENALTY_BPS);
        cuOracle.registerAsset(CU_ASSET_ID);
        console.log("CuOracle deployed at:", address(cuOracle));

        // ===== 4. CuOracleAdapter (IOracle wrapper for vAMM) =====
        // maxAge = 0 disables staleness check on testnet.
        CuOracleAdapter cuAdapter = new CuOracleAdapter(address(cuOracle), CU_ASSET_ID, 0);
        console.log("CuOracleAdapter deployed at:", address(cuAdapter));

        // ===== 5. MarketRegistry =====
        MarketRegistry marketRegistry = new MarketRegistry();
        console.log("MarketRegistry deployed at:", address(marketRegistry));
        // MarketRegistry only lists an adapter whose oracle names it, so the oracle can refuse to remove
        // an asset a listed market reads
        cuOracle.setMarketRegistry(address(marketRegistry));

        // ===== 6. CollateralVault =====
        CollateralVault vault = new CollateralVault();
        vault.setOracle(address(vaultOracle));
        console.log("CollateralVault deployed at:", address(vault));

        // ===== 7. ClearingHouse (UUPS proxy) =====
        // Deploy logic contract first — ClearingHouse constructor requires its address.
        ClearingHouseLogic chLogic = new ClearingHouseLogic();
        console.log("ClearingHouseLogic deployed at:", address(chLogic));

        ClearingHouseFunding chFunding = new ClearingHouseFunding();
        console.log("ClearingHouseFunding deployed at:", address(chFunding));
        ClearingHouse chImpl = new ClearingHouse(address(chLogic), address(chFunding));
        bytes memory chInit = abi.encodeWithSelector(
            ClearingHouse.initialize.selector,
            address(vault),
            address(marketRegistry),
            deployer      // explicit admin — independent of msg.sender in initializer
        );
        ERC1967Proxy chProxy = new ERC1967Proxy(address(chImpl), chInit);
        ClearingHouse clearingHouse = ClearingHouse(address(chProxy));
        console.log("ClearingHouse impl deployed at:", address(chImpl));
        console.log("ClearingHouse proxy deployed at:", address(clearingHouse));

        // ===== 8. InsuranceFund =====
        InsuranceFund insuranceFund = new InsuranceFund(address(usdc), address(clearingHouse));
        console.log("InsuranceFund deployed at:", address(insuranceFund));

        // ===== 9. FeeRouter =====
        FeeRouter feeRouter = new FeeRouter(
            address(usdc),
            address(insuranceFund),
            deployer,
            address(clearingHouse),
            TRADE_TO_FUND_BPS,
            LIQ_TO_FUND_BPS
        );
        insuranceFund.setFeeRouter(address(feeRouter), true);
        console.log("FeeRouter deployed at:", address(feeRouter));

        // ===== 10. vAMM (UUPS proxy) =====
        // Oracle = CuOracleAdapter (wraps CuOracle commit/reveal).
        // The oracle is only consulted at trade/liquidation time, not during init.
        vAMM vammImpl = new vAMM();
        bytes memory vammInit = abi.encodeWithSelector(
            vAMM.initialize.selector,
            address(clearingHouse),
            address(cuAdapter),
            INITIAL_CU_PRICE,
            INITIAL_BASE_RESERVE,
            LIQUIDITY,
            0, // vAMM fee is fixed at 0; the trading fee is the market fee (FEE_BPS)
            FR_MAX_BPS_PER_HOUR,
            K_FUNDING_X18
        );
        ERC1967Proxy vammProxy = new ERC1967Proxy(address(vammImpl), vammInit);
        vAMM vamm = vAMM(address(vammProxy));
        console.log("vAMM impl deployed at:", address(vammImpl));
        console.log("vAMM proxy deployed at:", address(vamm));

        // ===== 11. Wire CollateralVault =====
        vault.setClearinghouse(address(clearingHouse));
        vault.registerCollateral(ICollateralVault.CollateralConfig({
            token: address(usdc),
            baseUnit: 1e6,
            haircutBps: 100,         // 1% haircut on USDC
            liqIncentiveBps: 500,    // 5% liquidation incentive
            cap: 10_000_000e6,       // 10M USDC total cap
            accountCap: 1_000_000e6, // 1M USDC per account
            enabled: true,
            depositPaused: false,
            withdrawPaused: false,
            oracleSymbol: "USDC"
        }));
        console.log("CollateralVault wired and USDC registered");

        // ===== 12. Wire vAMM & MarketRegistry (list CU-PERP after revealing CuOracle price; L-14) =====
        // registry is address(0) after initialize; addMarket requires the vAMM to name the registry,
        // which also lets it call pauseSwaps and setOracle.
        vamm.setRegistry(address(marketRegistry));
        // One-shot: addMarket only lists vAMMs bound to this ClearingHouse
        marketRegistry.setClearingHouse(address(clearingHouse));
        console.log("vAMM registry set to MarketRegistry");
        IndexWiring.requireListable(address(cuAdapter), address(marketRegistry));
        // MarketRegistry.addMarket requires a live revealed index price within 5% of initial mark (L-14).
        // Commit + reveal CU_ASSET_ID on CuOracle first, then call addMarket + setRiskParams.
        console.log("NOTE: Reveal CU_ASSET_ID price on CuOracle, then list CU-PERP in MarketRegistry and call setRiskParams.");

        // ===== 14. Grant MarketRegistry sub-roles to deployer =====
        // PARAM_ADMIN_ROLE is required by setMarketParams when updating only feeBps (DEFAULT_ADMIN alone
        // is not enough for that path), whereas changing feeRouter or insuranceFund requires
        // DEFAULT_ADMIN_ROLE (MarketRegistry.setMarketParams).
        // PAUSE_GUARDIAN_ROLE and MARKET_ADMIN_ROLE are covered by DEFAULT_ADMIN but granted
        // explicitly so the deployer holds the canonical roles rather than relying on the admin bypass.
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), deployer);
        marketRegistry.grantRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), deployer);
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), deployer);
        console.log("MarketRegistry roles granted to deployer");

        // ===== 16. Whitelist liquidator (must not be ClearingHouse owner; CL-62 / S-4) =====
        address liqBot = vm.envOr("LIQUIDATOR_ADDRESS", address(0));
        if (liqBot != address(0) && liqBot != deployer) {
            clearingHouse.setWhitelistedLiquidator(liqBot, true);
            console.log("Liquidator whitelisted:", liqBot);
        } else {
            console.log("WARNING: LIQUIDATOR_ADDRESS unset or equals deployer; no liquidator is whitelisted!");
        }

        // ===== 17. Safe Harbor agreement =====
        // Scope: core protocol contracts only. Mock tokens and oracles are test
        // scaffolding and are excluded — BattleChain AttackRegistry validates
        // scoped addresses against its deployment registry.
        address[] memory contracts = new address[](7);
        contracts[0] = address(cuOracle);
        contracts[1] = address(cuAdapter);
        contracts[2] = address(marketRegistry);
        contracts[3] = address(vault);
        contracts[4] = address(clearingHouse);
        contracts[5] = address(insuranceFund);
        contracts[6] = address(feeRouter);

        AgreementDetails memory details = defaultAgreementDetails(
            _protocolName(),
            _contacts(),
            contracts,
            _recoveryAddress()
        );

        address agreement = createAndAdoptAgreement(details, deployer, keccak256("bytestrike-v1"));
        console.log("Safe Harbor agreement adopted:", agreement);

        vm.stopBroadcast();

        // ===== 18. Request attack mode (BattleChain only) =====
        // Runs outside broadcast — not a transaction sent by this script.
        // AttackRegistry validates that each scoped contract was deployed through
        // BattleChainDeployer. If contracts were deployed via new Contract() this
        // call may revert — the agreement is still adopted and attack mode can be
        // requested separately via the BattleChain UI or a dedicated script.
        if (_isBattleChain()) {
            try IAttackRegistry(_bcAttackRegistry()).requestUnderAttack(agreement) {
                console.log("Attack mode requested");
            } catch {
                console.log("Attack mode request skipped (contracts not registered with BattleChainDeployer)");
                console.log("Request manually via BattleChain UI with agreement:", agreement);
            }
        }

        // ===== Summary =====
        console.log("\n========================================");
        console.log("ByteStrike BattleChain Deployment Complete");
        console.log("========================================");
        console.log("USDC (mock):         ", address(usdc));
        console.log("CU token (mock):     ", address(cuToken));
        console.log("VaultOracle (mock):  ", address(vaultOracle));
        console.log("CuOracle:            ", address(cuOracle));
        console.log("CuOracleAdapter:     ", address(cuAdapter));
        console.log("MarketRegistry:      ", address(marketRegistry));
        console.log("CollateralVault:     ", address(vault));
        console.log("ClearingHouse impl:  ", address(chImpl));
        console.log("ClearingHouse:       ", address(clearingHouse));
        console.log("InsuranceFund:       ", address(insuranceFund));
        console.log("FeeRouter:           ", address(feeRouter));
        console.log("vAMM impl:           ", address(vammImpl));
        console.log("vAMM:                ", address(vamm));
        console.log("Safe Harbor:         ", agreement);
        console.log("CU_ASSET_ID:         ", vm.toString(CU_ASSET_ID));
        console.log("CU-PERP market ID:   ", vm.toString(CU_PERP));
        console.log("========================================");
        console.log("NOTE: Before listing, commit + reveal CU_ASSET_ID on CuOracle, then run:");
        console.log("      forge script script/DeployBytestrike_BattleChain.s.sol --sig \"listAfterReveal()\" --broadcast");
        console.log("========================================\n");

        _saveDeployment(
            address(usdc), address(cuToken), address(vaultOracle),
            address(cuOracle), address(cuAdapter),
            address(marketRegistry), address(vault),
            address(chImpl), address(clearingHouse),
            address(insuranceFund), address(feeRouter),
            address(vammImpl), address(vamm), agreement
        );
    }

    /// @notice Phase B (L-14): lists CU-PERP and sets risk parameters once CU_ASSET_ID has a live revealed price.
    function listAfterReveal() external {
        ChainGuard.requireChain(ChainGuard.BATTLECHAIN_TESTNET);
        string memory path = vm.envOr("DEPLOYMENT_FILE", string("./deployments/battlechain-testnet-deployment.json"));
        string memory j = vm.readFile(path);
        address usdc = vm.parseJsonAddress(j, ".usdc");
        address cuToken = vm.parseJsonAddress(j, ".cuToken");
        address cuAdapter = vm.parseJsonAddress(j, ".cuOracleAdapter");
        address marketRegistry = vm.parseJsonAddress(j, ".marketRegistry");
        address clearingHouse = vm.parseJsonAddress(j, ".clearingHouse");
        address insuranceFund = vm.parseJsonAddress(j, ".insuranceFund");
        address feeRouter = vm.parseJsonAddress(j, ".feeRouter");
        address vamm = vm.parseJsonAddress(j, ".vamm");

        uint256 minPosSize = vm.envOr("MIN_POSITION_SIZE", uint256(1e18));
        require(minPosSize > 0, "MIN_POSITION_SIZE=0");

        IndexWiring.requireListable(cuAdapter, marketRegistry);

        vm.startBroadcast();
        MarketRegistry(marketRegistry).addMarket(IMarketRegistry.AddMarketConfig({
            marketId:      CU_PERP,
            vamm:          vamm,
            oracle:        cuAdapter,
            baseAsset:     cuToken,
            quoteToken:    usdc,
            baseUnit:      1e18,
            feeBps:        FEE_BPS,
            feeRouter:     feeRouter,
            insuranceFund: insuranceFund
        }));
        ClearingHouse(payable(clearingHouse)).setRiskParams(
            CU_PERP,
            IMR_BPS,
            MMR_BPS,
            LIQ_PENALTY_BPS,
            LIQ_PENALTY_CAP,
            0,
            minPosSize
        );
        ClearingHouse(payable(clearingHouse)).setLiquidationPriceBand(CU_PERP, MMR_BPS - LIQ_PENALTY_BPS);
        vm.stopBroadcast();
        console.log("CU-PERP listed and risk params configured.");
    }

    // -------------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------------

    function _saveDeployment(
        address usdc,
        address cuToken,
        address vaultOracle,
        address cuOracle,
        address cuAdapter,
        address marketRegistry,
        address vault,
        address chImpl,
        address clearingHouse,
        address insuranceFund,
        address feeRouter,
        address vammImpl,
        address vamm,
        address agreement
    ) internal {
        string memory json = "deployment";
        vm.serializeAddress(json, "usdc", usdc);
        vm.serializeAddress(json, "cuToken", cuToken);
        vm.serializeAddress(json, "vaultOracle", vaultOracle);
        vm.serializeAddress(json, "cuOracle", cuOracle);
        vm.serializeAddress(json, "cuOracleAdapter", cuAdapter);
        vm.serializeAddress(json, "marketRegistry", marketRegistry);
        vm.serializeAddress(json, "collateralVault", vault);
        vm.serializeAddress(json, "clearingHouseImpl", chImpl);
        vm.serializeAddress(json, "clearingHouse", clearingHouse);
        vm.serializeAddress(json, "insuranceFund", insuranceFund);
        vm.serializeAddress(json, "feeRouter", feeRouter);
        vm.serializeAddress(json, "vammImpl", vammImpl);
        vm.serializeAddress(json, "vamm", vamm);
        string memory finalJson = vm.serializeAddress(json, "safeHarborAgreement", agreement);
        vm.writeJson(finalJson, "./deployments/battlechain-testnet-deployment.json");
        console.log("Addresses saved to: deployments/battlechain-testnet-deployment.json");
    }
}
