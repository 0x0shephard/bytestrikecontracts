// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {CutoverFixture} from "./utils/CutoverFixture.sol";
import {CutoverBase} from "../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";
import {AcceptMultisigOwnership} from "../script/AcceptMultisigOwnership.s.sol";
import {VerifyProtocolKeyState} from "../script/VerifyProtocolKeyState.s.sol";

/// @dev An index oracle that answers like a CuOracleAdapter (cuOracle(), maxAge(), indexSource(),
///      priceUpdateCount()) but whose maxAge() can change after it is listed
contract MutableMaxAgeAdapter {
    address public cuOracle;
    bytes32 public assetId;
    uint256 public maxAge;

    constructor(address cu_, bytes32 asset_, uint256 maxAge_) {
        cuOracle = cu_;
        assetId = asset_;
        maxAge = maxAge_;
    }

    function setMaxAge(uint256 m) external {
        maxAge = m;
    }

    function setCuOracle(address cu_) external {
        cuOracle = cu_;
    }

    function indexSource() external view returns (address, bytes32) {
        return (cuOracle, assetId);
    }

    function priceUpdateCount() external view returns (uint256) {
        return CuOracle(cuOracle).priceUpdateCount(assetId);
    }

    function priceUpdateAt(uint256 i) external view returns (uint256 at, uint256 price, uint256 readableUntil) {
        (uint256 revealedAt, uint256 p, uint256 stampedAt) = CuOracle(cuOracle).priceUpdateAt(assetId, i);
        uint256 until =
            maxAge == 0 || stampedAt > type(uint256).max - maxAge ? type(uint256).max : stampedAt + maxAge;
        return (revealedAt, p, until);
    }

    function getPrice() external view returns (uint256) {
        return CuOracle(cuOracle).getLatestPrice(assetId).price;
    }
}

