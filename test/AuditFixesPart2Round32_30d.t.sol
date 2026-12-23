// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {CutoverFixture} from "./utils/CutoverFixture.sol";
import {CutoverBase} from "../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";
import {AcceptMultisigOwnership} from "../script/AcceptMultisigOwnership.s.sol";
import {VerifyProtocolKeyState} from "../script/VerifyProtocolKeyState.s.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {vAMM} from "../src/vAMM.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {HandoverOwnable} from "../src/Libraries/HandoverOwnable.sol";
import {MultiAssetOracle} from "../src/Oracle/MultiAssetOracle.sol";
import {MultiAssetOracleAdapter} from "../src/Oracle/MultiAssetOracleAdapter.sol";

/// @dev An owned index wrapper: answers owner() (and freezes like every handed-over contract) and
///      forwards price, source and history to a MultiAssetOracleAdapter. The registry binds the market
///      to the adapter's MultiAssetOracle (indexSource). Its owner can make indexSource() revert, or
///      name another publisher, to model an index whose publisher cannot be resolved.
contract OwnedIndexWrapper30 is HandoverOwnable {
    MultiAssetOracleAdapter public immutable inner;
    address public sourceOverride;

    constructor(MultiAssetOracleAdapter inner_) Ownable(msg.sender) {
        inner = inner_;
    }

    function setSourceOverride(address s) external onlyActiveOwner {
        sourceOverride = s;
    }

    function getPrice() external view returns (uint256) {
        return inner.getPrice();
    }

    function getPrice(string memory) external view returns (uint256) {
        return inner.getPrice();
    }

    function indexSource() external view returns (address, bytes32) {
        address o = sourceOverride;
        require(o != address(1), "source unavailable");
        (address p, bytes32 a) = inner.indexSource();
        return (o == address(0) ? p : o, a);
    }

    function priceUpdateCount() external view returns (uint256) {
        return inner.priceUpdateCount();
    }

    function priceUpdateAt(uint256 i) external view returns (uint256, uint256, uint256) {
        return inner.priceUpdateAt(i);
    }
}

/// @dev Funding module that forwards to the genuine one, except that sweepFees from `attacker` pulls
///      the named account's whole vault balance to the attacker
contract BackdooredFunding30d {
    address internal immutable real;
    address internal immutable attacker;

    constructor(address real_, address attacker_) {
        real = real_;
        attacker = attacker_;
    }

    fallback() external {
        if (msg.sig == bytes4(keccak256("sweepFees(address,address)")) && msg.sender == attacker) {
            (address victim, address token) = abi.decode(msg.data[4:], (address, address));
            address v = ClearingHouse(address(this)).vault();
            ICollateralVault(v).withdrawFor(victim, token, ICollateralVault(v).balanceOf(victim, token), attacker);
            return;
        }
        address r = real;
        assembly {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), r, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch ok
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }
}

/// @dev Exposes the acceptance script's post-acceptance checks
contract AcceptProbe30d is AcceptMultisigOwnership {
    function mainLeversLive(Config memory c) external view {
        _requireMainLeversLive(c, cutoverTargets(c));
    }
}

