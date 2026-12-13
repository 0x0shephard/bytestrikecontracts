// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Oracle} from "src/Oracle/Oracle.sol";

/// @dev Chainlink-style feed with a round history; each pushed round is stamped with the current time.
contract Round32Feed25 {
    struct Round {
        int256 answer;
        uint256 at;
    }

    mapping(uint80 => Round) internal rounds;
    uint80 public latestId;
    int192 public constant minAnswer = 1e6;
    int192 public constant maxAnswer = 1e10;

    function push(int256 answer) external {
        latestId++;
        rounds[latestId] = Round(answer, block.timestamp);
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function aggregator() external view returns (address) {
        return address(this);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        Round memory r = rounds[latestId];
        return (latestId, r.answer, r.at, r.at, latestId);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        require(id > 0 && id <= latestId, "no round");
        Round memory r = rounds[id];
        return (id, r.answer, r.at, r.at, id);
    }
}

/// @dev priceResumedAt judges every round gap under the stale period in force when the gap was read,
///      so a later change of the period never reports a recovery the price never had, nor drops one
///      it had.
contract AuditFixesPart2Round32_25Test is Test {
    uint256 internal constant WINDOW = 30 minutes;
    Oracle internal quoteOracle;
    Round32Feed25 internal feed;

    function setUp() public {
        vm.warp(1_000_000);
        quoteOracle = new Oracle();
        feed = new Round32Feed25();
        feed.push(1e8);
        quoteOracle.setPriceFeed("USDC", address(feed));
        quoteOracle.setPriceStalePeriodForToken("USDC", 1 days);
    }

    /// @dev Inverted PoC: lowering the period after a gap the old period read as live reports nothing
    function test_LoweringTheStalePeriodDoesNotReportARecovery() public {
        vm.warp(vm.getBlockTimestamp() + 170 minutes);
        feed.push(1e8);
        uint256 roundBAt = vm.getBlockTimestamp();
        vm.warp(roundBAt + 10 minutes);

        assertEq(quoteOracle.getPrice("USDC"), 1e18);
        assertEq(quoteOracle.priceResumedAt("USDC", WINDOW), 0);

        quoteOracle.setPriceStalePeriodForToken("USDC", 1 hours);
        assertEq(quoteOracle.getPrice("USDC"), 1e18);
        assertEq(quoteOracle.priceUnavailableSince("USDC"), 0);
        assertEq(quoteOracle.priceResumedAt("USDC", WINDOW), 0, "no recovery for a gap read as live");

        // the record kept by the setter and by anyone calling recordPriceResume stays empty too
        quoteOracle.recordPriceResume("USDC");
        assertEq(quoteOracle.priceRestoredAt("USDC"), 0);
    }

    /// @dev A gap that was an outage under the period in force then stays one after a raise
    function test_RaisingTheStalePeriodKeepsTheRoundRecovery() public {
        quoteOracle.setPriceStalePeriodForToken("USDC", 1 hours);
        vm.warp(vm.getBlockTimestamp() + 90 minutes);
        feed.push(1e8);
        uint256 roundBAt = vm.getBlockTimestamp();
        vm.warp(roundBAt + 5 minutes);
        assertEq(quoteOracle.priceResumedAt("USDC", WINDOW), roundBAt);

        quoteOracle.setPriceStalePeriodForToken("USDC", 1 days);
        assertEq(quoteOracle.priceResumedAt("USDC", WINDOW), roundBAt, "the outage the round ended is kept");
    }

    /// @dev A period lowered inside a gap makes the rest of the gap an outage: the round ends it
    function test_LoweringInsideAGapMakesTheRoundARecovery() public {
        vm.warp(vm.getBlockTimestamp() + 90 minutes);
        // the price is stale under one hour from here on
        quoteOracle.setPriceStalePeriodForToken("USDC", 1 hours);
        vm.expectRevert();
        quoteOracle.getPrice("USDC");
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        feed.push(1e8);
        uint256 roundBAt = vm.getBlockTimestamp();
        vm.warp(roundBAt + 5 minutes);
        assertEq(quoteOracle.priceResumedAt("USDC", WINDOW), roundBAt);
    }

    /// @dev A round landing while the price is disabled is not a recovery: re-enabling it is
    function test_DisabledGapIsRecoveredByTheReenable() public {
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        quoteOracle.setPriceStalePeriodForToken("USDC", 0);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        feed.push(1e8);
        uint256 roundBAt = vm.getBlockTimestamp();
        vm.warp(roundBAt + 5 minutes);
        uint256 reenabledAt = vm.getBlockTimestamp();
        quoteOracle.setPriceStalePeriodForToken("USDC", 1 days);
        vm.warp(reenabledAt + 1 minutes);
        assertEq(quoteOracle.priceResumedAt("USDC", WINDOW), reenabledAt);
    }
}
