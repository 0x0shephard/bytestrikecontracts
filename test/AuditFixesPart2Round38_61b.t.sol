// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {Round38Finding61Test} from "./AuditFixesPart2Round38_61.t.sol";
import {console2} from "forge-std/console2.sol";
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


// Finding 61, round 38 (b). A funding debit bound by the owed penalty share units (balance net of
// them worth less than the reserved margin) pays once per settlement: the retry and any later
// settlement at the same timestamp pay nothing more of it, so the settlement is final and the retry
// loop stops after one round, in the settlement and in the settledMargin replay alike.
contract Round38Finding61bTest is Round38Finding61Test {
    function _setUpSharedCapAccount() internal returns (uint256 t) {
        fundAndDeposit(alice, 400 * U);
        t = vm.getBlockTimestamp();
        vm.startPrank(alice);
        clearingHouse.openPosition(M0, true, 5e18, 0, t);
        clearingHouse.openPosition(M1, true, 5e18, 0, t);
        vm.stopPrank();
        for (uint256 i = 0; i < 2; i++) {
            idx[i].setPrice(_vamm(i).getMarkPrice());
        }
        // Owed penalty share units on M1 (reachable after a partial liquidation; written directly here,
        // as test/AuditFixesPart2Round38_10.t.sol does): all of the balance but 0.1 USDC.
        uint256 bal = vault.balanceOf(alice, address(usdc));
        bytes32 slot = keccak256(abi.encode(M1, keccak256(abi.encode(alice, uint256(27)))));
        vm.store(address(clearingHouse), slot, bytes32(bal - 100_000));
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, M1), bal - 100_000, "owed slot");

        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(M0, 10_000);
        for (uint256 h = 0; h < 10; h++) {
            t += 1 hours;
            vm.warp(t);
            clearingHouse.settleFunding(M0, address(0));
            clearingHouse.settleFunding(M1, address(0));
        }
    }

    function test_SharedCappedDebitSettlesOncePerTimestamp() public {
        _setUpSharedCapAccount();

        clearingHouse.settleFunding(M0, alice);
        uint256 debt1 = _debt(0);
        uint256 bal1 = vault.balanceOf(alice, address(usdc));
        assertGt(debt1, 0, "debt after the first settlement");

        // The view, read right after the settlement, predicts nothing more paid.
        (uint256 viewDebt,) = abi.decode(_settledMarginOf(alice, M0), (uint256, int256));
        assertEq(viewDebt, debt1, "view");

        clearingHouse.settleFunding(M0, alice);
        clearingHouse.settleFunding(M1, alice);
        assertEq(_debt(0), debt1, "a second settlement in the block paid more debt");
        assertEq(vault.balanceOf(alice, address(usdc)), bal1, "a second settlement debited the balance");

        // At a later timestamp the debit pays once again, as the view predicts.
        vm.warp(vm.getBlockTimestamp() + 1);
        (viewDebt,) = abi.decode(_settledMarginOf(alice, M0), (uint256, int256));
        clearingHouse.settleFunding(M0, alice);
        assertLt(vault.balanceOf(alice, address(usdc)), bal1, "a later settlement pays again");
        assertEq(_debt(0), viewDebt, "view at the later timestamp");
    }
}

