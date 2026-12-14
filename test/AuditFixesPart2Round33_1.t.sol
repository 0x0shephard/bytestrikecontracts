// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {Vm} from "forge-std/Vm.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @dev Owed protocol penalty shares and deferred keeper shares are held as token units only. Market
///      B shares ETH_PERP's quote token (USDC) and, when `ownRouter` is set, has its own fee router,
///      insurance fund and treasury.
contract Round33Finding1Base is BaseTest {
    bytes32 internal constant MARKET_B = keccak256("ETH-B-PERP");
    bytes4 internal constant PRICE_STALE = bytes4(keccak256("CuOracleAdapter_PriceStale()"));
    bytes4 internal constant QUOTE_STALE = bytes4(keccak256("PriceIsStale()"));

    MockOracle internal oracleB;
    vAMM internal vammB;
    FeeRouter internal routerB;
    InsuranceFund internal fundB;
    address internal treasuryB;
    address internal arb;

    function setUp() public virtual override {
        super.setUp();
        arb = makeAddr("arb");
        treasuryB = makeAddr("treasuryB");
        fundAndDeposit(arb, 10_000_000e18);
    }

    function _addMarketB(bool ownRouter) internal {
        vm.startPrank(admin);
        address router = address(feeRouter);
        address fund = address(insuranceFund);
        if (ownRouter) {
            fundB = new InsuranceFund(address(usdc), address(clearingHouse));
            routerB = new FeeRouter(
                address(usdc), address(fundB), treasuryB, address(clearingHouse), FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS
            );
            fundB.setFeeRouter(address(routerB), true);
            router = address(routerB);
            fund = address(fundB);
        }
        oracleB = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(oracleB),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        vammB = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        vammB.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: MARKET_B,
                vamm: address(vammB),
                oracle: address(oracleB),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: router,
                insuranceFund: fund
            })
        );
        clearingHouse.setRiskParams(
            MARKET_B, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
    }

    function _moveMarkTo(vAMM amm, bytes32 marketId, uint256 target) internal {
        (uint256 x, uint256 y) = amm.getReserves();
        uint256 xTarget = _sqrtBase((x * y / target) * 1e18);
        if (xTarget == x) return;
        vm.prank(arb);
        clearingHouse.openPosition(
            marketId, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0, block.timestamp
        );
    }

    function _staleB() internal {
        vm.mockCallRevert(address(oracleB), abi.encodeWithSignature("getPrice()"), abi.encodeWithSelector(PRICE_STALE));
    }

    function _keeperUnits() internal view returns (uint256 units) {
        (, uint128 u,) = clearingHouse.deferredKeeperShares(alice, address(usdc), liquidator);
        units = u;
    }

    function _keeperBalance() internal view returns (uint256) {
        return vault.balanceOf(liquidator, address(usdc));
    }

    /// @dev Market A's (ETH_PERP's) router, fund and treasury holdings.
    function _heldA() internal view returns (uint256) {
        return vault.balanceOf(address(feeRouter), address(usdc)) + usdc.balanceOf(address(feeRouter))
            + usdc.balanceOf(address(insuranceFund)) + usdc.balanceOf(treasury);
    }

    /// @dev Market B's own router, fund and treasury holdings.
    function _heldB() internal view returns (uint256) {
        return vault.balanceOf(address(routerB), address(usdc)) + usdc.balanceOf(address(routerB))
            + usdc.balanceOf(address(fundB)) + usdc.balanceOf(treasuryB);
    }

    /// @dev The value _quoteValueX18 gives `units` of USDC (18 decimals, no haircut): the oracle
    ///      value capped at par.
    function _value(uint256 units) internal view returns (uint256) {
        uint256 v = vault.getTokenValueX18(address(usdc), units);
        return v < units ? v : units;
    }

    /// @dev Alice holds a long on ETH_PERP (A) and a long of `sizeB` on MARKET_B, B's index at
    ///      `indexB`; A's index then falls until A is liquidatable.
    function _setup(uint128 sizeB, uint256 indexB) internal {
        fundAndDeposit(alice, 10_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, sizeB, 0, block.timestamp);
        vm.stopPrank();
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
        _moveMarkTo(vammB, MARKET_B, INITIAL_ETH_PRICE);
        if (indexB != INITIAL_ETH_PRICE) {
            oracleB.setPrice(indexB);
            _moveMarkTo(vammB, MARKET_B, indexB);
        }
        uint256 p = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            p -= 10e18;
            setOraclePrice(p);
        }
        _moveMarkTo(vamm, ETH_PERP, p);
    }

    /// @dev A partly liquidated during B's outage and cured by a top-up, still owing its share.
    function _curedAOwingShare() internal returns (uint256 owed) {
        _setup(20e18, 1_700e18);
        _staleB();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 5e18, 0);
        owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(owed, 0, "no owed share");
        fundAndDeposit(alice, 5_000e18);
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, 5_000e18);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "A still liquidatable");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "owed share dropped");
    }

    /// @dev Closes A in full while B's index is stale, leaving A's owed share kept with A.
    function _closeADuringOutage() internal {
        vm.clearMockedCalls();
        _moveMarkTo(vamm, ETH_PERP, oracle.getPrice());
        _staleB();
        uint128 size = uint128(uint256(clearingHouse.getPosition(alice, ETH_PERP).size));
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, size, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A not closed");
    }
}

