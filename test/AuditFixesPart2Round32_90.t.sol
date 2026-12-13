// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";

/// @notice Finding 90: CollateralVault.setCollateralParams and registerCollateral keep a registered
///         token's stored pause flags, so a parameter update composed before an emergency setPause
///         cannot lift it. Only setPause changes the flags.
contract AuditFixesPart2Round32_90Test is BaseTest {
    event CollateralParamsUpdated(
        address indexed token,
        uint256 baseUnit,
        uint16 haircutBps,
        uint16 liqIncentiveBps,
        uint256 cap,
        uint256 accountCap,
        bool enabled,
        bool depositPaused,
        bool withdrawPaused,
        string oracleSymbol
    );

    function test_StaleParamsUpdateDoesNotLiftAnEmergencyPause() public {
        fundAndDeposit(alice, 1_000 * USDC_UNIT);
        // an update composed from the config as it stood (both flags false)
        ICollateralVault.CollateralConfig memory queued = vault.getConfig(address(usdc));
        queued.haircutBps = 100;

        vm.startPrank(admin);
        vault.setPause(address(usdc), true, true);
        vm.expectEmit(true, false, false, true, address(vault));
        emit CollateralParamsUpdated(
            address(usdc), queued.baseUnit, 100, queued.liqIncentiveBps, queued.cap, queued.accountCap,
            queued.enabled, true, true, queued.oracleSymbol
        );
        vault.setCollateralParams(address(usdc), queued);
        vm.stopPrank();

        assertTrue(vault.isDepositPaused(address(usdc)), "deposit pause lifted");
        assertTrue(vault.isWithdrawPaused(address(usdc)), "withdraw pause lifted");
        assertEq(vault.getConfig(address(usdc)).haircutBps, 100, "the other parameters still change");

        vm.prank(alice);
        vm.expectRevert("CV: withdrawals paused");
        clearingHouse.withdraw(address(usdc), 1 * USDC_UNIT);
    }

    function test_ReRegisteringKeepsThePauseFlags() public {
        ICollateralVault.CollateralConfig memory queued = vault.getConfig(address(usdc));
        vm.startPrank(admin);
        vault.setPause(address(usdc), false, true);
        vault.registerCollateral(queued);
        assertFalse(vault.isDepositPaused(address(usdc)));
        assertTrue(vault.isWithdrawPaused(address(usdc)));

        // a supplied pause is not applied either: pausing goes through setPause
        queued.depositPaused = true;
        queued.withdrawPaused = false;
        vault.setCollateralParams(address(usdc), queued);
        assertFalse(vault.isDepositPaused(address(usdc)));
        assertTrue(vault.isWithdrawPaused(address(usdc)));

        vault.setPause(address(usdc), false, false);
        vm.stopPrank();
        assertFalse(vault.isWithdrawPaused(address(usdc)));
    }

    function test_FirstRegistrationTakesTheSuppliedFlags() public {
        MockERC20 fresh = new MockERC20("Fresh", "FRS", 18);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.token = address(fresh);
        cfg.depositPaused = true;
        cfg.withdrawPaused = false;
        vm.prank(admin);
        vault.registerCollateral(cfg);
        assertTrue(vault.isDepositPaused(address(fresh)));
        assertFalse(vault.isWithdrawPaused(address(fresh)));
    }
}
