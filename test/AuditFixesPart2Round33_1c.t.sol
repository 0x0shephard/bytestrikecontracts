// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Round33Finding1bBase, Round33Finding1bColdGasTest} from "./AuditFixesPart2Round33_1b.t.sol";

/// @dev A liquidation while a same-quote sibling's loss cannot be measured books nothing for later:
///      nothing bounds what the sibling may need, so the keeper and the protocol are paid only what
///      the room pays now, which is nothing, and the rest is forgiven as when the room is short
///      without an outage. A later deposit therefore never pays a penalty share.
contract Round33Finding1cHiddenSiblingLossTest is Round33Finding1bBase {
    function setUp() public override {
        super.setUp();
        _addMarketB(false);
    }

    /// @dev Snapshot helper: liquidates A in full and returns what the keeper and A's router took and
    ///      the units A still owes.
    function _liquidateA() internal returns (uint256 keeperGot, uint256 routerGot, uint256 owed) {
        uint256 k0 = _keeperGot();
        uint256 r0 = _routerHeld();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A open");
        keeperGot = _keeperGot() - k0;
        routerGot = _routerHeld() - r0;
        owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
    }

    /// @dev Break 1 inverted. Alice: 10,000 USDC, 10 ETH long on A, 20 ETH long on B; B's index has
    ///      gapped to 1,500, so B's loss needs her whole balance, and A is liquidatable. With B
    ///      readable the liquidation pays the keeper and the protocol nothing. With B's feed reverting
    ///      it pays nothing either and books nothing; after B's feed returns, a 12,000 rescue deposit
    ///      and every settlement leave the deposit untouched.
    function test_OutageBooksNothingAgainstSiblingLossAndDepositPaysNothing() public {
        _setup(20e18, 1_500e18);
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B not underwater");
        uint256 snap = vm.snapshotState();

        (uint256 refKeeper, uint256 refRouter, uint256 refOwed) = _liquidateA();
        assertEq(refKeeper + refRouter + refOwed, 0, "ref: B's loss left room");
        uint256 refBal = vault.balanceOf(alice, address(usdc));
        vm.revertToState(snap);
        seizedToA = 0;
        seizedToKeeper = 0;
        vm.getRecordedLogs();

        _staleB();
        (uint256 keeperGot, uint256 routerGot, uint256 owed) = _liquidateA();
        assertEq(keeperGot, 0, "keeper paid during the outage");
        assertEq(routerGot, 0, "protocol paid during the outage");
        assertEq(owed, 0, "protocol share kept");
        uint256 bal = vault.balanceOf(alice, address(usdc));
        assertEq(bal, refBal, "outage changed the balance");

        // B's feed is back at the same index; alice deposits 12,000 to rescue B and every settlement
        // runs: the deposit pays nothing of A's penalty
        vm.clearMockedCalls();
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B recovered");
        uint256 keeper0 = _keeperBalance();
        fundAndDeposit(alice, 12_000e18);
        vm.prank(bob);
        clearingHouse.settleFunding(MARKET_B, alice);
        vm.prank(alice);
        clearingHouse.addMargin(MARKET_B, 10_000e18);
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B not rescued");
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), 1e18);
        assertEq(_keeperBalance(), keeper0, "keeper paid from the deposit");
        assertEq(_keeperGot(), 0, "keeper paid from the deposit");
        assertEq(_routerHeld(), 0, "protocol paid from the deposit");
        assertEq(vault.balanceOf(alice, address(usdc)), bal + 12_000e18 - 1e18, "deposit touched");
    }

    /// @dev The trade-off: with a healthy sibling the readable liquidation pays both shares, the
    ///      same liquidation during the sibling's outage pays neither, reserves nothing for them, and
    ///      nothing pays them once the sibling is back.
    function test_OutageForgoesSharesAReadableSiblingWouldPay() public {
        _setup(2e18, INITIAL_ETH_PRICE);
        uint256 snap = vm.snapshotState();
        (uint256 refKeeper, uint256 refRouter,) = _liquidateA();
        assertGt(refKeeper, 0, "ref: keeper unpaid");
        assertGt(refRouter, 0, "ref: protocol unpaid");
        uint256 refBal = vault.balanceOf(alice, address(usdc));
        vm.revertToState(snap);
        seizedToA = 0;
        seizedToKeeper = 0;
        vm.getRecordedLogs();

        _staleB();
        (uint256 keeperGot, uint256 routerGot, uint256 owed) = _liquidateA();
        assertEq(keeperGot + routerGot + owed, 0, "share paid or booked during the outage");
        assertEq(vault.balanceOf(alice, address(usdc)), refBal + refKeeper + refRouter, "balance");

        // the forgone units are free collateral: B is back, and alice withdraws them
        vm.clearMockedCalls();
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), refKeeper + refRouter);
        assertEq(_keeperGot() + _routerHeld(), 0, "share paid later");
    }
}

