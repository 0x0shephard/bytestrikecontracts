// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";

/// @dev Refuses zero-amount transfers and burns from the sender an extra amount equal to the amount
///      sent. A shortage reverts with OpenZeppelin's ERC20InsufficientBalance.
contract Round32RevertOnZeroSurchargeToken is MockERC20 {
    constructor() MockERC20("ZeroRevert", "ZRV", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        bool transfer = from != address(0) && to != address(0);
        require(!transfer || value > 0, "zero transfer");
        super._update(from, to, value);
        if (transfer) super._update(from, address(0), value);
    }
}

/// @dev Refuses zero-amount transfers, burns an extra amount equal to the amount sent, and reports a
///      shortage with its own message, so only a smaller transfer can show it is one.
contract Round32OpaqueShortageToken is MockERC20 {
    constructor() MockERC20("Opaque", "OPQ", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        bool transfer = from != address(0) && to != address(0);
        if (transfer) {
            require(value > 0, "zero transfer");
            require(balanceOf(from) >= 2 * value, "cannot send");
        }
        super._update(from, to, value);
        if (transfer) super._update(from, address(0), value);
    }
}

/// @dev Burns a flat 2 units from the sender on every transfer, zero-amount transfers included
contract Round32FlatOnZeroToken is MockERC20 {
    constructor() MockERC20("FlatZero", "FLZ", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (from != address(0) && to != address(0)) super._update(from, address(0), 2);
    }
}

/// @dev Refuses zero-amount transfers and every transfer while paused
contract Round32PausableRevertOnZeroToken is MockERC20 {
    bool public paused;

    constructor() MockERC20("PauseZero", "PZR", 6) {}

    function setPaused(bool p) external {
        paused = p;
    }

    function _update(address from, address to, uint256 value) internal override {
        bool transfer = from != address(0) && to != address(0);
        require(!transfer || value > 0, "zero transfer");
        require(!paused || from == address(0), "paused");
        super._update(from, to, value);
    }
}

/// @notice Finding 66, follow-up: a transfer that failed for want of tokens is recognized for tokens
///         that refuse zero-amount transfers or charge a flat surcharge on them, so a genuine shortage
///         sends what fits (possibly nothing) instead of reverting; a failure unrelated to the budget
///         still reverts.
contract AuditFixesPart2Round32_66bTest is Test {
    address internal to = makeAddr("to");
    address internal alice = makeAddr("alice");
    address internal ch = makeAddr("ch");

    function _vaultHolding(MockERC20 token, uint256 amount) internal returns (CollateralVault vault) {
        vault = new CollateralVault();
        // the test plays the ClearingHouse, which must name the vault (CollateralVault.setClearinghouse)
        vm.mockCall(address(this), abi.encodeWithSignature("vault()"), abi.encode(address(vault)));
        vault.setClearinghouse(address(this));
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(token),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "X"
            })
        );
        token.mint(alice, 2 * amount + 2); // room for a sender surcharge on the deposit
        vm.prank(alice);
        token.approve(address(vault), type(uint256).max);
        vault.deposit(address(token), amount, alice);
    }

    /// @dev A token refusing zero transfers: the shortage of a one-unit withdrawal under a full
    ///      surcharge is read from the token's insufficient-balance error, and nothing is sent
    function test_RevertOnZeroTokenOneUnitShortageSendsNothing() public {
        Round32RevertOnZeroSurchargeToken token = new Round32RevertOnZeroSurchargeToken();
        CollateralVault vault = _vaultHolding(token, 1);
        (uint256 received, uint256 debited) = vault.withdrawWithin(alice, address(token), 1, to);
        assertEq(received, 0);
        assertEq(debited, 0);
        assertEq(vault.balanceOf(alice, address(token)), 1, "kept booked");
    }

    /// @dev A token refusing zero transfers with its own shortage message: a one-unit transfer shows
    ///      the shortage, and half the amount goes out
    function test_OpaqueShortageIsShownByAOneUnitTransfer() public {
        Round32OpaqueShortageToken token = new Round32OpaqueShortageToken();
        CollateralVault vault = _vaultHolding(token, 3);
        (uint256 received, uint256 debited) = vault.withdrawWithin(alice, address(token), 3, to);
        assertEq(received, 1, "half sent");
        assertEq(debited, 2, "half plus its surcharge");
        assertEq(vault.balanceOf(alice, address(token)), 1, "rest kept booked");
    }

    /// @dev A flat surcharge charged on zero transfers too: a one-unit withdrawal from a vault holding
    ///      one unit sends nothing instead of reverting
    function test_FlatSurchargeOnZeroTransfersSendsNothing() public {
        Round32FlatOnZeroToken token = new Round32FlatOnZeroToken();
        CollateralVault vault = _vaultHolding(token, 1);
        (uint256 received, uint256 debited) = vault.withdrawWithin(alice, address(token), 1, to);
        assertEq(received, 0);
        assertEq(debited, 0);
        assertEq(vault.balanceOf(alice, address(token)), 1, "kept booked");
    }

    /// @dev A paused token that also refuses zero transfers still reverts, for one unit and more
    function test_PausedRevertOnZeroTokenStillReverts() public {
        Round32PausableRevertOnZeroToken token = new Round32PausableRevertOnZeroToken();
        CollateralVault vault = _vaultHolding(token, 3);
        token.setPaused(true);
        vm.expectRevert(bytes("paused"));
        vault.withdrawWithin(alice, address(token), 1, to);
        vm.expectRevert(bytes("paused"));
        vault.withdrawWithin(alice, address(token), 3, to);
    }

    /// @dev The router's one-unit fund share of a token refusing zero transfers stays with the treasury
    ///      when it failed for want of tokens, and reverts when the token is paused
    function test_RouterOneUnitShareOfARevertOnZeroToken() public {
        Round32RevertOnZeroSurchargeToken token = new Round32RevertOnZeroSurchargeToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        FeeRouter router = new FeeRouter(address(token), address(fund), makeAddr("treasury"), ch, 10_000, 10_000);
        fund.setFeeRouter(address(router), true);
        token.mint(address(router), 1);
        vm.prank(ch);
        router.onTradeFee(1);
        assertEq(fund.totalReceived(), 0);
        assertEq(token.balanceOf(address(router)), 1, "stays with the treasury");

        Round32PausableRevertOnZeroToken paused = new Round32PausableRevertOnZeroToken();
        InsuranceFund fund2 = new InsuranceFund(address(paused), ch);
        FeeRouter router2 = new FeeRouter(address(paused), address(fund2), makeAddr("treasury"), ch, 10_000, 10_000);
        fund2.setFeeRouter(address(router2), true);
        paused.mint(address(router2), 1);
        paused.setPaused(true);
        vm.prank(ch);
        vm.expectRevert(bytes("paused"));
        router2.onTradeFee(1);
    }
}
