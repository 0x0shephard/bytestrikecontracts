// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Round20SettlementHardening} from "./AuditFixesPart2Round20_1.t.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";

/// @notice Finding 1, round 25: a keeper's liquidation of a debtor's position that the pool would pay
///         no more for than the index never sells it on the pool. When the settlement of the needed
///         part fails, for example because a second position of the account is liquidatable, the
///         whole position is moved at the index instead; if the backstop cannot take it, the call
///         reverts.
abstract contract Round25NoPoolFallback is Round20SettlementHardening {
    // alice in debt with B past the grace and its mark just under the index (the pool pays less),
    // and her C long under maintenance margin as well
    function _twoLiquidatable() internal {
        _openC(5e18, 60e6, 10_000);
        _pastTheGrace(1_000e18, 2_500);
        _tradeMarkTo(arbTwo, MARKET_B, _markOff(-1));
        CuOracleAdapter oracleC = CuOracleAdapter(marketRegistry.getMarket(MARKET_C).oracle);
        uint256 price = INDEX_C;
        // deep enough that what settling the needed part of B credits does not cure C
        for (uint256 i = 3; i < 60 && price > 70e18; i++) {
            price -= 1e18;
            vm.startPrank(admin);
            _commitReveal(oracleC.cuOracle(), MARKET_C, price, bytes32(i));
            vm.stopPrank();
        }
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_C), "C not liquidatable");
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B not liquidatable");
    }

    // what alice holds net of her debt, in units
    function _net() internal view returns (int256) {
        return int256(_balance(alice)) - int256(_debt());
    }

    // The reviewer's case. Without a usable backstop the keeper's call sells B on the pool; with
    // one, it moves B whole at the index, which leaves alice and the fund more, and pays the keeper
    // nothing. The second liquidatable position no longer sends B to the pool. C is then liquidated
    // on the pool as a position at a loss is, and the debt is collected from what B realized.
    function test_SecondLiquidatablePositionDoesNotSendTheDebtorToThePool() public {
        _twoLiquidatable();
        uint256 snap = vm.snapshotState();

        vm.prank(admin);
        clearingHouse.setBackstopAccount(address(0));
        assertTrue(_keeperCall(uint128(_sizeB()), 0), "no backstop: no trade on the pool");
        int256 onPool = _net();
        vm.revertToState(snap);

        uint256 size = _sizeB();
        uint256 keeperBefore = _keeperHolds();
        uint256 backstopBefore = _absSize(backstop);
        assertFalse(_keeperCall(uint128(size), 0), "traded on the pool");
        assertEq(_sizeB(), 0, "B not moved whole");
        assertEq(_absSize(backstop), backstopBefore + size, "backstop did not take B");
        assertEq(_keeperHolds(), keeperBefore, "keeper was paid");
        int256 atIndex = _net();
        emit log_named_int("pool: alice net of debt, units", onPool);
        emit log_named_int("index: alice net of debt, units", atIndex);
        assertGt(atIndex, onPool, "index left no more than the pool");

        uint256 debtBefore = _debt();
        if (clearingHouse.isLiquidatable(alice, MARKET_C)) {
            int256 c = clearingHouse.getPosition(alice, MARKET_C).size;
            vm.prank(liquidator);
            clearingHouse.liquidate(alice, MARKET_C, uint128(uint256(c > 0 ? c : -c)), 0);
        }
        clearingHouse.recoupLiquidationDebt(alice, address(usdc));
        assertLt(_debt(), debtBefore, "nothing collected once C is resolved");
    }

    // A partial call takes the same branch: the size the keeper passes does not choose the pool.
    function test_PartialCallAlsoMovesTheWholePosition() public {
        _twoLiquidatable();
        uint256 size = _sizeB();
        assertFalse(_keeperCall(uint128(size / 4), 0), "traded on the pool");
        assertEq(_sizeB(), 0, "B not moved whole");
    }

    // If the backstop's free collateral cannot carry the whole position either, the position is
    // liquidated on the pool as with no usable backstop: the liquidation is not held up while the
    // position's funding keeps accruing and the insurance fund keeps advancing it.
    function test_BackstopThatCannotTakeThePositionDoesNotHoldUpTheLiquidation() public {
        _twoLiquidatable();
        vm.startPrank(backstop);
        clearingHouse.withdraw(address(usdc), _balance(backstop));
        vm.stopPrank();
        uint256 size = _sizeB();
        assertTrue(_keeperCall(uint128(size), 0), "no trade on the pool");
        assertLt(_sizeB(), size, "position not liquidated");
        assertEq(_signedSize(backstop), 0, "backstop took the position");
    }

    function test_DebtorPastTheGraceWithAnEmptyBackstopIsLiquidated() public {
        _pastTheGrace(250e18, 500);
        vm.startPrank(backstop);
        clearingHouse.withdraw(address(usdc), _balance(backstop));
        vm.stopPrank();
        uint256 size = _sizeB();
        assertTrue(_keeperCall(uint128(size), 0), "no trade on the pool");
        assertLt(_sizeB(), size, "position not liquidated");
    }

    // A position partly liquidated on the pool at a loss has a penalty episode open, with the
    // protocol's share owed on it. The index comes back over its entry, still liquidatable, and the
    // keeper's call moves it whole at the index. The move ends the episode, so the owed share is
    // collected as a close would collect it, not left on a position that no longer exists.
    function test_WholeMoveEndsThePenaltyEpisode() public {
        _createDebtAt(1_000e18);
        uint256 entry = clearingHouse.getPosition(alice, MARKET_B).entryPriceX18;
        uint256 price;
        for (uint256 bps = 100; bps <= 6_000; bps += 100) {
            price = _aliceLong() ? RAISED_B * (10_000 - bps) / 10_000 : LOWERED_B * (10_000 + bps) / 10_000;
            vm.startPrank(admin);
            _commitReveal(cuB, ASSET_B, price, bytes32(10_000 + bps));
            vm.stopPrank();
            if (clearingHouse.isLiquidatable(alice, MARKET_B) && (_aliceLong() ? price < entry : price > entry)) break;
        }
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B not liquidatable");
        _tradeMarkTo(arbTwo, MARKET_B, price);
        uint128 part = uint128(_sizeB() / 10);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_B, part, 0);
        assertGt(clearingHouse.getPosition(alice, MARKET_B).liquidationPenaltyOwed, 0, "no owed share");

        bool found;
        for (uint256 k = 1; k <= 200 && !found; k++) {
            price = _aliceLong() ? entry * (10_000 + k) / 10_000 : entry * (10_000 - k) / 10_000;
            vm.startPrank(admin);
            _commitReveal(cuB, ASSET_B, price, bytes32(20_000 + k));
            vm.stopPrank();
            found = clearingHouse.isLiquidatable(alice, MARKET_B);
        }
        assertTrue(found, "no index with a profit at which B is liquidatable");
        _tradeMarkTo(arbTwo, MARKET_B, _aliceLong() ? price * 9_999 / 10_000 : price * 10_001 / 10_000);
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B not liquidatable");

        assertFalse(_keeperCall(uint128(_sizeB()), 0), "traded on the pool");
        assertEq(_sizeB(), 0, "B not moved whole");
        IClearingHouse.PositionView memory p = clearingHouse.getPosition(alice, MARKET_B);
        assertEq(p.liquidationPenaltyOwed, 0, "owed share left on the moved position");
        assertEq(p.liquidationPenaltyCharged, 0, "episode not ended");
    }
}

contract AuditFixesPart2Round25_1LongTest is Round25NoPoolFallback {}

contract AuditFixesPart2Round25_1ShortTest is Round25NoPoolFallback {
    function _aliceLong() internal pure override returns (bool) {
        return false;
    }

    function _aliceDeposit() internal pure override returns (uint256) {
        return 720e6;
    }
}
