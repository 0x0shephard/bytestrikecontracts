// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {R66fOwnMessageToken} from "./AuditFixesPart2Round33_66f.t.sol";
import {R66gCooldownSurchargeToken} from "./AuditFixesPart2Round33_66g.t.sol";

/// @dev 6-decimal token with a 1-token (1e6) minimum transfer and a 5% sender surcharge rounded up.
contract R34MinTransferSurchargeToken is MockERC20 {
    constructor() MockERC20("MinPct", "USDC", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            require(value >= 1e6, "MIN: below min");
            uint256 fee = (value * 500 + 9_999) / 10_000;
            require(balanceOf(from) >= value + fee, "MIN: low balance");
            super._update(from, to, value);
            if (fee != 0) super._update(from, address(0), fee);
            return;
        }
        super._update(from, to, value);
    }
}

/// @dev 1% sender surcharge rounded down with a 1,000-unit minimum positive transfer; zero
///      transfers allowed (`allowZero`) or refused. Shortage reported with OpenZeppelin 5's error.
contract R34MinTransferZeroToken is MockERC20 {
    bool public immutable allowZero;

    constructor(bool allowZero_) MockERC20("MinZero", "USDC", 6) {
        allowZero = allowZero_;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            if (allowZero) {
                if (value > 0) require(value >= 1_000, "MIN: below min");
            } else {
                require(value >= 1_000, "MIN: below min");
            }
            uint256 fee = value / 100;
            super._update(from, to, value);
            if (fee != 0) super._update(from, address(0), fee);
            return;
        }
        super._update(from, to, value);
    }
}

/// @dev Per-transfer limit of 40,000 and a flat 100-unit sender surcharge on positive transfers;
///      zero transfers free (or refused with `rejectZero`).
contract R34MaxTxFlatToken is MockERC20 {
    bool public immutable rejectZero;

    constructor(bool rejectZero_) MockERC20("MaxTxFlat", "USDC", 6) {
        rejectZero = rejectZero_;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            if (rejectZero) require(value > 0, "MTF: zero");
            require(value <= 40_000, "MTF: max tx");
            uint256 fee = value > 0 ? 100 : 0;
            require(balanceOf(from) >= value + fee, "MTF: low balance");
            super._update(from, to, value);
            if (fee != 0) super._update(from, address(0), fee);
            return;
        }
        super._update(from, to, value);
    }
}

/// @dev Flat 2-unit sender surcharge on every transfer, zero included, shortage reported with the
///      token's own message.
contract R34FlatOwnMessageToken is MockERC20 {
    constructor() MockERC20("FlatOwn", "USDC", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            require(balanceOf(from) >= value + 2, "FLT: low balance");
            super._update(from, to, value);
            super._update(from, address(0), 2);
            return;
        }
        super._update(from, to, value);
    }
}

/// @dev Flat 2-unit sender surcharge with one fixed shortage message, checked before a pause and a
///      recipient deny list.
contract R34BalanceFirstPausableToken is MockERC20 {
    bool public paused;
    address public blocked;

    constructor() MockERC20("BalFirst", "USDC", 6) {}

    function setPaused(bool p) external {
        paused = p;
    }

    function setBlocked(address b) external {
        blocked = b;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            require(balanceOf(from) >= value + 2, "BF: low balance");
            require(!paused, "BF: paused");
            require(to != blocked, "BF: blocked");
            super._update(from, to, value);
            super._update(from, address(0), 2);
            return;
        }
        super._update(from, to, value);
    }
}

/// @dev Flat sender surcharge on every transfer (zero included) that the issuer can change, shortage
///      reported with one fixed message.
contract R34AdjustableFlatFeeToken is MockERC20 {
    uint256 public fee;

    constructor(uint256 fee_) MockERC20("AdjFlat", "USDC", 6) {
        fee = fee_;
    }

    function setFee(uint256 f) external {
        fee = f;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 f = fee;
            require(balanceOf(from) >= value + f, "ADJ: low balance");
            super._update(from, to, value);
            if (f != 0) super._update(from, address(0), f);
            return;
        }
        super._update(from, to, value);
    }
}