/// @dev Break 2 inverted: three keepers liquidate parts of E during sibling 0's outage and E closes.
///      Nothing is left behind (no keeper or closed-position share exists any more), so the cold
///      four-sibling liquidation walks no share lists and stays well within the bound.
contract Round33Finding1cColdGasTest is Round33Finding1bColdGasTest {
    function test_ColdLiquidationGasAfterThreeKeepersDuringOutage() public {
        address keeper2 = makeAddr("keeper2");
        address keeper3 = makeAddr("keeper3");
        vm.startPrank(admin);
        clearingHouse.setWhitelistedLiquidator(keeper2, true);
        clearingHouse.setWhitelistedLiquidator(keeper3, true);
        vm.stopPrank();
        fundAndDeposit(alice, 100_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        for (uint256 i; i < SIBLINGS; i++) {
            clearingHouse.openPosition(sibId[i], true, 10e18, 0, block.timestamp);
        }
        clearingHouse.openPosition(MARKET_E, true, 10e18, 0, block.timestamp);
        vm.stopPrank();

        uint256 pE = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, MARKET_E)) {
            pE -= 5e18;
            oracleE.setPrice(pE);
        }
        _moveMarkTo(vammE, MARKET_E, pE);
        vm.mockCallRevert(address(sibOracle[0]), abi.encodeWithSignature("getPrice()"), "stale");
        uint256 k2 = vault.balanceOf(keeper2, address(usdc));
        uint256 k3 = vault.balanceOf(keeper3, address(usdc));
        uint256 k1 = vault.balanceOf(liquidator, address(usdc));
        vm.prank(keeper2);
        clearingHouse.liquidate(alice, MARKET_E, 3e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        _moveMarkTo(vammE, MARKET_E, oracleE.getPrice());
        vm.prank(keeper3);
        clearingHouse.liquidate(alice, MARKET_E, 3e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        _moveMarkTo(vammE, MARKET_E, oracleE.getPrice());
        for (uint256 n; n < 20 && clearingHouse.getPosition(alice, MARKET_E).size != 0; n++) {
            int256 left = clearingHouse.getPosition(alice, MARKET_E).size;
            vm.prank(liquidator);
            clearingHouse.liquidate(alice, MARKET_E, uint128(uint256(left)), 0);
            vm.roll(vm.getBlockNumber() + 1);
            if (clearingHouse.getPosition(alice, MARKET_E).size != 0) _moveMarkTo(vammE, MARKET_E, oracleE.getPrice());
        }
        vm.clearMockedCalls();
        assertEq(clearingHouse.getPosition(alice, MARKET_E).size, 0, "E open");
        // no keeper was paid past the unmeasurable sibling, and E owes nothing once closed
        assertEq(vault.balanceOf(keeper2, address(usdc)), k2, "keeper2 paid during the outage");
        assertEq(vault.balanceOf(keeper3, address(usdc)), k3, "keeper3 paid during the outage");
        assertEq(vault.balanceOf(liquidator, address(usdc)), k1, "keeper paid during the outage");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_E), 0, "share kept with E");

        uint256 p = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            p -= 5e18;
            setOraclePrice(p);
        }
        _moveMarkTo(vamm, ETH_PERP, p);
        skip(30 minutes);
        _coolAll();
        vm.cool(address(vammE));
        vm.cool(address(oracleE));

        vm.prank(liquidator);
        uint256 g = gasleft();
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 used = g - gasleft();
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "not liquidated");
        emit log_named_uint("cold liquidation gas, four siblings, after three keepers' outage liquidations", used);
        assertLt(used, COLD_FOUR_SIBLINGS_BOUND, "cold liquidation gas with four siblings");
    }
}

