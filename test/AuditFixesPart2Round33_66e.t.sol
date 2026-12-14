// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";

/// @dev A per-transfer limit checked in transfer() before the pause and the sender deny list that
///      _update checks. No surcharge.
contract Round33eMaxTxPausable is MockERC20 {
    uint256 public immutable maxTx;
    bool public paused;
    mapping(address => bool) public blocked;

    constructor(uint256 maxTx_) MockERC20("MaxTx", "MTX", 6) {
        maxTx = maxTx_;
    }

    function setPaused(bool p) external {
        paused = p;
    }

    function setBlocked(address a, bool b) external {
        blocked[a] = b;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        require(value <= maxTx, "MTX: max tx");
        return super.transfer(to, value);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            require(!paused, "MTX: paused");
            require(!blocked[from], "MTX: sender blocked");
        }
        super._update(from, to, value);
    }
}

/// @dev A minimum transfer checked in transfer() before the pause in _update. No surcharge.
contract Round33eMinPausable is MockERC20 {
    bool public paused;

    constructor() MockERC20("MinP", "MNP", 6) {}

    function setPaused(bool p) external {
        paused = p;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        require(value >= 10, "MNP: below minimum");
        return super.transfer(to, value);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) require(!paused, "MNP: paused");
        super._update(from, to, value);
    }
}

/// @dev Permissioned token: recipients must be allowlisted, checked after a per-transfer limit.
///      Optionally a 1% (rounded down) sender surcharge reported with OpenZeppelin 5's error first.
contract Round33eAllowlistMaxTx is MockERC20 {
    uint256 public immutable maxTx;
    bool public immutable surcharge;
    mapping(address => bool) public allowed;

    constructor(uint256 maxTx_, bool surcharge_) MockERC20("Kyc", "KYC", 6) {
        maxTx = maxTx_;
        surcharge = surcharge_;
    }

    function setAllowed(address a, bool b) external {
        allowed[a] = b;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        require(value <= maxTx, "KYC: max tx");
        return super.transfer(to, value);
    }

    function _update(address from, address to, uint256 value) internal override {
        bool moves = from != address(0) && to != address(0);
        uint256 fee = moves && surcharge ? value / 100 : 0;
        if (moves && balanceOf(from) < value + fee) {
            revert ERC20InsufficientBalance(from, balanceOf(from), value + fee);
        }
        if (moves) require(allowed[to], "KYC: recipient not allowed");
        super._update(from, to, value);
        if (fee != 0) super._update(from, address(0), fee);
    }
}

/// @dev 1% (rounded down) sender surcharge plus a per-transfer limit checked first.
contract Round33eSurchargeMaxTx is MockERC20 {
    uint256 public immutable maxTx;

    constructor(uint256 maxTx_) MockERC20("SMx", "SMX", 6) {
        maxTx = maxTx_;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        require(value <= maxTx, "SMX: max tx");
        return super.transfer(to, value);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            require(balanceOf(from) >= value + value / 100, "SMX: low balance");
        }
        super._update(from, to, value);
        if (from != address(0) && to != address(0) && value / 100 != 0) super._update(from, address(0), value / 100);
    }
}

/// @dev A flat sender surcharge reported with the token's own message (no account named).
contract Round33eFlatOwnMessage is MockERC20 {
    uint256 public immutable flat;

    constructor(uint256 flat_) MockERC20("Flat", "FLT", 6) {
        flat = flat_;
    }

    function _update(address from, address to, uint256 value) internal override {
        bool moves = from != address(0) && to != address(0);
        if (moves) require(balanceOf(from) >= value + flat, "FLT: low balance");
        super._update(from, to, value);
        if (moves) super._update(from, address(0), flat);
    }
}

