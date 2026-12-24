// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";

/// @dev Plain ERC20 (no surcharge) with a sender freeze, a pause exempting some senders, a sender
///      deny list on recipients, and for `limited` senders a per-block outflow cap and a cooldown.
///      `zeroMode` decides what a zero-amount transfer does before any of those checks: 0 runs
///      them as usual, 1 returns without moving (`if (value == 0) return;`), 2 reverts.
contract R35RestrictedToken is MockERC20 {
    uint8 public immutable zeroMode;
    bool public paused;
    mapping(address => bool) public frozen;
    mapping(address => bool) public exempt;
    mapping(address => bool) public denied;
    mapping(address => bool) public limited;
    uint256 public blockCap;
    uint256 public cooldown;
    mapping(address => mapping(uint256 => uint256)) public blockOutflow;
    mapping(address => uint256) public lastOut;
    mapping(address => bool) public hasOut;

    constructor(uint8 zeroMode_) MockERC20("Restricted", "USDC", 6) {
        zeroMode = zeroMode_;
    }

    function setPaused(bool p) external {
        paused = p;
    }

    function setFrozen(address a, bool f) external {
        frozen[a] = f;
    }

    function setExempt(address a, bool e) external {
        exempt[a] = e;
    }

    function setDenied(address a, bool d) external {
        denied[a] = d;
    }

    function setLimited(address a, bool l) external {
        limited[a] = l;
    }

    function setBlockCap(uint256 c) external {
        blockCap = c;
    }

    function setCooldown(uint256 c) external {
        cooldown = c;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            if (value == 0 && zeroMode != 0) {
                if (zeroMode == 2) revert("RT: zero");
                return;
            }
            require(!paused || exempt[from], "RT: paused");
            require(!frozen[from], "RT: frozen");
            require(!denied[to], "RT: denied");
            if (limited[from] && blockCap != 0) {
                uint256 next = blockOutflow[from][block.number] + value;
                require(next <= blockCap, "RT: cap");
                blockOutflow[from][block.number] = next;
            }
            if (limited[from] && cooldown != 0) {
                require(!hasOut[from] || block.timestamp >= lastOut[from] + cooldown, "RT: cooldown");
                hasOut[from] = true;
                lastOut[from] = block.timestamp;
            }
        }
        super._update(from, to, value);
    }
}

/// @dev Plain ERC20 with a sender freeze and a pause exempting an operator, both checked after a
///      zero-amount transfer is handled (returned early, or refused with `rejectZero`).
contract R35ZeroFirstPausableFreezeToken is MockERC20 {
    bool public immutable rejectZero;
    bool public paused;
    mapping(address => bool) public frozen;
    mapping(address => bool) public exempt;

    constructor(bool rejectZero_) MockERC20("ZeroFirst", "USDC", 6) {
        rejectZero = rejectZero_;
    }

    function setPaused(bool p) external {
        paused = p;
    }

    function setFrozen(address a, bool f) external {
        frozen[a] = f;
    }

    function setExempt(address a, bool e) external {
        exempt[a] = e;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            if (value == 0) {
                if (rejectZero) revert("TOK: zero");
                return;
            }
            require(!paused || exempt[from], "TOK: paused");
            require(!frozen[from], "TOK: frozen");
        }
        super._update(from, to, value);
    }
}

/// @dev Plain ERC20 with a per-block sender outflow cap and no special handling of zero transfers.
contract R35PerBlockOutflowCapToken is MockERC20 {
    uint256 public immutable blockCap;
    mapping(address => mapping(uint256 => uint256)) public blockOutflow;

    constructor(uint256 blockCap_) MockERC20("OutflowCap", "USDC", 6) {
        blockCap = blockCap_;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 next = blockOutflow[from][block.number] + value;
            require(next <= blockCap, "CAP: outflow limit");
            blockOutflow[from][block.number] = next;
        }
        super._update(from, to, value);
    }
}

