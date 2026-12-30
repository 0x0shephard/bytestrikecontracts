// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";

contract SideCapBlocksTowardIndexArbitrage is BaseTest {
    function test_PoC_SideCapBlocksTowardIndexArbitrage() public {
        address carol = makeAddr("carol");
        fundAndDeposit(alice, 500_000 * USDC_UNIT);
        fundAndDeposit(bob, 500_000 * USDC_UNIT);
        fundAndDeposit(carol, 500_000 * USDC_UNIT);

        // Configure maxGrossOI = 20 ETH, maxNetOI = 10 ETH so per-side bound B = (20 + 10) / 2 = 15 ETH
        vm.prank(admin);
        clearingHouse.setOpenInterestCaps(ETH_PERP, 20e18, 10e18);

        // Alice opens 10 ETH long at $2,000 index, pushing mark above $2,040
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        uint256 markAfterLong = vamm.getMarkPrice();
        assertGt(markAfterLong, INITIAL_ETH_PRICE);

        // Index drops to $1,900 so shorts move mark strictly toward index without crossing
        oracle.setPrice(1900e18);

        // Bob opens 15 ETH short (reaches exact per-side cap B = 15 ETH while gross = 25 > 20)
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 15e18, 0, block.timestamp);
        uint256 markAfterShort = vamm.getMarkPrice();
        assertGt(markAfterShort, 1900e18);
        assertLt(markAfterShort, markAfterLong);
        assertEq(clearingHouse.totalShortOI(ETH_PERP), 15e18);

        // Carol attempts a 1 ETH short that moves mark strictly toward index without crossing
        // Under the per-side cap (2 * 16 > 20 + 10), checkOpenInterestCaps reverts ExceedsMaxGrossOI
        vm.prank(carol);
        vm.expectRevert(ClearingHouse.ExceedsMaxGrossOI.selector);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);
    }
}
