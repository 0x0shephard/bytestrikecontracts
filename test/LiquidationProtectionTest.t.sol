// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";

/// @notice Liquidation price band (internal review C-1), insurance payout griefing (M-6)
///         and the Logic code check (internal review Low).
contract LiquidationProtectionTest is BaseTest {
    uint128 internal constant VICTIM_SIZE = 50 ether; // 5% of the 1,000 ETH virtual reserve
    uint128 internal constant PUSH_SIZE = 400 ether;
    // Covers the open's reserve (initial margin plus its own loss at the index) and fee.
    uint256 internal constant VICTIM_DEPOSIT = 11_000 * 1e18;
    uint256 internal constant ATTACKER_DEPOSIT = 250_000 * 1e18;

    /// @dev Thin long: its margin, net of its own loss at the index, is just the initial margin.
    function _openThinLong() internal {
        fundAndDeposit(alice, VICTIM_DEPOSIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, VICTIM_SIZE, 0, block.timestamp);
    }

    /// @dev Thin short mirroring _openThinLong.
    function _openThinShort() internal {
        fundAndDeposit(alice, VICTIM_DEPOSIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, VICTIM_SIZE, 0, block.timestamp);
    }

    function _attackerPushes(bool isLong) internal {
        fundAndDeposit(bob, ATTACKER_DEPOSIT);
        // Buying base gets expensive fast, so the upward push is smaller.
        openWithMargin(bob, ETH_PERP, isLong, isLong ? 150 ether : PUSH_SIZE, 0, 200_000 * USDC_UNIT);
    }

    function _setBand(uint256 bandBps) internal {
        vm.prank(admin);
        clearingHouse.setLiquidationPriceBand(ETH_PERP, bandBps);
    }

    // --- C-1: front-run liquidation ---

    function test_FrontRunLiquidationOfLongReverts() public {
        _openThinLong();
        setOraclePrice(1_930 * PRICE_PRECISION);
        assertTrue(isLiquidatable(alice));

        _attackerPushes(false); // mark pushed far below index

        vm.prank(liquidator);
        vm.expectPartialRevert(ClearingHouse.LiquidationPriceOutOfBand.selector);
        clearingHouse.liquidate(alice, ETH_PERP, VICTIM_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);

        // The attacker is left holding a manipulated position and unwinds at a loss.
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, PUSH_SIZE, 0, block.timestamp);
        assertLt(getCollateralBalance(bob), ATTACKER_DEPOSIT);
        assertEq(clearingHouse.totalBadDebt(), 0);

        // With the mark restored, the honest liquidation goes through.
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, VICTIM_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(getPosition(alice).size, 0);
    }

    function test_FrontRunLiquidationOfShortReverts() public {
        _openThinShort();
        setOraclePrice(2_060 * PRICE_PRECISION);
        assertTrue(isLiquidatable(alice));

        _attackerPushes(true); // mark pushed far above index

        vm.prank(liquidator);
        vm.expectPartialRevert(ClearingHouse.LiquidationPriceOutOfBand.selector);
        clearingHouse.liquidate(alice, ETH_PERP, VICTIM_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
    }

    /// @dev A fill better than the index (mark lagging a falling index) is never blocked.
    function test_FillBetterThanIndexIsAllowed() public {
        _openThinLong();
        setOraclePrice(1_600 * PRICE_PRECISION); // index -20%, mark untouched near 2,000
        assertTrue(isLiquidatable(alice));

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, VICTIM_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(getPosition(alice).size, 0);
    }

    function test_OwnerCanWidenTheBand() public {
        _openThinLong();
        setOraclePrice(1_930 * PRICE_PRECISION);
        _attackerPushes(false);

        // The band is capped at mmrBps - liquidationPenaltyBps, so widening it means raising the MMR.
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 10_000, 10_000, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 0);
        _setBand(10_000 - LIQUIDATION_PENALTY_BPS);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, VICTIM_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(getPosition(alice).size, 0);
    }

    function test_BandIsMeasuredOnThePreTradeMark() public {
        _openThinLong();
        setOraclePrice(1_930 * PRICE_PRECISION);
        _attackerPushes(false);

        // Even at the narrowest allowed band, the pushed pre-trade mark is caught.
        _setBand(clearingHouse.MIN_LIQUIDATION_BAND_BPS());
        vm.prank(liquidator);
        vm.expectPartialRevert(ClearingHouse.LiquidationPriceOutOfBand.selector);
        clearingHouse.liquidate(alice, ETH_PERP, VICTIM_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
    }

    // --- Band configuration ---

    function test_DefaultBandIsFivePercentCappedAtMmrMinusPenalty() public view {
        assertEq(clearingHouse.DEFAULT_LIQUIDATION_PRICE_BAND_BPS(), 500);
        // Harness: MMR 250 bps, penalty 150 bps, so the default is capped at 100 bps.
        assertEq(clearingHouse.liquidationPriceBandBps(ETH_PERP), MMR_BPS - LIQUIDATION_PENALTY_BPS);
    }

    function test_OwnerSetsBandAndZeroRestoresDefault() public {
        // widen mmr - penalty to 250 bps so a set band differs from the capped default
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, IMR_BPS, 400, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 0);

        vm.expectEmit(true, false, false, true, address(clearingHouse));
        emit IClearingHouse.LiquidationPriceBandSet(ETH_PERP, 120);
        _setBand(120);
        assertEq(clearingHouse.liquidationPriceBandBps(ETH_PERP), 120);

        _setBand(0);
        assertEq(clearingHouse.liquidationPriceBandBps(ETH_PERP), 400 - LIQUIDATION_PENALTY_BPS);
    }

    function test_BandSetterValidation() public {
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.NotAdmin.selector);
        clearingHouse.setLiquidationPriceBand(ETH_PERP, 300);

        vm.startPrank(admin);
        vm.expectRevert(ClearingHouse.InvalidLiquidationPriceBand.selector);
        clearingHouse.setLiquidationPriceBand(ETH_PERP, 10_001);

        vm.expectRevert();
        clearingHouse.setLiquidationPriceBand(keccak256("NO-SUCH-PERP"), 300);
        vm.stopPrank();
    }

    function test_BandStorageIsAppendedAtSlot14() public {
        _setBand(100);
        bytes32 entry = keccak256(abi.encode(ETH_PERP, uint256(14)));
        assertEq(uint256(vm.load(address(clearingHouse), entry)), 100);
    }

    // --- M-6: a reverting insurance payout does not block liquidation ---

    function test_OneWeiToInsuranceFundDoesNotBlockLiquidation() public {
        // Empty the fund's tracked balance.
        vm.startPrank(admin);
        insuranceFund.setAuthorized(admin, true);
        insuranceFund.payout(admin, insuranceFund.balance());
        vm.stopPrank();

        // Underwater long with mark following the index down.
        _openThinLong();
        setOraclePrice(1_800 * PRICE_PRECISION);
        fundAndDeposit(bob, 100_000 * USDC_UNIT);
        openWithMargin(bob, ETH_PERP, false, 104 ether, 0, 60_000 * USDC_UNIT);
        assertTrue(isLiquidatable(alice));

        // Untracked 1 wei: balance() says 1, payout() only allows the tracked 0.
        usdc.mint(address(this), 1);
        usdc.transfer(address(insuranceFund), 1);

        uint256 badDebtBefore = clearingHouse.totalBadDebt();
        liquidateFully(alice, ETH_PERP, bob);

        assertEq(getPosition(alice).size, 0);
        assertGt(clearingHouse.totalBadDebt(), badDebtBefore);
    }

    // --- Logic address must have code ---

    function test_ConstructorRejectsLogicWithoutCode() public {
        address funding = address(new ClearingHouseFunding());
        vm.expectRevert(ClearingHouse.InvalidLogic.selector);
        new ClearingHouse(address(0xBEEF), funding);

        vm.expectRevert(ClearingHouse.InvalidLogic.selector);
        new ClearingHouse(address(0), funding);
    }
}
