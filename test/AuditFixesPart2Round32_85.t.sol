// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {DeployBytestrike} from "../script/DeployBytestrike.s.sol";
import {DeploySepoliaH100} from "../script/DeploySepoliaH100.s.sol";
import {DeployWithMocks} from "../script/DeployWithMocks.s.sol";
import {Oracle} from "../src/Oracle/Oracle.sol";

/// @dev A Chainlink price feed whose latest round is always current
contract LivePriceFeed85 {
    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, 1e8, block.timestamp, block.timestamp, 1);
    }
}

/// @dev A sequencer uptime feed reporting the sequencer up for a long time
contract UpSequencerFeed85 {
    function decimals() external pure returns (uint8) {
        return 0;
    }

    function latestRoundData() external pure returns (uint80, int256, uint256, uint256, uint80) {
        return (1, 0, 1, 1, 1);
    }
}

contract DeployBytestrikeHarness85 is DeployBytestrike {
    function deployOracle(Config memory config) external returns (Oracle) {
        return _deployOracle(config);
    }
}

/// @notice Finding 85: the deployment configuration is chosen by chain id, carries the Arbitrum One
/// sequencer uptime feed, refuses an L2 without one, and the deployment sets it on the Oracle. Scripts
/// that deploy an Oracle without the feed, or mock price oracles, refuse production chains.
contract AuditFixesPart2Round32_85Test is Test {
    DeployBytestrikeHarness85 internal deploy;

    function setUp() public {
        deploy = new DeployBytestrikeHarness85();
        vm.setEnv("ETH_STALE_PERIOD", "3600");
        vm.setEnv("USDC_STALE_PERIOD", "86400");
        vm.setEnv("BTC_STALE_PERIOD", "3600");
    }

    function test_Finding85_arbitrumOneConfigHasSequencerFeed() public view {
        DeployBytestrike.Config memory c = deploy.getConfigForChain(42161);
        assertEq(c.priceFeeds.sequencerUptimeFeed, 0xFdB631F5EE196F0ed6FAa767959853A9F217697D);
        assertEq(c.priceFeeds.usdcStalePeriod, 86400, "stale period read from the environment");
        // Sepolia is an L1: no feed needed
        assertEq(deploy.getConfigForChain(11155111).priceFeeds.sequencerUptimeFeed, address(0));
    }

    function test_Finding85_unknownChainAndL2WithoutFeedRefused() public {
        vm.expectRevert(bytes("DeployConfig: no configuration for this chain"));
        deploy.getConfigForChain(1);
        vm.expectRevert(bytes("DeployConfig: L2 chain needs a sequencer uptime feed"));
        deploy.requireSequencerFeed(42161, address(0));
        vm.expectRevert(bytes("DeployConfig: L2 chain needs a sequencer uptime feed"));
        deploy.requireSequencerFeed(421614, address(0));
        deploy.requireSequencerFeed(11155111, address(0));
    }

    /// @notice On Arbitrum One the deployed Oracle reads the uptime feed, so prices revert while the
    ///         sequencer is down and through the grace period after it restarts.
    function test_Finding85_deploymentSetsSequencerFeedOnArbitrumOne() public {
        vm.chainId(42161);
        vm.warp(30 days);
        DeployBytestrike.Config memory c = deploy.getConfigForChain(42161);
        bytes memory priceCode = address(new LivePriceFeed85()).code;
        vm.etch(c.priceFeeds.ethUsd, priceCode);
        vm.etch(c.priceFeeds.usdcUsd, priceCode);
        vm.etch(c.priceFeeds.btcUsd, priceCode);
        vm.etch(c.priceFeeds.sequencerUptimeFeed, address(new UpSequencerFeed85()).code);

        Oracle o = deploy.deployOracle(c);
        assertEq(address(o.sequencerUptimeFeed()), c.priceFeeds.sequencerUptimeFeed, "uptime feed not set");
        assertGt(o.getPrice("USDC"), 0);

        // The same deployment with the feed left out is refused on the L2
        c.priceFeeds.sequencerUptimeFeed = address(0);
        vm.expectRevert(bytes("DeployConfig: L2 chain needs a sequencer uptime feed"));
        deploy.deployOracle(c);
    }

    function test_Finding85_testnetOnlyScriptsRefuseArbitrumOne() public {
        vm.chainId(42161);
        DeploySepoliaH100 sepolia = new DeploySepoliaH100();
        vm.expectRevert(bytes("ChainGuard: wrong chain for this script"));
        sepolia.run();
        DeployWithMocks mocks = new DeployWithMocks();
        vm.expectRevert(bytes("ChainGuard: test networks only"));
        mocks.run();
    }
}
