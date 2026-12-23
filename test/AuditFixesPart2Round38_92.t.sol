// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";

/// @dev Takes 10% of every transfer from the sender on top of the amount; reports a shortage with
///      OpenZeppelin 5's ERC20InsufficientBalance naming the sender.
contract Round38_92SurchargeToken is MockERC20 {
    constructor() MockERC20("Surcharge10", "S10", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value / 10;
            uint256 bal = balanceOf(from);
            if (bal < value + fee) revert ERC20InsufficientBalance(from, bal, value + fee);
            if (fee > 0) super._update(from, address(0), fee);
        }
        super._update(from, to, value);
    }
}

/// @notice A fee push may only spend the fee it routes: the fund's pull and its surcharge never draw on
///         the treasury's earlier, unwithdrawn fees held in the same router balance.
contract Round38Finding92Test is Test {
    address internal ch = makeAddr("clearinghouse");
    address internal treasury = makeAddr("treasury");

    Round38_92SurchargeToken internal token;
    InsuranceFund internal fund;
    FeeRouter internal router;

    function setUp() public {
        token = new Round38_92SurchargeToken();
        fund = new InsuranceFund(address(token), ch);
        // 50% of trade fees to the fund, 100% of liquidation penalties to the fund
        router = new FeeRouter(address(token), address(fund), treasury, ch, 5_000, 10_000);
        fund.setFeeRouter(address(router), true);
    }

    function _trade(uint256 fee) internal {
        token.mint(address(router), fee);
        vm.prank(ch);
        router.onTradeFee(fee);
    }

    function _penalty(uint256 fee) internal {
        token.mint(address(router), fee);
        vm.prank(ch);
        router.onLiquidationPenalty(fee);
    }

    /// The auditor's sequence: 900 units of treasury fees, then nine 1,000-unit penalties fully routed
    /// to the fund. Each penalty's pull is cut so that it and its surcharges fit the 1,000 delivered
    /// (909 costing 999, then 1 more costing 1); the treasury's 900 stay.
    function test_TreasuryReservesSurviveFullFundSplitPushes() public {
        _trade(2_000);
        assertEq(token.balanceOf(address(router)), 900, "treasury keeps 900 of the trade fee");

        for (uint256 i = 0; i < 9; i++) {
            uint256 before = token.balanceOf(address(router));
            _penalty(1_000);
            assertEq(token.balanceOf(address(router)), before, "push spends exactly its own 1,000");
        }
        assertEq(token.balanceOf(address(router)), 900, "earlier treasury fees intact");
        assertEq(fund.totalReceived(), 1_000 + 9 * 910, "fund got what fit each fee");
    }

    /// The direct pull of the whole share is gone too: even when the router holds enough to pay the
    /// share and its surcharge, a push never loses more than the fee it routes.
    function test_PushNeverLosesMoreThanItsFee() public {
        token.mint(address(router), 1_000_000); // earlier treasury fees
        uint256 reserves = token.balanceOf(address(router));
        _penalty(1_000);
        assertLe(reserves + 1_000 - token.balanceOf(address(router)), 1_000, "loss within the fee");
        assertGe(token.balanceOf(address(router)), reserves, "reserves untouched");
    }

    /// The routed event's treasury part is the fee less what the router lost (not less what the fund
    /// got), so it matches what the router keeps.
    function test_TreasuryPartIsFeeLessLoss() public {
        token.mint(address(router), 100);
        vm.prank(ch);
        router.onTradeFee(100);
        // share 50 costs 55; the treasury keeps 45
        assertEq(token.balanceOf(address(router)), 45);
        assertEq(fund.totalReceived(), 50);
    }

    function testFuzz_ReservesNeverSpent(uint256 reserves, uint256 fee, bool liq) public {
        reserves = bound(reserves, 0, 1e12);
        fee = bound(fee, 1, 1e12);
        token.mint(address(router), reserves);
        token.mint(address(router), fee);
        vm.prank(ch);
        if (liq) router.onLiquidationPenalty(fee);
        else router.onTradeFee(fee);
        assertGe(token.balanceOf(address(router)), reserves, "earlier reserves never spent");
    }
}
