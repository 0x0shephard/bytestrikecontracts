// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "test/BaseTest.sol";
import {MockERC20} from "script/MockERC20.sol";
import {MockOracle} from "test/mocks/MockOracle.sol";
import {ICollateralVault} from "src/Interfaces/ICollateralVault.sol";
import {Oracle, Oracle_InvalidAddress, Oracle_IncompatibleFeed} from "src/Oracle/Oracle.sol";

contract Rescan70Feed {
    int256 public answer = 1e8;
    uint256 public updatedAt;

    constructor() {
        updatedAt = block.timestamp;
    }

    function setUpdatedAt(uint256 t) external {
        updatedAt = t;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, updatedAt, updatedAt, 1);
    }
}

/// @dev A contract that is not a feed.
contract Rescan70NotAFeed {
    function ping() external pure returns (uint256) {
        return 1;
    }
}

/// @notice Finding 70: the vault and oracle setters refuse configuration the live contracts cannot use.
contract AuditFixesPart2Rescan70Test is BaseTest {
    function test_Vault_SetOracle_RejectsZero() public {
        vm.prank(admin);
        vm.expectRevert(bytes("CV: oracle=0"));
        vault.setOracle(address(0));
    }

    function test_Vault_SetOracle_MustPriceHeldCollateral() public {
        fundAndDeposit(alice, 1_000 * USDC_UNIT);
        // an oracle that does not know the USDC symbol
        Oracle unconfigured = new Oracle();
        vm.startPrank(admin);
        vm.expectRevert(bytes("CV: oracle cannot price"));
        vault.setOracle(address(unconfigured));
        // one that prices it at zero
        MockOracle zero = new MockOracle(0, 18);
        vm.expectRevert(bytes("CV: oracle price 0"));
        vault.setOracle(address(zero));
        // one that prices it is accepted
        zero.setSymbolPrice("USDC", 1e18);
        vault.setOracle(address(zero));
        vm.stopPrank();
        assertEq(vault.oracle(), address(zero));
    }

    function test_Vault_BaseUnitMustMatchDecimalsAtRegistration() public {
        MockERC20 six = new MockERC20("Six", "SIX", 6);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.token = address(six);
        cfg.baseUnit = 1e18;
        vm.startPrank(admin);
        vm.expectRevert(bytes("CV: baseUnit != decimals"));
        vault.registerCollateral(cfg);
        vm.expectRevert(bytes("CV: baseUnit != decimals"));
        vault.setCollateralParams(address(six), cfg);
        cfg.baseUnit = 1e6;
        vault.registerCollateral(cfg);
        vm.stopPrank();
        assertEq(vault.getConfig(address(six)).baseUnit, 1e6);
    }

    function test_Vault_BaseUnitCannotChangeOnceRegistered() public {
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        uint256 unit = cfg.baseUnit;
        cfg.baseUnit = unit * 1e6;
        vm.startPrank(admin);
        vm.expectRevert(bytes("CV: baseUnit change"));
        vault.setCollateralParams(address(usdc), cfg);
        vm.expectRevert(bytes("CV: baseUnit change"));
        vault.registerCollateral(cfg);
        // other parameters still update
        cfg.baseUnit = unit;
        cfg.haircutBps = 100;
        vault.setCollateralParams(address(usdc), cfg);
        vm.stopPrank();
        assertEq(vault.getConfig(address(usdc)).haircutBps, 100);
    }

    function test_Oracle_SetPriceFeed_RejectsCodelessAndIncompatible() public {
        Oracle o = new Oracle();
        vm.expectRevert(Oracle_InvalidAddress.selector);
        o.setPriceFeed("USDC", makeAddr("codeless"));
        Rescan70NotAFeed notAFeed = new Rescan70NotAFeed();
        vm.expectRevert(Oracle_IncompatibleFeed.selector);
        o.setPriceFeed("USDC", address(notAFeed));
        Rescan70Feed feed = new Rescan70Feed();
        o.setPriceFeed("USDC", address(feed));
        assertEq(address(o.priceFeeds("USDC")), address(feed));
    }

    function test_Oracle_SetPriceFeed_LiveSymbolNeedsAReadableRound() public {
        vm.warp(100_000);
        Oracle o = new Oracle();
        Rescan70Feed feed = new Rescan70Feed();
        o.setPriceFeed("USDC", address(feed));
        o.setPriceStalePeriodForToken("USDC", 1 hours);
        assertEq(o.getPrice("USDC"), 1e18);

        Rescan70Feed stale = new Rescan70Feed();
        stale.setUpdatedAt(block.timestamp - 2 hours);
        vm.expectRevert(Oracle_IncompatibleFeed.selector);
        o.setPriceFeed("USDC", address(stale));
        stale.setUpdatedAt(block.timestamp);
        o.setPriceFeed("USDC", address(stale));
        assertEq(o.getPrice("USDC"), 1e18);
    }

    function test_Oracle_SetSequencerUptimeFeed_RejectsCodelessAndIncompatible() public {
        Oracle o = new Oracle();
        vm.expectRevert(Oracle_InvalidAddress.selector);
        o.setSequencerUptimeFeed(makeAddr("codeless"));
        Rescan70NotAFeed notAFeed = new Rescan70NotAFeed();
        vm.expectRevert(Oracle_IncompatibleFeed.selector);
        o.setSequencerUptimeFeed(address(notAFeed));
        Rescan70Feed feed = new Rescan70Feed();
        o.setSequencerUptimeFeed(address(feed));
        // zero still disables the check
        o.setSequencerUptimeFeed(address(0));
        assertEq(address(o.sequencerUptimeFeed()), address(0));
    }
}
