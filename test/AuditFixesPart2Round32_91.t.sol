// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {DeployBytestrike} from "../script/DeployBytestrike.s.sol";
import {MockERC20} from "../script/MockERC20.sol";

/// @dev A Chainlink price feed whose latest round is always current
contract LivePriceFeed91 {
    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, 1e8, block.timestamp, block.timestamp, 1);
    }

    function getPrice() external pure returns (uint256) {
        return 3_000e18;
    }
}

/// @dev Runs the deployment without writing a deployment record
contract DeployBytestrikeHarness91 is DeployBytestrike {
    function _saveDeploymentAddresses() internal override {}
}

/// @notice Finding 91: documentation describes the code. DeployBytestrike now does what its NatSpec
/// says: it deploys and wires every core contract, the ClearingHouse included, instead of reverting in
/// the FeeRouter constructor.
contract AuditFixesPart2Round32_91Test is Test {
    function test_Finding91_deployBytestrikeDeploysAndWiresTheCore() public {
        vm.chainId(11155111);
        vm.warp(30 days);
        DeployBytestrike d = new DeployBytestrikeHarness91();
        DeployBytestrike.Config memory c = d.getConfigForChain(11155111);
        bytes memory feed = address(new LivePriceFeed91()).code;
        vm.etch(c.priceFeeds.ethUsd, feed);
        vm.etch(c.priceFeeds.usdcUsd, feed);
        vm.etch(c.priceFeeds.btcUsd, feed);
        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        address indexOracle = address(new LivePriceFeed91());
        vm.setEnv("QUOTE_TOKEN", vm.toString(address(usdc)));
        vm.setEnv("INDEX_ORACLE", vm.toString(indexOracle));

        d.run();

        address ch = address(d.clearingHouse());
        address deployer = d.oracle().owner();
        assertTrue(ch.code.length != 0, "no ClearingHouse");
        assertEq(d.clearingHouse().owner(), deployer, "ClearingHouse owner != deployer");
        assertTrue(
            d.collateralVault().hasRole(d.collateralVault().VAULT_ADMIN_ROLE(), deployer),
            "deployer missing VAULT_ADMIN_ROLE"
        );
        assertEq(d.collateralVault().clearinghouse(), ch, "vault not bound");
        assertEq(d.marketRegistry().clearingHouse(), ch, "registry not bound");
        assertTrue(d.insuranceFund().isAuthorized(ch), "fund does not authorize the ClearingHouse");
        assertEq(d.insuranceFund().clearinghouse(), ch);
        assertEq(d.feeRouter().clearinghouse(), ch, "router not bound");
        assertTrue(d.insuranceFund().isRouter(address(d.feeRouter())), "fund does not accept the router");
        assertEq(d.vammProxied().clearinghouse(), ch, "vAMM not bound");
        assertEq(d.vammProxied().oracle(), indexOracle, "vAMM index oracle not set");
        assertEq(d.vammProxied().registry(), address(d.marketRegistry()), "vAMM registry not set");
        assertEq(d.collateralVault().oracle(), address(d.oracle()));
    }
}
