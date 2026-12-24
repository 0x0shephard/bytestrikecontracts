// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {vAMM} from "../src/vAMM.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {IVAMM} from "../src/Interfaces/IVAMM.sol";
import {IIndexSource} from "../src/Interfaces/IOracle.sol";
import {IndexWiring} from "./IndexWiring.sol";
import {SafeOiCaps} from "./SafeOiCaps.sol";
import {SeedLimits} from "./SeedLimits.sol";
import {ChainGuard} from "./ChainGuard.sol";

/// @title SeedAndUnpauseH100
/// @notice Phase 5 of the Sepolia H100-PERP rollout: reveal the CuOracle price,
///         configure H-1 safe OI caps and vAMM reserve floors, open paired seed
///         long/short to satisfy audit M-12, then unpause/open the market for
///         public trading once launch-readiness checks pass.
///
/// @dev MUST be run AT LEAST ONE BLOCK after DeploySepoliaH100 because
///      CuOracle::updatePrices requires `block.timestamp >= commitTime + 1s`.
///
/// @dev The market is listed unpaused after price revelation, so allowlisted traders may open once
///      risk params are configured. Step 0 enables allowlist enforcement and adds the two seed wallets
///      without clearing any previously allowlisted addresses (existing position holders also retain
///      the quote-token deposit exception), and each seed trade uses slippage limits 10 bps around the
///      fee-adjusted expected fill (SeedLimits). Set KEEP_ALLOWLIST_ENFORCED=true
///      to keep the allowlist enforced after seeding (defaults to false, opening public trading).
///      If the ClearingHouse already has `allowlistEnforced() == true` before this run, the script
///      refuses to run unless `KEEP_ALLOWLIST_ENFORCED=true` (R5-S-1), preventing accidental disabling
///      of a pre-existing allowlist covering all markets. Note: if a prior run failed after Step 0
///      (which enables the allowlist) and must be rerun with `KEEP_ALLOWLIST_ENFORCED=true`, call
///      `ch.setAllowlistEnforced(false)` manually afterwards once launch readiness holds.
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

    // Seed sizing: 100 H100-hr per side at $4.22 ≈ $422 notional (~1.01% avg-fill price impact on
    // 10k base reserve; SeedLimits enforces 10 bps / 0.1% slippage tolerance around expected fill).
    uint128 constant SEED_SIZE         = 100e18;
    uint256 constant SEED_DEPOSIT_USDC = 1_000e6;       // $1,000 (USDC has 6 decimals)
    uint256 constant SEED_MARGIN_X18   = 200e18;        // $200 — well above 10% IMR of $42

    struct RunCtx {
        address cuOracle;
        address h100Adapter;
        address registryAddr;
        address chAddr;
        address vault;
        address usdc;
        address feeRouter;
        address insuranceFund;
        address targetVamm;
        address liveAdapter;
        address liveCu;
        uint256 minPosSize;
        uint256 effImrBps;
        uint256 effMmrBps;
        uint256 effPenBps;
        bool alreadyListed;
        bool needRiskParams;
        bool keepAllowlist;
    }

    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        uint256 seedLongPk  = vm.envUint("SEED_LONG_PK");
        uint256 seedShortPk = vm.envUint("SEED_SHORT_PK");
        bytes32 nonce       = vm.envBytes32("H100_NONCE");

        RunCtx memory ctx = _loadJsonCtx();
        execute(ctx, msg.sender, seedLongPk, seedShortPk, nonce);
    }

    function execute(
        RunCtx memory ctx,
        address deployer,
        uint256 seedLongPk,
        uint256 seedShortPk,
        bytes32 nonce
    ) public {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        address seedLong  = vm.addr(seedLongPk);
        address seedShort = vm.addr(seedShortPk);
        require(seedLong != seedShort, "seed wallets must differ");

        _preflight(ctx, deployer);
        ClearingHouse ch = ClearingHouse(payable(ctx.chAddr));

        console.log("============================================");
        console.log(" Phase 5: reveal + list + seed + unpause");
        console.log("============================================");
        console.log("Deployer:   ", deployer);
        console.log("Seed long:  ", seedLong);
        console.log("Seed short: ", seedShort);
        console.log("");

        // ── Step 0: enable allowlist enforcement and add seed wallets without clearing existing entries (existing holders retain the quote-token deposit exception) ──
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();
        address[] memory seeds = new address[](2);
        seeds[0] = seedLong;
        seeds[1] = seedShort;
        ch.setAllowedTraders(seeds, true);
        if (!ch.allowlistEnforced()) ch.setAllowlistEnforced(true);
        vm.stopBroadcast();
        console.log("Step 0: trader allowlist enforced with the seed wallets listed");

        // ── Step 1: reveal price against resolved live oracle, list if unlisted, reconcile H-1 caps & floors, unpause under allowlist ──
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();
        if (SafeOiCaps.shouldReveal(CuOracle(ctx.liveCu), ctx.liveAdapter, H100_ASSET_ID, INITIAL_PRICE_X18, nonce)) {
            CuOracle(ctx.liveCu).updatePrices(H100_ASSET_ID, INITIAL_PRICE_X18, nonce);
        }
        if (!ctx.alreadyListed) {
            IndexWiring.requireListable(ctx.liveAdapter, ctx.registryAddr);
            MarketRegistry(ctx.registryAddr).addMarket(IMarketRegistry.AddMarketConfig({
                marketId:      H100_PERP,
                vamm:          ctx.targetVamm,
                oracle:        ctx.liveAdapter,
                baseAsset:     H100_DUMMY_BASE,
                quoteToken:    ctx.usdc,
                baseUnit:      1e18,
                feeBps:        FEE_BPS,
                feeRouter:     ctx.feeRouter,
                insuranceFund: ctx.insuranceFund
            }));
            SafeOiCaps.configureSafeOiCaps(ch, H100_PERP, IVAMM(ctx.targetVamm), IMR_BPS, LIQ_PENALTY_BPS);
            ch.setRiskParams(
                H100_PERP,
                IMR_BPS,
                MMR_BPS,
                LIQ_PENALTY_BPS,
                LIQ_PENALTY_CAP,
                0,
                ctx.minPosSize
            );
            ch.setLiquidationPriceBand(H100_PERP, LIQ_PRICE_BAND_BPS);
        } else if (ctx.needRiskParams) {
            SafeOiCaps.configureSafeOiCaps(ch, H100_PERP, IVAMM(ctx.targetVamm), IMR_BPS, LIQ_PENALTY_BPS);
            ch.setRiskParams(
                H100_PERP,
                IMR_BPS,
                MMR_BPS,
                LIQ_PENALTY_BPS,
                LIQ_PENALTY_CAP,
                0,
                ctx.minPosSize
            );
            ch.setLiquidationPriceBand(H100_PERP, LIQ_PRICE_BAND_BPS);
        } else {
            SafeOiCaps.reconcileSafeOiCaps(ch, H100_PERP, IVAMM(ctx.targetVamm), ctx.effImrBps, ctx.effPenBps);
        }
        if (
            (vAMM(ctx.targetVamm).minReserveBase() == 0 || vAMM(ctx.targetVamm).minReserveQuote() == 0)
                && vAMM(ctx.targetVamm).owner() == deployer
        ) {
            (uint256 baseRes, uint256 quoteRes) = vAMM(ctx.targetVamm).getReserves();
            // 25% of reserves <= vAMM.MAX_FLOOR_BPS (5_000 = 50%)
            vAMM(ctx.targetVamm).setMinReserves(baseRes / 4, quoteRes / 4);
        }
        // Unpause paused reruns while the seed allowlist is enforced so Steps 2-3 can execute.
        if (MarketRegistry(ctx.registryAddr).isPaused(H100_PERP)) {
            MarketRegistry(ctx.registryAddr).pauseMarket(H100_PERP, false);
        }
        vm.stopBroadcast();
        console.log("Step 1: oracle price ready, H100-PERP listed with safe OI caps & reserve floors");

        // ── Steps 2-3: direction-aware, rerun-safe paired seed (long then short) ──
        _seedPair(ctx, seedLongPk, seedLong, seedShortPk, seedShort);

        // ── Step 4: verify launch readiness and release public access unless KEEP_ALLOWLIST_ENFORCED ──
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        if (!ctx.keepAllowlist) {
            SafeOiCaps.requireLaunchReady(
                ch, H100_PERP, IVAMM(ctx.targetVamm), ctx.effImrBps, ctx.effMmrBps, ctx.effPenBps
            );
            SafeOiCaps.requireSafePriceStep(CuOracle(ctx.liveCu), ctx.effMmrBps, ctx.effPenBps);
            SafeOiCaps.requireSafeAdapterCadence(ctx.liveCu, ctx.liveAdapter);
        }
        vm.startBroadcast();
        if (MarketRegistry(ctx.registryAddr).isPaused(H100_PERP)) {
            MarketRegistry(ctx.registryAddr).pauseMarket(H100_PERP, false);
        }
        if (!ctx.keepAllowlist && ch.allowlistEnforced()) ch.setAllowlistEnforced(false);
        vm.stopBroadcast();
        console.log("Step 4: H100-PERP ready; allowlistEnforced:", ch.allowlistEnforced());

        console.log("");
        console.log("============================================");
        if (ctx.keepAllowlist) {
            console.log(" Deployment complete. Allowlist remains enforced.");
        } else {
            console.log(" Deployment complete. Public trading open.");
        }
        console.log("============================================");
        console.log("Both sides of OI are non-zero (audit M-12).");
        console.log("Funding will accrue from the next ClearingHouse funding settlement.");
        console.log("============================================");
    }

    /// @dev Loads deployment addresses and env overrides from deployments/sepolia.json.
    function _loadJsonCtx() internal view returns (RunCtx memory ctx) {
        string memory j = vm.readFile("./deployments/sepolia.json");
        ctx.cuOracle      = vm.parseJsonAddress(j, ".cuOracle");
        ctx.h100Adapter   = vm.parseJsonAddress(j, ".h100Adapter");
        ctx.registryAddr  = vm.parseJsonAddress(j, ".registry");
        ctx.chAddr        = vm.parseJsonAddress(j, ".clearingHouse");
        ctx.vault         = vm.parseJsonAddress(j, ".vault");
        ctx.usdc          = vm.parseJsonAddress(j, ".usdc");
        ctx.feeRouter     = vm.parseJsonAddress(j, ".feeRouter");
        ctx.insuranceFund = vm.parseJsonAddress(j, ".insuranceFund");
        ctx.targetVamm    = vm.parseJsonAddress(j, ".vamm");
        ctx.minPosSize    = vm.envOr("MIN_POSITION_SIZE", uint256(1e18)); // I-10: nonzero default below SEED_SIZE
        ctx.keepAllowlist = vm.envOr("KEEP_ALLOWLIST_ENFORCED", false);
    }

    /// @dev Resolves live market addresses and runs fail-fast preflights BEFORE Step 0 mutates allowlist state.
    function _preflight(RunCtx memory ctx, address deployer) internal view {
        require(ctx.minPosSize > 0 && ctx.minPosSize <= SEED_SIZE, "bad MIN_POSITION_SIZE");

        ClearingHouse ch = ClearingHouse(payable(ctx.chAddr));
        _requireAllowlistGuard(ch.allowlistEnforced(), ctx.keepAllowlist);

        IMarketRegistry.Market memory existing = MarketRegistry(ctx.registryAddr).getMarket(H100_PERP);
        ctx.alreadyListed = existing.vamm != address(0);
        if (ctx.alreadyListed) {
            ctx.targetVamm = existing.vamm;
            ctx.liveAdapter = existing.oracle;
        } else {
            ctx.liveAdapter = ctx.h100Adapter;
        }

        if (ctx.alreadyListed) {
            (address livePub, bytes32 liveAsset) = IIndexSource(existing.oracle).indexSource();
            require(livePub != address(0) && liveAsset == H100_ASSET_ID, "H100 live oracle mismatch");
            ctx.liveCu = livePub;
            (ctx.effImrBps, ctx.effMmrBps, ctx.effPenBps,,,) = ch.marketRiskParams(H100_PERP);
            if (ctx.effMmrBps == 0) {
                // I-7: recover interrupted listing between addMarket and setRiskParams
                ctx.needRiskParams = true;
                ctx.effImrBps = IMR_BPS;
                ctx.effMmrBps = MMR_BPS;
                ctx.effPenBps = LIQ_PENALTY_BPS;
            } else if (!ctx.keepAllowlist) {
                require(
                    ctx.effImrBps == IMR_BPS && ctx.effMmrBps == MMR_BPS && ctx.effPenBps == LIQ_PENALTY_BPS,
                    "SafeOiCaps: risk params mismatch"
                );
            }
        } else {
            ctx.liveCu = ctx.cuOracle;
            ctx.effImrBps = IMR_BPS;
            ctx.effMmrBps = MMR_BPS;
            ctx.effPenBps = LIQ_PENALTY_BPS;
        }

        // L-4 & L-2 Row 4: fail fast before Step 0 if live publisher price step or hold cadence is unsafe.
        SafeOiCaps.requireSafePriceStep(CuOracle(ctx.liveCu), ctx.effMmrBps, ctx.effPenBps);
        SafeOiCaps.requireSafeAdapterCadence(ctx.liveCu, ctx.liveAdapter);

        // I-7: fail fast before Step 0 when opening to public trading if liquidator or floor-setting rights are missing.
        if (!ctx.keepAllowlist) {
            require(
                ch.whitelistedLiquidatorCount() > 0,
                "SafeOiCaps: whitelist a liquidator before public SeedAndUnpauseH100 (or set KEEP_ALLOWLIST_ENFORCED=true)"
            );
            if (vAMM(ctx.targetVamm).minReserveBase() == 0 || vAMM(ctx.targetVamm).minReserveQuote() == 0) {
                require(
                    vAMM(ctx.targetVamm).owner() == deployer,
                    "SafeOiCaps: reserve floors unset and deployer does not own vAMM"
                );
            }
        }
    }

    /// @dev Direction-aware, rerun-safe paired seed sizing (I-5): computes paired size once before
    ///      opening both fresh legs, matches existing leg on single-leg recovery (preserving R7 100e18),
    ///      and skips headroom checks on completed pairs.
    function _seedPair(
        RunCtx memory ctx,
        uint256 seedLongPk,
        address seedLong,
        uint256 seedShortPk,
        address seedShort
    ) internal {
        ClearingHouse ch = ClearingHouse(payable(ctx.chAddr));
        IClearingHouse.PositionView memory lPos = ch.getPosition(seedLong, H100_PERP);
        IClearingHouse.PositionView memory sPos = ch.getPosition(seedShort, H100_PERP);
        uint128 longSize;
        uint128 shortSize;
        if (lPos.size == 0 && sPos.size == 0) {
            uint128 paired = SafeOiCaps.pairedSeedSize(ch, H100_PERP, SEED_SIZE);
            SafeOiCaps.requireSeedSizeBounds(ch, H100_PERP, paired);
            longSize = paired;
            shortSize = paired;
        } else if (lPos.size == 0) {
            uint128 matchS = uint128(uint256(sPos.size > 0 ? sPos.size : -sPos.size));
            longSize = SafeOiCaps.singleLegSeedSize(ch, H100_PERP, true, matchS);
            SafeOiCaps.requireSeedSizeBounds(ch, H100_PERP, longSize);
        } else if (sPos.size == 0) {
            uint128 matchL = uint128(uint256(lPos.size > 0 ? lPos.size : -lPos.size));
            shortSize = SafeOiCaps.singleLegSeedSize(ch, H100_PERP, false, matchL);
            SafeOiCaps.requireSeedSizeBounds(ch, H100_PERP, shortSize);
        }
        _seedSide(ctx, seedLongPk, seedLong, true, longSize);
        _seedSide(ctx, seedShortPk, seedShort, false, shortSize);
    }

    /// @dev Reconciles collateral deposit, position open, and margin top-up independently so reruns
    ///      after an interruption between any two transactions never duplicate deposits or opens.
    function _seedSide(RunCtx memory ctx, uint256 seedPk, address seedAddr, bool isLong, uint128 openSize) internal {
        ClearingHouse ch = ClearingHouse(payable(ctx.chAddr));
        IClearingHouse.PositionView memory pos = ch.getPosition(seedAddr, H100_PERP);
        uint256 targetMargin = SafeOiCaps.seedMarginTarget(pos, isLong, INITIAL_PRICE_X18, ctx.effImrBps, SEED_MARGIN_X18);
        bool hasPos = pos.size != 0;
        uint256 currentBal = ICollateralVault(ctx.vault).balanceOf(seedAddr, ctx.usdc);

        bool needDeposit = !hasPos && currentBal < SEED_DEPOSIT_USDC;
        bool needOpen = !hasPos;
        bool needMargin = needOpen || pos.margin < targetMargin;
        if (!needDeposit && !needOpen && !needMargin) {
            console.log(isLong ? "Step 2: seed long already complete (skipped)" : "Step 3: seed short already complete (skipped)");
            return;
        }

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast(seedPk);
        if (needDeposit) {
            uint256 delta = SEED_DEPOSIT_USDC - currentBal;
            IERC20(ctx.usdc).approve(ctx.vault, delta);
            ch.deposit(ctx.usdc, delta);
        }
        if (needOpen) {
            uint256 feeBps = SeedLimits.feeBpsOf(ctx.registryAddr, H100_PERP);
            uint256 limit = isLong
                ? SeedLimits.longMaxQuoteIn(ctx.targetVamm, openSize, feeBps)
                : SeedLimits.shortMinQuoteOut(ctx.targetVamm, openSize, feeBps);
            ch.openPosition(H100_PERP, isLong, openSize, limit, SeedLimits.deadline());
        }
        if (needMargin) {
            IClearingHouse.PositionView memory afterOpen = ch.getPosition(seedAddr, H100_PERP);
            uint256 want = needOpen ? afterOpen.margin + SEED_MARGIN_X18 : targetMargin;
            if (afterOpen.margin < want) {
                ch.addMargin(H100_PERP, want - afterOpen.margin);
            }
        }
        vm.stopBroadcast();

        IClearingHouse.PositionView memory finalPos = ch.getPosition(seedAddr, H100_PERP);
        console.log(isLong ? "Step 2: seed long ready" : "Step 3: seed short ready");
        console.log("  size: ");
        console.logInt(finalPos.size);
        console.log("  entry price: ", finalPos.entryPriceX18);
    }

    function _requireAllowlistGuard(bool allowlistWasEnforced, bool keepAllowlist) internal pure {
        require(!allowlistWasEnforced || keepAllowlist, "allowlist already enforced; set KEEP_ALLOWLIST_ENFORCED=true");
    }

    /// @dev Forwarding wrapper preserved for R4_Fixes.t.sol compatibility.
    function _alreadyFreshAtTarget(address h100Adapter) internal view returns (bool) {
        return SafeOiCaps.alreadyFreshAtTarget(h100Adapter, INITIAL_PRICE_X18);
    }
}
