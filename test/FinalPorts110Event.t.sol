// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {BaseTest} from "./BaseTest.sol";

/// #110: CollateralDeposited reports what the depositor's vault balance grew by, also at a loss index
/// below 1e27 where the minted shares can be worth a unit less than the tokens received.
contract FinalPorts110EventTest is BaseTest {
    bytes32 internal constant COLLATERAL_DEPOSITED = keccak256("CollateralDeposited(address,address,uint256)");

    function _eventAmount(Vm.Log[] memory logs) internal view returns (uint256 amt, uint256 n) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(clearingHouse) && logs[i].topics[0] == COLLATERAL_DEPOSITED) {
                amt = abi.decode(logs[i].data, (uint256));
                n++;
            }
        }
    }

    function _lowerLossIndex() internal {
        fundAndDeposit(bob, 3_333 * USDC_UNIT + 7);
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), 1_111 * USDC_UNIT + 3);
    }

    function test_DepositEventMatchesBalanceGrowth() public {
        _lowerLossIndex();
        uint256[4] memory amts = [uint256(USDC_UNIT + 1), 12_345_679, 1_000_003, 777 * USDC_UNIT + 1];
        for (uint256 i = 0; i < amts.length; i++) {
            usdc.mint(alice, amts[i]);
            vm.prank(alice);
            usdc.approve(address(vault), amts[i]);
            uint256 before = vault.balanceOf(alice, address(usdc));
            vm.recordLogs();
            vm.prank(alice);
            clearingHouse.deposit(address(usdc), amts[i]);
            (uint256 amt, uint256 n) = _eventAmount(vm.getRecordedLogs());
            assertEq(n, 1);
            assertEq(amt, vault.balanceOf(alice, address(usdc)) - before, "event != balance growth");
        }
    }
}
