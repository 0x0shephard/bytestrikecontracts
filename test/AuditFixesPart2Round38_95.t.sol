// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";

/// @notice Audit finding 95, round 38: setRiskParams bounds the initial margin above maintenance and
///         at most 100%, which also bounds maintenance and the liquidation penalty below 100%.
contract Round38Finding95Test is BaseTest {
    /// An initial margin equal to maintenance leaves a fresh position no buffer.
    function test_RejectsImrEqualToMmr() public {
        vm.prank(admin);
        vm.expectRevert(ClearingHouse.IMRBelowMMR.selector);
        clearingHouse.setRiskParams(ETH_PERP, 500, 500, 150, PENALTY_CAP, 0, 0);
    }

    /// The issue's example: a penalty above 100% of notional with an inflated maintenance margin.
    function test_RejectsOversizedParams() public {
        vm.startPrank(admin);
        vm.expectRevert(ClearingHouse.RiskParamsOutOfRange.selector);
        clearingHouse.setRiskParams(ETH_PERP, 20_000, 15_000, 14_000, 0, 0, 0);
        vm.expectRevert(ClearingHouse.RiskParamsOutOfRange.selector);
        clearingHouse.setRiskParams(ETH_PERP, 10_001, 500, 150, PENALTY_CAP, 0, 0);
        vm.stopPrank();
    }

    /// The bounds themselves are accepted.
    function test_AcceptsBoundaryParams() public {
        vm.startPrank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 10_000, 9_999, 150, PENALTY_CAP, 0, 0);
        clearingHouse.setRiskParams(ETH_PERP, 251, 250, 150, PENALTY_CAP, 0, 0);
        vm.stopPrank();
    }
}