/// @dev Review problem 1: a settlement that cannot pay a deferred keeper share in full keeps every
///      unpaid unit, whatever the quote price did since the deferral.
contract Round33Finding1KeeperUnitsTest is Round33Finding1Base {
    uint256 internal constant QUOTE_BELOW_PAR = 0.95e18;

    function setUp() public override {
        super.setUp();
        _addMarketB(false);
    }

    function test_UnpaidSettlementAtHigherQuotePriceKeepsKeeperUnits() public {
        _setup(20e18, 1_700e18);
        // the quote trades below par and B's index is stale: the keeper's share is deferred in units
        oracle.setSymbolPrice("USDC", QUOTE_BELOW_PAR);
        _staleB();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        uint256 units0 = _keeperUnits();
        assertGt(units0, 0, "no deferred share");

        // B's feed is back but B's loss needs the whole balance, and the quote is at par again
        vm.clearMockedCalls();
        oracleB.setPrice(1_200e18);
        oracle.setSymbolPrice("USDC", 1e18);

        // a third party triggers a payment the room cannot fund: nothing is paid and no unit is lost
        uint256 keeperBefore = _keeperBalance();
        vm.prank(bob);
        clearingHouse.claimKeeperShare(alice, address(usdc), liquidator);
        assertEq(_keeperBalance(), keeperBefore, "keeper was paid");
        assertEq(_keeperUnits(), units0, "unpaid units dropped");

        // B recovers and the quote falls back below par: the keeper receives every unit
        oracleB.setPrice(INITIAL_ETH_PRICE);
        oracle.setSymbolPrice("USDC", QUOTE_BELOW_PAR);
        vm.prank(bob);
        clearingHouse.claimKeeperShare(alice, address(usdc), liquidator);
        assertEq(_keeperBalance() - keeperBefore, units0, "keeper not paid its units");
        assertEq(_keeperUnits(), 0, "share not cleared");
    }

    /// @dev A partial payment takes only the units paid off the share.
    function test_PartialPaymentLeavesExactlyTheUnpaidUnits() public {
        _setup(20e18, 1_700e18);
        _staleB();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        uint256 units0 = _keeperUnits();
        assertGt(units0, 0, "no deferred share");
        vm.clearMockedCalls();

        // find a B index at which the room above B's loss pays part of the share
        uint256 lo = 1_200e18;
        uint256 hi = INITIAL_ETH_PRICE;
        uint256 paid;
        for (uint256 i = 0; i < 80; i++) {
            uint256 mid = (lo + hi) / 2;
            oracleB.setPrice(mid);
            uint256 snap = vm.snapshotState();
            uint256 before = _keeperBalance();
            vm.prank(bob);
            clearingHouse.claimKeeperShare(alice, address(usdc), liquidator);
            paid = _keeperBalance() - before;
            vm.revertToState(snap);
            if (paid == 0) lo = mid;
            else if (paid == units0) hi = mid;
            else break;
        }
        assertGt(paid, 0, "no partial index found");
        assertLt(paid, units0, "no partial index found");

        // the partial payment takes exactly the units paid off the share
        uint256 keeperBefore = _keeperBalance();
        vm.prank(bob);
        clearingHouse.claimKeeperShare(alice, address(usdc), liquidator);
        uint256 got = _keeperBalance() - keeperBefore;
        assertGt(got, 0, "nothing paid");
        assertEq(_keeperUnits(), units0 - got, "unpaid units not kept exactly");

        oracleB.setPrice(INITIAL_ETH_PRICE);
        oracle.setSymbolPrice("USDC", 1.05e18);
        vm.prank(bob);
        clearingHouse.claimKeeperShare(alice, address(usdc), liquidator);
        assertEq(_keeperBalance() - keeperBefore, units0, "keeper not paid every unit");
        assertEq(_keeperUnits(), 0, "share not cleared");
    }
}

