// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Round33Finding1bBase} from "./AuditFixesPart2Round33_1b.t.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";

/// @dev The moment an open position's penalty episode ends never decides what the protocol receives:
///      an episode end that leaves the position open collects what the loss room allows and keeps
///      the rest owed, and a voluntary close does not forgive a share a sibling's unrealized loss
///      holds back. Alice holds A (ETH_PERP) 10 ETH long and B 50 ETH long with little free
///      collateral; A is partly liquidated and owes the protocol's share, then B's index gaps down so
///      B is deep under maintenance but solvent.
abstract contract Round33Finding1dBase is Round33Finding1bBase {
    uint256 internal constant SIZE_B = 50e18;
    uint256 internal constant RESCUE_B = 3_000e18;

    uint256 internal owed;
    uint256 internal cureA;

    function setUp() public override {
        super.setUp();
        _addMarketB(false);
        owed = _build();
        _gapB();
        cureA = _cureTopUp();
    }

    function _equity(bytes32 id, uint256 index) internal view returns (int256) {
        IClearingHouse.PositionView memory p = clearingHouse.getPosition(alice, id);
        return int256(p.margin) + (int256(index) - int256(p.entryPriceX18)) * p.size / 1e18;
    }

    function _build() internal returns (uint256 owedUnits) {
        fundAndDeposit(alice, 14_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, uint128(SIZE_B), 0, block.timestamp);
        clearingHouse.withdraw(
            address(usdc), vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice) - 60e18
        );
        vm.stopPrank();
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
        _moveMarkTo(vammB, MARKET_B, INITIAL_ETH_PRICE);
        uint256 p = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            p -= 2e18;
            setOraclePrice(p);
        }
        setOraclePrice(p - 6e18);
        _moveMarkTo(vamm, ETH_PERP, p - 6e18);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 4e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        owedUnits = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(owedUnits, 0, "no owed share");
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "A cured by the partial liquidation");
    }

    /// @dev B's index gaps down: B stays solvent but deep below maintenance.
    function _gapB() internal {
        uint256 pB = INITIAL_ETH_PRICE;
        while (_equity(MARKET_B, pB - 2e18) > 150e18) pB -= 2e18;
        oracleB.setPrice(pB);
        _moveMarkTo(vammB, MARKET_B, pB);
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B healthy");
        assertGt(_equity(MARKET_B, pB), 0, "B bankrupt");
    }

    /// @dev The smallest whole-unit top-up that cures A at its current index.
    function _cureTopUp() internal view returns (uint256) {
        IClearingHouse.PositionView memory pa = clearingHouse.getPosition(alice, ETH_PERP);
        uint256 idx = oracle.getPrice();
        uint256 mm = uint256(pa.size) * idx / 1e18 * MMR_BPS / 10_000;
        return (uint256(int256(mm) - _equity(ETH_PERP, idx)) / 1e18 + 2) * 1e18;
    }

    function _addMargin(bytes32 id, uint256 amount) internal {
        fundAndDeposit(alice, amount);
        vm.prank(alice);
        clearingHouse.addMargin(id, amount);
    }

    function _recoverA() internal {
        setOraclePrice(INITIAL_ETH_PRICE);
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
    }

    function _resetCounters() internal {
        seizedToA = 0;
        seizedToKeeper = 0;
        vm.getRecordedLogs();
    }

}

