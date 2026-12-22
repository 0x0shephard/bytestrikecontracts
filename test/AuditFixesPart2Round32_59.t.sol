// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";

// Finding 59, round 32: depositMargin stays open while the position's own index cannot be read,
// bounded by the full notional at the vAMM's last cached index.

contract Round32Finding59Test is BaseTest {
    bytes4 internal constant PRICE_STALE = bytes4(keccak256("CuOracleAdapter_PriceStale()"));

    /// @dev Alice's whole balance backs a 10 ETH long, vault deposits are paused and the index is stale.
    function _setup() internal {
        fundAndDeposit(alice, 1_300e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        uint256 free = vault.getTokenValueX18(address(usdc), vault.balanceOf(alice, address(usdc)))
            - clearingHouse._totalReservedMargin(alice);
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, free);
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.InsufficientQuoteBalance.selector);
        clearingHouse.addMargin(ETH_PERP, 1);

        fundUser(alice, 100_000e18);
        vm.prank(alice);
        usdc.approve(address(vault), type(uint256).max);

        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.depositPaused = true;
        vm.prank(admin);
        vault.setCollateralParams(address(usdc), cfg);

        vm.mockCallRevert(address(oracle), abi.encodeWithSignature("getPrice()"), abi.encodeWithSelector(PRICE_STALE));
    }

    /// @dev The review's PoC inverted: the top-up lands during the outage, so the position survives
    ///      the feed returning 4% lower.
    function test_DepositMarginWorksDuringOwnIndexOutage() public {
        _setup();
        uint256 marginBefore = clearingHouse.getPosition(alice, ETH_PERP).margin;
        vm.prank(alice);
        clearingHouse.depositMargin(ETH_PERP, 400e18);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).margin, marginBefore + 400e18, "top-up not added");
        (uint256 locked,) = clearingHouse.marginLocks(alice, ETH_PERP);
        assertEq(locked, 400e18, "top-up not locked");

        vm.clearMockedCalls();
        oracle.setPrice(INITIAL_ETH_PRICE * 96 / 100);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "liquidatable despite the top-up");
    }

    /// @dev During the outage the top-up is bounded by the full notional at the cached index.
    function test_OutageTopUpBoundedByFullNotional() public {
        _setup();
        uint256 cached = vamm.cachedIndexPrice();
        uint256 notional = 10e18 * cached / 1e18;
        uint256 margin = clearingHouse.getPosition(alice, ETH_PERP).margin;
        int256 pnl = (int256(cached) - int256(clearingHouse.getPosition(alice, ETH_PERP).entryPriceX18)) * 10 / 1;
        uint256 equity = pnl < 0 ? margin - uint256(-pnl) : margin;
        // a top-up past the full notional is refused
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.ExceedsMarginTopUp.selector);
        clearingHouse.depositMargin(ETH_PERP, notional - equity + 10e18);
        // up to it, it goes through
        vm.prank(alice);
        clearingHouse.depositMargin(ETH_PERP, notional - equity - 10e18);
    }
}