/// @dev Flat 2-unit sender surcharge, own shortage message, refusing a transfer to oneself ahead of
///      its balance check.
contract R34NoSelfTransferToken is MockERC20 {
    constructor() MockERC20("NoSelf", "USDC", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            require(from != to, "NS: self");
            require(balanceOf(from) >= value + 2, "NS: low balance");
            super._update(from, to, value);
            super._update(from, address(0), 2);
            return;
        }
        super._update(from, to, value);
    }
}

/// @dev Plain token with a sender-only freeze list (a frozen account can still receive); own
///      shortage message.
contract R34SenderFreezeToken is MockERC20 {
    mapping(address => bool) public frozen;

    constructor() MockERC20("Freeze", "USDC", 6) {}

    function setFrozen(address a, bool f) external {
        frozen[a] = f;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            require(!frozen[from], "SF: frozen");
            require(balanceOf(from) >= value, "SF: low balance");
        }
        super._update(from, to, value);
    }
}

/// @dev Plain pausable token whose pause exempts an operator; own shortage message.
contract R34ExemptPauseToken is MockERC20 {
    bool public paused;
    mapping(address => bool) public exempt;

    constructor() MockERC20("ExPause", "USDC", 6) {}

    function setPaused(bool p) external {
        paused = p;
    }

    function setExempt(address a, bool e) external {
        exempt[a] = e;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            require(!paused || exempt[from], "EP: paused");
            require(balanceOf(from) >= value, "EP: low balance");
        }
        super._update(from, to, value);
    }
}

