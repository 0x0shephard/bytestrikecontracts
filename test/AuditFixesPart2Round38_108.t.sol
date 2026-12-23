// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";

/// @dev Takes 10% of every transfer from the sender on top of the amount and also spends that
///      surcharge out of the spender's allowance, so a spender cannot burn past its approval. Reports a
///      balance shortage with OpenZeppelin 5's ERC20InsufficientBalance naming the sender.
contract Round38_108AllowanceSurchargeToken is MockERC20 {
    constructor() MockERC20("AllowanceSurcharge", "AS10", 6) {}

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        _spendAllowance(from, msg.sender, value + value / 10);
        _transfer(from, to, value);
        return true;
    }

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

/// @notice The fund's pull is approved without limit and reset afterwards, so a token that spends its
///         surcharge from the allowance neither reverts the push nor leaves an allowance behind.
contract Round38Finding108Test is Test {
    address internal ch = makeAddr("clearinghouse");
    address internal treasury = makeAddr("treasury");

    Round38_108AllowanceSurchargeToken internal token;
    InsuranceFund internal fund;
    FeeRouter internal router;

    function setUp() public {
        token = new Round38_108AllowanceSurchargeToken();
        fund = new InsuranceFund(address(token), ch);
        router = new FeeRouter(address(token), address(fund), treasury, ch, 5_000, 10_000);
        fund.setFeeRouter(address(router), true);
    }

    /// A share whose surcharge the treasury's part absorbs goes through whole.
    function test_TradeFeePushPullsWholeShare() public {
        token.mint(address(router), 1_000);
        vm.prank(ch);
        router.onTradeFee(1_000);
        assertEq(fund.totalReceived(), 500, "fund pulled its whole share");
        assertEq(token.balanceOf(address(router)), 450, "treasury keeps the rest after the surcharge");
        assertEq(token.allowance(address(router), address(fund)), 0, "no allowance left");
    }

    /// A 100% split whose share and surcharge do not fit the fee is sized by the budgeted transfer
    /// (every probe is a real pull through the allowance) instead of reverting on the allowance.
    function test_FullSplitPushIsSizedNotReverted() public {
        token.mint(address(router), 1_000);
        vm.prank(ch);
        router.onLiquidationPenalty(1_000);
        // 909 (costing 999) then 1 more (costing 1): the most the fee can deliver with its surcharges
        assertEq(fund.totalReceived(), 910, "largest pull that fits the fee with its surcharges");
        assertEq(token.balanceOf(address(router)), 0, "router spent exactly the fee");
        assertEq(token.allowance(address(router), address(fund)), 0, "no allowance left");
    }

    function testFuzz_PushesNeverRevertOnAllowance(uint256 fee, bool liq) public {
        fee = bound(fee, 1, 1e15);
        token.mint(address(router), fee);
        vm.prank(ch);
        if (liq) router.onLiquidationPenalty(fee);
        else router.onTradeFee(fee);
        assertLe(fee - token.balanceOf(address(router)), fee);
        assertEq(token.allowance(address(router), address(fund)), 0, "no allowance left");
    }
}
