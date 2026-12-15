// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "test/BaseTest.sol";
import {MockERC20} from "script/MockERC20.sol";
import {MockOracle} from "test/mocks/MockOracle.sol";
import {CollateralVault} from "src/CollateralVault.sol";
import {MarketRegistry} from "src/MarketRegistry.sol";
import {ClearingHouse} from "src/ClearingHouse.sol";
import {ClearingHouseFunding} from "src/ClearingHouseFunding.sol";
import {ClearingHouseLogic} from "src/ClearingHouseLogic.sol";
import {vAMM} from "src/vAMM.sol";
import {FeeRouter} from "src/FeeRouter.sol";
import {InsuranceFund} from "src/InsuranceFund.sol";
import {ICollateralVault} from "src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Finding 26: the holding fee's destination is credited the token units the payer is debited.
contract AuditFixesPart2Rescan26Test is BaseTest {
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
        ClearingHouseLogic logic = new ClearingHouseLogic();
        clearingHouse = ClearingHouse(address(new ERC1967Proxy(
            address(new ClearingHouse(address(logic), address(new ClearingHouseFunding()))),
            abi.encodeCall(ClearingHouse.initialize, (address(vault), address(marketRegistry), admin))
        )));
        vAMM impl = new vAMM();
        vamm = vAMM(address(new ERC1967Proxy(
            address(impl), abi.encodeCall(vAMM.initialize, (
                address(clearingHouse), address(oracle), INITIAL_ETH_PRICE, INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX, VAMM_FEE_BPS, FUNDING_MAX_BPS_PER_HOUR, FUNDING_K
            ))
        )));
        insuranceFund = new InsuranceFund(address(usdc), address(clearingHouse));
        feeRouter = new FeeRouter(
            address(usdc), address(insuranceFund), treasury, address(clearingHouse),
            FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS
        );
        insuranceFund.setFeeRouter(address(feeRouter), true);
        insuranceFund.setAuthorized(address(clearingHouse), true);
        vault.setClearinghouse(address(clearingHouse));
        vamm.setRegistry(address(marketRegistry));
        marketRegistry.setClearingHouse(address(clearingHouse));
        vault.registerCollateral(ICollateralVault.CollateralConfig(
            address(usdc), U, 0, uint16(LIQUIDATION_PENALTY_BPS),
            type(uint256).max, type(uint256).max, true, false, false, "USDC"
        ));
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), admin);
        marketRegistry.addMarket(IMarketRegistry.AddMarketConfig(
            ETH_PERP, address(vamm), address(oracle), address(weth), address(usdc), U,
            TRADE_FEE_BPS, address(feeRouter), address(insuranceFund)
        ));
        clearingHouse.setRiskParams(
            ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS,
            PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
    }

    function test_HoldingFeeBooksTheUnitsDebited() public {
        fundAndDeposit(alice, 10_000 * U);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        oracle.setPrice(vamm.getMarkPrice()); // eliminate ordinary funding from this test
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 1); // one basis point per year

        uint256 payerBefore = vault.balanceOf(alice, address(usdc));
        uint256 routerBefore = vault.balanceOf(address(feeRouter), address(usdc));
        uint256 pendingBefore = clearingHouse.pendingTradeFees(address(feeRouter), address(usdc));
        uint256 physicalBefore = usdc.balanceOf(address(vault));
        uint256 marginBefore = clearingHouse.getPosition(alice, ETH_PERP).margin;

        vm.warp(block.timestamp + 1);
        clearingHouse.settleFunding(ETH_PERP, alice);

        uint256 paidX18 = marginBefore - clearingHouse.getPosition(alice, ETH_PERP).margin;
        assertGt(paidX18, 0, "no holding fee accrued");
        // The margin drops by the value of the one micro-USDC debited (issue 61), not the sub-micro fee.
        assertEq(paidX18, 1e12, "margin not cut by the value of the unit debited");
        assertEq(payerBefore - vault.balanceOf(alice, address(usdc)), 1, "payer debit");
        // The unit the payer lost is booked to the fee router.
        assertEq(vault.balanceOf(address(feeRouter), address(usdc)) - routerBefore, 1, "router booking");
        assertEq(clearingHouse.pendingTradeFees(address(feeRouter), address(usdc)) - pendingBefore, 1, "pending fee");
        assertEq(usdc.balanceOf(address(vault)), physicalBefore, "vault tokens moved");

        // What the unit took beyond the fee is the position's credit (finding 81), so the next
        // second's fee is paid from it and no second unit is debited.
        uint256 credit = clearingHouse.getPosition(alice, ETH_PERP).holdingFeeRoundCreditX18;
        assertGt(credit, 0, "no rounding credit");
        vm.warp(block.timestamp + 1);
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(payerBefore - vault.balanceOf(alice, address(usdc)), 1, "repeat payer debit");
        assertEq(vault.balanceOf(address(feeRouter), address(usdc)) - routerBefore, 1, "repeat router booking");
        assertEq(clearingHouse.pendingTradeFees(address(feeRouter), address(usdc)) - pendingBefore, 1, "repeat pending fee");
        assertLt(clearingHouse.getPosition(alice, ETH_PERP).holdingFeeRoundCreditX18, credit, "credit not used");

        // The booked unit reaches the router.
        uint256 delivered = usdc.balanceOf(address(feeRouter)) + usdc.balanceOf(address(insuranceFund));
        clearingHouse.sweepFees(address(feeRouter), address(usdc));
        assertEq(usdc.balanceOf(address(feeRouter)) + usdc.balanceOf(address(insuranceFund)) - delivered, 1);
    }
}
