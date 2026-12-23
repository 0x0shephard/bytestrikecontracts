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

/// @notice Issue 1 (third item): after a socialized loss (lossIndex < RAY) CollateralVault burns
///         ceil(units * RAY / index) shares per debit and floors the balance, so a settlement can
///         cost a unit more than a linear replay. ClearingHouseViews.settledMargin replays the
///         account's shares at the loss index with the vault's rounding, so isLiquidatable agrees
///         with what liquidate's own settlement leaves, at every balance around the boundary.
contract ShareRoundingHealthReplayTest is BaseTest {
    bytes32 internal constant MARKET_6 = keccak256("ETH-USDC6");

    MockERC20 internal usdc6;
    MockOracle internal oracle6;
    vAMM internal vamm6;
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

        oracle6 = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init6 = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(oracle6),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        vamm6 = vAMM(address(new ERC1967Proxy(address(new vAMM()), init6)));
        vamm6.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: MARKET_6,
                vamm: address(vamm6),
                oracle: address(oracle6),
                baseAsset: address(weth),
                quoteToken: address(usdc6),
                baseUnit: 1e6,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(router6),
                insuranceFund: address(emptyFund6)
            })
        );
        clearingHouse.setRiskParams(MARKET_6, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 0);
        clearingHouse.setHoldingFeeRate(MARKET_6, 500);
        vm.stopPrank();
    }

    function _deposit6(address who, uint256 amt) internal {
        usdc6.mint(who, amt);
        vm.startPrank(who);
        usdc6.approve(address(vault), amt);
        clearingHouse.deposit(address(usdc6), amt);
        vm.stopPrank();
    }

    /// @dev Socializes a loss on the 6-decimal token, then leaves the victim's 10 ETH long paying
    ///      funding and the holding fee with its margin used up and some free collateral left.
    function _setupPayerAfterSocialization() internal returns (uint256 t, uint256 balBefore, uint256 spentIn60s) {
        _deposit6(alice, 4_300e6);
        _deposit6(bob, 100_000e6);
        _deposit6(carol, 20_000e6);
        vm.prank(alice);
        clearingHouse.openPosition(MARKET_6, true, 20e18, 0, block.timestamp);
        oracle6.setPrice(1_500e18);
        vm.prank(bob);
        clearingHouse.openPosition(MARKET_6, false, 150e18, 0, block.timestamp);
        liquidateFully(alice, MARKET_6, bob);
        assertLt(vault.lossIndex(address(usdc6)), 1e27, "lossIndex did not drop below RAY");

        vm.prank(bob);
        clearingHouse.closePosition(MARKET_6, 150e18, 0, block.timestamp);
        oracle6.setPrice(2_000e18);

        _deposit6(victim, 2_500e6);
        vm.prank(victim);
        clearingHouse.openPosition(MARKET_6, true, 10e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(MARKET_6, true, 80e18, 0, block.timestamp);
        vm.prank(carol);
        clearingHouse.openPosition(MARKET_6, false, 10e18, 0, block.timestamp);
        oracle6.setPrice(2_150e18);
        clearingHouse.settleFunding(MARKET_6, carol);

        t = vm.getBlockTimestamp();
        for (uint256 i; i < 120; ++i) {
            t += 1 hours;
            vm.warp(t);
            clearingHouse.settleFunding(MARKET_6, carol);
            clearingHouse.settleFunding(MARKET_6, victim);
            if (clearingHouse._totalReservedMargin(victim) == 0) break;
        }
        assertEq(clearingHouse.getPosition(victim, MARKET_6).fundingDebt, 0, "Victim already has debt");
        assertEq(clearingHouse._totalReservedMargin(victim), 0, "Victim margin not yet zeroed by funding");

        balBefore = vault.balanceOf(victim, address(usdc6));
        uint256 snap = vm.snapshotState();
        vm.warp(t + 60);
        clearingHouse.settleFunding(MARKET_6, victim);
        spentIn60s = balBefore - vault.balanceOf(victim, address(usdc6));
        vm.revertToState(snap);
    }

    /// @dev At each balance within -3..+3 micro-USDC of what a 60-second funding and holding-fee
    ///      settlement spends, the view's verdict equals both the settlement's outcome (funding debt
    ///      left, which alone makes this profitable position liquidatable) and liquidate's.
    function test_IsLiquidatableMatchesLiquidateAcrossShareRoundingBoundary() public {
        (uint256 t, uint256 balBefore, uint256 spentIn60s) = _setupPayerAfterSocialization();
        uint256 liquidatable;
        uint256 healthy;
        for (int256 delta = -3; delta <= 3; ++delta) {
            uint256 s = vm.snapshotState();
            uint256 desired = uint256(int256(spentIn60s) + delta);
            if (balBefore > desired) {
                vm.prank(victim);
                clearingHouse.withdraw(address(usdc6), balBefore - desired);
            }
            vm.warp(t + 60);
            bool viewLiq = clearingHouse.isLiquidatable(victim, MARKET_6);

            // What settlement actually leaves
            uint256 s2 = vm.snapshotState();
            clearingHouse.settleFunding(MARKET_6, victim);
            assertEq(clearingHouse.getPosition(victim, MARKET_6).fundingDebt != 0, viewLiq, "replayed debt differs");
            assertEq(clearingHouse.isLiquidatable(victim, MARKET_6), viewLiq, "verdict changed by settlement");
            vm.revertToState(s2);

            vm.prank(liquidator);
            try clearingHouse.liquidate(victim, MARKET_6, 10e18, 0) {
                vm.roll(vm.getBlockNumber() + 1);
                assertTrue(viewLiq, "position the view reads healthy was liquidated");
                liquidatable++;
            } catch {
                assertFalse(viewLiq, "position the view reads liquidatable could not be liquidated");
                healthy++;
            }
            vm.revertToState(s);
        }
        assertGt(liquidatable, 0, "no balance left debt");
        assertGt(healthy, 0, "no balance paid in full");
    }
}
