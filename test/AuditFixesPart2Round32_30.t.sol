// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {CutoverFixture, IOwnable2StepT} from "./utils/CutoverFixture.sol";
import {CutoverBase} from "../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";
import {AcceptMultisigOwnership} from "../script/AcceptMultisigOwnership.s.sol";
import {VerifyProtocolKeyState} from "../script/VerifyProtocolKeyState.s.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";
import {vAMM} from "../src/vAMM.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {BaseTest} from "./BaseTest.sol";
import {MultiAssetOracle} from "../src/Oracle/MultiAssetOracle.sol";
import {MultiAssetOracleAdapter} from "../src/Oracle/MultiAssetOracleAdapter.sol";
import {UpdatableETHOracle} from "../src/Oracle/UpdatableETHOracle.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";

/// @dev A funding module wrapper that forwards to the genuine module, except that sweepFees from
///      `attacker` withdraws the named account's whole vault balance to the attacker
contract BackdooredFunding30 {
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

contract MockFeed30 {
    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, 1e8, block.timestamp, block.timestamp, 1);
    }
}

/// @notice Finding 30: the key cutover, acceptance and verification scripts find every contract the
/// registry's markets depend on (each market's vAMM, fee router, insurance fund and the owned oracle
/// behind its index) from the registry itself, hand all of them over and check all of them.
contract AuditFixesPart2Round32_30Test is CutoverFixture {
    MultisigKeyCutover internal cutover;
    VerifyProtocolKeyState internal verifier;

    function setUp() public override {
        super.setUp();
        cutover = new MultisigKeyCutover();
        verifier = new VerifyProtocolKeyState();
        _handAllToDeployer();
    }

    function test_Finding30_targetsCoverEveryMarketDependency() public view {
        CutoverBase.Targets memory t = cutover.cutoverTargets(_config());
        assertEq(t.marketIds.length, 5, "every registered market");
        assertEq(t.vamms.length, 5);
        assertEq(t.routers.length, 2, "env router plus the market's own router");
        assertEq(t.routers[1], address(feeRouter2));
        assertEq(t.funds.length, 2, "env fund plus the market's own fund");
        assertEq(t.funds[1], address(insuranceFund2));
        assertEq(t.oracles.length, 2, "MultiAssetOracle behind the adapter and the UpdatableETHOracle");
        assertEq(t.oracles[0], address(multiOracle));
        assertEq(t.oracles[1], address(updatableOracle));
        assertEq(t.cuOracles.length, 2, "CU_ORACLE plus the CuOracle behind a market's adapter");
        assertEq(t.cuOracles[1], address(cuOracle2));
    }

    /// @notice Cutover, acceptance by the multisigs and verification over the whole set; before the
    ///         fix the market's own router and fund, the MultiAssetOracle, the UpdatableETHOracle and
    ///         the second CuOracle stayed with the deployer key while the verifier passed.
    function test_Finding30_cutoverHandsOverEveryMarketDependency() public {
        _keep(cutover.execute(_config()));

        address[] memory main = _mainOwnables();
        for (uint256 i = 0; i < main.length; i++) {
            assertEq(IOwnable2StepT(main[i]).pendingOwner(), mainMs, "main contract not pending to main multisig");
        }
        address[] memory oracles = _oracleOwnables();
        for (uint256 i = 0; i < oracles.length; i++) {
            assertEq(IOwnable2StepT(oracles[i]).pendingOwner(), oracleMs, "oracle not pending to oracle multisig");
        }
        assertEq(feeRouter2.treasuryAdmin(), treasuryMs, "market router treasury admin");
        assertTrue(cuOracle2.allowedRoles(publisher), "second CuOracle publisher");

        // Pending is not done
        vm.expectRevert(bytes("vAMM not owned by main admin"));
        verifier.execute(_config());

        _multisigsAcceptByHand();
        verifier.execute(_config());

        // The retiring key can no longer move any index or take any market's reserve
        vm.startPrank(deployer);
        vm.expectRevert();
        multiOracle.updatePrice(H100_ASSET, 1, block.timestamp);
        vm.expectRevert();
        updatableOracle.updatePrice(1, block.timestamp);
        vm.expectRevert();
        insuranceFund2.setAuthorized(deployer, true);
        vm.expectRevert();
        feeRouter2.setSplits(0, 0);
        vm.expectRevert();
        cuOracle2.grantRole(deployer);
        vm.stopPrank();
    }

    /// @notice A dependency left with the deployer fails the verifier by name.
    function test_Finding30_verifierFailsOnEachMissedDependency() public {
        _keep(cutover.execute(_config()));
        _multisigsAcceptByHand();

        vm.prank(oracleMs);
        multiOracle.transferOwnership(deployer);
        vm.prank(deployer);
        multiOracle.acceptOwnership();
        vm.expectRevert(bytes("Index oracle owner != oracle admin"));
        verifier.execute(_config());
        vm.prank(deployer);
        multiOracle.transferOwnership(oracleMs);
        vm.prank(oracleMs);
        multiOracle.acceptOwnership();

        vm.prank(mainMs);
        insuranceFund2.transferOwnership(deployer);
        vm.prank(deployer);
        insuranceFund2.acceptOwnership();
        vm.expectRevert(bytes("InsuranceFund owner != main admin"));
        verifier.execute(_config());
    }

    /// @notice The acceptance script accepts the whole discovered set. The script signer plays the
    ///         multisig here, with everything pending to it.
    function test_Finding30_acceptanceAcceptsEveryMarketDependency() public {
        _keep(cutover.execute(_config()));
        CutoverBase.Config memory c = _config();
        c.oldAdmin = mainMs;
        c.mainAdmin = deployer;
        c.oracleAdmin = deployer;
        c.oldOraclePublisher = mainMs;
        // mainMs is the retiring key here, so it cannot stay the risk multisig either
        c.riskParamAdmin = deployer;
        _multisigsAcceptByHand();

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
        c.snapshot = cutover.stateSnapshot(c, cutover.cutoverTargets(c));
        _warpPastAdminDelay();

        new AcceptMultisigOwnership().execute(c);
        for (uint256 i = 0; i < main.length; i++) assertEq(IOwnable2StepT(main[i]).owner(), deployer);
        for (uint256 i = 0; i < oracles.length; i++) assertEq(IOwnable2StepT(oracles[i]).owner(), deployer);
        assertFalse(marketRegistry.hasRole(marketRegistry.MARKET_ADMIN_ROLE(), mainMs), "old market admin kept");
    }

    /// @notice An index oracle the scripts cannot attribute fails closed unless the operator lists it.
    function test_Finding30_unknownOwnerlessIndexFailsClosed() public {
        CutoverBase.Config memory c = _config();
        c.ownerlessOracles = new address[](0);
        vm.expectRevert(bytes("index oracle has no owner and no known underlying oracle: list it in OWNERLESS_ORACLES"));
        cutover.cutoverTargets(c);
    }

    /// @notice A runbook MARKET_IDS list that misses a market is refused.
    function test_Finding30_incompleteMarketListRefused() public {
        bytes32[] memory listed = new bytes32[](1);
        listed[0] = ETH_PERP;
        vm.expectRevert(bytes("MARKET_IDS does not match the registry's markets"));
        cutover.registryMarketIds(address(marketRegistry), listed);
    }

    // ------------------------------------------------------------------------------------------
    // Follow-up: every owner lever of every Ownable contract freezes during the handover window, and
    // the acceptance and the verifier compare the deployed state against the cutover's snapshot.
    // ------------------------------------------------------------------------------------------

    bytes4 internal constant PENDING = bytes4(keccak256("OwnershipHandoverPending()"));
    bytes4 internal constant NOT_CANCELLABLE = bytes4(keccak256("HandoverNotCancellable()"));

    /// @notice In the window the retiring key could upgrade the ClearingHouse to an implementation
    ///         with a backdoored funding module that survived the acceptance and drained any account.
    ///         The upgrade now reverts, the transfer cannot be cancelled to reopen it, and once the
    ///         multisig accepts the upgrade lever is its own.
    function test_Finding30_windowUpgradeRefused() public {
        fundAndDeposit(alice, 10_000 * USDC_UNIT);
        _keep(cutover.execute(_config()));

        vm.startPrank(deployer);
        ClearingHouse evilImpl = new ClearingHouse(
            address(new ClearingHouseLogic()),
            address(new BackdooredFunding30(address(new ClearingHouseFunding()), deployer))
        );
        vm.expectRevert(PENDING);
        clearingHouse.upgradeToAndCall(address(evilImpl), "");
        address vammImpl = address(new vAMM());
        vm.expectRevert(PENDING);
        vamm.upgradeToAndCall(vammImpl, "");
        vm.expectRevert(PENDING);
        vamm2.upgradeToAndCall(vammImpl, "");
        // redirecting the transfer is refused for a week
        vm.expectRevert(NOT_CANCELLABLE);
        clearingHouse.transferOwnership(makeAddr("elsewhere"));
        vm.expectRevert(NOT_CANCELLABLE);
        vamm.transferOwnership(makeAddr("elsewhere"));
        vm.stopPrank();

        _multisigsAcceptByHand();
        verifier.execute(_config());

        // the genuine implementation runs: sweepFees from the old key moves nothing of alice's
        vm.prank(deployer);
        clearingHouse.sweepFees(alice, address(usdc));
        assertEq(vault.balanceOf(alice, address(usdc)), 10_000 * USDC_UNIT);

        // the new owner can upgrade
        vm.prank(mainMs);
        clearingHouse.upgradeToAndCall(address(evilImpl), "");
        assertEq(cutover.implementationOf(address(clearingHouse)), address(evilImpl));
    }

    /// @notice Taking the transfer back in the window does not reopen the upgrade lever: it stays frozen
    ///         until a week after the start, even for an address the retiring key hands the proxy to
    ///         instead, and the acceptance and the verifier stop.
    function test_Finding30_cancelInTheWindowKeepsUpgradesFrozen() public {
        _keep(cutover.execute(_config()));
        uint256 t0 = block.timestamp;
        address alt = makeAddr("retiringKeyAlt");
        address impl = address(new ClearingHouse(address(new ClearingHouseLogic()), address(new ClearingHouseFunding())));

        vm.startPrank(deployer);
        clearingHouse.transferOwnership(address(0));
        assertEq(clearingHouse.pendingOwner(), address(0));
        vm.expectRevert(PENDING);
        clearingHouse.upgradeToAndCall(impl, "");
        vm.expectRevert(PENDING);
        clearingHouse.setWhitelistedLiquidator(deployer, true);
        clearingHouse.transferOwnership(alt);
        vm.stopPrank();
        vm.startPrank(alt);
        clearingHouse.acceptOwnership();
        vm.expectRevert(PENDING);
        clearingHouse.upgradeToAndCall(impl, "");
        vm.stopPrank();

        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        CutoverBase.Config memory c = _config();
        vm.expectRevert(bytes("ClearingHouse: no handover pending"));
        accept.execute(c);

        vm.warp(t0 + 7 days);
        vm.prank(alt);
        clearingHouse.upgradeToAndCall(impl, "");
    }

    /// @notice Every ClearingHouse admin setter and every vAMM owner function reverts in the window.
    function test_Finding30_windowClearingHouseAndVammLeversRefused() public {
        _keep(cutover.execute(_config()));
        vm.startPrank(deployer);
        vm.expectRevert(PENDING);
        clearingHouse.setRiskParams(ETH_PERP, 1000, 500, 200, 1e18, 0, 0);
        vm.expectRevert(PENDING);
        clearingHouse.setOpenInterestCaps(ETH_PERP, 1, 1);
        vm.expectRevert(PENDING);
        clearingHouse.setLiquidationPriceBand(ETH_PERP, 200);
        vm.expectRevert(PENDING);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 100);
        vm.expectRevert(PENDING);
        clearingHouse.setWhitelistedLiquidator(deployer, true);
        vm.expectRevert(PENDING);
        clearingHouse.setAllowlistManager(deployer);
        vm.expectRevert(PENDING);
        clearingHouse.setAllowlistEnforced(true);
        vm.expectRevert(PENDING);
        clearingHouse.reroutePendingFees(address(feeRouter), address(feeRouter2), address(usdc));
        // the owner's allowlist-manager rights freeze too
        address[] memory traders = new address[](1);
        traders[0] = deployer;
        vm.expectRevert(ClearingHouse.NotAllowlistManager.selector);
        clearingHouse.setAllowedTraders(traders, true);

        vm.expectRevert(PENDING);
        vamm.setMinReserves(0, 0);
        vm.expectRevert(PENDING);
        vamm.setLiquidity(1);
        vm.expectRevert(PENDING);
        vamm.setParams(0, 1, 1);
        vm.expectRevert(PENDING);
        vamm.setRegistry(deployer);
        vm.expectRevert(PENDING);
        vamm.resetReserves(1e18, 1e18);
        vm.stopPrank();
    }

    /// @notice The retiring key could authorize itself on an insurance fund and take the reserve, or
    ///         repoint the collateral Oracle's feeds. Every fund and collateral Oracle owner function
    ///         now reverts in the window.
    function test_Finding30_windowFundAndCollateralOracleLeversRefused() public {
        _keep(cutover.execute(_config()));
        uint256 reserve = usdc.balanceOf(address(insuranceFund));
        assertGt(reserve, 0);
        MockERC20 stray = new MockERC20("Stray", "STR", 18);
        MockFeed30 evil = new MockFeed30();

        vm.startPrank(deployer);
        vm.expectRevert(PENDING);
        insuranceFund.setAuthorized(deployer, true);
        vm.expectRevert(PENDING);
        insuranceFund2.setFeeRouter(deployer, true);
        vm.expectRevert(PENDING);
        insuranceFund.sync();
        vm.expectRevert(PENDING);
        insuranceFund.rescueToken(address(stray), deployer, 0);
        vm.expectRevert("IF: not authorized");
        insuranceFund.payout(deployer, reserve);

        vm.expectRevert(PENDING);
        collateralOracle.setPriceFeed("USDC", address(evil));
        vm.expectRevert(PENDING);
        collateralOracle.setSequencerUptimeFeed(address(evil));
        vm.expectRevert(PENDING);
        collateralOracle.setPriceStalePeriodForToken("USDC", 1);
        vm.expectRevert(PENDING);
        collateralOracle.setBaseUnit("USDC", 1);
        vm.expectRevert(NOT_CANCELLABLE);
        collateralOracle.transferOwnership(makeAddr("elsewhere"));
        vm.stopPrank();

        _multisigsAcceptByHand();
        verifier.execute(_config());
        assertEq(usdc.balanceOf(address(insuranceFund)), reserve, "reserve intact");
        assertEq(address(collateralOracle.priceFeeds("USDC")), address(0), "feed unchanged");
    }

    /// @notice The snapshot the cutover records catches any setting that differs at acceptance or
    ///         verification, naming it: here an implementation swapped under the proxy (as a contract
    ///         without the freeze would allow), a collateral feed and a vAMM parameter.
    function test_Finding30_snapshotCatchesAnyChangedSetting() public {
        CutoverBase.Snapshot memory snap = cutover.execute(_config());
        _keep(snap);
        assertGt(snap.labels.length, 30, "every setting recorded");

        // implementation swapped under the ClearingHouse proxy
        bytes32 implSlot = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
        bytes32 realImpl = vm.load(address(clearingHouse), implSlot);
        vm.store(address(clearingHouse), implSlot, bytes32(uint256(uint160(address(new ClearingHouse(address(new ClearingHouseLogic()), address(new ClearingHouseFunding())))))));
        CutoverBase.Config memory c = _config();
        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        // the mandatory implementation pins catch it before the snapshot comparison
        vm.expectRevert(bytes("ClearingHouse implementation != EXPECT_CH_IMPL"));
        accept.execute(c);
        vm.store(address(clearingHouse), implSlot, realImpl);

        _multisigsAcceptByHand();
        verifier.execute(_config());

        // a setting changed after the snapshot (here by the new owners) fails the verifier by name
        uint256 id = vm.snapshotState();
        address feed = address(new MockFeed30());
        vm.prank(oracleMs);
        collateralOracle.setPriceFeed("USDC", feed);
        vm.expectRevert(bytes("cutover snapshot: changed since the cutover: Collateral Oracle feed USDC"));
        verifier.execute(_config());
        vm.revertToState(id);

        vm.prank(mainMs);
        vamm2.setMinReserves(1e18, 1e18);
        vm.expectRevert(
            bytes(string.concat("cutover snapshot: changed since the cutover: vAMM ", vm.toString(address(vamm2)), " config"))
        );
        verifier.execute(_config());
    }

    /// @notice Without the snapshot the acceptance and the verifier refuse to run, and a pinned
    ///         implementation that differs fails them.
    function test_Finding30_snapshotAndPinnedImplementationsRequired() public {
        cutover.execute(_config());
        _multisigsAcceptByHand();
        vm.expectRevert(bytes("cutover snapshot missing: pass the file MultisigKeyCutover wrote (CUTOVER_SNAPSHOT)"));
        verifier.execute(_config());

        _snapBlob = "";
        CutoverBase.Config memory c = _config();
        address chImpl = c.pins.chImpl;
        c.pins.chImpl = address(0xBEEF);
        vm.expectRevert(bytes("ClearingHouse implementation != EXPECT_CH_IMPL"));
        verifier.execute(c);
        c.pins.chImpl = chImpl;
        c.pins.vammImpls[0] = address(0xBEEF);
        vm.expectRevert(bytes(string.concat("vAMM implementation != EXPECT_VAMM_IMPL: ", vm.toString(address(vamm)))));
        verifier.execute(c);
    }
}

