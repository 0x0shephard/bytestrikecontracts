// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Round38Finding1OwedTest} from "./AuditFixesPart2Round38_1.t.sol";
import {BaseTest} from "./BaseTest.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";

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

/// @notice Point 15 follow-up: wipeOutQuote needs the book's balances worth less than 1 USD as well
///         as less than one whole token, so a solvent book of a token worth more is never wiped out.
contract Round38Finding1bWipeOutTest is BaseTest {
    function test_WipeOutQuoteRefusesBookWorthADollar() public {
        fundAndDeposit(alice, 1_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        uint256 cut = vault.totalBalances(address(usdc)) - 0.5e18;
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), cut);
        assertFalse(vault.wipedOut(address(usdc)));
        assertLt(vault.totalBalances(address(usdc)), 1e18);

        // Half a token of a token worth 1,000 USD: a solvent book, not dust.
        oracle.setSymbolPrice("USDC", 1_000e18);
        vm.prank(admin);
        vm.expectRevert(ClearingHouse.NotInsolventDust.selector);
        clearingHouse.wipeOutQuote(address(usdc));

        // At 1 USD a token the same half token is dust.
        oracle.setSymbolPrice("USDC", 1e18);
        vm.prank(admin);
        clearingHouse.wipeOutQuote(address(usdc));
        assertTrue(vault.wipedOut(address(usdc)));
    }
}