/// @dev Flat sender surcharge of `fee` burnt from the sender before the transfer. With `ownMessage`
///      a shortage reverts with the token's own message; otherwise with OpenZeppelin 5's
///      ERC20InsufficientBalance naming the sender.
contract R35FlatSurchargeToken is MockERC20 {
    uint256 public immutable fee;
    bool public immutable ownMessage;

    constructor(uint256 fee_, bool ownMessage_) MockERC20("FlatFee", "USDC", 6) {
        fee = fee_;
        ownMessage = ownMessage_;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            if (ownMessage) require(balanceOf(from) >= value + fee, "FF: balance");
            super._update(from, address(0), fee);
        }
        super._update(from, to, value);
    }
}

/// @notice The insurance fund keeps no record of how the token failed before: a payout pays the
///         whole (a plain token), pays less only on proof that the payout and its surcharge do not
///         fit, and reverts on any other failure. A pause, a freeze, a deny list, a per-block cap or a
///         cooldown can no longer make it pay 0 while it holds spendable reserves.
contract AuditFixesPart2Round35_66Test is Test {
    address internal ch = makeAddr("ch");
    address internal vaultAddr = makeAddr("vault");
    address internal operator = makeAddr("operator");
    address internal attacker = makeAddr("attacker");
    address internal donor = makeAddr("donor");

    uint8 internal constant PAUSE = 0;
    uint8 internal constant FREEZE = 1;
    uint8 internal constant DENY = 2;
    uint8 internal constant CAP = 3;
    uint8 internal constant COOLDOWN = 4;

    uint8 internal constant FRESH = 0;
    uint8 internal constant SYNC_ONLY = 1;
    uint8 internal constant AFTER_PAYOUT = 2;

    uint256 internal constant A = 500_000;

    /// Inverted PoC 1: a sender-frozen fund given a 1-unit donation, and a fund seeded by an exempt
    /// operator during a pause, both under a token that handles zero transfers first. The payout
    /// reverts with the token's error instead of returning 0, and pays in full once lifted.
    function test_ZeroFirstFreezeOrPauseRevertsInsteadOfPayingZero() public {
        for (uint256 k = 0; k < 2; k++) {
            R35ZeroFirstPausableFreezeToken freezeToken = new R35ZeroFirstPausableFreezeToken(k == 1);
            InsuranceFund freezeFund = new InsuranceFund(address(freezeToken), ch);

            freezeToken.mint(address(freezeFund), 1_000_000);
            freezeFund.sync();
            freezeToken.setFrozen(address(freezeFund), true);

            freezeToken.mint(attacker, 1);
            vm.startPrank(attacker);
            freezeToken.approve(address(freezeFund), 1);
            freezeFund.donate(1);
            vm.stopPrank();

            vm.prank(ch);
            vm.expectRevert(bytes("TOK: frozen"));
            freezeFund.payout(vaultAddr, 500_000);
            assertEq(freezeToken.balanceOf(address(freezeFund)), 1_000_001);
            assertEq(freezeFund.totalPaid(), 0);

            freezeToken.setFrozen(address(freezeFund), false);
            vm.prank(ch);
            assertEq(freezeFund.payout(vaultAddr, 500_000), 500_000);
            assertEq(freezeToken.balanceOf(vaultAddr), 500_000);

            R35ZeroFirstPausableFreezeToken pauseToken = new R35ZeroFirstPausableFreezeToken(k == 1);
            InsuranceFund pauseFund = new InsuranceFund(address(pauseToken), ch);
            pauseToken.setExempt(operator, true);
            pauseToken.setPaused(true);
            pauseToken.mint(operator, 1_000_000);
            vm.startPrank(operator);
            pauseToken.approve(address(pauseFund), 1_000_000);
            pauseFund.donate(1_000_000);
            vm.stopPrank();

            vm.prank(ch);
            vm.expectRevert(bytes("TOK: paused"));
            pauseFund.payout(vaultAddr, 1_000_000);
            assertEq(pauseToken.balanceOf(address(pauseFund)), 1_000_000);

            pauseToken.setPaused(false);
            vm.prank(ch);
            assertEq(pauseFund.payout(vaultAddr, 1_000_000), 1_000_000);
        }
    }

    function _cappedFund(R35PerBlockOutflowCapToken token, uint256 startBlock) internal returns (InsuranceFund fund) {
        fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 1_000_000);
        token.approve(address(fund), type(uint256).max);
        vm.roll(startBlock);
        fund.donate(100_000);
        vm.roll(startBlock + 1);
        fund.donate(450_000);
        vm.roll(startBlock + 2);
        fund.donate(450_000);
    }

    /// Inverted PoC 2: after one payout (or two) exhausts a 500,000 per-block outflow cap, the next
    /// payout in the same block reverts with the cap instead of returning 0, and pays in full in
    /// the next block.
    function test_OutflowCapAfterPayoutRevertsInsteadOfPayingZero() public {
        R35PerBlockOutflowCapToken token = new R35PerBlockOutflowCapToken(500_000);

        InsuranceFund fund1 = _cappedFund(token, 10);
        vm.roll(100);
        vm.prank(ch);
        assertEq(fund1.payout(vaultAddr, 500_000), 500_000);
        vm.prank(ch);
        vm.expectRevert(bytes("CAP: outflow limit"));
        fund1.payout(vaultAddr, 500_000);
        assertEq(token.balanceOf(address(fund1)), 500_000);
        vm.roll(101);
        vm.prank(ch);
        assertEq(fund1.payout(vaultAddr, 500_000), 500_000);

        InsuranceFund fund2 = _cappedFund(token, 20);
        vm.roll(200);
        vm.prank(ch);
        assertEq(fund2.payout(vaultAddr, 400_000), 400_000);
        vm.prank(ch);
        assertEq(fund2.payout(vaultAddr, 100_000), 100_000);
        vm.prank(ch);
        vm.expectRevert(bytes("CAP: outflow limit"));
        fund2.payout(vaultAddr, 500_000);
        assertEq(token.balanceOf(address(fund2)), 500_000);
        vm.roll(201);
        vm.prank(ch);
        assertEq(fund2.payout(vaultAddr, 500_000), 500_000);
    }

    /// Sweep: every restriction (pause, sender freeze, recipient deny list, per-block cap,
    /// cooldown) x every zero-transfer behaviour (checked as usual, no-op, refused) x every fund
    /// state (funded by donation, funded only by sync, after a payout), with a donation landing
    /// after the restriction is on. A payout never returns less than min(amount, spendable)
    /// without reverting; under the restriction it reverts (a cooldown only once one is running),
    /// and once lifted it pays in full.
    function test_RestrictionMatrixNeverPaysLessThanSpendable() public {
        for (uint8 kind = 0; kind < 5; kind++) {
            for (uint8 z = 0; z < 3; z++) {
                for (uint8 state = 0; state < 3; state++) {
                    _runCase(kind, z, state);
                }
            }
        }
    }

    function _runCase(uint8 kind, uint8 z, uint8 state) internal {
        vm.roll(1_000);
        vm.warp(1_000_000);
        R35RestrictedToken t = new R35RestrictedToken(z);
        InsuranceFund f = new InsuranceFund(address(t), ch);
        t.setLimited(address(f), true);
        if (kind == CAP && state == AFTER_PAYOUT) t.setBlockCap(A);
        if (kind == COOLDOWN) t.setCooldown(1 hours);

        t.mint(donor, 10_000_000);
        vm.prank(donor);
        t.approve(address(f), type(uint256).max);

        if (state == FRESH) {
            vm.prank(donor);
            f.donate(1_000_000);
        } else if (state == SYNC_ONLY) {
            t.mint(address(f), 1_000_000);
            f.sync();
        } else {
            vm.prank(donor);
            f.donate(1_500_000);
            vm.prank(ch);
            assertEq(f.payout(vaultAddr, A), A, "setup payout");
        }

        // Restriction on
        if (kind == PAUSE) {
            t.setExempt(donor, true);
            t.setPaused(true);
        } else if (kind == FREEZE) {
            t.setFrozen(address(f), true);
        } else if (kind == DENY) {
            t.setDenied(vaultAddr, true);
        } else if (kind == CAP && state != AFTER_PAYOUT) {
            t.setBlockCap(100_000);
        }

        // An inflow while restricted
        vm.prank(donor);
        f.donate(1);

        uint256 tracked = f.totalReceived() - f.totalPaid();
        uint256 held = t.balanceOf(address(f));
        uint256 spendable = tracked < held ? tracked : held;
        uint256 want = A < spendable ? A : spendable;
        uint256 vaultBefore = t.balanceOf(vaultAddr);

        bool mustRevert = kind != COOLDOWN || state == AFTER_PAYOUT;
        vm.prank(ch);
        try f.payout(vaultAddr, A) returns (uint256 paid) {
            assertFalse(mustRevert, "restricted payout did not revert");
            assertGe(paid, want, "paid less than spendable");
            assertEq(t.balanceOf(vaultAddr) - vaultBefore, paid);
        } catch {
            assertTrue(mustRevert, "unrestricted payout reverted");
            assertEq(t.balanceOf(address(f)), held, "reverted payout moved tokens");
            assertEq(f.totalReceived() - f.totalPaid(), tracked, "reverted payout booked a loss");
        }

        // Restriction off
        t.setPaused(false);
        t.setFrozen(address(f), false);
        t.setDenied(vaultAddr, false);
        if (kind == CAP && state != AFTER_PAYOUT) t.setBlockCap(0);
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 1 hours);
        vaultBefore = t.balanceOf(vaultAddr);
        vm.prank(ch);
        assertEq(f.payout(vaultAddr, A), A, "lifted payout not whole");
        assertEq(t.balanceOf(vaultAddr) - vaultBefore, A);
    }

    /// No inflow probes the token: a donation, a fee and a surplus run no outgoing transfer.
    function test_InflowsRunNoTransferOut() public {
        R35RestrictedToken t = new R35RestrictedToken(0);
        InsuranceFund f = new InsuranceFund(address(t), ch);
        address router = makeAddr("router");
        // The router stand-in reports the fund's token, as InsuranceFund.setFeeRouter requires
        vm.mockCall(router, abi.encodeWithSignature("quoteToken()"), abi.encode(address(t)));
        f.setFeeRouter(router, true);
        t.mint(donor, 1_000);
        t.mint(router, 1_000);
        vm.prank(donor);
        t.approve(address(f), type(uint256).max);
        vm.prank(router);
        t.approve(address(f), type(uint256).max);

        vm.expectCall(address(t), abi.encodeWithSelector(IERC20.transfer.selector), 0);
        vm.prank(donor);
        f.donate(10);
        vm.prank(router);
        f.onFeeReceived(10);
        t.mint(address(f), 10);
        vm.prank(ch);
        assertEq(f.onSurplusReceived(10), 10);
        assertEq(f.totalReceived(), 30);
    }

    /// Dust under a sender surcharge: 1 unit held under a flat surcharge of 2. A token that names
    /// the fund short with ERC20InsufficientBalance pays 0; one that reports it with its own
    /// message reverts until the fund is topped up, whatever the fund's history.
    function test_SurchargeDustPaysZeroOnlyWhenTheTokenNamesTheFund() public {
        R35FlatSurchargeToken oz = new R35FlatSurchargeToken(2, false);
        InsuranceFund f1 = new InsuranceFund(address(oz), ch);
        oz.mint(address(this), 1);
        oz.approve(address(f1), 1);
        // the donation's own surcharge is taken from the donor
        oz.mint(address(this), 2);
        f1.donate(1);
        vm.prank(ch);
        assertEq(f1.payout(vaultAddr, 1), 0);
        assertEq(oz.balanceOf(address(f1)), 1);

        R35FlatSurchargeToken own = new R35FlatSurchargeToken(2, true);
        InsuranceFund f2 = new InsuranceFund(address(own), ch);
        own.mint(address(this), 3);
        own.approve(address(f2), 1);
        f2.donate(1);
        vm.prank(ch);
        vm.expectRevert(bytes("FF: balance"));
        f2.payout(vaultAddr, 1);

        // Topped up: what fits is paid
        own.mint(address(this), 12);
        own.approve(address(f2), 10);
        f2.donate(10);
        vm.prank(ch);
        assertEq(f2.payout(vaultAddr, 9), 9);
        assertEq(own.balanceOf(address(f2)), 0);
    }
}
