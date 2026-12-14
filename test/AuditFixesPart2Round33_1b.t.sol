// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Round33Finding1Base} from "./AuditFixesPart2Round33_1.t.sol";
import {Round32Finding1ColdGasTest} from "./AuditFixesPart2Round32_1.t.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Vm} from "forge-std/Vm.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";

/// @dev Counts what market A's fee router (ETH_PERP's) takes from alice: the units the vault seizes
///      from her to it (Seize events), so the insurance fund's own shortfall payments do not blur it.
abstract contract Round33Finding1bBase is Round33Finding1Base {
    address internal keeper2;
    uint256 internal seizedToA;

    function setUp() public virtual override {
        super.setUp();
        keeper2 = makeAddr("keeper2");
        vm.prank(admin);
        clearingHouse.setWhitelistedLiquidator(keeper2, true);
        vm.recordLogs();
    }

    uint256 internal seizedToKeeper;

    /// @dev Drains the recorded logs into the running totals seized from alice.
    function _drain() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].emitter != address(vault) || logs[i].topics[0] != ICollateralVault.Seize.selector
                    || logs[i].topics[1] != bytes32(uint256(uint160(alice)))
            ) continue;
            address to = address(uint160(uint256(logs[i].topics[2])));
            if (to == address(feeRouter)) seizedToA += abi.decode(logs[i].data, (uint256));
            if (to == liquidator) seizedToKeeper += abi.decode(logs[i].data, (uint256));
        }
    }

    /// @dev Total units seized from alice to market A's fee router so far.
    function _routerHeld() internal returns (uint256) {
        _drain();
        return seizedToA;
    }

    /// @dev Total units seized from alice to the liquidating keeper so far (its vault balance can
    ///      also fall by a socialized shortfall).
    function _keeperGot() internal returns (uint256) {
        _drain();
        return seizedToKeeper;
    }
}