/// @dev Fuzz: random sibling gaps, outages (a reverting or a zero index), quote prices at the
///      liquidation and after it, later deposits and later actions. The keeper's and the protocol's
///      take from a liquidation during the outage (paid at once plus booked) never exceeds what the
///      same liquidation takes with every price readable, and after the liquidation that closes A
///      nothing at all is paid of A's penalty, from a later deposit or otherwise.
contract Round33Finding1cOutageFuzzTest is Round33Finding1bBase {
    address internal keeper3;

    function setUp() public override {
        super.setUp();
        // B on its own router, so market A's router receives only A's penalty share
        _addMarketB(true);
        keeper3 = makeAddr("keeper3");
        vm.prank(admin);
        clearingHouse.setWhitelistedLiquidator(keeper3, true);
    }

    struct Case {
        uint256 sizeB;
        uint256 indexB;
        uint256 extraGap;
        uint256 outage;
        uint256 quoteAtLiq;
        uint256 quoteLater;
        uint256 indexBLater;
        uint256 later;
        uint256 action;
    }

    function _breakB(uint256 outage) internal {
        if (outage == 0) {
            _staleB();
        } else {
            vm.mockCall(address(oracleB), abi.encodeWithSignature("getPrice()"), abi.encode(uint256(0)));
        }
    }

    function testFuzz_OutageNeverPaysMoreThanReadableNorFromLaterDeposit(
        uint256 sizeB,
        uint256 indexB,
        uint256 extraGap,
        uint256 outage,
        uint256 quoteAtLiq,
        uint256 quoteLater,
        uint256 indexBLater,
        uint256 later,
        uint256 action
    ) public {
        Case memory c = Case(
            bound(sizeB, 1e18, 25e18),
            bound(indexB, 1_400e18, 2_050e18),
            bound(extraGap, 0, 150e18),
            bound(outage, 0, 1),
            bound(quoteAtLiq, 0.9e18, 1.05e18),
            bound(quoteLater, 0.9e18, 1.05e18),
            bound(indexBLater, 1_200e18, 2_100e18),
            bound(later, 0, 8_000e18),
            bound(action, 0, 4)
        );
        _setup(uint128(c.sizeB), c.indexB);
        if (c.extraGap != 0) {
            uint256 p = oracle.getPrice() - c.extraGap;
            setOraclePrice(p);
            _moveMarkTo(vamm, ETH_PERP, p);
        }
        oracle.setSymbolPrice("USDC", c.quoteAtLiq);
        vm.assume(clearingHouse.isLiquidatable(alice, ETH_PERP));
        uint256 snap = vm.snapshotState();

        // every price readable
        uint256 readable;
        {
            uint256 k0 = _keeperGot();
            uint256 r0 = _routerHeld();
            vm.prank(liquidator);
            try clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0) {}
            catch {
                vm.assume(false);
            }
            readable = (_keeperGot() - k0) + (_routerHeld() - r0)
                + clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        }
        vm.revertToState(snap);
        seizedToA = 0;
        seizedToKeeper = 0;
        vm.getRecordedLogs();

        // the same liquidation during B's outage never reverts for it
        _breakB(c.outage);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 duringOutage = _keeperGot() + _routerHeld();
        uint256 owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertLe(duringOutage + owed, readable, "outage paid more than the readable liquidation");
        assertEq(duringOutage, 0, "paid past an unmeasurable sibling");
        bool closed = clearingHouse.getPosition(alice, ETH_PERP).size == 0;
        if (closed) assertEq(owed, 0, "closed position owes a share");

        // later: B readable at a random index, a random quote price and deposit, then an action
        vm.clearMockedCalls();
        oracle.setSymbolPrice("USDC", c.quoteLater);
        oracleB.setPrice(c.indexBLater);
        if (c.later != 0) fundAndDeposit(alice, c.later);
        if (c.action == 0) {
            vm.prank(bob);
            clearingHouse.settleFunding(MARKET_B, alice);
        } else if (c.action == 1) {
            vm.prank(alice);
            try clearingHouse.addMargin(MARKET_B, 1e18) {} catch {}
        } else if (c.action == 2) {
            uint128 sB = uint128(uint256(clearingHouse.getPosition(alice, MARKET_B).size));
            vm.prank(alice);
            try clearingHouse.closePosition(MARKET_B, sB, 0, block.timestamp) {} catch {}
        } else if (c.action == 3) {
            int256 s = clearingHouse.getPosition(alice, MARKET_B).size;
            vm.prank(keeper3);
            try clearingHouse.liquidate(alice, MARKET_B, uint128(uint256(s)), 0) {} catch {}
        } else {
            vm.prank(alice);
            try clearingHouse.withdraw(address(usdc), 1e18) {} catch {}
        }
        if (closed) {
            assertEq(_keeperGot(), 0, "keeper paid after the liquidation");
            assertEq(_routerHeld(), 0, "protocol paid A's share after the liquidation");
        }
    }
}
