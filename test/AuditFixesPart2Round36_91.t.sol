// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {HandoverOwnable} from "../src/Libraries/HandoverOwnable.sol";
import {MultiAssetOracle} from "../src/Oracle/MultiAssetOracle.sol";
import {UpdatableETHOracle} from "../src/Oracle/UpdatableETHOracle.sol";
import {CutoverFixture} from "./utils/CutoverFixture.sol";
import {CutoverBase} from "../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";

/// @dev MultiAssetOracle and UpdatableETHOracle refuse to start an ownership transfer while their
///      publisher is the owner (the deployer default), so the outgoing owner can never keep publishing
///      through the handover window as the publisher. With a distinct publisher, the outgoing owner
///      cannot publish or change the publisher in the window, and the publisher keeps publishing.
contract Round36Finding91Test is Test {
    bytes32 internal constant ASSET = keccak256("H100");

    address internal deployer = makeAddr("deployer");
    address internal publisherKey = makeAddr("publisher");
    address internal multisig = makeAddr("multisig");

    MultiAssetOracle internal multi;
    UpdatableETHOracle internal single;

    function setUp() public {
        vm.startPrank(deployer);
        multi = new MultiAssetOracle();
        multi.registerAsset(ASSET, 2e18);
        single = new UpdatableETHOracle(2e18);
        vm.stopPrank();
    }

    // --- MultiAssetOracle ---

    function test_Multi_TransferRefusedWhileOwnerIsPublisher() public {
        assertEq(multi.publisher(), deployer);
        vm.prank(deployer);
        vm.expectRevert(MultiAssetOracle.PublisherIsOwner.selector);
        multi.transferOwnership(multisig);
        assertEq(multi.pendingOwner(), address(0));
    }

    function test_Multi_TransferRefusedWithoutPublisher() public {
        vm.startPrank(deployer);
        multi.setPublisher(address(0));
        vm.expectRevert(MultiAssetOracle.NotPublisher.selector);
        multi.transferOwnership(multisig);
        vm.stopPrank();
    }

    function test_Multi_OutgoingOwnerCannotPublishInTheWindow() public {
        vm.startPrank(deployer);
        multi.setPublisher(publisherKey);
        multi.transferOwnership(multisig);

        vm.expectRevert(MultiAssetOracle.NotPublisher.selector);
        multi.updatePrice(ASSET, 3e18, block.timestamp);
        // It cannot name itself publisher again while the transfer is pending
        vm.expectRevert(HandoverOwnable.OwnershipHandoverPending.selector);
        multi.setPublisher(deployer);

        // Nor during the cooldown after taking the transfer back
        multi.transferOwnership(address(0));
        vm.expectRevert(MultiAssetOracle.NotPublisher.selector);
        multi.updatePrice(ASSET, 3e18, block.timestamp);
        vm.expectRevert(HandoverOwnable.OwnershipHandoverPending.selector);
        multi.setPublisher(deployer);
        vm.stopPrank();

        vm.prank(publisherKey);
        multi.updatePrice(ASSET, 3e18, block.timestamp);
        assertEq(multi.prices(ASSET), 3e18);
    }

    function test_Multi_NewOwnerCanHandOnAfterNamingAnotherPublisher() public {
        vm.startPrank(deployer);
        multi.setPublisher(publisherKey);
        multi.transferOwnership(multisig);
        vm.stopPrank();
        vm.prank(multisig);
        multi.acceptOwnership();
        assertEq(multi.owner(), multisig);

        // The new owner names itself publisher: it cannot start a transfer until it names another one
        vm.startPrank(multisig);
        multi.setPublisher(multisig);
        vm.expectRevert(MultiAssetOracle.PublisherIsOwner.selector);
        multi.transferOwnership(deployer);
        multi.setPublisher(publisherKey);
        multi.transferOwnership(deployer);
        vm.stopPrank();
        assertEq(multi.pendingOwner(), deployer);
    }

    // --- UpdatableETHOracle ---

    function test_Single_TransferRefusedWhileOwnerIsPublisher() public {
        assertEq(single.publisher(), deployer);
        vm.prank(deployer);
        vm.expectRevert(UpdatableETHOracle.PublisherIsOwner.selector);
        single.transferOwnership(multisig);
        assertEq(single.pendingOwner(), address(0));
    }

    function test_Single_TransferRefusedWithoutPublisher() public {
        vm.startPrank(deployer);
        single.setPublisher(address(0));
        vm.expectRevert(UpdatableETHOracle.NotPublisher.selector);
        single.transferOwnership(multisig);
        vm.stopPrank();
    }

    function test_Single_OutgoingOwnerCannotPublishInTheWindow() public {
        vm.startPrank(deployer);
        single.setPublisher(publisherKey);
        single.transferOwnership(multisig);

        vm.expectRevert(UpdatableETHOracle.NotPublisher.selector);
        single.updatePrice(3e18, block.timestamp);
        vm.expectRevert(HandoverOwnable.OwnershipHandoverPending.selector);
        single.setPublisher(deployer);

        single.transferOwnership(address(0));
        vm.expectRevert(UpdatableETHOracle.NotPublisher.selector);
        single.updatePrice(3e18, block.timestamp);
        vm.expectRevert(HandoverOwnable.OwnershipHandoverPending.selector);
        single.setPublisher(deployer);
        vm.stopPrank();

        vm.prank(publisherKey);
        single.updatePrice(3e18, block.timestamp);
        assertEq(single.getPrice(), 3e18);
    }
}

/// @dev Every cutover script stops unless ORACLE_PUBLISHER differs from ORACLE_ADMIN_MULTISIG, also in
///      a deployment without CuOracles: an index oracle whose owner is its publisher cannot be handed on.
contract Round36Finding91CutoverTest is CutoverFixture {
    function test_FreshKeysRefusePublisherAsOracleAdmin() public {
        MultisigKeyCutover cutover = new MultisigKeyCutover();
        CutoverBase.Config memory c = _config();
        cutover.requireFreshKeys(c);
        c.oraclePublisher = c.oracleAdmin;
        vm.expectRevert(bytes("ORACLE_PUBLISHER is ORACLE_ADMIN_MULTISIG"));
        cutover.requireFreshKeys(c);
    }
}
