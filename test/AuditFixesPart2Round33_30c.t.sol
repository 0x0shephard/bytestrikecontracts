// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {CutoverFixture} from "./utils/CutoverFixture.sol";
import {CutoverBase} from "../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";
import {AcceptMultisigOwnership} from "../script/AcceptMultisigOwnership.s.sol";
import {VerifyProtocolKeyState} from "../script/VerifyProtocolKeyState.s.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";
import {HandoverOwnable} from "../src/Libraries/HandoverOwnable.sol";

/// @notice Finding 30, round 33 (CuOracle anchor): publishers can only reveal within maxPriceMoveBps of
///         the anchor, and the owner's own reveal rights freeze during an ownership handover. The
///         anchor publisher the owner names keeps re-centring the anchor through the handover window
///         (pending, or cooling down after a cancelled transfer), so a price move beyond the band
///         during the window no longer strands the publishers, the index stays fresh, and closes and
///         liquidations keep working. The configuration stays frozen.
contract AuditFixesPart2Round33_30cTest is BaseTest {
    bytes32 internal constant ASSET = keccak256("ETH_INDEX");
    uint256 internal constant MAX_AGE = 1 hours;
    bytes4 internal constant PENDING = bytes4(keccak256("OwnershipHandoverPending()"));

    CuOracle internal cu;
    CuOracleAdapter internal adapter;
    address internal pub;
    address internal ms;
    uint256 internal nonceSeq;

    function setUp() public override {
        super.setUp();
        pub = makeAddr("publisher");
        ms = makeAddr("oracleMultisig");
        vm.startPrank(admin);
        cu = new CuOracle(admin, 1);
        cu.registerAsset(ASSET);
        cu.setMarketRegistry(address(marketRegistry));
        cu.grantRole(pub);
        cu.setAnchorPublisher(ms);
        vm.stopPrank();
        _reveal(admin, INITIAL_ETH_PRICE);
        adapter = new CuOracleAdapter(address(cu), ASSET, MAX_AGE);
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));

        // alice: a 2 ETH long at the initial margin; bob: liquidity for the later trades
        fundAndDeposit(alice, 5000 * USDC_UNIT);
        openLongPosition(alice, ethQty(2), 0);
        fundAndDeposit(bob, 50_000 * USDC_UNIT);
    }

    function _commit(address who, uint256 price) internal returns (bytes32 nonce) {
        nonce = keccak256(abi.encode("nonce", ++nonceSeq));
        vm.prank(who);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(price, nonce)));
    }

    function _reveal(address who, uint256 price) internal {
        bytes32 nonce = _commit(who, price);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(who);
        cu.updatePrices(ASSET, price, nonce);
    }

    /// @dev The GPU price fell 40% while the owner was frozen: the anchor publisher re-centres the band,
    ///      the publisher keeps the index fresh within it, and a close and a liquidation go through
    function _priceMovesAndMarketsKeepWorking() internal {
        uint256 newPrice = 1200 * PRICE_PRECISION;
        vm.warp(vm.getBlockTimestamp() + MAX_AGE + 1);

        // the index is stale: closes revert until a price is revealed
        vm.prank(alice);
        vm.expectRevert(CuOracleAdapter.CuOracleAdapter_PriceStale.selector);
        clearingHouse.closePosition(ETH_PERP, ethQty(1), 0, block.timestamp);

        // the band still binds the publisher (a compromised publisher cannot walk the price)...
        bytes32 nonce = _commit(pub, newPrice);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(pub);
        vm.expectRevert(abi.encodeWithSelector(CuOracle.PriceMoveTooLarge.selector, INITIAL_ETH_PRICE, newPrice));
        cu.updatePrices(ASSET, newPrice, nonce);

        // ...and the outgoing owner has no price right, but the anchor publisher re-centres the band,
        // replacing the publisher's live commitment
        vm.prank(admin);
        vm.expectRevert(CuOracle.OnlyAllowedRole.selector);
        cu.commitPrice(ASSET, keccak256("owner"));
        _reveal(ms, newPrice);
        assertEq(cu.ownerAnchorPrices(ASSET), newPrice, "anchor re-centred in the window");

        // the publisher keeps the index fresh within the new band
        _reveal(pub, 1210 * PRICE_PRECISION);
        assertEq(adapter.getPrice(), 1210 * PRICE_PRECISION, "index fresh");
        vm.warp(vm.getBlockTimestamp() + MAX_AGE - 10);
        _reveal(pub, 1200 * PRICE_PRECISION);
        assertEq(adapter.getPrice(), 1200 * PRICE_PRECISION, "index still fresh");

        // a trade, a close and a liquidation on the market all go through
        openShortPosition(bob, ethQty(20), 0);
        closePosition(bob, ethQty(1), type(uint256).max);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "alice liquidatable");
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ethQty(2), 0);
        assertLt(clearingHouse.getPosition(alice, ETH_PERP).size, int256(uint256(ethQty(2))), "liquidated");
    }

    /// @notice The reviewed scenario: the price moves beyond the band while a transfer is pending
    function test_Finding30_priceMoveBeyondBandWhilePending() public {
        vm.prank(admin);
        cu.transferOwnership(ms);
        assertEq(cu.pendingOwner(), ms);
        _priceMovesAndMarketsKeepWorking();
    }

    /// @notice A cancelled transfer restarted to another address leaves the owner levers frozen for up
    ///         to 7 days even after the multisig accepts; the multisig still reveals at once as the
    ///         anchor publisher, while the configuration stays frozen until the cooldown ends
    function test_Finding30_cancelledAndRestartedTransfer() public {
        vm.startPrank(admin);
        cu.transferOwnership(makeAddr("typo"));
        cu.transferOwnership(address(0));
        cu.transferOwnership(ms);
        vm.stopPrank();
        vm.prank(ms);
        cu.acceptOwnership();
        assertEq(cu.owner(), ms);
        assertGt(cu.handoverCooldownUntil(), block.timestamp, "still cooling down after acceptance");

        // the new owner's configuration levers stay frozen in the cooldown
        vm.startPrank(ms);
        vm.expectRevert(PENDING);
        cu.updateMaxPriceMoveBps(10_000);
        vm.expectRevert(PENDING);
        cu.grantRole(ms);
        vm.expectRevert(PENDING);
        cu.setAnchorPublisher(address(0));
        vm.stopPrank();

        _priceMovesAndMarketsKeepWorking();

        // once the cooldown ends the owner has its levers back
        vm.warp(cu.handoverCooldownUntil());
        vm.prank(ms);
        cu.updateMaxPriceMoveBps(500);
    }

    /// @notice What the freeze protects still cannot change: the outgoing owner cannot touch any
    ///         configuration, name a new anchor publisher or redirect the transfer, and the anchor
    ///         publisher has price rights only
    function test_Finding30_configStaysFrozenInTheWindow() public {
        vm.prank(admin);
        cu.transferOwnership(ms);

        vm.startPrank(admin);
        vm.expectRevert(PENDING);
        cu.setAnchorPublisher(admin);
        vm.expectRevert(PENDING);
        cu.grantRole(admin);
        vm.expectRevert(PENDING);
        cu.revokeRole(pub);
        vm.expectRevert(PENDING);
        cu.updateMaxPriceMoveBps(10_000);
        vm.expectRevert(PENDING);
        cu.updateMinTimeInterval(2);
        vm.expectRevert(PENDING);
        cu.updateCommitRevealDelay(2);
        vm.expectRevert(PENDING);
        cu.updateMaxCommitAge(2 hours);
        vm.expectRevert(PENDING);
        cu.registerAsset(keccak256("OTHER"));
        vm.expectRevert(PENDING);
        cu.removeAsset(ASSET);
        vm.expectRevert(HandoverOwnable.HandoverNotCancellable.selector);
        cu.transferOwnership(makeAddr("elsewhere"));
        vm.stopPrank();

        // the anchor publisher is not the owner: no configuration lever
        vm.startPrank(ms);
        vm.expectRevert();
        cu.updateMaxPriceMoveBps(10_000);
        vm.expectRevert();
        cu.setAnchorPublisher(ms);
        vm.expectRevert();
        cu.grantRole(ms);
        vm.stopPrank();
    }

    /// @notice A transfer cannot start unless an anchor publisher other than the owner keeps the band
    ///         movable while the owner is frozen
    function test_Finding30_transferRequiresAnAnchorPublisher() public {
        vm.startPrank(admin);
        cu.setAnchorPublisher(address(0));
        vm.expectRevert(CuOracle.AnchorPublisherRequired.selector);
        cu.transferOwnership(ms);
        cu.setAnchorPublisher(admin);
        vm.expectRevert(CuOracle.AnchorPublisherRequired.selector);
        cu.transferOwnership(ms);
        cu.setAnchorPublisher(ms);
        cu.transferOwnership(ms);
        vm.stopPrank();
        assertEq(cu.pendingOwner(), ms);
    }

    /// @notice The anchor publisher can replace a publisher's live commitment and reveal it, and a
    ///         publisher cannot replace the anchor publisher's live commitment
    function test_Finding30_anchorPublisherCommitPrecedence() public {
        vm.prank(admin);
        cu.transferOwnership(ms);
        vm.warp(vm.getBlockTimestamp() + 1);
        bytes32 pubNonce = _commit(pub, 2010 * PRICE_PRECISION);
        vm.warp(vm.getBlockTimestamp() + 1);
        // the anchor publisher may reveal the publisher's commitment, which then sets the anchor
        vm.prank(ms);
        cu.updatePrices(ASSET, 2010 * PRICE_PRECISION, pubNonce);
        assertEq(cu.ownerAnchorPrices(ASSET), 2010 * PRICE_PRECISION);

        _commit(ms, 1500 * PRICE_PRECISION);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(pub);
        vm.expectRevert(CuOracle.CommitPendingFromAnotherPublisher.selector);
        cu.commitPrice(ASSET, keccak256("publisher"));
    }
}

