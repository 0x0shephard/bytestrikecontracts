// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Oracle} from "../src/Oracle/Oracle.sol";
import {Round38PhaseProxyFeed} from "./AuditFixesPart2Round38_25.t.sol";

/// @dev Forwards to a phase proxy model; `broken` makes latestRoundData revert (a proxy pointed at an
///      aggregator with no data yet, a feed mid-migration).
contract Round38bFlakyProxy {
    Round38PhaseProxyFeed public inner;
    bool public broken;

    constructor(Round38PhaseProxyFeed inner_) {
        inner = inner_;
    }

    function setBroken(bool b) external {
        broken = b;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        require(!broken, "No data present");
        return inner.latestRoundData();
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        return inner.getRoundData(id);
    }

    function phaseAggregators(uint16 p) external view returns (address) {
        return inner.phaseAggregators(p);
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function aggregator() external view returns (address) {
        return address(inner);
    }
}

/// @notice #25: an unreadable feed phase is never stored, so a call to the permissionless
///         recordPriceResume while the proxy cannot answer latestRoundData leaves the phase memory intact,
///         and an aggregator confirmed later with rounds collected before still opens the reaction window.
contract Round38Finding25bTest is Test {
    function test_UnreadablePhaseIsNotStored() public {
        vm.warp(1_000_000);
        Round38PhaseProxyFeed f = new Round38PhaseProxyFeed(true);
        f.push(1e8);
        Round38bFlakyProxy p = new Round38bFlakyProxy(f);
        Oracle o = new Oracle();
        o.setPriceFeed("USDC", address(p));
        o.setPriceStalePeriodForToken("USDC", 10 minutes);
        assertEq(o.lastSeenPhase("USDC"), 1);

        vm.warp(vm.getBlockTimestamp() + 3 hours);
        p.setBroken(true);
        o.recordPriceResume("USDC");
        assertEq(o.lastSeenPhase("USDC"), 1, "phase memory kept");
        p.setBroken(false);

        f.upgradePhase(1);
        for (uint256 i = 24; i > 0; i--) {
            f.pushAt(1e8, vm.getBlockTimestamp() - i * 5 minutes);
        }
        f.push(1e8);
        assertEq(o.priceResumedAt("USDC", 30 minutes), vm.getBlockTimestamp(), "reaction window opens");
    }
}
