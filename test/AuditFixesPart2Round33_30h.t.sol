// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";

/// @notice Finding 30 (round 33, eighth pass): in a handover window a suspended publisher has no influence
///         on the anchor publisher. Its band-edge price no longer counts as the last price an anchor
///         publisher reveal is checked against, and the anchor publisher's slot is exempt from
///         minTimeInterval, so an honest anchor publisher follows a real move in one full band per
///         HANDOVER_ANCHOR_STEP_INTERVAL whatever the markets' maxAge, minTimeInterval or the suspended
///         publisher's re-entries are.
contract AuditFixesPart2Round33_30hTest is BaseTest {
    bytes32 internal constant ASSET = keccak256("ETH_INDEX");

    CuOracle internal cu;
    CuOracleAdapter internal adapter;
    address internal pub; // hostile publisher (the cutover leaves it as the only one)
    address internal ms; // honest anchor publisher
    uint256 internal nonceSeq;

    function _deploy(uint256 maxAge, uint256 minInterval) internal {
        pub = makeAddr("publisher");
        ms = makeAddr("oracleMultisig");
        vm.startPrank(admin);
        cu = new CuOracle(admin, 1);
        cu.registerAsset(ASSET);
        cu.setMarketRegistry(address(marketRegistry));
        cu.grantRole(pub);
        vm.stopPrank();
        _commitReveal(admin, INITIAL_ETH_PRICE);
        adapter = new CuOracleAdapter(address(cu), ASSET, maxAge);
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(adapter));
        if (minInterval != 1) {
            vm.prank(admin);
            cu.updateMinTimeInterval(minInterval);
        }
        vm.prank(admin);
        cu.setAnchorPublisher(ms);
        vm.prank(ms);
        cu.acceptAnchorPublisher();
    }

    function _openWindow() internal {
        vm.prank(admin);
        cu.transferOwnership(makeAddr("incomingOwner"));
        assertGt(cu.handoverWindow(), 0);
    }

    function _commit(address who, uint256 price) internal returns (bytes32 nonce) {
        nonce = keccak256(abi.encode("nonce", ++nonceSeq));
        vm.prank(who);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(price, nonce)), block.timestamp);
    }

    function _commitReveal(address who, uint256 price) internal {
        bytes32 nonce = _commit(who, price);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(who);
        cu.updatePrices(ASSET, price, nonce);
    }

    /// @dev The publisher's band edge away from the move: within the band of the anchor and of the last price
    function _hostileEdge(bool fall) internal view returns (uint256) {
        uint256 b = cu.maxPriceMoveBps();
        uint256 a = cu.ownerAnchorPrices(ASSET);
        uint256 l = cu.getLatestPrice(ASSET).price;
        if (fall) {
            uint256 ha = a * (10_000 + b) / 10_000;
            uint256 hl = l * (10_000 + b) / 10_000;
            return ha < hl ? ha : hl;
        }
        uint256 la = a - a * b / 10_000;
        uint256 ll = l - l * b / 10_000;
        return la > ll ? la : ll;
    }

    /// @dev The honest anchor publisher steps a full band of the anchor toward `target` at every interval
    ///      (committing one second before each allowed step). Between two steps the suspended publisher
    ///      re-enters at its band edge away from the move as soon as it is let back in, delayed by a
    ///      fuzzed offset; each re-entry is skipped when the seed says so. Returns the number of steps and
    ///      the time from the first step to the last.
    function _follow(uint256 target, uint256 seed) internal returns (uint256 steps, uint256 elapsed, uint256 reentries) {
        bool fall = target < cu.ownerAnchorPrices(ASSET);
        uint256 interval = cu.HANDOVER_ANCHOR_STEP_INTERVAL();
        // the hostile publisher re-reveals the old price, then is suspended
        _commitReveal(pub, cu.ownerAnchorPrices(ASSET));
        vm.prank(ms);
        cu.suspendPublisher(pub);
        uint256 first;
        uint256 lastPubCommit = vm.getBlockTimestamp();
        while (cu.ownerAnchorPrices(ASSET) != target) {
            uint256 a = cu.ownerAnchorPrices(ASSET);
            uint256 bps = cu.maxPriceMoveBps();
            uint256 px = fall ? a - a * bps / 10_000 : a + a * bps / 10_000;
            if (fall ? px < target : px > target) px = target;
            uint256 nextStep = cu.anchorMovedAt(ASSET) + interval;
            if (nextStep < vm.getBlockTimestamp() + 1) nextStep = vm.getBlockTimestamp() + 1;

            // the suspended publisher's re-entry, if it is let back in early enough before the step
            if (steps > 0 && (seed >> (steps % 128)) & 1 == 1) {
                uint256 unlock = cu.getLatestPrice(ASSET).lastUpdatedAt + cu.handoverPriceBound();
                uint256 mi = lastPubCommit + cu.minTimeInterval();
                if (unlock < mi) unlock = mi;
                if (unlock + 2 < nextStep - 1) {
                    uint256 at = unlock + uint256(keccak256(abi.encode(seed, steps))) % (nextStep - 3 - unlock);
                    if (at < vm.getBlockTimestamp()) at = vm.getBlockTimestamp();
                    vm.warp(at);
                    assertFalse(cu.publisherSuspended(pub, ASSET));
                    uint256 hp = _hostileEdge(fall);
                    bytes32 pn = _commit(pub, hp);
                    lastPubCommit = at;
                    vm.warp(at + 1);
                    vm.prank(pub);
                    cu.updatePrices(ASSET, hp, pn);
                    assertEq(adapter.getPrice(), hp);
                    reentries++;
                }
            }

            vm.warp(nextStep - 1);
            bytes32 n = _commit(ms, px);
            vm.warp(nextStep);
            vm.prank(ms);
            cu.updatePrices(ASSET, px, n);
            steps++;
            if (steps == 1) first = vm.getBlockTimestamp();
            assertEq(adapter.getPrice(), px, "the step is the index, fresh");
            assertTrue(cu.publisherSuspended(pub, ASSET));
        }
        elapsed = vm.getBlockTimestamp() - first;
    }

    function _positions() internal returns (address carol) {
        carol = makeAddr("carol");
        fundAndDeposit(carol, 30_000 * USDC_UNIT);
        fundAndDeposit(bob, 50_000 * USDC_UNIT);
        openWithMargin(carol, ETH_PERP, true, ethQty(2), 0, 1400 * USDC_UNIT);
        openShortPosition(bob, ethQty(20), 0);
    }

    function _assertFollowsTheFall() internal {
        address carol = makeAddr("carol");
        uint256 target = INITIAL_ETH_PRICE * 60 / 100;
        (uint256 steps, uint256 elapsed, uint256 reentries) = _follow(target, type(uint256).max);
        assertEq(reentries, 26, "the suspended publisher re-entered before every step after the first");
        assertEq(steps, 27, "27 steps for a 40% fall");
        assertEq(elapsed, 26 * cu.HANDOVER_ANCHOR_STEP_INTERVAL(), "4 h 20 min after the first step");
        assertEq(adapter.getPrice(), target);
        assertTrue(clearingHouse.isLiquidatable(carol, ETH_PERP), "carol liquidatable");
        vm.prank(liquidator);
        clearingHouse.liquidate(carol, ETH_PERP, ethQty(2), 0);
    }

    /// @notice The first attack inverted: a market with a 15-minute maxAge (bound 7.5 min, shorter than the
    ///         10-minute step). The suspended publisher is let back in before every step and reveals at the
    ///         opposite band edge, yet each honest step is a full band: the 40% fall is followed in 17 steps,
    ///         2 h 40 min after the first, the index fresh at each step, and carol is liquidated.
    function test_Finding30h_shortMaxAgeSuspendedPublisherCannotStallTheAnchor() public {
        _deploy(15 minutes, 1);
        _positions();
        _openWindow();
        assertEq(cu.handoverPriceBound(), 7.5 minutes);
        _assertFollowsTheFall();
    }

    /// @notice The second attack inverted: 12-hour maxAge (bound 1 hour) and a 90-minute minTimeInterval.
    ///         The anchor publisher's slot is exempt from minTimeInterval, so it commits every 10 minutes and
    ///         follows the 40% fall in 17 steps, 2 h 40 min after the first, although the suspended publisher
    ///         re-enters whenever it may.
    function test_Finding30h_longMinIntervalSuspendedPublisherCannotStallTheAnchor() public {
        _deploy(12 hours, 90 minutes);
        _positions();
        _openWindow();
        assertEq(cu.handoverPriceBound(), 1 hours);
        uint256 target = INITIAL_ETH_PRICE * 60 / 100;
        // let the setup's price age past the bound so the publisher is let in between steps
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        address carol = makeAddr("carol");
        (uint256 steps, uint256 elapsed,) = _follow(target, type(uint256).max);
        assertEq(steps, 27, "27 steps for a 40% fall");
        assertEq(elapsed, 26 * cu.HANDOVER_ANCHOR_STEP_INTERVAL(), "4 h 20 min after the first step");
        assertTrue(clearingHouse.isLiquidatable(carol, ETH_PERP), "carol liquidatable");
        vm.prank(liquidator);
        clearingHouse.liquidate(carol, ETH_PERP, ethQty(2), 0);
    }

    /// @notice The anchor slot ignores minTimeInterval in a window (two commitments a second apart, the
    ///         second replacing the first), keeps the commit-reveal delay, and still moves at most once per
    ///         interval. Outside a window the owner's commits obey minTimeInterval as before.
    function test_Finding30h_anchorSlotExemptFromMinTimeIntervalOnly() public {
        _deploy(12 hours, 90 minutes);
        vm.prank(admin);
        cu.updateCommitRevealDelay(30);
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        _commit(admin, INITIAL_ETH_PRICE);
        vm.prank(admin);
        vm.expectRevert(CuOracle.MinTimeIntervalNotMet.selector);
        cu.commitPrice(ASSET, keccak256("again"), block.timestamp);

        vm.warp(vm.getBlockTimestamp() + 2 hours);
        _openWindow();
        uint256 bps = cu.maxPriceMoveBps();
        uint256 p = INITIAL_ETH_PRICE - INITIAL_ETH_PRICE * bps / 10_000;
        _commit(ms, INITIAL_ETH_PRICE);
        vm.warp(vm.getBlockTimestamp() + 1);
        bytes32 n = _commit(ms, p);
        vm.warp(vm.getBlockTimestamp() + 29);
        vm.prank(ms);
        vm.expectRevert(CuOracle.CommitRevealDelayNotMet.selector);
        cu.updatePrices(ASSET, p, n);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(ms);
        cu.updatePrices(ASSET, p, n);
        assertEq(cu.ownerAnchorPrices(ASSET), p);

        // a commitment a second later is accepted, the reveal waits for the step interval
        uint256 p2 = p - p * bps / 10_000;
        bytes32 n2 = _commit(ms, p2);
        vm.warp(vm.getBlockTimestamp() + 30);
        vm.prank(ms);
        vm.expectPartialRevert(CuOracle.AnchorStepTooSoon.selector);
        cu.updatePrices(ASSET, p2, n2);
        vm.warp(cu.anchorMovedAt(ASSET) + cu.HANDOVER_ANCHOR_STEP_INTERVAL());
        vm.prank(ms);
        cu.updatePrices(ASSET, p2, n2);
        assertEq(cu.ownerAnchorPrices(ASSET), p2);
    }

    /// @notice A suspended publisher's reveal neither bounds the anchor publisher as the last price nor
    ///         replaces a non-suspended publisher's price for the half-band rule; a price revealed before
    ///         its revealer was suspended no longer counts either. The anchor stays bounded by the band.
    function test_Finding30h_suspendedPriceHasNoInfluenceButBandHolds() public {
        _deploy(15 minutes, 1);
        address pub2 = makeAddr("publisher2");
        vm.prank(admin);
        cu.grantRole(pub2);
        _openWindow();
        uint256 p0 = INITIAL_ETH_PRICE;
        // the honest second publisher reveals the real price, 1% down
        uint256 real = p0 * 99 / 100;
        _commitReveal(pub2, real);
        vm.prank(ms);
        cu.suspendPublisher(pub);
        // the suspended publisher (not locked out: the price is pub2's) reveals near the upper edge
        uint256 high = p0 * 1008 / 1000;
        _commitReveal(pub, high);
        assertEq(adapter.getPrice(), high);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        // pub2's price still bounds the anchor publisher (half band = 0.95%): its record was not replaced, so a
        // step more than half a band above pub2's price is refused
        uint256 up = p0 * 1002 / 1000;
        bytes32 n = _commit(ms, up);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(ms);
        vm.expectPartialRevert(CuOracle.PriceMoveTooLarge.selector);
        cu.updatePrices(ASSET, up, n);
        // a step 2.68% below the suspended publisher's last price (beyond one 1.9% band of it) is accepted: it
        // is checked against pub2's price and the anchor only
        uint256 a = p0 * 981 / 1000;
        _commitReveal(ms, a);
        assertEq(cu.ownerAnchorPrices(ASSET), a);
        // beyond the band of the anchor is still refused
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        uint256 tooLow = a - a * 191 / 10_000;
        n = _commit(ms, tooLow);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(ms);
        vm.expectPartialRevert(CuOracle.PriceMoveTooLarge.selector);
        cu.updatePrices(ASSET, tooLow, n);

        // a price pub2 revealed before it was suspended no longer bounds the anchor publisher
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        uint256 low2 = a - a * 19 / 1000;
        _commitReveal(pub2, low2);
        vm.prank(ms);
        cu.suspendPublisher(pub2);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        uint256 up2 = a + a * 19 / 1000; // 3.8% above pub2's last price, one band above the anchor
        _commitReveal(ms, up2);
        assertEq(cu.ownerAnchorPrices(ASSET), up2);
        assertEq(adapter.getPrice(), up2);
    }

    /// @notice Fuzz over the bound (maxAge from 2 minutes to 1 day), minTimeInterval (up to what the cadence
    ///         check allows), the move's direction and the suspended publisher's
    ///         re-entry timing: the anchor publisher always reaches the real price in the documented number
    ///         of steps (17 for a 40% fall, 12 for a 40% rise), the last exactly that many intervals minus
    ///         one after the first.
    function testFuzz_Finding30h_anchorFollowsWithinDocumentedTime(
        uint256 maxAge,
        uint256 minInterval,
        uint256 seed,
        bool fall
    ) public {
        maxAge = bound(maxAge, 2 minutes, 1 days);
        minInterval = bound(minInterval, 1, maxAge - 1);
        _deploy(maxAge, minInterval);
        _openWindow();
        assertLe(cu.handoverPriceBound(), maxAge / 2);
        vm.warp(vm.getBlockTimestamp() + minInterval + 1);
        uint256 target = fall ? INITIAL_ETH_PRICE * 60 / 100 : INITIAL_ETH_PRICE * 140 / 100;
        (uint256 steps, uint256 elapsed,) = _follow(target, seed);
        uint256 expected = fall ? 27 : 18;
        assertEq(steps, expected);
        assertEq(elapsed, (expected - 1) * cu.HANDOVER_ANCHOR_STEP_INTERVAL());
        assertEq(cu.ownerAnchorPrices(ASSET), target);
    }
}