/// @notice Finding 30, follow-up: a handover never stops prices, and a mistyped transfer is recoverable
///         at once. A MultiAssetOracle owner that sent its transfer to a wrong address used to be unable
///         to publish or take the transfer back for seven days, so a staleness-bounded index went stale
///         and nobody could close or liquidate.
contract AuditFixesPart2Round32_30cTest is BaseTest {
    bytes32 internal constant ASSET = keccak256("ETH_INDEX");
    bytes4 internal constant PENDING = bytes4(keccak256("OwnershipHandoverPending()"));
    bytes4 internal constant NOT_CANCELLABLE = bytes4(keccak256("HandoverNotCancellable()"));

    MultiAssetOracle internal multi;
    MultiAssetOracleAdapter internal adapter;
    address internal carol;
    address internal pricePublisher;

    function setUp() public override {
        super.setUp();
        carol = makeAddr("carol");
        pricePublisher = makeAddr("pricePublisher");
        multi = new MultiAssetOracle();
        multi.setMarketRegistry(address(marketRegistry));
        multi.registerAsset(ASSET, getMarkPrice());
        adapter = new MultiAssetOracleAdapter(address(multi), ASSET, 30 minutes);
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));

        fundAndDeposit(alice, 100_000 * USDC_UNIT);
        fundAndDeposit(carol, 100_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10 ether, 0, block.timestamp);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 10 ether, 0, block.timestamp);
    }

    /// @notice The publisher keeps the index fresh through a mistyped handover, and the owner takes the
    ///         transfer back at once and starts the right one; the owner levers stay frozen meanwhile.
    function test_Finding30_mistypedHandoverKeepsPricesAndIsRecoverable() public {
        uint256 t0 = vm.getBlockTimestamp();
        uint256 px = getMarkPrice();
        address right = makeAddr("rightMultisig");
        multi.setPublisher(pricePublisher);
        multi.transferOwnership(address(0xdead));

        // the outgoing owner can neither publish nor configure, nor redirect straight away
        vm.expectRevert(MultiAssetOracle.NotPublisher.selector);
        multi.updatePrice(ASSET, px, block.timestamp);
        vm.expectRevert(PENDING);
        multi.setPublisher(address(this));
        vm.expectRevert(NOT_CANCELLABLE);
        multi.transferOwnership(right);

        // the publisher keeps publishing: closes and liquidation checks keep working
        vm.warp(t0 + 31 minutes);
        vm.prank(pricePublisher);
        multi.updatePrice(ASSET, px, block.timestamp);
        assertEq(adapter.getPrice(), px);
        clearingHouse.isLiquidatable(carol, ETH_PERP);

        // the mistyped transfer is taken back at once and the right one started
        multi.transferOwnership(address(0));
        assertEq(multi.pendingOwner(), address(0));
        multi.transferOwnership(right);
        assertEq(multi.pendingOwner(), right);
        // a cancel does not reopen the levers: frozen until a week after the first start, whoever owns it
        multi.transferOwnership(address(this));
        assertEq(multi.pendingOwner(), address(0));
        vm.expectRevert(PENDING);
        multi.setPublisher(address(this));
        vm.expectRevert(MultiAssetOracle.NotPublisher.selector);
        multi.updatePrice(ASSET, px, block.timestamp);
        multi.transferOwnership(right);
        vm.prank(right);
        multi.acceptOwnership();
        vm.prank(right);
        vm.expectRevert(PENDING);
        multi.setPublisher(right);

        vm.warp(t0 + 2 days);
        vm.prank(pricePublisher);
        multi.updatePrice(ASSET, px, block.timestamp);
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 10 ether, 0, block.timestamp);

        // levers live again a week after the last cancelled transfer started
        vm.warp(t0 + 31 minutes + 7 days);
        vm.prank(right);
        multi.setPublisher(right);
        vm.prank(right);
        multi.updatePrice(ASSET, px, block.timestamp);
    }

    /// @notice The same for an UpdatableETHOracle index: its publisher keeps publishing through a
    ///         mistyped handover, which the owner takes back at once
    function test_Finding30_updatableOracleKeepsPublishingThroughAHandover() public {
        uint256 px = getMarkPrice();
        UpdatableETHOracle u = new UpdatableETHOracle(px);
        u.setMarketRegistry(address(marketRegistry));
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(u));
        u.setPublisher(pricePublisher);
        u.transferOwnership(address(0xdead));

        vm.expectRevert(UpdatableETHOracle.NotPublisher.selector);
        u.updatePrice(1, block.timestamp);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(pricePublisher);
        u.updatePrice(px, block.timestamp);
        assertEq(u.getPrice(), px);

        u.transferOwnership(address(0));
        assertEq(u.pendingOwner(), address(0));
        vm.expectRevert(PENDING);
        u.setPublisher(address(this));
        vm.prank(pricePublisher);
        u.updatePrice(px, block.timestamp);
        clearingHouse.isLiquidatable(carol, ETH_PERP);
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 10 ether, 0, block.timestamp);
    }

    /// @notice A transfer cannot start while the owner is the only one able to publish
    function test_Finding30_handoverNeedsAPublisher() public {
        multi.setPublisher(address(0));
        vm.expectRevert(MultiAssetOracle.NotPublisher.selector);
        multi.transferOwnership(makeAddr("next"));
        UpdatableETHOracle u = new UpdatableETHOracle(2000e18);
        u.setPublisher(address(0));
        vm.expectRevert(UpdatableETHOracle.NotPublisher.selector);
        u.transferOwnership(makeAddr("next"));
        CuOracle cu = new CuOracle(address(this), 1);
        vm.expectRevert(CuOracle.OnlyAllowedRole.selector);
        cu.transferOwnership(makeAddr("next"));
        cu.grantRole(pricePublisher);
        vm.expectRevert(CuOracle.AnchorPublisherRequired.selector);
        cu.transferOwnership(makeAddr("next"));
        // a nominee that has not accepted is not enough
        cu.setAnchorPublisher(makeAddr("next"));
        vm.expectRevert(CuOracle.AnchorPublisherRequired.selector);
        cu.transferOwnership(makeAddr("next"));
        vm.prank(makeAddr("next"));
        cu.acceptAnchorPublisher();
        cu.transferOwnership(makeAddr("next"));
    }
}
