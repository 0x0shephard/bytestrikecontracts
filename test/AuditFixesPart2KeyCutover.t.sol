// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {Oracle} from "../src/Oracle/Oracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";
import {CutoverBase} from "../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";
import {AcceptMultisigOwnership} from "../script/AcceptMultisigOwnership.s.sol";
import {VerifyProtocolKeyState} from "../script/VerifyProtocolKeyState.s.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";

/// @notice Runs the key cutover scripts against a locally deployed protocol (Cyfrin bytestrike part 2).
/// @dev Scripts broadcast from DEFAULT_SENDER in tests, so it plays the deployer EOA. Everything runs in a
///      single test because the scripts read process-wide environment variables.
contract AuditFixesPart2KeyCutoverTest is BaseTest {
    CuOracle internal cuOracle;
    Oracle internal collateralOracle;

    address internal mainMs;
    address internal oracleMs;

    function setUp() public override {
        super.setUp();
        mainMs = makeAddr("mainMultisig");
        oracleMs = makeAddr("oracleMultisig");
        vm.startPrank(admin);
        cuOracle = new CuOracle(admin, 1);
        collateralOracle = new Oracle();
        // The vault must price through the collateral Oracle the scripts are given
        vault.setOracle(address(collateralOracle));
        // The market's index is read from CU_ORACLE, so the CuOracle handed over is one a market depends on
        bytes32 asset = keccak256("ETH");
        cuOracle.registerAsset(asset);
        cuOracle.setMarketRegistry(address(marketRegistry));
        cuOracle.commitPrice(asset, keccak256(abi.encodePacked(INITIAL_ETH_PRICE, bytes32(uint256(1)))));
        vm.warp(block.timestamp + 10);
        cuOracle.updatePrices(asset, INITIAL_ETH_PRICE, bytes32(uint256(1)));
        marketRegistry.setOracle(ETH_PERP, address(new CuOracleAdapter(address(cuOracle), asset, 0)));
        // A CuOracle hands over only with a publisher outside the owner levers; the legacy publisher key is
        // the one the cutover retires (not the deployer: a publisher can never become the owner)
        cuOracle.grantRole(makeAddr("legacyPublisher"));
        // and an accepted anchor publisher other than its owner and that publisher, to move the band
        // while the owner is frozen
        cuOracle.setAnchorPublisher(makeAddr("legacyAnchorPublisher"));
        vm.stopPrank();
        vm.prank(makeAddr("legacyAnchorPublisher"));
        cuOracle.acceptAnchorPublisher();
    }

    uint256 internal _now;

    function _warpPastAdminDelay() internal {
        if (_now == 0) _now = block.timestamp;
        _now += marketRegistry.INITIAL_DEFAULT_ADMIN_DELAY() + 1;
        vm.warp(_now);
    }

    /// @dev Hands every admin power held by `from` to `to` and lets `to` accept it all: Ownable2Step
    ///      transfers, the registry/vault default admin (two-step, after its delay), and the other
    ///      registry/vault roles, `from`'s being revoked by `to`.
    function _handOver(address from, address to) internal {
        vm.startPrank(from);
        clearingHouse.transferOwnership(to);
        vamm.transferOwnership(to);
        feeRouter.transferOwnership(to);
        insuranceFund.transferOwnership(to);
        cuOracle.transferOwnership(to);
        collateralOracle.transferOwnership(to);
        bytes32[3] memory regRoles =
            [marketRegistry.MARKET_ADMIN_ROLE(), marketRegistry.PARAM_ADMIN_ROLE(), marketRegistry.PAUSE_GUARDIAN_ROLE()];
        for (uint256 i; i < 3; i++) marketRegistry.grantRole(regRoles[i], to);
        vault.grantRole(vault.VAULT_ADMIN_ROLE(), to);
        // A default admin transfer starts only once `from` holds no other role
        for (uint256 i; i < 3; i++) marketRegistry.revokeRole(regRoles[i], from);
        vault.revokeRole(vault.VAULT_ADMIN_ROLE(), from);
        marketRegistry.beginDefaultAdminTransfer(to);
        vault.beginDefaultAdminTransfer(to);
        vm.stopPrank();

        _warpPastAdminDelay();
        _acceptAll(to, to);
        vm.startPrank(to);
        marketRegistry.acceptDefaultAdminTransfer();
        vault.acceptDefaultAdminTransfer();
        for (uint256 i; i < 3; i++) marketRegistry.revokeRole(regRoles[i], from);
        vault.revokeRole(vault.VAULT_ADMIN_ROLE(), from);
        vm.stopPrank();
    }

    function _acceptAll(address main, address oracleAdmin) internal {
        vm.startPrank(main);
        clearingHouse.acceptOwnership();
        vamm.acceptOwnership();
        feeRouter.acceptOwnership();
        insuranceFund.acceptOwnership();
        vm.stopPrank();
        vm.startPrank(oracleAdmin);
        cuOracle.acceptOwnership();
        collateralOracle.acceptOwnership();
        vm.stopPrank();
    }

    function _setEnv(address main, address oracleAdmin, address oldAdmin) internal {
        vm.setEnv("MAIN_ADMIN_MULTISIG", vm.toString(main));
        vm.setEnv("ORACLE_ADMIN_MULTISIG", vm.toString(oracleAdmin));
        vm.setEnv("ORACLE_ANCHOR_PUBLISHER", vm.toString(makeAddr("oracleAnchorPublisher")));
        vm.setEnv("OLD_ADMIN", vm.toString(oldAdmin));
        vm.setEnv("OLD_ORACLE_PUBLISHER", vm.toString(makeAddr("legacyPublisher")));
        vm.setEnv("ORACLE_PUBLISHER", vm.toString(makeAddr("publisher")));
        vm.setEnv("TREASURY_MULTISIG", vm.toString(makeAddr("treasuryMultisig")));
        vm.setEnv("PAUSE_GUARDIAN_MULTISIG", vm.toString(makeAddr("pauseMultisig")));
        vm.setEnv("CLEARING_HOUSE", vm.toString(address(clearingHouse)));
        vm.setEnv("COLLATERAL_VAULT", vm.toString(address(vault)));
        vm.setEnv("MARKET_REGISTRY", vm.toString(address(marketRegistry)));
        vm.setEnv("FEE_ROUTER", vm.toString(address(feeRouter)));
        vm.setEnv("INSURANCE_FUND", vm.toString(address(insuranceFund)));
        vm.setEnv("CU_ORACLE", vm.toString(address(cuOracle)));
        vm.setEnv("COLLATERAL_ORACLE", vm.toString(address(collateralOracle)));
        vm.setEnv("MARKET_IDS", vm.toString(ETH_PERP));
        // The keeper that stays whitelisted; every other liquidator is removed
        vm.setEnv("NEW_LIQUIDATOR", vm.toString(liquidator));
        // Where the cutover writes its snapshot and the later scripts read it
        vm.setEnv("CUTOVER_SNAPSHOT", SNAPSHOT_PATH);
        _setPinEnv();
    }

    /// @dev Pins the deployed ClearingHouse implementation, its modules and the vAMM implementation as
    ///      the audited build (in production these come from an independent build, see README)
    function _setPinEnv() internal {
        bytes32 slot = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
        address chImpl = address(uint160(uint256(vm.load(address(clearingHouse), slot))));
        address vImpl = address(uint160(uint256(vm.load(address(vamm), slot))));
        (address logic, address funding, address liquidation) = clearingHouse.modules();
        address views = ClearingHouseLogic(logic).viewsModule();
        _pin("EXPECT_CH_IMPL", chImpl);
        _pin("EXPECT_VAMM_IMPL", vImpl);
        _pin("EXPECT_CH_LOGIC", logic);
        _pin("EXPECT_CH_FUNDING", funding);
        _pin("EXPECT_CH_LIQUIDATION", liquidation);
        _pin("EXPECT_CH_VIEWS", views);
    }

    function _pin(string memory name, address a) internal {
        vm.setEnv(name, vm.toString(a));
        vm.setEnv(string.concat(name, "_CODEHASH"), vm.toString(a.codehash));
    }

    string internal constant SNAPSHOT_PATH = "deployments/.cutover-snapshot-keycutover-test.json";

    /// @notice Findings 29 and 30: the cutover hands over the collateral Oracle by default and every vAMM
    /// resolved from MarketRegistry; nothing moves in one step (ClearingHouse is left pending, the
    /// registry/vault default admin transfer is only scheduled and the old admin keeps its roles), the
    /// main multisig accepts and revokes the old admin itself, and the verifier fails until then.
    function test_Finding30_cutoverHandsOffEverythingAndVerifies() public {
        address deployer = DEFAULT_SENDER;
        _handOver(admin, deployer);
        _setEnv(mainMs, oracleMs, deployer);
        VerifyProtocolKeyState verifier = new VerifyProtocolKeyState();

        // Before the cutover the verifier fails: there is no snapshot yet
        if (vm.exists(SNAPSHOT_PATH)) vm.removeFile(SNAPSHOT_PATH);
        vm.expectRevert(bytes(string.concat("cutover snapshot not found: ", SNAPSHOT_PATH)));
        verifier.run();

        // Cutover: TRANSFER_COLLATERAL_ORACLE is not set, so the collateral Oracle moves by default.
        MultisigKeyCutover cutover = new MultisigKeyCutover();
        // First step: the anchor publisher (ORACLE_ANCHOR_PUBLISHER, apart from the oracle multisig) is
        // nominated and accepts
        cutover.nominate();
        address anchorPub = makeAddr("oracleAnchorPublisher");
        assertEq(cuOracle.pendingAnchorPublisher(), anchorPub, "anchor publisher not nominated");
        vm.prank(anchorPub);
        cuOracle.acceptAnchorPublisher();
        cutover.run();
        assertEq(clearingHouse.owner(), deployer, "CH moved in one step");
        assertEq(clearingHouse.pendingOwner(), mainMs, "CH not pending to main admin");
        assertEq(vamm.pendingOwner(), mainMs, "vAMM from MarketRegistry not handed off");
        assertEq(feeRouter.pendingOwner(), mainMs, "FeeRouter");
        assertEq(insuranceFund.pendingOwner(), mainMs, "InsuranceFund");
        assertEq(cuOracle.pendingOwner(), oracleMs, "CuOracle");
        assertEq(collateralOracle.pendingOwner(), oracleMs, "collateral Oracle not handed off by default");
        (address pendingRegAdmin,) = marketRegistry.pendingDefaultAdmin();
        (address pendingVaultAdmin,) = vault.pendingDefaultAdmin();
        assertEq(pendingRegAdmin, mainMs, "registry default admin not scheduled");
        assertEq(pendingVaultAdmin, mainMs, "vault default admin not scheduled");
        assertTrue(marketRegistry.hasRole(marketRegistry.DEFAULT_ADMIN_ROLE(), deployer), "registry admin dropped early");
        assertTrue(vault.hasRole(vault.DEFAULT_ADMIN_ROLE(), deployer), "vault admin dropped early");
        // The old admin's operational roles are revoked in the same run that grants them to the
        // multisigs (this used to wait for the acceptance, leaving them usable in the window)
        assertFalse(marketRegistry.hasRole(marketRegistry.MARKET_ADMIN_ROLE(), deployer), "old market admin kept");
        assertFalse(marketRegistry.hasRole(marketRegistry.PARAM_ADMIN_ROLE(), deployer), "old param admin kept");
        assertFalse(marketRegistry.hasRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), deployer), "old pause guardian kept");
        assertFalse(vault.hasRole(vault.VAULT_ADMIN_ROLE(), deployer), "old vault admin kept");
        assertTrue(marketRegistry.hasRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), makeAddr("pauseMultisig")));

        // Pending transfers are not a finished cutover.
        vm.expectRevert(bytes("vAMM not owned by main admin"));
        verifier.run();

        // The multisigs accept; the main multisig revokes the deployer's remaining roles itself.
        _warpPastAdminDelay();
        _acceptAll(mainMs, oracleMs);
        vm.startPrank(mainMs);
        marketRegistry.acceptDefaultAdminTransfer();
        vault.acceptDefaultAdminTransfer();
        marketRegistry.revokeRole(marketRegistry.MARKET_ADMIN_ROLE(), deployer);
        marketRegistry.revokeRole(marketRegistry.PARAM_ADMIN_ROLE(), deployer);
        marketRegistry.revokeRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), deployer);
        vault.revokeRole(vault.VAULT_ADMIN_ROLE(), deployer);
        vm.stopPrank();
        verifier.run();

        // An unknown market id fails instead of being skipped.
        bytes32[] memory unknown = new bytes32[](1);
        unknown[0] = keccak256("UNKNOWN");
        vm.expectRevert(bytes("MARKET_IDS: unknown market"));
        cutover.registryMarketIds(address(marketRegistry), unknown);

        // Acceptance script: the multisigs hand everything to the script signer, which accepts
        // ClearingHouse, the vAMM resolved from MarketRegistry, the registry/vault default admin and,
        // by default, the collateral Oracle, then revokes OLD_ADMIN's registry/vault roles.
        vm.startPrank(mainMs);
        clearingHouse.transferOwnership(deployer);
        vamm.transferOwnership(deployer);
        feeRouter.transferOwnership(deployer);
        insuranceFund.transferOwnership(deployer);
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), deployer);
        vault.grantRole(vault.VAULT_ADMIN_ROLE(), deployer);
        // A default admin transfer starts only once mainMs holds no other role
        marketRegistry.revokeRole(marketRegistry.MARKET_ADMIN_ROLE(), mainMs);
        marketRegistry.revokeRole(marketRegistry.PARAM_ADMIN_ROLE(), mainMs);
        marketRegistry.revokeRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), mainMs);
        vault.revokeRole(vault.VAULT_ADMIN_ROLE(), mainMs);
        marketRegistry.beginDefaultAdminTransfer(deployer);
        vault.beginDefaultAdminTransfer(deployer);
        vm.stopPrank();
        // the anchor publisher is not the oracle multisig, so the multisig can hand the CuOracle on as is
        vm.startPrank(oracleMs);
        cuOracle.transferOwnership(deployer);
        collateralOracle.transferOwnership(deployer);
        vm.stopPrank();
        // the anchor publisher is recorded in the snapshot, so it is recorded again
        {
            CutoverBase.Config memory cfg = cutover.loadConfig(address(0));
            cutover.writeSnapshot(cutover.stateSnapshot(cfg, cutover.cutoverTargets(cfg)), SNAPSHOT_PATH);
        }
        vm.setEnv("MAIN_ADMIN_MULTISIG", vm.toString(deployer));
        vm.setEnv("ORACLE_ADMIN_MULTISIG", vm.toString(deployer));
        vm.setEnv("OLD_ADMIN", vm.toString(mainMs));
        // the retiring key is now mainMs; the incoming deployer key cannot also be a retiring publisher
        vm.setEnv("OLD_ORACLE_PUBLISHER", vm.toString(mainMs));
        _warpPastAdminDelay();

        new AcceptMultisigOwnership().run();

        // Finding 87: a contract address left out of the environment stops the scripts, with no
        // fallback address on another chain, and so does a missing OLD_ADMIN for the verifier
        vm.setEnv("CLEARING_HOUSE", "");
        vm.expectRevert();
        verifier.run();
        vm.setEnv("CLEARING_HOUSE", vm.toString(address(clearingHouse)));
        vm.setEnv("OLD_ADMIN", "");
        vm.expectRevert();
        verifier.run();
        assertEq(clearingHouse.owner(), deployer, "ClearingHouse not accepted");
        assertEq(vamm.owner(), deployer, "vAMM not accepted");
        assertEq(feeRouter.owner(), deployer, "FeeRouter not accepted");
        assertEq(insuranceFund.owner(), deployer, "InsuranceFund not accepted");
        assertEq(cuOracle.owner(), deployer, "CuOracle not accepted");
        assertEq(collateralOracle.owner(), deployer, "collateral Oracle not accepted by default");
        assertEq(marketRegistry.defaultAdmin(), deployer, "registry default admin not accepted");
        assertEq(vault.defaultAdmin(), deployer, "vault default admin not accepted");
        assertFalse(marketRegistry.hasRole(marketRegistry.MARKET_ADMIN_ROLE(), mainMs), "old market admin kept");
        assertFalse(vault.hasRole(vault.VAULT_ADMIN_ROLE(), mainMs), "old vault admin kept");
        vm.removeFile(SNAPSHOT_PATH);
    }
}
