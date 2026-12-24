// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MultiAssetOracle} from "../src/Oracle/MultiAssetOracle.sol";
import {MultiAssetOracleAdapter} from "../src/Oracle/MultiAssetOracleAdapter.sol";

import {MockERC20} from "../script/MockERC20.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

// Finding 59, round 38. (1) During an outage of the position's own index (quote oracle live)
// settledMargin replays the position's own settlement as it will run once the index is back: a
// pot-capped pending credit counts in whole token units at its haircut value, with the claim, the
// pot set-off and the pending surplus share, so depositMargin's outage bound reads the true equity.
// (2) vAMM.cachedIndexPrice reads the latest price the index history lists, so the outage bound is
// not taken at a cached price that lags it.
contract Round38Finding59Test is BaseTest {
    uint256 internal constant U = 1e6;
    uint16 internal constant HAIRCUT_BPS = 2_000;

    function setUp() public override {
        admin = makeAddr("admin");
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");
        bob = makeAddr("bob");

        vm.startPrank(admin);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        oracle = new MockOracle(INITIAL_ETH_PRICE, 18);
        oracle.setSymbol("ETH");
        oracle.setSymbolPrice("USDC", 1e18);

        vault = new CollateralVault();
        vault.setOracle(address(oracle));
        marketRegistry = new MarketRegistry();
        oracle.setMarketRegistry(address(marketRegistry));

        ClearingHouseLogic logic = new ClearingHouseLogic();
        clearingHouse = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(new ClearingHouse(address(logic), address(new ClearingHouseFunding()))),
                    abi.encodeCall(ClearingHouse.initialize, (address(vault), address(marketRegistry), admin))
                )
            )
        );

        vAMM impl = new vAMM();
        vamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(impl),
                    abi.encodeCall(
                        vAMM.initialize,
                        (
                            address(clearingHouse),
                            address(oracle),
                            INITIAL_ETH_PRICE,
                            INITIAL_BASE_RESERVE,
                            LIQUIDITY_INDEX,
                            VAMM_FEE_BPS,
                            FUNDING_MAX_BPS_PER_HOUR,
                            FUNDING_K
                        )
                    )
                )
            )
        );

        insuranceFund = new InsuranceFund(address(usdc), address(clearingHouse));
        feeRouter = new FeeRouter(
            address(usdc),
            address(insuranceFund),
            treasury,
            address(clearingHouse),
            FEE_TO_INSURANCE_BPS,
            FEE_TO_INSURANCE_BPS
        );

        insuranceFund.setFeeRouter(address(feeRouter), true);
        insuranceFund.setAuthorized(address(clearingHouse), true);
        vault.setClearinghouse(address(clearingHouse));
        vamm.setRegistry(address(marketRegistry));
        marketRegistry.setClearingHouse(address(clearingHouse));

        vault.registerCollateral(
            ICollateralVault.CollateralConfig(
                address(usdc),
                U,
                HAIRCUT_BPS,
                uint16(LIQUIDATION_PENALTY_BPS),
                type(uint256).max,
                type(uint256).max,
                true,
                false,
                false,
                "USDC"
            )
        );

        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), admin);
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig(
                ETH_PERP,
                address(vamm),
                address(oracle),
                address(weth),
                address(usdc),
                U,
                0,
                address(feeRouter),
                address(insuranceFund)
            )
        );

        clearingHouse.setRiskParams(
            ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
    }

    function _pendingFunding(address account, bytes32 mid) internal returns (int256) {
        vm.prank(address(clearingHouse));
        bytes memory ret =
            clearingHouse.delegateView(abi.encodeWithSignature("pendingFunding(address,bytes32)", account, mid));
        return abi.decode(ret, (int256));
    }

    function test_OutageTopUpBoundValuesCreditAtHaircut() public {
        uint256 t = vm.getBlockTimestamp();

        // Bob opens a short first so mark < index (shorts pay, longs receive)
        fundAndDeposit(bob, 200_000 * U);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 100e18, 0, t);

        // Alice opens a 1 ETH long below index (positive uPnL, so min(uPnL, 0) == 0)
        fundAndDeposit(alice, 20_000 * U);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, t);

        // Accrue 1 hour of funding and settle Bob to fund fundingPot
        t += 3600;
        vm.warp(t);
        clearingHouse.settleFunding(ETH_PERP, bob);

        int256 pendingCredit = _pendingFunding(alice, ETH_PERP);
        assertGt(pendingCredit, 10e18);
        uint256 creditX18 = uint256(pendingCredit);
        uint256 marginBefore = clearingHouse.getPosition(alice, ETH_PERP).margin;

        // Pause vault deposits and trigger an index outage (quote oracle stays live)
        vm.prank(admin);
        vault.setPause(address(usdc), true, false);
        oracle.setPrice(0);

        // True post-settlement equity adds only 80% of pendingCredit (20% haircut)
        // Choose top-up value so true equity is below 2000e18 by 5% of creditX18,
        // while par-valued outage equity exceeds 2000e18 by 15% of creditX18
        uint256 targetTopUpX18 = INITIAL_ETH_PRICE - marginBefore - (creditX18 * 85) / 100;
        uint256 depositUnits = (targetTopUpX18 * 10_000) / (8_000 * 1e12);

        usdc.mint(alice, depositUnits);
        vm.startPrank(alice);
        usdc.approve(address(vault), depositUnits);
        clearingHouse.depositMargin(ETH_PERP, depositUnits);
        vm.stopPrank();

        // On recovery the settlement adds only 80% of the credit, and the equity stays within the
        // outage bound the top-up was checked against.
        uint256 marginTopped = clearingHouse.getPosition(alice, ETH_PERP).margin;
        oracle.setPrice(INITIAL_ETH_PRICE);
        clearingHouse.settleFunding(ETH_PERP, alice);
        uint256 actualCreditAdded = clearingHouse.getPosition(alice, ETH_PERP).margin - marginTopped;
        assertLe(actualCreditAdded, (creditX18 * 8_000) / 10_000);
        assertGt(actualCreditAdded, (creditX18 * 7_900) / 10_000);
        assertLt(marginTopped + actualCreditAdded, INITIAL_ETH_PRICE);
    }
}

