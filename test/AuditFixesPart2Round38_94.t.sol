// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

interface IRound38_94Hooks {
    function beforeSend(uint256 value) external;
    function afterReceive(uint256 value) external;
}

/// @dev Calls the sender back before balances move and the recipient back after, like an ERC-777
///      token's tokensToSend / tokensReceived hooks, for accounts that registered.
contract Round38_94HookToken is MockERC20 {
    mapping(address => bool) public hooked;

    constructor() MockERC20("Hook", "HOOK", 18) {}

    function setHooked(address a, bool on) external {
        hooked[a] = on;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && hooked[from]) IRound38_94Hooks(from).beforeSend(value);
        super._update(from, to, value);
        if (to != address(0) && hooked[to]) IRound38_94Hooks(to).afterReceive(value);
    }
}

/// @dev Donates and re-enters the fund from the token's hooks.
contract Round38_94Reenterer is IRound38_94Hooks {
    InsuranceFund internal immutable fund;
    Round38_94HookToken internal immutable token;
    uint256 public depth;
    uint256 public maxDepth;

    constructor(InsuranceFund fund_, Round38_94HookToken token_) {
        fund = fund_;
        token = token_;
        token_.approve(address(fund_), type(uint256).max);
    }

    function arm(uint256 nested) external {
        (depth, maxDepth) = (0, nested);
    }

    function donate(uint256 amount, uint256 nested) external {
        maxDepth = nested;
        fund.donate(amount);
    }

    function beforeSend(uint256 value) external {
        if (depth < maxDepth) {
            depth++;
            fund.donate(value);
        }
    }

    function afterReceive(uint256 value) external {
        if (depth < maxDepth) {
            depth++;
            fund.donate(value);
        }
    }
}

/// @notice A callback-capable quote token cannot nest a donation inside another (double counting the
///         inner transfer into the tracked balance) nor re-enter the fund during a payout.
contract Round38Finding94Test is Test {
    address internal ch = makeAddr("clearinghouse");

    Round38_94HookToken internal token;
    InsuranceFund internal fund;
    Round38_94Reenterer internal attacker;

    function setUp() public {
        token = new Round38_94HookToken();
        fund = new InsuranceFund(address(token), ch);
        attacker = new Round38_94Reenterer(fund, token);
        token.mint(address(attacker), 100);
        token.setHooked(address(attacker), true);
    }

    /// The auditor's k = 2 case: a donation re-entered from the sender hook reverts instead of booking
    /// 3 units for 2 transferred.
    function test_NestedDonateReverts() public {
        vm.expectRevert(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        attacker.donate(1, 1);
        assertEq(fund.totalReceived(), 0);
    }

    /// A plain donation from the same account still works and books exactly what arrived.
    function test_SingleDonateBooksWhatArrived() public {
        attacker.donate(5, 0);
        assertEq(fund.totalReceived(), 5);
        assertEq(token.balanceOf(address(fund)), 5);
    }

    /// The recipient of a payout cannot re-enter the fund's accounting during the transfer.
    function test_PayoutRecipientCannotReenter() public {
        attacker.donate(50, 0);
        attacker.arm(1);
        vm.prank(ch);
        vm.expectRevert(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        fund.payout(address(attacker), 10);
        assertEq(fund.totalPaid(), 0);
    }

    /// Tracked reserves never exceed what the fund holds after any donation sequence.
    function testFuzz_TrackedNeverAboveHeld(uint8 amount, uint8 nested) public {
        amount = uint8(bound(amount, 1, 20));
        nested = uint8(bound(nested, 0, 3));
        try attacker.donate(amount, nested) {} catch {}
        assertLe(fund.totalReceived() - fund.totalPaid(), token.balanceOf(address(fund)));
    }
}
