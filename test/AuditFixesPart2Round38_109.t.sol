// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MultiAssetOracle} from "../src/Oracle/MultiAssetOracle.sol";
import {UpdatableETHOracle} from "../src/Oracle/UpdatableETHOracle.sol";

/// @notice A delayed index update reverts past its deadline instead of stamping an old observation with
///         the block it lands in.
contract Round38Finding109Test is Test {
    bytes32 internal constant ASSET = keccak256("H100");
    MultiAssetOracle internal multi;
    UpdatableETHOracle internal single;

    function setUp() public {
        vm.warp(1_000_000);
        multi = new MultiAssetOracle();
        multi.registerAsset(ASSET, 2e18);
        single = new UpdatableETHOracle(2000e18);
    }

    function test_MultiAssetUpdateRevertsPastItsDeadline() public {
        uint256 deadline = vm.getBlockTimestamp() + 2 minutes;
        uint256 lastUpdated = multi.lastUpdated(ASSET);
        vm.warp(deadline + 1);
        vm.expectRevert(MultiAssetOracle.DeadlineExpired.selector);
        multi.updatePrice(ASSET, 3e18, deadline);
        assertEq(multi.lastUpdated(ASSET), lastUpdated);

        multi.updatePrice(ASSET, 3e18, vm.getBlockTimestamp());
        assertEq(multi.prices(ASSET), 3e18);
    }

    function test_BatchUpdateRevertsPastItsDeadline() public {
        bytes32[] memory ids = new bytes32[](1);
        uint256[] memory px = new uint256[](1);
        ids[0] = ASSET;
        px[0] = 3e18;
        uint256 deadline = vm.getBlockTimestamp();
        vm.warp(deadline + 1);
        vm.expectRevert(MultiAssetOracle.DeadlineExpired.selector);
        multi.batchUpdatePrices(ids, px, deadline);
        multi.batchUpdatePrices(ids, px, vm.getBlockTimestamp());
        assertEq(multi.prices(ASSET), 3e18);
    }

    function test_UpdatableUpdateRevertsPastItsDeadline() public {
        uint256 deadline = vm.getBlockTimestamp() + 2 minutes;
        vm.warp(deadline + 1);
        vm.expectRevert(UpdatableETHOracle.DeadlineExpired.selector);
        single.updatePrice(2100e18, deadline);
        single.updatePrice(2100e18, vm.getBlockTimestamp());
        assertEq(single.getPrice(), 2100e18);
    }
}
