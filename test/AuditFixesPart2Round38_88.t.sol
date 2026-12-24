// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {SixDecimalQuoteBase} from "./SixDecimalQuoteBase.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";

/// @notice Audit finding 88, round 38: the trade fee fillOpen checks against amountLimit is the fee
///         the trade collects, at any quote-token price.
contract Round38Finding88Test is BaseTest {
    function _feeSeized(uint256 quotePrice) internal returns (uint256 feeSeized, uint256 curveQuote, uint256 parFee) {
        vm.startPrank(admin);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        IMarketRegistry.Market memory m = marketRegistry.getMarket(ETH_PERP);
        marketRegistry.setMarketParams(ETH_PERP, 300, m.feeRouter, m.insuranceFund);
        oracle.setSymbolPrice("USDC", quotePrice);
        vm.stopPrank();

        fundAndDeposit(alice, 50_000e18);
        (uint256 x, uint256 y) = vamm.getReserves();
        uint128 size = 10e18;
        curveQuote = Calculations.mulDivRoundingUp(uint256(size), y * 10_000, x - uint256(size));
        curveQuote = Calculations.mulDivRoundingUp(curveQuote, 1, 10_000);
        parFee = Calculations.mulDivRoundingUp(curveQuote, 300, 10_000);

        uint256 balBefore = vault.balanceOf(alice, address(usdc));
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, size, curveQuote + parFee, vm.getBlockTimestamp());
        feeSeized = balBefore - vault.balanceOf(alice, address(usdc));
    }

    /// Below par: the fee collected is the fee amountLimit allowed for, not fee / price.
    function test_FeeWithinAmountLimitBelowPar() public {
        (uint256 feeSeized, uint256 curveQuote, uint256 parFee) = _feeSeized(0.87e18);
        assertEq(feeSeized, parFee);
        assertLe(curveQuote + feeSeized, curveQuote + parFee);
    }

    /// Above par: the fee collected is the fee fillOpen checked, so a trade within amountLimit is
    /// not refused for a fee it does not pay.
    function test_FeeMatchesCheckAbovePar() public {
        (uint256 feeSeized,, uint256 parFee) = _feeSeized(1.05e18);
        assertEq(feeSeized, parFee);
    }
}

/// @notice Audit finding 88, round 38, on a 6-decimal quote token: fillOpen checks the fee in the
///         whole token units _routeTradeFee collects, so the quote plus the fee collected never
///         exceeds amountLimit.
contract Round38Finding88SixDecimalTest is SixDecimalQuoteBase {
    uint128 internal constant SIZE = 1e18 + 7;

    /// @dev The curve quote of buying SIZE and its fee at the market rate (X18, not unit-rounded).
    function _quoteAndFee() internal view returns (uint256 curveQuote, uint256 feeX18) {
        (uint256 x, uint256 y) = vamm6.getReserves();
        curveQuote = Calculations.mulDivRoundingUp(uint256(SIZE), y * 10_000, x - uint256(SIZE));
        curveQuote = Calculations.mulDivRoundingUp(curveQuote, 1, 10_000);
        feeX18 = Calculations.mulDivRoundingUp(curveQuote, FEE6_BPS, 10_000);
    }

    /// A limit that covers the fee's value but not the whole unit collected for it is refused.
    function test_SixDecimalLimitBelowUnitRoundedFeeRefused() public {
        _deposit6(alice, 50_000 * U6);
        (uint256 curveQuote, uint256 feeX18) = _quoteAndFee();
        assertGt(feeX18 % UNIT6_X18, 0);
        vm.prank(alice);
        vm.expectRevert(bytes("slippage"));
        clearingHouse.openPosition(M6, true, SIZE, curveQuote + feeX18, vm.getBlockTimestamp());
    }

    /// A limit that covers the unit-rounded fee passes, and the fee collected is exactly that.
    function test_SixDecimalFeeCollectedWithinLimit() public {
        _deposit6(alice, 50_000 * U6);
        (uint256 curveQuote, uint256 feeX18) = _quoteAndFee();
        uint256 feeUnits = (feeX18 + UNIT6_X18 - 1) / UNIT6_X18;
        uint256 limit = curveQuote + feeUnits * UNIT6_X18;
        uint256 balBefore = vault.balanceOf(alice, address(usdc6));
        vm.prank(alice);
        clearingHouse.openPosition(M6, true, SIZE, limit, vm.getBlockTimestamp());
        uint256 seized = balBefore - vault.balanceOf(alice, address(usdc6));
        assertEq(seized, feeUnits);
        assertLe(curveQuote + seized * UNIT6_X18, limit);
    }
}
