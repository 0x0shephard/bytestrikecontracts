// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {CutoverFixture, IOwnable2StepT} from "./utils/CutoverFixture.sol";
import {CutoverBase} from "../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";
import {AcceptMultisigOwnership} from "../script/AcceptMultisigOwnership.s.sol";
import {VerifyProtocolKeyState} from "../script/VerifyProtocolKeyState.s.sol";
import {HandoverOwnable} from "../src/Libraries/HandoverOwnable.sol";

/// @notice Finding 30, follow-up: between the cutover and the acceptance the retiring key still owns
///         every router and oracle. Their owner levers now freeze while the transfer is pending
///         (HandoverOwnable), the transfer cannot be redirected for a week (taking it back keeps them
///         frozen until then), and the
///         acceptance and the verifier print and (with EXPECT_PARAMS) require the router splits and the
///         CuOracle parameters.
contract AuditFixesPart2Round32_30bTest is CutoverFixture {
    MultisigKeyCutover internal cutover;
    VerifyProtocolKeyState internal verifier;
    bytes4 internal constant PENDING = bytes4(keccak256("OwnershipHandoverPending()"));

    function setUp() public override {
        super.setUp();
        cutover = new MultisigKeyCutover();
        verifier = new VerifyProtocolKeyState();
        _handAllToDeployer();
    }

    /// @dev The values the fixture deploys with
    function _expected() internal view returns (CutoverBase.Config memory c) {
        c = _config();
        c.expected.set = true;
        c.expected.tradeToFundBps = feeRouter.tradeToFundBps();
        c.expected.liqToFundBps = feeRouter.liqToFundBps();
        c.expected.maxPriceMoveBps = cuOracle.maxPriceMoveBps();
        c.expected.minTimeInterval = cuOracle.minTimeInterval();
        c.expected.minCommitRevealDelay = cuOracle.minCommitRevealDelay();
        c.expected.maxCommitAge = cuOracle.maxCommitAge();
    }

    /// @notice Every lever the review lists is closed to the retiring key during the window
    function test_RetiringKeyCannotMoveAnythingInTheWindow() public {
        // fee router 2 must match the env router's splits for the EXPECT_PARAMS check below
        (uint16 tradeBps, uint16 liqBps) = (feeRouter.tradeToFundBps(), feeRouter.liqToFundBps());
        vm.prank(deployer);
        feeRouter2.setSplits(tradeBps, liqBps);
        _keep(cutover.execute(_config()));

        vm.startPrank(deployer);
        vm.expectRevert(PENDING);
        feeRouter.setSplits(0, 0);
        vm.expectRevert(PENDING);
        feeRouter2.setTreasuryAdmin(deployer);
        vm.expectRevert("FR: not treasury admin");
        feeRouter.withdrawTreasury(deployer, 1);
        vm.expectRevert(PENDING);
        cuOracle.updateMaxPriceMoveBps(10_000);
        vm.expectRevert(PENDING);
        cuOracle.updateMinTimeInterval(2);
        vm.expectRevert(PENDING);
        cuOracle.updateCommitRevealDelay(2);
        vm.expectRevert(PENDING);
        cuOracle.updateMaxCommitAge(2 hours);
        vm.expectRevert(PENDING);
        cuOracle2.grantRole(deployer);
        vm.expectRevert(PENDING);
        cuOracle2.revokeRole(publisher);
        vm.expectRevert(abi.encodeWithSignature("OnlyAllowedRole()"));
        cuOracle.commitPrice(B200_ASSET, keccak256("x"));
        // the index oracles publish through ORACLE_PUBLISHER now; the old key cannot
        vm.expectRevert(abi.encodeWithSignature("NotPublisher()"));
        multiOracle.updatePrice(H100_ASSET, 5e18, block.timestamp);
        vm.expectRevert(abi.encodeWithSignature("NotPublisher()"));
        updatableOracle.updatePrice(2100e18, block.timestamp);
        vm.expectRevert(PENDING);
        multiOracle.setPublisher(deployer);
        // nor redirect the transfer to reopen them
        vm.expectRevert(HandoverOwnable.HandoverNotCancellable.selector);
        feeRouter.transferOwnership(makeAddr("elsewhere"));
        vm.expectRevert(HandoverOwnable.HandoverNotCancellable.selector);
        cuOracle.transferOwnership(makeAddr("elsewhere"));
        vm.stopPrank();

        // the index oracles' publisher keeps publishing through the window
        vm.prank(publisher);
        multiOracle.updatePrice(H100_ASSET, 5e18, block.timestamp);
        vm.prank(publisher);
        updatableOracle.updatePrice(2100e18, block.timestamp);

        // the publisher handed over keeps its rights through the window
        vm.prank(publisher);
        cuOracle.commitPrice(B200_ASSET, keccak256("publisher"));

        // what the multisigs accept is what the cutover handed over, and the scripts check it
        _multisigsAcceptByHand();
        verifier.execute(_expected());
    }

    /// @notice The retiring owner's live commitment cannot be revealed or kept in the window: it no
    ///         longer counts as the owner's, so the publisher can replace it
    function test_RetiringOwnerCommitLosesItsRights() public {
        bytes32 nonce = keccak256("owner");
        vm.prank(deployer);
        cuOracle.commitPrice(B200_ASSET, keccak256(abi.encodePacked(uint256(9e18), nonce)));
        vm.prank(deployer);
        cuOracle.grantRole(publisher);
        _keep(cutover.execute(_config()));
        vm.warp(block.timestamp + 2);
        vm.prank(deployer);
        vm.expectRevert(abi.encodeWithSignature("OnlyAllowedRole()"));
        cuOracle.updatePrices(B200_ASSET, 9e18, nonce);
        vm.prank(publisher);
        cuOracle.commitPrice(B200_ASSET, keccak256("publisher"));
    }

    /// @notice A week after the start, the outgoing owner may cancel; the acceptance then stops
    ///         instead of accepting a contract that could have changed
    function test_CancelledHandoverStopsTheAcceptance() public {
        _keep(cutover.execute(_config()));
        vm.warp(block.timestamp + 7 days);
        vm.startPrank(deployer);
        feeRouter2.transferOwnership(address(0));
        // The cooldown counts from the cancel, however long the transfer was pending (finding 30,
        // round 38): the levers stay frozen for another week
        vm.expectRevert(PENDING);
        feeRouter2.setSplits(0, 0);
        vm.stopPrank();
        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        CutoverBase.Config memory c = _config();
        vm.expectRevert(bytes("FeeRouter: no handover pending"));
        accept.execute(c);
        vm.warp(block.timestamp + 7 days);
        vm.prank(deployer);
        feeRouter2.setSplits(0, 0);
    }

    /// @notice Taking a transfer back at once (for a mistyped address) does not reopen the levers: they
    ///         stay frozen until a week after the cancel (here also the start), and the acceptance stops
    function test_ImmediateCancelKeepsTheLeversFrozen() public {
        _keep(cutover.execute(_config()));
        uint256 startedAt = feeRouter2.handoverStartedAt();
        vm.startPrank(deployer);
        feeRouter2.transferOwnership(address(0));
        assertEq(IOwnable2StepT(address(feeRouter2)).pendingOwner(), address(0));
        assertEq(feeRouter2.handoverCooldownUntil(), startedAt + 7 days);
        vm.expectRevert(PENDING);
        feeRouter2.setSplits(0, 0);
        vm.expectRevert(PENDING);
        feeRouter2.setTreasuryAdmin(deployer);
        vm.stopPrank();
        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        CutoverBase.Config memory c = _config();
        vm.expectRevert(bytes("FeeRouter: no handover pending"));
        accept.execute(c);

        vm.warp(startedAt + 7 days);
        vm.prank(deployer);
        feeRouter2.setSplits(0, 0);
    }

    /// @notice With EXPECT_PARAMS the acceptance and the verifier require the expected values
    function test_ExpectedParamsRequired() public {
        _keep(cutover.execute(_config()));
        _multisigsAcceptByHand();
        vm.startPrank(mainMs);
        feeRouter.setSplits(1000, 2000);
        feeRouter2.setSplits(1000, 2001);
        vm.stopPrank();
        CutoverBase.Config memory c = _expected();
        c.expected.tradeToFundBps = 1000;
        c.expected.liqToFundBps = 2000;
        vm.expectRevert(bytes("FeeRouter splits differ from EXPECT_*_TO_FUND_BPS"));
        verifier.execute(c);
        vm.prank(mainMs);
        feeRouter2.setSplits(1000, 2000);
        // the splits now match EXPECT_*, but a setting changed after the cutover (here by the new
        // owner) also differs from the cutover's snapshot
        vm.expectRevert(bytes(string.concat("cutover snapshot: changed since the cutover: FeeRouter ", vm.toString(address(feeRouter)))));
        verifier.execute(c);

        c.expected.maxCommitAge += 1;
        vm.expectRevert(bytes("CuOracle maxCommitAge differs"));
        verifier.execute(c);
    }

    /// @notice A pending transfer can be re-confirmed to the same owner, and accepted
    function test_SamePendingOwnerAndAcceptance() public {
        _keep(cutover.execute(_config()));
        uint256 startedAt = feeRouter.handoverStartedAt();
        vm.warp(block.timestamp + 1 days);
        vm.prank(deployer);
        feeRouter.transferOwnership(mainMs);
        assertEq(feeRouter.handoverStartedAt(), startedAt, "a re-confirmation restarts nothing");
        vm.prank(mainMs);
        IOwnable2StepT(address(feeRouter)).acceptOwnership();
        assertEq(feeRouter.handoverStartedAt(), 0);
        vm.prank(mainMs);
        feeRouter.setSplits(0, 0);
    }
}
