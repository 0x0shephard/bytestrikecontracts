// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";

/// @notice The fund's share of fees carries its sub-unit remainder from push to push, per ledger, so
///         splitting fees into small pushes cannot divert the fund's share to the treasury.
contract Round38Finding96Test is Test {
    address internal ch = makeAddr("clearinghouse");
    address internal treasury = makeAddr("treasury");

    MockERC20 internal token;
    InsuranceFund internal fund;
    FeeRouter internal router;

    function setUp() public {
        token = new MockERC20("Two decimals", "TWO", 2);
        fund = new InsuranceFund(address(token), ch);
        router = new FeeRouter(address(token), address(fund), treasury, ch, 5_000, 3_000);
        fund.setFeeRouter(address(router), true);
    }

    function _push(uint256 fee, bool liq) internal {
        token.mint(address(router), fee);
        vm.prank(ch);
        if (liq) router.onLiquidationPenalty(fee);
        else router.onTradeFee(fee);
    }

    /// The auditor's example: 100 one-unit trade fees at a 50% split give the fund 50, not 0.
    function test_SplitOneUnitPushesKeepFundShare() public {
        for (uint256 i = 0; i < 100; i++) _push(1, false);
        assertEq(fund.totalReceived(), 50, "fund gets half of the 100 units");
        assertEq(token.balanceOf(address(router)), 50, "treasury gets the other half");
        assertEq(router.tradeFundRemainder(), 0);
    }

    /// Each ledger carries its own remainder at its own split.
    function test_LedgersCarrySeparately() public {
        for (uint256 i = 0; i < 10; i++) _push(1, true);
        assertEq(fund.totalReceived(), 3, "30% of 10 units");
        assertEq(router.liqFundRemainder(), 0);
        _push(1, false);
        assertEq(router.tradeFundRemainder(), 5_000, "half a unit carried on the trade ledger");
        assertEq(fund.totalReceived(), 3);
        _push(1, false);
        assertEq(fund.totalReceived(), 4, "two half units make one");
    }

    /// Any split of a run of fees into pushes gives the fund what one push of their sum would.
    function testFuzz_SplittingNeverChangesFundShare(uint256[8] memory fees, uint16 bps) public {
        bps = uint16(bound(bps, 0, 10_000));
        vm.prank(router.owner());
        router.setSplits(bps, bps);
        uint256 total;
        for (uint256 i = 0; i < fees.length; i++) {
            uint256 f = bound(fees[i], 1, 1e9);
            total += f;
            _push(f, false);
        }
        assertEq(fund.totalReceived(), (total * bps) / 10_000, "same as one push of the sum");
        assertLt(router.tradeFundRemainder(), 10_000);
    }
}