/// @dev An outage or the timing of a settlement never turns a penalty the account's balance could not
///      pay at its liquidation into a claim on collateral deposited later:
///      - a liquidation books a deferred keeper share or a kept protocol share only up to what the
///        balance can pay then, never more than the same liquidation pays without the outage;
///      - when a liquidation or a trade ends the account's last position on the quote token, every
///        share it still owes on the token is settled at once (paid from the balance, the rest
///        dropped), so a position-free account never owes one.
contract Round33Finding1bBankruptOutageTest is Round33Finding1bBase {
    function setUp() public override {
        super.setUp();
        _addMarketB(false);
    }

    function _insurancePaid() internal view returns (uint256 fromInsurance) {
        (fromInsurance,,,,) = clearingHouse.shortfallStats(address(usdc));
    }

    /// @dev Alice holds 10 ETH long on A and 1 ETH long on B with 1,500 USDC; A's index gaps to 1,800,
    ///      so A's loss exceeds her whole balance.
    function _bankruptA() internal {
        fundAndDeposit(alice, 1_500e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 1e18, 0, block.timestamp);
        vm.stopPrank();
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
        _moveMarkTo(vammB, MARKET_B, INITIAL_ETH_PRICE);
        setOraclePrice(1_800e18);
        _moveMarkTo(vamm, ETH_PERP, 1_800e18);
    }

    /// @dev Break 1 inverted: with B's index unreadable, the bankrupt liquidation books no keeper
    ///      share and keeps no protocol share, exactly as with B readable, and a later deposit pays
    ///      no penalty.
    function test_BankruptLiquidationDuringOutageOwesNothing() public {
        _bankruptA();
        uint256 snap = vm.snapshotState();

        // reference: B readable
        uint256 keeper0 = _keeperBalance();
        uint256 router0 = _routerHeld();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        assertEq(_keeperBalance(), keeper0, "ref: keeper paid");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "ref: share kept");
        uint256 refBal = vault.balanceOf(alice, address(usdc));
        uint256 refInsurance = _insurancePaid();
        uint256 refRouter = _routerHeld() - router0;
        vm.revertToState(snap);

        // outage: B's index unreadable at the liquidation
        _staleB();
        keeper0 = _keeperBalance();
        router0 = _routerHeld();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A not closed");
        assertGt(_insurancePaid(), 0, "A not bankrupt");
        assertEq(_insurancePaid(), refInsurance, "outage changed the shortfall");
        assertEq(vault.balanceOf(alice, address(usdc)), refBal, "outage changed the balance");
        assertEq(_keeperUnits(), 0, "keeper share deferred for a bankrupt account");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "protocol share kept");
        assertEq(_routerHeld() - router0, refRouter, "outage changed the protocol's take");

        // B is back; alice deposits 500 to back B and anyone settles: the deposit stays hers
        vm.clearMockedCalls();
        fundAndDeposit(alice, 500e18);
        vm.prank(bob);
        clearingHouse.claimKeeperShare(alice, address(usdc), address(0));
        assertEq(_keeperBalance(), keeper0, "keeper paid from the deposit");
        assertEq(_routerHeld() - router0, refRouter, "protocol paid from the deposit");
        assertEq(vault.balanceOf(alice, address(usdc)), refBal + 500e18, "deposit taken");
    }

    /// @dev Break 2 inverted: the bankrupt account's last position is liquidated, and a deposit a
    ///      month later pays nothing.
    function test_BankruptAccountDepositMonthsLaterPaysNothing() public {
        _bankruptA();
        _staleB();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "share kept");

        vm.clearMockedCalls();
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B not liquidatable");
        liquidateFully(alice, MARKET_B, arb);
        assertEq(clearingHouse.getPosition(alice, MARKET_B).size, 0, "B open");

        skip(30 days);
        oracle.setPrice(oracle.getPrice());
        oracleB.setPrice(INITIAL_ETH_PRICE);
        uint256 bal = vault.balanceOf(alice, address(usdc));
        fundAndDeposit(alice, 300e18);
        uint256 router0 = _routerHeld();
        vm.prank(bob);
        clearingHouse.claimKeeperShare(alice, address(usdc), address(0));
        assertEq(_routerHeld(), router0, "share taken from the new deposit");
        assertEq(vault.balanceOf(alice, address(usdc)), bal + 300e18, "deposit not intact");
        assertEq(_keeperUnits(), 0, "keeper share left");
    }

    /// @dev Solvent account: shares booked during B's outage are settled at once when a liquidation
    ///      ends the last position, even though the balance is then too small to pay them all; a
    ///      later deposit pays nothing.
    function test_LastPositionLiquidationSettlesSharesAtOnce() public {
        _setup(20e18, 1_700e18);
        _staleB();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        uint256 keeperUnits = _keeperUnits();
        uint256 keptUnits = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(keeperUnits, 0, "no deferred keeper share");
        assertGt(keptUnits, 0, "no kept protocol share");

        // B's index gaps far down: B is bankrupt, and its liquidation ends alice's last position
        vm.clearMockedCalls();
        oracleB.setPrice(1_000e18);
        _moveMarkTo(vammB, MARKET_B, 1_000e18);
        uint256 keeper0 = _keeperBalance();
        uint256 router0 = _routerHeld();
        while (clearingHouse.getPosition(alice, MARKET_B).size != 0) {
            int256 s = clearingHouse.getPosition(alice, MARKET_B).size;
            vm.prank(keeper2);
            clearingHouse.liquidate(alice, MARKET_B, uint128(uint256(s)), 0);
            if (clearingHouse.getPosition(alice, MARKET_B).size != 0) _moveMarkTo(vammB, MARKET_B, oracleB.getPrice());
        }
        // settled in the same transaction: nothing is owed by the position-free account
        assertEq(_keeperUnits(), 0, "keeper share left after the last position");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "kept share left");
        // paid at most what was booked
        assertLe(_keeperBalance() - keeper0, keeperUnits, "keeper paid more than its share");
        assertLe(_routerHeld() - router0, keptUnits, "protocol paid more than its share");

        uint256 bal = vault.balanceOf(alice, address(usdc));
        uint256 keeper1 = _keeperBalance();
        uint256 router1 = _routerHeld();
        skip(1 days);
        fundAndDeposit(alice, 1_000e18);
        vm.prank(bob);
        clearingHouse.claimKeeperShare(alice, address(usdc), address(0));
        assertEq(_keeperBalance(), keeper1, "keeper paid from a later deposit");
        assertEq(_routerHeld(), router1, "protocol paid from a later deposit");
        assertEq(vault.balanceOf(alice, address(usdc)), bal + 1_000e18, "deposit taken");
    }

    /// @dev A voluntary close of the last position settles the shares in the same transaction.
    function test_LastPositionVoluntaryCloseSettlesSharesAtOnce() public {
        _setup(2e18, INITIAL_ETH_PRICE);
        _staleB();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        uint256 keeperUnits = _keeperUnits();
        uint256 keptUnits = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(keeperUnits, 0, "no deferred keeper share");
        assertGt(keptUnits, 0, "no kept protocol share");

        // B is back: the close (its settlement before the trade, or the settlement of the last
        // position after it) leaves nothing owed
        vm.clearMockedCalls();
        uint256 keeper0 = _keeperBalance();
        uint256 router0 = _routerHeld();
        uint128 size = uint128(uint256(clearingHouse.getPosition(alice, MARKET_B).size));
        vm.prank(alice);
        clearingHouse.closePosition(MARKET_B, size, 0, block.timestamp);
        assertEq(_keeperUnits(), 0, "keeper share left");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "kept share left");
        assertEq(_keeperBalance() - keeper0, keeperUnits, "keeper not paid in full");
        assertGe(_routerHeld() - router0, keptUnits, "protocol share not paid in full");
    }

    /// @dev Finding (a): a liquidation releases an expired keeper share before it counts the owed
    ///      units, as every other settlement does.
    function test_LiquidationReleasesExpiredShareFirst() public {
        _setup(20e18, INITIAL_ETH_PRICE);
        _staleB();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        uint256 units = _keeperUnits();
        assertGt(units, 0, "no deferred keeper share");
        vm.clearMockedCalls();

        // the share expires unclaimed while B stays open; B's index then falls until B is liquidatable
        skip(7 days);
        oracle.setPrice(oracle.getPrice());
        uint256 pB = INITIAL_ETH_PRICE;
        oracleB.setPrice(pB);
        while (!clearingHouse.isLiquidatable(alice, MARKET_B)) {
            pB -= 10e18;
            oracleB.setPrice(pB);
        }
        _moveMarkTo(vammB, MARKET_B, pB);
        assertEq(_keeperUnits(), units, "share released before the liquidation");

        uint256 keeper0 = _keeperBalance();
        vm.expectEmit(true, true, true, true, address(clearingHouse));
        emit IClearingHouse.KeeperShareReleased(alice, address(usdc), liquidator, units);
        vm.prank(keeper2);
        clearingHouse.liquidate(alice, MARKET_B, 5e18, 0);
        assertEq(_keeperUnits(), 0, "expired share counted by the liquidation");
        assertEq(_keeperBalance(), keeper0, "expired share paid");
    }

    /// @dev Finding (b): after a quote dip leaves the balance without the owed units worth less than
    ///      the reserved margin (while the whole balance still covers it), a pure reduction is not
    ///      refused for the owed units; it is checked on its backing ratio instead.
    function test_PureReductionNotBlockedByOwedUnitsAfterQuoteDip() public {
        _curedAOwingShare();
        // B stays unreadable, so the owed units cannot be collected yet
        uint256 owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP) + _keeperUnits();
        assertGt(owed, 0, "nothing owed");
        uint256 bal = vault.balanceOf(alice, address(usdc));
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        // a quote price between reserved / balance and reserved / (balance - owed)
        uint256 lo = reserved * 1e18 / bal + 1;
        uint256 hi = reserved * 1e18 / (bal - owed);
        assertLt(lo, hi, "no window");
        // just above the low end: the whole balance barely covers the margin, the owed units are
        // short of it by about their value
        uint256 px = lo;
        assertLe(px, 1e18, "window above par");
        oracle.setSymbolPrice("USDC", px);
        assertGe(_value(bal), reserved, "whole balance below the reserved margin");
        assertLt(_value(bal - owed), reserved, "balance without the owed units covers the margin");

        vm.clearMockedCalls();
        _moveMarkTo(vamm, ETH_PERP, oracle.getPrice());
        _staleB();
        int256 sizeA = clearingHouse.getPosition(alice, ETH_PERP).size;
        uint256 reserved0 = clearingHouse._totalReservedMargin(alice);
        vm.prank(alice);
        // a small reduction releases less margin than the owed units are worth, so the balance
        // without them still falls short of the reserved margin afterwards
        clearingHouse.closePosition(ETH_PERP, 5e16, 0, block.timestamp);
        assertLt(clearingHouse.getPosition(alice, ETH_PERP).size, sizeA, "not reduced");
        // the owed units stay in the balance, and the ratio did not fall
        uint256 bal1 = vault.balanceOf(alice, address(usdc));
        uint256 owed1 = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP) + _keeperUnits();
        assertGe(bal1, owed1, "owed units spent");
        uint256 reserved1 = clearingHouse._totalReservedMargin(alice);
        assertGe(_value(bal1 - owed1) * reserved0, _value(bal - owed) * reserved1, "ratio lowered");
    }
}

