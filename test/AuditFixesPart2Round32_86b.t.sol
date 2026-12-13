// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {CutoverFixture, IOwnable2StepT} from "./utils/CutoverFixture.sol";
import {CutoverBase} from "../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";
import {AcceptMultisigOwnership} from "../script/AcceptMultisigOwnership.s.sol";
import {VerifyProtocolKeyState} from "../script/VerifyProtocolKeyState.s.sol";

/// @notice Finding 30, follow-up: between the cutover and the acceptance the retiring key still owns
///         every router, fund and oracle, so the acceptance and the verifier re-check every pointer it
///         could still move (router treasury admins, publishers, liquidators, roles).
contract AuditFixesPart2Round32_86bTest is CutoverFixture {
    MultisigKeyCutover internal cutover;
    VerifyProtocolKeyState internal verifier;
    address internal attacker;

    function setUp() public override {
        super.setUp();
        cutover = new MultisigKeyCutover();
        verifier = new VerifyProtocolKeyState();
        attacker = makeAddr("attacker");
        _handAllToDeployer();
    }

    /// @dev mainMs plays the retiring key after a first cutover, the script signer the new multisig
    function _rehandToSigner() internal returns (CutoverBase.Config memory c) {
        cutover.execute(_config());
        _multisigsAcceptByHand();
        address[] memory main = _mainOwnables();
        address[] memory oracles = _oracleOwnables();
        vm.startPrank(mainMs);
        for (uint256 i = 0; i < main.length; i++) IOwnable2StepT(main[i]).transferOwnership(deployer);
        marketRegistry.beginDefaultAdminTransfer(deployer);
        vault.beginDefaultAdminTransfer(deployer);
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), deployer);
        vault.grantRole(vault.VAULT_ADMIN_ROLE(), deployer);
        vm.stopPrank();
        vm.startPrank(oracleMs);
        for (uint256 i = 0; i < oracles.length; i++) IOwnable2StepT(oracles[i]).transferOwnership(deployer);
        vm.stopPrank();
        _warpPastAdminDelay();
        c = _config();
        c.oldAdmin = mainMs;
        c.mainAdmin = deployer;
        c.riskParamAdmin = deployer;
        c.oracleAdmin = deployer;
        c.oldOraclePublisher = oracleMs;
    }

    /// @notice The old key repoints a router's treasury share after the cutover: the verifier refuses
    ///         it, and the acceptance sets it back.
    function test_Finding30_routerTreasuryMovedInTheWindow() public {
        cutover.execute(_config());
        vm.prank(deployer); // still the router's owner until the multisig accepts
        feeRouter2.setTreasuryAdmin(attacker);
        _multisigsAcceptByHand();
        vm.expectRevert(bytes("FeeRouter treasuryAdmin != TREASURY_MULTISIG"));
        verifier.execute(_config());
        vm.prank(mainMs);
        feeRouter2.setTreasuryAdmin(treasuryMs);
        verifier.execute(_config());
    }

    function test_Finding30_acceptanceResetsRouterTreasury() public {
        CutoverBase.Config memory c = _rehandToSigner();
        vm.prank(mainMs);
        feeRouter2.setTreasuryAdmin(attacker);
        vm.prank(mainMs);
        feeRouter.setTreasuryAdmin(attacker);
        new AcceptMultisigOwnership().execute(c);
        assertEq(feeRouter.treasuryAdmin(), treasuryMs);
        assertEq(feeRouter2.treasuryAdmin(), treasuryMs);
    }

    /// @notice A publisher the old key grants in the window is caught by the verifier and, when on the
    ///         roster, revoked by the acceptance; one off the roster stops the acceptance.
    function test_Finding30_publisherGrantedInTheWindow() public {
        cutover.execute(_config());
        vm.prank(deployer);
        cuOracle2.grantRole(attacker);
        _multisigsAcceptByHand();
        vm.expectRevert(bytes("CuOracle: unexpected extra publisher"));
        verifier.execute(_config());
    }

    function test_Finding30_acceptanceRevokesWindowPublishers() public {
        CutoverBase.Config memory c = _rehandToSigner();
        vm.prank(oracleMs);
        cuOracle2.grantRole(attacker);

        c.acceptMain = false;
        uint256 snap = vm.snapshotState();
        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        vm.expectRevert(bytes("CuOracle: unexpected extra publisher"));
        accept.execute(c);
        vm.stopBroadcast(); // the reverted run left its broadcast open
        vm.revertToState(snap);

        c.oldOraclePublishers = new address[](1);
        c.oldOraclePublishers[0] = attacker;
        new AcceptMultisigOwnership().execute(c);
        assertFalse(cuOracle2.allowedRoles(attacker));
        assertEq(cuOracle2.publisherCount(), 1);
    }
}
