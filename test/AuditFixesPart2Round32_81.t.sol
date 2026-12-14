// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockERC20} from "script/MockERC20.sol";
import {MockOracle} from "test/mocks/MockOracle.sol";
import {CollateralVault} from "src/CollateralVault.sol";
import {MarketRegistry} from "src/MarketRegistry.sol";
import {ClearingHouse} from "src/ClearingHouse.sol";
import {ClearingHouseLogic} from "src/ClearingHouseLogic.sol";
import {ClearingHouseFunding} from "src/ClearingHouseFunding.sol";
import {vAMM} from "src/vAMM.sol";
import {FeeRouter} from "src/FeeRouter.sol";
import {InsuranceFund} from "src/InsuranceFund.sol";
import {ICollateralVault} from "src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Finding 81: a funding or holding-fee debit rounded up to whole quote-token units credits
///         what it took beyond the debit to the position, and the next debit of the same kind is
///         reduced by that credit first, so settling a position every second (anyone can call
///         settleFunding) charges the round-up once in total instead of once per settlement.
contract AuditFixesPart2Round32_81Test is BaseTest {
    uint256 internal constant U = 1e6;
    uint256 internal constant SECONDS_SETTLED = 100;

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

    function test_PerSecondSettlementChargesTheHoldingFeeRoundUpOnce() public {
        fundAndDeposit(alice, 10_000 * U);
        fundAndDeposit(bob, 10_000 * U);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 1); // one basis point per year

        uint256 aliceBefore = vault.balanceOf(alice, address(usdc));
        uint256 bobBefore = vault.balanceOf(bob, address(usdc));
        uint256 t0 = vm.getBlockTimestamp();

        // A third party settles alice every second, bob is settled once at the end
        for (uint256 i = 1; i <= SECONDS_SETTLED; i++) {
            vm.warp(t0 + i);
            clearingHouse.settleFunding(ETH_PERP, alice);
        }
        clearingHouse.settleFunding(ETH_PERP, bob);

        uint256 aliceCharged = aliceBefore - vault.balanceOf(alice, address(usdc));
        uint256 bobCharged = bobBefore - vault.balanceOf(bob, address(usdc));

        assertEq(bobCharged, 1, "the whole period costs one unit");
        assertEq(aliceCharged, 1, "per-second settlement charged more than the period");
        // The unit alice paid beyond the fee is held as her credit, and the fee router got exactly
        // the units the payers lost
        assertGt(clearingHouse.getPosition(alice, ETH_PERP).holdingFeeRoundCreditX18, 0);
        assertEq(clearingHouse.pendingTradeFees(address(feeRouter), address(usdc)), aliceCharged + bobCharged);
    }

    /// @dev The same for funding: alice, a payer settled every second, pays what bob, an identical
    ///      payer settled once, pays, within the one unit the last round-up takes.
    function test_PerSecondSettlementChargesTheFundingRoundUpOnce() public {
        fundAndDeposit(alice, 10_000 * U);
        fundAndDeposit(bob, 10_000 * U);
        address carol = makeAddr("carol");
        fundAndDeposit(carol, 100_000 * U);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        // The mark is above the index: longs pay
        assertGt(vamm.getMarkPrice(), oracle.getPrice());

        uint256 aliceBefore = vault.balanceOf(alice, address(usdc));
        uint256 bobBefore = vault.balanceOf(bob, address(usdc));
        uint256 potBefore = clearingHouse.fundingPot(ETH_PERP);
        uint256 surplusBefore = clearingHouse.fundingSurplus(ETH_PERP);
        uint256 t0 = vm.getBlockTimestamp();
        for (uint256 i = 1; i <= SECONDS_SETTLED; i++) {
            vm.warp(t0 + i);
            clearingHouse.settleFunding(ETH_PERP, alice);
        }
        clearingHouse.settleFunding(ETH_PERP, bob);
        uint256 aliceCharged = aliceBefore - vault.balanceOf(alice, address(usdc));
        uint256 bobCharged = bobBefore - vault.balanceOf(bob, address(usdc));
        assertGt(bobCharged, 0, "no funding");
        assertLe(aliceCharged, bobCharged + 1, "per-second settlement charged a unit per call");
        // Every unit the payers lost is in the pot or the surplus
        assertEq(
            clearingHouse.fundingPot(ETH_PERP) + clearingHouse.fundingSurplus(ETH_PERP) - potBefore - surplusBefore,
            aliceCharged + bobCharged
        );
    }

    /// @dev Settling a payer `n` times books, in total, the same surplus share (within one unit) as
    ///      settling it once at the end: each settlement's fraction of a unit is carried for the
    ///      market instead of staying in the pot.
    function testFuzz_RepeatedSettlementsMoveAtMostOneSurplusUnit(uint8 nRaw, uint16 stepRaw) public {
        uint256 n = bound(nRaw, 2, 40);
        // The whole period stays within the one hour funding gap cap, so both settle the same funding
        uint256 step = bound(stepRaw, 1, 3600 / n);
        fundAndDeposit(alice, 10_000 * U);
        fundAndDeposit(bob, 10_000 * U);
        address carol = makeAddr("carol");
        fundAndDeposit(carol, 100_000 * U);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        assertGt(vamm.getMarkPrice(), oracle.getPrice());

        uint256 t0 = vm.getBlockTimestamp();
        uint256 snap = vm.snapshotState();
        for (uint256 i = 1; i <= n; i++) {
            vm.warp(t0 + i * step);
            clearingHouse.settleFunding(ETH_PERP, alice);
        }
        uint256 surplusMany = clearingHouse.fundingSurplus(ETH_PERP);

        vm.revertToState(snap);
        vm.warp(t0 + n * step);
        clearingHouse.settleFunding(ETH_PERP, alice);
        uint256 surplusOnce = clearingHouse.fundingSurplus(ETH_PERP);

        assertGt(surplusOnce, 0, "no surplus");
        assertApproxEqAbs(surplusMany, surplusOnce, 1, "repeated settlements moved surplus into the pot");
    }
}
