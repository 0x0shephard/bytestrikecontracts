// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {IOracle} from "../src/Interfaces/IOracle.sol";
import {IndexWiring} from "./IndexWiring.sol";
import {SeedLimits} from "./SeedLimits.sol";
import {ChainGuard} from "./ChainGuard.sol";

/// @title SeedAndUnpauseH100
/// @notice Phase 5 of the Sepolia H100-PERP rollout: reveal the CuOracle price,
///         open paired seed long/short to satisfy audit M-12, then unpause the
///         market for public trading.
///
/// @dev MUST be run AT LEAST ONE BLOCK after DeploySepoliaH100 because
///      CuOracle::updatePrices requires `block.timestamp >= commitTime + 1s`.
///
/// @dev The market is listed unpaused, so it is open from the price reveal. The seed trades run with
///      the trader allowlist enforced and only the seed wallets listed (nobody else trades yet), and
///      with slippage limits a few bps from the expected fill (SeedLimits). Set KEEP_ALLOWLIST_ENFORCED=true
///      to keep the allowlist enforced after seeding (defaults to false, opening public trading).
///      If the ClearingHouse already has `allowlistEnforced() == true` before this run, the script
///      refuses to run unless `KEEP_ALLOWLIST_ENFORCED=true` (R5-S-1), preventing accidental disabling
///      of a pre-existing allowlist covering all markets. Note: if a prior run failed after Step 0
///      (which enables the allowlist) and must be rerun with `KEEP_ALLOWLIST_ENFORCED=true`, call
///      `ch.setAllowlistEnforced(false)` manually afterwards if public trading is intended.
///
/// @dev Sepolia only (ChainGuard): it acts on the addresses in deployments/sepolia.json.
/// @dev Sign as the deployer (oracle owner, ClearingHouse owner; unpauses market) via `--account <keystore-name>`.
/// @dev Required env vars:
///        SEED_LONG_PK    - seed long wallet (already funded with USDC by Phase 1)
///        SEED_SHORT_PK   - seed short wallet (already funded with USDC by Phase 1)
///        H100_NONCE      - same 32-byte nonce used in Phase 4 commit
contract SeedAndUnpauseH100 is Script {

    bytes32 constant H100_PERP     = keccak256("H100-PERP");
    bytes32 constant H100_ASSET_ID = keccak256("H100");
    address constant H100_DUMMY_BASE = 0x0000000000000000000000000000000000000001;

    uint256 constant INITIAL_PRICE_X18  = 4_220_000_000_000_000_000; // $4.22 — must match Phase 4
    uint16  constant FEE_BPS            = 20;
    uint256 constant IMR_BPS            = 1_000;
    uint256 constant MMR_BPS            = 500;
    uint256 constant LIQ_PENALTY_BPS    = 200;
    uint256 constant LIQ_PRICE_BAND_BPS = 300;
    uint256 constant LIQ_PENALTY_CAP    = 10_000e18;

    // Seed sizing: 100 H100-hr per side at $4.22 ≈ $422 notional, 0.6% slippage on 10k base reserve.
    uint128 constant SEED_SIZE         = 100e18;
    uint256 constant SEED_DEPOSIT_USDC = 1_000e6;       // $1,000 (USDC has 6 decimals)
    uint256 constant SEED_MARGIN_X18   = 200e18;        // $200 — well above 10% IMR of $42

    // amountLimit semantics (per ClearingHouse.openPosition docs):
    //   long  -> max quote tokens to SPEND   in WAD (1e18 units)
    //   short -> min quote tokens to RECEIVE in WAD
    // Both come from SeedLimits: SEED_SLIPPAGE_BPS from the fill expected at the reserves right
    // before each seed trade.

    function run() external {
        // The addresses below come from the committed Sepolia deployment record: refuse any other chain
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        uint256 seedLongPk  = vm.envUint("SEED_LONG_PK");
        uint256 seedShortPk = vm.envUint("SEED_SHORT_PK");
        bytes32 nonce       = vm.envBytes32("H100_NONCE");

        // Read deployment artifacts written by DeploySepoliaH100.
        string memory j = vm.readFile("./deployments/sepolia.json");
        address cuOracle      = vm.parseJsonAddress(j, ".cuOracle");
        address h100Adapter   = vm.parseJsonAddress(j, ".h100Adapter");
        address registryAddr  = vm.parseJsonAddress(j, ".registry");
        address chAddr        = vm.parseJsonAddress(j, ".clearingHouse");
        address vault         = vm.parseJsonAddress(j, ".vault");
        address usdc          = vm.parseJsonAddress(j, ".usdc");
        address feeRouter     = vm.parseJsonAddress(j, ".feeRouter");
        address insuranceFund = vm.parseJsonAddress(j, ".insuranceFund");
        address vammAddr      = vm.parseJsonAddress(j, ".vamm");
        uint256 minPosSize    = vm.envOr("MIN_POSITION_SIZE", uint256(1e18)); // I-10: nonzero default below SEED_SIZE
        require(minPosSize > 0 && minPosSize <= SEED_SIZE, "bad MIN_POSITION_SIZE");

        address deployer  = msg.sender;
        address seedLong  = vm.addr(seedLongPk);
        address seedShort = vm.addr(seedShortPk);

        require(seedLong != seedShort, "seed wallets must differ");

        console.log("============================================");
        console.log(" Phase 5: reveal + list + seed + unpause");
        console.log("============================================");
        console.log("Deployer:   ", deployer);
        console.log("Seed long:  ", seedLong);
        console.log("Seed short: ", seedShort);
        console.log("");

        ClearingHouse ch = ClearingHouse(payable(chAddr));
        bool keepAllowlist = vm.envOr("KEEP_ALLOWLIST_ENFORCED", false);
        _requireAllowlistGuard(ch.allowlistEnforced(), keepAllowlist);

        // ── Step 0: only the seed wallets may deposit or open until both seeds land ──
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();
        address[] memory seeds = new address[](2);
        seeds[0] = seedLong;
        seeds[1] = seedShort;
        ch.setAllowedTraders(seeds, true);
        if (!ch.allowlistEnforced()) ch.setAllowlistEnforced(true);
        vm.stopBroadcast();
        console.log("Step 0: trader allowlist enforced with the seed wallets listed");

        // ── Step 1: deployer reveals oracle price (skipped on rerun only if adapter already returns a fresh target price), then lists market & sets risk params (L-14) ──
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();
        if (!_alreadyFreshAtTarget(h100Adapter)) {
            CuOracle(cuOracle).updatePrices(H100_ASSET_ID, INITIAL_PRICE_X18, nonce);
        }
        if (MarketRegistry(registryAddr).getMarket(H100_PERP).vamm == address(0)) {
            IndexWiring.requireListable(h100Adapter, registryAddr);
            MarketRegistry(registryAddr).addMarket(IMarketRegistry.AddMarketConfig({
                marketId:      H100_PERP,
                vamm:          vammAddr,
                oracle:        h100Adapter,
                baseAsset:     H100_DUMMY_BASE,
                quoteToken:    usdc,
                baseUnit:      1e18,
                feeBps:        FEE_BPS,
                feeRouter:     feeRouter,
                insuranceFund: insuranceFund
            }));
            ch.setRiskParams(
                H100_PERP,
                IMR_BPS,
                MMR_BPS,
                LIQ_PENALTY_BPS,
                LIQ_PENALTY_CAP,
                0,
                minPosSize
            );
            ch.setLiquidationPriceBand(H100_PERP, LIQ_PRICE_BAND_BPS);
        }
        vm.stopBroadcast();
        address vamm = SeedLimits.vammOf(registryAddr, H100_PERP);
        console.log("Step 1: oracle price revealed at $4.22 and H100-PERP listed with risk params");

        // ── Step 2: seed long opens long ──────────────────────────────────────
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast(seedLongPk);
        IERC20(usdc).approve(vault, SEED_DEPOSIT_USDC);
        ClearingHouse(payable(chAddr)).deposit(usdc, SEED_DEPOSIT_USDC);
        ClearingHouse(payable(chAddr)).openPosition(H100_PERP, true, SEED_SIZE, SeedLimits.longMaxQuoteIn(vamm, SEED_SIZE, SeedLimits.feeBpsOf(registryAddr, H100_PERP)), SeedLimits.deadline());
        ClearingHouse(payable(chAddr)).addMargin(H100_PERP, SEED_MARGIN_X18);
        vm.stopBroadcast();

        IClearingHouse.PositionView memory longPos =
            ClearingHouse(payable(chAddr)).getPosition(seedLong, H100_PERP);
        console.log("Step 2: seed long opened");
        console.log("  size: ");
        console.logInt(longPos.size);
        console.log("  entry price: ", longPos.entryPriceX18);

        // ── Step 3: seed short opens short ────────────────────────────────────
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast(seedShortPk);
        IERC20(usdc).approve(vault, SEED_DEPOSIT_USDC);
        ClearingHouse(payable(chAddr)).deposit(usdc, SEED_DEPOSIT_USDC);
        ClearingHouse(payable(chAddr)).openPosition(H100_PERP, false, SEED_SIZE, SeedLimits.shortMinQuoteOut(vamm, SEED_SIZE, SeedLimits.feeBpsOf(registryAddr, H100_PERP)), SeedLimits.deadline());
        ClearingHouse(payable(chAddr)).addMargin(H100_PERP, SEED_MARGIN_X18);
        vm.stopBroadcast();

        IClearingHouse.PositionView memory shortPos =
            ClearingHouse(payable(chAddr)).getPosition(seedShort, H100_PERP);
        console.log("Step 3: seed short opened");
        console.log("  size: ");
        console.logInt(shortPos.size);
        console.log("  entry price: ", shortPos.entryPriceX18);

        // ── Step 4: deployer opens the market to everyone ─────────────────────
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();
        if (MarketRegistry(registryAddr).isPaused(H100_PERP)) {
            MarketRegistry(registryAddr).pauseMarket(H100_PERP, false);
        }
        if (!keepAllowlist && ch.allowlistEnforced()) ch.setAllowlistEnforced(false);
        vm.stopBroadcast();
        console.log("Step 4: H100-PERP ready; allowlistEnforced:", ch.allowlistEnforced());

        console.log("");
        console.log("============================================");
        if (keepAllowlist) {
            console.log(" Deployment complete. Allowlist remains enforced.");
        } else {
            console.log(" Deployment complete. Public trading open.");
        }
        console.log("============================================");
        console.log("Both sides of OI are non-zero (audit M-12).");
        console.log("Funding will accrue from the next ClearingHouse funding settlement.");
        console.log("============================================");
    }

    function _requireAllowlistGuard(bool allowlistWasEnforced, bool keepAllowlist) internal pure {
        require(!allowlistWasEnforced || keepAllowlist, "allowlist already enforced; set KEEP_ALLOWLIST_ENFORCED=true");
    }

    function _alreadyFreshAtTarget(address h100Adapter) internal view returns (bool) {
        try IOracle(h100Adapter).getPrice() returns (uint256 px) {
            return px == INITIAL_PRICE_X18;
        } catch {
            return false;
        }
    }
}
