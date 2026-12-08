// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";

// Regression for an empty quote-token ledger behind open positions: once CollateralVault::totalBalances
// reaches 0 while a market quoted in the token still has open interest, every open position on the token
// is unbacked. The vault treats it as a wipe-out: wipedOut is set and deposits pause when a debit empties
// the ledger (or a shortfall reaches socializeLoss with nothing left), and every deposit path refuses
// until the admin reopens deposits (setPause). Reopening is the admin's call: once the book is cleared
// a fresh deposit keeps its full value, and reopening earlier (to let an arbitrageur restore the mark)
// lets new money in on purpose.
contract EmptyLedgerShortfallPausesDepositsTest is BaseTest {
    address internal carol;

    function setUp() public override {
        super.setUp();
        carol = makeAddr("carol");

        // Use an empty insurance fund so shortfalls reach CollateralVault::socializeLoss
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

    function _openAndAccrueFunding() internal {
        // Alice opens a 60 ETH long on a tight deposit; Bob opens a matching 60 ETH short
        fundAndDeposit(alice, 15_000e18);
        fundAndDeposit(bob, 200_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 60e18, 0);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 60e18, 0);

        // Longs pay funding to shorts (index at 1,800 < mark ~2,000), exceeding Alice's balance
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i; i < 80; ++i) {
            t += 1 hours;
            vm.warp(t);
            setOraclePrice(1_800e18);
            settleFunding(bob);
        }
    }

    function _bobExits() internal {
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 60e18, 0);
        uint256 bobBal = getCollateralBalance(bob);
        vm.prank(bob);
        clearingHouse.withdraw(address(usdc), bobBal);
    }

    /// @dev Alice is left the sole holder with a zero balance and unpaid funding debt on her long.
    function _emptyLedger() internal {
        _openAndAccrueFunding();
        // Bob closes his short and withdraws his entire vault balance; Alice is the sole remaining holder
        _bobExits();
        // Settle Alice: her entire balance is debited into ClearingHouse::fundingPot, leaving totalBalances == 0
        // while she still carries large unpaid fundingDebt on her open 60 ETH long
        settleFunding(alice);
        assertEq(vault.totalBalances(address(usdc)), 0, "vault totalBalances not zero");
        assertGt(getPosition(alice).fundingDebt, 0, "Alice has no unpaid funding debt");
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "Alice not liquidatable");
    }

    function _assertDepositRefused(address user, uint256 amount) internal {
        fundUser(user, amount);
        uint256 before = getCollateralBalance(user);
        vm.startPrank(user);
        usdc.approve(address(vault), amount);
        vm.expectRevert(bytes("CV: deposits paused"));
        clearingHouse.deposit(address(usdc), amount);
        vm.stopPrank();
        assertEq(getCollateralBalance(user), before, "deposit admitted");
        assertEq(usdc.balanceOf(user), amount, "tokens taken");
    }

    function _reopenAndDeposit(address user, uint256 amount) internal {
        assertFalse(clearingHouse.hasOpenInterest(address(usdc)), "book not cleared");
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        assertFalse(vault.wipedOut(address(usdc)), "wipedOut not cleared");
        vm.prank(user);
        clearingHouse.deposit(address(usdc), amount);
        assertEq(getCollateralBalance(user), amount, "deposit not credited in full");
    }

    /// @dev Liquidates `user`'s ETH_PERP position until closed, moving the index to the mark between
    ///      capped fills (no restoring trade: nobody can deposit to make one).
    function _liquidateRest(address user) internal {
        for (uint256 i; i < 20 && getPosition(user).size != 0; ++i) {
            setOraclePrice(vamm.getMarkPrice());
            int256 s = getPosition(user).size;
            vm.prank(liquidator);
            clearingHouse.liquidate(user, ETH_PERP, uint128(uint256(s > 0 ? s : -s)), 0);
        }
        assertEq(getPosition(user).size, 0, "position not closed");
    }

    /// @dev (a) The auditors' scenario verbatim: a funding debit empties the ledger, then a capped
    ///      partial liquidation leaves an insolvent remainder open. Carol's deposit is refused, so the
    ///      remainder's liquidation cannot socialize it.
    function test_EmptyLedgerAfterFundingDebitRefusesNewDepositThroughCappedLiquidation() public {
        _emptyLedger();

        // The funding debit that emptied the ledger behind Alice's open long is a wipe-out
        assertTrue(vault.wipedOut(address(usdc)), "wipedOut not set when the ledger emptied");
        assertTrue(vault.getConfig(address(usdc)).depositPaused, "deposits not paused when the ledger emptied");

        // Index sits at 2,180 so _maxLiquidationBase caps the 60 ETH liquidation fill (mark ~2,247 -> avg ~2,120 < 2,158)
        setOraclePrice(2_180e18);

        // Keeper requests full liquidation of Alice's 60 ETH long; _maxLiquidationBase caps the fill,
        // leaving an open remainder
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 60e18, 0);
        int256 remSize = getPosition(alice).size;
        assertGt(remSize, 0, "Alice position was not capped");
        assertTrue(vault.wipedOut(address(usdc)), "wipedOut cleared");
        assertTrue(vault.getConfig(address(usdc)).depositPaused, "deposits reopened");

        // Innocent depositor Carol cannot deposit into the insolvent book and loses nothing
        uint256 carolDeposit = 10_000e18;
        _assertDepositRefused(carol, carolDeposit);

        // Index moves to 2,050 (near the post-first-fill mark of ~2,058) and the keeper liquidates
        // Alice's remaining insolvent position
        setOraclePrice(2_050e18);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, uint128(uint256(remSize)), 0);
        assertEq(usdc.balanceOf(carol), carolDeposit, "Carol lost tokens");
        assertEq(getCollateralBalance(carol), 0, "Carol has a balance to socialize");

        // Clear the book: the keeper liquidates what the fill bound left, the index following the mark
        _liquidateRest(alice);

        // The book is cleared: the admin reopens deposits and Carol's deposit keeps its full value
        _reopenAndDeposit(carol, carolDeposit);
    }

    /// @dev (b) The last solvent holder withdraws everything while an insolvent position stays open.
    function test_LastHolderWithdrawalBehindInsolventPositionRefusesNewDeposit() public {
        _openAndAccrueFunding();
        // Alice's balance goes to the pot first; Bob is then the only balance left
        settleFunding(alice);
        assertEq(getCollateralBalance(alice), 0, "Alice kept a balance");
        assertGt(vault.totalBalances(address(usdc)), 0, "ledger already empty");
        assertFalse(vault.wipedOut(address(usdc)), "wiped out early");

        // Bob closes and withdraws all of it: the ledger is empty behind Alice's open long
        _bobExits();
        assertEq(vault.totalBalances(address(usdc)), 0, "vault totalBalances not zero");
        assertGt(getPosition(alice).size, 0, "Alice position closed");
        assertTrue(vault.wipedOut(address(usdc)), "wipedOut not set by the withdrawal");
        assertTrue(vault.getConfig(address(usdc)).depositPaused, "deposits not paused by the withdrawal");

        uint256 carolDeposit = 10_000e18;
        _assertDepositRefused(carol, carolDeposit);

        // depositMargin is refused as well
        vm.prank(alice);
        usdc.approve(address(vault), type(uint256).max);
        fundUser(alice, 1_000e18);
        vm.prank(alice);
        vm.expectRevert(bytes("CV: deposits paused"));
        clearingHouse.depositMargin(ETH_PERP, 1_000e18);

        // Clear the book, then reopen
        setOraclePrice(2_100e18);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 60e18, 0);
        assertEq(getPosition(alice).size, 0, "Alice position not closed");
        _reopenAndDeposit(carol, carolDeposit);
    }

    /// @dev (c) The uncapped variant: with deposits reopened while the ledger is empty, a full
    ///      liquidation sends a positive shortfall to socializeLoss with total == 0, which is a wipe-out.
    function test_EmptyLedgerShortfallSetsWipeoutAndRefusesNewDeposit() public {
        _emptyLedger();
        // Undo the wipe-out the funding debit set, so the liquidation's own shortfall must set it
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        assertFalse(vault.wipedOut(address(usdc)), "wipedOut not cleared");

        // Index at 2,100: the full 60 ETH fill (mark ~2,247 -> avg ~2,120) stays inside the fill bound,
        // so the liquidation closes the long and settles all of its funding debt. Its realized profit
        // does not cover the debt, the balance it was credited is debited back to 0, and the rest goes
        // down the waterfall: coverShortfall calls socializeLoss(usdc, rest > 0) with total == 0
        setOraclePrice(2_100e18);
        vm.expectCall(address(vault), abi.encodeWithSelector(vault.socializeLoss.selector, address(usdc)));
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 60e18, 0);
        assertEq(getPosition(alice).size, 0, "Alice position not closed");
        assertEq(vault.totalBalances(address(usdc)), 0, "a balance was left");
        (,, uint256 socialized,, uint256 unfundedFunding) = clearingHouse.shortfallStats(address(usdc));
        assertEq(socialized, 0, "nothing to socialize was expected");
        assertGt(unfundedFunding, 0, "shortfall did not reach the empty ledger");

        // The empty-ledger shortfall is a wipe-out: deposits are paused
        assertTrue(vault.wipedOut(address(usdc)), "wipedOut not set");
        assertTrue(vault.getConfig(address(usdc)).depositPaused, "deposits not paused");

        uint256 carolDeposit = 10_000e18;
        _assertDepositRefused(carol, carolDeposit);
        _reopenAndDeposit(carol, carolDeposit);
    }

    /// @dev A token with no balance and no open position (a new token or market) takes its first deposit.
    function test_EmptyLedgerWithoutOpenPositionsAcceptsFirstDeposit() public {
        assertEq(vault.totalBalances(address(usdc)), 0, "ledger not empty");
        assertFalse(clearingHouse.hasOpenInterest(address(usdc)), "open interest");
        fundAndDeposit(carol, 10_000e18);
        assertEq(getCollateralBalance(carol), 10_000e18, "first deposit not credited");
        assertFalse(vault.wipedOut(address(usdc)), "wiped out");
    }

    /// @dev A deposit never asks the clearing house for open interest: only a debit that empties the
    ///      ledger does.
    function test_DepositWithBalanceLeftSkipsOpenInterestQuery() public {
        fundAndDeposit(bob, 10_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0);
        vm.expectCall(address(clearingHouse), abi.encodeWithSignature("hasOpenInterest(address)", address(usdc)), 0);
        fundAndDeposit(carol, 10_000e18);
        assertEq(getCollateralBalance(carol), 10_000e18, "deposit not credited");
    }

    /// @dev An explicit setPause(false) while positions are still open on an empty ledger reopens both
    ///      deposit paths: the vault refuses only on the wipe-out flag, which the admin clears.
    function test_AdminReopenWhileBookOpenAdmitsDeposits() public {
        _emptyLedger();
        assertTrue(vault.wipedOut(address(usdc)), "not wiped out");
        _assertDepositRefused(carol, 1_000e18);

        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        assertTrue(clearingHouse.hasOpenInterest(address(usdc)), "book cleared");
        vm.prank(carol);
        clearingHouse.deposit(address(usdc), 1_000e18);
        assertEq(getCollateralBalance(carol), 1_000e18, "deposit refused after the admin reopened");

        fundUser(alice, 1_000e18);
        vm.startPrank(alice);
        usdc.approve(address(vault), 1_000e18);
        clearingHouse.depositMargin(ETH_PERP, 1_000e18);
        vm.stopPrank();
        assertEq(getCollateralBalance(alice), 1_000e18, "top-up refused after the admin reopened");
    }
}
