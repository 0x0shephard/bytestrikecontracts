// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";

/// @notice Audit finding 27, round 38: a wallet removed from the allowlist may deposit only the quote
///         token of a market it still holds a position in.
contract Round38Finding27Test is BaseTest {
    address internal manager = makeAddr("manager");

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        clearingHouse.setAllowlistManager(manager);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(weth),
                baseUnit: 1e18,
                haircutBps: 0,
                liqIncentiveBps: 200,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "WETH"
            })
        );
        oracle.setSymbolPrice("WETH", 2_000e18);
        vm.stopPrank();
    }

    function _setAllowed(address trader, bool isAllowed) internal {
        address[] memory traders = new address[](1);
        traders[0] = trader;
        vm.prank(manager);
        clearingHouse.setAllowedTraders(traders, isAllowed);
    }

    /// @dev Alice opens on the USDC-quoted market while listed, then is removed.
    function _delistedHolder() internal {
        _setAllowed(alice, true);
        vm.prank(admin);
        clearingHouse.setAllowlistEnforced(true);
        fundAndDeposit(alice, 5_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, vm.getBlockTimestamp());
        _setAllowed(alice, false);
    }

    function test_DelistedHolderCannotDepositUnrelatedToken() public {
        _delistedHolder();
        weth.mint(alice, 1e18);
        vm.startPrank(alice);
        weth.approve(address(vault), 1e18);
        vm.expectRevert(ClearingHouse.TraderNotAllowed.selector);
        clearingHouse.deposit(address(weth), 1e18);
        vm.stopPrank();
    }

    function test_DelistedHolderCanDepositItsQuoteToken() public {
        _delistedHolder();
        usdc.mint(alice, 100e18);
        vm.startPrank(alice);
        usdc.approve(address(vault), 100e18);
        clearingHouse.deposit(address(usdc), 100e18);
        vm.stopPrank();
    }
}
