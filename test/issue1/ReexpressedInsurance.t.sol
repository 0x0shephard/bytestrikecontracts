// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {BaseTest} from "../BaseTest.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {vAMM} from "../../src/vAMM.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Re-expression of archive/legacy-issue1-tests/AuditFixesPart2Insurance.t.sol under the issue 1
/// redesign: the insurance fund never pays a keeper, an uncollected protocol penalty share is dropped
/// (not booked), and totalBadDebt counts only socialized plus uncovered losses.
contract ReexpressedInsuranceTest is BaseTest {
    bytes32 internal constant ETH2_PERP = keccak256("ETH2-PERP");
    bytes32 internal constant FUNDING_SETTLED = keccak256("FundingSettled(bytes32,address,int256)");

    address internal carol;

    function setUp() public override {
        super.setUp();
        carol = makeAddr("carol");
    }

    function _trackedInsurance() internal view returns (uint256) {
        return insuranceFund.totalReceived() - insuranceFund.totalPaid();
    }

    /// @dev Pays the fund's tracked balance down to `remaining`.
    function _drainInsuranceTo(uint256 remaining) internal {
        uint256 tracked = _trackedInsurance();
        vm.prank(address(clearingHouse));
        insuranceFund.payout(treasury, tracked - remaining);
    }

    /// @dev Second USDC market with its own index oracle (stays at 2,000).
    function _deploySecondMarket() internal {
        vm.startPrank(admin);
        MockOracle index2 = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(index2),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        vAMM v = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        v.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: ETH2_PERP,
                vamm: address(v),
                oracle: address(index2),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(
            ETH2_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
    }

    // ------------------------------------------------------------------
    // Finding 19
    // ------------------------------------------------------------------

    /// @notice Finding 19 (re-expressed): a direct transfer to the fund does not change what a
    /// liquidation does with it. The fund never pays a keeper: the incentive comes only from what the
    /// account has left, and the fund pays nothing when the account's balance covers the loss.
    function test_Finding19_directTransferDoesNotVoidLiquidationPayout() public {
        _deploySecondMarket();
        fundAndDeposit(alice, 2_000 * USDC_UNIT);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 4e18, 0, block.timestamp);
        clearingHouse.openPosition(ETH2_PERP, true, 10e18, 0, block.timestamp);
        clearingHouse.addMargin(ETH2_PERP, getCollateralBalance(alice) - clearingHouse._totalReservedMargin(alice));
        vm.stopPrank();

        fundAndDeposit(bob, 100_000 * USDC_UNIT);
        setOraclePrice(1_800e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 35e18, 0, block.timestamp);
        setOraclePrice(getMarkPrice());
        assertTrue(isLiquidatable(alice), "alice should be liquidatable");
        MockOracle(marketRegistry.getMarket(ETH2_PERP).oracle).setPrice(1_900e18);

        uint256 tracked = 10 * USDC_UNIT;
        _drainInsuranceTo(tracked);
        usdc.mint(address(insuranceFund), 1); // untracked dust via plain transfer
        uint256 keeperWalletBefore = usdc.balanceOf(liquidator);

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 4e18, 0);
        vm.roll(vm.getBlockNumber() + 1);

        assertGt(getCollateralBalance(alice), 0, "realized loss covered by alice's balance");
        assertEq(_trackedInsurance(), tracked, "fund paid a keeper");
        assertEq(usdc.balanceOf(liquidator), keeperWalletBefore, "keeper paid from outside the vault");
        assertEq(getPosition(alice).size, 0, "closed in one call");
    }

    /// @notice Finding 19: owner can book quote tokens sent by plain transfer into the tracked balance.
    function test_Finding19_syncBooksUntrackedBalance() public {
        uint256 trackedBefore = _trackedInsurance();
        usdc.mint(address(insuranceFund), 500 * USDC_UNIT);
        assertEq(_trackedInsurance(), trackedBefore, "plain transfer is untracked");

        vm.prank(admin);
        uint256 booked = insuranceFund.sync();

        assertEq(booked, 500 * USDC_UNIT, "booked surplus");
        assertEq(_trackedInsurance(), trackedBefore + 500 * USDC_UNIT, "tracked balance includes surplus");
        assertEq(_trackedInsurance(), insuranceFund.balance(), "tracked equals token balance");

        // Payout of the full balance now succeeds.
        uint256 fullBalance = insuranceFund.balance();
        vm.prank(address(clearingHouse));
        insuranceFund.payout(treasury, fullBalance);
    }

    function test_Finding19_syncOnlyOwner() public {
        vm.expectRevert();
        vm.prank(alice);
        insuranceFund.sync();
    }

    // ------------------------------------------------------------------
    // Finding 1
    // ------------------------------------------------------------------

    uint128 internal constant ALICE_SIZE = 30e18;
    uint256 internal constant CAROL_DEPOSIT = 10_000e18;
    uint128 internal bobSize;

    /// @dev Alice's 30 ETH long, liquidated after a 10% index gap, realizes a loss above her balance.
    /// @dev The vAMM is 10x deeper than the default, so the 30 ETH close from a mark at the index
    ///      fits in one call within the liquidation fill bound (mmr - penalty = 1%, findings 1 + 4).
    function _setUpUnderwaterLong() internal {
        vm.warp(block.timestamp + 1 days); // past the reset cooldown
        vm.prank(admin);
        vamm.resetReserves(INITIAL_ETH_PRICE, 10 * INITIAL_BASE_RESERVE);

        fundAndDeposit(carol, CAROL_DEPOSIT); // never trades

        fundAndDeposit(alice, 4_300e18);
        openWithMargin(alice, ETH_PERP, true, ALICE_SIZE, 0, 1_000e18);

        setOraclePrice(1_800e18);
        fundAndDeposit(bob, 100_000e18);
        // bob's short brings the mark down to the index
        (uint256 x, uint256 y) = getReserves();
        bobSize = uint128(_sqrtBase((x * y / 1_800e18) * 1e18) - x);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, bobSize, 0, block.timestamp);
        assertTrue(isLiquidatable(alice), "alice should be liquidatable");
    }

    function _sumBalances() internal view returns (uint256) {
        return getCollateralBalance(alice) + getCollateralBalance(bob) + getCollateralBalance(carol)
            + getCollateralBalance(liquidator);
    }

    /// @notice Finding 1: a liquidation loss beyond the trader's balance is paid by the insurance
    /// fund into the vault, so the winners' credits stay backed and the last depositor can withdraw.
    function test_Finding1_liquidationShortfallPaidIntoVault() public {
        _setUpUnderwaterLong();
        assertEq(usdc.balanceOf(address(vault)), _sumBalances(), "vault starts fully backed");
        uint256 trackedBefore = _trackedInsurance();
        uint256 vaultTokensBefore = usdc.balanceOf(address(vault));

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(getCollateralBalance(alice), 0, "alice's balance is used up");

        uint256 drawn = usdc.balanceOf(address(vault)) - vaultTokensBefore;
        assertGt(drawn, 0, "fund paid the shortfall into the vault");
        assertLe(drawn, trackedBefore - _trackedInsurance(), "draw is booked as a fund payout");
        // The fund paid the loss; the keeper got nothing from it and the uncollected protocol share
        // of the penalty is dropped, so nothing is socialized or recorded as uncovered.
        assertEq(clearingHouse.totalBadDebt(), 0, "a loss the fund covered was recorded as bad debt");
        (uint256 fromInsurance,,,,) = clearingHouse.shortfallStats(address(usdc));
        assertEq(fromInsurance, drawn, "insurance statistic differs from the draw");

        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, bobSize, 0, block.timestamp);
        // Execution and entry prices round per trade, which can leave a few wei of PnL unbacked. The
        // vAMM fee used to leave a surplus in the vault that hid this; it is now 0 (finding 16).
        assertGe(usdc.balanceOf(address(vault)) + 1e6, _sumBalances(), "balances backed by vault tokens");

        uint256 bobBalance = getCollateralBalance(bob);
        vm.prank(bob);
        clearingHouse.withdraw(address(usdc), bobBalance);
        // The last depositor gets her deposit back up to that wei-level rounding dust.
        vm.prank(carol);
        clearingHouse.withdraw(address(usdc), CAROL_DEPOSIT - 1e6);
        assertEq(usdc.balanceOf(carol), CAROL_DEPOSIT - 1e6, "last depositor withdraws in full");
    }

    /// @notice Finding 1: the draw is capped at the fund's tracked balance and only the rest is
    /// socialized (or recorded uncovered).
    function test_Finding1_drawCappedAtTrackedBalance() public {
        _setUpUnderwaterLong();
        uint256 tracked = 5 * USDC_UNIT;
        _drainInsuranceTo(tracked);
        usdc.mint(address(insuranceFund), 1); // untracked dust must not void the draw
        uint256 vaultTokensBefore = usdc.balanceOf(address(vault));

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);

        assertEq(usdc.balanceOf(address(vault)) - vaultTokensBefore, tracked, "whole tracked balance drawn");
        assertEq(_trackedInsurance(), 0, "fund emptied");
        assertGt(clearingHouse.totalBadDebt(), 0, "rest recorded as bad debt");
    }

    /// @notice Finding 1: a funding debit beyond the payer's vault balance is covered by the fund.
    /// @dev Since finding 10 the shortfall is first carried as funding debt on the position, and the
    /// fund pays it into the vault when the position is liquidated.
    function test_Finding1_fundingDebitBeyondBalancePaidIntoVault() public {
        fundAndDeposit(alice, 1_250e18);
        fundAndDeposit(carol, 100_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);

        uint256 t = block.timestamp;
        for (uint256 i; i < 40; i++) {
            t += 3600;
            vm.warp(t);
            setOraclePrice(1_900e18); // index below mark: longs pay
            settleFunding(carol);
        }

        uint256 aliceBalance = getCollateralBalance(alice);
        uint256 vaultTokensBefore = usdc.balanceOf(address(vault));
        uint256 badDebtBefore = clearingHouse.totalBadDebt();
        vm.recordLogs();
        settleFunding(alice);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        int256 payment;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(clearingHouse) && logs[i].topics[0] == FUNDING_SETTLED) {
                payment = abi.decode(logs[i].data, (int256));
            }
        }
        uint256 debit = uint256(-payment);
        assertGt(debit, aliceBalance, "debit exceeds alice's balance");

        assertEq(getCollateralBalance(alice), 0, "balance used up");
        uint256 debt = clearingHouse.getPosition(alice, ETH_PERP).fundingDebt;
        assertEq(debt, debit - aliceBalance, "rest carried as funding debt");
        assertEq(usdc.balanceOf(address(vault)), vaultTokensBefore, "fund drawn before the position closes");

        // Part of the debt is alice's funding surplus share, owed to the insurance fund itself and
        // backing no receiver's credit (finding 3).
        uint256 carried = clearingHouse.getPosition(alice, ETH_PERP).fundingDebtSurplus;
        assertLe(carried, debt, "carried surplus exceeds the debt");

        // Liquidation settles the debt; the fund pays what the account cannot into the vault, except
        // the carried surplus share, which is dropped.
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, 0, "debt not settled");
        assertGe(usdc.balanceOf(address(vault)) - vaultTokensBefore, debt - carried, "fund covers the debt");
        // The fund covered the shortfall and the uncollected penalty share is dropped: no bad debt.
        assertEq(clearingHouse.totalBadDebt() - badDebtBefore, 0, "funding written off while the fund can pay");
    }
}
