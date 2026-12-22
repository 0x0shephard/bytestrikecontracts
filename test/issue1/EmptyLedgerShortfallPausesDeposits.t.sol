// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";

// Regression for an empty quote-token ledger behind open positions: once CollateralVault::totalBalances
// reaches 0 while a market quoted in the token still has open interest, every open position on the token
// is unbacked. The vault treats the liquidation shortfall that then reaches socializeLoss as a wipe-out:
// wipedOut is set, deposits pause, and every deposit path refuses until the admin reopens deposits
// (setPause). The ordinary debit (funding, a withdrawal) that empties the ledger never pauses: a healthy
// position can leave its owner with no balance too, and must not be able to pause deposits. Reopening is the admin's call: once the book is cleared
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
        clearingHouse.openPosition(ETH_PERP, true, 60e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 60e18, 0, block.timestamp);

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
        clearingHouse.closePosition(ETH_PERP, 60e18, 0, block.timestamp);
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

    /// @dev The funding debit that empties the ledger behind Alice's open long is an ordinary debit:
    ///      no wipe-out, deposits stay open.
    function _assertNotWipedOut() internal view {
        assertFalse(vault.wipedOut(address(usdc)), "an ordinary debit wiped the ledger out");
        assertFalse(vault.getConfig(address(usdc)).depositPaused, "an ordinary debit paused deposits");
    }

    /// @dev Capped liquidation of Alice's 60 ETH long on the empty ledger: the index sits at 2,180 so
    ///      _maxLiquidationBase caps the fill (mark ~2,247 -> avg ~2,120 < 2,158), leaving an open
    ///      remainder. The fill's realized profit pays part of her funding debt and the rest stays on
    ///      the remainder, so no shortfall reaches the vault yet: deposits stay open.
    function _cappedLiquidation() internal returns (int256 remSize) {
        setOraclePrice(2_180e18);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 60e18, 0);
        remSize = getPosition(alice).size;
        assertGt(remSize, 0, "Alice position was not capped");
        assertGt(getPosition(alice).fundingDebt, 0, "fixture: debt paid by the capped fill");
        _assertNotWipedOut();
    }

    /// @dev Liquidates Alice's remainder (index near the post-fill mark, then following the mark)
    ///      until a liquidation shortfall reaches socializeLoss with nothing left in the vault: the
    ///      wipe-out, which pauses deposits.
    function _liquidateUntilShortfall() internal {
        // Only socializeLoss sets wipedOut
        vm.expectCall(address(vault), abi.encodeWithSelector(vault.socializeLoss.selector, address(usdc)));
        setOraclePrice(2_050e18);
        for (uint256 i; i < 20 && !vault.wipedOut(address(usdc)) && getPosition(alice).size != 0; ++i) {
            if (i != 0) setOraclePrice(vamm.getMarkPrice());
            uint128 size = uint128(uint256(getPosition(alice).size));
            vm.prank(liquidator);
            clearingHouse.liquidate(alice, ETH_PERP, size, 0);
        }
        assertTrue(vault.wipedOut(address(usdc)), "wipedOut not set by the shortfall");
        assertTrue(vault.getConfig(address(usdc)).depositPaused, "deposits not paused by the shortfall");
    }

    /// @dev (a) The auditors' scenario: a funding debit empties the ledger (no pause: an ordinary
    ///      debit), a capped partial liquidation leaves an insolvent remainder open, and the
    ///      liquidation that sends Alice's unpaid debt to socializeLoss with nothing left is the
    ///      wipe-out: from then on Carol's deposit is refused and loses nothing.
    function test_EmptyLedgerAfterFundingDebitRefusesNewDepositThroughCappedLiquidation() public {
        _emptyLedger();
        _assertNotWipedOut();

        _cappedLiquidation();
        _liquidateUntilShortfall();

        // Innocent depositor Carol cannot deposit into the insolvent book and loses nothing
        uint256 carolDeposit = 10_000e18;
        _assertDepositRefused(carol, carolDeposit);
        assertEq(usdc.balanceOf(carol), carolDeposit, "Carol lost tokens");
        assertEq(getCollateralBalance(carol), 0, "Carol has a balance to socialize");

        // Clear the book: the keeper liquidates what the fill bound left, the index following the mark
        if (getPosition(alice).size != 0) _liquidateRest(alice);

        // The book is cleared: the admin reopens deposits and Carol's deposit keeps its full value
        _reopenAndDeposit(carol, carolDeposit);
    }

    /// @dev (b) The last solvent holder withdraws everything while an insolvent position stays open.
    ///      The withdrawal is an ordinary debit and does not pause; the liquidation's shortfall does.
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
        _assertNotWipedOut();

        // The liquidation whose shortfall reaches socializeLoss with nothing left is the wipe-out
        _cappedLiquidation();
        _liquidateUntilShortfall();

        uint256 carolDeposit = 10_000e18;
        _assertDepositRefused(carol, carolDeposit);

        // Clear the book, then reopen
        if (getPosition(alice).size != 0) _liquidateRest(alice);
        _reopenAndDeposit(carol, carolDeposit);
    }

    /// @dev (c) The uncapped variant: with deposits open while the ledger is empty, a full
    ///      liquidation sends a positive shortfall to socializeLoss with total == 0, which is a wipe-out.
    function test_EmptyLedgerShortfallSetsWipeoutAndRefusesNewDeposit() public {
        _emptyLedger();
        _assertNotWipedOut();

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

    /// @dev Neither a deposit nor a withdrawal asks the clearing house for open interest: only a
    ///      shortfall reaching socializeLoss does.
    function test_DepositAndWithdrawalSkipOpenInterestQuery() public {
        fundAndDeposit(bob, 10_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.expectCall(address(clearingHouse), abi.encodeWithSignature("hasOpenInterest(address)", address(usdc)), 0);
        fundAndDeposit(carol, 10_000e18);
        assertEq(getCollateralBalance(carol), 10_000e18, "deposit not credited");
        vm.prank(carol);
        clearingHouse.withdraw(address(usdc), 10_000e18);
        assertEq(getCollateralBalance(carol), 0, "withdrawal not debited");
    }

    /// @dev The residual: on an empty ledger behind a bankrupt position, a deposit made before the
    ///      position's liquidation is accepted and shares its shortfall pro rata like any other
    ///      depositor's; the pause starts when the shortfall reaches the vault.
    function test_DepositBeforeShortfallSharesIt() public {
        _emptyLedger();
        _assertNotWipedOut();
        _cappedLiquidation();
        fundAndDeposit(carol, 10_000e18);
        assertEq(getCollateralBalance(carol), 10_000e18, "deposit refused before the shortfall");

        setOraclePrice(2_050e18);
        uint128 rem = uint128(uint256(getPosition(alice).size));
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, rem, 0);
        if (getPosition(alice).size != 0) _liquidateRest(alice);
        assertLt(getCollateralBalance(carol), 10_000e18, "the shortfall did not reach Carol's balance");
        (,, uint256 socialized,,) = clearingHouse.shortfallStats(address(usdc));
        assertGt(socialized, 0, "nothing socialized");
    }

    /// @dev An explicit setPause(false) while positions are still open on an empty ledger reopens both
    ///      deposit paths: the vault refuses only on the wipe-out flag, which the admin clears.
    function test_AdminReopenWhileBookOpenAdmitsDeposits() public {
        _emptyLedger();
        // A shortfall reaches the empty ledger while Alice's long is still open (as another
        // bankrupt account's liquidation would send it): a wipe-out
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), 1);
        assertTrue(vault.wipedOut(address(usdc)), "not wiped out");
        _assertDepositRefused(carol, 1_000e18);

        // depositMargin is refused as well
        fundUser(alice, 1_000e18);
        vm.startPrank(alice);
        usdc.approve(address(vault), 1_000e18);
        vm.expectRevert(bytes("CV: deposits paused"));
        clearingHouse.depositMargin(ETH_PERP, 1_000e18);
        vm.stopPrank();

        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        assertTrue(clearingHouse.hasOpenInterest(address(usdc)), "book cleared");
        vm.prank(carol);
        clearingHouse.deposit(address(usdc), 1_000e18);
        assertEq(getCollateralBalance(carol), 1_000e18, "deposit refused after the admin reopened");

        uint256 debtBefore = getPosition(alice).fundingDebt;
        vm.prank(alice);
        clearingHouse.depositMargin(ETH_PERP, 1_000e18);
        // #24 BCB-L14: depositMargin immediately runs funding settlement, so Alice's top-up cures her funding debt
        uint256 debtPaid = debtBefore - getPosition(alice).fundingDebt;
        assertEq(getCollateralBalance(alice) + debtPaid, 1_000e18, "top-up refused after the admin reopened");
    }
}