/// @notice 2 * minCommitRevealDelay must stay strictly below CuOracle.handoverPriceBound() (and below
///         maxCommitAge), so an anchor publisher reveal in a handover window always has a reveal window
///         longer than the delay. The oracle's setters, the registry's listing check and the start of an
///         ownership transfer all enforce it; handoverPriceBound() no longer falls back to one hour when
///         the smallest maxAge is a single second.
contract AuditFixesPart2Round34_30Test is BaseTest {
    bytes32 internal constant ASSET = keccak256("ETH_INDEX");

    CuOracle internal cu;
    address internal publisher;
    address internal anchorPub;
    address internal newOwner;

    function setUp() public override {
        super.setUp();
        publisher = makeAddr("publisher");
        anchorPub = makeAddr("anchorPub");
        newOwner = makeAddr("newOwner");
        vm.warp(100_000);

        vm.startPrank(admin);
        cu = new CuOracle(admin, 1);
        cu.registerAsset(ASSET);
        cu.setMarketRegistry(address(marketRegistry));
        cu.grantRole(publisher);
        cu.setAnchorPublisher(anchorPub);
        cu.updateMaxCommitAge(4 hours);
        bytes32 seedNonce = keccak256("seed");
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(uint256(100e18), seedNonce)), block.timestamp);
        vm.warp(vm.getBlockTimestamp() + 1);
        cu.updatePrices(ASSET, 100e18, seedNonce);
        vm.stopPrank();

        vm.prank(anchorPub);
        cu.acceptAnchorPublisher();
    }

    function _list(uint256 maxAge) internal returns (CuOracleAdapter adapter) {
        adapter = new CuOracleAdapter(address(cu), ASSET, maxAge);
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));
    }

    /// @dev A new market reading `oracle`; its vAMM is a stub that only names the clearing house, which is
    ///      all addMarket reads before the index oracle check
    function _cfgFor(address oracle_) internal returns (IMarketRegistry.AddMarketConfig memory cfg) {
        address vamm2 = makeAddr("vamm2");
        vm.mockCall(vamm2, abi.encodeWithSignature("clearinghouse()"), abi.encode(address(clearingHouse)));
        cfg = IMarketRegistry.AddMarketConfig({
            marketId: keccak256("H100-PERP"),
            vamm: vamm2,
            oracle: oracle_,
            baseAsset: address(weth),
            quoteToken: address(usdc),
            baseUnit: 1e18,
            feeBps: TRADE_FEE_BPS,
            feeRouter: address(feeRouter),
            insuranceFund: address(insuranceFund)
        });
    }

    /// @notice The configuration from the report (delay 2 hours, maxCommitAge 4 hours, maxAge 6 hours) is
    ///         now refused up front: twice the delay is not below the one-hour bound. The delay that
    ///         exactly fills the bound (30 minutes, a single-timestamp window) is refused too.
    function test_ReportedConfigRejectedUpFront() public {
        vm.startPrank(admin);
        vm.expectRevert(abi.encodeWithSelector(CuOracle.RevealWindowTooShort.selector, 2 hours, 1 hours));
        cu.updateCommitRevealDelay(2 hours);
        vm.expectRevert(abi.encodeWithSelector(CuOracle.RevealWindowTooShort.selector, 30 minutes, 1 hours));
        cu.updateCommitRevealDelay(30 minutes);
        vm.stopPrank();
        assertEq(cu.minCommitRevealDelay(), 1);

        // With a 1-hour maxAge listed the bound is 30 minutes: 2 * 15 minutes fills it and is refused
        _list(1 hours);
        assertEq(cu.handoverPriceBound(), 30 minutes);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(CuOracle.RevealWindowTooShort.selector, 15 minutes, 30 minutes));
        cu.updateCommitRevealDelay(15 minutes);
        vm.prank(admin);
        cu.updateCommitRevealDelay(15 minutes - 1);
    }

    /// @notice An accepted configuration (delay 20 minutes, maxAge 6 hours, bound 1 hour) lets the anchor
    ///         publisher's handover reveal succeed anywhere from the delay to the bound.
    function test_AcceptedConfigLetsAnchorRevealSucceed() public {
        vm.prank(admin);
        cu.updateCommitRevealDelay(20 minutes);
        _list(6 hours);

        vm.prank(admin);
        cu.transferOwnership(newOwner);
        assertEq(cu.handoverPriceBound(), 1 hours);

        // A first step at the delay
        uint256 t = vm.getBlockTimestamp();
        bytes32 nonce = keccak256("step1");
        vm.prank(anchorPub);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(uint256(98.1e18), nonce)), block.timestamp);
        vm.warp(t + 20 minutes - 1);
        vm.prank(anchorPub);
        vm.expectRevert(CuOracle.CommitRevealDelayNotMet.selector);
        cu.updatePrices(ASSET, 98.1e18, nonce);
        vm.warp(t + 20 minutes);
        vm.prank(anchorPub);
        cu.updatePrices(ASSET, 98.1e18, nonce);
        assertEq(cu.ownerAnchorPrices(ASSET), 98.1e18);

        // A second step at the last second of the bound; one second later it would have expired
        t = vm.getBlockTimestamp();
        nonce = keccak256("step2");
        vm.prank(anchorPub);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(uint256(96.2361e18), nonce)), block.timestamp);
        vm.warp(t + 1 hours + 1);
        vm.prank(anchorPub);
        vm.expectRevert(CuOracle.CommitExpired.selector);
        cu.updatePrices(ASSET, 96.2361e18, nonce);
        vm.warp(t + 1 hours);
        vm.prank(anchorPub);
        cu.updatePrices(ASSET, 96.2361e18, nonce);
        assertEq(cu.ownerAnchorPrices(ASSET), 96.2361e18);
    }

    /// @notice Listing an adapter is the only way the bound shrinks, and the registry checks the bound as
    ///         it will be once the adapter is listed, so a market with a shorter maxAge cannot break it later.
    function test_RegistryRejectsAdapterThatWouldCloseTheWindow() public {
        vm.prank(admin);
        cu.updateCommitRevealDelay(20 minutes);
        _list(6 hours);

        // 1 hour passes the cadence rule (max(1, 20m) + 20m <= 1h) but halves the bound to 30 minutes
        CuOracleAdapter short_ = new CuOracleAdapter(address(cu), ASSET, 1 hours);
        vm.prank(admin);
        vm.expectRevert(bytes("Oracle reveal window too short"));
        marketRegistry.setOracle(ETH_PERP, address(short_));

        // addMarket shares the check
        IMarketRegistry.AddMarketConfig memory cfg = _cfgFor(address(short_));
        vm.prank(admin);
        vm.expectRevert(bytes("Oracle reveal window too short"));
        marketRegistry.addMarket(cfg);

        // 2 hours keeps the bound at one hour, above twice the delay
        _list(2 hours);
        assertEq(cu.handoverPriceBound(), 1 hours);
    }

    /// @notice A 1-second smallest maxAge gives a bound of 0 rather than falling back to one hour; such an
    ///         adapter can never be listed (no delay leaves a window below a zero bound).
    function test_BoundForOneSecondMaxAgeIsZero() public {
        bytes memory call_ = abi.encodeWithSignature("minActiveMaxAge(address)", address(cu));
        vm.mockCall(address(marketRegistry), call_, abi.encode(uint256(1)));
        assertEq(cu.handoverPriceBound(), 0);
        vm.mockCall(address(marketRegistry), call_, abi.encode(uint256(3)));
        assertEq(cu.handoverPriceBound(), 1);
        vm.mockCall(address(marketRegistry), call_, abi.encode(uint256(0)));
        assertEq(cu.handoverPriceBound(), 1 hours);
        vm.clearMockedCalls();

        CuOracleAdapter oneSecond = new CuOracleAdapter(address(cu), ASSET, 1);
        vm.prank(admin);
        vm.expectRevert(bytes("Oracle cadence exceeds maxAge"));
        marketRegistry.setOracle(ETH_PERP, address(oneSecond));
    }

    /// @notice A transfer of the oracle's ownership cannot start unless the anchor publisher's reveal
    ///         window is open (re-checked as the window opens).
    function test_TransferRequiresRevealWindow() public {
        vm.prank(admin);
        cu.updateCommitRevealDelay(20 minutes);
        // Force a state the setters never allow: a bound at or below twice the delay
        vm.mockCall(
            address(marketRegistry),
            abi.encodeWithSignature("minActiveMaxAge(address)", address(cu)),
            abi.encode(uint256(80 minutes))
        );
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(CuOracle.RevealWindowTooShort.selector, 20 minutes, 40 minutes));
        cu.transferOwnership(newOwner);
        vm.clearMockedCalls();
        vm.prank(admin);
        cu.transferOwnership(newOwner);
    }

    /// @notice The registry records the CuOracle and maxAge it validated when it listed an adapter, and
    ///         minActiveMaxAge reads those: an adapter whose maxAge() drops after listing no longer shrinks
    ///         handoverPriceBound(), so the anchor publisher's reveal window survives it.
    function test_AdapterMaxAgeChangeAfterListingDoesNotShrinkBound() public {
        vm.prank(admin);
        cu.updateCommitRevealDelay(20 minutes);

        MutableMaxAgeAdapter fake = new MutableMaxAgeAdapter(address(cu), ASSET, 6 hours);
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(fake));
        assertEq(cu.handoverPriceBound(), 1 hours);

        vm.prank(admin);
        cu.transferOwnership(newOwner);

        fake.setMaxAge(40 minutes - 2);
        assertEq(marketRegistry.minActiveMaxAge(address(cu)), 6 hours, "validated maxAge is kept");
        assertEq(cu.handoverPriceBound(), 1 hours);

        uint256 t = vm.getBlockTimestamp();
        bytes32 nonce = keccak256("step");
        vm.prank(anchorPub);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(uint256(98.1e18), nonce)), block.timestamp);
        vm.warp(t + 20 minutes);
        vm.prank(anchorPub);
        cu.updatePrices(ASSET, 98.1e18, nonce);
        assertEq(cu.ownerAnchorPrices(ASSET), 98.1e18);

        // Pointing the adapter at another CuOracle afterwards does not move the record either
        fake.setCuOracle(address(0xdead));
        assertEq(marketRegistry.minActiveMaxAge(address(cu)), 6 hours);
        assertEq(marketRegistry.minActiveMaxAge(address(0xdead)), 0);
    }

    /// @notice A publisher can never become the owner: a transfer to one does not start, so the next owner
    ///         can always hand the oracle on (a CuOracle refuses a transfer while its owner is a publisher)
    function test_TransferToAPublisherRefused() public {
        vm.prank(admin);
        vm.expectRevert(CuOracle.OwnerIsPublisher.selector);
        cu.transferOwnership(publisher);
        assertEq(cu.pendingOwner(), address(0));
        vm.prank(admin);
        cu.transferOwnership(newOwner);
        vm.prank(newOwner);
        cu.acceptOwnership();
        assertEq(cu.owner(), newOwner);
    }

    /// @notice maxCommitAge, the other limit on a reveal's commit age, must also exceed twice the delay.
    function test_MaxCommitAgeKeepsRevealSlack() public {
        vm.startPrank(admin);
        cu.updateCommitRevealDelay(20 minutes);
        vm.expectRevert(CuOracle.InvalidInterval.selector);
        cu.updateMaxCommitAge(40 minutes);
        cu.updateMaxCommitAge(40 minutes + 1);
        vm.expectRevert(CuOracle.InvalidInterval.selector);
        cu.updateCommitRevealDelay(20 minutes + 1);
        vm.stopPrank();
    }
}

