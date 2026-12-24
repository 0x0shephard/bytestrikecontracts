// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Round38Finding1OwedTest} from "./AuditFixesPart2Round38_1.t.sol";

/// @notice Point 6 follow-up: owed penalty share units are voided only by a wipe-out. An epoch the
///         vault starts without one (a socialization that takes the index below MIN_INDEX, whose
///         balances carry over) leaves them owed, and the settled-margin view reads them as the
///         settlement leaves them.
contract Round38Finding1bEpochTest is Round38Finding1OwedTest {
    function _total() internal view returns (uint256) {
        return vault.totalBalances(address(usdc));
    }

    /// @dev Leaves the index just above MIN_INDEX (1e18) without a wipe-out, then books an owed share
    ///      for Alice on fresh deposits.
    function _owedNearMinIndex() internal returns (uint256 owed) {
        uint256 t = _total();
        vm.prank(address(ch));
        vault.socializeLoss(address(usdc), t - 1010);
        assertFalse(vault.wipedOut(address(usdc)));
        assertEq(vault.lossEpoch(address(usdc)), 0);
        _deposit(bob, 1_000_000e6);
        owed = _setupPositionsAndOwedPenalty();
    }

    function test_EpochWithoutWipeOutKeepsOwedShare() public {
        uint256 owed = _owedNearMinIndex();
        uint256 epoch0 = vault.lossEpoch(address(usdc));
        // A 2% cut crosses MIN_INDEX: a new epoch, every balance carried over.
        uint256 cut = _total() / 50;
        vm.prank(address(ch));
        vault.socializeLoss(address(usdc), cut);
        assertFalse(vault.wipedOut(address(usdc)));
        assertEq(vault.lossEpoch(address(usdc)), epoch0 + 1);

        bool viewBefore = ch.isLiquidatable(alice, MARKET_A);
        ch.settleFunding(MARKET_A, alice);
        assertEq(ch.liquidationPenaltyOwedUnits(alice, MARKET_B), owed, "owed share voided");
        assertEq(ch.isLiquidatable(alice, MARKET_A), viewBefore, "view and settlement disagree");

        // A later wipe-out still voids it.
        vm.prank(address(ch));
        vault.socializeLoss(address(usdc), type(uint256).max);
        assertTrue(vault.wipedOut(address(usdc)));
        ch.settleFunding(MARKET_A, alice);
        assertEq(ch.liquidationPenaltyOwedUnits(alice, MARKET_B), 0, "stale owed units kept");
    }

    /// @dev Across several epochs, one of them a wipe-out, the units are void.
    function test_WipeOutBehindLaterEpochVoidsOwedShare() public {
        _owedNearMinIndex();
        vm.prank(address(ch));
        vault.socializeLoss(address(usdc), type(uint256).max);
        assertTrue(vault.wipedOut(address(usdc)));
        ch.settleFunding(MARKET_A, alice);
        assertEq(ch.liquidationPenaltyOwedUnits(alice, MARKET_B), 0, "stale owed units kept");
    }
}
