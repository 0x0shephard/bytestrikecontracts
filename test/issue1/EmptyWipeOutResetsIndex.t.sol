// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";

// A shortfall that reaches an empty ledger (no current or stale shares) is a wipe-out with nothing to
// void. It also restarts the share index at RAY, so after a past partial socialization the deposits
// admitted once the admin reopens are credited at par, with no sub-RAY rounding.
contract EmptyWipeOutResetsIndexTest is BaseTest {
    function _ch() internal {
        vm.prank(address(clearingHouse));
    }

    function test_EmptyLedgerWipeOutResetsIndexToRay() public {
        address a = makeAddr("a");
        address b = makeAddr("b");

        // A partial socialization leaves the index below RAY
        _ch();
        vault.settlePnL(a, address(usdc), int256(3_000e18 + 7));
        _ch();
        vault.socializeLoss(address(usdc), 1_000e18 + 3);
        assertLt(vault.lossIndex(address(usdc)), 1e27, "index not cut");

        // The holder leaves: the ledger is empty
        uint256 bal = vault.balanceOf(a, address(usdc));
        _ch();
        vault.settlePnL(a, address(usdc), -int256(bal));
        assertEq(vault.totalBalances(address(usdc)), 0, "ledger not empty");

        // A shortfall on the empty ledger wipes out, pauses, and restarts the index
        _ch();
        assertEq(vault.socializeLoss(address(usdc), 5e18), 0, "removed from an empty ledger");
        assertTrue(vault.wipedOut(address(usdc)), "not wiped out");
        assertTrue(vault.isDepositPaused(address(usdc)), "deposits not paused");
        assertEq(vault.lossIndex(address(usdc)), 1e27, "index not reset to RAY");

        // After the reopen, an odd deposit is credited exactly
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        uint256 amt = 1_234e18 + 1;
        fundAndDeposit(b, amt);
        assertEq(vault.balanceOf(b, address(usdc)), amt, "deposit not credited at par");
        assertEq(vault.totalBalances(address(usdc)), amt, "liability not exact");
    }
}
