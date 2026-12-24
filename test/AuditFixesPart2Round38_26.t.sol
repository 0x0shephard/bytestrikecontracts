// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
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

// Finding 26, round 38. The holding fee reads no index price: the fee index already integrates the
// index over the live funding time, so a fee accrued before an index outage still counts in
// pendingFunding and settledMargin during it, and depositMargin's outage bound lets a trader
// collateralize it.
contract Round38Finding26Test is BaseTest {
    uint256 internal constant U = 1e6;

    function setUp() public override {
        admin = makeAddr("admin");
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");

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
                0,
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

    function test_AccruedHoldingFeeCountsDuringIndexOutage() public {
        uint256 t = vm.getBlockTimestamp();

        // Alice opens a 1 ETH long
        fundAndDeposit(alice, 2_000 * U);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, t);

        // Enable 100%/yr holding fee and run 10 hourly market-only keeper settlements
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 10_000);
        for (uint256 i = 0; i < 10; i++) {
            t += 3600;
            vm.warp(t);
            clearingHouse.settleFunding(ETH_PERP, address(0));
        }

        // Before outage: Alice owes ~$2.283 of accrued holding fee
        int256 pendingBefore = _pendingFunding(alice, ETH_PERP);
        assertLt(pendingBefore, -2e18);
        uint256 accruedFee = uint256(-pendingBefore);

        uint256 marginBefore = clearingHouse.getPosition(alice, ETH_PERP).margin;
        uint256 entryPrice = clearingHouse.getPosition(alice, ETH_PERP).entryPriceX18;
        uint256 lossAtCached = entryPrice > INITIAL_ETH_PRICE ? entryPrice - INITIAL_ETH_PRICE : 0;

        // Pause vault deposits and trigger an index outage
        vm.prank(admin);
        vault.setPause(address(usdc), true, false);
        oracle.setPrice(0);

        // The fee accrued before the outage still counts
        assertEq(_pendingFunding(alice, ETH_PERP), pendingBefore, "fee dropped during the outage");

        // Alice tries to top up to cover 100% cached notional + $1 of her ~$2.283 owed fee
        uint256 topUpX18 = INITIAL_ETH_PRICE - marginBefore + lossAtCached + 1e18;
        uint256 topUpUnits = topUpX18 / 1e12;
        assertLt(marginBefore + topUpUnits * 1e12 - lossAtCached - accruedFee, INITIAL_ETH_PRICE);

        usdc.mint(alice, topUpUnits);
        vm.startPrank(alice);
        usdc.approve(address(vault), topUpUnits);
        clearingHouse.depositMargin(ETH_PERP, topUpUnits);
        vm.stopPrank();

        // Confirm on recovery that the full accrued fee is immediately charged on settlement
        oracle.setPrice(INITIAL_ETH_PRICE);
        uint256 balBefore = vault.balanceOf(alice, address(usdc));
        clearingHouse.settleFunding(ETH_PERP, alice);
        uint256 chargedUnits = balBefore - vault.balanceOf(alice, address(usdc));
        assertGe(chargedUnits * 1e12, accruedFee);
    }
}
