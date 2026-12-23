// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";
import {AdminHandoverRules} from "../src/Libraries/AdminHandoverRules.sol";
import {HandoverOwnable} from "../src/Libraries/HandoverOwnable.sol";
import {HandoverOwnableUpgradeable} from "../src/Libraries/HandoverOwnableUpgradeable.sol";
import {CutoverFixture, IOwnable2StepT} from "./utils/CutoverFixture.sol";
import {CutoverBase} from "../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";
import {AcceptMultisigOwnership} from "../script/AcceptMultisigOwnership.s.sol";
import {VerifyProtocolKeyState} from "../script/VerifyProtocolKeyState.s.sol";

/// @notice Handover freeze gaps: renouncing DEFAULT_ADMIN_ROLE, other roles held by the outgoing admin
///         or owner (vault admin, treasury admin, fund grant, allowlist manager), cancel cooldowns that
///         started at the transfer's start, acceptances that outlive a cancelled transfer, and CuOracle
///         price stamps and reference prices that could stall the index in a handover window.
contract Round38Finding30Test is BaseTest {
    address internal oldAdmin = makeAddr("oldAdmin");
    address internal newAdmin = makeAddr("newAdmin");
    address internal wrongAdmin = makeAddr("wrongAdmin");

    CollateralVault internal v;
    MarketRegistry internal r;

    // As the contracts define them; read as constants so a getter call never takes a prank or an
    // expected revert meant for the call it is an argument of
    bytes32 internal constant VAULT_ADMIN_ROLE = keccak256("VAULT_ADMIN_ROLE");
    bytes32 internal constant PAUSE_GUARDIAN_ROLE = keccak256("PAUSE_GUARDIAN_ROLE");
    bytes32 internal constant PARAM_ADMIN_ROLE = keccak256("PARAM_ADMIN_ROLE");
    bytes32 internal constant MARKET_ADMIN_ROLE = keccak256("MARKET_ADMIN_ROLE");

    function setUp() public override {
        super.setUp();
        vm.warp(1_000_000);
        vm.startPrank(oldAdmin);
        v = new CollateralVault();
        r = new MarketRegistry();
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------------------------------
    // DEFAULT_ADMIN_ROLE renunciation
    // ---------------------------------------------------------------------------------------------

    /// @notice The reported sequence (cancel, then schedule a transfer to address(0) in the cooldown) is
    ///         refused, and renounceRole(DEFAULT_ADMIN_ROLE) reverts on both contracts.
    function test_DefaultAdminCannotBeRenounced() public {
        bytes32 adminRole = r.DEFAULT_ADMIN_ROLE();
        vm.startPrank(oldAdmin);
        r.beginDefaultAdminTransfer(newAdmin);
        v.beginDefaultAdminTransfer(newAdmin);
        r.cancelDefaultAdminTransfer();
        v.cancelDefaultAdminTransfer();
        vm.expectRevert(AdminHandoverRules.DefaultAdminRenounceDisabled.selector);
        r.beginDefaultAdminTransfer(address(0));
        vm.expectRevert(AdminHandoverRules.DefaultAdminRenounceDisabled.selector);
        v.beginDefaultAdminTransfer(address(0));
        vm.stopPrank();

        vm.warp(vm.getBlockTimestamp() + 30 days);
        vm.startPrank(oldAdmin);
        vm.expectRevert(AdminHandoverRules.DefaultAdminRenounceDisabled.selector);
        r.renounceRole(adminRole, oldAdmin);
        vm.expectRevert(AdminHandoverRules.DefaultAdminRenounceDisabled.selector);
        v.renounceRole(adminRole, oldAdmin);
        vm.stopPrank();
        assertEq(r.defaultAdmin(), oldAdmin);
        assertEq(v.defaultAdmin(), oldAdmin);

        // Other roles are still renounced by their holders as before
        vm.prank(oldAdmin);
        v.grantRole(VAULT_ADMIN_ROLE, newAdmin);
        vm.prank(newAdmin);
        v.renounceRole(VAULT_ADMIN_ROLE, newAdmin);
        assertFalse(v.hasRole(VAULT_ADMIN_ROLE, newAdmin));
    }

    // ---------------------------------------------------------------------------------------------
    // Other roles held by the outgoing default admin
    // ---------------------------------------------------------------------------------------------

    /// @notice A transfer cannot start while the admin holds VAULT_ADMIN_ROLE (or any registry role), so the
    ///         reported vault admin path (setOracle, setPause during the window and after a cooldown
    ///         acceptance) is closed; once the admin revokes its own roles the transfer starts and it has
    ///         no lever left.
    function test_TransferRefusedWhileAdminHoldsOtherRoles() public {
        vm.startPrank(oldAdmin);
        v.grantRole(VAULT_ADMIN_ROLE, oldAdmin);
        r.grantRole(PAUSE_GUARDIAN_ROLE, oldAdmin);
        vm.expectRevert(AdminHandoverRules.AdminHoldsOtherRoles.selector);
        v.beginDefaultAdminTransfer(newAdmin);
        vm.expectRevert(AdminHandoverRules.AdminHoldsOtherRoles.selector);
        r.beginDefaultAdminTransfer(newAdmin);

        v.revokeRole(VAULT_ADMIN_ROLE, oldAdmin);
        r.renounceRole(PAUSE_GUARDIAN_ROLE, oldAdmin);
        v.beginDefaultAdminTransfer(wrongAdmin);
        r.beginDefaultAdminTransfer(wrongAdmin);
        v.cancelDefaultAdminTransfer();
        v.beginDefaultAdminTransfer(newAdmin);

        // Nothing works for the outgoing admin in the window, and it cannot take a role back
        vm.expectRevert(bytes("CV: not allowed"));
        v.setOracle(makeAddr("rogueOracle"));
        vm.expectRevert(AdminHandoverRules.AdminHandoverPending.selector);
        v.grantRole(VAULT_ADMIN_ROLE, oldAdmin);
        vm.stopPrank();

        // newAdmin accepts inside the cooldown of the cancelled transfer to wrongAdmin: oldAdmin holds no
        // role, so the remaining cooldown leaves it nothing to act with
        vm.warp(vm.getBlockTimestamp() + v.INITIAL_DEFAULT_ADMIN_DELAY() + 1);
        vm.prank(newAdmin);
        v.acceptDefaultAdminTransfer();
        assertGt(v.adminHandoverCooldownUntil(), vm.getBlockTimestamp());
        vm.prank(oldAdmin);
        vm.expectRevert(bytes("CV: not allowed"));
        v.setOracle(makeAddr("rogueOracle"));
    }

    /// @notice An admin that holds another role and is frozen (a cooldown it inherited by accepting a
    ///         redirected transfer) cannot use that role: onlyRole and the direct role checks both refuse it.
    function test_FrozenDefaultAdminCannotUseOtherRoles() public {
        // newAdmin holds PARAM_ADMIN_ROLE and VAULT_ADMIN_ROLE before it becomes the default admin
        vm.startPrank(oldAdmin);
        r.grantRole(PARAM_ADMIN_ROLE, newAdmin);
        r.grantRole(MARKET_ADMIN_ROLE, newAdmin);
        v.grantRole(VAULT_ADMIN_ROLE, newAdmin);
        r.beginDefaultAdminTransfer(wrongAdmin);
        v.beginDefaultAdminTransfer(wrongAdmin);
        r.cancelDefaultAdminTransfer();
        v.cancelDefaultAdminTransfer();
        r.beginDefaultAdminTransfer(newAdmin);
        v.beginDefaultAdminTransfer(newAdmin);
        vm.stopPrank();

        vm.warp(vm.getBlockTimestamp() + r.INITIAL_DEFAULT_ADMIN_DELAY() + 1);
        vm.startPrank(newAdmin);
        r.acceptDefaultAdminTransfer();
        v.acceptDefaultAdminTransfer();
        assertGt(r.adminHandoverCooldownUntil(), vm.getBlockTimestamp());

        vm.expectRevert(AdminHandoverRules.AdminHandoverPending.selector);
        r.setMarketParams(ETH_PERP, 0, address(feeRouter), address(insuranceFund));
        vm.expectRevert(bytes("Not market admin"));
        r.setOracle(ETH_PERP, makeAddr("x"));
        vm.expectRevert(bytes("CV: not allowed"));
        v.setOracle(makeAddr("x"));
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------------------------------
    // FeeRouter treasury admin and InsuranceFund grant
    // ---------------------------------------------------------------------------------------------

    /// @notice A FeeRouter whose owner is its treasury admin refuses to start a transfer, and the owner
    ///         never withdraws while its levers are frozen; the separate treasury admin still does.
    function test_FeeRouterTreasuryAdminCannotBypassTheFreeze() public {
        vm.prank(oldAdmin);
        FeeRouter router = new FeeRouter(address(usdc), address(insuranceFund), oldAdmin, address(clearingHouse), 5000, 5000);
        usdc.mint(address(router), 100_000e18);

        vm.startPrank(oldAdmin);
        vm.expectRevert(bytes("FR: owner is treasury admin"));
        router.transferOwnership(newAdmin);

        router.setTreasuryAdmin(treasury);
        router.transferOwnership(wrongAdmin);
        router.transferOwnership(address(0));
        router.transferOwnership(newAdmin);
        vm.expectRevert(bytes("FR: not treasury admin"));
        router.withdrawTreasury(oldAdmin, 1e18);
        vm.stopPrank();

        vm.prank(treasury);
        router.withdrawTreasury(treasury, 1e18);
        assertEq(usdc.balanceOf(treasury), 1e18);
    }

    // ---------------------------------------------------------------------------------------------
    // ClearingHouse allowlist manager
    // ---------------------------------------------------------------------------------------------

    /// @notice The owner cannot name itself allowlist manager, a transfer cannot start while the owner is
    ///         the manager, and a frozen owner that is also the manager cannot edit the allowlist.
    function test_AllowlistManagerCannotBypassTheFreeze() public {
        address[] memory list = new address[](1);
        list[0] = alice;

        vm.startPrank(admin);
        vm.expectRevert(ClearingHouse.NotAllowlistManager.selector);
        clearingHouse.setAllowlistManager(admin);
        // newAdmin is the manager, then becomes the owner inside the cooldown of a cancelled transfer
        clearingHouse.setAllowlistManager(newAdmin);
        clearingHouse.transferOwnership(wrongAdmin);
        clearingHouse.transferOwnership(address(0));
        clearingHouse.transferOwnership(newAdmin);
        vm.stopPrank();
        vm.prank(newAdmin);
        clearingHouse.acceptOwnership();
        assertEq(clearingHouse.owner(), newAdmin);
        assertGt(clearingHouse.handoverCooldownUntil(), vm.getBlockTimestamp());

        // Owner and manager at once, while frozen: refused
        vm.prank(newAdmin);
        vm.expectRevert(ClearingHouse.NotAllowlistManager.selector);
        clearingHouse.setAllowedTraders(list, true);

        // Once live it manages the list, but it cannot hand the proxy on while it is the manager
        vm.warp(clearingHouse.handoverCooldownUntil());
        vm.startPrank(newAdmin);
        clearingHouse.setAllowedTraders(list, true);
        vm.expectRevert(ClearingHouse.NotAllowlistManager.selector);
        clearingHouse.transferOwnership(admin);
        clearingHouse.setAllowlistManager(address(0));
        clearingHouse.transferOwnership(admin);
        vm.stopPrank();
        assertEq(clearingHouse.pendingOwner(), admin);
    }

    // ---------------------------------------------------------------------------------------------
    // Cancel cooldowns count from the cancellation; acceptances bind to one transfer
    // ---------------------------------------------------------------------------------------------

    /// @notice A transfer left pending past HANDOVER_CANCEL_DELAY and then cancelled still freezes the
    ///         levers for the full delay from the cancellation, on all three handover rule sets.
    function test_CancelCooldownCountsFromTheCancellation() public {
        vm.startPrank(admin);
        feeRouter.transferOwnership(newAdmin);
        clearingHouse.transferOwnership(newAdmin);
        vm.stopPrank();
        vm.prank(oldAdmin);
        r.beginDefaultAdminTransfer(newAdmin);

        vm.warp(vm.getBlockTimestamp() + 10 days);
        uint256 cancelledAt = vm.getBlockTimestamp();
        vm.startPrank(admin);
        feeRouter.transferOwnership(address(0));
        clearingHouse.transferOwnership(address(0));
        assertEq(feeRouter.handoverCooldownUntil(), cancelledAt + 7 days);
        assertEq(clearingHouse.handoverCooldownUntil(), cancelledAt + 7 days);
        vm.expectRevert(HandoverOwnable.OwnershipHandoverPending.selector);
        feeRouter.setSplits(5000, 5000);
        vm.expectRevert(HandoverOwnableUpgradeable.OwnershipHandoverPending.selector);
        clearingHouse.setAllowlistEnforced(true);
        vm.stopPrank();

        vm.startPrank(oldAdmin);
        r.cancelDefaultAdminTransfer();
        assertEq(r.adminHandoverCooldownUntil(), cancelledAt + 7 days);
        vm.expectRevert(AdminHandoverRules.AdminHandoverPending.selector);
        r.grantRole(MARKET_ADMIN_ROLE, oldAdmin);
        vm.stopPrank();
    }

    /// @notice acceptOwnership(startedAt) completes only the transfer it names: after a cancel and a
    ///         restart to the same address it reverts, and the plain acceptance of the restart still works.
    function test_BoundAcceptanceRejectsARestartedTransfer() public {
        vm.prank(admin);
        clearingHouse.transferOwnership(newAdmin);
        uint256 startedAt = clearingHouse.handoverStartedAt();
        vm.prank(admin);
        feeRouter.transferOwnership(newAdmin);
        uint256 routerStartedAt = feeRouter.handoverStartedAt();

        vm.warp(vm.getBlockTimestamp() + 8 days);
        vm.startPrank(admin);
        clearingHouse.transferOwnership(address(0));
        clearingHouse.transferOwnership(newAdmin);
        feeRouter.transferOwnership(address(0));
        feeRouter.transferOwnership(newAdmin);
        vm.stopPrank();

        vm.startPrank(newAdmin);
        vm.expectRevert(HandoverOwnableUpgradeable.HandoverMismatch.selector);
        clearingHouse.acceptOwnership(startedAt);
        vm.expectRevert(HandoverOwnable.HandoverMismatch.selector);
        feeRouter.acceptOwnership(routerStartedAt);
        clearingHouse.acceptOwnership(clearingHouse.handoverStartedAt());
        feeRouter.acceptOwnership(feeRouter.handoverStartedAt());
        vm.stopPrank();
        assertEq(clearingHouse.owner(), newAdmin);
        assertEq(feeRouter.owner(), newAdmin);
        // The address whose transfer was taken back accepted, so nothing stays frozen for it
        assertEq(clearingHouse.handoverCooldownUntil(), 0);
        assertEq(feeRouter.handoverCooldownUntil(), 0);
    }
}

/// @notice CuOracle price stamps never move back, and prices revealed by a revoked publisher, or before
///         the anchor was re-centred, no longer bound the anchor publisher in a handover window.
contract Round38Finding30CuOracleTest is BaseTest {
    bytes32 internal constant ASSET = keccak256("GPU_HOURLY");
    bytes32 internal constant ASSET_RECENTRE = keccak256("GPU_RECENTRE");
    bytes32 internal constant ASSET_DEADLOCK = keccak256("GPU_DEADLOCK");

    CuOracle internal cu;
    address internal pub = makeAddr("publisher");
    address internal pubOld = makeAddr("pubOld");
    address internal anchor = makeAddr("anchorPublisher");
    address internal nextOwner = makeAddr("nextOwner");
    uint256 internal nonceSeq = 100;

    function setUp() public override {
        super.setUp();
        vm.warp(1_000_000);
        vm.startPrank(admin);
        cu = new CuOracle(admin, 1);
        cu.registerAsset(ASSET);
        cu.registerAsset(ASSET_RECENTRE);
        cu.registerAsset(ASSET_DEADLOCK);
        cu.setMarketRegistry(address(marketRegistry));
        cu.grantRole(pub);
        cu.grantRole(pubOld);
        cu.setAnchorPublisher(anchor);
        vm.stopPrank();
        vm.prank(anchor);
        cu.acceptAnchorPublisher();
        _commitAndReveal(admin, ASSET, INITIAL_ETH_PRICE);
        _commitAndReveal(admin, ASSET_RECENTRE, 100e18);
        _commitAndReveal(admin, ASSET_DEADLOCK, 100e18);
    }

    function _nonce() internal returns (bytes32) {
        nonceSeq += 1;
        return bytes32(nonceSeq);
    }

    function _commitAndReveal(address who, bytes32 asset, uint256 price) internal {
        bytes32 n = _nonce();
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(who);
        cu.commitPrice(asset, keccak256(abi.encodePacked(price, n)));
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(who);
        cu.updatePrices(asset, price, n);
    }

    /// @notice The reported rewind: a publisher reveals a commitment older than the anchor publisher's newer
    ///         price in the window. It is refused, and the adapter keeps reading the fresher price.
    function test_RevealOlderThanTheCurrentPriceIsRefused() public {
        CuOracleAdapter adapter = new CuOracleAdapter(address(cu), ASSET, 1 hours);
        vm.prank(admin);
        cu.transferOwnership(nextOwner);

        uint256 t0 = vm.getBlockTimestamp() + 1;
        vm.warp(t0);
        bytes32 pubNonce = _nonce();
        vm.prank(pub);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(INITIAL_ETH_PRICE, pubNonce)));

        uint256 t1 = t0 + 20 minutes;
        vm.warp(t1);
        bytes32 anchorNonce = _nonce();
        vm.prank(anchor);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(INITIAL_ETH_PRICE, anchorNonce)));
        vm.warp(t1 + 1);
        vm.prank(anchor);
        cu.updatePrices(ASSET, INITIAL_ETH_PRICE, anchorNonce);

        vm.warp(t0 + 30 minutes);
        vm.prank(pub);
        vm.expectRevert(abi.encodeWithSelector(CuOracle.StaleReveal.selector, t0, t1));
        cu.updatePrices(ASSET, INITIAL_ETH_PRICE, pubNonce);
        assertEq(cu.getLatestPrice(ASSET).lastUpdatedAt, t1);
        // Read an hour after the stale commitment: the price shown is still the fresher one
        vm.warp(t0 + 1 hours + 1);
        assertEq(adapter.getPrice(), INITIAL_ETH_PRICE);
    }

    /// @notice Both reported deadlocks: after re-centring the anchor (which now clears the last publisher
    ///         price) and after a wider-band publisher reveal by a publisher revoked before the handover, the
    ///         anchor publisher can still reveal at the anchor, and the active publisher follows.
    function test_RevokedOrStalePublisherPricesDoNotBoundTheAnchorPublisher() public {
        // Scenario 1: pubOld reveals $100, the owner re-centres to $120 outside the window
        _commitAndReveal(pubOld, ASSET_RECENTRE, 100e18);
        _commitAndReveal(admin, ASSET_RECENTRE, 120e18);
        // Scenario 2: pubOld reveals $115 under a 20% band, which is then tightened to 3%
        vm.prank(admin);
        cu.updateMaxPriceMoveBps(2000);
        _commitAndReveal(pubOld, ASSET_DEADLOCK, 115e18);
        vm.prank(admin);
        cu.updateMaxPriceMoveBps(300);

        vm.startPrank(admin);
        cu.revokeRole(pubOld);
        cu.transferOwnership(nextOwner);
        vm.stopPrank();

        // Scenario 1: the anchor publisher refreshes at the re-centred anchor
        _commitAndReveal(anchor, ASSET_RECENTRE, 120e18);
        assertEq(cu.getLatestPrice(ASSET_RECENTRE).price, 120e18);

        // Scenario 2: the anchor publisher refreshes at the anchor ($100) despite the revoked $115, then the
        // active publisher can publish in the band again
        _commitAndReveal(anchor, ASSET_DEADLOCK, 100e18);
        assertEq(cu.getLatestPrice(ASSET_DEADLOCK).price, 100e18);
        _commitAndReveal(pub, ASSET_DEADLOCK, 101e18);
        assertEq(cu.getLatestPrice(ASSET_DEADLOCK).price, 101e18);
    }
}

