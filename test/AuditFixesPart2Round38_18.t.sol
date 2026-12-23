// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";

/// @notice A CuOracle's largest honest index step starts at or below every liquidation penalty the
///         deployment scripts configure.
contract Round38Finding18Test is Test {
    bytes32 internal constant ASSET = keccak256("H100");
    /// @dev The smallest liquidationPenaltyBps any deployment or risk script configures
    uint256 internal constant SMALLEST_SCRIPT_PENALTY_BPS = 100;
    uint256 internal ts = 1_000_000;

    function _reveal(CuOracle cu, uint256 price, uint256 nonce) internal {
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(price, bytes32(nonce))));
        ts += 2;
        vm.warp(ts);
        cu.updatePrices(ASSET, price, bytes32(nonce));
    }

    /// @notice The default step is no larger than any configured penalty, so an honest 3% step (the old
    ///         default) from a publisher is refused
    function test_DefaultStepWithinEveryScriptPenalty() public {
        vm.warp(ts);
        CuOracle cu = new CuOracle(address(this), 1);
        assertLe(cu.DEFAULT_MAX_PRICE_MOVE_BPS(), SMALLEST_SCRIPT_PENALTY_BPS);
        assertLe(cu.maxPriceMoveBps(), 150, "above the test suite's 1.5% penalty");
        cu.registerAsset(ASSET);
        address publisher = makeAddr("publisher");
        cu.grantRole(publisher);
        _reveal(cu, 100e18, 1);

        vm.startPrank(publisher);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(uint256(97e18), bytes32(uint256(2)))));
        ts += 2;
        vm.warp(ts);
        vm.expectRevert(abi.encodeWithSelector(CuOracle.PriceMoveTooLarge.selector, 100e18, 97e18));
        cu.updatePrices(ASSET, 97e18, bytes32(uint256(2)));
        vm.stopPrank();
    }
}
