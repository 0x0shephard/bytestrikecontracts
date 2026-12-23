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
///         anchor publisher the owner names (and that accepted) keeps moving the anchor through the
///         handover window (pending, or cooling down after a cancelled transfer), in steps of at most
///         maxPriceMoveBps per HANDOVER_ANCHOR_STEP_INTERVAL, so a price move beyond the band during the
///         window no longer strands the publishers, the index stays fresh, and closes and liquidations
///         keep working. The configuration stays frozen.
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
        // The cases here count steps of a 3% band (the default is 1%); the band size is not what they check
        cu.updateMaxPriceMoveBps(300);
        cu.registerAsset(ASSET);
        cu.setMarketRegistry(address(marketRegistry));
        cu.grantRole(pub);
        cu.setAnchorPublisher(ms);
        vm.stopPrank();
        vm.prank(ms);
        cu.acceptAnchorPublisher();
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

    /// @dev The anchor publisher moves the anchor to `target` in the largest steps the window allows,
    ///      one per HANDOVER_ANCHOR_STEP_INTERVAL, each revealed at the earliest second it may land
    function _stepAnchorTo(address who, uint256 target) internal returns (uint256 steps) {
        while (cu.ownerAnchorPrices(ASSET) != target) {
            uint256 a = cu.ownerAnchorPrices(ASSET);
            uint256 maxMove = a * cu.maxPriceMoveBps() / cu.BPS_DENOMINATOR();
            uint256 next = target < a ? (a - target > maxMove ? a - maxMove : target) : (target - a > maxMove ? a + maxMove : target);
            uint256 earliest = cu.anchorMovedAt(ASSET) + cu.HANDOVER_ANCHOR_STEP_INTERVAL();
            if (vm.getBlockTimestamp() + 1 < earliest) vm.warp(earliest - 1);
            _reveal(who, next);
            assertEq(cu.ownerAnchorPrices(ASSET), next, "anchor step");
            // the index never goes stale while the anchor trails the price
            assertEq(adapter.getPrice(), next, "index fresh");
            steps++;
        }
    }

    /// @dev The GPU price fell 40% while the owner was frozen: the anchor publisher cannot jump the band
    ///      but trails the price in steps, the index stays fresh, and a close and a liquidation go through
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

        // ...the outgoing owner has no price right, and the anchor publisher cannot jump it either
        // (from its own commit slot, beside the publisher's pending commitment)...
        vm.prank(admin);
        vm.expectRevert(CuOracle.OnlyAllowedRole.selector);
        cu.commitPrice(ASSET, keccak256("owner"));
        nonce = _commit(ms, newPrice);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(ms);
        vm.expectRevert(abi.encodeWithSelector(CuOracle.PriceMoveTooLarge.selector, INITIAL_ETH_PRICE, newPrice));
        cu.updatePrices(ASSET, newPrice, nonce);

        // ...but it trails the price: 17 steps of 3%, 10 minutes apart, reach it within 2 h 41 min
        uint256 start = vm.getBlockTimestamp();
        assertEq(_stepAnchorTo(ms, newPrice), 17, "17 steps");
        assertLe(vm.getBlockTimestamp() - start, 16 * cu.HANDOVER_ANCHOR_STEP_INTERVAL() + 60, "within 2h41m");
        assertEq(cu.ownerAnchorPrices(ASSET), newPrice, "anchor followed the price in the window");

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
    ///         configuration, name or remove an anchor publisher or redirect the transfer, a nominee
    ///         cannot accept, and the anchor publisher has price rights only
    function test_Finding30_configStaysFrozenInTheWindow() public {
        address nominee = makeAddr("nominee");
        vm.startPrank(admin);
        cu.setAnchorPublisher(nominee);
        cu.transferOwnership(ms);
        vm.stopPrank();
        // starting the transfer withdrew the nomination
        assertEq(cu.pendingAnchorPublisher(), address(0), "nomination withdrawn");
        vm.prank(nominee);
        vm.expectRevert(CuOracle.NotPendingAnchorPublisher.selector);
        cu.acceptAnchorPublisher();

        vm.startPrank(admin);
        vm.expectRevert(PENDING);
        cu.setAnchorPublisher(admin);
        vm.expectRevert(PENDING);
        cu.removeAnchorPublisher();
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

    /// @notice A transfer cannot start unless an accepted anchor publisher other than the owner keeps
    ///         the band movable while the owner is frozen
    function test_Finding30_transferRequiresAnAnchorPublisher() public {
        vm.startPrank(admin);
        cu.removeAnchorPublisher();
        vm.expectRevert(CuOracle.AnchorPublisherRequired.selector);
        cu.transferOwnership(ms);
        // a nomination is not enough
        cu.setAnchorPublisher(ms);
        vm.expectRevert(CuOracle.AnchorPublisherRequired.selector);
        cu.transferOwnership(ms);
        cu.setAnchorPublisher(admin);
        cu.acceptAnchorPublisher();
        vm.expectRevert(CuOracle.AnchorPublisherRequired.selector);
        cu.transferOwnership(ms);
        cu.setAnchorPublisher(ms);
        vm.stopPrank();
        vm.prank(ms);
        cu.acceptAnchorPublisher();
        vm.prank(admin);
        cu.transferOwnership(ms);
        assertEq(cu.pendingOwner(), ms);
    }

    /// @notice In the window the anchor publisher has no precedence over a publisher's commitment, and a
    ///         publisher none over its own: it commits in a slot of its own, cannot reveal or replace the
    ///         publisher's commitment, and each can commit and reveal while the other's is pending (since
    ///         the fifth commit; before it the anchor publisher took over the publishers' slot).
    function test_Finding30_anchorPublisherCommitPrecedence() public {
        vm.prank(admin);
        cu.transferOwnership(ms);
        vm.warp(vm.getBlockTimestamp() + cu.HANDOVER_ANCHOR_STEP_INTERVAL());
        bytes32 pubNonce = _commit(pub, 2010 * PRICE_PRECISION);
        vm.warp(vm.getBlockTimestamp() + 1);
        // the anchor publisher can neither reveal the publisher's commitment...
        vm.prank(ms);
        vm.expectRevert(CuOracle.NoPriceCommitted.selector);
        cu.updatePrices(ASSET, 2010 * PRICE_PRECISION, pubNonce);
        // ...nor replace it: its commitment goes to its own slot
        bytes32 msNonce = _commit(ms, 2005 * PRICE_PRECISION);
        assertEq(cu.commitOwners(ASSET), pub, "publisher commitment untouched");
        // and a publisher's commitment does not block the anchor publisher's reveal, nor the reverse
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(ms);
        cu.updatePrices(ASSET, 2005 * PRICE_PRECISION, msNonce);
        assertEq(cu.ownerAnchorPrices(ASSET), 2005 * PRICE_PRECISION);
        // The publisher's commitment predates the price now shown: revealing it would move the price's
        // commit time back, so it is refused (finding 30, round 38); a fresh one goes through
        vm.prank(pub);
        vm.expectPartialRevert(CuOracle.StaleReveal.selector);
        cu.updatePrices(ASSET, 2010 * PRICE_PRECISION, pubNonce);
        vm.warp(vm.getBlockTimestamp() + 1);
        pubNonce = _commit(pub, 2010 * PRICE_PRECISION);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(pub);
        cu.updatePrices(ASSET, 2010 * PRICE_PRECISION, pubNonce);
        assertEq(cu.ownerAnchorPrices(ASSET), 2005 * PRICE_PRECISION, "a publisher reveal never moves the anchor");

        vm.warp(vm.getBlockTimestamp() + 1);
        _commit(ms, 1990 * PRICE_PRECISION);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(pub);
        cu.commitPrice(ASSET, keccak256("publisher"));
        assertEq(cu.commitOwners(ASSET), pub);
    }
}

