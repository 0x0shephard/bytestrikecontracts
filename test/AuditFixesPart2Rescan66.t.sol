// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";

/// @dev Burns an extra 2% from the sender on every transfer; the recipient gets the full amount.
contract SenderSurchargeToken is MockERC20 {
    constructor() MockERC20("Surcharge", "SUR", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (from != address(0) && to != address(0)) super._update(from, address(0), value * 2 / 100);
    }
}

/// @notice Finding 66: a withdrawal debits what the vault actually lost, so a token that takes a
/// sender-side surcharge cannot leave the remaining claims underbacked.
contract AuditFixesPart2Rescan66Test is Test {
    CollateralVault internal vault;
    SenderSurchargeToken internal token;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    uint256 internal constant UNIT = 1e6;

    function setUp() public {
        vault = new CollateralVault();
        // the test plays the ClearingHouse, which must name the vault (CollateralVault.setClearinghouse)
        vm.mockCall(address(this), abi.encodeWithSignature("vault()"), abi.encode(address(vault)));
        vault.setClearinghouse(address(this)); // the test plays the ClearingHouse
        token = new SenderSurchargeToken();
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(token),
                baseUnit: UNIT,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "SUR"
            })
        );
        _deposit(alice);
        _deposit(bob);
    }

    function _deposit(address user) internal {
        token.mint(user, 102 * UNIT); // 100 deposited, 2 burned from the depositor by the surcharge
        vm.prank(user);
        token.approve(address(vault), type(uint256).max);
        assertEq(vault.deposit(address(token), 100 * UNIT, user), 100 * UNIT);
    }

    function _claims() internal view returns (uint256) {
        return vault.balanceOf(alice, address(token)) + vault.balanceOf(bob, address(token));
    }

    function test_SurchargeIsDebitedFromTheWithdrawingAccount() public {
        assertEq(token.balanceOf(address(vault)), 200 * UNIT);

        // Alice's claim cannot cover 100 plus the 2 the token burns from the vault
        vm.expectRevert(bytes("CV: surcharge exceeds balance"));
        vault.withdrawFor(alice, address(token), 100 * UNIT, alice);

        // She withdraws 98: the vault loses 98 + 1.96, all of it debited from her
        uint256 received = vault.withdrawFor(alice, address(token), 98 * UNIT, alice);
        assertEq(received, 98 * UNIT);
        assertEq(vault.balanceOf(alice, address(token)), 100 * UNIT - 98 * UNIT - 1_960_000);
        assertEq(vault.balanceOf(bob, address(token)), 100 * UNIT, "bob's claim changed");
        assertEq(token.balanceOf(address(vault)), _claims(), "claims underbacked");

        // Bob can still take out everything his claim covers
        vault.withdrawFor(bob, address(token), 98 * UNIT, bob);
        assertEq(token.balanceOf(bob), 98 * UNIT);
        assertEq(token.balanceOf(address(vault)), _claims(), "claims underbacked after bob");
    }

    function test_PlainTokenWithdrawalIsUnchanged() public {
        MockERC20 plain = new MockERC20("Plain", "PLN", 6);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(plain),
                baseUnit: UNIT,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "PLN"
            })
        );
        plain.mint(alice, 100 * UNIT);
        vm.prank(alice);
        plain.approve(address(vault), type(uint256).max);
        vault.deposit(address(plain), 100 * UNIT, alice);
        assertEq(vault.withdrawFor(alice, address(plain), 100 * UNIT, alice), 100 * UNIT);
        assertEq(vault.balanceOf(alice, address(plain)), 0);
        assertEq(plain.balanceOf(address(vault)), 0);
    }
}