/// @notice The cutover scripts require ORACLE_ANCHOR_PUBLISHER explicitly, apart from ORACLE_ADMIN_MULTISIG
///         (which becomes the owner: a CuOracle refuses to start a transfer while its owner is the anchor
///         publisher) and from ORACLE_PUBLISHER, and stop before sending anything otherwise.
contract AuditFixesPart2Round34_30ScriptTest is CutoverFixture {
    function setUp() public override {
        super.setUp();
        _handAllToDeployer();
    }

    function _expectAllRefuse(CutoverBase.Config memory c, string memory err) internal {
        MultisigKeyCutover cutover = new MultisigKeyCutover();
        vm.expectRevert(bytes(err));
        cutover.executeNominate(c);
        vm.expectRevert(bytes(err));
        cutover.execute(c);
        assertEq(cuOracle.pendingOwner(), address(0), "no transfer started");
        assertEq(clearingHouse.pendingOwner(), address(0), "no transfer started");
        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        vm.expectRevert(bytes(err));
        accept.execute(c);
        VerifyProtocolKeyState verifier = new VerifyProtocolKeyState();
        vm.expectRevert(bytes(err));
        verifier.execute(c);
    }

    function test_AnchorPublisherMustBeSet() public {
        CutoverBase.Config memory c = _config();
        c.anchorPublisher = address(0);
        _expectAllRefuse(c, "ORACLE_ANCHOR_PUBLISHER not set");
    }

    function test_AnchorPublisherCannotBeTheIncomingOwner() public {
        CutoverBase.Config memory c = _config();
        c.anchorPublisher = oracleMs;
        _expectAllRefuse(c, "ORACLE_ANCHOR_PUBLISHER is ORACLE_ADMIN_MULTISIG");
    }

    function test_AnchorPublisherCannotBeThePublisher() public {
        CutoverBase.Config memory c = _config();
        c.anchorPublisher = publisher;
        _expectAllRefuse(c, "ORACLE_ANCHOR_PUBLISHER is ORACLE_PUBLISHER");
    }

    function test_PublisherCannotBeTheIncomingOwner() public {
        CutoverBase.Config memory c = _config();
        c.oraclePublisher = oracleMs;
        _expectAllRefuse(c, "ORACLE_PUBLISHER is ORACLE_ADMIN_MULTISIG");
    }

    /// @notice With a separate anchor publisher the oracle multisig can hand the CuOracle on after the
    ///         cutover (with ORACLE_ADMIN_MULTISIG as anchor publisher that transfer reverted)
    function test_IncomingOwnerCanHandOnAfterCutover() public {
        _keep(new MultisigKeyCutover().execute(_config()));
        _multisigsAcceptByHand();
        assertEq(cuOracle.owner(), oracleMs);
        assertEq(cuOracle.anchorPublisher(), anchorMs);
        vm.warp(vm.getBlockTimestamp() + 8 days);
        vm.prank(oracleMs);
        cuOracle.transferOwnership(makeAddr("nextOracleMultisig"));
        assertEq(cuOracle.pendingOwner(), makeAddr("nextOracleMultisig"));
    }
}