/// @dev Fuzz: random outages, quote prices, index gaps and deposits after a liquidation. Whatever
///      happens later, the liquidated position's penalty shares never take more from the account
///      than its balance could pay at the liquidation (its free units then), and nothing at all
///      once the account is bankrupt.
contract Round33Finding1bPenaltyBoundFuzzTest is Round33Finding1bBase {
    function setUp() public override {
        super.setUp();
        // B on its own router, so market A's router receives only A's penalty share
        _addMarketB(true);
    }

    struct Path {
        uint256 deposit;
        uint256 sizeB;
        uint256 gap;
        bool stale;
        uint256 quotePx;
        uint256 later;
        uint256 endAction;
        uint256 pB;
    }

    function testFuzz_PenaltyNeverExceedsBalanceAtLiquidation(
        uint256 deposit,
        uint256 sizeB,
        uint256 gap,
        bool stale,
        uint256 quotePx,
        uint256 later,
        uint256 endAction,
        uint256 pB
    ) public {
        Path memory f = Path(
            bound(deposit, 0, 3_000e18),
            bound(sizeB, 1e18, 10e18),
            bound(gap, 1_700e18, 1_940e18),
            stale,
            bound(quotePx, 0.9e18, 1.05e18),
            bound(later, 0, 5_000e18),
            bound(endAction, 0, 2),
            bound(pB, 1_200e18, 2_100e18)
        );
        // at least the initial margin of both positions with some slack
        f.deposit += (10e18 + f.sizeB) * 160;
        fundAndDeposit(alice, f.deposit);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, uint128(f.sizeB), 0, block.timestamp);
        vm.stopPrank();
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
        _moveMarkTo(vammB, MARKET_B, INITIAL_ETH_PRICE);
        setOraclePrice(f.gap);
        _moveMarkTo(vamm, ETH_PERP, f.gap);
        vm.assume(clearingHouse.isLiquidatable(alice, ETH_PERP));
        oracle.setSymbolPrice("USDC", f.quotePx);
        if (f.stale) _staleB();

        uint256 keeper0 = _keeperGot();
        uint256 heldA0 = _routerHeld();
        vm.prank(liquidator);
        try clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0) {}
        catch {
            vm.assume(false);
        }
        vm.assume(clearingHouse.getPosition(alice, ETH_PERP).size == 0);

        // what the balance could pay at the liquidation: its units above the reserved margin's worth
        uint256 balLiq = vault.balanceOf(alice, address(usdc));
        uint256 reservedLiq = clearingHouse._totalReservedMargin(alice);
        uint256 px = f.quotePx < 1e18 ? f.quotePx : 1e18;
        uint256 keepLiq = (reservedLiq * 1e18 + px - 1) / px;
        uint256 freeLiq = balLiq > keepLiq ? balLiq - keepLiq : 0;
        uint256 paidNow = (_keeperGot() - keeper0) + (_routerHeld() - heldA0);
        uint256 booked = _keeperUnits() + clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertLe(booked, freeLiq, "booked more than the balance could pay");
        if (balLiq == 0) assertEq(booked, 0, "bankrupt account owes a share");

        // later: B's index readable at a random price, a random deposit, then nothing, a close of B,
        // or B's liquidation by another keeper
        vm.clearMockedCalls();
        oracle.setSymbolPrice("USDC", 1e18);
        oracleB.setPrice(f.pB);
        if (f.later != 0) fundAndDeposit(alice, f.later);
        vm.prank(bob);
        clearingHouse.claimKeeperShare(alice, address(usdc), address(0));
        if (f.endAction == 1 && !clearingHouse.isLiquidatable(alice, MARKET_B)) {
            uint128 sB = uint128(uint256(clearingHouse.getPosition(alice, MARKET_B).size));
            vm.prank(alice);
            try clearingHouse.closePosition(MARKET_B, sB, 0, block.timestamp) {} catch {}
        } else if (f.endAction == 2 && clearingHouse.isLiquidatable(alice, MARKET_B)) {
            int256 s = clearingHouse.getPosition(alice, MARKET_B).size;
            vm.prank(keeper2);
            try clearingHouse.liquidate(alice, MARKET_B, uint128(uint256(s)), 0) {} catch {}
        }
        if (clearingHouse.getPosition(alice, MARKET_B).size == 0) {
            assertEq(_keeperUnits(), 0, "position-free account owes the keeper");
            assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "position-free account owes A");
            // and a further deposit pays nothing
            uint256 k1 = _keeperGot();
            uint256 h1 = _routerHeld();
            fundAndDeposit(alice, 100e18);
            vm.prank(bob);
            clearingHouse.claimKeeperShare(alice, address(usdc), address(0));
            assertEq(_keeperGot(), k1, "keeper paid from a deposit");
            assertEq(_routerHeld(), h1, "A paid from a deposit");
        }
        uint256 paidLater = (_keeperGot() - keeper0) + (_routerHeld() - heldA0) - paidNow;
        assertLe(paidLater, booked, "paid more than booked");
        assertLe(paidLater, freeLiq, "paid more than the balance could at the liquidation");
    }
}

