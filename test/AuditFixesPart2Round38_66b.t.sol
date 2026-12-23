// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Round38Finding66Test} from "./AuditFixesPart2Round38_66.t.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";

/// @notice #66: lossy sweeps follow the active owner. While an ownership handover is pending the
///         outgoing owner's levers are frozen, lossy sweeps included; the amount stays booked and the
///         new owner can move it once the handover settles.
contract Round38Finding66bTest is Round38Finding66Test {
    uint256 internal nowTs;

    function _accrueLossySurplus() internal {
        while (ch.fundingSurplus(MARKET) < SURCHARGE + 1) {
            nowTs += 1;
            vm.warp(nowTs);
            ch.settleFunding(MARKET, alice);
        }
    }

    function _openAndSkew() internal {
        nowTs = block.timestamp;
        vm.prank(bob);
        ch.openPosition(MARKET, false, 0.005e18, 0, nowTs);
        vm.prank(alice);
        ch.openPosition(MARKET, true, 0.15e18, 0, nowTs);
        vm.prank(admin);
        oracle.setPrice(99.1e18);
    }

    function test_OutgoingOwnerCannotSweepLossyDuringHandover() public {
        _openAndSkew();
        address newOwner = makeAddr("newOwner");
        vm.prank(admin);
        ch.transferOwnership(newOwner);

        _accrueLossySurplus();
        uint256 booked = ch.fundingSurplus(MARKET);
        uint256 burnedBefore = token.burned();

        vm.prank(admin);
        vm.expectRevert(ClearingHouseFunding.LossySweepNotOwner.selector);
        ch.sweepFundingSurplus(MARKET);

        vm.prank(newOwner);
        vm.expectRevert(ClearingHouseFunding.LossySweepNotOwner.selector);
        ch.sweepFundingSurplus(MARKET);

        assertEq(ch.fundingSurplus(MARKET), booked, "surplus stays booked");
        assertEq(token.burned(), burnedBefore, "nothing burned");

        vm.prank(newOwner);
        ch.acceptOwnership();

        vm.prank(newOwner);
        ch.sweepFundingSurplus(MARKET);
        assertEq(ch.fundingSurplus(MARKET), 0, "new owner sweeps once settled");
    }
}
