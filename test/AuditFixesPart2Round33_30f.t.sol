// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";

/// @notice Finding 30 (round 33, sixth pass): in a handover window a hostile or stuck publisher can no
///         longer pin the anchor through the half-band rule. The accepted anchor publisher suspends it for
///         the rest of the window and then follows a real move in the documented steps, while a hostile
///         anchor publisher that suspends an honest publisher stays bounded by maxHandoverDriftBps.
contract AuditFixesPart2Round33_30fTest is BaseTest {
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
        vm.stopPrank();
        _reveal(admin, INITIAL_ETH_PRICE);
        adapter = new CuOracleAdapter(address(cu), ASSET, MAX_AGE);
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        fundAndDeposit(bob, 50_000 * USDC_UNIT);
        vm.prank(admin);
        cu.setAnchorPublisher(ms);
        vm.prank(ms);
        cu.acceptAnchorPublisher();
    }

    function _commit(address who, uint256 price) internal returns (bytes32 nonce) {
        nonce = keccak256(abi.encode("nonce", ++nonceSeq));
        vm.prank(who);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(price, nonce)), block.timestamp);
    }

    function _reveal(address who, uint256 price) internal {
        bytes32 nonce = _commit(who, price);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(who);
        cu.updatePrices(ASSET, price, nonce);
    }

    function _tryReveal(address who, uint256 price) internal returns (bool ok) {
        bytes32 nonce = _commit(who, price);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(who);
        try cu.updatePrices(ASSET, price, nonce) {
            ok = true;
        } catch {
            ok = false;
        }
    }

    /// @dev 0x3b33's cooldown: a transfer to a typo is taken back and restarted to the multisig, which
    ///      accepts. The owner levers (revokeRole included) stay frozen for 7 days.
    function _cooldown() internal returns (uint256 until) {
        vm.startPrank(admin);
        cu.transferOwnership(makeAddr("typo"));
        cu.transferOwnership(address(0));
        cu.transferOwnership(ms);
        vm.stopPrank();
        vm.prank(ms);
        cu.acceptOwnership();
        until = cu.handoverCooldownUntil();
        assertGt(until, block.timestamp + 6 days, "7-day cooldown");
    }

    /// @notice The attack inverted. The hostile publisher re-reveals the old price every 50 minutes and the
    ///         honest anchor publisher's band-edge step is refused (half-band rule). It suspends the
    ///         publisher, which then cannot commit, nor reveal the commitment it made before; the anchor
    ///         publisher follows the 40% fall in 17 steps within 2 h 41 min of the first, the index fresh at
    ///         every step, and carol, underwater at the real price, becomes liquidatable and is liquidated.
    function test_Finding30f_anchorPublisherSuspendsHostilePublisherAndFollowsTheFall() public {
        uint256 until = _cooldown();
        vm.prank(ms);
        vm.expectRevert(PENDING);
        cu.revokeRole(pub);

        address carol = makeAddr("carol");
        fundAndDeposit(carol, 30_000 * USDC_UNIT);
        openWithMargin(carol, ETH_PERP, true, ethQty(2), 0, 1400 * USDC_UNIT);
        openShortPosition(bob, ethQty(20), 0);

        uint256 p0 = INITIAL_ETH_PRICE;
        uint256 real = 1200 * PRICE_PRECISION;
        uint256 interval = cu.HANDOVER_ANCHOR_STEP_INTERVAL();

        uint256 bps = cu.maxPriceMoveBps();
        // the pin still works until the suspension: a band-edge step is refused
        for (uint256 i = 0; i < 3; i++) {
            _reveal(pub, p0);
            vm.warp(vm.getBlockTimestamp() + 50 minutes);
        }
        _reveal(pub, p0);
        vm.warp(vm.getBlockTimestamp() + interval);
        assertFalse(_tryReveal(ms, p0 - p0 * bps / 10_000), "pinned before the suspension");

        // the hostile publisher holds a commitment when it is suspended
        vm.warp(vm.getBlockTimestamp() + interval);
        bytes32 hostileNonce = _commit(pub, p0);
        vm.prank(ms);
        cu.suspendPublisher(pub);
        assertEq(cu.suspendedInWindow(pub), cu.handoverWindow());
        assertEq(cu.publisherCount(), 1, "suspension keeps the role and the count");
        assertTrue(cu.allowedRoles(pub));

        uint256 start = vm.getBlockTimestamp();
        uint256 steps;
        uint256 firstLiquidatableAt;
        while (cu.ownerAnchorPrices(ASSET) > real) {
            uint256 a = cu.ownerAnchorPrices(ASSET);
            uint256 edge = a - a * bps / 10_000;
            if (edge < real) edge = real;
            if (vm.getBlockTimestamp() + 1 < cu.anchorMovedAt(ASSET) + interval) {
                vm.warp(cu.anchorMovedAt(ASSET) + interval - 1);
            }
            _reveal(ms, edge);
            steps++;
            assertEq(adapter.getPrice(), edge, "the anchor publisher's reveal is the index");
            assertTrue(cu.publisherSuspended(pub, ASSET));
            if (steps == 1) {
                // neither its earlier commitment nor a new one goes through
                vm.prank(pub);
                vm.expectRevert(CuOracle.PublisherIsSuspended.selector);
                cu.updatePrices(ASSET, p0, hostileNonce);
                vm.prank(pub);
                vm.expectRevert(CuOracle.PublisherIsSuspended.selector);
                cu.commitPrice(ASSET, keccak256(abi.encodePacked(p0, bytes32(uint256(7)))), block.timestamp);
                // and it cannot lift its own suspension
                vm.prank(pub);
                vm.expectRevert(CuOracle.NotAnchorPublisherInWindow.selector);
                cu.suspendPublisher(pub);
            }
            if (firstLiquidatableAt == 0 && clearingHouse.isLiquidatable(carol, ETH_PERP)) {
                firstLiquidatableAt = vm.getBlockTimestamp();
            }
        }
        assertEq(steps, 27, "27 steps for a 40% fall");
        assertLe(vm.getBlockTimestamp() - start, 26 * interval + 60, "reached within 4h21m of the first step");
        assertLt(vm.getBlockTimestamp(), until, "inside the cooldown");
        assertTrue(clearingHouse.isLiquidatable(carol, ETH_PERP), "carol liquidatable");
        assertTrue(firstLiquidatableAt != 0 && firstLiquidatableAt - start <= 26 * interval + 60);
        vm.prank(liquidator);
        clearingHouse.liquidate(carol, ETH_PERP, ethQty(2), 0);

        // the anchor publisher keeps the index fresh at the new price, the publisher stays out
        for (uint256 i = 0; i < 6; i++) {
            vm.warp(vm.getBlockTimestamp() + 40 minutes);
            _reveal(ms, real);
            assertEq(adapter.getPrice(), real);
            vm.prank(pub);
            vm.expectRevert(CuOracle.PublisherIsSuspended.selector);
            cu.commitPrice(ASSET, keccak256("x"), block.timestamp);
        }
    }

    /// @notice Only the accepted anchor publisher may suspend, only a granted publisher other than itself,
    ///         and only in a handover window. The suspension ends with the window: after the acceptance the
    ///         publisher publishes again and its price counts, and a later window starts with none.
    function test_Finding30f_suspensionOnlyByTheAnchorPublisherInAWindow() public {
        vm.prank(ms);
        vm.expectRevert(CuOracle.NotAnchorPublisherInWindow.selector);
        cu.suspendPublisher(pub);

        address newOwner = makeAddr("newOwner");
        vm.prank(admin);
        cu.transferOwnership(newOwner);

        address[3] memory others = [pub, admin, makeAddr("stranger")];
        for (uint256 i = 0; i < others.length; i++) {
            vm.prank(others[i]);
            vm.expectRevert(CuOracle.NotAnchorPublisherInWindow.selector);
            cu.suspendPublisher(pub);
        }
        vm.prank(ms);
        vm.expectRevert(CuOracle.RoleNotGranted.selector);
        cu.suspendPublisher(makeAddr("notAPublisher"));
        vm.prank(ms);
        vm.expectRevert(CuOracle.RoleNotGranted.selector);
        cu.suspendPublisher(ms);

        vm.prank(ms);
        cu.suspendPublisher(pub);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        _reveal(ms, INITIAL_ETH_PRICE);
        vm.prank(pub);
        vm.expectRevert(CuOracle.PublisherIsSuspended.selector);
        cu.commitPrice(ASSET, keccak256("x"), block.timestamp);

        // the window ends with the acceptance: normal role management resumes, the suspension is gone
        vm.prank(newOwner);
        cu.acceptOwnership();
        assertFalse(cu.publisherSuspended(pub, ASSET));
        vm.warp(vm.getBlockTimestamp() + 1);
        _reveal(pub, INITIAL_ETH_PRICE + INITIAL_ETH_PRICE / 100);
        vm.prank(ms);
        vm.expectRevert(CuOracle.NotAnchorPublisherInWindow.selector);
        cu.suspendPublisher(pub);

        // a later window starts with no publisher suspended, and the publisher's price pins again
        vm.prank(newOwner);
        cu.confirmAnchorPublisher(ms);
        vm.prank(newOwner);
        cu.transferOwnership(makeAddr("next"));
        assertFalse(cu.publisherSuspended(pub, ASSET));
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        _reveal(pub, INITIAL_ETH_PRICE);
        vm.warp(vm.getBlockTimestamp() + 1);
        assertFalse(_tryReveal(ms, INITIAL_ETH_PRICE - INITIAL_ETH_PRICE * cu.maxPriceMoveBps() / 10_000), "half-band rule again");
    }

    /// @notice A suspension never leaves the asset without prices: if the anchor publisher stops keeping it
    ///         current for over HANDOVER_PUBLISHER_PRICE_TTL, the suspended publisher may publish within the
    ///         band again, but its price still does not bound the anchor publisher.
    function test_Finding30f_suspensionNeverStrandsTheIndex() public {
        vm.prank(admin);
        cu.transferOwnership(makeAddr("newOwner"));
        vm.prank(ms);
        cu.suspendPublisher(pub);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        _reveal(ms, INITIAL_ETH_PRICE);
        assertTrue(cu.publisherSuspended(pub, ASSET));

        vm.warp(vm.getBlockTimestamp() + cu.HANDOVER_PUBLISHER_PRICE_TTL() + 1);
        assertFalse(cu.publisherSuspended(pub, ASSET));
        _reveal(pub, INITIAL_ETH_PRICE);
        assertEq(adapter.getPrice(), INITIAL_ETH_PRICE);

        // a full band away from the suspended publisher's fresh price is accepted
        vm.warp(vm.getBlockTimestamp() + 1);
        uint256 step = INITIAL_ETH_PRICE - INITIAL_ETH_PRICE * cu.maxPriceMoveBps() / 10_000;
        assertTrue(_tryReveal(ms, step), "suspended publisher's price does not pin");
        assertTrue(cu.publisherSuspended(pub, ASSET), "in force again once the anchor publisher publishes");
    }

    /// @notice A hostile anchor publisher that suspends the honest publisher gains nothing beyond its
    ///         worst case with a silent publisher: one band per interval, and never beyond
    ///         maxHandoverDriftBps (50%) of the window-start anchor for the rest of the window.
    function test_Finding30f_hostileAnchorPublisherSuspendingIsBoundedByTheDriftCap() public {
        uint256 until = _cooldown();
        vm.prank(ms);
        cu.suspendPublisher(pub);
        uint256 startAnchor = cu.ownerAnchorPrices(ASSET);
        uint256 floor = startAnchor / 2;
        uint256 interval = cu.HANDOVER_ANCHOR_STEP_INTERVAL();

        // more than one band in one reveal is refused
        vm.warp(vm.getBlockTimestamp() + interval);
        assertFalse(_tryReveal(ms, startAnchor * 96 / 100));

        uint256 bps = cu.maxPriceMoveBps();
        uint256 steps;
        while (true) {
            vm.warp(vm.getBlockTimestamp() + interval);
            uint256 a = cu.ownerAnchorPrices(ASSET);
            uint256 next = a - a * bps / 10_000;
            if (next < floor) break;
            _reveal(ms, next);
            steps++;
        }
        assertEq(steps, 36, "36 band steps before the cap");
        uint256 a2 = cu.ownerAnchorPrices(ASSET);
        uint256 over = a2 - a2 * bps / 10_000;
        bytes32 nonce = _commit(ms, over);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(ms);
        vm.expectRevert(abi.encodeWithSelector(CuOracle.HandoverDriftTooLarge.selector, startAnchor, over));
        cu.updatePrices(ASSET, over, nonce);
        _reveal(ms, floor);

        // nothing lower for the rest of the window, with the honest publisher suspended throughout
        while (vm.getBlockTimestamp() + 2 hours < until) {
            vm.warp(vm.getBlockTimestamp() + 2 hours);
            assertFalse(_tryReveal(ms, floor - 1));
            _reveal(ms, floor);
            assertGe(cu.ownerAnchorPrices(ASSET), floor);
            assertGe(adapter.getPrice(), floor, "index within the cap");
        }
        assertEq(cu.handoverWindowAnchor(ASSET), startAnchor);
    }
}
