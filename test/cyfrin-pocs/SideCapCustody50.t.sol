// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Issue1LedgerBase} from "../issue1/Issue1LedgerBase.sol";
import {IVAMM} from "../../src/Interfaces/IVAMM.sol";
import {Calculations} from "../../src/Libraries/Calculations.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {SafeOiCaps} from "../../script/SafeOiCaps.sol";

/// @notice Issue #50 vs the per-side custody bound B = (G + C) / 2 <= M.
/// @dev Every open in `_towardIndexSwing` moves the mark strictly toward the index without crossing it,
///      and every open keeps net OI within the unchanged net cap C. So a rule that admits toward-index
///      opens past B (whatever extra condition it puts on net / gross) admits this exact sequence.
///      To run that sequence on unmodified src we emulate such a rule by raising only maxGrossOI
///      (C stays at SafeOiCaps' value) so that the per-side bound becomes `sideTarget`.
contract SideCapCustody50Test is Issue1LedgerBase {
    address internal longA = makeAddr("v50LongA");
    address internal victimB = makeAddr("v50VictimB");
    address internal shortS = makeAddr("v50ShortS");

    uint256 internal constant DEP = 1_000_000e18;
    uint256 internal constant DEP_B = 100_000e18;

    uint128 internal M;
    uint128 internal C;
    uint256 internal x0;
    uint256 internal k0;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 1_000, 500, 200, 1_000e18, 0, 1e15);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(ETH_PERP, 0, address(feeRouter), address(insuranceFund));
        vm.stopPrank();
        M = SafeOiCaps.safeMaxOneSideOI(IVAMM(address(vamm)), 1_000, 200);
        C = SafeOiCaps.safeMaxNetOI(IVAMM(address(vamm)), 1_000, 200);
        (uint256 x, uint256 y) = vamm.getReserves();
        x0 = x;
        k0 = x * y;
        fundAndDeposit(longA, DEP);
        fundAndDeposit(shortS, DEP);
        fundAndDeposit(victimB, DEP_B);
    }

    function _p(uint256 x) internal view returns (uint256) {
        return Calculations.mulDiv((k0 + x - 1) / x, 1e18, x);
    }

    function _mark() internal view returns (uint256) {
        return vamm.getMarkPrice();
    }

    function _openToward(address who, bool isLong, uint256 size, uint256 xTarget) internal {
        // index just beyond the post-trade curve point, so the open moves mark toward it without crossing
        uint256 idx = isLong ? _p(xTarget) + 1e9 : _p(xTarget) - 1e9;
        setOraclePrice(idx);
        uint256 mb = _mark();
        vm.prank(who);
        clearingHouse.openPosition(ETH_PERP, isLong, uint128(size), isLong ? type(uint256).max : 0, block.timestamp);
        vm.prank(who);
        clearingHouse.addMargin(ETH_PERP, 100_000e18); // colluder legs are over-margined; only the victim sits at IMR
        uint256 ma = _mark();
        // strictly toward, no crossing (what ClearingHouseViews._towardIndex checks)
        if (isLong) assertTrue(ma > mb && ma <= idx, "long open toward index");
        else assertTrue(ma < mb && ma >= idx, "short open toward index");
        uint256 l = clearingHouse.totalLongOI(ETH_PERP);
        uint256 s = clearingHouse.totalShortOI(ETH_PERP);
        assertLe(l > s ? l - s : s - l, C, "net stays within the unchanged net cap C");
    }

    function _shortfall() internal view returns (uint256) {
        (uint256 fi, uint256 fs, uint256 soc, uint256 unc, uint256 uf) = clearingHouse.shortfallStats(address(usdc));
        return fi + fs + soc + unc + uf;
    }

    /// @dev Victim long at the top of the net band (x = X0 - C), then `rounds` toward-index swings of 2C
    ///      each way, then the attacker's longs exit, the victim is liquidated at the bottom, shorts exit.
    function _towardIndexSwing(uint256 rounds) internal returns (uint256 shortfall, int256 colluderNet, uint256 sMax) {
        // 1. long C toward a high index: x = X0 - C, net = +C
        _openToward(longA, true, C, x0 - C);
        // hand 5% to the victim at the top of the band, victim keeps only IMR margin
        uint128 h = uint128(uint256(C) / 20);
        vm.prank(longA);
        clearingHouse.closePosition(ETH_PERP, h, 0, block.timestamp);
        vm.prank(victimB);
        clearingHouse.openPosition(ETH_PERP, true, h, type(uint256).max, block.timestamp);
        uint256 freeB = vault.balanceOf(victimB, address(usdc)) - clearingHouse.getPosition(victimB, ETH_PERP).margin;
        vm.prank(victimB);
        clearingHouse.withdraw(address(usdc), freeB);

        // 2. toward-index swings, each within the net cap
        for (uint256 i; i < rounds; i++) {
            (uint256 xNow,) = vamm.getReserves();
            _openToward(shortS, false, 2 * uint256(C), xNow + 2 * uint256(C)); // down to X0 + C
            if (i + 1 < rounds) {
                (xNow,) = vamm.getReserves();
                _openToward(longA, true, 2 * uint256(C), xNow - 2 * uint256(C)); // back to X0 - C
            }
        }
        sMax = clearingHouse.totalShortOI(ETH_PERP);

        // 3. index falls to where the book ends once the longs leave; longA exits (closes are uncapped)
        int256 szA = clearingHouse.getPosition(longA, ETH_PERP).size;
        setOraclePrice(_p(x0 + sMax - h));
        vm.prank(longA);
        clearingHouse.closePosition(ETH_PERP, uint128(uint256(szA)), 0, block.timestamp);

        // 4. victim is liquidated at the bottom of the book (fill in band of the index)
        if (clearingHouse.isLiquidatable(victimB, ETH_PERP)) {
            vm.prank(liquidator);
            clearingHouse.liquidate(victimB, ETH_PERP, h, 0);
            vm.roll(block.number + 1);
        }

        // 5. shorts exit
        int256 szS = clearingHouse.getPosition(shortS, ETH_PERP).size;
        vm.prank(shortS);
        clearingHouse.closePosition(ETH_PERP, uint128(uint256(-szS)), type(uint256).max, block.timestamp);

        shortfall = _shortfall();
        colluderNet = int256(
            vault.balanceOf(longA, address(usdc)) + vault.balanceOf(shortS, address(usdc))
                + vault.balanceOf(victimB, address(usdc)) + usdc.balanceOf(victimB)
        ) - int256(2 * DEP + DEP_B);
    }

    /// Current code + SafeOiCaps: the first 2C toward-index short would take S = 2C > B and reverts;
    /// the largest admitted toward-index swing (S = B) runs the same exit path with zero shortfall.
    function test_v50_CurrentRule_SwingCappedAtB_NoShortfall() public {
        vm.startPrank(admin);
        SafeOiCaps.configureSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 1_000, 200);
        vm.stopPrank();
        (uint128 G,) = clearingHouse.openInterestCaps(ETH_PERP);
        uint256 b = (uint256(G) + C) / 2;
        assertLe(b, M, "B <= M");

        _openToward(longA, true, C, x0 - C);
        uint128 h = uint128(uint256(C) / 20);
        vm.prank(longA);
        clearingHouse.closePosition(ETH_PERP, h, 0, block.timestamp);
        vm.prank(victimB);
        clearingHouse.openPosition(ETH_PERP, true, h, type(uint256).max, block.timestamp);
        uint256 freeB = vault.balanceOf(victimB, address(usdc)) - clearingHouse.getPosition(victimB, ETH_PERP).margin;
        vm.prank(victimB);
        clearingHouse.withdraw(address(usdc), freeB);

        // the toward-index 2C short (S = 2C > B) is refused today (#50's complaint)
        (uint256 xNow,) = vamm.getReserves();
        setOraclePrice(_p(xNow + 2 * uint256(C)) - 1e9);
        vm.prank(shortS);
        vm.expectRevert(ClearingHouse.ExceedsMaxGrossOI.selector);
        clearingHouse.openPosition(ETH_PERP, false, uint128(2 * uint256(C)), 0, block.timestamp);

        // largest admitted: S = B
        _openToward(shortS, false, b, xNow + b);
        int256 szA = clearingHouse.getPosition(longA, ETH_PERP).size;
        setOraclePrice(_p(x0 + b - h));
        vm.prank(longA);
        clearingHouse.closePosition(ETH_PERP, uint128(uint256(szA)), 0, block.timestamp);
        if (clearingHouse.isLiquidatable(victimB, ETH_PERP)) {
            vm.prank(liquidator);
            clearingHouse.liquidate(victimB, ETH_PERP, h, 0);
            vm.roll(block.number + 1);
        }
        int256 szS = clearingHouse.getPosition(shortS, ETH_PERP).size;
        vm.prank(shortS);
        clearingHouse.closePosition(ETH_PERP, uint128(uint256(-szS)), type(uint256).max, block.timestamp);
        assertEq(_shortfall(), 0, "S <= B = M: zero shortfall");
        emit log_named_uint("victim residual balance (S = B)", vault.balanceOf(victimB, address(usdc)));
    }

    /// Emulated "toward-index opens may pass B" rule: same net cap C, only toward-index opens, but the
    /// growing side reaches 2C, 4C, 6C. Shortfall appears once the side passes ~M + r (M - C).
    function test_v50_TowardIndexPastB_BreaksCustody() public {
        uint256 snap = vm.snapshotState();
        for (uint256 rounds = 1; rounds <= 3; rounds++) {
            vm.revertToState(snap);
            uint256 sideTarget = 2 * uint256(C) * rounds;
            uint256 g = 2 * sideTarget - C; // per-side bound (G + C) / 2 == sideTarget; C unchanged
            vm.prank(admin);
            clearingHouse.setOpenInterestCaps(ETH_PERP, uint128(g), C);
            (uint256 sf, int256 net, uint256 sMax) = _towardIndexSwing(rounds);
            emit log_named_uint("rounds", rounds);
            emit log_named_decimal_uint("  max short side / M (x1e18)", sMax * 1e18 / M, 18);
            emit log_named_decimal_uint("  shortfall", sf, 18);
            emit log_named_decimal_int("  colluders net", net, 18);
            if (rounds == 1) {
                // S = 2C = 4M/3 < M + r (M - C): still covered (convexity slack on the short side)
                assertEq(sf, 0, "S = 2C: no shortfall");
            } else {
                assertGt(sf, 0, "toward-index growth past M: custody shortfall");
                assertGt(net, 0, "colluders extract the shortfall");
            }
        }
    }

    /// #50 restoration path that the cap never blocks: the side PAYING funding on the gap can always close,
    /// and its close is itself a toward-index trade. (Auditor PoC state.)
    function test_v50_PayingSideCanAlwaysRestore() public {
        address carol = makeAddr("carol");
        fundAndDeposit(alice, 500_000e18);
        fundAndDeposit(bob, 500_000e18);
        fundAndDeposit(carol, 500_000e18);
        vm.prank(admin);
        clearingHouse.setOpenInterestCaps(ETH_PERP, 20e18, 10e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, type(uint256).max, block.timestamp);
        setOraclePrice(1_900e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 15e18, 0, block.timestamp);
        uint256 m0 = _mark();
        assertGt(m0, 1_900e18);

        vm.prank(carol);
        vm.expectRevert(ClearingHouse.ExceedsMaxGrossOI.selector);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);

        // mark > index: longs pay funding. Alice (the payer) exits; that moves mark toward index.
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 10e18, 0, block.timestamp);
        uint256 m1 = _mark();
        assertLt(m1, m0, "payer exit moves mark toward index");
        assertEq(clearingHouse.totalLongOI(ETH_PERP), 0, "no one left paying the premium");
        emit log_named_decimal_uint("mark after payer exit", m1, 18);
    }

    /// Mirror (long side grows, victim short at the bottom of the net band x = X0 + C). Safe up to
    /// L* = M + (M - C) / r: the curve is convex, so the long side has less slack than the short side.
    function _longSideSwing(uint256 lTarget) internal returns (uint256 shortfall, int256 colluderNet) {
        vm.prank(admin);
        clearingHouse.setOpenInterestCaps(ETH_PERP, uint128(2 * lTarget - C), C);
        _openToward(shortS, false, C, x0 + C);
        uint128 h = uint128(uint256(C) / 20);
        vm.prank(shortS);
        clearingHouse.closePosition(ETH_PERP, h, type(uint256).max, block.timestamp);
        vm.prank(victimB);
        clearingHouse.openPosition(ETH_PERP, false, h, 0, block.timestamp);
        uint256 freeB = vault.balanceOf(victimB, address(usdc)) - clearingHouse.getPosition(victimB, ETH_PERP).margin;
        vm.prank(victimB);
        clearingHouse.withdraw(address(usdc), freeB);

        (uint256 xNow,) = vamm.getReserves();
        _openToward(longA, true, lTarget, xNow - lTarget);

        int256 szS = clearingHouse.getPosition(shortS, ETH_PERP).size;
        setOraclePrice(_p(x0 - lTarget + h));
        vm.prank(shortS);
        clearingHouse.closePosition(ETH_PERP, uint128(uint256(-szS)), type(uint256).max, block.timestamp);
        if (clearingHouse.isLiquidatable(victimB, ETH_PERP)) {
            vm.prank(liquidator);
            clearingHouse.liquidate(victimB, ETH_PERP, h, type(uint256).max);
            vm.roll(block.number + 1);
        }
        int256 szA = clearingHouse.getPosition(longA, ETH_PERP).size;
        vm.prank(longA);
        clearingHouse.closePosition(ETH_PERP, uint128(uint256(szA)), 0, block.timestamp);
        shortfall = _shortfall();
        colluderNet = int256(
            vault.balanceOf(longA, address(usdc)) + vault.balanceOf(shortS, address(usdc))
                + vault.balanceOf(victimB, address(usdc)) + usdc.balanceOf(victimB)
        ) - int256(2 * DEP + DEP_B);
    }

    function test_v50_LongSideBoundary() public {
        uint256 snap = vm.snapshotState();
        uint256[3] memory t = [uint256(M), (7 * uint256(C)) / 4, 2 * uint256(C)];
        for (uint256 i; i < 3; i++) {
            vm.revertToState(snap);
            (uint256 sf, int256 net) = _longSideSwing(t[i]);
            emit log_named_decimal_uint("long side / C", t[i] * 1e18 / C, 18);
            emit log_named_decimal_uint("  shortfall", sf, 18);
            emit log_named_decimal_int("  colluders net", net, 18);
            assertEq(sf, 0, "long side up to 2C from a victim short at X0 + C: covered");
        }
    }
}