contract Round33Finding1dRoomOrderTest is Round33Finding1dBase {
    /// @dev Inverted reproduction: curing A while B is under water, then rescuing B, keeps A's share
    ///      owed instead of forgiving it, and the next episode end collects it in full; the protocol
    ///      receives what the reverse order pays, and alice keeps nothing more.
    function test_CuringAWhileBUnderwaterKeepsOwedShare() public {
        uint256 snap = vm.snapshotState();

        // reference: rescue B, then cure A
        uint256 r0 = _routerHeld();
        _addMargin(MARKET_B, RESCUE_B);
        _addMargin(ETH_PERP, cureA);
        uint256 refRouted = _routerHeld() - r0;
        uint256 refBal = vault.balanceOf(alice, address(usdc));
        assertEq(refRouted, owed, "reference did not pay");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "reference kept a share");
        vm.revertToState(snap);
        _resetCounters();

        // cure A while B is under water: nothing is forgiven
        r0 = _routerHeld();
        _addMargin(ETH_PERP, cureA);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "A not cured");
        uint256 paidAtCure = _routerHeld() - r0;
        assertEq(
            clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed - paidAtCure, "share forgiven at the cure"
        );
        _addMargin(MARKET_B, RESCUE_B);
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B not rescued");
        // the units still owed stay out of what alice can withdraw
        uint256 bal = vault.balanceOf(alice, address(usdc));
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        _drain();
        vm.prank(alice);
        vm.expectRevert();
        clearingHouse.withdraw(address(usdc), bal - reserved - (owed - paidAtCure) + 1e18);
        // (the reverted call's logs are not a payment)
        vm.getRecordedLogs();

        // anyone's settlement now collects the rest
        vm.prank(bob);
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "share still owed");
        assertEq(_routerHeld() - r0, refRouted, "order changed what the protocol received");
        assertEq(vault.balanceOf(alice, address(usdc)), refBal, "order changed alice's balance");
    }

    /// @dev Inverted reproduction: a third party settling A while B is under water collects nothing it
    ///      cannot, and forgives nothing; settled again after B's rescue the share is paid in full.
    function test_ThirdPartySettlementWhileBUnderwaterKeepsOwedShare() public {
        _recoverA();
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "A still liquidatable");
        uint256 snap = vm.snapshotState();

        // reference: alice rescues B, then anyone settles A
        _addMargin(MARKET_B, RESCUE_B);
        uint256 r0 = _routerHeld();
        vm.prank(bob);
        clearingHouse.settleFunding(ETH_PERP, alice);
        uint256 refRouted = _routerHeld() - r0;
        uint256 refBal = vault.balanceOf(alice, address(usdc));
        assertEq(refRouted, owed, "reference did not pay");
        vm.revertToState(snap);
        _resetCounters();

        // anyone settles A first, with B under water
        r0 = _routerHeld();
        vm.prank(bob);
        clearingHouse.settleFunding(ETH_PERP, alice);
        uint256 paidEarly = _routerHeld() - r0;
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed - paidEarly, "share forgiven");
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).liquidationPenaltyCharged, 0, "episode total kept");
        _addMargin(MARKET_B, RESCUE_B);
        vm.prank(bob);
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "share still owed");
        assertEq(_routerHeld() - r0, refRouted, "order changed what the protocol received");
        assertEq(vault.balanceOf(alice, address(usdc)), refBal, "order changed alice's balance");
    }

    function _pauseB() internal {
        vm.prank(admin);
        marketRegistry.pauseMarket(MARKET_B, true);
    }

    /// @dev A voluntary close of A is refused while B is liquidatable (no keeper race). With B's
    ///      market paused, so no keeper can liquidate B and the close is allowed, closing A while B's
    ///      unrealized loss holds back the room reverts instead of forgiving A's share; reducing A
    ///      stays open, and once B is rescued the close pays the share in full, exactly as in the
    ///      order that rescues B first.
    function test_VoluntaryCloseWhileSiblingUnderwaterDoesNotForgive() public {
        _recoverA();
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.HasLiquidatablePosition.selector);
        clearingHouse.closePosition(ETH_PERP, 6e18, 0, block.timestamp);
        _pauseB();
        uint256 snap = vm.snapshotState();

        // reference: rescue B, then reduce and close A
        _addMargin(MARKET_B, RESCUE_B);
        uint256 r0 = _routerHeld();
        vm.startPrank(alice);
        clearingHouse.closePosition(ETH_PERP, 2e18, 0, block.timestamp);
        clearingHouse.closePosition(ETH_PERP, 4e18, 0, block.timestamp);
        vm.stopPrank();
        uint256 refRouted = _routerHeld() - r0;
        uint256 refBal = vault.balanceOf(alice, address(usdc));
        assertGe(refRouted, owed, "reference did not pay");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "reference kept a share");
        vm.revertToState(snap);
        _resetCounters();

        // B under water: the close is refused and nothing changes
        r0 = _routerHeld();
        uint256 owedBefore = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.PenaltyShareNotCovered.selector);
        clearingHouse.closePosition(ETH_PERP, 6e18, 0, block.timestamp);
        vm.getRecordedLogs();
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owedBefore, "share changed");
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, int256(6e18), "A closed");
        // a reduction is never blocked by the share
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 2e18, 0, block.timestamp);
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owedBefore, "share changed");

        // rescuing B reopens the close, which then pays in full
        _addMargin(MARKET_B, RESCUE_B);
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 4e18, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A open");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "share kept after the close");
        assertEq(_routerHeld() - r0, refRouted, "order changed what the protocol received");
        assertEq(vault.balanceOf(alice, address(usdc)), refBal, "order changed alice's balance");
    }

    /// @dev A plain deposit also gives the room back: the close then pays the share in full.
    function test_DepositReopensTheClose() public {
        _recoverA();
        _pauseB();
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.PenaltyShareNotCovered.selector);
        clearingHouse.closePosition(ETH_PERP, 6e18, 0, block.timestamp);
        vm.getRecordedLogs();
        fundAndDeposit(alice, RESCUE_B);
        uint256 r0 = _routerHeld();
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 6e18, 0, block.timestamp);
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "share kept");
        assertGe(_routerHeld() - r0, owed, "share not paid");
    }
}