/// @dev Finding (c): the cold four-sibling liquidation, worst case with one deferred keeper share and
///      one kept protocol share already on the account (from a fifth market liquidated during a
///      sibling's outage), stays within the bound.
contract Round33Finding1bColdGasTest is Round32Finding1ColdGasTest {
    bytes32 internal constant MARKET_E = keccak256("ETH-E-PERP");
    MockOracle internal oracleE;
    vAMM internal vammE;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        oracleE = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(oracleE),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        vammE = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        vammE.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: MARKET_E,
                vamm: address(vammE),
                oracle: address(oracleE),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(
            MARKET_E, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
    }

    function test_ColdLiquidationGasWithFourSiblingsAndShares() public {
        fundAndDeposit(alice, 100_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        for (uint256 i; i < SIBLINGS; i++) {
            clearingHouse.openPosition(sibId[i], true, 10e18, 0, block.timestamp);
        }
        clearingHouse.openPosition(MARKET_E, true, 10e18, 0, block.timestamp);
        vm.stopPrank();

        // E is liquidated while sibling 0's index is down: one deferred keeper share, one kept share
        uint256 pE = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, MARKET_E)) {
            pE -= 5e18;
            oracleE.setPrice(pE);
        }
        _moveMarkTo(vammE, MARKET_E, pE);
        vm.mockCallRevert(address(sibOracle[0]), abi.encodeWithSignature("getPrice()"), "stale");
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_E, 10e18, 0);
        vm.clearMockedCalls();
        (, uint128 keeperUnits,) = clearingHouse.deferredKeeperShares(alice, address(usdc), liquidator);
        assertGt(keeperUnits, 0, "no deferred keeper share");
        assertGt(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_E), 0, "no kept share");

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
        uint256 used = g - gasleft();
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "not liquidated");
        emit log_named_uint("cold liquidation gas, four siblings, one deferred and one kept share", used);
        assertLt(used, COLD_FOUR_SIBLINGS_BOUND, "cold liquidation gas with four siblings and shares");
    }
}