/// @dev Review problem 2: an expired keeper share is released before anything reads a price.
contract Round33Finding1ExpiryTest is Round33Finding1Base {
    address internal quietDepositor;

    function setUp() public override {
        super.setUp();
        quietDepositor = makeAddr("quietDepositor");
        _addMarketB(false);
    }

    /// @dev Alice's keeper share is deferred during B's outage, then B (her last position) is
    ///      liquidated without settling the share; it expires and the quote oracle goes down.
    function _positionFreeWithExpiredShare() internal returns (uint256 balance) {
        fundAndDeposit(quietDepositor, 1_000e18);
        _setup(2e18, INITIAL_ETH_PRICE);
        vm.mockCallRevert(address(oracleB), abi.encodeWithSignature("getPrice()"), "stale");
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        assertGt(_keeperUnits(), 0, "no deferred share");

        vm.clearMockedCalls();
        uint256 pB = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, MARKET_B)) {
            pB -= 10e18;
            oracleB.setPrice(pB);
        }
        _moveMarkTo(vammB, MARKET_B, pB);
        liquidateFully(alice, MARKET_B, arb);
        assertEq(clearingHouse.getPosition(alice, MARKET_B).size, 0, "B not closed");
        assertGt(_keeperUnits(), 0, "share settled by the liquidation");
        balance = vault.balanceOf(alice, address(usdc));
        assertGt(balance, 1e18, "nothing left to withdraw");

        skip(7 days);
        vm.mockCallRevert(
            address(oracle), abi.encodeWithSignature("getPrice(string)", "USDC"), abi.encodeWithSelector(QUOTE_STALE)
        );
        // a position-free depositor without a share withdraws while the quote price is down
        vm.prank(quietDepositor);
        clearingHouse.withdraw(address(usdc), 1e18);
    }

    function test_ExpiredShareDoesNotBlockWithdrawDuringQuoteOutage() public {
        uint256 balance = _positionFreeWithExpiredShare();
        uint256 units = _keeperUnits();
        // A's own protocol share, kept with A when its liquidation closed it during B's outage, is
        // still owed (it does not expire) and is paid to A's router by the same settlement
        uint256 protocolUnits = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(protocolUnits, 0, "no kept protocol share");
        uint256 keeperBefore = _keeperBalance();
        uint256 heldABefore = _heldA();
        vm.expectEmit(true, true, true, true, address(clearingHouse));
        emit IClearingHouse.KeeperShareReleased(alice, address(usdc), liquidator, units);
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), balance - protocolUnits);
        assertEq(vault.balanceOf(alice, address(usdc)), 0, "alice could not withdraw");
        assertEq(_keeperUnits(), 0, "expired share not released");
        assertEq(_keeperBalance(), keeperBefore, "keeper paid after expiry");
        assertEq(_heldA() - heldABefore, protocolUnits, "protocol share not paid");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "protocol share left");
    }

    function test_AnyoneReleasesExpiredShareDuringQuoteOutage() public {
        _positionFreeWithExpiredShare();
        vm.prank(bob);
        clearingHouse.claimKeeperShare(alice, address(usdc), liquidator);
        assertEq(_keeperUnits(), 0, "expired share not released");
        vm.prank(bob);
        vm.expectRevert(ClearingHouse.AmountZero.selector);
        clearingHouse.claimKeeperShare(alice, address(usdc), liquidator);
    }

    /// @dev A share not expired is still owed: a position-free account cannot withdraw its units,
    ///      and the check compares units, so it needs no quote price either.
    function test_UnexpiredShareStaysBackedWithoutReadingThePrice() public {
        fundAndDeposit(quietDepositor, 1_000e18);
        _setup(2e18, INITIAL_ETH_PRICE);
        vm.mockCallRevert(address(oracleB), abi.encodeWithSignature("getPrice()"), "stale");
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        vm.clearMockedCalls();
        uint256 pB = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, MARKET_B)) {
            pB -= 10e18;
            oracleB.setPrice(pB);
        }
        _moveMarkTo(vammB, MARKET_B, pB);
        // the share is paid at the account's next settlement on the token once nothing is unmeasured;
        // here the keeper is paid by the withdrawal itself
        liquidateFully(alice, MARKET_B, arb);
        uint256 units = _keeperUnits();
        assertGt(units, 0, "no share left");
        uint256 keeperBefore = _keeperBalance();
        vm.mockCallRevert(
            address(oracle), abi.encodeWithSignature("getPrice(string)", "USDC"), abi.encodeWithSelector(QUOTE_STALE)
        );
        uint256 protocolUnits = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        uint256 balance = vault.balanceOf(alice, address(usdc));
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), balance - units - protocolUnits);
        assertEq(_keeperBalance() - keeperBefore, units, "keeper not paid by the withdrawal");
        assertEq(vault.balanceOf(alice, address(usdc)), 0, "balance left");
    }
}

