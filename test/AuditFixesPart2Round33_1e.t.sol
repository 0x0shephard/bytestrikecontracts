// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Round33Finding1bBase} from "./AuditFixesPart2Round33_1b.t.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";

/// @dev A voluntary full close beside another open position on the quote token collects its owed
///      protocol share in full or reverts (PenaltyShareNotCovered); it never forgives part of it
///      because of a moment the owner picks: a quote price below par, a haircut raise, a socialized
///      cut, a paused liquidatable sibling or a sibling's index outage. Only the account's last
///      position on the quote token forgives, and only what the whole balance does not hold.
abstract contract Round33Finding1eBase is Round33Finding1bBase {
    uint256 internal owed;

    function setUp() public virtual override {
        super.setUp();
        _addMarketB(false);
    }

    /// @dev Alice holds A (10 ETH long) and B (50 ETH long) with 60 USDC of free collateral; A is
    ///      partly liquidated and owes its protocol share.
    function _build() internal returns (uint256 owedUnits) {
        fundAndDeposit(alice, 14_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 50e18, 0, block.timestamp);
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
    }

    function _pauseB(bool on) internal {
        vm.prank(admin);
        marketRegistry.pauseMarket(MARKET_B, on);
    }

    function _setHaircut(uint256 bps) internal {
        vm.startPrank(admin);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = uint16(bps);
        vault.setCollateralParams(address(usdc), cfg);
        vm.stopPrank();
    }

    function _socialize(uint256 bps) internal {
        if (bps == 0) return;
        uint256 total = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), total * bps / 10_000);
    }

    /// @dev No trade fee on either market, so what A's fee router receives from alice is the share.
    function _noFees() internal {
        vm.startPrank(admin);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(ETH_PERP, 0, address(feeRouter), address(insuranceFund));
        marketRegistry.setMarketParams(MARKET_B, 0, address(feeRouter), address(insuranceFund));
        vm.stopPrank();
    }

    /// @dev B's index at the last step at which B is still healthy.
    function _bEdge() internal returns (uint256 pB) {
        uint256 snap = vm.snapshotState();
        pB = INITIAL_ETH_PRICE;
        while (true) {
            oracleB.setPrice(pB - 1e18);
            if (clearingHouse.isLiquidatable(alice, MARKET_B)) break;
            pB -= 1e18;
        }
        vm.revertToState(snap);
    }

    /// @dev A's index raised to the first step at which A is healthy.
    function _aToEdge() internal {
        uint256 pA = oracle.getPrice();
        while (clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            pA += 1e18;
            setOraclePrice(pA);
        }
        _moveMarkTo(vamm, ETH_PERP, pA);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "A liquidatable");
    }

    /// @dev B 15 below its maintenance edge (liquidatable) on a paused market, so A's close is
    ///      allowed; A at its own edge.
    function _bUnderwaterPaused() internal {
        uint256 pB = _bEdge() - 15e18;
        oracleB.setPrice(pB);
        _moveMarkTo(vammB, MARKET_B, pB);
        _pauseB(true);
        _aToEdge();
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B healthy");
    }

    /// @dev Tries to close A in full; returns the revert selector (0 on success).
    function _tryCloseA() internal returns (bytes4 err) {
        uint128 size = uint128(uint256(clearingHouse.getPosition(alice, ETH_PERP).size));
        vm.prank(alice);
        try clearingHouse.closePosition(ETH_PERP, size, 0, block.timestamp) {
            return bytes4(0);
        } catch (bytes memory e) {
            return bytes4(e);
        }
    }

    function _closeA() internal {
        assertEq(_tryCloseA(), bytes4(0), "close of A reverted");
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A open");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "share kept");
    }

    function _rescueB() internal {
        fundAndDeposit(alice, 3_500e18);
        vm.prank(alice);
        clearingHouse.addMargin(MARKET_B, 2_000e18);
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B not rescued");
    }

    /// @dev Same final state in every order: quote at par, no haircut, B readable, unpaused at
    ///      2,000 and closed. Returns alice's whole balance.
    function _finish() internal returns (uint256) {
        vm.clearMockedCalls();
        oracle.setSymbolPrice("USDC", 1e18);
        _setHaircut(0);
        if (marketRegistry.isPaused(MARKET_B)) _pauseB(false);
        oracleB.setPrice(INITIAL_ETH_PRICE);
        _moveMarkTo(vammB, MARKET_B, INITIAL_ETH_PRICE);
        uint128 sizeB = uint128(uint256(clearingHouse.getPosition(alice, MARKET_B).size));
        vm.prank(alice);
        clearingHouse.closePosition(MARKET_B, sizeB, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, MARKET_B).size, 0, "B open");
        return vault.balanceOf(alice, address(usdc));
    }

    function _resetCounters() internal {}
}