/// @notice With TRANSFER_COLLATERAL_ORACLE=false the acceptance and the verifier leave the collateral
///         Oracle alone; a scheduled default admin renouncement counts as a pending handover.
contract Round38Finding30ScriptsTest is CutoverFixture {
    MultisigKeyCutover internal cutover;

    function setUp() public override {
        super.setUp();
        cutover = new MultisigKeyCutover();
        _handAllToDeployer();
    }

    function test_CollateralOracleNotTransferredIsSkipped() public {
        CutoverBase.Config memory c = _config();
        c.transferCollateralOracle = false;
        _keep(cutover.execute(c));
        assertEq(collateralOracle.owner(), deployer);
        assertEq(collateralOracle.pendingOwner(), address(0));

        // The scripts broadcast from one test sender, so (as in the other acceptance tests) the roles are
        // reversed: the multisigs accept by hand and hand everything but the collateral Oracle (never
        // transferred) to the test sender, which the acceptance script then accepts
        address[] memory main = _mainOwnables();
        address[] memory oracles = _oracleOwnables();
        _warpPastAdminDelay();
        vm.startPrank(mainMs);
        for (uint256 i = 0; i < main.length; i++) IOwnable2StepT(main[i]).acceptOwnership();
        marketRegistry.acceptDefaultAdminTransfer();
        vault.acceptDefaultAdminTransfer();
        marketRegistry.revokeRole(marketRegistry.MARKET_ADMIN_ROLE(), deployer);
        marketRegistry.revokeRole(marketRegistry.PARAM_ADMIN_ROLE(), deployer);
        marketRegistry.revokeRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), deployer);
        vault.revokeRole(vault.VAULT_ADMIN_ROLE(), deployer);
        for (uint256 i = 0; i < main.length; i++) IOwnable2StepT(main[i]).transferOwnership(deployer);
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), deployer);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), deployer);
        vault.grantRole(vault.VAULT_ADMIN_ROLE(), deployer);
        _dropOtherAdminRoles(mainMs);
        marketRegistry.beginDefaultAdminTransfer(deployer);
        vault.beginDefaultAdminTransfer(deployer);
        vm.stopPrank();
        vm.startPrank(oracleMs);
        for (uint256 i = 0; i < oracles.length; i++) {
            if (oracles[i] == address(collateralOracle)) continue;
            IOwnable2StepT(oracles[i]).acceptOwnership();
            IOwnable2StepT(oracles[i]).transferOwnership(deployer);
        }
        vm.stopPrank();

        c = _config();
        c.oldAdmin = mainMs;
        c.mainAdmin = deployer;
        c.oracleAdmin = deployer;
        c.oldOraclePublisher = mainMs;
        c.riskParamAdmin = deployer;
        c.transferCollateralOracle = false;
        c.snapshot = new VerifyProtocolKeyState().stateSnapshot(c, new VerifyProtocolKeyState().cutoverTargets(c));
        _warpPastAdminDelay();
        // Before the fix both scripts required the collateral Oracle to be handed over regardless
        new AcceptMultisigOwnership().execute(c);
        assertEq(cuOracle.owner(), deployer);
        assertEq(collateralOracle.owner(), deployer);
        assertEq(collateralOracle.pendingOwner(), address(0));
        new VerifyProtocolKeyState().execute(c);
    }

}
