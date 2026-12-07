// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Round20SettlementHardening} from "./AuditFixesPart2Round20_1.t.sol";

/// @notice Finding 1, round 24: a keeper's liquidation of a debtor's position settles it at the index
///         only when the pool would not leave the account more. The pool's side of that comparison
///         is charged the penalty the liquidation would actually charge, which the market's
///         penaltyCap can make much smaller than the configured rate: with a small cap a pool fill a
///         little over the index is the better exit and the keeper's call takes it.
abstract contract Round24PenaltyCapBranch is Round20SettlementHardening {
    uint256 internal constant SMALL_CAP = 1e18;

    function _setCap(uint256 penaltyBps, uint256 cap) internal {
        vm.prank(admin);
        clearingHouse.setRiskParams(MARKET_B, IMR_BPS, MMR_BPS, penaltyBps, cap, 0, 0);
    }

    // what the pool's fill of the whole position pays over its value at the index (a short: costs
    // under it), in value
    function _poolOverIndex() internal view returns (int256) {
        (uint256 x, uint256 y) = vammB.getReserves();
        uint256 s = _sizeB();
        uint256 atIndex = s * _indexB() / 1e18;
        if (_aliceLong()) return int256(y * s / (x + s)) - int256(atIndex);
        return int256(atIndex) - int256(y * s / (x - s));
    }

    // the smallest premium at which the pool's whole fill pays more than SMALL_CAP over the index,
    // but less than the configured penalty would charge on it
    function _premiumBetweenCapAndRate() internal returns (uint256 chosen) {
        uint256 nominal = _sizeB() * _indexB() / 1e18 * PENALTY_BPS / 10_000;
        for (uint256 bps = 200; bps <= 2_500 && chosen == 0; bps += 25) {
            uint256 snap = vm.snapshotState();
            _tradeMarkTo(arb, MARKET_B, _markOff(int256(bps)));
            int256 over = _poolOverIndex();
            if (over > int256(SMALL_CAP) * 2 && over < int256(nominal)) chosen = bps;
            vm.revertToState(snap);
        }
        assertGt(chosen, 0, "no premium between the cap and the rate");
    }

    function _liquidatableAtAPremiumOverTheCap() internal returns (uint256 premium) {
        _pastTheGrace(250e18, 2_500);
        premium = _premiumBetweenCapAndRate();
        _tradeMarkTo(arb, MARKET_B, _markOff(int256(premium)));
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B not liquidatable");
    }

    // The reviewer's case: a 1 USDC cap, and the pool's whole fill several USDC over the index but
    // under what the uncapped rate would charge. The keeper's call liquidates on the pool, the
    // whole position, and the backstop receives nothing.
    function test_KeeperComparesThePenaltyTheCapLeaves() public {
        _setCap(PENALTY_BPS, SMALL_CAP);
        _liquidatableAtAPremiumOverTheCap();
        assertGt(_poolOverIndex(), int256(SMALL_CAP), "pool pays no more than the cap over the index");
        uint256 backstopBefore = _absSize(backstop);
        bool onPool = _keeperCall(uint128(_sizeB()), 0);
        assertTrue(onPool, "keeper settled at the index");
        assertEq(_absSize(backstop), backstopBefore, "backstop received the position");
        assertEq(_sizeB(), 0, "position not liquidated whole");
    }

    // The same state with the cap high enough not to bind: the configured penalty outweighs the
    // pool's premium and the call settles at the index, as before. The cap alone flips the branch.
    function test_AnUnusedCapLeavesTheIndexBranch() public {
        _setCap(PENALTY_BPS, SMALL_CAP);
        _liquidatableAtAPremiumOverTheCap();
        _setCap(PENALTY_BPS, PENALTY_CAP);
        uint256 backstopBefore = _absSize(backstop);
        bool onPool = _keeperCall(uint128(_sizeB()), 0);
        assertFalse(onPool, "keeper traded on the pool");
        assertGt(_absSize(backstop), backstopBefore, "backstop received nothing");
    }

    // With no penalty at all the pool is the better exit at any premium the fill keeps.
    function test_NoPenaltyMeansThePoolAtAnyPremium() public {
        _setCap(PENALTY_BPS, SMALL_CAP);
        _liquidatableAtAPremiumOverTheCap();
        _setCap(0, SMALL_CAP);
        uint256 backstopBefore = _absSize(backstop);
        assertTrue(_keeperCall(uint128(_sizeB()), 0), "keeper settled at the index");
        assertEq(_absSize(backstop), backstopBefore, "backstop received the position");
    }

    // A keeper that quoted the pool (a nonzero limit) is not refused with PoolExpected in that state.
    function test_KeeperWithALimitIsNotRefusedUnderASmallCap() public {
        _setCap(PENALTY_BPS, SMALL_CAP);
        _liquidatableAtAPremiumOverTheCap();
        uint256 s = _sizeB();
        // a limit that binds the branch but not the fill: a minimum of one unit out for a long, a
        // maximum far over the fill's cost for a short
        uint256 limit = _aliceLong() ? 1 : 1e30;
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_B, uint128(s), limit);
        assertEq(_sizeB(), 0, "position not liquidated");
    }
}

contract AuditFixesPart2Round24_1LongTest is Round24PenaltyCapBranch {}

contract AuditFixesPart2Round24_1ShortTest is Round24PenaltyCapBranch {
    function _aliceLong() internal pure override returns (bool) {
        return false;
    }

    function _aliceDeposit() internal pure override returns (uint256) {
        return 720e6;
    }
}