/// @dev The review's reproduction inverted, and its haircut and socialized-cut variants: beside a
///      paused liquidatable sibling, the close of A does not pass with part of the share collected;
///      it reverts, and after B's rescue pays the share in full, exactly as rescuing B first.
contract Round33Finding1eCloseTest is Round33Finding1eBase {
    function setUp() public override {
        super.setUp();
        owed = _build();
    }

    /// @dev Runs the reference order (condition, rescue B, close A) and the attack order (condition,
    ///      close A, rescue B, close A if still open) from the same state; both must give the same
    ///      receipt and balance, and the attack close must not pass with less than the share.
    function _compare(function() internal condition) internal {
        uint256 snap = vm.snapshotState();

        condition();
        _bUnderwaterPaused();
        uint256 r0 = _heldA();
        _rescueB();
        _closeA();
        uint256 refClose = _heldA() - r0;
        assertGe(refClose, owed, "ref did not pay the share");
        uint256 refFinal = _finish();
        uint256 refTotal = _heldA() - r0;
        vm.revertToState(snap);
        _resetCounters();

        condition();
        _bUnderwaterPaused();
        r0 = _heldA();
        bytes4 err = _tryCloseA();
        assertEq(err, ClearingHouse.PenaltyShareNotCovered.selector, "close beside B passed");
        assertEq(_heldA(), r0, "the reverted close collected");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "share changed");
        _rescueB();
        _closeA();
        assertGe(_heldA() - r0, owed, "attack close did not pay the share");
        uint256 atkFinal = _finish();
        uint256 atkTotal = _heldA() - r0;

        assertEq(atkTotal, refTotal, "protocol receipt depends on the order");
        assertEq(atkFinal, refFinal, "alice's balance depends on the order");
    }

    function _dip() internal {
        oracle.setSymbolPrice("USDC", 0.97e18);
    }

    function _haircut() internal {
        _setHaircut(300);
    }

    function _cut() internal {
        _socialize(300);
    }

    /// @dev The review's case: USDC at 0.97.
    function test_QuoteDipCloseBesidePausedSiblingRevertsInsteadOfForgiving() public {
        _compare(_dip);
    }

    /// @dev The same with a 3% haircut raise at par.
    function test_HaircutRaiseCloseBesidePausedSiblingRevertsInsteadOfForgiving() public {
        _compare(_haircut);
    }

    /// @dev The same after a 3% socialized cut of every balance.
    function test_SocializedCutCloseBesidePausedSiblingRevertsInsteadOfForgiving() public {
        _compare(_cut);
    }

    /// @dev Beside the paused liquidatable sibling, reductions of A to any nonzero size, deposits and
    ///      a top-up of the sibling stay open while the full close reverts; a liquidation of A is not blocked either.
    function test_RiskReductionNeverTrapped() public {
        _dip();
        _bUnderwaterPaused();
        assertEq(_tryCloseA(), ClearingHouse.PenaltyShareNotCovered.selector, "close passed");
        uint256 size = uint256(clearingHouse.getPosition(alice, ETH_PERP).size);
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, uint128(size - 1), 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 1, "reduction to 1 wei failed");
        // a deposit, and a top-up of the liquidatable sibling (a healthy position cannot take margin
        // beside a liquidatable one, independently of the share)
        fundAndDeposit(alice, 500e18);
        vm.prank(alice);
        clearingHouse.addMargin(MARKET_B, 1e18);
        // A becomes liquidatable: the keeper closes it, the close is never blocked
        setOraclePrice(1_000e18);
        _moveMarkTo(vamm, ETH_PERP, 1_000e18);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "A healthy");
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 1, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A open");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "share kept");
    }
}

