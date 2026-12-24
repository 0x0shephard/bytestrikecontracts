// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {CollateralVault} from "../../src/CollateralVault.sol";
import {MarketRegistry} from "../../src/MarketRegistry.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../../src/ClearingHouseLogic.sol";
import {ClearingHouseFunding} from "../../src/ClearingHouseFunding.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {vAMM} from "../../src/vAMM.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";

/// @notice Round 2 regression tests for wipe-out solvency, recognized custody, funding epochs,
///         un-owed debit weights, and post-socialization fee dust sweeps
///         (CL-01, CL-02, CL-05, CL-06, CL-07, CL-08, CL-09, CL-11, CL-12, CL-13, CL-14, CL-15, CL-16, CL-20, CL-37).
contract R2_WipeoutFundingTest is BaseTest {
    using stdStorage for StdStorage;

    bytes32 internal constant BTC_PERP = keccak256("BTC-PERP");
    bytes32 internal constant SOL_PERP = keccak256("SOL-PERP");

    // =========================================================================
    // Shared Helpers
    // =========================================================================

    function _deployExtraUsdcMarket(bytes32 marketId) internal returns (MockOracle mkOracle, vAMM mkVamm) {
        mkOracle = new MockOracle(INITIAL_ETH_PRICE, 18);
        mkOracle.setMarketRegistry(address(marketRegistry));
        vm.startPrank(admin);
        vAMM impl = new vAMM();
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(mkOracle),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        mkVamm = vAMM(address(new ERC1967Proxy(address(impl), init)));
        mkVamm.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: marketId,
                vamm: address(mkVamm),
                oracle: address(mkOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(
            marketId, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
    }

    function _deployWbtcMarket(bytes32 marketId, MockERC20 wbtc, MockOracle mkOracle)
        internal
        returns (vAMM mkVamm, InsuranceFund mkFund)
    {
        vm.startPrank(admin);
        mkVamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (address(clearingHouse), address(mkOracle), 1e18, 1_000e18, LIQUIDITY_INDEX, 0, 100, 1e18)
                    )
                )
            )
        );
        mkVamm.setRegistry(address(marketRegistry));
        mkFund = new InsuranceFund(address(wbtc), address(clearingHouse));
        FeeRouter mkRouter = new FeeRouter(address(wbtc), address(mkFund), treasury, address(clearingHouse), 5000, 5000);
        mkFund.setFeeRouter(address(mkRouter), true);
        mkFund.setAuthorized(address(clearingHouse), true);
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: marketId,
                vamm: address(mkVamm),
                oracle: address(mkOracle),
                baseAsset: address(weth),
                quoteToken: address(wbtc),
                baseUnit: 1e8,
                feeBps: 0,
                feeRouter: address(mkRouter),
                insuranceFund: address(mkFund)
            })
        );
        clearingHouse.setRiskParams(marketId, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 0);
        vm.stopPrank();
    }

    /// @dev Simulates physical custody drainage (e.g., earlier winner withdrawals) by adjusting both
    ///      physical ERC-20 balance and CollateralVault.accounted(token) to `leaveAmount`.
    function _drainVaultCustody(address token, uint256 leaveAmount) internal {
        uint256 bal = MockERC20(token).balanceOf(address(vault));
        if (bal > leaveAmount) {
            vm.prank(address(vault));
            MockERC20(token).transfer(address(0xdead), bal - leaveAmount);
        } else if (bal < leaveAmount) {
            MockERC20(token).mint(address(vault), leaveAmount - bal);
        }
        stdstore.target(address(vault)).sig("accounted(address)").with_key(token).checked_write(leaveAmount);
    }

    function _setWipeoutHole(address token, uint128 epoch, uint128 hole) internal {
        bytes32 slot32 = keccak256(abi.encode(token, uint256(32)));
        vm.store(address(clearingHouse), slot32, bytes32((uint256(hole) << 128) | uint256(epoch)));
        stdstore.target(address(clearingHouse)).sig("shortfallStats(address)").with_key(token).depth(3)
            .checked_write(uint256(hole));
    }

    function _wipeoutEpoch(address token) internal view returns (uint128) {
        bytes32 slot32 = keccak256(abi.encode(token, uint256(32)));
        return uint128(uint256(vm.load(address(clearingHouse), slot32)));
    }

    function _writeRawFundingClaim(address account, bytes32 marketId, uint256 valueX18) internal {
        bytes32 claimSlot = keccak256(abi.encode(marketId, keccak256(abi.encode(account, uint256(22)))));
        vm.store(address(clearingHouse), claimSlot, bytes32(valueX18));
    }

    function _setupWipeoutWithHole(uint128 holeAmount) internal {
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        fundAndDeposit(bob, 60_000 * USDC_UNIT);

        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 60e18, 0, block.timestamp);
        oracle.setPrice(2_350e18);

        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);

        _drainVaultCustody(address(usdc), 0);
        _setWipeoutHole(address(usdc), 1, holeAmount);
    }

    // =========================================================================
    // CL-01A & CL-01B: ProfitHaircut caps to recognized custody even at hole==0;
    //                  setPause reopen rejects underbacked fundingPot/fundingSurplus
    // =========================================================================

    function test_R2_CL01A_ProfitHaircutCapsToRecognizedCustodyEvenAtHoleZero() public {
        address carol = makeAddr("carol");
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        fundAndDeposit(carol, 5_000 * USDC_UNIT);
        fundAndDeposit(bob, 60_000 * USDC_UNIT);

        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 60e18, 0, block.timestamp);

        oracle.setPrice(2_350e18);

        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);
        assertTrue(vault.wipedOut(address(usdc)));

        _drainVaultCustody(address(usdc), 0);
        assertEq(vault.totalOf(address(usdc)), 0);
        assertEq(vault.accounted(address(usdc)), 0);

        // Hole = 100 USDC (smaller than Alice's ~450 USDC profit)
        _setWipeoutHole(address(usdc), 1, uint128(100 * USDC_UNIT));

        // Winner 1 (Alice) closes: profit is capped to avail (0), absorbing full 100 USDC hole and minting 0 unbacked shares
        vm.expectEmit(true, true, true, false, address(clearingHouse));
        emit IClearingHouse.ProfitHaircut(alice, ETH_PERP, address(usdc), 0);
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 2e18, 0, block.timestamp);

        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "Alice closed");
        assertEq(clearingHouse.wipeoutHole(address(usdc)), 0, "hole absorbed to 0");
        assertEq(vault.balanceOf(alice, address(usdc)), 0, "Alice minted 0 unbacked shares");
        assertEq(vault.totalBalances(address(usdc)), 0, "totalBalances stayed 0");

        // Winner 2 (Carol) closes while hole == 0: haircut STILL caps to recognized custody (0)
        vm.expectEmit(true, true, true, false, address(clearingHouse));
        emit IClearingHouse.ProfitHaircut(carol, ETH_PERP, address(usdc), 0);
        vm.prank(carol);
        clearingHouse.closePosition(ETH_PERP, 2e18, 0, block.timestamp);

        assertEq(clearingHouse.getPosition(carol, ETH_PERP).size, 0, "Carol closed");
        assertEq(vault.balanceOf(carol, address(usdc)), 0, "Carol minted 0 unbacked shares at hole == 0");
        assertEq(vault.totalBalances(address(usdc)), 0, "SOLV preserved: totalBalances == 0 <= totalOf");
    }

    function test_R2_CL01B_SetPauseReopenRejectsUnderbackedFundingPotAndSurplus() public {
        fundAndDeposit(alice, 1_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);

        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);
        assertTrue(vault.wipedOut(address(usdc)));
        assertEq(vault.totalBalances(address(usdc)), 0);

        // Vault holds 500 USDC recognized custody while fundingPot owes 1,000 USDC
        _drainVaultCustody(address(usdc), 500 * USDC_UNIT);
        stdstore.target(address(clearingHouse)).sig("fundingPot(bytes32)").with_key(ETH_PERP)
            .checked_write(1_000 * USDC_UNIT);

        vm.prank(admin);
        vm.expectRevert(ClearingHouse.WipeoutHoleUnfunded.selector);
        vault.setPause(address(usdc), false, false);
        assertTrue(vault.wipedOut(address(usdc)), "must stay wipedOut with underbacked fundingPot");

        // Also rejects underbacked fundingSurplus (pot = 0, surplus = 1,000 USDC vs 500 USDC custody)
        stdstore.target(address(clearingHouse)).sig("fundingPot(bytes32)").with_key(ETH_PERP).checked_write(uint256(0));
        stdstore.target(address(clearingHouse)).sig("fundingSurplus(bytes32)").with_key(ETH_PERP)
            .checked_write(1_000 * USDC_UNIT);

        vm.prank(admin);
        vm.expectRevert(ClearingHouse.WipeoutHoleUnfunded.selector);
        vault.setPause(address(usdc), false, false);
        assertTrue(vault.wipedOut(address(usdc)), "must stay wipedOut with underbacked fundingSurplus");

        // Covering the 500 USDC custody deficit via coverWipeoutHole allows clean reopen
        address rescuer = makeAddr("rescuer");
        usdc.mint(rescuer, 500 * USDC_UNIT);
        vm.startPrank(rescuer);
        usdc.approve(address(clearingHouse), 500 * USDC_UNIT);
        uint256 applied = clearingHouse.coverWipeoutHole(address(usdc), 500 * USDC_UNIT);
        vm.stopPrank();
        assertEq(applied, 500 * USDC_UNIT, "deficit covered");

        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        assertFalse(vault.wipedOut(address(usdc)), "vault reopened once fully backed");
    }

    // =========================================================================
    // CL-02: Direct ERC20 transfer unrecognized by haircut/reopen/sweep;
    //        reclaimVaultExcess recovers recognized excess only
    // =========================================================================

    function test_R2_CL02A_DirectTransferUnrecognizedByHaircutReopenAndSweep() public {
        uint128 holeBefore = uint128(500 * USDC_UNIT);
        _setupWipeoutWithHole(holeBefore);
        assertEq(vault.totalOf(address(usdc)), 0);
        assertEq(vault.accounted(address(usdc)), 0);

        // Ordinary deposit paths revert while wipedOut
        usdc.mint(alice, 1_000 * USDC_UNIT);
        vm.startPrank(alice);
        usdc.approve(address(vault), type(uint256).max);
        vm.expectRevert(bytes("CV: deposits paused"));
        clearingHouse.deposit(address(usdc), 100 * USDC_UNIT);
        vm.expectRevert(bytes("CV: deposits paused"));
        clearingHouse.depositMargin(ETH_PERP, 100 * USDC_UNIT);

        // Direct unsolicited ERC-20 transfer to CollateralVault does NOT raise accounted custody
        usdc.transfer(address(vault), 1_000 * USDC_UNIT);
        assertEq(vault.totalOf(address(usdc)), 1_000 * USDC_UNIT);
        assertEq(vault.accounted(address(usdc)), 0);

        // Closing profitable position still haircuts 100% of profit, absorbs hole, and mints 0 shares
        clearingHouse.closePosition(ETH_PERP, 2e18, 0, block.timestamp);
        vm.stopPrank();

        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0);
        assertEq(vault.balanceOf(alice, address(usdc)), 0, "direct transfer did not bypass haircut or deposit pause");
        assertLt(clearingHouse.wipeoutHole(address(usdc)), holeBefore, "hole absorbed by Alice's profit haircut");

        // Reopen check also ignores direct transfer when fundingPot is underbacked
        _setWipeoutHole(address(usdc), 1, 0);
        stdstore.target(address(clearingHouse)).sig("fundingPot(bytes32)").with_key(ETH_PERP)
            .checked_write(100 * USDC_UNIT);
        vm.prank(admin);
        vm.expectRevert(ClearingHouse.WipeoutHoleUnfunded.selector);
        vault.setPause(address(usdc), false, false);

        // Reopen with 0 claims, then verify sweepFundingSurplus ignores unrecognized direct transfer
        stdstore.target(address(clearingHouse)).sig("fundingPot(bytes32)").with_key(ETH_PERP).checked_write(uint256(0));
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        assertFalse(vault.wipedOut(address(usdc)));

        stdstore.target(address(clearingHouse)).sig("fundingSurplus(bytes32)").with_key(ETH_PERP)
            .checked_write(100 * USDC_UNIT);
        uint256 insBefore = usdc.balanceOf(address(insuranceFund));
        clearingHouse.sweepFundingSurplus(ETH_PERP);
        assertEq(usdc.balanceOf(address(insuranceFund)), insBefore, "direct transfer not swept as fundingSurplus");
        assertEq(clearingHouse.fundingSurplus(ETH_PERP), 100 * USDC_UNIT, "surplus remained booked");
    }

    function test_R2_CL02B_ReclaimVaultExcessRecoversOnlyRecognizedExcessAfterZeroOI() public {
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1, 0, block.timestamp);

        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);
        _drainVaultCustody(address(usdc), 0);
        _setWipeoutHole(address(usdc), 1, uint128(500 * USDC_UNIT));

        // Cover 500 USDC hole cleanly via coverWipeoutHole (recognized custody = 500 USDC)
        address rescuer = makeAddr("rescuer");
        usdc.mint(rescuer, 500 * USDC_UNIT);
        vm.startPrank(rescuer);
        usdc.approve(address(clearingHouse), 500 * USDC_UNIT);
        clearingHouse.coverWipeoutHole(address(usdc), 500 * USDC_UNIT);
        vm.stopPrank();

        // Add an unsolicited 200 USDC direct transfer (unrecognized excess)
        usdc.mint(address(vault), 200 * USDC_UNIT);
        assertEq(vault.totalOf(address(usdc)), 700 * USDC_UNIT);
        assertEq(vault.accounted(address(usdc)), 500 * USDC_UNIT);

        // Reclaim blocked while wipedOut
        vm.prank(admin);
        vm.expectRevert(ClearingHouse.WipeoutHoleUnfunded.selector);
        clearingHouse.reclaimVaultExcess(address(usdc));

        // Reopen with 1-wei OI still active: reclaim blocked while OI > 0
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        vm.prank(admin);
        vm.expectRevert(ClearingHouse.WipeoutHoleUnfunded.selector);
        clearingHouse.reclaimVaultExcess(address(usdc));

        // Close last 1-wei position via liquidation -> OI == 0
        oracle.setPrice(INITIAL_ETH_PRICE);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 1, 0);
        assertFalse(clearingHouse.hasOpenInterest(address(usdc)));

        // Reclaim recovers ONLY recognized excess (~500 USDC), never the 200 USDC direct transfer
        uint256 expectedExcess = vault.accounted(address(usdc));
        assertGe(expectedExcess, 500 * USDC_UNIT);
        assertLt(expectedExcess, 501 * USDC_UNIT);

        vm.prank(admin);
        uint256 excess = clearingHouse.reclaimVaultExcess(address(usdc));
        assertEq(excess, expectedExcess, "reclaimed exact recognized excess");
        assertEq(clearingHouse.fundingSurplus(ETH_PERP), expectedExcess, "booked to fundingSurplus");

        uint256 insBefore = usdc.balanceOf(address(insuranceFund));
        clearingHouse.sweepFundingSurplus(ETH_PERP);
        assertEq(usdc.balanceOf(address(insuranceFund)) - insBefore, expectedExcess, "swept recognized excess to IF");
        assertEq(vault.totalOf(address(usdc)), 200 * USDC_UNIT, "unsolicited direct transfer left untouched");
    }

    // =========================================================================
    // CL-05: coverWipeoutHole refuses unneeded pull at zero OI, covers
    //        max(hole, deficit) with OI, zero-OI excess booked to fundingSurplus
    // =========================================================================

    function test_R2_CL05A_CoverWipeoutHoleRefusesUnneededPullAtZeroOIAndBooksExcess() public {
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);

        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);
        _drainVaultCustody(address(usdc), 0);
        _setWipeoutHole(address(usdc), 1, uint128(500 * USDC_UNIT));

        // Liquidate last open position -> OI drops to 0 and R4-L-1 clears the stale positive hole immediately
        oracle.setPrice(2_000e18);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 1e18, 0);
        assertFalse(clearingHouse.hasOpenInterest(address(usdc)), "OI is 0");
        assertEq(clearingHouse.wipeoutHole(address(usdc)), 0, "R4-L-1: stale positive hole cleared at zero OI");

        // Rescuer calls coverWipeoutHole: refused with AmountZero (0 deficit & 0 hole)
        uint256 tryAmt = 500 * USDC_UNIT;
        address rescuer = makeAddr("rescuer");
        usdc.mint(rescuer, tryAmt);
        vm.startPrank(rescuer);
        usdc.approve(address(clearingHouse), tryAmt);
        vm.expectRevert(ClearingHouse.AmountZero.selector);
        clearingHouse.coverWipeoutHole(address(usdc), tryAmt);
        vm.stopPrank();
        assertEq(usdc.balanceOf(rescuer), tryAmt, "rescuer funds untouched");

        // Recognized zero-OI excess in vault is automatically booked to fundingSurplus on reopen
        usdc.mint(address(vault), 200 * USDC_UNIT);
        vm.prank(address(clearingHouse));
        vault.recordIn(address(usdc), 200 * USDC_UNIT);
        uint256 expectedSurplus = vault.accounted(address(usdc));

        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        assertFalse(vault.wipedOut(address(usdc)), "reopened cleanly at zero OI");
        assertEq(clearingHouse.wipeoutHole(address(usdc)), 0, "stale hole cleared at zero OI");
        assertEq(clearingHouse.fundingSurplus(ETH_PERP), expectedSurplus, "zero-OI excess booked to fundingSurplus");

        uint256 insBefore = usdc.balanceOf(address(insuranceFund));
        clearingHouse.sweepFundingSurplus(ETH_PERP);
        assertEq(usdc.balanceOf(address(insuranceFund)) - insBefore, expectedSurplus, "excess swept cleanly");
    }

    function test_R2_CL05B_CoverWipeoutHoleCoversMaxHoleOrDeficitWithOI() public {
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        assertTrue(clearingHouse.hasOpenInterest(address(usdc)));

        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);
        _drainVaultCustody(address(usdc), 0);

        // L-31: With OI > 0, hole (500) and deficit (700) are disjoint -> needed = 500 + 700 = 1,200 USDC.
        _setWipeoutHole(address(usdc), 1, uint128(500 * USDC_UNIT));
        stdstore.target(address(clearingHouse)).sig("fundingPot(bytes32)").with_key(ETH_PERP)
            .checked_write(700 * USDC_UNIT);

        address rescuer = makeAddr("rescuer");
        usdc.mint(rescuer, 1_500 * USDC_UNIT);
        vm.startPrank(rescuer);
        usdc.approve(address(clearingHouse), 1_500 * USDC_UNIT);
        // Partial payment of 1,000 covers the 700 deficit first and 300 of the 500 hole, leaving 200.
        uint256 applied1 = clearingHouse.coverWipeoutHole(address(usdc), 1_000 * USDC_UNIT);
        assertEq(applied1, 1_000 * USDC_UNIT, "pulled partial cover");
        assertEq(clearingHouse.wipeoutHole(address(usdc)), 200 * USDC_UNIT, "remaining hole = 200");
        // Second call pulls only the remaining 200 USDC (excess approval untouched).
        uint256 applied2 = clearingHouse.coverWipeoutHole(address(usdc), 500 * USDC_UNIT);
        vm.stopPrank();

        assertEq(applied2, 200 * USDC_UNIT, "pulled remaining hole");
        assertEq(usdc.balanceOf(rescuer), 300 * USDC_UNIT, "excess approval not pulled");
        assertEq(clearingHouse.wipeoutHole(address(usdc)), 0, "hole cleared");
        assertEq(vault.totalOf(address(usdc)), 1_200 * USDC_UNIT);
        assertEq(vault.accounted(address(usdc)), 1_200 * USDC_UNIT);

        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        assertFalse(vault.wipedOut(address(usdc)), "reopened after covering hole + deficit");
    }

    // =========================================================================
    // CL-06: Multi-market post-wipeout full close succeeds with fundingDebt-only
    //        sibling and stale sibling margin
    // =========================================================================

    function test_R2_CL06A_MultiMarketPostWipeoutFullCloseWithFundingDebtOnlySibling() public {
        (MockOracle o2, vAMM vamm2) = _deployExtraUsdcMarket(BTC_PERP);
        vm.startPrank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 500);
        clearingHouse.setHoldingFeeRate(BTC_PERP, 500);
        vm.stopPrank();

        fundAndDeposit(alice, 10_000 * USDC_UNIT);
        fundAndDeposit(bob, 150_000 * USDC_UNIT);

        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        clearingHouse.openPosition(BTC_PERP, true, 2e18, 0, block.timestamp);
        vm.stopPrank();

        vm.startPrank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 50e18, 0, block.timestamp);
        clearingHouse.openPosition(BTC_PERP, true, 50e18, 0, block.timestamp);
        vm.stopPrank();
        // Align index to mark (~2225) so both positions are deeply profitable and voluntary closes stay within the 1% fill band
        oracle.setPrice(vamm.getMarkPrice());
        o2.setPrice(vamm2.getMarkPrice());

        // Accrue pre-wipeout holding fees on both markets, then pokeFunding + wipeout
        skipTime(30 minutes);
        vm.startPrank(address(clearingHouse));
        vamm.pokeFunding();
        vamm2.pokeFunding();
        vault.socializeLoss(address(usdc), vault.totalBalances(address(usdc)));
        vm.stopPrank();
        assertTrue(vault.wipedOut(address(usdc)));

        // Both positions are liquidatable solely due to pre-wipeout holding-fee debt, yet equity >> MMR
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP));
        assertTrue(clearingHouse.isLiquidatable(alice, BTC_PERP));

        // Voluntary full closes succeed cleanly on both markets without deadlocking on each other
        vm.startPrank(alice);
        clearingHouse.closePosition(ETH_PERP, 2e18, 0, block.timestamp);
        clearingHouse.closePosition(BTC_PERP, 2e18, 0, block.timestamp);
        vm.stopPrank();

        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "ETH_PERP closed");
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, 0, "ETH_PERP debt settled");
        assertEq(clearingHouse.getPosition(alice, BTC_PERP).size, 0, "BTC_PERP closed");
        assertEq(clearingHouse.getPosition(alice, BTC_PERP).fundingDebt, 0, "BTC_PERP debt settled");
    }

    function test_R2_CL06B_StaleSiblingMarginDoesNotBlockPostWipeoutFullClose() public {
        (MockOracle o2, vAMM vamm2) = _deployExtraUsdcMarket(BTC_PERP);
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 500);

        fundAndDeposit(alice, 10_000 * USDC_UNIT);
        fundAndDeposit(bob, 150_000 * USDC_UNIT);

        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        clearingHouse.openPosition(BTC_PERP, true, 2e18, 0, block.timestamp);
        clearingHouse.addMargin(BTC_PERP, 5_000e18);
        vm.stopPrank();

        vm.startPrank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 50e18, 0, block.timestamp);
        clearingHouse.openPosition(BTC_PERP, true, 50e18, 0, block.timestamp);
        vm.stopPrank();
        oracle.setPrice(vamm.getMarkPrice());
        o2.setPrice(vamm2.getMarkPrice());

        skipTime(30 minutes);
        vm.startPrank(address(clearingHouse));
        vamm.pokeFunding();
        vamm2.pokeFunding();
        vault.socializeLoss(address(usdc), vault.totalBalances(address(usdc)));
        vm.stopPrank();

        assertFalse(clearingHouse.isLiquidatable(alice, BTC_PERP), "BTC_PERP healthy");

        // Profitable ETH_PERP full close pays its small holding-fee debt from newly credited profit
        // despite BTC_PERP's stale 5,000e18 nominal margin
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 2e18, 0, block.timestamp);

        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "ETH_PERP closed");
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, 0, "ETH_PERP debt paid");
        assertFalse(clearingHouse.isLiquidatable(alice, BTC_PERP), "BTC_PERP remains healthy");
    }

    // =========================================================================
    // CL-07: Clamped partial close of liquidatable position during wipeout
    //        reverts PositionLiquidatable
    // =========================================================================

    function test_R2_CL07_ClampedPartialCloseOfLiquidatablePositionRevertsDuringWipeout() public {
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 500);

        fundAndDeposit(alice, 50_000 * USDC_UNIT);
        fundAndDeposit(bob, 100_000 * USDC_UNIT);

        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 50e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 100e18, 0, block.timestamp);
        oracle.setPrice(vamm.getMarkPrice());

        skipTime(1 hours);
        vm.startPrank(address(clearingHouse));
        vamm.pokeFunding();
        vault.socializeLoss(address(usdc), vault.totalBalances(address(usdc)));
        vm.stopPrank();
        assertTrue(vault.wipedOut(address(usdc)));

        _drainVaultCustody(address(usdc), 0);
        _setWipeoutHole(address(usdc), 1, uint128(50_000 * USDC_UNIT));

        clearingHouse.settleFunding(ETH_PERP, alice);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "Alice liquidatable via fundingDebt");
        uint256 debtBefore = clearingHouse.getPosition(alice, ETH_PERP).fundingDebt;
        assertGt(debtBefore, 0);

        // Force reserve floor so selling 50 ETH is clamped to ~4 ETH
        (, uint256 y) = vamm.getReserves();
        forceMinReserves(0, y - 1e18);

        // Requesting full close when vAMM clamps to a partial fill reverts PositionLiquidatable
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.PositionLiquidatable.selector);
        clearingHouse.closePosition(ETH_PERP, 50e18, 0, block.timestamp);

        IClearingHouse.PositionView memory posAfter = clearingHouse.getPosition(alice, ETH_PERP);
        assertEq(posAfter.size, 50e18, "position unchanged");
        assertEq(posAfter.fundingDebt, debtBefore, "debt unchanged");
    }

    // =========================================================================
    // CL-08: Multi-position post-wipeout close waives trade fee and avoids deadlock
    // =========================================================================

    function test_R2_CL08_MultiPositionPostWipeoutCloseWaivesFeeAndAvoidsDeadlock() public {
        (MockOracle o2, vAMM v2) = _deployExtraUsdcMarket(BTC_PERP);
        (MockOracle o3, vAMM v3) = _deployExtraUsdcMarket(SOL_PERP);

        fundAndDeposit(alice, 10_000 * USDC_UNIT);
        fundAndDeposit(bob, 200_000 * USDC_UNIT);

        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(BTC_PERP, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(SOL_PERP, true, 1e18, 0, block.timestamp);
        vm.stopPrank();

        vm.startPrank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 50e18, 0, block.timestamp);
        clearingHouse.openPosition(BTC_PERP, true, 50e18, 0, block.timestamp);
        clearingHouse.openPosition(SOL_PERP, true, 50e18, 0, block.timestamp);
        vm.stopPrank();
        oracle.setPrice(vamm.getMarkPrice());
        o2.setPrice(v2.getMarkPrice());
        o3.setPrice(v3.getMarkPrice());

        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);

        _drainVaultCustody(address(usdc), 5 * USDC_UNIT);
        _setWipeoutHole(address(usdc), 1, uint128(10_000 * USDC_UNIT));

        // Step 1: Close ETH_PERP (pure reduction during wipeout waives trade fee -> full 5 USDC credited)
        vm.startPrank(alice);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
        assertEq(vault.balanceOf(alice, address(usdc)), 5 * USDC_UNIT, "full 5 USDC credited with fee waived");

        // Step 2: Partial and full closes on BTC_PERP and SOL_PERP all succeed without deadlocking
        clearingHouse.closePosition(BTC_PERP, 0.5e18, 0, block.timestamp);
        clearingHouse.closePosition(BTC_PERP, 0.5e18, 0, block.timestamp);
        clearingHouse.closePosition(SOL_PERP, 1e18, 0, block.timestamp);

        // Step 3: All positions closed -> Alice withdraws her full 5 USDC cleanly
        clearingHouse.withdraw(address(usdc), 5 * USDC_UNIT);
        vm.stopPrank();

        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0);
        assertEq(clearingHouse.getPosition(alice, BTC_PERP).size, 0);
        assertEq(clearingHouse.getPosition(alice, SOL_PERP).size, 0);
        assertEq(vault.balanceOf(alice, address(usdc)), 0);
        assertEq(usdc.balanceOf(alice), 5 * USDC_UNIT, "Alice withdrew full 5 USDC");
    }

    // =========================================================================
    // CL-09: Healthy single position under wipeout can full-close via
    //        wallet-funded settlement when mark trails entry OR when profit < fee
    // =========================================================================

    function test_R2_CL09A_HealthySinglePositionClosesViaWalletWhenMarkTrailsEntry() public {
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        fundAndDeposit(bob, 50_000 * USDC_UNIT);

        // Alice opens 2 ETH long at ~2004; Bob sells 25 ETH pushing mark below entry (~1900)
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 25e18, 0, block.timestamp);
        assertLt(vamm.getMarkPrice(), clearingHouse.getPosition(alice, ETH_PERP).entryPriceX18);

        // Index rises so Alice is healthy (!isLiquidatable) even at 0 balance
        oracle.setPrice(2_150e18);

        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);
        _setWipeoutHole(address(usdc), 1, uint128(1_000 * USDC_UNIT));
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "Alice healthy");

        // Fund Alice's wallet and approve ClearingHouse for wallet-funded full-close settlement
        uint256 walletFund = 500 * USDC_UNIT;
        usdc.mint(alice, walletFund);
        uint256 accountedBefore = vault.accounted(address(usdc));

        vm.startPrank(alice);
        usdc.approve(address(clearingHouse), walletFund);

        // L-6: Healthy pure reduction succeeds via wallet-funded settlement (0 shares minted), while flip still reverts
        vm.expectRevert(ClearingHouse.InsufficientQuoteCollateral.selector);
        clearingHouse.openPosition(ETH_PERP, false, 3e18, 0, block.timestamp);

        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 1e18, "partial pure reduction succeeded");

        // Closing the remaining 1 ETH also succeeds via wallet-funded settlement
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
        vm.stopPrank();

        uint256 walletPaid = walletFund - usdc.balanceOf(alice);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "Alice closed in full");
        assertEq(vault.balanceOf(alice, address(usdc)), 0, "0 vault shares minted during wipeout");
        assertGt(walletPaid, 0, "loss settled from wallet");
        assertEq(vault.accounted(address(usdc)) - accountedBefore, walletPaid, "recognized custody recorded");
    }

    function test_R2_CL09B_HealthySinglePositionClosesUnderWipeoutWhenProfitBelowFee() public {
        vm.startPrank(admin);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(ETH_PERP, 50, address(feeRouter), address(insuranceFund));
        vm.stopPrank();

        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        fundAndDeposit(bob, 50_000 * USDC_UNIT);

        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        oracle.setPrice(2_150e18);

        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);
        assertTrue(vault.wipedOut(address(usdc)));
        assertEq(clearingHouse.wipeoutHole(address(usdc)), 0);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "Alice healthy");

        // Trade fee (~20 USDC) is waived on post-wipeout pure reduction so closing with ~8 USDC profit succeeds
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 2e18, 0, block.timestamp);

        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "Alice closed cleanly");
        assertGt(vault.balanceOf(alice, address(usdc)), 0, "Alice received positive realized profit");
    }

    // =========================================================================
    // CL-11: State-free _unowedSpend weights keep healthy sibling backed after
    //        owed penalty increases
    // =========================================================================

    function test_R2_CL11_StateFreeUnowedSpendKeepsHealthySiblingBacked() public {
        _deployExtraUsdcMarket(BTC_PERP);
        fundAndDeposit(alice, 1_010 * USDC_UNIT);

        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 0.5e18, 0, block.timestamp);
        clearingHouse.openPosition(BTC_PERP, true, 0.5e18, 0, block.timestamp);
        uint256 rem = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        clearingHouse.addMargin(ETH_PERP, rem / 2);
        clearingHouse.addMargin(BTC_PERP, rem - rem / 2);
        vm.stopPrank();

        // Book 400 USDC owed penalty on BTC_PERP (slot 27, epoch 0)
        bytes32 owedSlot = keccak256(abi.encode(BTC_PERP, keccak256(abi.encode(alice, uint256(27)))));
        vm.store(address(clearingHouse), owedSlot, bytes32(uint256(400 * USDC_UNIT)));

        // Step 1: ETH_PERP pays 200e18 funding debt (records consumed margin weight)
        bytes32 m1Pos = keccak256(abi.encode(ETH_PERP, keccak256(abi.encode(alice, uint256(3)))));
        vm.store(address(clearingHouse), bytes32(uint256(m1Pos) + 6), bytes32(uint256(200e18)));
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, 0, "Step 1 paid 200");

        // Step 2: BTC_PERP owed penalty increases 400 -> 610 USDC
        uint256 owed2 = 610 * USDC_UNIT;
        vm.store(address(clearingHouse), owedSlot, bytes32(owed2));
        uint256 unowedBefore = vault.balanceOf(alice, address(usdc)) - owed2;
        assertGt(unowedBefore, 190 * USDC_UNIT);

        // Step 3: ETH_PERP accrues 5e18 funding debt -> paid in full; healthy ETH_PERP stays non-liquidatable
        vm.store(address(clearingHouse), bytes32(uint256(m1Pos) + 6), bytes32(uint256(5e18)));
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, 0, "ETH_PERP paid 5e18 debt");
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "healthy ETH_PERP stays non-liquidatable");

        // Step 4: BTC_PERP accrues 200e18 funding debt -> capped to its pro-rata weight, preserving ETH_PERP backing
        bytes32 m2Pos = keccak256(abi.encode(BTC_PERP, keccak256(abi.encode(alice, uint256(3)))));
        vm.store(address(clearingHouse), bytes32(uint256(m2Pos) + 6), bytes32(uint256(200e18)));
        clearingHouse.settleFunding(BTC_PERP, alice);

        uint256 unowedAfter = vault.balanceOf(alice, address(usdc)) - owed2;
        assertGt(unowedAfter, 35 * USDC_UNIT, "BTC_PERP capped pro-rata; ETH_PERP unowed backing preserved");
    }

    // =========================================================================
    // CL-12: roundCreditTotalX18 reserved in _payablePotUnits so receiver cannot
    //        drain parked round-credit units
    // =========================================================================

    function test_R2_CL12_RoundCreditTotalReservedInPayablePotUnits() public {
        MockERC20 usdc6 = new MockERC20("USDC6", "USDC6", 6);
        MockOracle o6 = new MockOracle(INITIAL_ETH_PRICE, 18);
        o6.setMarketRegistry(address(marketRegistry));
        bytes32 m6 = keccak256("ETH-USDC6");

        vm.startPrank(admin);
        oracle.setSymbolPrice("USDC6", 1e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc6),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: uint16(LIQUIDATION_PENALTY_BPS),
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC6"
            })
        );
        vAMM v6 = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (
                            address(clearingHouse),
                            address(o6),
                            INITIAL_ETH_PRICE,
                            INITIAL_BASE_RESERVE,
                            LIQUIDITY_INDEX,
                            0,
                            FUNDING_MAX_BPS_PER_HOUR,
                            FUNDING_K
                        )
                    )
                )
            )
        );
        v6.setRegistry(address(marketRegistry));
        InsuranceFund f6 = new InsuranceFund(address(usdc6), address(clearingHouse));
        FeeRouter r6 = new FeeRouter(address(usdc6), address(f6), treasury, address(clearingHouse), 5000, 5000);
        f6.setFeeRouter(address(r6), true);
        f6.setAuthorized(address(clearingHouse), true);
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: m6,
                vamm: address(v6),
                oracle: address(o6),
                baseAsset: address(weth),
                quoteToken: address(usdc6),
                baseUnit: 1e6,
                feeBps: 0,
                feeRouter: address(r6),
                insuranceFund: address(f6)
            })
        );
        clearingHouse.setRiskParams(m6, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 0);
        vm.stopPrank();

        address[5] memory payers = [makeAddr("p0"), makeAddr("p1"), makeAddr("p2"), makeAddr("p3"), makeAddr("p4")];
        for (uint256 i = 0; i < 5; i++) {
            usdc6.mint(payers[i], 5_000e6);
            vm.startPrank(payers[i]);
            usdc6.approve(address(vault), type(uint256).max);
            clearingHouse.deposit(address(usdc6), 5_000e6);
            clearingHouse.openPosition(m6, true, 1e18, 0, block.timestamp);
            vm.stopPrank();
        }
        usdc6.mint(bob, 5_000e6);
        vm.startPrank(bob);
        usdc6.approve(address(vault), type(uint256).max);
        clearingHouse.deposit(address(usdc6), 5_000e6);
        clearingHouse.openPosition(m6, false, 1e18, 0, block.timestamp);
        vm.stopPrank();

        uint256 mark = v6.getMarkPrice();
        o6.setPrice(mark - 8.64e14);
        skipTime(1);

        for (uint256 i = 0; i < 5; i++) {
            clearingHouse.settleFunding(m6, payers[i]);
            assertGt(clearingHouse.getPosition(payers[i], m6).fundingRoundCreditX18, 9e11);
        }
        assertEq(clearingHouse.fundingPot(m6), 5, "5 raw units parked for round credits + fractional carry");

        // Give Bob a 5-unit prior funding claim directly in slot 22 (_fundingClaimsRaw)
        _writeRawFundingClaim(bob, m6, 5e12);
        assertEq(clearingHouse.fundingClaims(bob, m6), 5e12);

        // Bob settles: _payablePotUnits reserves roundCreditTotalX18, so Bob drains 0 of the 5 parked units
        uint256 bobBalBefore = vault.balanceOf(bob, address(usdc6));
        clearingHouse.settleFunding(m6, bob);
        assertEq(clearingHouse.fundingPot(m6), 5, "receiver could not drain parked round-credit units");
        assertEq(vault.balanceOf(bob, address(usdc6)), bobBalBefore, "Bob received 0 from reserved pot");

        // Payers consume ~0.95 raw unit each from their round credits -> surplus books cleanly from preserved pot
        skipTime(95);
        for (uint256 i = 0; i < 5; i++) {
            clearingHouse.settleFunding(m6, payers[i]);
        }

        uint256 carryAfter = uint256(vm.load(address(clearingHouse), keccak256(abi.encode(m6, uint256(28)))));
        assertGe(clearingHouse.fundingSurplus(m6), 3, "surplus booked cleanly from preserved pot");
        assertLt(carryAfter, 1e12, "carry stays sub-unit with no unbacked surplus IOU");
    }

    // =========================================================================
    // CL-13: protectedPotUnits prevents socialized depositor funds from being
    //        diverted into protocol fundingSurplus
    // =========================================================================

    function test_R2_CL13_ProtectedPotUnitsPreventsSocializedDiversionToSurplus() public {
        uint256 insBal = usdc.balanceOf(address(insuranceFund));
        vm.prank(address(clearingHouse));
        insuranceFund.payout(address(0xdead), insBal);
        assertEq(usdc.balanceOf(address(insuranceFund)), 0);

        address alice1 = makeAddr("alice1");
        address alice2 = makeAddr("alice2");
        address charlie = makeAddr("charlie");

        fundAndDeposit(alice1, 10_000 * USDC_UNIT);
        fundAndDeposit(alice2, 10_000 * USDC_UNIT);
        fundAndDeposit(bob, 10_000 * USDC_UNIT);
        fundAndDeposit(charlie, 10_000 * USDC_UNIT);

        vm.prank(alice1);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        vm.prank(alice2);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 2e18, 0, block.timestamp);

        // Interval 1 (mark > index): longs accrue unbooked surplus share
        oracle.setPrice(1_800e18);
        skipTime(1 hours);
        vm.prank(address(clearingHouse));
        vamm.pokeFunding();

        // Interval 2 (mark < index, 2 hours): shorts owe longs; alice1/alice2 become net receivers
        oracle.setPrice(2_600e18);
        skipTime(1 hours);
        vm.prank(address(clearingHouse));
        vamm.pokeFunding();
        skipTime(1 hours);
        vm.prank(address(clearingHouse));
        vamm.pokeFunding();

        // Bob is bankrupt and liquidated -> socializeLoss fills fundingPot with protectedPotUnits.
        // Empty any trade fees accumulated in insuranceFund during position opens so 100% of
        // Bob's funding shortfall is socialized from Charlie.
        uint256 feesInFund = usdc.balanceOf(address(insuranceFund));
        if (feesInFund > 0) {
            vm.prank(address(clearingHouse));
            insuranceFund.payout(address(0xdead), feesInFund);
        }
        oracle.setPrice(vamm.getMarkPrice());
        uint256 bobBal = vault.balanceOf(bob, address(usdc));
        vm.prank(address(clearingHouse));
        vault.settlePnL(bob, address(usdc), -int256(bobBal));

        uint256 charlieBefore = vault.balanceOf(charlie, address(usdc));
        vm.prank(liquidator);
        clearingHouse.liquidate(bob, ETH_PERP, 2e18, 0);
        assertEq(clearingHouse.getPosition(bob, ETH_PERP).size, 0);
        assertLt(vault.balanceOf(charlie, address(usdc)), charlieBefore, "Charlie socialized for receiver pot");

        // Net-receiving longs settle: protectedPotUnits blocks any diversion into protocol fundingSurplus
        uint256 a1Before = vault.balanceOf(alice1, address(usdc));
        uint256 a2Before = vault.balanceOf(alice2, address(usdc));
        clearingHouse.settleFunding(ETH_PERP, alice1);
        clearingHouse.settleFunding(ETH_PERP, alice2);

        assertEq(clearingHouse.fundingSurplus(ETH_PERP), 0, "socialized funds must NOT be diverted to fundingSurplus");
        assertGt(vault.balanceOf(alice1, address(usdc)), a1Before, "alice1 received funding from pot");
        assertGt(vault.balanceOf(alice2, address(usdc)), a2Before, "alice2 received funding from pot");

        vm.expectRevert(ClearingHouse.AmountZero.selector);
        clearingHouse.sweepFundingSurplus(ETH_PERP);
        assertEq(usdc.balanceOf(address(insuranceFund)), 0, "InsuranceFund received 0 socialized depositor funds");
    }

    // =========================================================================
    // CL-14: Dust-wipeout excess stays in vault custody / not swept into M1
    //        fundingSurplus while M2 has open interest
    // =========================================================================

    function test_R2_CL14_DustWipeoutExcessNotSweptIntoM1SurplusWhileM2HasOI() public {
        MockERC20 wbtc = new MockERC20("WBTC", "WBTC", 8);
        MockOracle o1 = new MockOracle(1e18, 18);
        MockOracle o2 = new MockOracle(1e18, 18);
        o1.setMarketRegistry(address(marketRegistry));
        o2.setMarketRegistry(address(marketRegistry));

        vm.startPrank(admin);
        oracle.setSymbolPrice("WBTC", 100_000e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(wbtc),
                baseUnit: 1e8,
                haircutBps: 0,
                liqIncentiveBps: uint16(LIQUIDATION_PENALTY_BPS),
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "WBTC"
            })
        );
        vm.stopPrank();

        bytes32 m1 = keccak256("M1-WBTC");
        bytes32 m2 = keccak256("M2-WBTC");
        (vAMM v1, InsuranceFund if1) = _deployWbtcMarket(m1, wbtc, o1);
        _deployWbtcMarket(m2, wbtc, o2);

        address carol = makeAddr("carol");
        address dave = makeAddr("dave");
        address[4] memory users = [bob, alice, carol, dave];
        uint256[4] memory amts = [uint256(60_000), 60_000, 440_000, 440_000];
        for (uint256 i = 0; i < 4; i++) {
            wbtc.mint(users[i], amts[i]);
            vm.startPrank(users[i]);
            wbtc.approve(address(vault), type(uint256).max);
            clearingHouse.deposit(address(wbtc), amts[i]);
            vm.stopPrank();
        }
        vm.prank(bob);
        clearingHouse.openPosition(m1, true, 0.01e18, 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.openPosition(m1, false, 0.01e18, 0, block.timestamp);
        vm.prank(carol);
        clearingHouse.openPosition(m2, true, 0.02e18, 0, block.timestamp);
        vm.prank(dave);
        clearingHouse.openPosition(m2, false, 0.02e18, 0, block.timestamp);

        skipTime(2 hours);
        o1.setPrice(0.905e18);
        vm.prank(admin);
        v1.resetReserves(0.905e18, 1_000e18);

        // Liquidate bob in M1 -> triggers dust wipeout while M2 still has open interest
        vm.prank(liquidator);
        clearingHouse.liquidate(bob, m1, 0.01e18, 0);

        assertTrue(vault.wipedOut(address(wbtc)), "dust wipeout triggered");
        assertEq(clearingHouse.wipeoutHole(address(wbtc)), 0, "hole stayed 0");
        assertEq(clearingHouse.fundingSurplus(m1), 0, "dust-wipeout excess NOT booked into M1 fundingSurplus");

        vm.expectRevert(ClearingHouse.AmountZero.selector);
        clearingHouse.sweepFundingSurplus(m1);

        vm.prank(admin);
        vm.expectRevert(ClearingHouse.WipeoutHoleUnfunded.selector);
        clearingHouse.reclaimVaultExcess(address(wbtc));

        assertEq(wbtc.balanceOf(address(if1)), 0, "IF1 confiscated 0 sibling collateral");
        assertEq(wbtc.balanceOf(address(vault)), 1_000_000, "full 1M sat retained in vault custody");
    }

    // =========================================================================
    // CL-15: Pre-wipeout Epoch-0 fundingClaims voided across rollover; Epoch-1
    //        pot goes to legitimate Epoch-1 receiver
    // =========================================================================

    function test_R2_CL15_PreWipeoutFundingClaimsVoidedAcrossEpochRollover() public {
        fundAndDeposit(alice, 10_000 * USDC_UNIT);
        fundAndDeposit(bob, 10_000 * USDC_UNIT);

        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 2e18, 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);

        oracle.setPrice(2_600e18);
        skipTime(1 hours);
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertGt(clearingHouse.fundingClaims(alice, ETH_PERP), 40 * USDC_UNIT, "Epoch-0 claim booked");

        vm.startPrank(alice);
        clearingHouse.closePosition(ETH_PERP, 2e18, 0, block.timestamp);
        clearingHouse.withdraw(address(usdc), vault.balanceOf(alice, address(usdc)));
        vm.stopPrank();
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0);
        assertEq(vault.balanceOf(alice, address(usdc)), 0);

        uint256 insBal = usdc.balanceOf(address(insuranceFund));
        vm.prank(address(insuranceFund));
        usdc.transfer(address(0xdead), insBal);

        oracle.setPrice(vamm.getMarkPrice());
        uint256 bobBal = vault.balanceOf(bob, address(usdc));
        vm.prank(address(clearingHouse));
        vault.settlePnL(bob, address(usdc), -int256(bobBal));
        vm.prank(liquidator);
        clearingHouse.liquidate(bob, ETH_PERP, 2e18, 0);

        assertTrue(vault.wipedOut(address(usdc)));
        assertFalse(clearingHouse.hasOpenInterest(address(usdc)));
        assertEq(clearingHouse.fundingPot(ETH_PERP), 0);
        assertEq(clearingHouse.fundingClaims(alice, ETH_PERP), 0, "Epoch-0 claim voided on rollover");

        // Clean reopen into Epoch 1
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        assertFalse(vault.wipedOut(address(usdc)));

        address charlie = makeAddr("charlie");
        address dave = makeAddr("dave");
        fundAndDeposit(charlie, 10_000 * USDC_UNIT);
        fundAndDeposit(dave, 10_000 * USDC_UNIT);

        skipBlocks(1);
        vm.prank(charlie);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        vm.prank(dave);
        clearingHouse.openPosition(ETH_PERP, false, 2e18, 0, block.timestamp);

        oracle.setPrice(2_600e18);
        skipTime(1 hours);
        clearingHouse.settleFunding(ETH_PERP, dave);
        uint256 potEpoch1 = clearingHouse.fundingPot(ETH_PERP);
        assertGt(potEpoch1, 40 * USDC_UNIT, "Dave funded Epoch-1 pot");

        // Pre-wipeout ghost Alice settles: receives 0 and leaves Epoch-1 pot intact
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(vault.balanceOf(alice, address(usdc)), 0, "ghost Alice received 0");
        assertEq(clearingHouse.fundingPot(ETH_PERP), potEpoch1, "Epoch-1 pot untouched");

        // Legitimate Epoch-1 receiver Charlie receives the full Epoch-1 pot
        uint256 charlieBefore = vault.balanceOf(charlie, address(usdc));
        clearingHouse.settleFunding(ETH_PERP, charlie);
        assertGt(vault.balanceOf(charlie, address(usdc)) - charlieBefore, 40 * USDC_UNIT, "Charlie paid from Epoch-1 pot");
        assertEq(clearingHouse.fundingClaims(charlie, ETH_PERP), 0, "Charlie fully paid");
    }

    // =========================================================================
    // CL-16: fundingSurplusCarryX18 cleared on epoch rollover so Epoch-1 pot
    //        is not confiscated
    // =========================================================================

    function test_R2_CL16_SurplusCarryClearedOnEpochRollover() public {
        fundAndDeposit(alice, 10_000 * USDC_UNIT);
        fundAndDeposit(bob, 10_000 * USDC_UNIT);

        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 4e18, 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);

        // Give Bob an 80 USDC unpaid fundingClaim in slot 22 while pot == 0
        _writeRawFundingClaim(bob, ETH_PERP, 80 * USDC_UNIT);
        assertEq(clearingHouse.fundingPot(ETH_PERP), 0);

        oracle.setPrice(2_400e18);
        skipTime(50 minutes);

        // Bob settles with net > 0 while pot == 0 -> multi-unit carry written to slot 28
        clearingHouse.settleFunding(ETH_PERP, bob);
        bytes32 carrySlot = keccak256(abi.encode(ETH_PERP, uint256(28)));
        assertGt(uint256(vm.load(address(clearingHouse), carrySlot)), 25 * USDC_UNIT, "Epoch-0 carry stored");

        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 2e18, 0, block.timestamp);
        uint256 aliceBal = vault.balanceOf(alice, address(usdc));
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), aliceBal);

        uint256 insBal = usdc.balanceOf(address(insuranceFund));
        vm.prank(address(clearingHouse));
        insuranceFund.payout(address(0xdead), insBal);

        // Bob trade-loss liquidation triggers wipeout & epoch rollover -> clears fundingSurplusCarryX18!
        oracle.setPrice(2_000e18);
        uint256 bobBal = vault.balanceOf(bob, address(usdc));
        vm.prank(address(clearingHouse));
        vault.settlePnL(bob, address(usdc), -int256(bobBal));
        vm.prank(liquidator);
        clearingHouse.liquidate(bob, ETH_PERP, 4e18, 0);

        assertTrue(vault.wipedOut(address(usdc)));
        assertFalse(clearingHouse.hasOpenInterest(address(usdc)));
        assertEq(uint256(vm.load(address(clearingHouse), carrySlot)), 0, "fundingSurplusCarryX18 cleared on rollover");

        // Reopen into Epoch 1 with balanced OI (0 new surplus)
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);

        address charlie = makeAddr("charlie");
        address dave = makeAddr("dave");
        fundAndDeposit(charlie, 10_000 * USDC_UNIT);
        fundAndDeposit(dave, 10_000 * USDC_UNIT);

        skipBlocks(1);
        vm.prank(charlie);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        vm.prank(dave);
        clearingHouse.openPosition(ETH_PERP, false, 2e18, 0, block.timestamp);

        oracle.setPrice(2_400e18);
        skipTime(1 hours);
        uint256 surplusBefore = clearingHouse.fundingSurplus(ETH_PERP);
        clearingHouse.settleFunding(ETH_PERP, dave);

        assertEq(clearingHouse.fundingSurplus(ETH_PERP), surplusBefore, "Epoch-1 pot NOT confiscated by stale carry");
        assertGt(clearingHouse.fundingPot(ETH_PERP), 30 * USDC_UNIT, "full Epoch-1 funding stays in pot");

        uint256 charlieBefore = vault.balanceOf(charlie, address(usdc));
        clearingHouse.settleFunding(ETH_PERP, charlie);
        assertGt(vault.balanceOf(charlie, address(usdc)) - charlieBefore, 30 * USDC_UNIT, "Charlie received full Epoch-1 funding");
    }

    // =========================================================================
    // CL-20: Subsequent shortfall at totalBalances == 0 does NOT bump
    //        _wipeoutState.epoch or wipe post-wipeout owed penalty
    // =========================================================================

    function test_R2_CL20_SubsequentShortfallAtZeroBalancesPreservesPostWipeoutOwedPenalty() public {
        // Empty insurance fund so shortfalls reach socializeLoss
        uint256 insBal = usdc.balanceOf(address(insuranceFund));
        if (insBal > 0) {
            vm.prank(address(insuranceFund));
            usdc.transfer(address(0xdead), insBal);
        }

        address charlie = makeAddr("charlie");
        fundAndDeposit(charlie, 1_000 * USDC_UNIT);
        fundAndDeposit(bob, 3_000 * USDC_UNIT);
        fundAndDeposit(alice, 4_500 * USDC_UNIT);

        // Open longs: Charlie 2 ETH, Bob 10 ETH (fits 1% band in 1 call), Alice 20 ETH (capped > 1% band)
        vm.prank(charlie);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 20e18, 0, block.timestamp);

        // Admin pushes mark down sharply (~995) so all three longs are deeply underwater
        fundAndDeposit(admin, 500_000 * USDC_UNIT);
        vm.prank(admin);
        clearingHouse.openPosition(ETH_PERP, false, 450e18, 0, block.timestamp);
        uint256 adminBal = vault.balanceOf(admin, address(usdc));
        vm.prank(address(clearingHouse));
        vault.settlePnL(admin, address(usdc), -int256(adminBal));
        insBal = usdc.balanceOf(address(insuranceFund));
        if (insBal > 0) {
            vm.prank(address(insuranceFund));
            usdc.transfer(address(0xdead), insBal);
        }

        // 1. Full liquidation of Bob (10 ETH) realizes shortfall > remaining vault balances -> wipes vault (epoch 0 -> 1)
        oracle.setPrice(vamm.getMarkPrice());
        vm.prank(liquidator);
        clearingHouse.liquidate(bob, ETH_PERP, 10e18, 0);

        assertTrue(vault.wipedOut(address(usdc)), "vault wiped out");
        assertEq(vault.totalBalances(address(usdc)), 0, "totalBalances == 0");
        assertEq(_wipeoutEpoch(address(usdc)), 1, "initial wipeout bumped epoch to 1");

        // 2. Band-capped partial liquidation of Alice (20 ETH -> ~14.4 ETH filled) during active wipe-out:
        //    R8 L-2 waives new protocol penalty share (routeUnits = 0) while keeping keeper reward & epoch 1 intact
        skipBlocks(1);
        oracle.setPrice(vamm.getMarkPrice());
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 20e18, 0);

        assertGt(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "Alice band-capped partial liquidation");
        assertEq(_wipeoutEpoch(address(usdc)), 1, "subsequent shortfall at totalBalances == 0 did not bump epoch");
        assertEq(
            clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP),
            0,
            "R8 L-2: partial liquidation during active wipe-out must not book new protocol penalty share"
        );

        // Seed an epoch-1 owed penalty entry (e.g., recorded after a reopen in epoch 1) to verify CL-20:
        // a subsequent zero-balance shortfall must NOT bump _wipeoutState.epoch or wipe epoch-1 owed entries.
        uint256 syntheticOwed = 50 * USDC_UNIT;
        bytes32 owedSlot = keccak256(abi.encode(ETH_PERP, keccak256(abi.encode(alice, uint256(27)))));
        bytes32 epochSlot = keccak256(abi.encode(ETH_PERP, keccak256(abi.encode(alice, uint256(33)))));
        vm.store(address(clearingHouse), owedSlot, bytes32(syntheticOwed));
        vm.store(address(clearingHouse), epochSlot, bytes32(uint256(1)));
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), syntheticOwed, "epoch-1 owed seeded");

        // 3. Full liquidation of bankrupt Charlie at totalBalances == 0 must NOT bump epoch or wipe Alice's owed penalty
        skipBlocks(1);
        oracle.setPrice(vamm.getMarkPrice());
        vm.prank(liquidator);
        clearingHouse.liquidate(charlie, ETH_PERP, 2e18, 0);

        assertEq(_wipeoutEpoch(address(usdc)), 1, "epoch remained 1 across subsequent zero-balance shortfall");
        assertEq(
            clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP),
            syntheticOwed,
            "Alice's epoch-1 owed penalty preserved across zero-balance shortfall"
        );
    }

    // =========================================================================
    // CL-37: Post-socialization dual-ledger (1, 1) dust sweep succeeds and
    //        unblocks InsuranceFund router revocation
    // =========================================================================

    function test_R2_CL37_PostSocializationDualLedgerDustSweepSucceeds() public {
        bytes32 mkt = keccak256("CL37-MKT");

        vm.startPrank(admin);
        MockERC20 token = new MockERC20("PlainUSDC", "USDC", 6);
        MockERC20 baseAsset = new MockERC20("Base", "BASE", 18);
        MockOracle pxOracle = new MockOracle(100e18, 18);
        pxOracle.setSymbolPrice("USDC", 1e18);

        CollateralVault cv = new CollateralVault();
        cv.setOracle(address(pxOracle));
        MarketRegistry reg = new MarketRegistry();
        pxOracle.setMarketRegistry(address(reg));

        ClearingHouse impl = new ClearingHouse(address(new ClearingHouseLogic()), address(new ClearingHouseFunding()));
        ClearingHouse ch = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(impl),
                    abi.encodeWithSelector(ClearingHouse.initialize.selector, address(cv), address(reg), admin)
                )
            )
        );
        InsuranceFund fund = new InsuranceFund(address(token), address(ch));
        FeeRouter router = new FeeRouter(address(token), address(fund), treasury, address(ch), 5_000, 5_000);
        fund.setFeeRouter(address(router), true);
        cv.setClearinghouse(address(ch));
        reg.setClearingHouse(address(ch));

        cv.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(token),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 200,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC"
            })
        );
        vAMM mkVamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeWithSelector(
                        vAMM.initialize.selector,
                        address(ch),
                        address(pxOracle),
                        100e18,
                        1_000_000e18,
                        uint128(1e24),
                        uint16(0),
                        100,
                        1e18
                    )
                )
            )
        );
        mkVamm.setRegistry(address(reg));
        reg.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: mkt,
                vamm: address(mkVamm),
                oracle: address(pxOracle),
                baseAsset: address(baseAsset),
                quoteToken: address(token),
                baseUnit: 1e18,
                feeBps: 10,
                feeRouter: address(router),
                insuranceFund: address(fund)
            })
        );
        ch.setRiskParams(mkt, 1000, 500, 200, 204e12, 0, 0);
        ch.setWhitelistedLiquidator(liquidator, true);
        vm.stopPrank();

        token.mint(bob, 100_000e6);
        vm.startPrank(bob);
        token.approve(address(cv), 100_000e6);
        ch.deposit(address(token), 100_000e6);
        vm.stopPrank();

        token.mint(alice, 1_000e6);
        vm.startPrank(alice);
        token.approve(address(cv), 1_000e6);
        ch.deposit(address(token), 1_000e6);
        ch.openPosition(mkt, true, 90e18, 0, block.timestamp);
        uint256 reservedUnits = (ch._totalReservedMargin(alice) + 1e12 - 1) / 1e12;
        uint256 aliceBal = cv.balanceOf(alice, address(token));
        if (aliceBal > reservedUnits) ch.withdraw(address(token), aliceBal - reservedUnits);
        vm.stopPrank();

        // Pause withdrawals so liquidation penalty stays booked on router
        vm.prank(admin);
        cv.setPause(address(token), false, true);

        pxOracle.setPrice(92e18);
        assertTrue(ch.isLiquidatable(alice, mkt));
        vm.prank(liquidator);
        ch.liquidate(alice, mkt, 90e18, 0);
        assertEq(ch.pendingLiqPenalties(address(router), address(token)), 102);

        // Apply 1% partial socialization -> lossIndex == 0.99e27
        uint256 total = cv.totalBalances(address(token));
        uint256 pad = (100 - (total % 100)) % 100;
        if (pad > 0) {
            token.mint(bob, pad);
            vm.startPrank(bob);
            token.approve(address(cv), pad);
            ch.deposit(address(token), pad);
            vm.stopPrank();
            total = cv.totalBalances(address(token));
        }
        vm.prank(address(ch));
        cv.socializeLoss(address(token), total / 100);
        assertEq(cv.lossIndex(address(token)), 99e25);
        assertEq(cv.balanceOf(address(router), address(token)), 100);

        // Tiny trade generates 1 raw unit trade fee -> (1, 100) pending across 103 shares (101 balance)
        vm.roll(block.number + 1);
        vm.prank(bob);
        ch.openPosition(mkt, true, 5e12, 0, block.timestamp);
        assertEq(ch.pendingTradeFees(address(router), address(token)), 1);
        assertEq(ch.pendingLiqPenalties(address(router), address(token)), 100);

        // Unpause withdrawals and rotate market to replacement router/fund
        vm.startPrank(admin);
        cv.setPause(address(token), false, false);
        InsuranceFund fund2 = new InsuranceFund(address(token), address(ch));
        FeeRouter router2 = new FeeRouter(address(token), address(fund2), treasury, address(ch), 5_000, 5_000);
        fund2.setFeeRouter(address(router2), true);
        reg.grantRole(reg.PARAM_ADMIN_ROLE(), admin);
        reg.setMarketParams(mkt, 10, address(router2), address(fund2));
        vm.stopPrank();

        // First sweepFees reduces router to (1, 1) dust state (3 shares, 2 balance)
        ch.sweepFees(address(router), address(token));
        assertEq(cv.sharesOf(address(router), address(token)), 3);
        assertEq(cv.balanceOf(address(router), address(token)), 2);
        assertEq(ch.pendingTradeFees(address(router), address(token)), 1);
        assertEq(ch.pendingLiqPenalties(address(router), address(token)), 1);

        // Second sweepFees triggers the (1, 1) dual-ledger dust escape, sweeping both ledgers cleanly
        vm.expectEmit(true, true, false, true, address(ch));
        emit ClearingHouse.FeesSwept(address(router), address(token), 1, 1);
        ch.sweepFees(address(router), address(token));

        assertEq(ch.pendingTradeFees(address(router), address(token)), 0, "trade ledger cleared");
        assertEq(ch.pendingLiqPenalties(address(router), address(token)), 0, "liq ledger cleared");
        assertEq(cv.balanceOf(address(router), address(token)), 0, "router vault balance cleared");
        assertEq(cv.sharesOf(address(router), address(token)), 0, "router vault shares cleared");

        // Retired router revocation now succeeds
        vm.prank(admin);
        fund.setFeeRouter(address(router), false);
        assertFalse(fund.isRouter(address(router)), "retired router revoked cleanly");
    }

    // =========================================================================
    // Stage 4 R1: Surviving nonzero pot preserved on reopen & duplicate wipeout
    //             epoch rolls skipped
    // =========================================================================

    function test_R2_R1_SurvivingPotNotConfiscatedAndDuplicateEpochRollSkipped() public {
        (MockOracle o2, vAMM v2) = _deployExtraUsdcMarket(BTC_PERP);
        address carol = makeAddr("carol");

        // Open balanced positions on ETH_PERP and BTC_PERP (carol is BTC_PERP receiver, alice/bob on ETH_PERP)
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        fundAndDeposit(bob, 5_000 * USDC_UNIT);
        fundAndDeposit(carol, 5_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);
        vm.prank(carol);
        clearingHouse.openPosition(BTC_PERP, true, 1e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(BTC_PERP, false, 1e18, 0, block.timestamp);

        // Fund BTC_PERP pot from bob -> carol (1h funding cap = 25 USDC on 1 ETH at $600 spread)
        o2.setPrice(2_600e18);
        skipTime(1 hours);
        clearingHouse.settleFunding(BTC_PERP, bob);
        uint256 btcPotBefore = clearingHouse.fundingPot(BTC_PERP);
        assertGt(btcPotBefore, 20 * USDC_UNIT, "BTC_PERP has surviving pot");

        // Carol keeps her position until after funding settles? Even simpler: carol opens -> funding accrues ->
        // bob pays pot -> carol closes before wipeout? No, closing settles! Keep carol's claim unfunded?
        // Actually, keep BTC_PERP pot funded (25 USDC) and trigger wipeout; then carol stays open and covers hole,
        // OR reopen with zero OI after bob/alice close on ETH_PERP while carol's funding pot survives partial cut!
        // Here: simulate a partial Step-4 cut by reducing BTC_PERP pot slightly? Better: just keep bob's 25 USDC
        // in fundingPot while alice & bob liquidate on ETH_PERP, and cover wipeout hole so reopen runs with carol open!
        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);
        assertTrue(vault.wipedOut(address(usdc)));

        // Liquidate ETH_PERP positions (bob & alice); carol stays open on BTC_PERP (unsettled, pot untouched!)
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 1e18, 0);
        vm.roll(block.number + 1);
        vm.prank(liquidator);
        clearingHouse.liquidate(bob, ETH_PERP, 1e18, 0);

        uint256 btcPotBeforeReopen = clearingHouse.fundingPot(BTC_PERP);
        assertGt(btcPotBeforeReopen, 20 * USDC_UNIT, "BTC_PERP still holds surviving pot before reopen");
        uint256 btcSurplusBefore = clearingHouse.fundingSurplus(BTC_PERP);

        // Admin reopens deposits while BTC_PERP has surviving pot: pot MUST stay in fundingPot, NOT fundingSurplus!
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        assertEq(clearingHouse.fundingPot(BTC_PERP), btcPotBeforeReopen, "surviving nonzero fundingPot preserved on reopen");
        assertEq(clearingHouse.fundingSurplus(BTC_PERP), btcSurplusBefore, "surviving pot NOT confiscated to fundingSurplus");

        // Carol settles after reopen and collects her surviving pot!
        clearingHouse.settleFunding(BTC_PERP, carol);
        assertGt(vault.balanceOf(carol, address(usdc)), 20 * USDC_UNIT, "carol collected preserved pot after reopen");

        // Verify duplicate empty-pot wipeout rolls on ETH_PERP skip redundant epoch increments
        bytes32 ethEpochSlot = keccak256(abi.encode(ETH_PERP, uint256(35)));
        uint256 epAfterFirst = uint256(vm.load(address(clearingHouse), ethEpochSlot));
        assertEq(epAfterFirst, 1, "first empty-pot roll advances epoch 0 -> 1");

        // Re-enter wipeout with identical vAMM indices and reopen -> epoch stays 1 (no duplicate roll)
        o2.setPrice(v2.getMarkPrice());
        vm.roll(block.number + 1);
        vm.prank(liquidator);
        clearingHouse.liquidate(carol, BTC_PERP, 1e18, 0);
        vm.roll(block.number + 1);
        vm.prank(liquidator);
        clearingHouse.liquidate(bob, BTC_PERP, 1e18, 0);
        fundAndDeposit(alice, 1_000 * USDC_UNIT);
        liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        assertEq(uint256(vm.load(address(clearingHouse), ethEpochSlot)), epAfterFirst, "duplicate empty-pot roll skipped");
    }
}
