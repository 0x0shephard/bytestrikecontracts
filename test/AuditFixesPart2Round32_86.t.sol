// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {CutoverFixture, IOwnable2StepT} from "./utils/CutoverFixture.sol";
import {CutoverBase} from "../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";
import {AcceptMultisigOwnership} from "../script/AcceptMultisigOwnership.s.sol";
import {VerifyProtocolKeyState} from "../script/VerifyProtocolKeyState.s.sol";

/// @notice Finding 86: the key cutover revokes what the retiring key granted to other addresses, read
/// from each contract's own enumeration: payout authorizations on every insurance fund, liquidator
/// whitelist entries, the allowlist manager and MarketRegistry / CollateralVault role holders. The
/// acceptance repeats the sweep, and the verifier fails on any grantee left.
contract AuditFixesPart2Round32_86Test is CutoverFixture {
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

    /// @dev Every grant the key holding `from`'s authority can make to `to`
    function _grantEverything(address from, address to) internal {
        vm.startPrank(from);
        insuranceFund.setAuthorized(to, true);
        insuranceFund2.setAuthorized(to, true);
        clearingHouse.setWhitelistedLiquidator(to, true);
        clearingHouse.setAllowlistManager(to);
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), to);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), to);
        marketRegistry.grantRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), to);
        vault.grantRole(vault.VAULT_ADMIN_ROLE(), to);
        vm.stopPrank();
    }

    function _assertNothingLeft(address who) internal view {
        assertFalse(insuranceFund.isAuthorized(who), "fund payout grant kept");
        assertFalse(insuranceFund2.isAuthorized(who), "market fund payout grant kept");
        assertFalse(clearingHouse.whitelistedLiquidators(who), "liquidator kept");
        assertTrue(clearingHouse.allowlistManager() != who, "allowlist manager kept");
        assertFalse(marketRegistry.hasRole(marketRegistry.MARKET_ADMIN_ROLE(), who), "market admin kept");
        assertFalse(marketRegistry.hasRole(marketRegistry.PARAM_ADMIN_ROLE(), who), "param admin kept");
        assertFalse(marketRegistry.hasRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), who), "pause guardian kept");
        assertFalse(vault.hasRole(vault.VAULT_ADMIN_ROLE(), who), "vault admin kept");
    }

    function test_Finding86_enumerationsListEveryGrantee() public {
        _grantEverything(deployer, attacker);
        assertEq(insuranceFund2.authorizedCount(), 2);
        assertEq(insuranceFund2.authorizedAt(1), attacker);
        assertEq(clearingHouse.whitelistedLiquidatorCount(), 2, "base liquidator and attacker");
        assertEq(clearingHouse.whitelistedLiquidatorAt(1), attacker);
        assertEq(marketRegistry.getRoleMemberCount(marketRegistry.PARAM_ADMIN_ROLE()), 2);
        assertEq(vault.getRoleMemberCount(vault.VAULT_ADMIN_ROLE()), 2);

        vm.startPrank(deployer);
        insuranceFund2.setAuthorized(attacker, false);
        clearingHouse.setWhitelistedLiquidator(attacker, false);
        vm.stopPrank();
        assertEq(insuranceFund2.authorizedCount(), 1);
        assertEq(clearingHouse.whitelistedLiquidatorCount(), 1);
    }

    /// @notice Grants the retiring key made to another address are all revoked by the cutover, and
    ///         the run's end-state check passes only once they are gone.
    function test_Finding86_cutoverRevokesForeignGrants() public {
        _grantEverything(deployer, attacker);
        _keep(cutover.execute(_config()));
        _assertNothingLeft(attacker);
        assertFalse(clearingHouse.whitelistedLiquidators(liquidator), "old keeper kept");
        assertTrue(clearingHouse.whitelistedLiquidators(keeper), "new keeper missing");
        assertTrue(insuranceFund.isAuthorized(address(clearingHouse)), "ClearingHouse payout grant lost");
        // the retiring key's own registry/vault roles go in the same run (atomic handover): only the
        // multisigs hold them, and its default admin is frozen until the multisig accepts
        _assertNothingLeft(deployer);
        assertEq(marketRegistry.getRoleMemberCount(marketRegistry.MARKET_ADMIN_ROLE()), 1);
        assertEq(vault.getRoleMemberCount(vault.VAULT_ADMIN_ROLE()), 1);
        bytes32 paramAdmin = marketRegistry.PARAM_ADMIN_ROLE();
        vm.prank(deployer);
        vm.expectRevert(abi.encodeWithSignature("AdminHandoverPending()"));
        marketRegistry.grantRole(paramAdmin, deployer);
        // the pause guardian can still pause in the window
        vm.prank(pauseMs);
        marketRegistry.pauseMarket(ETH_PERP, true);
        vm.prank(mainMs);
        marketRegistry.pauseMarket(ETH_PERP, false);

        _multisigsAcceptByHand();
        verifier.execute(_config());
    }

    /// @notice Grants the retiring key tries to make after the cutover run are refused: the funds and
    ///         the ClearingHouse freeze their owner levers while their transfer is pending, and the
    ///         registry and vault freeze the default admin while its transfer is pending. (This test used
    ///         to let those grants through and rely on the acceptance to sweep them.) The acceptance
    ///         still sweeps a grantee it finds.
    function test_Finding86_acceptanceSweepsGrantsMadeAfterTheCutover() public {
        _keep(cutover.execute(_config()));
        vm.startPrank(deployer);
        vm.expectRevert(abi.encodeWithSignature("OwnershipHandoverPending()"));
        insuranceFund2.setAuthorized(attacker, true);
        vm.expectRevert(abi.encodeWithSignature("OwnershipHandoverPending()"));
        clearingHouse.setWhitelistedLiquidator(attacker, true);
        vm.expectRevert(abi.encodeWithSignature("OwnershipHandoverPending()"));
        clearingHouse.setAllowlistManager(attacker);
        bytes32 marketAdmin = marketRegistry.MARKET_ADMIN_ROLE();
        vm.expectRevert(abi.encodeWithSignature("AdminHandoverPending()"));
        marketRegistry.grantRole(marketAdmin, attacker);
        bytes32 vaultAdmin = vault.VAULT_ADMIN_ROLE();
        vm.expectRevert(abi.encodeWithSignature("AdminHandoverPending()"));
        vault.grantRole(vaultAdmin, attacker);
        vm.stopPrank();
        _multisigsAcceptByHand();

        // mainMs now plays the retiring key and hands everything to the script signer, after granting
        // an attacker everything while its levers were still live
        _grantEverything(mainMs, attacker);
        address[] memory main = _mainOwnables();
        vm.startPrank(mainMs);
        // Round 11 I-1: AcceptMultisigOwnership verifies live allowlistManager == c.allowlistManager
        // pre-broadcast instead of silently overwriting it, so clear attacker's allowlistManager
        // while mainMs still holds active owner authority (before starting transfers).
        clearingHouse.setAllowlistManager(address(0));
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
        _warpPastAdminDelay();

        CutoverBase.Config memory c = _config();
        c.oldAdmin = mainMs;
        c.mainAdmin = deployer;
        c.riskParamAdmin = deployer;
        // the retiring key here is mainMs: deployer, an incoming key, cannot also be a retiring publisher
        c.oldOraclePublisher = mainMs;
        c.acceptOracles = false;
        // the handover by hand records its own snapshot, as MultisigKeyCutover would
        c.snapshot = cutover.stateSnapshot(c, cutover.cutoverTargets(c));
        new AcceptMultisigOwnership().execute(c);
        _assertNothingLeft(attacker);
        assertFalse(marketRegistry.hasRole(marketRegistry.MARKET_ADMIN_ROLE(), mainMs), "old admin kept");
    }

    /// @notice A grantee left after acceptance fails the verifier.
    function test_Finding86_verifierFailsOnAnyRemainingGrantee() public {
        _keep(cutover.execute(_config()));
        _multisigsAcceptByHand();
        verifier.execute(_config());

        vm.prank(mainMs);
        insuranceFund2.setAuthorized(attacker, true);
        vm.expectRevert(bytes("InsuranceFund: unexpected payout grantee"));
        verifier.execute(_config());
        vm.prank(mainMs);
        insuranceFund2.setAuthorized(attacker, false);

        vm.prank(mainMs);
        clearingHouse.setWhitelistedLiquidator(attacker, true);
        vm.expectRevert(bytes("ClearingHouse: unexpected whitelisted liquidator"));
        verifier.execute(_config());
        vm.prank(mainMs);
        clearingHouse.setWhitelistedLiquidator(attacker, false);

        vm.startPrank(mainMs);
        vault.grantRole(vault.VAULT_ADMIN_ROLE(), attacker);
        vm.stopPrank();
        vm.expectRevert(bytes("CollateralVault: vault admin set differs"));
        verifier.execute(_config());
        vm.startPrank(mainMs);
        vault.revokeRole(vault.VAULT_ADMIN_ROLE(), attacker);
        marketRegistry.grantRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), attacker);
        vm.stopPrank();
        vm.expectRevert(bytes("MarketRegistry: pause guardian set differs"));
        verifier.execute(_config());
    }
}
