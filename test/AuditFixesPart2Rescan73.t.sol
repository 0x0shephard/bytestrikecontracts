// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";

/// @dev Exposes the cutover's CuOracle steps so they run without broadcasting; the harness plays
///      the old oracle owner.
contract CutoverHarness is MultisigKeyCutover {
    function retiringPublishers(address single) external view returns (address[] memory) {
        return _retiringPublishers(single);
    }

    function cutoverCuOracle(address cuOracle, address oracleAdmin, address publisher, address[] memory roster) external {
        _cutoverCuOracle(cuOracle, oracleAdmin, publisher, roster);
    }

    function requirePublishersRetired(address cuOracle, address publisher, address[] memory roster) external view {
        _requirePublishersRetired(cuOracle, publisher, roster);
    }

    function grant(CuOracle cuOracle, address publisher) external {
        cuOracle.grantRole(publisher);
    }
}

/// @notice Finding 73: the key cutover revokes every retiring CuOracle publisher on its roster before
/// the ownership handoff, and its end-state check fails while any old publisher is still authorized.
contract AuditFixesPart2Rescan73Test is Test {
    bytes32 internal constant ASSET = keccak256("H100_HOURLY");

    CutoverHarness internal harness;
    CuOracle internal cuOracle;
    address internal oracleMs = makeAddr("rescan73OracleMultisig");
    address internal newPublisher = makeAddr("rescan73NewPublisher");
    address internal oldPublisherA = makeAddr("rescan73OldPublisherA");
    address internal oldPublisherB = makeAddr("rescan73OldPublisherB");

    function setUp() public {
        harness = new CutoverHarness();
        cuOracle = new CuOracle(address(harness), 1);
        vm.startPrank(address(harness));
        cuOracle.registerAsset(ASSET);
        cuOracle.grantRole(oldPublisherA);
        cuOracle.grantRole(oldPublisherB);
        // the cutover's precondition: the oracle multisig accepted the anchor publisher role
        cuOracle.setAnchorPublisher(oracleMs);
        vm.stopPrank();
        vm.prank(oracleMs);
        cuOracle.acceptAnchorPublisher();
        // Only this variable is set here: the other cutover tests read the same process environment
        vm.setEnv("OLD_ORACLE_PUBLISHERS", vm.toString(oldPublisherB));
    }

    function test_EveryRosterPublisherIsRevokedBeforeTheHandoff() public {
        address[] memory roster = harness.retiringPublishers(oldPublisherA);
        assertEq(roster.length, 2);
        assertEq(roster[0], oldPublisherB);
        assertEq(roster[1], oldPublisherA);

        harness.cutoverCuOracle(address(cuOracle), oracleMs, newPublisher, roster);
        assertFalse(cuOracle.allowedRoles(oldPublisherA), "first old publisher kept");
        assertFalse(cuOracle.allowedRoles(oldPublisherB), "second old publisher kept");
        assertTrue(cuOracle.allowedRoles(newPublisher), "new publisher missing");
        assertEq(cuOracle.publisherCount(), 1);
        assertEq(cuOracle.pendingOwner(), oracleMs);
        harness.requirePublishersRetired(address(cuOracle), newPublisher, roster);

        // After the new owner accepts, neither retired key can publish
        vm.prank(oracleMs);
        cuOracle.acceptOwnership();
        vm.warp(block.timestamp + 10);
        vm.prank(oldPublisherB);
        vm.expectRevert(CuOracle.OnlyAllowedRole.selector);
        cuOracle.commitPrice(ASSET, keccak256(abi.encodePacked(uint256(1e18), bytes32(uint256(1)))), block.timestamp);
    }

    function test_EndStateCheckFailsWhileAnOldPublisherRemains() public {
        // A roster that misses the second publisher: the run's end-state check fails
        address[] memory incomplete = new address[](1);
        incomplete[0] = oldPublisherA;
        harness.cutoverCuOracle(address(cuOracle), oracleMs, newPublisher, incomplete);
        assertTrue(cuOracle.allowedRoles(oldPublisherB));
        vm.expectRevert(bytes("CuOracle: publisher missing from OLD_ORACLE_PUBLISHERS"));
        harness.requirePublishersRetired(address(cuOracle), newPublisher, incomplete);

        // A roster address that is still authorized fails by name
        address[] memory full = harness.retiringPublishers(oldPublisherA);
        vm.expectRevert(bytes("CuOracle: retired publisher still authorized"));
        harness.requirePublishersRetired(address(cuOracle), newPublisher, full);
    }

    function test_PublisherCountFollowsGrantsAndRevocations() public {
        assertEq(cuOracle.publisherCount(), 2);
        vm.startPrank(address(harness));
        cuOracle.revokeRole(oldPublisherA);
        assertEq(cuOracle.publisherCount(), 1);
        cuOracle.grantRole(newPublisher);
        assertEq(cuOracle.publisherCount(), 2);
        vm.stopPrank();
    }
}