/// @notice Budgeted transfers send less only on proof that the whole does not fit what the holder
///         may spend; a pause, a deny list, an allowlist, a minimum transfer or a limit reverts
///         whatever order the token checks them in, and a limit never silently cuts a payout.
contract AuditFixesPart2Round33_66eTest is Test {
    address internal ch = makeAddr("ch");
    address internal vaultAddr = makeAddr("vault");

    function _fund(MockERC20 token, uint256 amount) internal returns (InsuranceFund fund) {
        fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), amount);
        token.approve(address(fund), type(uint256).max);
        fund.donate(amount);
    }

    function _pay(InsuranceFund fund, uint256 amount) internal returns (uint256) {
        vm.prank(ch);
        return fund.payout(vaultAddr, amount);
    }

    /// A paused token that checks its per-transfer limit first: the payout reverts above the limit
    /// too, instead of paying nothing from a fund holding 1,000,000.
    function test_PausedMaxTxTokenRevertsAboveTheLimit() public {
        Round33eMaxTxPausable token = new Round33eMaxTxPausable(10_000);
        InsuranceFund fund = _fund(token, 1_000_000);
        token.setPaused(true);

        vm.prank(ch);
        vm.expectRevert(bytes("MTX: paused"));
        fund.payout(vaultAddr, 5_000);

        vm.prank(ch);
        vm.expectRevert(bytes("MTX: max tx"));
        fund.payout(vaultAddr, 50_000);
        assertEq(token.balanceOf(address(fund)), 1_000_000);
        assertEq(fund.totalPaid(), 0);

        // Unpaused, the payout of 50,000 crosses the limit in parts only if they deliver it all:
        // 50,000 needs five parts of 10,000, more than MAX_PARTS, so it still reverts on the limit
        token.setPaused(false);
        vm.prank(ch);
        vm.expectRevert(bytes("MTX: max tx"));
        fund.payout(vaultAddr, 50_000);
        // 25,000 goes out whole in three parts below the limit
        assertEq(_pay(fund, 25_000), 25_000);
        assertEq(token.balanceOf(vaultAddr), 25_000);
        assertEq(fund.totalPaid(), 25_000);
    }

    /// A deny-listed fund under the same token reverts instead of paying nothing.
    function test_BlockedFundWithMaxTxTokenReverts() public {
        Round33eMaxTxPausable token = new Round33eMaxTxPausable(10_000);
        InsuranceFund fund = _fund(token, 1_000_000);
        token.setBlocked(address(fund), true);

        vm.prank(ch);
        vm.expectRevert(bytes("MTX: max tx"));
        fund.payout(vaultAddr, 50_000);
        vm.prank(ch);
        vm.expectRevert(bytes("MTX: sender blocked"));
        fund.payout(vaultAddr, 5_000);
        assertEq(fund.totalPaid(), 0);
    }

    /// A minimum transfer checked before the pause: a fund holding 1,000 reverts on a payout of 500
    /// during the pause (and a draining one), and pays it in full once unpaused.
    function test_PausedMinTransferTokenReverts() public {
        Round33eMinPausable token = new Round33eMinPausable();
        InsuranceFund fund = _fund(token, 1_000);
        token.setPaused(true);

        vm.prank(ch);
        vm.expectRevert(bytes("MNP: paused"));
        fund.payout(vaultAddr, 500);
        vm.prank(ch);
        vm.expectRevert(bytes("MNP: paused"));
        fund.payout(vaultAddr, 1_000);
        assertEq(token.balanceOf(address(fund)), 1_000);

        token.setPaused(false);
        assertEq(_pay(fund, 500), 500);
    }

    /// A permissioned token that never allowlisted the vault: the payout reverts, as it does when the
    /// fund could pay a part, instead of reading the refused vault as a shortage.
    function test_RefusedVaultUnderAllowlistTokenReverts() public {
        Round33eAllowlistMaxTx token = new Round33eAllowlistMaxTx(10_000, false);
        token.setAllowed(address(this), true);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.setAllowed(address(fund), true);
        token.mint(address(this), 1_000_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(1_000_000);

        vm.prank(ch);
        vm.expectRevert(bytes("KYC: max tx"));
        fund.payout(vaultAddr, 50_000);
        vm.prank(ch);
        vm.expectRevert(bytes("KYC: recipient not allowed"));
        fund.payout(vaultAddr, 5_000);
        assertEq(fund.totalPaid(), 0);

        token.setAllowed(vaultAddr, true);
        assertEq(_pay(fund, 5_000), 5_000);
    }

    /// The same with a surcharge the token reports first with OpenZeppelin 5's error naming the fund:
    /// the error proves the draining payout does not fit, but no smaller transfer to the refused
    /// vault goes through, so nothing is shown to fit and the payout reverts with that error instead
    /// of paying nothing. Once the vault is allowed it pays what fits.
    function test_RefusedVaultWithANamedShortageReverts() public {
        Round33eAllowlistMaxTx token = new Round33eAllowlistMaxTx(type(uint256).max, true);
        token.setAllowed(address(this), true);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.setAllowed(address(fund), true);
        token.mint(address(this), 2_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(1_000);

        vm.prank(ch);
        vm.expectRevert();
        fund.payout(vaultAddr, 1_000);
        assertEq(fund.totalPaid(), 0);

        token.setAllowed(vaultAddr, true);
        uint256 paid = _pay(fund, 1_000);
        assertEq(paid, 991);
        assertEq(fund.totalPaid(), 1_000);
    }

    /// A draining payout under a 1% surcharge and a per-transfer limit of 10,000 from a fund holding
    /// 100,000: the fund could pay about 99,000 only in ten transfers, more than MAX_PARTS, so the
    /// payout reverts with the limit instead of paying 12,500 and socializing the rest.
    function test_DrainingPayoutUnderASmallLimitRevertsInsteadOfUnderpaying() public {
        Round33eSurchargeMaxTx token = new Round33eSurchargeMaxTx(10_000);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 101_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(100_000);

        vm.prank(ch);
        vm.expectRevert(bytes("SMX: max tx"));
        fund.payout(vaultAddr, 100_000);
        assertEq(token.balanceOf(vaultAddr), 0);
        assertEq(fund.totalPaid(), 0);
    }

    /// Under a limit the parts can cross: a limit of 40,000 and the same 1% surcharge. The draining
    /// payout crosses it in parts below the limit, the last one sized to what is left, and pays at
    /// least the 99,000 a single transfer could (its surcharges are smaller), spending all but at most
    /// one unit of the 100,000.
    function test_DrainingPayoutCrossesALimitInParts() public {
        Round33eSurchargeMaxTx token = new Round33eSurchargeMaxTx(40_000);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 101_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(100_000);

        uint256 paid = _pay(fund, 100_000);
        assertGe(paid, 99_000);
        assertEq(token.balanceOf(vaultAddr), paid);
        assertEq(fund.totalPaid(), 100_000 - token.balanceOf(address(fund)));
        assertLe(token.balanceOf(address(fund)), 1);
    }

    /// A fund that can move nothing at all under a flat surcharge reported with the token's own
    /// message reverts: no transfer, not even of zero, goes through, so nothing shows a shortage
    /// rather than a pause. Two more units make it pay nothing (a zero transfer then goes through at
    /// the 2-unit surcharge, which shows one unit does not fit), and two more again let it pay.
    function test_FlatOwnMessageDustFundRevertsUntilAZeroTransferGoesThrough() public {
        Round33eFlatOwnMessage token = new Round33eFlatOwnMessage(2);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 100);
        token.approve(address(fund), type(uint256).max);
        fund.donate(1);

        vm.prank(ch);
        vm.expectRevert(bytes("FLT: low balance"));
        fund.payout(vaultAddr, 1);

        fund.donate(1);
        assertEq(_pay(fund, 2), 0);
        assertEq(fund.totalPaid(), 0);

        fund.donate(2);
        assertEq(_pay(fund, 4), 2);
        assertEq(fund.totalPaid(), 4);
    }
}