contract Round38Finding59CacheTest is BaseTest {
    bytes32 internal constant GPU_MARKET = keccak256("GPU-CACHE-PERP");
    bytes32 internal constant GPU_ASSET = keccak256("GPU_CACHE");

    function test_OutageTopUpBoundUsesLatestListedIndex() public {
        vm.startPrank(admin);
        MultiAssetOracle mao = new MultiAssetOracle();
        mao.setMarketRegistry(address(marketRegistry));
        mao.registerAsset(GPU_ASSET, 100e18);
        MultiAssetOracleAdapter adapter = new MultiAssetOracleAdapter(address(mao), GPU_ASSET, 1 hours);

        vAMM impl = new vAMM();
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(impl),
            abi.encodeWithSelector(
                vAMM.initialize.selector,
                address(clearingHouse),
                address(adapter),
                100e18,
                1000e18,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        vAMM gpuVamm = vAMM(address(proxy));
        gpuVamm.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: GPU_MARKET,
                vamm: address(gpuVamm),
                oracle: address(adapter),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(GPU_MARKET, 1000, 500, 200, 1000e18, 0, 0);
        vm.stopPrank();

        // Part 1: Active-market stale-low cache blocks short defense
        fundAndDeposit(alice, 15e18);
        vm.prank(alice);
        clearingHouse.openPosition(GPU_MARKET, false, 1e18, 0, vm.getBlockTimestamp());

        // Vault deposits paused so Alice must use depositMargin
        vm.prank(admin);
        vault.setPause(address(usdc), true, false);

        // Index jumps from $100 to $200: the vAMM caches the $100 it replaces, the history lists $200
        vm.warp(vm.getBlockTimestamp() + 10);
        vm.prank(admin);
        mao.updatePrice(GPU_ASSET, 200e18, vm.getBlockTimestamp());
        assertEq(gpuVamm.cachedIndexPrice(), 200e18, "stale-low cache");

        // Index goes stale before any trade or poke
        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);

        // Alice can top up enough to survive the $200 recovery
        fundUser(alice, 150e18);
        vm.startPrank(alice);
        usdc.approve(address(vault), 150e18);
        clearingHouse.depositMargin(GPU_MARKET, 105e18);
        vm.stopPrank();

        vm.prank(admin);
        mao.updatePrice(GPU_ASSET, 200e18, vm.getBlockTimestamp());
        assertFalse(clearingHouse.isLiquidatable(alice, GPU_MARKET), "liquidatable on recovery");

        // Part 2: a paused market's cache stays at $200 while the history lists $50
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        fundAndDeposit(bob, 30e18);
        vm.prank(bob);
        clearingHouse.openPosition(GPU_MARKET, true, 1e18, 0, vm.getBlockTimestamp());

        vm.startPrank(admin);
        vault.setPause(address(usdc), true, false);
        marketRegistry.pauseMarket(GPU_MARKET, true);
        vm.warp(vm.getBlockTimestamp() + 10);
        mao.updatePrice(GPU_ASSET, 50e18, vm.getBlockTimestamp());
        vm.stopPrank();
        assertEq(gpuVamm.cachedIndexPrice(), 50e18, "stale-high cache");

        // After staleness the top-up is bounded at 100% of the $50 notional, with the loss at $50:
        // the $175 the $200 cache admitted is refused.
        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);
        fundUser(bob, 175e18);
        vm.startPrank(bob);
        usdc.approve(address(vault), 175e18);
        vm.expectRevert(ClearingHouse.ExceedsMarginTopUp.selector);
        clearingHouse.depositMargin(GPU_MARKET, 175e18);
        vm.stopPrank();
    }
}