/// @notice Finding 66: InsuranceFund keeps no record about its balance or about how the token failed
///         before. A tiny balance under a surcharge token that does not name the fund short reverts
///         until topped up (never pays 0 while reserves may be spendable). BudgetedTransfer's search
///         no longer treats a free zero move as a move that went through, for the probe budget or for
///         the surcharge carried to the next part.
contract AuditFixesPart2Round34_66Test is Test {
    address internal ch = makeAddr("ch");
    address internal router = makeAddr("router");
    address internal vaultAddr = makeAddr("vault");
    address internal operator = makeAddr("operator");

    function _tracked(InsuranceFund fund) internal view returns (uint256) {
        return fund.totalReceived() - fund.totalPaid();
    }

    /// A payout under a 5% surcharge with a one-transfer-per-block cooldown leaves 13,000 tracked; a
    /// smaller payout in a later block succeeds, and a second payout in that block reverts on the
    /// cooldown (it does not pay 0 and socialize the draw). A fund drained to zero is simply empty.
    function test_CooldownInLaterBlockStillReverts() public {
        R66gCooldownSurchargeToken token = new R66gCooldownSurchargeToken(500);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        InsuranceFund drainFund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 5_000_000);
        token.approve(address(fund), type(uint256).max);
        token.approve(address(drainFund), type(uint256).max);
        vm.roll(10);
        fund.donate(1_000_000);
        vm.roll(12);
        drainFund.donate(1_000_020);

        vm.roll(100);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 940_000), 940_000);
        assertEq(_tracked(fund), 13_000);

        vm.roll(101);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 1_000), 1_000);
        assertEq(_tracked(fund), 11_950);

        vm.prank(ch);
        vm.expectRevert(bytes("CD: cooldown"));
        fund.payout(vaultAddr, 11_950);

        // next block: 11,380 fits (cost 11,949) and 11,381 fails with the token's own message (cost
        // 11,951), which a cap refusing exactly there would match, so the payout reverts; one more
        // unit donated makes 11,381 cost exactly what the fund holds, and the remainder pays
        vm.roll(102);
        vm.prank(ch);
        vm.expectRevert(bytes("CD: exceeds balance"));
        fund.payout(vaultAddr, 11_950);
        fund.donate(1);
        vm.prank(ch);
        uint256 paid = fund.payout(vaultAddr, 11_950);
        assertGt(paid, 11_000);
        assertEq(_tracked(fund), token.balanceOf(address(fund)), "backed");

        vm.roll(300);
        vm.prank(ch);
        assertEq(drainFund.payout(vaultAddr, 940_000), 940_000);
        vm.roll(301);
        vm.prank(ch);
        assertEq(drainFund.payout(vaultAddr, 12_400), 12_400);
        assertEq(_tracked(drainFund), 0, "fund is empty");
    }

    /// Under a 1e6 minimum transfer and a 5% surcharge, the 10 tokens a 200-token payout leaves stay
    /// payable: the next 10-token draw pays what fits, exactly as a fund holding only those 10.
    function test_MinTransferReservesStayPayable() public {
        R34MinTransferSurchargeToken token = new R34MinTransferSurchargeToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        InsuranceFund controlFund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 1_000e6);
        token.approve(address(fund), type(uint256).max);
        token.approve(address(controlFund), type(uint256).max);
        fund.donate(220e6);
        controlFund.donate(10e6);

        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 200e6), 200e6);
        assertEq(_tracked(fund), 10e6);

        vm.prank(ch);
        uint256 paid = fund.payout(vaultAddr, 10e6);
        vm.prank(ch);
        uint256 controlPaid = controlFund.payout(vaultAddr, 10e6);
        assertGt(paid, 9e6, "spendable reserves are paid");
        assertEq(paid, controlPaid, "same as a fund without history");
    }

    /// A 1% surcharge with a 1,000-unit minimum that allows zero transfers: a fund holding 1,015
    /// pays 1,005 (cost 1,015), the same as the token refusing zero transfers.
    function test_ZeroProbeDoesNotCutTheSearchShort() public {
        for (uint256 k = 0; k < 2; k++) {
            R34MinTransferZeroToken token = new R34MinTransferZeroToken(k == 0);
            InsuranceFund fund = new InsuranceFund(address(token), ch);
            token.mint(address(this), 10_000);
            token.approve(address(fund), type(uint256).max);
            fund.donate(1_015);
            vm.prank(ch);
            assertEq(fund.payout(vaultAddr, 1_015), 1_005);
            assertEq(token.balanceOf(vaultAddr), 1_005);
            assertEq(_tracked(fund), 0);
        }
    }

    /// A 40,000 per-transfer limit and a flat 100 surcharge on positive transfers, zero free: a
    /// payout of 80,250 pays 80,000 in two parts, the same as the token refusing zero transfers.
    function test_FreeZeroProbeDoesNotClobberTheSurchargeFloor() public {
        for (uint256 k = 0; k < 2; k++) {
            R34MaxTxFlatToken token = new R34MaxTxFlatToken(k == 1);
            InsuranceFund fund = new InsuranceFund(address(token), ch);
            token.mint(address(this), 200_000);
            token.approve(address(fund), type(uint256).max);
            fund.donate(40_000);
            fund.donate(40_000);
            fund.donate(250);
            vm.prank(ch);
            assertEq(fund.payout(vaultAddr, 80_250), 80_000);
            assertEq(token.balanceOf(vaultAddr), 80_000);
            assertEq(_tracked(fund), 50);
        }
    }

    /// The flat 2-unit own-message token: after a draining payout, a 1-unit fee inflow leaves a
    /// tracked balance of 1 the fund cannot send. The token does not name the fund short, so the
    /// payout of it reverts with the token's shortage (it never pays 0) until topped up.
    function test_SmallFeeInflowIntoEmptyFundReverts() public {
        R34FlatOwnMessageToken token = new R34FlatOwnMessageToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        // The router stand-in reports the fund's token, as InsuranceFund.setFeeRouter requires
        vm.mockCall(router, abi.encodeWithSignature("quoteToken()"), abi.encode(address(token)));
        fund.setFeeRouter(router, true);
        token.mint(address(this), 1_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(100);

        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 100), 98);
        assertEq(_tracked(fund), 0);

        token.mint(router, 10);
        vm.startPrank(router);
        token.approve(address(fund), 1);
        fund.onFeeReceived(1);
        vm.stopPrank();
        assertEq(_tracked(fund), 1);

        vm.roll(block.number + 10);
        vm.prank(ch);
        vm.expectRevert(bytes("FLT: low balance"));
        fund.payout(vaultAddr, 1);
        assertEq(_tracked(fund), 1);

        // a donation that makes a unit affordable lets the fund pay again
        fund.donate(3);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 2), 2);
    }

    /// The same state reached through a funding-surplus inflow, under a pausable token with a deny
    /// list: the tiny balance reverts with the token's shortage, and a pause or a blocked recipient
    /// reverts with its own error.
    function test_SmallSurplusInflowRevertsAsDoPauseAndDenyList() public {
        R66fOwnMessageToken token = new R66fOwnMessageToken(2, 0);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 1_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(100);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 100), 98);
        assertEq(_tracked(fund), 0);

        token.mint(address(fund), 1);
        vm.prank(ch);
        assertEq(fund.onSurplusReceived(1), 1);
        assertEq(_tracked(fund), 1);

        vm.prank(ch);
        vm.expectRevert(bytes("ERC20: transfer amount exceeds balance"));
        fund.payout(vaultAddr, 1);

        token.setPaused(true);
        vm.prank(ch);
        vm.expectRevert(bytes("OWN: paused"));
        fund.payout(vaultAddr, 1);
        token.setPaused(false);

        token.setBlocked(vaultAddr, true);
        vm.prank(ch);
        vm.expectRevert(bytes("OWN: blocked"));
        fund.payout(vaultAddr, 1);
        token.setBlocked(vaultAddr, false);

        token.setBlocked(address(fund), true);
        vm.prank(ch);
        vm.expectRevert(bytes("OWN: blocked"));
        fund.payout(vaultAddr, 1);
    }

    /// A pause before any payout measured the token reverts even the smallest payout (no record
    /// stands in for proof).
    function test_PausedTokenWithoutMeasurementReverts() public {
        R66fOwnMessageToken token = new R66fOwnMessageToken(2, 0);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 1_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(1);
        token.setPaused(true);
        vm.prank(ch);
        vm.expectRevert(bytes("OWN: paused"));
        fund.payout(vaultAddr, 1);
    }

    /// onSurplusReceived(0) books nothing and emits nothing, even with untracked tokens in the fund.
    function test_ZeroSurplusBooksNothing() public {
        R66fOwnMessageToken token = new R66fOwnMessageToken(0, 0);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(fund), 500);
        vm.recordLogs();
        vm.prank(ch);
        assertEq(fund.onSurplusReceived(0), 0);
        assertEq(vm.getRecordedLogs().length, 0, "no Donated(0)");
        assertEq(_tracked(fund), 0);
    }

    /// A fund above a 40,000 per-transfer limit (flat 100 surcharge, own message) pays 80,000 of
    /// 80,250 in two parts: the 100 surcharge measured on a unit proves no amount fits the 50 left
    /// (every positive amount costs at least itself plus 100). The 50 left, like the 50 a smaller
    /// fund keeps after a payout that fits whole, is dust the token does not name: a later payout of
    /// it, which measures nothing that moves, reverts with the token's shortage instead of paying 0.
    function test_PerTransferLimitLeavesDustThatReverts() public {
        for (uint256 k = 0; k < 2; k++) {
            R34MaxTxFlatToken token = new R34MaxTxFlatToken(k == 1);
            token.mint(address(this), 1_000_000);

            InsuranceFund big = new InsuranceFund(address(token), ch);
            token.approve(address(big), type(uint256).max);
            big.donate(40_000);
            big.donate(40_000);
            big.donate(250);
            vm.prank(ch);
            assertEq(big.payout(vaultAddr, 80_250), 80_000);
            assertEq(_tracked(big), 50);
            assertEq(token.balanceOf(address(big)), 50);
            vm.roll(block.number + 1);
            vm.prank(ch);
            vm.expectRevert(bytes("MTF: low balance"));
            big.payout(vaultAddr, 50);

            InsuranceFund small = new InsuranceFund(address(token), ch);
            token.approve(address(small), type(uint256).max);
            small.donate(1_000);
            vm.prank(ch);
            assertEq(small.payout(vaultAddr, 850), 850); // costs 950, leaves 50
            assertEq(_tracked(small), 50);
            vm.prank(ch);
            vm.expectRevert(bytes("MTF: low balance"));
            small.payout(vaultAddr, 50);
        }
    }

    /// Under a token that checks the balance before its pause and deny list, a balance too small to
    /// send anything reverts with the shortage while paused or with the vault blocked, as it does
    /// unpaused (never 0). With more than the unit surcharge tracked, the pause reverts.
    function test_BalanceFirstTokenRevertsInTheDustState() public {
        R34BalanceFirstPausableToken token = new R34BalanceFirstPausableToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 1_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(100);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 97), 97); // costs 99, leaves 1
        assertEq(_tracked(fund), 1);

        token.setPaused(true);
        vm.prank(ch);
        vm.expectRevert(bytes("BF: low balance"));
        fund.payout(vaultAddr, 1);
        token.setPaused(false);

        token.setBlocked(vaultAddr);
        vm.prank(ch);
        vm.expectRevert(bytes("BF: low balance"));
        fund.payout(vaultAddr, 1);
        token.setBlocked(address(0));

        fund.donate(10);
        token.setPaused(true);
        vm.prank(ch);
        vm.expectRevert(bytes("BF: paused"));
        fund.payout(vaultAddr, 5);
    }

    function _adjFund(R34AdjustableFlatFeeToken token, uint256 amount) internal returns (InsuranceFund fund) {
        fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 1_000_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(amount);
    }

    /// The issuer raises a flat surcharge from 2 to 10 after the fund paid out; 5 donated into the
    /// empty fund cannot move (zero costs 10): the payout reverts with the token's shortage. Lowered
    /// to 1, a zero move shows the surcharge and the payout pays what fits.
    function test_RaisedSurchargeRevertsOnDust() public {
        R34AdjustableFlatFeeToken token = new R34AdjustableFlatFeeToken(2);
        InsuranceFund fund = _adjFund(token, 100);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 98), 98);
        assertEq(_tracked(fund), 0);

        token.setFee(10);
        fund.donate(5);
        vm.prank(ch);
        vm.expectRevert(bytes("ADJ: low balance"));
        fund.payout(vaultAddr, 5);
        assertEq(_tracked(fund), 5);

        token.setFee(1);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 5), 4, "a lowered surcharge pays what fits");
    }

    /// Under a zero fee every payout goes through whole; once the issuer turns on a 10-unit fee, the
    /// payout of the 5 left reverts with the token's shortage (it never pays 0).
    function test_FeeEnabledAfterWholePayoutsRevertsOnDust() public {
        R34AdjustableFlatFeeToken token = new R34AdjustableFlatFeeToken(0);
        InsuranceFund fund = _adjFund(token, 100_000);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 60_000), 60_000);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 39_995), 39_995);
        assertEq(_tracked(fund), 5);

        token.setFee(10);
        vm.prank(ch);
        vm.expectRevert(bytes("ADJ: low balance"));
        fund.payout(vaultAddr, 5);
    }

    /// A draining payout under a 10-unit fee, then the fee raised to 20 and a 15-unit inflow: one
    /// unit costs 21, nothing fits and the token does not name the fund, so the payout reverts.
    function test_FeeInflowAfterRaiseRevertsOnDust() public {
        R34AdjustableFlatFeeToken token = new R34AdjustableFlatFeeToken(10);
        InsuranceFund fund = _adjFund(token, 50);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 50), 40);

        token.setFee(20);
        fund.donate(15);
        vm.prank(ch);
        vm.expectRevert(bytes("ADJ: low balance"));
        fund.payout(vaultAddr, 15);
    }

    /// A fresh fund given a 1-unit donation, or a 1-unit fee, under a 1% surcharge rounded up and
    /// reported with the token's own message (a unit costs 2, zero moves free): the payout reverts
    /// with the token's shortage, as a pause or a blocked vault reverts with its own error.
    function test_NeverPaidFundTinyInflowReverts() public {
        R66fOwnMessageToken token = new R66fOwnMessageToken(0, 100);
        token.mint(address(this), 1_000);

        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.approve(address(fund), type(uint256).max);
        fund.donate(1);
        vm.prank(ch);
        vm.expectRevert(bytes("ERC20: transfer amount exceeds balance"));
        fund.payout(vaultAddr, 1);

        token.setPaused(true);
        vm.prank(ch);
        vm.expectRevert(bytes("OWN: paused"));
        fund.payout(vaultAddr, 1);
        token.setPaused(false);
        token.setBlocked(vaultAddr, true);
        vm.prank(ch);
        vm.expectRevert(bytes("OWN: blocked"));
        fund.payout(vaultAddr, 1);
        token.setBlocked(vaultAddr, false);

        InsuranceFund feeFund = new InsuranceFund(address(token), ch);
        vm.mockCall(router, abi.encodeWithSignature("quoteToken()"), abi.encode(address(token)));
        feeFund.setFeeRouter(router, true);
        token.mint(router, 10);
        vm.startPrank(router);
        token.approve(address(feeFund), 1);
        feeFund.onFeeReceived(1);
        vm.stopPrank();
        vm.prank(ch);
        vm.expectRevert(bytes("ERC20: transfer amount exceeds balance"));
        feeFund.payout(vaultAddr, 1);
    }

    /// A token refusing a self-transfer ahead of its balance check (zero included): the fund's
    /// 1-unit balance reverts with the token's shortage. After a payout leaving 2, a zero move to the
    /// vault goes through at the flat surcharge of 2, which shows no unit fits: that dust pays 0 by
    /// proof, not by any record.
    function test_SelfTransferRefusingTokenRevertsUntilAPayout() public {
        R34NoSelfTransferToken token = new R34NoSelfTransferToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 1_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(1);
        vm.prank(ch);
        vm.expectRevert(bytes("NS: low balance"));
        fund.payout(vaultAddr, 1);

        fund.donate(100);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 97), 97); // costs 99, leaves 2
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 2), 0);
    }

    /// A fund frozen as a sender still receives a donation; its payouts revert with the freeze
    /// instead of paying 0. Once unfrozen, the fund pays in full.
    function test_SenderFreezeIsNotRecordedAsShortage() public {
        R34SenderFreezeToken token = new R34SenderFreezeToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 10_000_000);
        token.approve(address(fund), type(uint256).max);

        token.setFrozen(address(fund), true);
        fund.donate(1_000_000);
        vm.prank(ch);
        vm.expectRevert(bytes("SF: frozen"));
        fund.payout(vaultAddr, 500_000);

        token.setFrozen(address(fund), false);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 500_000), 500_000);
    }

    /// A pause that exempts the donor lets a donation land during the pause; payouts during the
    /// pause revert with it.
    function test_PauseWithExemptDonorIsNotRecordedAsShortage() public {
        R34ExemptPauseToken token = new R34ExemptPauseToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(operator, 10_000_000);
        token.setExempt(operator, true);
        token.setPaused(true);
        vm.startPrank(operator);
        token.approve(address(fund), type(uint256).max);
        fund.donate(1_000_000);
        vm.stopPrank();

        vm.prank(ch);
        vm.expectRevert(bytes("EP: paused"));
        fund.payout(vaultAddr, 1_000_000);

        token.setPaused(false);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 1_000_000), 1_000_000);
    }
}
