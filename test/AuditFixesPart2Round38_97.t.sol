// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";

/// @notice setCollateralParams only updates a registered token: it can no longer register one
///         silently (no CollateralRegistered event, deposits enabled at once, a permanent entry in
///         registeredTokens).
contract Round38Finding97Test is BaseTest {
    function _cfg(address token) internal pure returns (ICollateralVault.CollateralConfig memory) {
        return ICollateralVault.CollateralConfig({
            token: token,
            baseUnit: 1e6,
            haircutBps: 0,
            liqIncentiveBps: 100,
            cap: 0,
            accountCap: 0,
            enabled: true,
            depositPaused: false,
            withdrawPaused: false,
            oracleSymbol: "USDC"
        });
    }

    function _registeredCount() internal view returns (uint256 n) {
        while (true) {
            try vault.registeredTokens(n) returns (address) {
                n++;
            } catch {
                return n;
            }
        }
    }

    function test_SetCollateralParamsRefusesUnregisteredToken() public {
        MockERC20 stray = new MockERC20("Stray", "STRAY", 6);
        uint256 count = _registeredCount();
        vm.prank(admin);
        vm.expectRevert(bytes("CV: not registered"));
        vault.setCollateralParams(address(stray), _cfg(address(stray)));
        assertEq(_registeredCount(), count, "registeredTokens unchanged");
        assertEq(vault.getConfig(address(stray)).baseUnit, 0, "nothing stored");
        assertFalse(vault.isEnabled(address(stray)), "deposits not enabled");
    }

    /// Registration still goes through registerCollateral (with its event), after which updates work.
    function test_RegisterThenUpdate() public {
        MockERC20 tok = new MockERC20("Tok", "TOK", 6);
        uint256 count = _registeredCount();
        vm.startPrank(admin);
        vault.registerCollateral(_cfg(address(tok)));
        ICollateralVault.CollateralConfig memory cfg = _cfg(address(tok));
        cfg.haircutBps = 250;
        vault.setCollateralParams(address(tok), cfg);
        vm.stopPrank();
        assertEq(_registeredCount(), count + 1);
        assertEq(vault.getConfig(address(tok)).haircutBps, 250);
    }
}
