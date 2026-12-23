// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {vAMM} from "../src/vAMM.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";

/// @dev An owed protocol penalty share is held in token units only, and every reservation values the
///      balance without those units, as the balance is valued (haircut and par cap included), so it
///      reserves exactly what the units are worth at the live quote price: never the value they had
///      when booked.
contract Round33Finding4Test is BaseTest {
    uint256 internal constant DEPEGGED_QUOTE_PRICE = 0.9e18;
    address internal arb;

    function setUp() public override {
        super.setUp();
        arb = makeAddr("arb");
        fundAndDeposit(arb, 10_000_000e18);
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

    function _protocolHeld() internal view returns (uint256) {
        return vault.balanceOf(address(feeRouter), address(usdc)) + usdc.balanceOf(address(feeRouter))
            + usdc.balanceOf(address(insuranceFund)) + usdc.balanceOf(treasury);
    }

    /// @dev The value the balance checks give `units` (ClearingHouseLogicBase._quoteValueX18): the
    ///      vault's haircut value with the price capped at par.
    function _value(uint256 units) internal view returns (uint256) {
        uint256 v = vault.getTokenValueX18(address(usdc), units);
        uint256 par = units * (10_000 - vault.getConfig(address(usdc)).haircutBps) / 10_000;
        return v < par ? v : par;
    }

    /// @dev On a snapshot: with the index at `indexPrice` and ample extra collateral, whether adding
    ///      `amount` of margin cures the position.
    function _cures(uint256 indexPrice, uint256 amount) internal returns (bool cured) {
        uint256 snap = vm.snapshotState();
        setOraclePrice(indexPrice);
        fundAndDeposit(alice, 1_000_000e18);
        vm.prank(alice);
        try clearingHouse.addMargin(ETH_PERP, amount) {
            cured = !clearingHouse.isLiquidatable(alice, ETH_PERP);
        } catch {}
        vm.revertToState(snap);
    }

    /// @dev Alice's long becomes liquidatable and a keeper closes half of it at a par quote price,
    ///      leaving it liquidatable with an owed share. Returns the owed units and the index.
    function _partlyLiquidated() internal returns (uint256 owed, uint256 p) {
        fundAndDeposit(alice, 3_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
        p = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            p -= 10e18;
            setOraclePrice(p);
        }
        _moveMarkTo(vamm, ETH_PERP, p);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 5e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertTrue(clearingHouse.getPosition(alice, ETH_PERP).size != 0, "position closed");
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "position cured by the liquidation");
        owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(owed, 0, "no owed share");
    }

    /// @dev The review's case: after the quote falls to 0.9, the top-up that cures the position while
    ///      leaving the live value of every owed unit free is accepted, the position is not
    ///      liquidated, and the episode end collects exactly the owed units.
    function test_CuringTopUpAllowedAfterQuoteFall() public {
        (uint256 owed, uint256 p) = _partlyLiquidated();
        oracle.setSymbolPrice("USDC", DEPEGGED_QUOTE_PRICE);

        uint256 balance = vault.balanceOf(alice, address(usdc));
        uint256 reserved = clearingHouse.getPosition(alice, ETH_PERP).margin; // her only position
        uint256 freeValue = _value(balance) - reserved;
        // What a reservation at the booked value would have allowed, and what the review asks for:
        // the free value less the live value of the owed units
        uint256 bookedAllowed = freeValue - owed;
        uint256 neededFree = freeValue - _value(owed);
        // What is allowed now: the balance without the owed units, valued as the balance, above the
        // reserved margin. It equals neededFree up to the valuation's floor (one wei).
        uint256 allowed = _value(balance - owed) - reserved;
        assertLe(allowed, neededFree, "owed units under-reserved");
        assertGe(allowed + 1, neededFree, "owed units over-reserved");
        assertGt(allowed, bookedAllowed, "no change from the booked value");

        // An index at which the cure needs more than the booked-value allowance but less than allowed
        uint256 target = bookedAllowed + (allowed - bookedAllowed) / 2;
        uint256 hi = p;
        uint256 lo = p / 4;
        assertTrue(_cures(hi, target) && !_cures(lo, target), "search bounds");
        while (hi - lo > 1e15) {
            uint256 mid = (lo + hi) / 2;
            if (_cures(mid, target)) hi = mid;
            else lo = mid;
        }
        setOraclePrice(hi);
        _moveMarkTo(vamm, ETH_PERP, hi);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "already cured");

        // one wei more than allowed is refused: the owed units stay backed
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.InsufficientQuoteBalance.selector);
        clearingHouse.addMargin(ETH_PERP, allowed + 1);
        vm.revertToState(snap);

        // the allowed top-up cures the position, and its episode end collects exactly the owed units
        uint256 heldBefore = _protocolHeld();
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, allowed);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "allowed top-up did not cure");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "episode not ended");
        assertEq(_protocolHeld() - heldBefore, owed, "protocol not paid exactly its units");
        vm.prank(liquidator);
        vm.expectRevert();
        clearingHouse.liquidate(alice, ETH_PERP, 1e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
    }

    /// @dev Funding debits leave exactly the owed units' live worth in the balance too: a debit the
    ///      balance without the owed units can pay is paid, not turned into funding debt.
    function test_FundingDebitSpendsAllButTheOwedUnits() public {
        (uint256 owed,) = _partlyLiquidated();
        oracle.setSymbolPrice("USDC", DEPEGGED_QUOTE_PRICE);
        uint256 balance = vault.balanceOf(alice, address(usdc));
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        // the balance without the owed units covers the reserved margin with room to spare
        assertGt(_value(balance - owed), reserved, "nothing free beyond the owed units");
        // the replayed settlement and the health check agree, and the owed units stay in the balance
        // through any funding the account pays
        skip(1 hours);
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertGe(vault.balanceOf(alice, address(usdc)), owed, "funding spent the owed units");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "owed units changed");
    }

    /// @dev Over quote prices on both sides of par and haircuts, the most addMargin allows is exactly
    ///      the balance without the owed units, valued as the balance, above the reserved margin:
    ///      one wei more is refused, the margins then stay backed without the owed units, and the
    ///      episode end collects exactly those units.
    function testFuzz_OwedUnitsReservedAtTheirLiveWorth(uint256 quotePx, uint256 haircut) public {
        quotePx = bound(quotePx, 0.5e18, 1.2e18);
        haircut = bound(haircut, 0, 500);
        (uint256 owed, uint256 p) = _partlyLiquidated();
        vm.startPrank(admin);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = uint16(haircut);
        vault.setCollateralParams(address(usdc), cfg);
        vm.stopPrank();
        oracle.setSymbolPrice("USDC", quotePx);

        uint256 balance = vault.balanceOf(alice, address(usdc));
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        uint256 net = _value(balance - owed);
        vm.assume(net > reserved + 1);
        uint256 allowed = net - reserved;

        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.InsufficientQuoteBalance.selector);
        clearingHouse.addMargin(ETH_PERP, allowed + 1);
        vm.revertToState(snap);

        uint256 heldBefore = _protocolHeld();
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, allowed);
        uint256 left = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        // never under-reserved: without the units still owed, the balance backs every margin
        assertGe(
            _value(vault.balanceOf(alice, address(usdc)) - left),
            clearingHouse._totalReservedMargin(alice),
            "margins unbacked without the owed units"
        );

        // the position recovers: the episode end collects exactly the owed units
        if (left != 0) {
            setOraclePrice(p + 200e18);
            clearingHouse.settleFunding(ETH_PERP, alice);
        }
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "episode not ended");
        assertEq(_protocolHeld() - heldBefore, owed, "protocol not paid exactly its units");
    }
}