/// @dev Review problem 3: a closing position's owed share stays with its own market and is paid to
///      that market's fee router, never to a sibling's.
contract Round33Finding1ClosedShareTest is Round33Finding1Base {
    function setUp() public override {
        super.setUp();
        _addMarketB(true);
    }

    function test_ClosedShareRoutedToItsOwnMarket() public {
        assertTrue(marketRegistry.getMarket(ETH_PERP).feeRouter != marketRegistry.getMarket(MARKET_B).feeRouter);
        uint256 owed = _curedAOwingShare();
        uint256 owedB = clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B);

        vm.recordLogs();
        _closeADuringOutage();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool kept;
        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].emitter == address(clearingHouse) && logs[i].topics[0] == IClearingHouse.PenaltyShareKept.selector
                    && logs[i].topics[2] == ETH_PERP && abi.decode(logs[i].data, (uint256)) == owed
            ) kept = true;
        }
        assertTrue(kept, "PenaltyShareKept not emitted");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "share not kept with A");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), owedB, "share moved to B");

        // the kept share stays backed meanwhile
        uint256 bal = vault.balanceOf(alice, address(usdc));
        vm.prank(alice);
        vm.expectRevert();
        clearingHouse.withdraw(address(usdc), bal);

        uint256 heldABefore = _heldA();
        uint256 heldBBefore = _heldB();
        vm.clearMockedCalls();
        oracleB.setPrice(INITIAL_ETH_PRICE);
        // B's own episode end routes nothing of A's share
        clearingHouse.settleFunding(MARKET_B, alice);
        assertEq(_heldA(), heldABefore, "A's share collected by B's settlement");
        // the account's next settlement on the token pays A's share to A's router
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), 1e18);
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "kept share not paid");
        assertEq(_heldA() - heldABefore, owed, "A's recipients did not receive A's share");
        assertEq(_heldB() - heldBBefore, owedB, "B's recipients received A's share");
    }

    /// @dev A liquidation that closes A during B's outage keeps its own protocol share with A.
    function test_LiquidationCloseKeepsShareWithItsMarket() public {
        _setup(20e18, 1_700e18);
        _staleB();
        uint256 heldABefore = _heldA();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A not closed");
        uint256 owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(owed, 0, "share not kept with A");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), 0, "share moved to B");
        assertEq(_heldA(), heldABefore, "share paid during the outage");

        // B is back and healthy: anyone settles the account's deferred shares, A's router is paid
        vm.clearMockedCalls();
        oracleB.setPrice(INITIAL_ETH_PRICE);
        uint256 heldBBefore = _heldB();
        vm.prank(bob);
        clearingHouse.claimKeeperShare(alice, address(usdc), address(0));
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "share not paid");
        assertEq(_heldA() - heldABefore, owed, "A's router not paid");
        assertEq(_heldB(), heldBBefore, "B's router paid");
    }

    /// @dev A kept share is junior to the account's open losses, and what they leave no room for is
    ///      not forgiven while a position stays open: it is paid once there is room.
    function test_KeptShareNotForgivenByAnUnpaidSettlement() public {
        uint256 owed = _curedAOwingShare();
        _closeADuringOutage();
        vm.clearMockedCalls();
        // B's loss now needs the whole balance
        oracleB.setPrice(1_000e18);
        uint256 heldABefore = _heldA();
        vm.prank(bob);
        clearingHouse.claimKeeperShare(alice, address(usdc), address(0));
        assertEq(_heldA(), heldABefore, "share paid out of B's loss");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "unpaid share forgiven");

        oracleB.setPrice(INITIAL_ETH_PRICE);
        vm.prank(bob);
        clearingHouse.claimKeeperShare(alice, address(usdc), address(0));
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "share not paid");
        assertEq(_heldA() - heldABefore, owed, "share not paid in full");
    }
}

