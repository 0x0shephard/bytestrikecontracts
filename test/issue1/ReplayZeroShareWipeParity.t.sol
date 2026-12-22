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

// Review 1, third bullet: after a socialized loss, a funding debit that empties the balance burns
// the holder's sub-unit shares too (CollateralVault._debit). The settledMargin replay does the same
// (ClearingHouseViews._replayVaultMove), so a credit from the next market's pot and its holding fee
// in the same settlement replay to the balance the vault keeps: isLiquidatable and liquidate agree
// at every credit / fee offset, and the replayed debt and margin are what the settlement books.
contract ReplayZeroShareWipeParityTest is BaseTest {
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

    function _sm(address who, bytes32 mid) internal returns (uint256 d, int256 m) {
        vm.prank(address(clearingHouse));
        bytes memory ret =
            clearingHouse.delegateView(abi.encodeWithSignature("settledMargin(address,bytes32)", who, mid));
        (d, m) = abi.decode(ret, (uint256, int256));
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
        vm.roll(block.number + 1);
        idx = vault.lossIndex(address(usdc6));
        assertLt(idx, 1e27, "lossIndex did not drop below RAY");

        vm.prank(bob);
        clearingHouse.closePosition(MARKET_A, 150e18, 0, block.timestamp);
        oracleA.setPrice(2_000e18);
        _deposit6(bob, 200_000e6);
        _deposit6(carol, 200_000e6);
    }

    function _prepareVictimZeroMargin() internal returns (uint256 t) {
        _deposit6(victim, 7_000e6);
        vm.startPrank(victim);
        clearingHouse.openPosition(MARKET_A, true, 10e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 10e18, 0, block.timestamp);
        vm.stopPrank();

        vm.startPrank(bob);
        clearingHouse.openPosition(MARKET_A, true, 80e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 130e18, 0, block.timestamp);
        vm.stopPrank();

        vm.startPrank(carol);
        clearingHouse.openPosition(MARKET_A, false, 10e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, false, 50e18, 0, block.timestamp);
        vm.stopPrank();

        oracleA.setPrice(2_180e18);
        oracleB.setPrice(2_180e18);
        clearingHouse.settleFunding(MARKET_A, carol);
        clearingHouse.settleFunding(MARKET_B, carol);

        t = vm.getBlockTimestamp();
        for (uint256 i; i < 60; ++i) {
            t += 1 hours;
            vm.warp(t);
            clearingHouse.settleFunding(MARKET_A, carol);
            clearingHouse.settleFunding(MARKET_B, carol);
            clearingHouse.settleFunding(MARKET_A, victim);
            if (clearingHouse._totalReservedMargin(victim) == 0) break;
        }
        assertEq(clearingHouse._totalReservedMargin(victim), 0, "victim margin not depleted");
        assertEq(clearingHouse.getPosition(victim, MARKET_A).fundingDebt, 0, "victim A has debt");
        assertEq(clearingHouse.getPosition(victim, MARKET_B).fundingDebt, 0, "victim B has debt");
    }

    /// Withdraws down to a few units, then deposits 1 unit at a time until the account holds more
    /// shares than burning its whole balance takes (a sub-unit share remainder).
    function _positionVictimAtGhostShareState(uint256 idx) internal {
        uint256 bal0 = vault.balanceOf(victim, address(usdc6));
        if (bal0 > 5) {
            vm.prank(victim);
            clearingHouse.withdraw(address(usdc6), bal0 - 5);
        }
        usdc6.mint(victim, 100);
        vm.prank(victim);
        usdc6.approve(address(vault), 100);
        for (uint256 i; i < 100; ++i) {
            uint256 bal = vault.balanceOf(victim, address(usdc6));
            uint256 sh = vault.sharesOf(victim, address(usdc6));
            if (bal > 0 && sh > (bal * 1e27 + idx - 1) / idx) break;
            vm.prank(victim);
            clearingHouse.deposit(address(usdc6), 1);
        }
        uint256 finalBal = vault.balanceOf(victim, address(usdc6));
        uint256 finalSh = vault.sharesOf(victim, address(usdc6));
        assertGt(finalBal, 0, "victim balance is zero");
        assertGt(finalSh, (finalBal * 1e27 + idx - 1) / idx, "no sub-unit share remainder");
    }

    function test_ReplayWipesSubUnitSharesLikeVaultDebit() public {
        uint256 idx = _socializeToSubRay();
        uint256 t = _prepareVictimZeroMargin();

        address dave = makeAddr("dave");
        _deposit6(dave, 200_000e6);
        vm.prank(dave);
        clearingHouse.openPosition(MARKET_B, false, 30e18, 0, block.timestamp);

        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(MARKET_B, 10);
        clearingHouse.settleFunding(MARKET_B, victim);
        assertEq(clearingHouse.getPosition(victim, MARKET_B).fundingDebt, 0, "victim B has debt after fee sync");

        _positionVictimAtGhostShareState(idx);

        // Index on B a little above its mark, so the 60s pot credit for 10 ETH is around the 60s fee.
        uint256 markB = vammB.getMarkPrice();
        uint256 feeIdxDelta = (uint256(10) * 1e14 * 60) / 365 days;
        uint256 approxNotional = (10e18 * (markB + 1e18) + 1e18 - 1) / 1e18;
        uint256 approxFeeX18 = (approxNotional * feeIdxDelta + 1e18 - 1) / 1e18;
        uint256 approxFeeUnits = (approxFeeX18 * 1e6 + 1e18 - 1) / 1e18;
        uint256 delta0 = (approxFeeUnits * 1e12 * 144 * vammB.totalLongOI()) / vammB.totalShortOI();
        uint256 stepPerUnit = (1e12 * 144 * vammB.totalLongOI()) / vammB.totalShortOI();

        uint256 liquidatable;
        uint256 healthy;
        for (int256 off = -30; off <= 30; ++off) {
            uint256 snap = vm.snapshotState();
            oracleB.setPrice(uint256(int256(markB + delta0) + off * int256(stepPerUnit)));
            clearingHouse.settleFunding(MARKET_B, dave);
            vm.warp(t + 60);
            clearingHouse.settleFunding(MARKET_B, dave);
            assertGt(clearingHouse.fundingPot(MARKET_B), 0, "Market B pot not funded");

            // The replay is what the settlement books.
            (uint256 dB, int256 mB) = _sm(victim, MARKET_B);
            uint256 inner = vm.snapshotState();
            clearingHouse.settleFunding(MARKET_B, victim);
            assertEq(clearingHouse.getPosition(victim, MARKET_B).fundingDebt, dB, "replayed debt != booked debt");
            (uint256 dB2, int256 mB2) = _sm(victim, MARKET_B);
            assertEq(dB2, dB, "debt moved by settlement");
            assertEq(mB2, mB, "margin moved by settlement");
            vm.revertToState(inner);

            // The view and the liquidation agree.
            bool viewLiq = clearingHouse.isLiquidatable(victim, MARKET_B);
            vm.prank(liquidator);
            (bool ok,) = address(clearingHouse).call(
                abi.encodeWithSelector(clearingHouse.liquidate.selector, victim, MARKET_B, uint256(10e18), uint256(0))
            );
            assertEq(ok, viewLiq, "isLiquidatable and liquidate disagree");
            if (viewLiq) ++liquidatable;
            else ++healthy;
            vm.revertToState(snap);
        }
        // The sweep crosses the credit / fee boundary: both outcomes occur.
        assertGt(liquidatable, 0, "no liquidatable offset");
        assertGt(healthy, 0, "no healthy offset");
    }
}