/// @dev Twenty markets in the same state: the retry stops after one round, so a settlement, the
///      liquidatable view and a liquidation stay far below a block.
contract Round38Finding61bGasTest is BaseTest {
    uint256 internal constant U = 1e6;
    uint256 internal constant N = 20;

    MockOracle[N] internal idx;
    bytes32[N] internal ids;

    function setUp() public override {
        admin = makeAddr("admin");
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        liquidator = makeAddr("liquidator");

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
        insuranceFund = new InsuranceFund(address(usdc), address(clearingHouse));
        feeRouter = new FeeRouter(
            address(usdc), address(insuranceFund), treasury, address(clearingHouse), FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS
        );
        insuranceFund.setFeeRouter(address(feeRouter), true);
        insuranceFund.setAuthorized(address(clearingHouse), true);
        vault.setClearinghouse(address(clearingHouse));
        marketRegistry.setClearingHouse(address(clearingHouse));
        vault.registerCollateral(
            ICollateralVault.CollateralConfig(
                address(usdc), U, 0, uint16(LIQUIDATION_PENALTY_BPS), type(uint256).max, type(uint256).max, true, false, false, "USDC"
            )
        );
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), admin);
        for (uint256 i = 0; i < N; i++) {
            ids[i] = keccak256(abi.encode("GAS", i));
            idx[i] = new MockOracle(INITIAL_ETH_PRICE, 18);
            idx[i].setMarketRegistry(address(marketRegistry));
            vAMM v = vAMM(
                address(
                    new ERC1967Proxy(
                        address(new vAMM()),
                        abi.encodeCall(
                            vAMM.initialize,
                            (
                                address(clearingHouse),
                                address(idx[i]),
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
            v.setRegistry(address(marketRegistry));
            marketRegistry.addMarket(
                IMarketRegistry.AddMarketConfig(
                    ids[i], address(v), address(idx[i]), address(weth), address(usdc), U, 0, address(feeRouter), address(insuranceFund)
                )
            );
            // 1% maintenance margin, initial margin one bps above it, no penalty
            clearingHouse.setRiskParams(ids[i], 101, 100, 0, 0, 0, 0);
        }
        clearingHouse.setWhitelistedLiquidator(liquidator, true);
        vm.stopPrank();
    }

    function _vamm(uint256 i) internal view returns (vAMM) {
        return vAMM(marketRegistry.getMarket(ids[i]).vamm);
    }

    function test_TwentySharedCappedMarketsStayCheap() public {
        _setUpAccount();
        uint256 g = gasleft();
        assertTrue(clearingHouse.isLiquidatable(alice, ids[0]), "liquidatable");
        uint256 used = g - gasleft();
        console2.log("isLiquidatable gas", used);
        assertLt(used, 10_000_000, "isLiquidatable gas");

        g = gasleft();
        clearingHouse.settleFunding(ids[0], alice);
        used = g - gasleft();
        console2.log("settleFunding gas", used);
        assertLt(used, 10_000_000, "settleFunding gas");

        vm.prank(liquidator);
        g = gasleft();
        clearingHouse.liquidate(alice, ids[0], 5e18, 0);
        used = g - gasleft();
        console2.log("liquidate gas", used);
        assertLt(used, 10_000_000, "liquidate gas");
    }

    function _setUpAccount() internal {
        // 20 longs of notional ~10,000 each, margin ~150 each (1% initial margin plus the slice loss).
        fundAndDeposit(alice, 3_100 * U);
        uint256 t = vm.getBlockTimestamp();
        vm.startPrank(alice);
        for (uint256 i = 0; i < N; i++) {
            clearingHouse.openPosition(ids[i], true, 5e18, 0, t);
        }
        vm.stopPrank();
        for (uint256 i = 0; i < N; i++) {
            idx[i].setPrice(_vamm(i).getMarkPrice());
        }
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        uint256 bal = vault.balanceOf(alice, address(usdc));
        console2.log("reserved", reserved / 1e18, "balance", bal / U);
        // Owed penalty share units on the last market (reachable after a partial liquidation): the
        // balance's value net of them is half the reserved margin.
        uint256 owed = bal - reserved / 2 / 1e12;
        bytes32 slot = keccak256(abi.encode(ids[N - 1], keccak256(abi.encode(alice, uint256(27)))));
        vm.store(address(clearingHouse), slot, bytes32(owed));

        vm.startPrank(admin);
        for (uint256 i = 0; i < N; i++) {
            clearingHouse.setHoldingFeeRate(ids[i], 10_000);
        }
        vm.stopPrank();
        // ~90 hours of a 100%/year holding fee: ~100 per market, above what the shared cap lets pay.
        for (uint256 h = 0; h < 90; h++) {
            t += 1 hours;
            vm.warp(t);
            for (uint256 i = 0; i < N; i++) {
                clearingHouse.settleFunding(ids[i], address(0));
            }
        }
    }
}