/// @notice The same through the cutover scripts: every CuOracle's anchor publisher is
///         ORACLE_ANCHOR_PUBLISHER (required, apart from ORACLE_ADMIN_MULTISIG), nominated and accepted before the
///         cutover, a price move beyond the band in the window is followed in steps without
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

    /// @dev Moves `o`'s anchor for `asset` to `target` in steps, as the anchor publisher must in the window
    function _stepTo(CuOracle o, bytes32 asset, address who, uint256 target) internal returns (uint256 steps) {
        while (o.ownerAnchorPrices(asset) != target) {
            uint256 a = o.ownerAnchorPrices(asset);
            uint256 maxMove = a * o.maxPriceMoveBps() / o.BPS_DENOMINATOR();
            uint256 next = target < a ? (a - target > maxMove ? a - maxMove : target) : (target - a > maxMove ? a + maxMove : target);
            uint256 earliest = o.anchorMovedAt(asset) + o.HANDOVER_ANCHOR_STEP_INTERVAL();
            if (vm.getBlockTimestamp() + 3 < earliest) vm.warp(earliest - 3);
            _reveal(o, asset, who, next);
            steps++;
        }
    }

    function test_Finding30_cutoverNamesTheIncomingOwnerAnchorPublisher() public {
        // the retiring key nominated ORACLE_ANCHOR_PUBLISHER before the cutover and it accepted
        assertEq(cuOracle.anchorPublisher(), anchorMs);
        assertEq(cuOracle2.anchorPublisher(), anchorMs);
        _keep(cutover.execute(_config()));
        assertEq(cuOracle.anchorPublisher(), anchorMs);
        assertEq(cuOracle2.anchorPublisher(), anchorMs);

        // the price moves 20% in the window: the publisher alone cannot follow it, the anchor
        // publisher cannot jump it but steps both oracles there and the publisher keeps publishing
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(publisher);
        cuOracle.commitPrice(B200_ASSET, keccak256(abi.encodePacked(uint256(6e18), bytes32(uint256(7)))));
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(publisher);
        vm.expectRevert(abi.encodeWithSelector(CuOracle.PriceMoveTooLarge.selector, 5e18, 6e18));
        cuOracle.updatePrices(B200_ASSET, 6e18, bytes32(uint256(7)));
        vm.prank(anchorMs);
        cuOracle.commitPrice(B200_ASSET, keccak256(abi.encodePacked(uint256(6e18), bytes32(uint256(8)))));
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(anchorMs);
        vm.expectRevert(abi.encodeWithSelector(CuOracle.PriceMoveTooLarge.selector, 5e18, 6e18));
        cuOracle.updatePrices(B200_ASSET, 6e18, bytes32(uint256(8)));
        // 1.03^7 > 1.2: seven steps
        assertEq(_stepTo(cuOracle, B200_ASSET, anchorMs, 6e18), 7);
        _reveal(cuOracle, B200_ASSET, publisher, 6.1e18);
        assertEq(_stepTo(cuOracle2, A100_ASSET, anchorMs, 3.6e18), 7);
        _reveal(cuOracle2, A100_ASSET, publisher, 3.65e18);

        // prices are not configuration: the acceptance's snapshot check passes, and after the
        // multisigs accept, the verifier (anchor publisher and snapshot included) passes
        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        CutoverBase.Config memory c = _config();
        accept.requireSnapshotUnchanged(c, accept.cutoverTargets(c));
        _multisigsAcceptByHand();
        verifier.execute(_config());
    }

    /// @notice All three scripts require the accepted anchor publisher to be ORACLE_ANCHOR_PUBLISHER
    ///         (required, apart from ORACLE_ADMIN_MULTISIG) with no nomination pending
    function test_Finding30_wrongAnchorPublisherIsRefused() public {
        _keep(cutover.execute(_config()));
        _multisigsAcceptByHand();
        // a nomination left pending fails the verifier
        vm.prank(oracleMs);
        cuOracle2.setAnchorPublisher(publisher);
        vm.expectRevert(bytes("CuOracle: anchor publisher nomination pending"));
        verifier.execute(_config());
        // the anchor publisher is moved off ORACLE_ANCHOR_PUBLISHER after the acceptance
        vm.prank(publisher);
        cuOracle2.acceptAnchorPublisher();
        vm.expectRevert(bytes("CuOracle: ORACLE_ANCHOR_PUBLISHER has not accepted the anchor publisher role"));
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
