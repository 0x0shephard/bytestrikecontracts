// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {stdStorage, StdStorage} from "forge-std/Test.sol";
import {CutoverFixture, IOwnable2StepT} from "./utils/CutoverFixture.sol";
import {CutoverBase} from "../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";
import {AcceptMultisigOwnership} from "../script/AcceptMultisigOwnership.s.sol";
import {VerifyProtocolKeyState} from "../script/VerifyProtocolKeyState.s.sol";

/// @notice Findings 30 and 86, follow-up: between the cutover and the acceptance the retiring key still
///         owns every router, fund and oracle, so the acceptance and the verifier re-check every pointer
///         it could still move (router treasury admins, publishers, liquidators, roles), and retired
///         liquidators are checked by mapping, not only through the roster a proxy upgraded in place
///         cannot fill with earlier entries.
contract AuditFixesPart2Round32_86bTest is CutoverFixture {
    using stdStorage for StdStorage;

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

    /// @dev Whitelists `who` in the mapping only, as a liquidator whitelisted before the upgrade that
    ///      added the roster would be
    function _whitelistOutsideRoster(address who) internal {
        stdstore.target(address(clearingHouse)).sig("whitelistedLiquidators(address)").with_key(who).checked_write(true);
        assertTrue(clearingHouse.whitelistedLiquidators(who));
    }

    /// @dev mainMs plays the retiring key after a first cutover, the script signer the new multisig
    function _rehandToSigner() internal returns (CutoverBase.Config memory c) {
        return _rehandToSigner(address(0));
    }

    /// @dev As above; `grantFirst` is granted publisher on the second CuOracle before the handover
    function _rehandToSigner(address grantFirst) internal returns (CutoverBase.Config memory c) {
        _keep(cutover.execute(_config()));
        _multisigsAcceptByHand();
        if (grantFirst != address(0)) {
            vm.prank(oracleMs);
            cuOracle2.grantRole(grantFirst);
        }
        address[] memory main = _mainOwnables();
        address[] memory oracles = _oracleOwnables();
        vm.startPrank(mainMs);
        for (uint256 i = 0; i < main.length; i++) IOwnable2StepT(main[i]).transferOwnership(deployer);
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), deployer);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), deployer);
        marketRegistry.revokeRole(marketRegistry.MARKET_ADMIN_ROLE(), mainMs);
        marketRegistry.revokeRole(marketRegistry.PARAM_ADMIN_ROLE(), mainMs);
        vault.grantRole(vault.VAULT_ADMIN_ROLE(), deployer);
        vault.revokeRole(vault.VAULT_ADMIN_ROLE(), mainMs);
        marketRegistry.beginDefaultAdminTransfer(deployer);
        vault.beginDefaultAdminTransfer(deployer);
        vm.stopPrank();
        _oracleMsHandsOraclesTo(deployer);
        _warpPastAdminDelay();
        c = _config();
        c.oldAdmin = mainMs;
        c.mainAdmin = deployer;
        c.riskParamAdmin = deployer;
        c.oracleAdmin = deployer;
        c.oldOraclePublisher = oracleMs;
        // the second handover records its own snapshot, as MultisigKeyCutover would
        c.snapshot = cutover.stateSnapshot(c, cutover.cutoverTargets(c));
        _keep(c.snapshot);
    }

    /// @notice The old key can no longer repoint a router's treasury share after the cutover (the
    ///         router's owner levers freeze while its transfer is pending), and the verifier still
    ///         refuses a treasury moved by anyone else.
    function test_Finding30_routerTreasuryMovedInTheWindow() public {
        _keep(cutover.execute(_config()));
        vm.prank(deployer); // still the router's owner until the multisig accepts
        vm.expectRevert(abi.encodeWithSignature("OwnershipHandoverPending()"));
        feeRouter2.setTreasuryAdmin(attacker);
        _multisigsAcceptByHand();
        vm.prank(mainMs);
        feeRouter2.setTreasuryAdmin(attacker);
        vm.expectRevert(bytes("FeeRouter treasuryAdmin != TREASURY_MULTISIG"));
        verifier.execute(_config());
        vm.prank(mainMs);
        feeRouter2.setTreasuryAdmin(treasuryMs);
        verifier.execute(_config());
    }

    function test_Finding30_acceptanceResetsRouterTreasury() public {
        CutoverBase.Config memory c = _rehandToSigner();
        vm.prank(mainMs);
        vm.expectRevert(abi.encodeWithSignature("OwnershipHandoverPending()"));
        feeRouter2.setTreasuryAdmin(attacker);
        new AcceptMultisigOwnership().execute(c);
        assertEq(feeRouter.treasuryAdmin(), treasuryMs);
        assertEq(feeRouter2.treasuryAdmin(), treasuryMs);
    }

    /// @notice The old key cannot grant a publisher in the window; a publisher granted before the
    ///         handover is caught by the verifier and, when on the roster, revoked by the acceptance,
    ///         while one off the roster stops the acceptance.
    function test_Finding30_publisherGrantedInTheWindow() public {
        _keep(cutover.execute(_config()));
        vm.prank(deployer);
        vm.expectRevert(abi.encodeWithSignature("OwnershipHandoverPending()"));
        cuOracle2.grantRole(attacker);
        _multisigsAcceptByHand();
        vm.prank(oracleMs);
        cuOracle2.grantRole(attacker);
        vm.expectRevert(bytes("CuOracle: unexpected extra publisher"));
        verifier.execute(_config());
    }

    function test_Finding30_acceptanceRevokesWindowPublishers() public {
        CutoverBase.Config memory c = _rehandToSigner(attacker);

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

    /// @notice Liquidators outside the roster (whitelisted before the upgrade that added it) are
    ///         removed and checked by mapping: OLD_LIQUIDATORS, OLD_LIQUIDATOR and OLD_ADMIN.
    function test_Finding86_liquidatorsOutsideTheRosterRemovedByMapping() public {
        address hidden = makeAddr("preUpgradeLiquidator");
        _whitelistOutsideRoster(hidden);
        _whitelistOutsideRoster(deployer);
        CutoverBase.Config memory c = _config();
        c.oldLiquidators = new address[](1);
        c.oldLiquidators[0] = hidden;
        c.snapshot = cutover.execute(c);
        _keep(c.snapshot);
        assertFalse(clearingHouse.whitelistedLiquidators(hidden), "pre-upgrade liquidator kept");
        assertFalse(clearingHouse.whitelistedLiquidators(deployer), "old admin kept as liquidator");
        _multisigsAcceptByHand();
        verifier.execute(c);
    }

    function test_Finding86_verifierChecksRetiredLiquidatorsByMapping() public {
        address hidden = makeAddr("preUpgradeLiquidator");
        _keep(cutover.execute(_config()));
        _multisigsAcceptByHand();
        _whitelistOutsideRoster(hidden);
        // the roster still lists NEW_LIQUIDATOR alone
        assertEq(clearingHouse.whitelistedLiquidatorCount(), 1);
        CutoverBase.Config memory c = _config();
        c.oldLiquidators = new address[](1);
        c.oldLiquidators[0] = hidden;
        vm.expectRevert(bytes("ClearingHouse: retired liquidator still whitelisted"));
        verifier.execute(c);

        _whitelistOutsideRoster(deployer);
        vm.expectRevert(bytes("ClearingHouse: retired liquidator still whitelisted"));
        verifier.execute(_config());
    }

    function test_Finding86_acceptanceRemovesRetiredLiquidatorsByMapping() public {
        CutoverBase.Config memory c = _rehandToSigner();
        address hidden = makeAddr("preUpgradeLiquidator");
        _whitelistOutsideRoster(hidden);
        _whitelistOutsideRoster(mainMs);
        c.oldLiquidators = new address[](1);
        c.oldLiquidators[0] = hidden;
        c.acceptOracles = false;
        new AcceptMultisigOwnership().execute(c);
        assertFalse(clearingHouse.whitelistedLiquidators(hidden));
        assertFalse(clearingHouse.whitelistedLiquidators(mainMs));
    }
}
