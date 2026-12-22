// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";

// Regression: a capped liquidation fill on an empty ledger leaves the mark at the edge of the fill
// band, so the remainder cannot be liquidated until someone trades the mark back. The capped fill
// itself sends no shortfall to the vault (the unpaid debt stays on the remainder) and the funding
// debit that emptied the ledger is an ordinary debit, so deposits stay open and an arbitrageur can
// restore the mark. Once a shortfall reaches socializeLoss the empty ledger is a wipe-out (deposits
// refused), but the deposit paths must not refuse on open interest beyond
// that flag: the admin's setPause(false) reopens them, an arbitrageur deposits and restores the
// mark, and the liquidation of the remainder proceeds. Without that the token's every market froze
// until the oracle index came back on its own.
contract EmptyLedgerReopenAfterCappedFillTest is BaseTest {
    address internal carol;

    function setUp() public override {
        super.setUp();
        carol = makeAddr("carol");
        vm.startPrank(admin);
        InsuranceFund emptyFund = new InsuranceFund(address(usdc), address(clearingHouse));
        FeeRouter emptyRouter =
            new FeeRouter(address(usdc), address(emptyFund), treasury, address(clearingHouse), 5000, 3000);
        emptyFund.setFeeRouter(address(emptyRouter), true);
        emptyFund.setAuthorized(address(clearingHouse), true);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(emptyRouter), address(emptyFund));
        vm.stopPrank();
    }

    /// @dev Empties the ledger behind Alice's long, then a capped fill leaves an open remainder with
    ///      the mark at the band edge. Returns the remainder.
    function _cappedFillOnEmptyLedger() internal returns (int256 rem) {
        fundAndDeposit(alice, 15_000e18);
        fundAndDeposit(bob, 200_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 60e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 60e18, 0, block.timestamp);
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i; i < 80; ++i) {
            t += 1 hours;
            vm.warp(t);
            setOraclePrice(1_800e18);
            settleFunding(bob);
        }
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 60e18, 0, block.timestamp);
        uint256 bobBal = getCollateralBalance(bob);
        vm.prank(bob);
        clearingHouse.withdraw(address(usdc), bobBal);
        settleFunding(alice);
        assertEq(vault.totalBalances(address(usdc)), 0, "ledger not empty");
        // The funding debit that emptied the ledger is an ordinary debit: no wipe-out
        assertFalse(vault.wipedOut(address(usdc)), "an ordinary debit wiped the ledger out");

        // A capped fill leaves an open remainder and the mark at the band edge; no shortfall
        // reaches the vault yet
        setOraclePrice(2_180e18);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 60e18, 0);
        vm.roll(block.number + 1);
        rem = getPosition(alice).size;
        assertGt(rem, 0, "not capped");
        assertFalse(vault.wipedOut(address(usdc)), "wiped out without a shortfall");

        // With the index unchanged the remainder cannot be liquidated
        setOraclePrice(2_190e18);
        vm.prank(liquidator);
        vm.expectRevert();
        clearingHouse.liquidate(alice, ETH_PERP, uint128(uint256(rem)), 0);
    }

    function _liquidateRemainder() internal {
        for (uint256 i; i < 10 && getPosition(alice).size != 0; ++i) {
            int256 s = getPosition(alice).size;
            vm.prank(liquidator);
            clearingHouse.liquidate(alice, ETH_PERP, uint128(uint256(s)), 0);
        }
        assertEq(getPosition(alice).size, 0, "remainder not liquidated");
    }

    /// @dev Without a shortfall at the vault deposits stay open: the arbitrageur deposits and restores
    ///      the mark with no admin action, and the remainder's liquidation proceeds.
    function test_ArbitrageUnblocksLiquidationWithoutAdmin() public {
        _cappedFillOnEmptyLedger();
        fundUser(carol, 100_000e18);
        vm.startPrank(carol);
        usdc.approve(address(vault), 100_000e18);
        clearingHouse.deposit(address(usdc), 100_000e18);
        uint256 markBefore = vamm.getMarkPrice();
        clearingHouse.openPosition(ETH_PERP, true, 40e18, 0, block.timestamp);
        vm.stopPrank();
        assertGt(vamm.getMarkPrice(), markBefore, "mark not restored");
        _liquidateRemainder();
    }

    function test_AdminReopensEmptyLedgerAndArbitrageUnblocksLiquidation() public {
        _cappedFillOnEmptyLedger();

        // A shortfall reaches the empty ledger while the remainder is open (as another bankrupt
        // account's liquidation would send it): a wipe-out
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), 1);
        assertTrue(vault.wipedOut(address(usdc)), "empty-ledger shortfall not a wipe-out");

        // Before any admin action a new deposit is refused
        fundUser(carol, 100_000e18);
        vm.startPrank(carol);
        usdc.approve(address(vault), 100_000e18);
        vm.expectRevert(bytes("CV: deposits paused"));
        clearingHouse.deposit(address(usdc), 100_000e18);
        vm.stopPrank();

        // Reopening while recognized custody is below fundingPot + fundingSurplus reverts WipeoutHoleUnfunded;
        // once the deficit is funded via coverWipeoutHole, the admin reopens deposits and the arbitrageur buys the mark back up.
        uint256 claims = vault.totalBalances(address(usdc)) + clearingHouse.fundingPot(ETH_PERP)
            + clearingHouse.fundingSurplus(ETH_PERP);
        uint256 held = vault.totalOf(address(usdc));
        if (claims > held) {
            vm.prank(admin);
            vm.expectRevert();
            vault.setPause(address(usdc), false, false);
            uint256 deficit = claims - held;
            fundUser(admin, deficit);
            vm.startPrank(admin);
            usdc.approve(address(clearingHouse), deficit);
            clearingHouse.coverWipeoutHole(address(usdc), deficit);
            vm.stopPrank();
        }
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        assertFalse(vault.wipedOut(address(usdc)), "wipedOut kept");
        vm.prank(carol);
        clearingHouse.deposit(address(usdc), 100_000e18);
        assertEq(getCollateralBalance(carol), 100_000e18, "arbitrage deposit not credited");
        uint256 markBefore = vamm.getMarkPrice();
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, true, 40e18, 0, block.timestamp);
        assertGt(vamm.getMarkPrice(), markBefore, "mark not restored");

        // Alice can top up her own position too
        fundUser(alice, 1_000e18);
        vm.startPrank(alice);
        usdc.approve(address(vault), 1_000e18);
        clearingHouse.depositMargin(ETH_PERP, 1_000e18);
        vm.stopPrank();

        // The liquidation of the remainder now proceeds, index unchanged
        _liquidateRemainder();
    }
}
