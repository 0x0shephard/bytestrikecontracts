// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";
import {CutoverFixture} from "./utils/CutoverFixture.sol";
import {CutoverBase} from "../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";
import {VerifyProtocolKeyState} from "../script/VerifyProtocolKeyState.s.sol";

/// @notice Finding 30 (round 33, fifth pass): in a handover window no single key can move a CuOracle
///         index far from where honest publishing holds it, yet a realistic move is still followed.
///         The anchor publisher commits in its own slot (no precedence over a publisher either way), its
///         reveal must stay within half a band of the latest publisher price, the anchor stays within
///         maxHandoverDriftBps of the window-start anchor, and the owner can never be a publisher.
contract AuditFixesPart2Round33_30eTest is BaseTest {
    bytes32 internal constant ASSET = keccak256("ETH_INDEX");
    uint256 internal constant MAX_AGE = 1 hours;
    bytes4 internal constant PENDING = bytes4(keccak256("OwnershipHandoverPending()"));

    CuOracle internal cu;
    CuOracleAdapter internal adapter;
    address internal pub;
    address internal ms;
    address internal second;
    uint256 internal nonceSeq;

    function setUp() public override {
        super.setUp();
        pub = makeAddr("publisher");
        ms = makeAddr("oracleMultisig");
        second = makeAddr("retiringKeysSecondKey");
        vm.startPrank(admin);
        cu = new CuOracle(admin, 1);
        // The cases here count steps of a 3% band (the default is 1%); the band size is not what they check
        cu.updateMaxPriceMoveBps(300);
        cu.registerAsset(ASSET);
        cu.setMarketRegistry(address(marketRegistry));
        cu.grantRole(pub);
        vm.stopPrank();
        _reveal(admin, INITIAL_ETH_PRICE);
        adapter = new CuOracleAdapter(address(cu), ASSET, MAX_AGE);
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        fundAndDeposit(alice, 5000 * USDC_UNIT);
        openLongPosition(alice, ethQty(2), 0);
        fundAndDeposit(bob, 50_000 * USDC_UNIT);
    }

    function _commit(address who, uint256 price) internal returns (bytes32 nonce) {
        nonce = keccak256(abi.encode("nonce", ++nonceSeq));
        vm.prank(who);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(price, nonce)));
    }

    function _revealCommitted(address who, uint256 price, bytes32 nonce) internal {
        vm.prank(who);
        cu.updatePrices(ASSET, price, nonce);
    }

    function _reveal(address who, uint256 price) internal {
        bytes32 nonce = _commit(who, price);
        vm.warp(vm.getBlockTimestamp() + 1);
        _revealCommitted(who, price, nonce);
    }

    function _expectRevealReverts(address who, uint256 price, bytes memory err) internal {
        bytes32 nonce = _commit(who, price);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(who);
        vm.expectRevert(err);
        cu.updatePrices(ASSET, price, nonce);
    }

    function _nominateAndAccept(address who) internal {
        vm.prank(cu.owner());
        cu.setAnchorPublisher(who);
        vm.prank(who);
        cu.acceptAnchorPublisher();
    }

    /// @dev The retiring owner's second key holds the anchor publisher role; the transfer is taken back
    ///      and restarted to the multisig, which accepts: a 7-day cooldown in which nobody can remove it
    function _secondKeyInCooldown() internal {
        _nominateAndAccept(second);
        vm.startPrank(admin);
        cu.transferOwnership(makeAddr("retiringKeysOwnTarget"));
        cu.transferOwnership(address(0));
        cu.transferOwnership(ms);
        vm.stopPrank();
        vm.prank(ms);
        cu.acceptOwnership();
        assertGt(cu.handoverCooldownUntil(), block.timestamp + 6 days, "cooldown running");
        vm.prank(ms);
        vm.expectRevert(PENDING);
        cu.removeAnchorPublisher();
    }

    function _within(uint256 ref, uint256 price, uint256 bps) internal pure returns (bool) {
        uint256 move = price > ref ? price - ref : ref - price;
        return move * 10_000 <= ref * bps;
    }

    /// @notice Break 1 inverted (hostile anchor publisher against an honest publisher). The second key
    ///         re-commits in the block of each of its reveals, as in the attack, but its commitment no
    ///         longer occupies the publishers' slot: the honest publisher commits and reveals the real
    ///         price every interval, even while the hostile commitment is pending, and the hostile key
    ///         can reveal while the honest commitment is pending. Each hostile reveal is held within
    ///         half a band of the honest price, so over 100 intervals (beyond the 76 the attack needed
    ///         for 1/10x) the index never leaves one band of the real price and alice stays healthy.
    function test_Finding30e_hostileAnchorPublisherHeldByHonestPublisher() public {
        _secondKeyInCooldown();
        uint256 real = INITIAL_ETH_PRICE;
        uint256 bps = cu.maxPriceMoveBps();
        uint256 interval = cu.HANDOVER_ANCHOR_STEP_INTERVAL();

        vm.warp(vm.getBlockTimestamp() + interval);
        uint256 lowest = real - real * (bps / 2) / 10_000;
        uint256 hostilePrice = lowest;
        bytes32 hostileNonce = _commit(second, hostilePrice);
        uint256 lowestIndex = type(uint256).max;
        for (uint256 i = 0; i < 100; i++) {
            uint256 t = cu.anchorMovedAt(ASSET) + interval - 1;
            if (t <= vm.getBlockTimestamp()) t = vm.getBlockTimestamp() + 1;
            vm.warp(t);
            // the honest publisher commits although the hostile commitment is pending...
            bytes32 honestNonce = _commit(pub, real);
            (bytes32 pendingHostile,) = cu.anchorCommitOf(ASSET);
            assertTrue(pendingHostile != 0, "hostile commitment still pending in its own slot");
            vm.warp(vm.getBlockTimestamp() + 1);
            if (i % 2 == 0) {
                // ...and reveals the real price
                _revealCommitted(pub, real, honestNonce);
                // a deeper hostile step than half a band from the honest price is refused
                if (i == 0) {
                    uint256 deeper = lowest - 1;
                    vm.prank(second);
                    cu.commitPrice(ASSET, keccak256(abi.encodePacked(deeper, bytes32(uint256(7)))));
                    vm.warp(vm.getBlockTimestamp() + 1);
                    vm.prank(second);
                    vm.expectRevert(abi.encodeWithSelector(CuOracle.PriceMoveTooLarge.selector, real, deeper));
                    cu.updatePrices(ASSET, deeper, bytes32(uint256(7)));
                    vm.warp(vm.getBlockTimestamp() + 1);
                    hostileNonce = _commit(second, hostilePrice);
                    vm.warp(vm.getBlockTimestamp() + 1);
                } else {
                    // its pending commitment predates the honest price now shown, so revealing it is
                    // refused (finding 30, round 38: the price's commit time never moves back); it
                    // commits again
                    vm.prank(second);
                    vm.expectPartialRevert(CuOracle.StaleReveal.selector);
                    cu.updatePrices(ASSET, hostilePrice, hostileNonce);
                    hostileNonce = _commit(second, hostilePrice);
                    vm.warp(vm.getBlockTimestamp() + 1);
                }
                _revealCommitted(second, hostilePrice, hostileNonce);
            } else {
                // the hostile key reveals while the honest commitment is pending; neither blocks the other
                _revealCommitted(second, hostilePrice, hostileNonce);
                _revealCommitted(pub, real, honestNonce);
            }
            uint256 idx = adapter.getPrice();
            if (idx < lowestIndex) lowestIndex = idx;
            assertTrue(_within(real, idx, bps), "index within one band of the real price");
            assertTrue(_within(real, cu.ownerAnchorPrices(ASSET), bps / 2), "anchor within half a band");
            assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "alice stays healthy");
            // the hostile key re-commits in the same block, as in the attack
            hostileNonce = _commit(second, hostilePrice);
        }
        assertGe(lowestIndex, lowest, "never below half a band under the real price");
        assertGt(cu.handoverCooldownUntil(), block.timestamp, "still in the cooldown");
    }

    /// @notice With no publisher revealing at all, the hostile anchor publisher can still step one band
    ///         per interval, but only to maxHandoverDriftBps (default 50%) from the anchor at the
    ///         window's start. 0.97^22 is above half, 0.97^23 below: the 23rd full step is refused with
    ///         HandoverDriftTooLarge, a step to exactly half is accepted, and nothing goes lower for the
    ///         rest of the window (the attack reached 1/10x). The cap is frozen in the window.
    function test_Finding30e_driftCapStopsTheAnchorWithoutAPublisher() public {
        _secondKeyInCooldown();
        uint256 p0 = INITIAL_ETH_PRICE;
        uint256 interval = cu.HANDOVER_ANCHOR_STEP_INTERVAL();
        assertEq(cu.maxHandoverDriftBps(), 5_000, "default cap 50%");
        vm.prank(ms);
        vm.expectRevert(PENDING);
        cu.updateMaxHandoverDriftBps(10_000);

        uint256 floor = p0 / 2;
        uint256 steps;
        while (true) {
            uint256 a = cu.ownerAnchorPrices(ASSET);
            uint256 next = a - a * 3 / 100;
            vm.warp(cu.anchorMovedAt(ASSET) + interval);
            if (next < floor) {
                _expectRevealReverts(
                    second, next, abi.encodeWithSelector(CuOracle.HandoverDriftTooLarge.selector, p0, next)
                );
                break;
            }
            _reveal(second, next);
            steps++;
            assertEq(cu.handoverWindowAnchor(ASSET), p0, "window-start anchor recorded");
        }
        assertEq(steps, 22, "22 full steps fit in the cap");
        vm.warp(vm.getBlockTimestamp() + 1);
        _reveal(second, floor);
        assertEq(adapter.getPrice(), floor);
        vm.warp(cu.handoverCooldownUntil() - 10);
        _expectRevealReverts(
            second, floor - 1, abi.encodeWithSelector(CuOracle.HandoverDriftTooLarge.selector, p0, floor - 1)
        );
        assertEq(cu.getLatestPrice(ASSET).price, floor, "index never below the cap");

        // after the cooldown the new owner removes the key; a later window counts from the anchor then
        vm.warp(cu.handoverCooldownUntil());
        vm.startPrank(ms);
        cu.removeAnchorPublisher();
        cu.setAnchorPublisher(makeAddr("next"));
        vm.stopPrank();
        vm.prank(makeAddr("next"));
        cu.acceptAnchorPublisher();
        vm.prank(ms);
        cu.transferOwnership(makeAddr("later"));
        vm.warp(vm.getBlockTimestamp() + interval);
        _reveal(makeAddr("next"), floor - floor * 3 / 100);
        assertEq(cu.handoverWindowAnchor(ASSET), floor, "the next window starts from the anchor at its start");
    }

    /// @notice Break 3 inverted: the owner can never hold the publisher role, so it keeps no price right
    ///         in a window. An address that was a publisher before it became owner cannot start a
    ///         transfer until it gives the role up. An anchor publisher that is also a publisher acts
    ///         only as anchor publisher in a window, and does not count as the publisher a transfer needs.
    function test_Finding30e_ownerIsNeverAPublisher() public {
        vm.prank(admin);
        vm.expectRevert(CuOracle.OwnerIsPublisher.selector);
        cu.grantRole(admin);

        // a publisher can never become the owner: a transfer to one does not start
        address carl = makeAddr("carl");
        CuOracle o = new CuOracle(address(this), 1);
        o.grantRole(carl);
        o.grantRole(pub);
        o.setAnchorPublisher(ms);
        vm.prank(ms);
        o.acceptAnchorPublisher();
        vm.expectRevert(CuOracle.OwnerIsPublisher.selector);
        o.transferOwnership(carl);
        o.revokeRole(carl);
        o.transferOwnership(carl);
        vm.prank(carl);
        o.acceptOwnership();
        vm.prank(carl);
        o.transferOwnership(ms);

        // the outgoing owner cannot commit in the window
        _nominateAndAccept(ms);
        vm.prank(admin);
        cu.grantRole(ms);
        // the anchor publisher is not the publisher a transfer needs
        vm.prank(admin);
        cu.revokeRole(pub);
        vm.prank(admin);
        vm.expectRevert(CuOracle.OnlyAllowedRole.selector);
        cu.transferOwnership(makeAddr("next"));
        vm.prank(admin);
        cu.grantRole(pub);
        vm.prank(admin);
        cu.transferOwnership(makeAddr("next"));
        vm.warp(vm.getBlockTimestamp() + cu.HANDOVER_ANCHOR_STEP_INTERVAL());
        vm.prank(admin);
        vm.expectRevert(CuOracle.OnlyAllowedRole.selector);
        cu.commitPrice(ASSET, keccak256("owner"));

        // the anchor publisher, though also a publisher, only uses its own slot in the window: it
        // cannot reveal or replace the publisher's commitment, and its commitment does not block it
        bytes32 pubNonce = _commit(pub, INITIAL_ETH_PRICE + 1);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(ms);
        vm.expectRevert(CuOracle.NoPriceCommitted.selector);
        cu.updatePrices(ASSET, INITIAL_ETH_PRICE + 1, pubNonce);
        bytes32 msNonce = _commit(ms, INITIAL_ETH_PRICE + 2);
        assertEq(cu.commitOwners(ASSET), pub, "publisher's commitment untouched");
        (bytes32 anchorCommit,) = cu.anchorCommitOf(ASSET);
        assertEq(anchorCommit, keccak256(abi.encodePacked(INITIAL_ETH_PRICE + 2, msNonce)));
        vm.warp(vm.getBlockTimestamp() + 1);
        _revealCommitted(pub, INITIAL_ETH_PRICE + 1, pubNonce);
        _revealCommitted(ms, INITIAL_ETH_PRICE + 2, msNonce);
        assertEq(cu.ownerAnchorPrices(ASSET), INITIAL_ETH_PRICE + 2);
        // a publisher's live commitment cannot be replaced by the anchor publisher, nor the reverse
        pubNonce = _commit(pub, INITIAL_ETH_PRICE);
        vm.warp(vm.getBlockTimestamp() + 1);
        _commit(ms, INITIAL_ETH_PRICE);
        assertEq(cu.commitOwners(ASSET), pub);
        _revealCommitted(pub, INITIAL_ETH_PRICE, pubNonce);
    }

    /// @notice Break 2, the documented bound: in a window a real 40% fall reaches the index (the
    ///         ClearingHouse risk price) only in steps, so a long underwater at the real price but not
    ///         at the old index becomes liquidatable late, but never later than the 16 intervals
    ///         (2 h 40 min) the 17 steps take after the first, while the publisher follows the anchor at
    ///         the band edge. Closes and trades keep working at the lagging index throughout.
    function test_Finding30e_liquidationDelayWithinTheDocumentedBound() public {
        _nominateAndAccept(ms);
        vm.prank(admin);
        cu.transferOwnership(ms);

        uint256 down = 1200 * PRICE_PRECISION;
        uint256 interval = cu.HANDOVER_ANCHOR_STEP_INTERVAL();
        vm.warp(vm.getBlockTimestamp() + interval);
        address carol = makeAddr("carol");
        fundAndDeposit(carol, 30_000 * USDC_UNIT);
        openWithMargin(carol, ETH_PERP, true, ethQty(2), 0, 1400 * USDC_UNIT);
        openShortPosition(bob, ethQty(20), 0);
        assertFalse(clearingHouse.isLiquidatable(carol, ETH_PERP), "healthy at the old index");

        uint256 start = vm.getBlockTimestamp();
        uint256 steps;
        uint256 firstLiquidatableAt;
        while (cu.ownerAnchorPrices(ASSET) > down) {
            uint256 a = cu.ownerAnchorPrices(ASSET);
            uint256 edge = a - a * 3 / 100;
            if (edge < down) edge = down;
            // the publisher moves the index to the band edge at once, the anchor publisher confirms it
            _reveal(pub, edge);
            if (firstLiquidatableAt == 0 && clearingHouse.isLiquidatable(carol, ETH_PERP)) {
                firstLiquidatableAt = vm.getBlockTimestamp();
            }
            if (vm.getBlockTimestamp() + 1 < cu.anchorMovedAt(ASSET) + interval) {
                vm.warp(cu.anchorMovedAt(ASSET) + interval - 1);
            }
            _reveal(ms, edge);
            steps++;
            closePosition(bob, ethQty(1) / 10, type(uint256).max);
        }
        assertEq(steps, 17, "17 steps for a 40% fall");
        assertLe(vm.getBlockTimestamp() - start, 16 * interval + 60, "reached within 2h41m");
        assertTrue(firstLiquidatableAt != 0, "carol liquidatable once the index caught up");
        assertLe(firstLiquidatableAt - start, 16 * interval + 60, "liquidation delay within the documented bound");
        vm.prank(liquidator);
        clearingHouse.liquidate(carol, ETH_PERP, ethQty(2), 0);
    }

    /// @notice Over any sequence of reveals by the publisher and the anchor publisher in a window, with
    ///         any cap, the anchor never leaves maxHandoverDriftBps of the window-start anchor and the
    ///         index never leaves that range widened by one band.
    function testFuzz_Finding30e_anchorWithinDriftCapInWindow(uint256 seed, uint256 capSeed) public {
        uint256 cap = 300 + (capSeed % 4701); // 3% .. 50%
        vm.prank(admin);
        cu.updateMaxHandoverDriftBps(cap);
        _nominateAndAccept(ms);
        vm.prank(admin);
        cu.transferOwnership(ms);
        uint256 start = cu.ownerAnchorPrices(ASSET);
        uint256 bps = cu.maxPriceMoveBps();
        uint256 interval = cu.HANDOVER_ANCHOR_STEP_INTERVAL();
        bool trendUp = (seed & 1) == 1;

        for (uint256 i = 0; i < 40; i++) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            vm.warp(vm.getBlockTimestamp() + 2 + (r % (2 * interval)));
            bool byPublisher = ((r >> 129) & 3) == 0;
            bool up = ((r >> 131) & 3) == 0 ? !trendUp : trendUp;
            uint256 ref = byPublisher ? cu.ownerAnchorPrices(ASSET) : cu.getLatestPrice(ASSET).price;
            uint256 delta = ref * ((r >> 64) % 400) / 10_000; // up to 4%
            uint256 price = up ? ref + delta : ref - delta;
            address who = byPublisher ? pub : ms;
            bytes32 nonce = _commit(who, price);
            vm.warp(vm.getBlockTimestamp() + 1);
            vm.prank(who);
            try cu.updatePrices(ASSET, price, nonce) {} catch {}

            assertEq(cu.handoverWindowAnchor(ASSET), start, "window-start anchor fixed");
            assertTrue(_within(start, cu.ownerAnchorPrices(ASSET), cap), "anchor within the drift cap");
            uint256 idx = cu.getLatestPrice(ASSET).price;
            uint256 hi = start + start * cap / 10_000;
            uint256 lo = start - start * cap / 10_000;
            assertLe(idx, hi + hi * bps / 10_000 + 1, "index within cap plus a band (up)");
            assertGe(idx + 1, lo - lo * bps / 10_000, "index within cap plus a band (down)");
        }
    }
}

/// @notice The drift cap is part of the key cutover snapshot: changing it after the acceptance fails
///         the snapshot check, naming the CuOracle.
contract AuditFixesPart2Round33_30eScriptsTest is CutoverFixture {
    MultisigKeyCutover internal cutover;
    VerifyProtocolKeyState internal verifier;

    function setUp() public override {
        super.setUp();
        cutover = new MultisigKeyCutover();
        verifier = new VerifyProtocolKeyState();
        _handAllToDeployer();
        _keep(cutover.execute(_config()));
        _multisigsAcceptByHand();
        verifier.execute(_config());
    }

    function test_Finding30e_driftCapChangeIsCaught() public {
        vm.prank(oracleMs);
        cuOracle2.updateMaxHandoverDriftBps(4_000);
        CutoverBase.Config memory c = _config();
        CutoverBase.Targets memory t = verifier.cutoverTargets(c);
        vm.expectRevert(
            bytes(string.concat("cutover snapshot: changed since the cutover: CuOracle ", vm.toString(address(cuOracle2))))
        );
        verifier.requireSnapshotUnchanged(c, t);
    }
}
