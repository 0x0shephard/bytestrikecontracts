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
/// @dev Scripts broadcast from DEFAULT_SENDER in tests, so it plays the deployer EOA. The full
///      env-driven cutover flow runs in a single test because `loadConfig()` reads process-wide
///      environment variables; the R2 pin-enforcement test passes an explicit in-memory Config with
///      empty disk paths so parallel runs never collide.
contract AuditFixesPart2KeyCutoverTest is BaseTest {
    CuOracle internal cuOracle;
    Oracle internal collateralOracle;

    address internal mainMs;
    address internal oracleMs;

    function _etchIfEmpty(address addr) internal {
        if (addr.code.length == 0) vm.etch(addr, hex"00");
    }

    function setUp() public override {
        super.setUp();
        mainMs = makeAddr("mainMultisig");
        oracleMs = makeAddr("oracleMultisig");
        // Round 11 I-2: cutover scripts require deployed code on incoming multisig addresses
        _etchIfEmpty(mainMs);
        _etchIfEmpty(oracleMs);
        _etchIfEmpty(makeAddr("treasuryMultisig"));
        _etchIfEmpty(makeAddr("pauseMultisig"));
        _etchIfEmpty(DEFAULT_SENDER);
        vm.startPrank(admin);
        cuOracle = new CuOracle(admin, 1);
        collateralOracle = new Oracle();
        // The vault must price through the collateral Oracle the scripts are given
        vault.setOracle(address(collateralOracle));
        // The market's index is read from CU_ORACLE, so the CuOracle handed over is one a market depends on
        bytes32 asset = keccak256("ETH");
        cuOracle.registerAsset(asset);
        cuOracle.setMarketRegistry(address(marketRegistry));
        cuOracle.commitPrice(asset, keccak256(abi.encodePacked(INITIAL_ETH_PRICE, bytes32(uint256(1)))), block.timestamp);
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
        for (uint256 i; i < 3; i++) {
            marketRegistry.grantRole(regRoles[i], to);
            if (marketRegistry.hasRole(regRoles[i], from)) marketRegistry.revokeRole(regRoles[i], from);
        }
        vault.grantRole(vault.VAULT_ADMIN_ROLE(), to);
        if (vault.hasRole(vault.VAULT_ADMIN_ROLE(), from)) vault.revokeRole(vault.VAULT_ADMIN_ROLE(), from);
        marketRegistry.beginDefaultAdminTransfer(to);
        vault.beginDefaultAdminTransfer(to);
        vm.stopPrank();

        _warpPastAdminDelay();
        _acceptAll(to, to);
        vm.startPrank(to);
        marketRegistry.acceptDefaultAdminTransfer();
        vault.acceptDefaultAdminTransfer();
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
        if (cuOracle.anchorInherited() && cuOracle.handoverCooldownUntil() <= block.timestamp) {
            cuOracle.confirmAnchorPublisher(cuOracle.anchorPublisher());
        }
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
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), deployer);
        marketRegistry.revokeRole(marketRegistry.MARKET_ADMIN_ROLE(), mainMs);
        marketRegistry.revokeRole(marketRegistry.PARAM_ADMIN_ROLE(), mainMs);
        vault.grantRole(vault.VAULT_ADMIN_ROLE(), deployer);
        vault.revokeRole(vault.VAULT_ADMIN_ROLE(), mainMs);
        marketRegistry.beginDefaultAdminTransfer(deployer);
        vault.beginDefaultAdminTransfer(deployer);
        vm.stopPrank();
        // the anchor publisher is not the oracle multisig, so the multisig can hand the CuOracle on as is
        vm.startPrank(oracleMs);
        cuOracle.transferOwnership(deployer);
        collateralOracle.transferOwnership(deployer);
        vm.stopPrank();
        vm.setEnv("MAIN_ADMIN_MULTISIG", vm.toString(deployer));
        vm.setEnv("ORACLE_ADMIN_MULTISIG", vm.toString(deployer));
        vm.setEnv("OLD_ADMIN", vm.toString(mainMs));
        // the retiring key is now mainMs; the incoming deployer key cannot also be a retiring publisher
        vm.setEnv("OLD_ORACLE_PUBLISHER", vm.toString(mainMs));
        // the anchor publisher is recorded in the snapshot, so it is recorded again
        string memory pinsPath = string.concat(SNAPSHOT_PATH, ".pins");
        vm.setEnv("CUTOVER_HANDOVER_PINS", pinsPath);
        {
            CutoverBase.Config memory cfg = cutover.loadConfig(address(0));
            cutover.writeSnapshot(cutover.stateSnapshot(cfg, cutover.cutoverTargets(cfg)), SNAPSHOT_PATH);
            cutover.recordHandoverPins(cfg);
        }
        _warpPastAdminDelay();

        new AcceptMultisigOwnership().run();
        // R2-2: once all transfers are accepted, re-running recordHandoverPins reverts and preserves existing pins
        {
            CutoverBase.Config memory cfg = cutover.loadConfig(address(0));
            vm.expectRevert(bytes("no pending handovers"));
            cutover.recordHandoverPins(cfg);
            assertGt(cutover.readHandoverPins(pinsPath).length, 0, "existing pins overwritten");
        }
        vm.removeFile(pinsPath);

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

    /// @notice R2-1 / R2-2 / I-17: recordHandoverPins requires exact per-target recipient (main vs oracle),
    ///         omits targets already accepted by their exact recipient, and rejects wrong-multisig ownership.
    ///         Constructs an explicit in-memory Config (zero vm.setEnv and empty snapshot/pins paths so
    ///         no files are written) so parallel Forge runs never collide.
    function test_R2_recordHandoverPins_enforcesExactRecipientAndPartialAccept() public {
        address deployer = DEFAULT_SENDER;
        _handOver(admin, deployer);
        CutoverBase.Config memory cfg = _buildExplicitConfig(mainMs, oracleMs, deployer);

        MultisigKeyCutover cutover = new MultisigKeyCutover();
        cutover.executeNominate(cfg);
        vm.prank(makeAddr("oracleAnchorPublisher"));
        cuOracle.acceptAnchorPublisher();
        cutover.execute(cfg);

        // Accept one oracle target early; remaining pending targets still pin cleanly
        vm.prank(oracleMs);
        cuOracle.acceptOwnership();
        CutoverBase.HandoverPin[] memory pins = cutover.recordHandoverPins(cfg);
        assertGt(pins.length, 0, "expected remaining pending pins");
        for (uint256 i = 0; i < pins.length; i++) {
            assertTrue(pins[i].target != address(cuOracle), "already-accepted target should be omitted");
        }

        // Swapping mainAdmin and oracleAdmin in config must fail (ClearingHouse pending to mainMs, not oracleMs)
        CutoverBase.Config memory swapped = _buildExplicitConfig(oracleMs, mainMs, deployer);
        vm.expectRevert(bytes("ownable handover not pending"));
        cutover.recordHandoverPins(swapped);

        // Even after ClearingHouse is accepted by mainMs (no pending transfer), wrong expected mainAdmin must fail
        vm.prank(mainMs);
        clearingHouse.acceptOwnership();
        vm.expectRevert(bytes("ownable handover nonce zero"));
        cutover.recordHandoverPins(swapped);
    }

    function _buildExplicitConfig(address main, address oracleAdmin, address oldAdmin)
        internal
        returns (CutoverBase.Config memory c)
    {
        c.oldAdmin = oldAdmin;
        c.mainAdmin = main;
        c.oracleAdmin = oracleAdmin;
        c.anchorPublisher = makeAddr("oracleAnchorPublisher");
        c.riskParamAdmin = main;
        c.pauseGuardian = makeAddr("pauseMultisig");
        c.treasury = makeAddr("treasuryMultisig");
        c.oraclePublisher = makeAddr("publisher");
        c.oldOraclePublisher = makeAddr("legacyPublisher");
        c.newLiquidator = liquidator;
        c.clearingHouse = address(clearingHouse);
        c.vault = address(vault);
        c.registry = address(marketRegistry);
        c.feeRouter = address(feeRouter);
        c.insuranceFund = address(insuranceFund);
        c.cuOracle = address(cuOracle);
        c.collateralOracle = address(collateralOracle);
        c.transferCollateralOracle = true;
        c.acceptMain = true;
        c.acceptOracles = true;
        c.listedMarketIds = new bytes32[](1);
        c.listedMarketIds[0] = ETH_PERP;
        // Leave snapshotPath and handoverPinsPath empty so execute()/recordHandoverPins() skip disk I/O
        // entirely, avoiding any file collision even across concurrent Forge processes.
        c.snapshotPath = "";
        c.handoverPinsPath = "";

        bytes32 slot = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
        address chImpl = address(uint160(uint256(vm.load(address(clearingHouse), slot))));
        address vImpl = address(uint160(uint256(vm.load(address(vamm), slot))));
        (address logic, address funding, address liquidation) = clearingHouse.modules();
        address views = ClearingHouseLogic(logic).viewsModule();
        c.pins.chImpl = chImpl;
        c.pins.chImplCodehash = chImpl.codehash;
        c.pins.vammImpls = new address[](1);
        c.pins.vammImpls[0] = vImpl;
        c.pins.vammImplCodehashes = new bytes32[](1);
        c.pins.vammImplCodehashes[0] = vImpl.codehash;
        c.pins.logic = logic;
        c.pins.logicCodehash = logic.codehash;
        c.pins.funding = funding;
        c.pins.fundingCodehash = funding.codehash;
        c.pins.liquidation = liquidation;
        c.pins.liquidationCodehash = liquidation.codehash;
        c.pins.views = views;
        c.pins.viewsCodehash = views.codehash;
    }
}