/// @notice Finding 30, final round: the cutover scripts resolve every contract that controls an index
///         (not only the first owned one), the multisig's levers are live once it accepts a transfer
///         that was taken back and restarted to it, no incoming key may be a retiring key, and the
///         implementations are pinned to an independently verified build.
contract AuditFixesPart2Round32_30dTest is CutoverFixture {
    bytes4 internal constant PENDING = bytes4(keccak256("OwnershipHandoverPending()"));
    bytes4 internal constant ADMIN_PENDING = bytes4(keccak256("AdminHandoverPending()"));
    bytes4 internal constant NOT_PUBLISHER = bytes4(keccak256("NotPublisher()"));

    MultisigKeyCutover internal cutover;
    VerifyProtocolKeyState internal verifier;

    function setUp() public override {
        super.setUp();
        cutover = new MultisigKeyCutover();
        verifier = new VerifyProtocolKeyState();
        _handAllToDeployer();
    }

    // ------------------------------------------------------------------------------------------
    // Item 1: an owned wrapper does not hide the publisher the registry binds the market to
    // ------------------------------------------------------------------------------------------

    function _addWrappedMarket() internal returns (MultiAssetOracle m, OwnedIndexWrapper30 w, vAMM v6) {
        bytes32 asset = keccak256("X");
        vm.startPrank(deployer);
        m = new MultiAssetOracle(); // owner and publisher: the retiring key
        m.registerAsset(asset, 4e18);
        m.setMarketRegistry(address(marketRegistry));
        w = new OwnedIndexWrapper30(new MultiAssetOracleAdapter(address(m), asset, 0));
        v6 = _addMarket(keccak256("X-PERP"), address(w), 4e18, address(feeRouter), address(insuranceFund));
        vm.stopPrank();
        _pinCurrentBuild(); // the new market's vAMM implementation is part of the audited build
    }

    function _contains(address[] memory list, address a) internal pure returns (bool) {
        for (uint256 i = 0; i < list.length; i++) {
            if (list[i] == a) return true;
        }
        return false;
    }

    /// @notice The owned wrapper and the MultiAssetOracle behind it are both handed over, the
    ///         MultiAssetOracle publishes through ORACLE_PUBLISHER, the verifier fails while it is not
    ///         accepted, and after the handover the retiring key cannot move the index.
    function test_Finding30_ownedWrapperDoesNotHideTheIndexPublisher() public {
        (MultiAssetOracle m, OwnedIndexWrapper30 w, vAMM v6) = _addWrappedMarket();

        CutoverBase.Targets memory t = cutover.cutoverTargets(_config());
        assertTrue(_contains(t.oracles, address(w)), "owned wrapper found");
        assertTrue(_contains(t.oracles, address(m)), "bound publisher found behind the wrapper");
        (address[] memory owned, address pub) =
            cutover.indexControllers(address(marketRegistry), address(v6), address(w), new address[](0));
        assertEq(pub, address(m), "the publisher the registry binds");
        assertEq(owned.length, 2);

        _keep(cutover.execute(_config()));
        assertEq(m.publisher(), publisher, "ORACLE_PUBLISHER publishes the real index");
        assertEq(m.pendingOwner(), oracleMs, "real index oracle handed over");
        assertEq(w.pendingOwner(), oracleMs, "wrapper handed over");
        // in the window the retiring key can no longer publish
        vm.prank(deployer);
        vm.expectRevert(NOT_PUBLISHER);
        m.updatePrice(keccak256("X"), 1e30, block.timestamp);

        _multisigsAcceptByHand();
        vm.prank(mainMs);
        v6.acceptOwnership();
        vm.prank(oracleMs);
        w.acceptOwnership();
        // the real index oracle is not accepted yet: the verifier names it
        vm.expectRevert(bytes("Index oracle owner != oracle admin"));
        verifier.execute(_config());

        vm.prank(oracleMs);
        m.acceptOwnership();
        verifier.execute(_config());

        vm.prank(deployer);
        vm.expectRevert(NOT_PUBLISHER);
        m.updatePrice(keccak256("X"), 1e30, block.timestamp);
        vm.prank(publisher);
        m.updatePrice(keccak256("X"), 5e18, block.timestamp);
        assertEq(w.getPrice(), 5e18, "ORACLE_PUBLISHER moves the index");
    }

    /// @notice An index whose publisher cannot be resolved, or whose publisher is not the one the
    ///         registry binds the market to, stops the scripts.
    function test_Finding30_unresolvableIndexPublisherFailsClosed() public {
        (,OwnedIndexWrapper30 w,) = _addWrappedMarket();

        vm.prank(deployer);
        w.setSourceOverride(address(1));
        vm.expectRevert(bytes("index publisher cannot be resolved: index has no indexSource()"));
        cutover.cutoverTargets(_config());
        vm.expectRevert(bytes("index publisher cannot be resolved: index has no indexSource()"));
        cutover.execute(_config());

        vm.prank(deployer);
        w.setSourceOverride(address(multiOracle)); // a publisher the registry does not bind this market to
        vm.expectRevert(bytes("registry does not bind the market to its index's publisher"));
        cutover.cutoverTargets(_config());
    }

    // ------------------------------------------------------------------------------------------
    // Item 2: a cancelled transfer restarted to the same new owner leaves nothing frozen once it
    // accepts; restarting it to another address does not reopen anything
    // ------------------------------------------------------------------------------------------

    /// @notice The retiring key cancels and restarts the ClearingHouse transfer and the registry
    ///         default admin transfer to the same multisig. Once the multisig accepts, its levers are
    ///         live at once and the acceptance's and verifier's checks pass.
    function test_Finding30_cancelAndRestartToSameMultisigLeavesNothingFrozen() public {
        _keep(cutover.execute(_config()));
        vm.warp(block.timestamp + 6 days);
        vm.startPrank(deployer);
        clearingHouse.transferOwnership(address(0)); // cancel: cooldown to t0 + 7d
        clearingHouse.transferOwnership(mainMs); // restart
        clearingHouse.transferOwnership(deployer); // a transfer to itself is the cancel path too
        clearingHouse.transferOwnership(mainMs);
        feeRouter.transferOwnership(address(0)); // a HandoverOwnable contract the same way
        feeRouter.transferOwnership(mainMs);
        marketRegistry.cancelDefaultAdminTransfer();
        marketRegistry.beginDefaultAdminTransfer(mainMs);
        vm.stopPrank();
        assertGt(clearingHouse.handoverCooldownUntil(), block.timestamp, "cooldown running before acceptance");
        assertEq(clearingHouse.handoverCancelledTo(), mainMs);
        assertGt(marketRegistry.adminHandoverCooldownUntil(), block.timestamp);
        // the outgoing key's levers stay frozen meanwhile
        vm.prank(deployer);
        vm.expectRevert(PENDING);
        clearingHouse.setWhitelistedLiquidator(deployer, true);

        _now = block.timestamp;
        _multisigsAcceptByHand();
        assertEq(clearingHouse.handoverCooldownUntil(), 0, "acceptance by the cancelled transfer's owner ends the cooldown");
        assertEq(marketRegistry.adminHandoverCooldownUntil(), 0);
        assertEq(feeRouter.handoverCooldownUntil(), 0);
        new AcceptProbe30d().mainLeversLive(_config());
        verifier.execute(_config());

        address impl = address(new ClearingHouse(address(new ClearingHouseLogic()), address(new ClearingHouseFunding())));
        vm.startPrank(mainMs);
        clearingHouse.setWhitelistedLiquidator(makeAddr("backupKeeper"), true);
        clearingHouse.upgradeToAndCall(impl, "");
        marketRegistry.grantRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), makeAddr("backupGuardian"));
        vm.stopPrank();
    }

    /// @notice A cancel followed by a transfer to another address the retiring key controls reopens
    ///         nothing: that address stays frozen until the cooldown ends. Cancelling transfers to two
    ///         different addresses keeps the cooldown even for the multisig, and the acceptance's and
    ///         verifier's checks then refuse to report the cutover complete.
    function test_Finding30_cancelAndRedirectKeepsTheCooldown() public {
        _keep(cutover.execute(_config()));
        address alt = makeAddr("retiringKeyAlt");

        // ClearingHouse: cancel, hand to alt, alt accepts and is still frozen
        vm.startPrank(deployer);
        clearingHouse.transferOwnership(address(0));
        clearingHouse.transferOwnership(alt);
        vm.stopPrank();
        vm.startPrank(alt);
        clearingHouse.acceptOwnership();
        vm.expectRevert(PENDING);
        clearingHouse.setWhitelistedLiquidator(alt, true);
        vm.stopPrank();
        assertGt(clearingHouse.handoverCooldownUntil(), block.timestamp);

        // Registry: cancel, begin to alt, alt accepts after the delay and is still frozen
        vm.startPrank(deployer);
        marketRegistry.cancelDefaultAdminTransfer();
        marketRegistry.beginDefaultAdminTransfer(alt);
        vm.stopPrank();
        vm.warp(block.timestamp + marketRegistry.INITIAL_DEFAULT_ADMIN_DELAY() + 1);
        bytes32 guardianRole = marketRegistry.PAUSE_GUARDIAN_ROLE();
        vm.startPrank(alt);
        marketRegistry.acceptDefaultAdminTransfer();
        vm.expectRevert(ADMIN_PENDING);
        marketRegistry.grantRole(guardianRole, alt);
        vm.stopPrank();

        // vAMM: transfers to the multisig and to alt both cancelled, then restarted to the multisig
        vm.startPrank(deployer);
        vamm.transferOwnership(address(0));
        vamm.transferOwnership(alt);
        vamm.transferOwnership(address(0));
        vamm.transferOwnership(mainMs);
        vm.stopPrank();
        vm.prank(mainMs);
        vamm.acceptOwnership();
        uint256 until = vamm.handoverCooldownUntil();
        assertGt(until, block.timestamp, "mixed cancels keep the cooldown");
        vm.prank(mainMs);
        vm.expectRevert(PENDING);
        vamm.setMinReserves(0, 0);
    }

    /// @notice The acceptance and the verifier report a cooldown left after acceptance by name.
    function test_Finding30_leftoverCooldownIsReported() public {
        _keep(cutover.execute(_config()));
        vm.startPrank(deployer);
        vamm.transferOwnership(address(0));
        vamm.transferOwnership(makeAddr("typo"));
        vamm.transferOwnership(address(0));
        vamm.transferOwnership(mainMs);
        vm.stopPrank();
        _multisigsAcceptByHand();
        string memory err =
            string.concat("vAMM: owner levers frozen by a cancelled transfer until ", vm.toString(vamm.handoverCooldownUntil()));
        AcceptProbe30d probe = new AcceptProbe30d();
        vm.expectRevert(bytes(err));
        probe.mainLeversLive(_config());
        vm.expectRevert(bytes(err));
        verifier.execute(_config());

        vm.warp(vamm.handoverCooldownUntil());
        probe.mainLeversLive(_config());
        verifier.execute(_config());
    }

    // ------------------------------------------------------------------------------------------
    // Item 3: no incoming key may be a retiring key
    // ------------------------------------------------------------------------------------------

    /// @dev Incoming key number `k` set to the retiring key `bad` fails requireFreshKeys with `err`
    function _requireRetiredKeyRefused(uint256 k, address bad, address oldPub, address oldKeeper, string memory err)
        internal
    {
        CutoverBase.Config memory c = _config();
        c.oldOraclePublishers = new address[](1);
        c.oldOraclePublishers[0] = oldPub;
        c.oldLiquidators = new address[](1);
        c.oldLiquidators[0] = oldKeeper;
        cutover.requireFreshKeys(c);
        if (k == 0) c.mainAdmin = bad;
        if (k == 1) c.oracleAdmin = bad;
        if (k == 2) c.riskParamAdmin = bad;
        if (k == 3) c.pauseGuardian = bad;
        if (k == 4) c.treasury = bad;
        if (k == 5) c.oraclePublisher = bad;
        if (k == 6) c.newLiquidator = bad;
        if (k == 7) c.allowlistManager = bad;
        if (k == 8) c.anchorPublisher = bad;
        vm.expectRevert(bytes(err));
        cutover.requireFreshKeys(c);
    }

    function test_Finding30_retiringKeyCannotBeAnIncomingKey() public {
        string memory suffix = " is a retiring key (OLD_ADMIN, OLD_ORACLE_PUBLISHER(S) or OLD_LIQUIDATOR(S))";
        CutoverBase.Config memory c = _config();
        c.oraclePublisher = deployer;
        vm.expectRevert(bytes(string.concat("ORACLE_PUBLISHER", suffix)));
        cutover.execute(c);
        c = _config();
        c.newLiquidator = deployer;
        vm.expectRevert(bytes(string.concat("NEW_LIQUIDATOR", suffix)));
        cutover.execute(c);

        // every incoming key, against OLD_ADMIN and the old publisher / liquidator rosters
        address oldPub = makeAddr("oldPublisher");
        address oldKeeper = makeAddr("oldKeeper");
        string[9] memory names = [
            "MAIN_ADMIN_MULTISIG",
            "ORACLE_ADMIN_MULTISIG",
            "RISK_PARAM_MULTISIG",
            "PAUSE_GUARDIAN_MULTISIG",
            "TREASURY_MULTISIG",
            "ORACLE_PUBLISHER",
            "NEW_LIQUIDATOR",
            "ALLOWLIST_MANAGER",
            "ORACLE_ANCHOR_PUBLISHER"
        ];
        address[3] memory retired = [deployer, oldPub, oldKeeper];
        for (uint256 k = 0; k < 9; k++) {
            for (uint256 r = 0; r < 3; r++) {
                _requireRetiredKeyRefused(k, retired[r], oldPub, oldKeeper, string.concat(names[k], suffix));
            }
        }

        // a proper cutover, then the acceptance and verifier refuse a retiring key as an incoming key
        _keep(cutover.execute(_config()));
        _multisigsAcceptByHand();
        c = _config();
        c.oraclePublisher = deployer;
        vm.expectRevert(bytes(string.concat("ORACLE_PUBLISHER", suffix)));
        verifier.execute(c);
        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        vm.expectRevert(bytes(string.concat("ORACLE_PUBLISHER", suffix)));
        accept.execute(c);
        c = _config();
        c.newLiquidator = deployer;
        vm.expectRevert(bytes(string.concat("NEW_LIQUIDATOR", suffix)));
        verifier.execute(c);
        verifier.execute(_config());

        // and the retiring key keeps nothing: no index publishing, no CuOracle role, no liquidation
        vm.startPrank(deployer);
        vm.expectRevert(NOT_PUBLISHER);
        multiOracle.updatePrice(H100_ASSET, 1, block.timestamp);
        vm.expectRevert();
        updatableOracle.updatePrice(1, block.timestamp);
        vm.stopPrank();
        assertFalse(cuOracle.allowedRoles(deployer), "retiring key no CuOracle publisher");
        assertFalse(cuOracle2.allowedRoles(deployer), "retiring key no CuOracle publisher");
        assertFalse(clearingHouse.whitelistedLiquidators(deployer), "retiring key no liquidator");
    }

    // ------------------------------------------------------------------------------------------
    // Item 4: implementations pinned to an independently verified build
    // ------------------------------------------------------------------------------------------

    /// @notice A backdoored ClearingHouse implementation installed just before the cutover no longer
    ///         becomes the reference: the cutover, the acceptance and the verifier refuse it.
    function test_Finding30_backdoorInstalledBeforeCutoverRefused() public {
        fundAndDeposit(alice, 10_000 * USDC_UNIT);
        vm.startPrank(deployer);
        ClearingHouse evilImpl = new ClearingHouse(
            address(new ClearingHouseLogic()),
            address(new BackdooredFunding30d(address(new ClearingHouseFunding()), deployer))
        );
        clearingHouse.upgradeToAndCall(address(evilImpl), "");
        vm.stopPrank();

        vm.expectRevert(bytes("ClearingHouse implementation != EXPECT_CH_IMPL"));
        cutover.execute(_config());
        vm.expectRevert(bytes("ClearingHouse implementation != EXPECT_CH_IMPL"));
        verifier.execute(_config());

        // even with the implementation pin moved to it, its modules are not the audited ones
        CutoverBase.Config memory c = _config();
        c.pins.chImpl = address(evilImpl);
        c.pins.chImplCodehash = address(evilImpl).codehash;
        vm.expectRevert(bytes("ClearingHouse logic module != EXPECT_CH_LOGIC"));
        cutover.execute(c);
    }

    /// @notice Every pin is required, and each is compared by address and by code hash.
    function test_Finding30_implementationPinsRequired() public {
        CutoverBase.Config memory c = _config();
        CutoverBase.Config memory base = _config();

        c.pins.chImpl = address(0);
        vm.expectRevert(bytes("EXPECT_CH_IMPL and EXPECT_CH_IMPL_CODEHASH must be set to the audited build"));
        cutover.execute(c);
        c = _config();
        c.pins.chImplCodehash = keccak256("other build");
        vm.expectRevert(bytes("ClearingHouse implementation code hash != EXPECT_CH_IMPL_CODEHASH"));
        cutover.execute(c);
        c = _config();
        c.pins.logicCodehash = bytes32(0);
        vm.expectRevert(bytes("EXPECT_CH_LOGIC and EXPECT_CH_LOGIC_CODEHASH must be set to the audited build"));
        cutover.execute(c);
        c = _config();
        c.pins.liquidation = address(0xBEEF);
        vm.expectRevert(bytes("ClearingHouse liquidation module != EXPECT_CH_LIQUIDATION"));
        cutover.execute(c);
        c = _config();
        c.pins.viewsCodehash = keccak256("other build");
        vm.expectRevert(bytes("ClearingHouse views module code hash != EXPECT_CH_VIEWS_CODEHASH"));
        cutover.execute(c);
        c = _config();
        c.pins.vammImpls = new address[](0);
        c.pins.vammImplCodehashes = new bytes32[](0);
        vm.expectRevert(bytes("EXPECT_VAMM_IMPL and EXPECT_VAMM_IMPL_CODEHASH must list the audited vAMM implementations pairwise"));
        cutover.execute(c);
        c = _config();
        c.pins.vammImplCodehashes[2] = keccak256("other build");
        vm.expectRevert(bytes("vAMM implementation code hash != EXPECT_VAMM_IMPL_CODEHASH"));
        cutover.execute(c);

        // the acceptance and the verifier refuse to run without the pins too
        _keep(cutover.execute(base));
        _multisigsAcceptByHand();
        c = _config();
        c.pins.funding = address(0);
        vm.expectRevert(bytes("EXPECT_CH_FUNDING and EXPECT_CH_FUNDING_CODEHASH must be set to the audited build"));
        verifier.execute(c);
        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        vm.expectRevert(bytes("EXPECT_CH_FUNDING and EXPECT_CH_FUNDING_CODEHASH must be set to the audited build"));
        accept.execute(c);
        verifier.execute(_config());
    }

    // ------------------------------------------------------------------------------------------
    // Finding 87: CU_ORACLE may be the zero address, and the verifier then runs from the CuOracles
    // the markets read
    // ------------------------------------------------------------------------------------------

    /// @notice With CU_ORACLE zero, the cutover, the acceptance checks and the verifier all run; the
    ///         verifier reports and checks every CuOracle found behind the markets' indexes.
    function test_Finding87_verifierRunsWithCuOracleZero() public {
        CutoverBase.Config memory c = _config();
        c.cuOracle = address(0);
        _keep(cutover.execute(c));
        _multisigsAcceptByHand();

        CutoverBase.Config memory v = _config();
        v.cuOracle = address(0);
        verifier.execute(v);
        CutoverBase.Targets memory t = cutover.cutoverTargets(v);
        assertEq(t.cuOracles.length, 2, "both CuOracles the markets read are still checked");

        // a CuOracle found that way is still held to the publisher check
        vm.prank(oracleMs);
        cuOracle2.grantRole(legacyPub);
        vm.expectRevert(bytes("CuOracle: retired publisher still authorized"));
        verifier.execute(v);
    }
}
