// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {vAMM} from "../src/vAMM.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Finding 75: a sell clamped at the quote reserve floor consumes only the base its forward
/// constant-product output pays for, and returns that recomputed output.
contract AuditFixesPart2Rescan75Test is Test {
    address internal ch = makeAddr("clearingHouse");

    function _vamm(uint256 priceX18, uint256 baseReserve) internal returns (vAMM v) {
        MockOracle oracle = new MockOracle(priceX18, 18);
        vAMM impl = new vAMM();
        v = vAMM(address(new ERC1967Proxy(
            address(impl),
            abi.encodeWithSelector(
                vAMM.initialize.selector, ch, address(oracle), priceX18, baseReserve, uint128(1e18), uint16(0),
                uint256(100), uint256(1e18)
            )
        )));
    }

    /// @dev Forward zero-fee swap output for `dx` base against reserves (x, y).
    function _forward(uint256 x, uint256 y, uint256 dx) internal pure returns (uint256) {
        return y * dx / (x + dx);
    }

    function test_TinyPoolClampFillsOnlyWhatTheCurvePrices() public {
        // Two raw base units at an index of 50e36: 100e18 virtual quote
        vAMM v = _vamm(50e36, 2);
        (uint256 x, uint256 y) = v.getReserves();
        assertEq(x, 2);
        assertEq(y, 100e18);
        v.setMinReserves(0, 50e18 - 1); // 50e18 + 1 of quote capacity

        vm.prank(ch);
        (int256 baseDelta, int256 quoteDelta,) = v.sellBase(3, 0);
        uint256 baseIn = uint256(-baseDelta);
        uint256 quoteOut = uint256(quoteDelta);

        // Three units would be worth 60e18 on the curve, more than the capacity: only two are taken,
        // for exactly what the curve pays for two
        assertEq(baseIn, 2, "consumed more base than the capacity prices");
        assertEq(quoteOut, _forward(x, y, baseIn), "returned quote is not the curve output");
        assertEq(quoteOut, 50e18);
        (uint256 x2, uint256 y2) = v.getReserves();
        assertEq(x2, x + baseIn);
        assertEq(y2, y - quoteOut);
        assertGe(y2, v.minReserveQuote());
    }

    function test_ClampedFillIsTheLargestWithinCapacity() public {
        // H100-like depth: 100,000 base at $3.79
        vAMM v = _vamm(3.79e18, 100_000e18);
        (uint256 x, uint256 y) = v.getReserves();
        v.setMinReserves(0, y / 2);
        uint256 capacity = y - y / 2;

        vm.prank(ch);
        (int256 baseDelta, int256 quoteDelta,) = v.sellBase(uint128(150_000e18), 0);
        uint256 baseIn = uint256(-baseDelta);
        uint256 quoteOut = uint256(quoteDelta);

        assertLt(baseIn, 150_000e18, "fill was not clamped");
        assertEq(quoteOut, _forward(x, y, baseIn), "returned quote is not the curve output");
        assertLe(quoteOut, capacity, "floor crossed");
        // One more base unit would cross the floor
        assertGt(_forward(x, y, baseIn + 1), capacity, "a larger fill still fits");
    }

    function test_ProportionalMinimumAppliesToTheClampedFill() public {
        vAMM v = _vamm(50e36, 2);
        v.setMinReserves(0, 50e18 - 1);

        // 75e18 for three units is 25e18 per unit: the clamped fill of two for 50e18 meets it
        vm.prank(ch);
        (int256 baseDelta, int256 quoteDelta,) = v.sellBase(3, 75e18);
        assertEq(uint256(-baseDelta), 2);
        assertEq(uint256(quoteDelta), 50e18);
    }

    function test_ProportionalMinimumStillRejectsAWorsePrice() public {
        vAMM v = _vamm(50e36, 2);
        v.setMinReserves(0, 50e18 - 1);
        vm.prank(ch);
        vm.expectRevert(bytes("slippage"));
        v.sellBase(3, 75e18 + 3);
    }
}
