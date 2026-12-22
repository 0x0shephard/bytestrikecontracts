// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {vAMM} from "../../src/vAMM.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

// Regression: CollateralVault::socializeLoss wiped the ledger out only when the cut left a zero index.
// A shortfall that left a positive index but a liability of 0 (or below 1e-4 of a whole token) while a
// bankrupt sibling position stayed open kept deposits open, and a new deposit was cut by the sibling's
// liquidation. Such a cut is now a wipe-out: what is left is voided and deposits pause.
contract SocializeLossDustWipeOutTest is BaseTest {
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
    address internal dave;
    address internal erin;

    function setUp() public override {
        super.setUp();
        carol = makeAddr("carol");
        dave = makeAddr("dave");
        erin = makeAddr("erin");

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

    /// @dev Alice bankrupt on both markets, Bob out; returns Market A's liquidation shortfall.
    function _setup() internal returns (uint256 shortfallA) {
        _deposit6(alice, 12_000e6);
        _deposit6(bob, 400_000e6);
        vm.startPrank(alice);
        clearingHouse.openPosition(MARKET_A, true, 20e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 20e18, 0, block.timestamp);
        vm.stopPrank();
        vm.startPrank(bob);
        clearingHouse.openPosition(MARKET_A, false, 20e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, false, 20e18, 0, block.timestamp);
        vm.stopPrank();

        // Longs pay funding to shorts, exceeding Alice's balance on both markets
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i; i < 200; ++i) {
            t += 1 hours;
            vm.warp(t);
            oracleA.setPrice(1_400e18);
            oracleB.setPrice(1_400e18);
            clearingHouse.settleFunding(MARKET_A, bob);
            clearingHouse.settleFunding(MARKET_B, bob);
        }

        vm.startPrank(bob);
        clearingHouse.closePosition(MARKET_A, 20e18, 0, block.timestamp);
        clearingHouse.closePosition(MARKET_B, 20e18, 0, block.timestamp);
        uint256 bobBal = vault.balanceOf(bob, address(usdc6));
        clearingHouse.withdraw(address(usdc6), bobBal);
        vm.stopPrank();

        oracleA.setPrice(vammA.getMarkPrice());
        oracleB.setPrice(vammB.getMarkPrice());
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_A), "A not liquidatable");
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B not liquidatable");

        // Measure Market A's exact liquidation shortfall in a snapshot
        uint256 snap = vm.snapshotState();
        _deposit6(dave, 200_000e6);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_A, 20e18, 0);
        assertEq(clearingHouse.getPosition(alice, MARKET_A).size, 0, "A not closed in one fill");
        (,, shortfallA,,) = clearingHouse.shortfallStats(address(usdc6));
        assertGt(shortfallA, 1_000e6, "unexpectedly small shortfall on A");
        vm.revertToState(snap);
    }

    /// @dev Passive depositors hold shortfallA + `extra`, then Market A is liquidated in one fill.
    function _liquidateAWithExtra(uint256 shortfallA, uint256 extra) internal {
        uint256 daveAmt = shortfallA / 2;
        _deposit6(dave, daveAmt);
        _deposit6(erin, shortfallA - daveAmt + extra);
        assertFalse(vault.wipedOut(address(usdc6)), "fixture: wiped out early");
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_A, 20e18, 0);
        assertEq(clearingHouse.getPosition(alice, MARKET_A).size, 0, "A not closed");
        assertGt(clearingHouse.getPosition(alice, MARKET_B).size, 0, "B not still open");
        assertTrue(clearingHouse.hasOpenInterest(address(usdc6)), "no open interest left");
    }

    function _assertWipedOutAndCarolProtected() internal {
        assertEq(vault.balanceOf(dave, address(usdc6)), 0, "Dave still has balance");
        assertEq(vault.balanceOf(erin, address(usdc6)), 0, "Erin still has balance");
        assertEq(vault.totalBalances(address(usdc6)), 0, "liability left after the wipe-out");
        assertTrue(vault.wipedOut(address(usdc6)), "wipedOut not set");
        assertTrue(vault.isDepositPaused(address(usdc6)), "deposits not paused");
        assertGe(usdc6.balanceOf(address(vault)), vault.totalBalances(address(usdc6)), "liability without tokens");

        // Carol's deposit is refused, so B's liquidation cannot socialize it
        uint256 carolDeposit = 10_000e6;
        usdc6.mint(carol, carolDeposit);
        vm.startPrank(carol);
        usdc6.approve(address(vault), carolDeposit);
        vm.expectRevert(bytes("CV: deposits paused"));
        clearingHouse.deposit(address(usdc6), carolDeposit);
        vm.stopPrank();

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_B, 20e18, 0);
        assertEq(clearingHouse.getPosition(alice, MARKET_B).size, 0, "B not closed");
        assertEq(usdc6.balanceOf(carol), carolDeposit, "Carol lost tokens");
        assertEq(vault.balanceOf(carol, address(usdc6)), 0, "Carol has a balance");

        // Book cleared: the admin reopens and Carol's deposit keeps its full value
        assertFalse(clearingHouse.hasOpenInterest(address(usdc6)), "book not cleared");
        vm.prank(admin);
        vault.setPause(address(usdc6), false, false);
        vm.prank(carol);
        clearingHouse.deposit(address(usdc6), carolDeposit);
        assertEq(vault.balanceOf(carol, address(usdc6)), carolDeposit, "Carol deposit not credited in full");
    }

    /// @dev The auditors' PoC, inverted: a cut leaving 1 micro-USDC6 (index above 0) is a wipe-out.
    function test_SocializeLossLeavingZeroBalancesWipesOut() public {
        uint256 shortfallA = _setup();
        _liquidateAWithExtra(shortfallA, 1);
        _assertWipedOutAndCarolProtected();
    }

    /// @dev A cut leaving real dust (below 1e-4 USDC6 = 100 units) behind open interest is a wipe-out
    ///      too, and voids that dust.
    function test_SocializeLossLeavingDustWipesOut() public {
        uint256 shortfallA = _setup();
        _liquidateAWithExtra(shortfallA, 60);
        _assertWipedOutAndCarolProtected();
    }

    /// @dev A cut leaving at least the dust bound keeps the ledger open and the balances it leaves.
    function test_SocializeLossLeavingMoreThanDustKeepsLedgerOpen() public {
        uint256 shortfallA = _setup();
        _liquidateAWithExtra(shortfallA, 1_010_000);
        assertFalse(vault.wipedOut(address(usdc6)), "wiped out above the dust bound");
        assertFalse(vault.isDepositPaused(address(usdc6)), "deposits paused above the dust bound");
        assertGe(vault.totalBalances(address(usdc6)), 1e6, "liability below the bound");
        assertGt(vault.balanceOf(dave, address(usdc6)) + vault.balanceOf(erin, address(usdc6)), 0, "balances voided");
    }
}