/// @dev Quote price paths: a deferred keeper share is paid exactly its units whatever the quote price
///      does between its deferral and its payment, its reservation is exactly what those units take
///      from the balance's value (no more), and a payment the room cannot fund leaves every unit.
contract Round33Finding1PriceFuzzTest is Round33Finding1Base {
    function setUp() public override {
        super.setUp();
        _addMarketB(false);
    }

    function testFuzz_KeeperPaidExactlyItsUnitsOverQuotePricePath(uint256 p0, uint256 p1, uint256 p2) public {
        p0 = bound(p0, 0.6e18, 1.2e18);
        p1 = bound(p1, 0.6e18, 1.2e18);
        p2 = bound(p2, 0.6e18, 1.2e18);
        _setup(20e18, 1_700e18);
        oracle.setSymbolPrice("USDC", p0);
        _staleB();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        uint256 units = _keeperUnits();
        assertGt(units, 0, "no deferred share");
        vm.clearMockedCalls();

        // at p1 B's loss leaves no room: nothing is paid and no unit is lost
        oracle.setSymbolPrice("USDC", p1);
        oracleB.setPrice(1_000e18);
        uint256 keeperBefore = _keeperBalance();
        vm.prank(bob);
        clearingHouse.claimKeeperShare(alice, address(usdc), liquidator);
        assertEq(_keeperBalance(), keeperBefore, "paid without room");
        assertEq(_keeperUnits(), units, "units lost");

        // at p2 with B recovered, alice moves the most she may into B's margin: exactly what the
        // balance is worth without the share's units, above the reserved margin
        oracle.setSymbolPrice("USDC", p2);
        oracleB.setPrice(INITIAL_ETH_PRICE);
        // A's protocol share, kept with A since its liquidation closed it during the outage, is owed too
        uint256 owed = units + clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        uint256 balance = vault.balanceOf(alice, address(usdc));
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        uint256 net = _value(balance - owed);
        if (net > reserved + 1) {
            uint256 snap = vm.snapshotState();
            vm.prank(alice);
            vm.expectRevert();
            clearingHouse.addMargin(MARKET_B, net - reserved + 1);
            vm.revertToState(snap);
            vm.prank(alice);
            clearingHouse.addMargin(MARKET_B, net - reserved);
        }
        // the keeper still receives every unit (the top-up's own settlement may have paid it), and
        // the margins stay backed
        if (_keeperUnits() != 0) {
            vm.prank(bob);
            clearingHouse.claimKeeperShare(alice, address(usdc), liquidator);
        }
        assertEq(_keeperBalance() - keeperBefore, units, "keeper not paid exactly its units");
        assertEq(_keeperUnits(), 0, "share not cleared");
        assertGe(
            _value(vault.balanceOf(alice, address(usdc))), clearingHouse._totalReservedMargin(alice), "margin unbacked"
        );
    }
}
