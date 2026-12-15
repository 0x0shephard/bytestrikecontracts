// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";

/// @notice Finding 89: openPosition and closePosition exist only with a deadline. The forms without
///         one (4-argument open, 3-argument close) are gone from ClearingHouse and IClearingHouse,
///         so no trade can execute later than its sender allowed.
contract AuditFixesPart2Round33_89Test is BaseTest {
    uint128 internal constant SIZE = 1e18;

    bytes4 internal constant OLD_OPEN = bytes4(keccak256("openPosition(bytes32,bool,uint128,uint256)"));
    bytes4 internal constant OLD_CLOSE = bytes4(keccak256("closePosition(bytes32,uint128,uint256)"));

    function setUp() public override {
        super.setUp();
        fundAndDeposit(alice, 20_000e18);
    }

    /// @dev The interface's only open and close selectors are the ones taking a deadline.
    function test_InterfaceSelectorsTakeDeadline() public pure {
        assertEq(
            IClearingHouse.openPosition.selector,
            bytes4(keccak256("openPosition(bytes32,bool,uint128,uint256,uint256)"))
        );
        assertEq(
            IClearingHouse.closePosition.selector, bytes4(keccak256("closePosition(bytes32,uint128,uint256,uint256)"))
        );
        assertTrue(IClearingHouse.openPosition.selector != OLD_OPEN);
        assertTrue(IClearingHouse.closePosition.selector != OLD_CLOSE);
    }

    /// @dev A call with the old open selector fails and opens nothing.
    function test_OldOpenSelectorFails() public {
        uint256 balance = getCollateralBalance(alice);
        vm.prank(alice);
        (bool ok,) = address(clearingHouse).call(abi.encodeWithSelector(OLD_OPEN, ETH_PERP, true, SIZE, uint256(0)));
        assertFalse(ok);
        assertEq(getPosition(alice).size, 0);
        assertEq(getCollateralBalance(alice), balance);
    }

    /// @dev A call with the old close selector fails and leaves the position open.
    function test_OldCloseSelectorFails() public {
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, vm.getBlockTimestamp());
        vm.prank(alice);
        (bool ok,) = address(clearingHouse).call(abi.encodeWithSelector(OLD_CLOSE, ETH_PERP, SIZE, uint256(0)));
        assertFalse(ok);
        assertEq(getPosition(alice).size, int256(uint256(SIZE)));
    }

    function test_OpenAfterDeadlineReverts() public {
        uint256 deadline = vm.getBlockTimestamp() + 60;
        vm.warp(deadline + 1);
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.DeadlineExpired.selector);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, deadline);
        assertEq(getPosition(alice).size, 0);
    }

    function test_CloseAfterDeadlineReverts() public {
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, vm.getBlockTimestamp());
        uint256 deadline = vm.getBlockTimestamp() + 60;
        vm.warp(deadline + 1);
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.DeadlineExpired.selector);
        clearingHouse.closePosition(ETH_PERP, SIZE, 0, deadline);
        assertEq(getPosition(alice).size, int256(uint256(SIZE)));
    }

    /// @dev Open and close both execute at their deadline.
    function test_OpenAndCloseAtDeadlineExecute() public {
        uint256 deadline = vm.getBlockTimestamp() + 60;
        vm.warp(deadline);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, deadline);
        assertEq(getPosition(alice).size, int256(uint256(SIZE)));
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, SIZE, 0, deadline);
        assertEq(getPosition(alice).size, 0);
    }
}
