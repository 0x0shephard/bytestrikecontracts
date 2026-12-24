// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "test/BaseTest.sol";
import {MockERC20} from "script/MockERC20.sol";
import {ICollateralVault} from "src/Interfaces/ICollateralVault.sol";

/// @notice Finding 77: getAccountCollateralValueX18 skips a token whose feed fails, as documented.
contract AuditFixesPart2Rescan77Test is BaseTest {
    function test_AggregateViewSkipsATokenWhoseFeedFails() public {
        // a second collateral, priced under its own symbol
        MockERC20 dai = new MockERC20("Dai", "DAI", 18);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.token = address(dai);
        cfg.oracleSymbol = "DAI";
        oracle.setSymbolPrice("DAI", 1e18);
        vm.prank(admin);
        vault.registerCollateral(cfg);

        fundAndDeposit(alice, 1_000 * USDC_UNIT);
        dai.mint(alice, 500e18);
        vm.startPrank(alice);
        dai.approve(address(vault), type(uint256).max);
        clearingHouse.deposit(address(dai), 500e18);
        vm.stopPrank();
        uint256 usdcValue = vault.getTokenValueX18(address(usdc), 1_000 * USDC_UNIT);
        uint256 daiValue = vault.getTokenValueX18(address(dai), 500e18);
        assertEq(vault.getAccountCollateralValueX18(alice), usdcValue + daiValue);

        // the DAI feed fails: the per-token view reverts, the aggregate leaves DAI out
        vm.mockCallRevert(address(oracle), abi.encodeWithSignature("getPrice(string)", "DAI"), "stale");
        vm.expectRevert();
        vault.getTokenValueX18(address(dai), 500e18);
        assertEq(vault.getAccountCollateralValueX18(alice), usdcValue, "aggregate view did not skip the failed feed");
        // getAccountValue reads no feed: each balance at par less the haircut (audit finding 7)
        assertEq(clearingHouse.getAccountValue(alice), int256(1_000 * USDC_UNIT + 500e18));
    }
}