/// @dev A min-size sibling whose index goes stale (the escape: close during the lapse) no longer
///      forgives: the close reverts during the outage, the position can still be reduced, and once
///      the sibling's index is readable the close pays the share in full.
contract Round33Finding1eOutageTest is Round33Finding1eBase {
    function setUp() public override {
        super.setUp();
        _noFees();
        // A owes a share; B is a healthy minimum-size sibling
        // (liquidated and cured during an earlier lapse of B's index, so the share is still owed)
        _setup(1e18, INITIAL_ETH_PRICE);
        _staleB();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 5e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(owed, 0, "no owed share");
        fundAndDeposit(alice, 5_000e18);
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, 5_000e18);
        vm.clearMockedCalls();
        _moveMarkTo(vamm, ETH_PERP, oracle.getPrice());
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "share not owed");
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "A liquidatable");
    }

    function test_StaleSiblingCloseRevertsReducesAndPaysAfter() public {
        // the pre-trade settlement cannot end A's episode during the outage, so the share is still
        // owed at the close
        _staleB();
        uint256 r0 = _heldA();
        assertEq(_tryCloseA(), ClearingHouse.PenaltyShareNotCovered.selector, "close during outage passed");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "share changed");

        // reduction to dust works during the outage
        uint256 size = uint256(clearingHouse.getPosition(alice, ETH_PERP).size);
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, uint128(size - 1e9), 0, block.timestamp);
        assertEq(uint256(clearingHouse.getPosition(alice, ETH_PERP).size), 1e9, "reduction failed");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "share forgiven by reduction");
        assertEq(_heldA(), r0, "share collected during the outage");
        // deposits and top-ups too
        fundAndDeposit(alice, 1e18);
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, 1e18);

        // B's index is back: the close pays the share in full
        vm.clearMockedCalls();
        _closeA();
        assertEq(_heldA() - r0, owed, "share not paid in full");
    }

    /// @dev With B closed first, A is the account's last position: its close pays the share from the
    ///      whole balance, whatever B's oracle does afterwards.
    function test_LastPositionClosePaysFromWholeBalance() public {
        uint128 sizeB = uint128(uint256(clearingHouse.getPosition(alice, MARKET_B).size));
        vm.prank(alice);
        clearingHouse.closePosition(MARKET_B, sizeB, 0, block.timestamp);
        _staleB();
        oracle.setSymbolPrice("USDC", 0.9e18);
        uint256 r0 = _heldA();
        _closeA();
        assertEq(_heldA() - r0, owed, "last close did not pay the share");
    }
}

/// @dev Order independence over the conditions the owner can wait for: a quote dip, a haircut raise,
///      a socialized cut, a paused liquidatable sibling and a sibling's index outage. Closing A at
///      that moment and then normalizing, or normalizing and then closing A, gives the protocol the
///      same receipt (the whole share, no trade fees) and alice the same final balance.
contract Round33Finding1eOrderFuzzTest is Round33Finding1eBase {
    function setUp() public override {
        super.setUp();
        _noFees();
        owed = _build();
    }

    function _condition(uint256 px, uint256 haircut, bool bDeep, bool outage) internal {
        oracle.setSymbolPrice("USDC", px);
        _setHaircut(haircut);
        if (bDeep) {
            uint256 pB = _bEdge() - 15e18;
            oracleB.setPrice(pB);
            _moveMarkTo(vammB, MARKET_B, pB);
            _pauseB(true);
        }
        if (outage) _staleB();
    }

    function testFuzz_ShareReceiptIndependentOfCloseMoment(
        uint256 px,
        uint256 haircut,
        uint256 cutBps,
        bool bDeep,
        bool outage,
        bool aEdge
    ) public {
        px = bound(px, 0.9e18, 1e18);
        haircut = bound(haircut, 0, 500);
        cutBps = bound(cutBps, 0, 300);
        // a common socialized cut and A's starting health
        _socialize(cutBps);
        if (aEdge) _aToEdge();
        else {
            setOraclePrice(INITIAL_ETH_PRICE);
            _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
        }
        uint256 snap = vm.snapshotState();

        // reference: condition, normalize, close A, close B
        _condition(px, haircut, bDeep, outage);
        uint256 r0 = _heldA();
        vm.clearMockedCalls();
        oracle.setSymbolPrice("USDC", 1e18);
        _setHaircut(0);
        if (bDeep) {
            _pauseB(false);
            _rescueB();
        }
        _closeA();
        uint256 refFinal = _finish();
        uint256 refTotal = _heldA() - r0;
        vm.revertToState(snap);
        _resetCounters();

        // candidate: condition, close A at that moment, normalize, close A if still open, close B
        _condition(px, haircut, bDeep, outage);
        r0 = _heldA();
        bytes4 err = _tryCloseA();
        if (err == bytes4(0)) {
            // closed at the moment: the whole share was collected (a cut may round one unit)
            assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "share kept");
            assertApproxEqAbs(_heldA() - r0, owed, cutBps == 0 ? 0 : 3, "close forgave part of the share");
        } else {
            assertTrue(
                err == ClearingHouse.PenaltyShareNotCovered.selector
                    || err == ClearingHouse.PositionLiquidatable.selector
                    || err == ClearingHouse.HasLiquidatablePosition.selector,
                "unexpected revert"
            );
            assertEq(_heldA(), r0, "reverted close collected");
        }
        vm.clearMockedCalls();
        oracle.setSymbolPrice("USDC", 1e18);
        _setHaircut(0);
        if (bDeep) {
            _pauseB(false);
            _rescueB();
        }
        if (clearingHouse.getPosition(alice, ETH_PERP).size != 0) _closeA();
        uint256 candFinal = _finish();
        uint256 candTotal = _heldA() - r0;

        uint256 tol = cutBps == 0 ? 0 : 4;
        assertApproxEqAbs(candTotal, refTotal, tol, "protocol receipt depends on the close moment");
        assertApproxEqAbs(candFinal, refFinal, tol, "alice's balance depends on the close moment");
        assertApproxEqAbs(refTotal, owed, tol, "reference did not pay the share");
    }
}
