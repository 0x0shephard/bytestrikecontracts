// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Issue1Deploy} from "../Issue1Deploy.sol";
import {InvariantHandler} from "../InvariantHandler.sol";

/// @notice Harness regression (FUND-1 "pot 0 is 0 ghost 3351"): forge's recordLogs keeps the logs of
///         a call that reverted. An open on a market of an account that also holds a position on a
///         paused market settles the account's funding (a FundingPotMoved of +3351 into market 0's
///         pot) and then reverts MarketNotActive; the handler booked the reverted pot move on its
///         ghost pot. The handler now drops the recorded logs in every catch of a protocol call.
///         Calls (funded mode): collude, restoreMark, pause(market 2), open, warp, open (reverts).
contract HandlerRevertedCallLogsTest is Issue1Deploy {
    InvariantHandler internal handler;

    function _funded() internal pure override returns (bool) {
        return true;
    }

    function _noGap() internal pure override returns (bool) {
        return false;
    }

    function setUp() public {
        _deploy();
        handler = new InvariantHandler(sys);
    }

    function _call(uint256 sender, bytes memory data) internal {
        vm.prank(address(uint160(sender)));
        (bool ok,) = address(handler).call(data);
        assertTrue(ok, "handler call reverted");
    }

    function test_revertedOpen_doesNotMoveGhostPot() public {
        _call(11091, hex"90f51d380000310d2fb2c7e1df79ec7c6da603b9459407ceac58fe8212f0a68219df4f19000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000020000000000000000000000000000000000000000000000000000000000000000");
        _call(12851, hex"502fab2300000000000000000000000000000000000000437a0e855a9fd5254ec8eabd1e");
        _call(8327, hex"93578b040000000000000000000000000000000000000000000000000000000000000c380000000000000000000000000000000000000000000000000000000000000001");
        _call(9011, hex"28c86dc200000000009c2fe6927908fd4e64c5f37c61037cd7356726f8ca0015177b432e0000000000000000000000000000057e5e34c5352b55024ef2bc307b8729d902000000000000000000000000000000000000000000000000000000000000000000000000daebe81288998c1f1eaae78ca32833acbec715ce373f75b4454df3640000000000000000000000000000000000000000000000000000000000000003");
        _call(5011, hex"e5d6bf020e9e97da72c86b39c89a9eda29556a7eb5e1932ce74d485f462b526beef27f30");
        _call(1139, hex"28c86dc2000000000000000000000000000021ffacb69e50199786370540524d2a70edf20000000000000000000a6d3c04412c0d7906d10e855e4a24d5ad32c568ef0773000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000612eaa1100000000000000000000000000000000000000000000000005763bffc5fb5886");
        assertEq(handler.failCount(), 0, handler.firstFailure());
        for (uint256 m = 0; m < 3; m++) {
            assertEq(handler.gPot(m), int256(sys.ch.fundingPot(handler.marketId(m))), "ghost pot != pot");
        }
    }
}
