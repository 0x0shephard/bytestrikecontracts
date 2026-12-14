// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {vAMM} from "../src/vAMM.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Finding 71: the funding sensitivity is bounded to int256 and the funding magnitude is
/// formed unsigned and saturated at the hourly clamp, so an extreme kFundingX18 can neither make
/// accrual revert nor reverse who pays.
contract AuditFixesPart2Rescan71Test is BaseTest {
    uint256 internal constant ELAPSED = 10 minutes;

    function setUp() public override {
        super.setUp();
        fundAndDeposit(alice, 100_000e18);
        fundAndDeposit(bob, 100_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);
        clearingHouse.settleFunding(ETH_PERP, address(0));
    }

    function _clamp(uint256 indexX18) internal pure returns (uint256) {
        return FUNDING_MAX_BPS_PER_HOUR * ELAPSED * indexX18 / (1 hours * 10_000);
    }

    function test_SensitivityOutsideInt256IsRejected() public {
        vm.startPrank(admin);
        vm.expectRevert(bytes("kFunding too high"));
        vamm.setParams(0, FUNDING_MAX_BPS_PER_HOUR, uint256(1) << 255);
        vm.expectRevert(bytes("kFunding too high"));
        vamm.setParams(0, FUNDING_MAX_BPS_PER_HOUR, type(uint256).max);

        vAMM impl = new vAMM();
        vm.expectRevert(bytes("kFunding too high"));
        new ERC1967Proxy(
            address(impl),
            abi.encodeWithSelector(
                vAMM.initialize.selector, address(clearingHouse), address(oracle), INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE, LIQUIDITY_INDEX, VAMM_FEE_BPS, FUNDING_MAX_BPS_PER_HOUR, uint256(1) << 255
            )
        );
        vm.stopPrank();
    }

    function test_HugeSensitivityAccruesAtTheClampAndCanBeCorrected() public {
        vm.prank(admin);
        vamm.setParams(0, FUNDING_MAX_BPS_PER_HOUR, 1e60);

        uint256 index = vamm.cachedIndexPrice();
        assertGt(vamm.getMarkPrice(), index, "premium should be positive");
        uint256 longPayBefore = vamm.cumulativeLongPayPerUnitX18();
        uint256 shortPayBefore = vamm.cumulativeShortPayPerUnitX18();

        vm.warp(block.timestamp + ELAPSED);
        // The view and the settlement both work, and charge exactly the hourly clamp to longs
        assertEq(vamm.currentCumulativeLongPayPerUnitX18(), longPayBefore + _clamp(index));
        clearingHouse.settleFunding(ETH_PERP, address(0));
        assertEq(vamm.cumulativeLongPayPerUnitX18(), longPayBefore + _clamp(index), "longs not charged the clamp");
        assertEq(vamm.cumulativeShortPayPerUnitX18(), shortPayBefore, "shorts charged");

        // A corrective setParams flushes under the huge value first, and still succeeds
        vm.warp(block.timestamp + ELAPSED);
        vm.prank(admin);
        vamm.setParams(0, FUNDING_MAX_BPS_PER_HOUR, FUNDING_K);
        assertEq(vamm.kFundingX18(), FUNDING_K);
    }

    function test_LargestSensitivityKeepsThePaymentDirection() public {
        vm.prank(admin);
        vamm.setParams(0, FUNDING_MAX_BPS_PER_HOUR, uint256(type(int256).max));

        // Positive premium: longs pay
        uint256 index = vamm.cachedIndexPrice();
        uint256 longPayBefore = vamm.cumulativeLongPayPerUnitX18();
        uint256 shortPayBefore = vamm.cumulativeShortPayPerUnitX18();
        vm.warp(block.timestamp + ELAPSED);
        clearingHouse.settleFunding(ETH_PERP, address(0));
        assertEq(vamm.cumulativeLongPayPerUnitX18(), longPayBefore + _clamp(index));
        assertEq(vamm.cumulativeShortPayPerUnitX18(), shortPayBefore);

        // Negative premium (index above mark): shorts pay
        uint256 higher = vamm.getMarkPrice() + 20e18;
        setOraclePrice(higher);
        clearingHouse.settleFunding(ETH_PERP, address(0)); // refreshes the cached index
        assertEq(vamm.cachedIndexPrice(), higher);
        longPayBefore = vamm.cumulativeLongPayPerUnitX18();
        shortPayBefore = vamm.cumulativeShortPayPerUnitX18();
        vm.warp(block.timestamp + ELAPSED);
        clearingHouse.settleFunding(ETH_PERP, address(0));
        assertEq(vamm.cumulativeShortPayPerUnitX18(), shortPayBefore + _clamp(higher));
        assertEq(vamm.cumulativeLongPayPerUnitX18(), longPayBefore);
    }
}
