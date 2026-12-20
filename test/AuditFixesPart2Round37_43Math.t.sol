// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ClearingHouseViews} from "../src/ClearingHouseViews.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";

/// @dev Exposes ClearingHouseViews._maxBandMarkBase.
contract Round37BandMarkHarness is ClearingHouseViews {
    function maxBandMarkBase(uint256 x, uint256 y, uint256 band, bool buy, uint256 indexX18)
        external
        pure
        returns (uint256)
    {
        return _maxBandMarkBase(x, y, band, buy, indexX18);
    }
}

/// @notice Finding 43 (closes): the size a reduction trades through a reserve floor leaves the vAMM
///         mark inside the band around the index, after the vAMM's rounding of the quote, at any
///         reserves and price.
contract Round37Finding43BandMathTest is Test {
    Round37BandMarkHarness internal h;

    function setUp() public {
        h = new Round37BandMarkHarness();
    }

    /// @dev The vAMM's floorless fee-free swap (vAMM._buyBase / _sellBase with useFloor false): the
    ///      mark after it.
    function _markAfter(uint256 x, uint256 y, uint256 b, bool buy) internal pure returns (uint256) {
        if (buy) {
            uint256 quoteIn = Calculations.mulDivRoundingUp(Calculations.mulDivRoundingUp(b, y * 10_000, x - b), 1, 10_000);
            return Calculations.mulDiv(y + quoteIn, 1e18, x - b);
        }
        uint256 out = (y * b * 10_000) / (x * 10_000 + b * 10_000);
        return Calculations.mulDiv(y - out, 1e18, x + b);
    }

    function _check(uint256 x, uint256 y, uint256 band, bool buy, uint256 index) internal view {
        uint256 b = h.maxBandMarkBase(x, y, band, buy, index);
        if (b == 0) return;
        assertLt(b, x, "size takes the whole base reserve");
        uint256 mark = _markAfter(x, y, b, buy);
        if (buy) assertLe(mark, Calculations.mulDiv(index, 10_000 + band, 10_000), "mark above the band");
        else assertGe(mark, Calculations.mulDiv(index, 10_000 - band, 10_000), "mark below the band");
    }

    /// @notice The review's counterexample: a base reserve under one token at a low price, where the
    ///         quote paid rounding up by a wei lifted the mark past the band with a flat two-wei margin.
    function test_Finding43_buyMarginCoversQuoteRoundingOnSmallReserves() public view {
        _check(7_919_000_001_000, 8_710_900_001, 100, true, 1.1e15);
    }

    function testFuzz_Finding43_markStaysInBandRealistic(uint256 x, uint256 p, uint256 idxBps, uint256 band, bool buy)
        public
        view
    {
        x = bound(x, 1e18, 1e30);
        p = bound(p, 1e15, 1e24);
        uint256 y = Calculations.mulDiv(x, p, 1e18);
        uint256 index = Calculations.mulDiv(Calculations.mulDiv(y, 1e18, x), bound(idxBps, 8_000, 12_000), 10_000);
        _check(x, y, bound(band, 1, 2_000), buy, index);
    }

    function testFuzz_Finding43_markStaysInBandSmall(uint256 x, uint256 p, uint256 idxBps, uint256 band, bool buy)
        public
        view
    {
        x = bound(x, 1, 1e18);
        p = bound(p, 1, 1e18);
        uint256 y = Calculations.mulDiv(x, p, 1e18);
        if (y == 0) y = 1;
        uint256 mark = Calculations.mulDiv(y, 1e18, x);
        uint256 index = Calculations.mulDiv(mark == 0 ? 1 : mark, bound(idxBps, 9_000, 11_000), 10_000);
        _check(x, y, bound(band, 1, 2_000), buy, index == 0 ? 1 : index);
    }
}
