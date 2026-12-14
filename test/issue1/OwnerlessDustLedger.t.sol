// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";

// Regression: after a socialization (share index below RAY) every credit mints shares rounded down
// and every debit burns them rounded up. A liability tracked by the amounts credited and debited then
// drifted above the sum of the balances, leaving a few units no holder owned, so it never read 0 and
// the empty-ledger wipe-out never fired. The liability is now derived from an exact total of the
// holders' shares, and a debit that empties a holder burns all of its shares: once the last holder
// is emptied the liability is exactly 0, and the liquidation shortfall that then reaches
// socializeLoss finds nothing left and wipes out as on a ledger that never saw a loss.
contract OwnerlessDustLedgerTest is BaseTest {
    address internal carol;
    address internal dave;
    address internal erin;

    function setUp() public override {
        super.setUp();
        carol = makeAddr("carol");
        dave = makeAddr("dave");
        erin = makeAddr("erin");
        // An empty insurance fund, so shortfalls reach CollateralVault::socializeLoss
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

    function _withdrawAll(address u) internal {
        uint256 b = getCollateralBalance(u);
        if (b == 0) return;
        vm.prank(u);
        clearingHouse.withdraw(address(usdc), b);
    }

    function _sumBalances() internal view returns (uint256) {
        return getCollateralBalance(alice) + getCollateralBalance(bob) + getCollateralBalance(dave)
            + getCollateralBalance(erin) + getCollateralBalance(marketRegistry.getMarket(ETH_PERP).feeRouter);
    }

    function test_DustAfterSocializationDoesNotBypassEmptyLedgerWipeOut() public {
        // A past socialization (as a liquidation shortfall leaves it) moves the index below RAY
        fundAndDeposit(dave, 1_000e18 + 7);
        fundAndDeposit(erin, 3_333e18 + 11);
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), 333_333_333_333_333_333_337);
        assertLt(vault.lossIndex(address(usdc)), 1e27, "index not below RAY");

        // The empty-ledger scenario on top of that history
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
        _withdrawAll(bob);
        _withdrawAll(dave);
        _withdrawAll(erin);
        // Every balance is at most a unit above 0, and the liability tracks the balances
        assertLe(vault.totalBalances(address(usdc)) - _sumBalances(), 5, "liability drifted from the balances");

        // Alice's funding debit takes her whole balance: no holder is left
        settleFunding(alice);
        assertGt(getPosition(alice).fundingDebt, 0, "no debt");
        assertEq(_sumBalances(), 0, "a holder has a balance");
        assertEq(vault.totalShares(address(usdc)), 0, "shares left with no balance behind them");
        assertEq(vault.totalBalances(address(usdc)), 0, "ownerless remainder in the liability");
        assertTrue(clearingHouse.hasOpenInterest(address(usdc)), "no open interest");

        // The funding debit is an ordinary debit: it does not wipe the ledger out
        assertFalse(vault.wipedOut(address(usdc)), "an ordinary debit wiped the ledger out");

        // Alice's liquidation sends her unpaid funding debt to socializeLoss with nothing left: a
        // wipe-out, so Carol's deposit is refused
        setOraclePrice(2_100e18);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 60e18, 0);
        (,,,, uint256 unfundedFunding) = clearingHouse.shortfallStats(address(usdc));
        assertGt(unfundedFunding, 0, "shortfall did not reach the empty ledger");
        assertEq(vault.totalBalances(address(usdc)), 0, "a balance was left");
        assertTrue(vault.wipedOut(address(usdc)), "not wiped out");
        assertTrue(vault.getConfig(address(usdc)).depositPaused, "deposits not paused");
        fundUser(carol, 10_000e18);
        vm.startPrank(carol);
        usdc.approve(address(vault), 10_000e18);
        vm.expectRevert(bytes("CV: deposits paused"));
        clearingHouse.deposit(address(usdc), 10_000e18);
        vm.stopPrank();

        // The vault still holds at least its liability
        assertGe(usdc.balanceOf(address(vault)), vault.totalBalances(address(usdc)), "liability without tokens");
    }

    /// @dev Across a new epoch (a cut that would take the index below MIN_INDEX) the holders left
    ///      behind are carried over lazily: the liability covers their balances until they are synced,
    ///      and the ledger is exactly empty once each of them has withdrawn.
    function test_NewEpochHoldersLeaveNoRemainder() public {
        fundAndDeposit(dave, 1_000e18 + 7);
        fundAndDeposit(erin, 3_333e18 + 11);
        uint256 total = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), total - total / 1e10 - 3);
        assertEq(vault.lossEpoch(address(usdc)), 1, "no new epoch");
        assertEq(vault.totalShares(address(usdc)), 0, "current-epoch shares before any sync");
        uint256 sum = getCollateralBalance(dave) + getCollateralBalance(erin);
        assertGt(sum, 0, "nothing carried over");
        assertLe(sum, vault.totalBalances(address(usdc)), "carried balances exceed the liability");

        fundAndDeposit(carol, 1_000e18);
        _withdrawAll(dave);
        assertGe(vault.totalBalances(address(usdc)), getCollateralBalance(erin) + getCollateralBalance(carol), "liability short");
        _withdrawAll(erin);
        assertEq(vault.totalBalances(address(usdc)), 1_000e18, "remainder left by the carried holders");
        _withdrawAll(carol);
        assertEq(vault.totalShares(address(usdc)), 0, "shares left");
        assertEq(vault.totalBalances(address(usdc)), 0, "liability left");
    }

    /// @dev Many credits and debits at an index below RAY: the liability stays at least the sum of
    ///      the balances and above it by less than a unit per holder, and is 0 once every holder is out.
    function testFuzz_LiabilityTracksBalancesBelowRay(uint256 seed, uint256 loss) public {
        fundAndDeposit(dave, 1_000e18 + 7);
        fundAndDeposit(erin, 3_333e18 + 11);
        loss = bound(loss, 1, 4_000e18);
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), loss);

        address[3] memory who = [dave, erin, carol];
        fundUser(carol, 1_000_000e18);
        vm.prank(carol);
        usdc.approve(address(vault), type(uint256).max);
        for (uint256 i; i < 24; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            address u = who[seed % 3];
            uint256 bal = getCollateralBalance(u);
            if (u == carol && seed % 2 == 0) {
                vm.prank(carol);
                clearingHouse.deposit(address(usdc), (seed >> 8) % 1_000e18 + 1);
            } else if (bal != 0) {
                uint256 w = (seed >> 8) % bal + 1;
                vm.prank(u);
                clearingHouse.withdraw(address(usdc), w);
            }
            uint256 sum = getCollateralBalance(dave) + getCollateralBalance(erin) + getCollateralBalance(carol);
            uint256 total = vault.totalBalances(address(usdc));
            assertLe(sum, total, "balances exceed the liability");
            assertLt(total - sum, 3, "liability above the balances by a unit per holder or more");
            assertGe(usdc.balanceOf(address(vault)), total, "liability without tokens");
        }
        _withdrawAll(dave);
        _withdrawAll(erin);
        _withdrawAll(carol);
        assertEq(vault.totalShares(address(usdc)), 0, "shares left");
        assertEq(vault.totalBalances(address(usdc)), 0, "liability left");
    }
}