/// @dev Fuzzes the order of A's cure, B's rescue, A's index recovery and third-party settlements of
///      either market: once the final state is the same (both positions healthy, the same top-ups,
///      one last settlement by anyone), the protocol has received the same units and alice holds the
///      same balance, whatever the order.
contract Round33Finding1dOrderFuzzTest is Round33Finding1dBase {
    uint256 internal constant N_ACTIONS = 5;

    function _act(uint256 action, uint256 extra) internal {
        if (action == 0) {
            _addMargin(ETH_PERP, cureA);
        } else if (action == 1) {
            _addMargin(MARKET_B, RESCUE_B);
        } else if (action == 2) {
            vm.prank(bob);
            clearingHouse.settleFunding(ETH_PERP, alice);
        } else if (action == 3) {
            vm.prank(bob);
            clearingHouse.settleFunding(MARKET_B, alice);
        } else {
            // a plain deposit: free collateral, not margin
            if (extra != 0) fundAndDeposit(alice, extra);
        }
    }

    /// @dev Runs the actions in `order` (a permutation of 0..N_ACTIONS-1), then the same final steps.
    function _run(uint256[N_ACTIONS] memory order, uint256 extra, bool recover)
        internal
        returns (uint256 routed, uint256 bal)
    {
        uint256 r0 = _routerHeld();
        for (uint256 i = 0; i < N_ACTIONS; i++) {
            _act(order[i], extra);
        }
        if (recover) _recoverA();
        // the same last steps in every order: anyone's settlement, then the owner's top-up of A
        vm.prank(bob);
        clearingHouse.settleFunding(ETH_PERP, alice);
        _addMargin(ETH_PERP, 1e18);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "A liquidatable");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B liquidatable");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "share still owed");
        routed = _routerHeld() - r0;
        bal = vault.balanceOf(alice, address(usdc));
    }

    function testFuzz_ProtocolReceiptIndependentOfOrder(uint256 seed, uint256 extra, bool recover) public {
        extra = bound(extra, 0, 200e18);
        uint256 snap = vm.snapshotState();
        uint256[N_ACTIONS] memory ref = [uint256(1), 4, 0, 2, 3];
        (uint256 refRouted, uint256 refBal) = _run(ref, extra, recover);
        assertEq(refRouted, owed, "reference did not pay the share");
        vm.revertToState(snap);
        _resetCounters();

        uint256[N_ACTIONS] memory order = [uint256(0), 1, 2, 3, 4];
        for (uint256 i = N_ACTIONS - 1; i > 0; i--) {
            uint256 j = uint256(keccak256(abi.encode(seed, i))) % (i + 1);
            (order[i], order[j]) = (order[j], order[i]);
        }
        (uint256 routed, uint256 bal) = _run(order, extra, recover);
        assertEq(routed, refRouted, "order changed what the protocol received");
        assertEq(bal, refBal, "order changed alice's balance");
    }
}
