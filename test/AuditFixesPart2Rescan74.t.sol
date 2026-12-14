// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "test/BaseTest.sol";
import {IFeeRouter} from "src/Interfaces/IFeeRouter.sol";
import {Vm} from "forge-std/Vm.sol";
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

/// @notice Finding 74: the keeper's and the protocol's penalty shares together never collect more
///         token units than the capped penalty converts to.
contract AuditFixesPart2Rescan74Test is BaseTest {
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
        // The whole episode may charge one micro-USDC of penalty.
        clearingHouse.setRiskParams(ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, 1e12, 0, 0);
        vm.stopPrank();
    }

    function _routed(Vm.Log[] memory logs) internal view returns (uint256 amount) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(feeRouter) && logs[i].topics[0] == IFeeRouter.LiquidationPenaltyRouted.selector) {
                (uint256 got,,) = abi.decode(logs[i].data, (uint256, uint256, uint256));
                amount += got;
            }
        }
    }

    function test_PenaltySharesDoNotExceedTheCapInUnits() public {
        liquidator = makeAddr("liquidator");
        vm.prank(admin);
        clearingHouse.setWhitelistedLiquidator(liquidator, true);
        fundAndDeposit(alice, 10_000 * U);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        oracle.setPrice(INITIAL_ETH_PRICE * 96 / 100);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP));

        uint256 keeperBefore = vault.balanceOf(liquidator, address(usdc));
        uint256 pendingBefore = clearingHouse.pendingLiqPenalties(address(feeRouter), address(usdc));
        vm.recordLogs();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "not fully liquidated");

        uint256 keeperUnits = vault.balanceOf(liquidator, address(usdc)) - keeperBefore;
        uint256 routerUnits = _routed(vm.getRecordedLogs())
            + clearingHouse.pendingLiqPenalties(address(feeRouter), address(usdc)) - pendingBefore;
        // A cap of 1e12 (1e18 value) is one token unit: the trader pays exactly that.
        assertEq(keeperUnits + routerUnits, 1, "shares exceed the capped penalty");
    }
}
