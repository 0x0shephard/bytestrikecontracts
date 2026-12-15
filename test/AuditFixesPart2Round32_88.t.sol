// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";

/// @notice Finding 88: openPosition and closePosition apply amountLimit to what the trader pays or gets
///         all in, the vAMM quote with the market's trade fee at the rate read in the same
///         transaction, so a fee raised while a trade is in flight refuses the trade instead of
///         charging past the limit.
contract AuditFixesPart2Round32_88Test is BaseTest {
    uint128 internal constant SIZE = 5e18;

    function setUp() public override {
        super.setUp();
        fundAndDeposit(alice, 100_000e18);
        vm.startPrank(admin);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        vm.stopPrank();
    }

    function _setFee(uint16 feeBps) internal {
        IMarketRegistry.Market memory m = marketRegistry.getMarket(ETH_PERP);
        vm.prank(admin);
        marketRegistry.setMarketParams(ETH_PERP, feeBps, m.feeRouter, m.insuranceFund);
    }

    function _longQuote(uint128 size) internal view returns (uint256) {
        (uint256 x, uint256 y) = vamm.getReserves();
        return Calculations.mulDivRoundingUp(size, y, x - size);
    }

    function _shortQuote(uint128 size) internal view returns (uint256) {
        (uint256 x, uint256 y) = vamm.getReserves();
        return Calculations.mulDiv(y, size, x + size);
    }

    /// @dev A long whose limit covers the quote plus the 10 bps fee with 5 bps of slippage room.
    function _longLimit(uint128 size, uint256 feeBps) internal view returns (uint256) {
        uint256 q = _longQuote(size);
        return (q + Calculations.mulDivRoundingUp(q, feeBps, 10_000)) * 10_005 / 10_000;
    }

    function test_FeeRaisedInFlightRefusesTheLong() public {
        uint256 limit = _longLimit(SIZE, TRADE_FEE_BPS);
        _setFee(300);
        vm.prank(alice);
        vm.expectRevert(bytes("slippage"));
        clearingHouse.openPosition(ETH_PERP, true, SIZE, limit, block.timestamp);
    }

    function test_FeeRaisedInFlightRefusesTheShort() public {
        uint256 q = _shortQuote(SIZE);
        uint256 limit = (q - Calculations.mulDivRoundingUp(q, TRADE_FEE_BPS, 10_000)) * 9_995 / 10_000;
        _setFee(300);
        vm.prank(alice);
        vm.expectRevert(bytes("slippage"));
        clearingHouse.openPosition(ETH_PERP, false, SIZE, limit, block.timestamp);
    }

    /// @dev At the fee the limit was set for, the long fills and its quote plus fee stay inside it.
    function test_LongAllInStaysInsideTheLimit() public {
        uint256 limit = _longLimit(SIZE, TRADE_FEE_BPS);
        uint256 quote = _longQuote(SIZE);
        uint256 fee = Calculations.mulDivRoundingUp(quote, TRADE_FEE_BPS, 10_000);
        assertLe(quote + fee, limit);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, limit, block.timestamp);
        assertEq(getPosition(alice).size, int256(uint256(SIZE)));
        // A limit at the quote alone no longer leaves room for the fee
        uint256 quoteOnly = _longQuote(SIZE);
        vm.prank(alice);
        vm.expectRevert(bytes("slippage"));
        clearingHouse.openPosition(ETH_PERP, true, SIZE, quoteOnly, block.timestamp);
    }

    /// @dev closePosition applies the same rule: closing a long, the quote net of the fee.
    function test_CloseAppliesTheFeeToTheLimit() public {
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, block.timestamp);
        uint256 q = _shortQuote(SIZE);
        uint256 net = q - Calculations.mulDivRoundingUp(q, TRADE_FEE_BPS, 10_000);
        _setFee(300);
        vm.prank(alice);
        vm.expectRevert(bytes("slippage"));
        clearingHouse.closePosition(ETH_PERP, SIZE, net, block.timestamp);
        _setFee(uint16(TRADE_FEE_BPS));
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, SIZE, net, block.timestamp);
        assertEq(getPosition(alice).size, 0);
    }
}