/// @notice The same through the cutover scripts: the cutover names ORACLE_ADMIN_MULTISIG as every
///         CuOracle's anchor publisher, a price move beyond the band in the window is followed without
///         invalidating the snapshot, and all three scripts require the anchor publisher.
contract AuditFixesPart2Round33_30cScriptsTest is CutoverFixture {
    MultisigKeyCutover internal cutover;
    VerifyProtocolKeyState internal verifier;
    uint256 internal nonceSeq;

    function setUp() public override {
        super.setUp();
        cutover = new MultisigKeyCutover();
        verifier = new VerifyProtocolKeyState();
        _handAllToDeployer();
    }

    function _reveal(CuOracle o, bytes32 asset, address who, uint256 price) internal {
        bytes32 nonce = keccak256(abi.encode("n", ++nonceSeq));
        vm.warp(vm.getBlockTimestamp() + 2);
        vm.prank(who);
        o.commitPrice(asset, keccak256(abi.encodePacked(price, nonce)));
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(who);
        o.updatePrices(asset, price, nonce);
    }

    function test_Finding30_cutoverNamesTheIncomingOwnerAnchorPublisher() public {
        assertEq(cuOracle.anchorPublisher(), deployer, "the retiring key was the anchor publisher");
        _keep(cutover.execute(_config()));
        assertEq(cuOracle.anchorPublisher(), oracleMs);
        assertEq(cuOracle2.anchorPublisher(), oracleMs);

        // the price moves 20% in the window: the publisher alone cannot follow it, the incoming
        // multisig re-centres both oracles and the publisher keeps publishing
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(publisher);
        cuOracle.commitPrice(B200_ASSET, keccak256(abi.encodePacked(uint256(6e18), bytes32(uint256(7)))));
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(publisher);
        vm.expectRevert(abi.encodeWithSelector(CuOracle.PriceMoveTooLarge.selector, 5e18, 6e18));
        cuOracle.updatePrices(B200_ASSET, 6e18, bytes32(uint256(7)));
        _reveal(cuOracle, B200_ASSET, oracleMs, 6e18);
        _reveal(cuOracle, B200_ASSET, publisher, 6.1e18);
        _reveal(cuOracle2, A100_ASSET, oracleMs, 3.6e18);
        _reveal(cuOracle2, A100_ASSET, publisher, 3.65e18);

        // prices are not configuration: the acceptance's snapshot check passes, and after the
        // multisigs accept, the verifier (anchor publisher and snapshot included) passes
        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        CutoverBase.Config memory c = _config();
        accept.requireSnapshotUnchanged(c, accept.cutoverTargets(c));
        _multisigsAcceptByHand();
        verifier.execute(_config());
    }

    /// @notice All three scripts require the anchor publisher to be ORACLE_ADMIN_MULTISIG
    function test_Finding30_wrongAnchorPublisherIsRefused() public {
        _keep(cutover.execute(_config()));
        _multisigsAcceptByHand();
        // the anchor publisher is moved off the oracle multisig after the acceptance
        vm.prank(oracleMs);
        cuOracle2.setAnchorPublisher(publisher);
        vm.expectRevert(bytes("CuOracle: anchor publisher != ORACLE_ADMIN_MULTISIG"));
        verifier.execute(_config());
        // and the snapshot records it
        CutoverBase.Config memory c = _config();
        CutoverBase.Targets memory t = verifier.cutoverTargets(c);
        vm.expectRevert(
            bytes(string.concat("cutover snapshot: changed since the cutover: CuOracle ", vm.toString(address(cuOracle2))))
        );
        verifier.requireSnapshotUnchanged(c, t);
    }
}
