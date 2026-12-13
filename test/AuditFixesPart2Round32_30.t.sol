// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {CutoverFixture, IOwnable2StepT} from "./utils/CutoverFixture.sol";
import {CutoverBase} from "../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";
import {AcceptMultisigOwnership} from "../script/AcceptMultisigOwnership.s.sol";
import {VerifyProtocolKeyState} from "../script/VerifyProtocolKeyState.s.sol";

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
        cutover.execute(_config());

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
        multiOracle.updatePrice(H100_ASSET, 1);
        vm.expectRevert();
        updatableOracle.updatePrice(1);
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
        cutover.execute(_config());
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
        CutoverBase.Config memory c = _config();
        c.oldAdmin = mainMs;
        c.mainAdmin = deployer;
        c.oracleAdmin = deployer;
        c.oldOraclePublisher = mainMs;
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
}
