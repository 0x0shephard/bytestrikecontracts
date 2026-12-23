// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {ClearingHouse} from "../src/ClearingHouse.sol";

// Review 61 (round 29): after a socialized loss (lossIndex < RAY) CollateralVault._debit burns shares
// rounded up, so a debit of `paid` units can lower balanceOf by paid + 1. A capped funding debit on
// Market A is sized so the balance drop, not the units requested, stays within A's cap, and the
// margin is cut by that drop: healthy sibling B keeps its backing and is not liquidatable.
contract AuditFixesPart2Round29_61Test is BaseTest {
    bytes32 internal constant MARKET_A = keccak256("ETH-A-USDC6");
    bytes32 internal constant MARKET_B = keccak256("ETH-B-USDC6");

    uint256 internal constant PLAN_IMR_BPS = 1000;
    uint256 internal constant PLAN_MMR_BPS = 500;
    uint256 internal constant PLAN_PENALTY_BPS = 200;

    MockERC20 internal usdc6;
    MockOracle internal oracleA;
    MockOracle internal oracleB;
    vAMM internal vammA;
    vAMM internal vammB;
    InsuranceFund internal emptyFund6;
    FeeRouter internal router6;
    address internal carol;
    address internal victim;

    function setUp() public override {
        super.setUp();
        carol = makeAddr("carol");
        victim = makeAddr("victim");

        vm.startPrank(admin);
        usdc6 = new MockERC20("USDC6", "USDC6", 6);
        oracle.setSymbolPrice("USDC6", 1e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc6),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 1_000_000_000e6,
                accountCap: 1_000_000_000e6,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC6"
            })
        );

        emptyFund6 = new InsuranceFund(address(usdc6), address(clearingHouse));
        router6 = new FeeRouter(address(usdc6), address(emptyFund6), treasury, address(clearingHouse), 5000, 3000);
        emptyFund6.setFeeRouter(address(router6), true);
        emptyFund6.setAuthorized(address(clearingHouse), true);

        (oracleA, vammA) = _deployMarket(MARKET_A);
        (oracleB, vammB) = _deployMarket(MARKET_B);
        vm.stopPrank();
    }

    function _deployMarket(bytes32 marketId) internal returns (MockOracle mkOracle, vAMM mkVamm) {
        mkOracle = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(mkOracle),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        mkVamm = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        mkVamm.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: marketId,
                vamm: address(mkVamm),
                oracle: address(mkOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc6),
                baseUnit: 1e6,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(router6),
                insuranceFund: address(emptyFund6)
            })
        );
        clearingHouse.setRiskParams(marketId, PLAN_IMR_BPS, PLAN_MMR_BPS, PLAN_PENALTY_BPS, PENALTY_CAP, 0, 0);
    }

    function _deposit6(address who, uint256 amt) internal {
        usdc6.mint(who, amt);
        vm.startPrank(who);
        usdc6.approve(address(vault), amt);
        clearingHouse.deposit(address(usdc6), amt);
        vm.stopPrank();
    }

    function _socializeToSubRay() internal returns (uint256 idx) {
        _deposit6(alice, 5_200e6);
        _deposit6(bob, 100_000e6);
        _deposit6(carol, 25_000e6);

        vm.prank(alice);
        clearingHouse.openPosition(MARKET_A, true, 20e18, 0, block.timestamp);

        oracleA.setPrice(1_500e18);
        vm.prank(bob);
        clearingHouse.openPosition(MARKET_A, false, 150e18, 0, block.timestamp);

        liquidateFully(alice, MARKET_A, bob);
        idx = vault.lossIndex(address(usdc6));
        assertLt(idx, 1e27, "lossIndex did not drop below RAY");

        vm.prank(bob);
        clearingHouse.closePosition(MARKET_A, 150e18, 0, block.timestamp);
        oracleA.setPrice(2_000e18);
        _deposit6(bob, 200_000e6);
    }

    function test_CappedFundingDebitShareRoundingKeepsSiblingBacked() public {
        uint256 idx = _socializeToSubRay();

        // Victim deposits and opens 10 ETH longs on both Market A (payer) and Market B (healthy sibling)
        _deposit6(victim, 5_000e6);
        vm.startPrank(victim);
        clearingHouse.openPosition(MARKET_A, true, 10e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 10e18, 0, block.timestamp);
        vm.stopPrank();

        // Align sibling B's margin to an exact integer multiple of 1e12 so there is zero sub-micro-USDC dust
        uint256 rawMarginB = clearingHouse.getPosition(victim, MARKET_B).margin;
        uint256 remB = rawMarginB % 1e12;
        if (remB != 0) {
            vm.prank(victim);
            clearingHouse.addMargin(MARKET_B, 1e12 - remB);
        }
        assertEq(clearingHouse.getPosition(victim, MARKET_B).margin % 1e12, 0, "marginB not whole micro-USDC");

        // Withdraw excess free collateral and add remainder to Market A so balanceOf * 1e12 == reservedMargin
        uint256 reserved = clearingHouse._totalReservedMargin(victim);
        uint256 minUnits = (reserved + 1e12 - 1) / 1e12 + 2;
        uint256 balNow = vault.balanceOf(victim, address(usdc6));
        if (balNow > minUnits) {
            vm.prank(victim);
            clearingHouse.withdraw(address(usdc6), balNow - minUnits);
        }
        uint256 balExact = vault.balanceOf(victim, address(usdc6));
        if (balExact * 1e12 > reserved) {
            vm.prank(victim);
            clearingHouse.addMargin(MARKET_A, balExact * 1e12 - reserved);
        }
        // Adjust margin on A by up to 50 micro-USDC so burning capUnits = marginA / 1e12 drops balanceOf by capUnits + 1
        uint256 marginA = clearingHouse.getPosition(victim, MARKET_A).margin;
        assertEq(marginA % 1e12, 0, "marginA not whole micro-USDC");
        uint256 capUnits = marginA / 1e12;
        uint256 sh = vault.sharesOf(victim, address(usdc6));
        uint256 bal = vault.balanceOf(victim, address(usdc6));
        uint256 burn = (capUnits * 1e27 + idx - 1) / idx;
        uint256 balAfterCap = ((sh - burn) * idx) / 1e27;
        usdc6.mint(victim, 50);
        vm.prank(victim);
        usdc6.approve(address(vault), 50);
        for (uint256 i; i < 50 && bal - balAfterCap <= capUnits; ++i) {
            vm.prank(victim);
            clearingHouse.deposit(address(usdc6), 1);
            uint256 newBal = vault.balanceOf(victim, address(usdc6));
            uint256 resNow = clearingHouse._totalReservedMargin(victim);
            if (newBal * 1e12 > resNow) {
                vm.prank(victim);
                clearingHouse.addMargin(MARKET_A, newBal * 1e12 - resNow);
            }
            marginA = clearingHouse.getPosition(victim, MARKET_A).margin;
            capUnits = marginA / 1e12;
            sh = vault.sharesOf(victim, address(usdc6));
            bal = vault.balanceOf(victim, address(usdc6));
            burn = (capUnits * 1e27 + idx - 1) / idx;
            balAfterCap = ((sh - burn) * idx) / 1e27;
        }
        assertGt(bal - balAfterCap, capUnits, "did not reach capUnits+1 share-rounding drop");

        // Move Market B index down so healthy sibling B sits at exact MMR (not liquidatable while fully backed)
        // MMR(B) = 5% * 10 * P_B = 0.5 * P_B; equity(B) = marginB + 10 * (P_B - entryB) >= 0.5 * P_B
        // => 9.5 * P_B >= 10 * entryB - marginB => P_B = ceil((10 * entryB - marginB) / 9.5)
        uint256 entryB = clearingHouse.getPosition(victim, MARKET_B).entryPriceX18;
        uint256 marginB = clearingHouse.getPosition(victim, MARKET_B).margin;
        // Set Market B index so equity(B) == MMR(B) (within 0..0.5 micro-USDC above MMR)
        uint256 targetPB = ((10 * entryB - marginB) * 10 + 94) / 95;
        oracleB.setPrice(targetPB);
        // Nudge up by 1e11 wei if rounding landed just below MMR
        while (clearingHouse.isLiquidatable(victim, MARKET_B)) {
            targetPB += 1e11;
            oracleB.setPrice(targetPB);
        }
        // Confirm sibling B is strictly healthy BEFORE Market A accrues funding
        assertFalse(clearingHouse.isLiquidatable(victim, MARKET_B), "sibling B already liquidatable before A funding");
        assertEq(vault.balanceOf(victim, address(usdc6)) * 1e12, clearingHouse._totalReservedMargin(victim), "not 1:1 backed");

        // Keep Market B's index equal to markB during the warp so Market B accrues zero funding
        uint256 markB = vammB.getMarkPrice();
        oracleB.setPrice(markB);
        clearingHouse.settleFunding(MARKET_B, address(0));

        // Bob holds a 1 ETH short on Market A so settling Bob pokes Market A funding cleanly
        vm.prank(bob);
        clearingHouse.openPosition(MARKET_A, false, 1e18, 0, block.timestamp);

        // Accrue large funding on Market A (indexA = 1,000 << markA) so A's funding debit exceeds capUnits
        oracleA.setPrice(1_000e18);
        clearingHouse.settleFunding(MARKET_A, bob);
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i; i < 40; ++i) {
            t += 1 hours;
            vm.warp(t);
            oracleA.setPrice(1_000e18);
            oracleB.setPrice(markB);
            clearingHouse.settleFunding(MARKET_A, bob);
            clearingHouse.settleFunding(MARKET_B, bob);
        }

        // Now move Market B's index to targetPB at the same timestamp (zero new funding accrued on B)
        oracleB.setPrice(targetPB);
        // Before settling A, verify B's balance backing equals marginB (not yet consumed by A)
        uint256 balBeforeSettleA = vault.balanceOf(victim, address(usdc6));
        assertEq(balBeforeSettleA * 1e12, marginA + marginB, "unexpected balance before settling A");

        // Settle Market A's funding. Debiting capUnits would drop the balance by capUnits + 1, so the
        // debit is cut to what keeps the drop within A's cap; the rest is carried as funding debt.
        clearingHouse.settleFunding(MARKET_A, victim);

        uint256 balAfterSettleA = vault.balanceOf(victim, address(usdc6));
        uint256 drop = balBeforeSettleA - balAfterSettleA;
        assertEq(clearingHouse.getPosition(victim, MARKET_A).margin, 0, "A margin not fully spent");
        assertGt(clearingHouse.getPosition(victim, MARKET_A).fundingDebt, 0, "A carries no debt");
        assertEq(clearingHouse._totalReservedMargin(victim), marginB, "reserved != sibling B margin");
        // The balance dropped by no more than the margin cut (A's whole margin).
        assertLe(drop * 1e12, marginA, "balance drop exceeds the margin cut");
        assertGe(balAfterSettleA * 1e12, marginB, "sibling B lost backing");

        // Sibling B stays healthy and cannot be liquidated.
        assertFalse(clearingHouse.isLiquidatable(victim, MARKET_B), "sibling B pushed into liquidation");
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.NotLiquidatable.selector);
        clearingHouse.liquidate(victim, MARKET_B, 10e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(clearingHouse.getPosition(victim, MARKET_B).size, int256(10e18), "sibling B was liquidated");
    }
}
