// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";

/// @notice The vault liability derived from shares stays between the sum of balances and the
///         tokens backing it through random credits, debits, socializations and epochs (with and
///         without open interest, so dust wipe-outs inside socializeLoss are exercised). Only a
///         shortfall reaching socializeLoss wipes the ledger out; an ordinary debit never does.
contract VaultLedgerFuzzTest is BaseTest {
    address[5] internal us;
    uint256 internal backing; // credits - debits - removed: what the liability may never exceed

    function _ch() internal { vm.prank(address(clearingHouse)); }

    function _sumBal() internal view returns (uint256 s) {
        for (uint256 i; i < 5; i++) s += vault.balanceOf(us[i], address(usdc));
    }

    function _check(string memory where) internal view {
        uint256 L = vault.totalBalances(address(usdc));
        uint256 s = _sumBal();
        require(s <= L, string.concat("sum>L ", where));
        require(L <= backing, string.concat("L>backing ", where));
    }

    uint256 internal epochsSeen;
    function testFuzz_Ledger(uint256 seed) public {
        _ledger(seed);
    }

    /// @notice The same with open interest reported, so a cut that leaves dust is a wipe-out that
    ///         voids what is left, and the ledger bounds still hold.
    function testFuzz_LedgerWithOpenInterest(uint256 seed) public {
        _mockOpenInterest(true);
        _ledger(seed);
    }

    function _ledger(uint256 seed) internal {
        for (uint256 i; i < 5; i++) us[i] = address(uint160(0xB000 + i));
        for (uint256 k; k < 80; k++) {
            uint256 r = uint256(keccak256(abi.encode(seed, k)));
            uint256 op = r % 12;
            address u = us[(r >> 8) % 5];
            uint256 mag = (r >> 16) % 4;
            uint256 amt = mag == 0 ? (r >> 32) % 5 + 1 : mag == 1 ? (r >> 32) % 1e6 + 1 : mag == 2 ? (r >> 32) % 1e18 + 1 : (r >> 32) % 1e24 + 1;
            if (op < 4) {
                _ch(); vault.settlePnL(u, address(usdc), int256(amt));
                backing += amt;
            } else if (op < 7) {
                uint256 b = vault.balanceOf(u, address(usdc));
                if (b == 0) continue;
                uint256 d = (r >> 40) % 3 == 0 ? b : amt % b + 1;
                _ch(); vault.settlePnL(u, address(usdc), -int256(d));
                backing -= d;
                // a full debit leaves the holder nothing
                if (d == b) require(vault.balanceOf(u, address(usdc)) == 0, "residual");
            } else if (op < 10) {
                uint256 L = vault.totalBalances(address(usdc));
                uint256 sel = (r >> 40) % 5;
                uint256 cut = sel == 0 ? L + 1 : sel == 1 && L > 1e12 ? L - L / (1e9 + (r >> 60) % 1e11) : (L == 0 ? amt : (r >> 48) % L + 1);
                _ch(); uint256 removed = vault.socializeLoss(address(usdc), cut);
                backing -= removed;
            } else {
                // stale holder syncs via a 1-unit credit then debit
                _ch(); vault.settlePnL(u, address(usdc), int256(1)); backing += 1;
            }
            _check(vm.toString(k));
            if (vault.wipedOut(address(usdc))) { vm.prank(admin); vault.setPause(address(usdc), false, false); }
        }
        // everyone withdraws all: liability must be 0 (no ownerless remainder) unless dust holders
        for (uint256 i; i < 5; i++) {
            uint256 b = vault.balanceOf(us[i], address(usdc));
            if (b != 0) { _ch(); vault.settlePnL(us[i], address(usdc), -int256(b)); }
        }
        uint256 Lf = vault.totalBalances(address(usdc));
        if (Lf != 0) emit log_named_uint("remainder after full exit", Lf);
        require(Lf <= 8, "remainder after full exit");
    }

    function _mockOpenInterest(bool v) internal {
        vm.mockCall(address(clearingHouse), abi.encodeWithSignature("hasOpenInterest(address)", address(usdc)), abi.encode(v));
    }

    /// @notice A carry epoch's rounding remainder that a stale holder with no balance keeps alive
    ///         does not keep an emptied ledger behind open positions from being wiped out by the
    ///         next shortfall.
    /// @dev The holders are large enough that the carry cut leaves more than the dust bound (a cut
    ///      leaving less is itself a wipe-out in socializeLoss, which voids the remainder), so the
    ///      remainder survives the cut. The ordinary debits that then empty every balance do not
    ///      wipe out; the next shortfall finds only the remainder, below the dust bound, and does.
    function test_StaleRemainderBehindOpenPositionsWipesOutOnShortfall() public {
        _mockOpenInterest(true);
        address[10] memory hs;
        for (uint256 i; i < 10; i++) {
            hs[i] = address(uint160(0xC000 + i));
            _ch();
            vault.settlePnL(hs[i], address(usdc), int256(1e24 + i * 123_456_789_017 + 7));
        }
        address d = address(0xD1);
        _ch();
        vault.settlePnL(d, address(usdc), int256(3));
        uint256 L = vault.totalBalances(address(usdc));
        _ch();
        vault.socializeLoss(address(usdc), L - L / 7_000_000_011);
        assertEq(vault.lossEpoch(address(usdc)), 1, "fixture: no carry epoch");
        assertFalse(vault.wipedOut(address(usdc)), "fixture: the cut left dust");
        assertEq(vault.balanceOf(d, address(usdc)), 0, "fixture: stale dust holder has a balance");
        for (uint256 i; i < 10; i++) {
            uint256 b = vault.balanceOf(hs[i], address(usdc));
            if (b != 0) {
                assertFalse(vault.wipedOut(address(usdc)), "wiped out while a holder has a balance");
                _ch();
                vault.settlePnL(hs[i], address(usdc), -int256(b));
            }
        }
        uint256 rest = vault.totalBalances(address(usdc));
        assertGt(rest, 0, "fixture: no ownerless remainder");
        assertFalse(vault.wipedOut(address(usdc)), "an ordinary debit wiped the ledger out");
        assertFalse(vault.getConfig(address(usdc)).depositPaused, "an ordinary debit paused deposits");

        _ch();
        uint256 removed = vault.socializeLoss(address(usdc), 1);
        assertEq(removed, rest, "remainder not voided");
        assertEq(vault.totalBalances(address(usdc)), 0, "liability left");
        assertTrue(vault.wipedOut(address(usdc)), "remainder behind open positions not wiped out");
        assertTrue(vault.getConfig(address(usdc)).depositPaused, "deposits not paused");
    }

    /// @notice An ordinary debit never wipes the ledger out, whatever it leaves: the vault cannot tell
    ///         a holder's dust (or no balance at all) from a healthy position's owner, who must not be
    ///         able to pause deposits. A shortfall that then cuts the ledger below the dust bound
    ///         behind open positions is a wipe-out and voids it.
    function test_DustHolderKeepsLedgerOpenUntilShortfall() public {
        _mockOpenInterest(true);
        address a = address(0xA1);
        address d = address(0xD1);
        _ch();
        vault.settlePnL(a, address(usdc), int256(1_000e18));
        _ch();
        vault.settlePnL(d, address(usdc), int256(1));
        _ch();
        vault.settlePnL(a, address(usdc), -int256(1_000e18));
        assertFalse(vault.wipedOut(address(usdc)), "a 1-wei holder's balance read as an empty ledger");
        assertEq(vault.totalBalances(address(usdc)), 1, "fixture");

        _ch();
        uint256 removed = vault.socializeLoss(address(usdc), 1);
        assertEq(removed, 1, "removed");
        assertTrue(vault.wipedOut(address(usdc)), "dust ledger after a shortfall not wiped out");
        assertEq(vault.balanceOf(d, address(usdc)), 0, "dust not voided");
        assertEq(vault.totalBalances(address(usdc)), 0, "liability left");
    }

    /// @notice A cut that leaves a positive index but less than the dust bound behind open positions
    ///         is a wipe-out: every balance is voided and the whole total removed. Without open
    ///         interest the same cut keeps the dust.
    function test_ShortfallLeavingDustWipesOut() public {
        _mockOpenInterest(true);
        address a = address(0xA1);
        address b = address(0xB1);
        _ch();
        vault.settlePnL(a, address(usdc), int256(1_000e18));
        _ch();
        vault.settlePnL(b, address(usdc), int256(500e18));
        _ch();
        uint256 removed = vault.socializeLoss(address(usdc), 1_500e18 - 5e13);
        assertEq(removed, 1_500e18, "whole total not removed");
        assertTrue(vault.wipedOut(address(usdc)), "not wiped out");
        assertEq(vault.balanceOf(a, address(usdc)) + vault.balanceOf(b, address(usdc)), 0, "balances left");
        assertEq(vault.totalBalances(address(usdc)), 0, "liability left");

        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        _mockOpenInterest(false);
        _ch();
        vault.settlePnL(a, address(usdc), int256(1_000e18));
        _ch();
        vault.settlePnL(b, address(usdc), int256(500e18));
        _ch();
        removed = vault.socializeLoss(address(usdc), 1_500e18 - 5e13);
        assertEq(removed, 1_500e18 - 5e13, "removed beyond the loss");
        assertFalse(vault.wipedOut(address(usdc)), "wiped out without open interest");
        assertGt(vault.totalBalances(address(usdc)), 0, "dust voided without open interest");
    }

    /// @notice An ordinary debit does not wipe out, neither one that leaves a balance nor one that
    ///         empties the ledger behind open positions, nor without open positions.
    function test_OrdinaryDebitNeverWipesOut() public {
        _mockOpenInterest(true);
        address a = address(0xA1);
        address b = address(0xB1);
        _ch();
        vault.settlePnL(a, address(usdc), int256(1_000e18));
        _ch();
        vault.settlePnL(b, address(usdc), int256(1e15));
        _ch();
        vault.settlePnL(a, address(usdc), -int256(1_000e18));
        assertFalse(vault.wipedOut(address(usdc)), "balance above dust wiped out");

        _ch();
        vault.settlePnL(b, address(usdc), -int256(1e15));
        assertEq(vault.totalBalances(address(usdc)), 0, "fixture: ledger not empty");
        assertFalse(vault.wipedOut(address(usdc)), "empty ledger behind open positions wiped out by a debit");
        assertFalse(vault.getConfig(address(usdc)).depositPaused, "deposits paused by a debit");

        _mockOpenInterest(false);
        _ch();
        vault.settlePnL(a, address(usdc), int256(1e15));
        _ch();
        vault.settlePnL(a, address(usdc), -int256(1e15));
        assertFalse(vault.wipedOut(address(usdc)), "empty ledger without positions wiped out");
    }
}
