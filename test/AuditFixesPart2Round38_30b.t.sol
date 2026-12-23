// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";

/// @notice #30: an InsuranceFund owner that is also an authorized payout caller cannot start an ownership
///         transfer, so it cannot keep drawing on the fund through payout while the handover freezes
///         setAuthorized. Once deauthorized, the transfer starts.
contract Round38Finding30bTest is Test {
    address internal oldOwner = makeAddr("oldOwner");
    address internal newOwner = makeAddr("newOwner");
    address internal ch = makeAddr("clearingHouse");
    InsuranceFund internal fund;

    function setUp() public {
        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 18);
        vm.prank(oldOwner);
        fund = new InsuranceFund(address(usdc), ch);
    }

    function test_AuthorizedOwnerCannotStartTransfer() public {
        vm.startPrank(oldOwner);
        fund.setAuthorized(oldOwner, true);
        vm.expectRevert(bytes("IF: owner is authorized"));
        fund.transferOwnership(newOwner);

        fund.setAuthorized(oldOwner, false);
        fund.transferOwnership(newOwner);
        vm.stopPrank();
        assertEq(fund.pendingOwner(), newOwner);
    }
}

import {BaseTest} from "./BaseTest.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";

/// @notice #30: a ClearingHouse owner that whitelisted itself as a liquidator cannot start an ownership
///         transfer; it removes itself first, as the key cutover does with OLD_LIQUIDATOR.
contract Round38Finding30bLiquidatorTest is BaseTest {
    function test_WhitelistedOwnerCannotStartTransfer() public {
        address newOwner = makeAddr("newOwner");
        vm.startPrank(admin);
        clearingHouse.setWhitelistedLiquidator(admin, true);
        vm.expectRevert(ClearingHouse.OwnerIsLiquidator.selector);
        clearingHouse.transferOwnership(newOwner);

        clearingHouse.setWhitelistedLiquidator(admin, false);
        clearingHouse.transferOwnership(newOwner);
        vm.stopPrank();
        assertEq(clearingHouse.pendingOwner(), newOwner);
    }
}
