// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {vAMM} from "../../src/vAMM.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {Calculations} from "../../src/Libraries/Calculations.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

// The settledMargin view agrees with what settleFunding books: settling an account's funding moves
// neither the debt nor the margin of any of its positions, nor its liquidatability, with the share
// index below RAY (a past socialization), a collateral haircut and a quote price below par.
contract SettledMarginParityFuzzTest is BaseTest {
    bytes32 internal constant MARKET_B = keccak256("B-PERP");
    MockOracle internal oracleB;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        oracleB = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (address(clearingHouse), address(oracleB), INITIAL_ETH_PRICE, INITIAL_BASE_RESERVE, LIQUIDITY_INDEX,
             VAMM_FEE_BPS, FUNDING_MAX_BPS_PER_HOUR, FUNDING_K)
        );
        vAMM v = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        v.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(IMarketRegistry.AddMarketConfig({
            marketId: MARKET_B, vamm: address(v), oracle: address(oracleB), baseAsset: address(weth),
            quoteToken: address(usdc), baseUnit: 1e18, feeBps: TRADE_FEE_BPS, feeRouter: address(feeRouter),
            insuranceFund: address(insuranceFund)}));
        clearingHouse.setRiskParams(MARKET_B, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 3000);
        clearingHouse.setHoldingFeeRate(MARKET_B, 2000);
        vm.stopPrank();
    }

    function _sm(bytes32 mid) internal returns (uint256 d, int256 m) {
        vm.prank(address(clearingHouse));
        bytes memory ret = clearingHouse.delegateView(abi.encodeWithSignature("settledMargin(address,bytes32)", alice, mid));
        (d, m) = abi.decode(ret, (uint256, int256));
    }

    function testFuzz_ParityBelowPar(uint256 px, uint256 hc, uint256 hours_, uint256 wd, uint256 dep) public {
        px = bound(px, 0.3e18, 1.2e18);
        hc = bound(hc, 0, 3000);
        hours_ = bound(hours_, 1, 30);
        dep = bound(dep, 2_700e18, 6_000e18);
        address carol = makeAddr("carol");
        fundAndDeposit(makeAddr("dave"), 1_000e18 + 7);
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), 333_333_333_333_333_333_337 + (dep % 1e9));
        fundAndDeposit(alice, dep);
        fundAndDeposit(bob, 200_000e18);
        fundAndDeposit(carol, 200_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0);
        clearingHouse.openPosition(MARKET_B, true, 10e18, 0);
        vm.stopPrank();
        setOraclePrice(clearingHouse.getPosition(alice, ETH_PERP).entryPriceX18);
        oracleB.setPrice(clearingHouse.getPosition(alice, MARKET_B).entryPriceX18);
        uint256 res = clearingHouse._totalReservedMargin(alice);
        uint256 bal = getCollateralBalance(alice);
        if (bal > res) {
            wd = bound(wd, 0, bal - res);
            if (wd > 0) { vm.prank(alice); try clearingHouse.withdraw(address(usdc), wd) {} catch { vm.assume(false); } }
        }
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 60e18, 0);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0);
        settleFunding(carol);

        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = uint16(hc);
        vm.prank(admin);
        vault.setCollateralParams(address(usdc), cfg);
        oracle.setSymbolPrice("USDC", px);

        uint256 t = vm.getBlockTimestamp();
        for (uint256 h; h < hours_; ++h) {
            t += 1 hours;
            vm.warp(t);
            settleFunding(carol);
        }
        (uint256 dA, int256 mA) = _sm(ETH_PERP);
        (uint256 dB, int256 mB) = _sm(MARKET_B);
        bool liqA = clearingHouse.isLiquidatable(alice, ETH_PERP);
        clearingHouse.settleFunding(ETH_PERP, alice);
        (uint256 dA2, int256 mA2) = _sm(ETH_PERP);
        (uint256 dB2, int256 mB2) = _sm(MARKET_B);
        assertEq(dA, dA2, "debt A");
        assertEq(mA, mA2, "margin A");
        assertEq(dB, dB2, "debt B");
        assertEq(mB, mB2, "margin B");
        assertEq(liqA, clearingHouse.isLiquidatable(alice, ETH_PERP), "liq A");
    }

    /// Calculations.fitDebit predicts the balance drop CollateralVault._debit makes below RAY: the debit
    /// it returns lowers the real balance by exactly the drop it returns, never by more than `room`,
    /// and one unit more would not fit.
    function testFuzz_FitDebitMatchesVault(uint256 lossSalt, uint256 dep, uint256 units, uint256 room) public {
        fundAndDeposit(makeAddr("dave"), 1_000e18 + 7);
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), bound(lossSalt, 1, 999e18));
        dep = bound(dep, 1, 1_000e18);
        fundAndDeposit(alice, dep);
        uint256 bal = getCollateralBalance(alice);
        vm.assume(bal > 0);
        units = bound(units, 0, bal);
        room = bound(room, 0, bal);
        uint256 idx = vault.lossIndex(address(usdc));
        uint256 sh = vault.sharesOf(alice, address(usdc));
        (uint256 u, uint256 drop) = Calculations.fitDebit(sh, idx, units, room);
        assertLe(u, units < room ? units : room, "fit exceeds request or room");
        assertLe(drop, room, "drop exceeds room");
        if (u < (units < room ? units : room)) {
            (, uint256 drop2) = Calculations.fitDebit(sh, idx, u + 1, type(uint256).max);
            assertGt(drop2, room, "a larger debit would have fit");
        }
        if (u != 0) {
            vm.prank(address(clearingHouse));
            vault.settlePnL(alice, address(usdc), -int256(u));
        }
        assertEq(bal - getCollateralBalance(alice), drop, "predicted drop != vault drop");
    }

    /// Sub-RAY index, two markets on the same quote token: A (settled first) pays funding and its
    /// holding fee, up to its cap when `hours_` is large, and B either receives a credit from its pot
    /// (`bShort`) or pays too. settledMargin replays what the settlement books, and a debit's balance
    /// drop, share rounding included, never takes the backing of the other margins: an account whose
    /// balance covered its reserved margin still covers it after the settlement.
    function testFuzz_ParityCappedDebitThenCredit(uint256 hours_, uint256 dep, uint256 shareSalt, bool bShort) public {
        hours_ = bound(hours_, 1, 60);
        dep = bound(dep, 2_700e18, 4_000e18);
        address carol = makeAddr("carol");
        fundAndDeposit(makeAddr("dave"), 1_000e18 + 7);
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), 333_333_333_333_333_333_337 + (shareSalt % 1e12));
        assertLt(vault.lossIndex(address(usdc)), 1e27, "index not below RAY");
        fundAndDeposit(alice, dep);
        fundAndDeposit(bob, 200_000e18);
        fundAndDeposit(carol, 200_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0);
        clearingHouse.openPosition(MARKET_B, !bShort, 10e18, 0);
        vm.stopPrank();
        // Leave no free collateral beyond a few wei, so A's debit reaches its cap.
        {
            uint256 res = clearingHouse._totalReservedMargin(alice);
            uint256 bal = getCollateralBalance(alice);
            if (bal > res + 3) {
                vm.prank(alice);
                try clearingHouse.withdraw(address(usdc), bal - res - 3) {} catch {}
            }
        }
        // Longs pay on both markets (index below mark): bob is long both, carol short A.
        vm.startPrank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 60e18, 0);
        clearingHouse.openPosition(MARKET_B, true, 60e18, 0);
        vm.stopPrank();
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0);
        setOraclePrice(1_800e18);
        oracleB.setPrice(1_900e18);
        settleFunding(carol);
        clearingHouse.settleFunding(MARKET_B, bob);

        uint256 t = vm.getBlockTimestamp();
        for (uint256 h; h < hours_; ++h) {
            t += 1 hours;
            vm.warp(t);
            setOraclePrice(1_800e18);
            oracleB.setPrice(1_900e18);
            settleFunding(carol);
            clearingHouse.settleFunding(MARKET_B, bob);
        }

        (uint256 dA, int256 mA) = _sm(ETH_PERP);
        (uint256 dB, int256 mB) = _sm(MARKET_B);
        bool liqA = clearingHouse.isLiquidatable(alice, ETH_PERP);
        bool liqB = clearingHouse.isLiquidatable(alice, MARKET_B);
        uint256 balBefore = getCollateralBalance(alice);
        bool backedBefore = balBefore >= clearingHouse._totalReservedMargin(alice);

        clearingHouse.settleFunding(ETH_PERP, alice);

        assertEq(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, dA, "debt A booked");
        assertEq(clearingHouse.getPosition(alice, MARKET_B).fundingDebt, dB, "debt B booked");
        (uint256 dA2, int256 mA2) = _sm(ETH_PERP);
        (uint256 dB2, int256 mB2) = _sm(MARKET_B);
        assertEq(dA2, dA, "debt A");
        assertEq(mA2, mA, "margin A");
        assertEq(dB2, dB, "debt B");
        assertEq(mB2, mB, "margin B");
        assertEq(clearingHouse.isLiquidatable(alice, ETH_PERP), liqA, "liq A");
        assertEq(clearingHouse.isLiquidatable(alice, MARKET_B), liqB, "liq B");
        if (backedBefore) {
            assertGe(getCollateralBalance(alice), clearingHouse._totalReservedMargin(alice), "debit took sibling backing");
        }
    }
}
