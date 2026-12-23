// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";

/// @notice Finding 30 (round 33, ninth pass): in a handover window an anchor publisher reveal at exactly the
///         current anchor (a refresh) does not move the anchor, so it is exempt from
///         HANDOVER_ANCHOR_STEP_INTERVAL and does not restart it. With a silent publisher and an adapter
///         maxAge shorter than the step interval the anchor publisher keeps the index fresh, while a move
///         still needs the full interval since the last move.
contract AuditFixesPart2Round33_30iTest is BaseTest {
    bytes32 internal constant ASSET = keccak256("ETH_INDEX");

    CuOracle internal cu;
    CuOracleAdapter internal adapter;
    address internal pub; // the only publisher, silent in the window
    address internal ms; // honest anchor publisher
    uint256 internal nonceSeq;

    function _deploy(uint256 maxAge) internal {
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

    function _expectRevealReverts(address who, uint256 price, bytes memory err) internal {
        bytes32 nonce = _commit(who, price);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(who);
        vm.expectRevert(err);
        cu.updatePrices(ASSET, price, nonce);
    }

    /// @notice The attack inverted: 5-minute maxAge, the publisher's last reveal opens the window and then it
    ///         falls silent. The honest anchor publisher refreshes the anchor every 4 minutes; sampled every
    ///         30 s over 13 step intervals (with one real band step in the middle, after which it refreshes at
    ///         the new anchor) the adapter always returns a price, and alice closes at the end.
    function test_Finding30i_refreshesKeepTheIndexFreshWithASilentPublisher() public {
        _deploy(5 minutes);
        fundAndDeposit(alice, 30_000 * USDC_UNIT);
        openWithMargin(alice, ETH_PERP, true, ethQty(1), 0, 1000 * USDC_UNIT);

        _openWindow();
        _commitReveal(pub, INITIAL_ETH_PRICE);
        uint256 movedAt = cu.anchorMovedAt(ASSET);

        uint256 interval = cu.HANDOVER_ANCHOR_STEP_INTERVAL();
        uint256 start = vm.getBlockTimestamp();
        uint256 end = start + 13 * interval;
        uint256 nextRefresh = start + 4 minutes;
        uint256 anchor = cu.ownerAnchorPrices(ASSET);
        bool moved;
        uint256 samples;
        uint256 refreshes;
        for (uint256 t = start + 30; t <= end; t += 30) {
            if (t >= nextRefresh) {
                vm.warp(nextRefresh);
                uint256 price = anchor;
                // one real band step down in the middle of the window, a full interval after the last move
                if (!moved && t >= start + 6 * interval) {
                    price = anchor - anchor * cu.maxPriceMoveBps() / cu.BPS_DENOMINATOR();
                    moved = true;
                }
                _commitReveal(ms, price);
                if (price == anchor) {
                    refreshes++;
                    assertEq(cu.anchorMovedAt(ASSET), movedAt, "a refresh leaves the step clock alone");
                } else {
                    movedAt = vm.getBlockTimestamp();
                    assertEq(cu.anchorMovedAt(ASSET), movedAt, "a move restarts the step clock");
                    anchor = price;
                }
                nextRefresh = vm.getBlockTimestamp() - 1 + 4 minutes;
            }
            vm.warp(t);
            assertEq(adapter.getPrice(), anchor, "the index is never stale");
            samples++;
        }
        assertTrue(moved);
        assertGt(refreshes, 30);
        assertEq(samples, 13 * interval / 30);

        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, ethQty(1), 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0);
    }

    /// @notice A refresh cannot be turned into a faster move: refreshes in between never move the next step
    ///         earlier, a price a single wei off the anchor is a move and needs the interval, and a move lands
    ///         exactly HANDOVER_ANCHOR_STEP_INTERVAL after the previous move.
    function test_Finding30i_refreshIsNotAStepAndMovesStillNeedTheInterval() public {
        _deploy(5 minutes);
        _openWindow();
        uint256 interval = cu.HANDOVER_ANCHOR_STEP_INTERVAL();
        vm.warp(cu.anchorMovedAt(ASSET) + interval);

        // first move
        uint256 p0 = cu.ownerAnchorPrices(ASSET);
        uint256 p1 = p0 - p0 * cu.maxPriceMoveBps() / cu.BPS_DENOMINATOR();
        bytes32 n = _commit(ms, p1);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(ms);
        cu.updatePrices(ASSET, p1, n);
        uint256 t0 = vm.getBlockTimestamp();
        assertEq(cu.anchorMovedAt(ASSET), t0);

        // a refresh right after the move, and again a minute later
        _commitReveal(ms, p1);
        assertEq(cu.anchorMovedAt(ASSET), t0);
        vm.warp(t0 + 1 minutes);
        _commitReveal(ms, p1);
        assertEq(cu.anchorMovedAt(ASSET), t0);
        assertEq(cu.ownerAnchorPrices(ASSET), p1);

        // a move (even a single wei, either way) before the interval is refused, with the step clock of the move
        vm.warp(t0 + 6 minutes);
        bytes memory tooSoon = abi.encodeWithSelector(CuOracle.AnchorStepTooSoon.selector, t0 + interval);
        _expectRevealReverts(ms, p1 - 1, tooSoon);
        _expectRevealReverts(ms, p1 + 1, tooSoon);
        uint256 p2 = p1 - p1 * cu.maxPriceMoveBps() / cu.BPS_DENOMINATOR();
        _expectRevealReverts(ms, p2, tooSoon);

        // a refresh a second before the interval does not push the next move back
        vm.warp(t0 + interval - 2);
        _commitReveal(ms, p1);
        assertEq(cu.anchorMovedAt(ASSET), t0);

        // the move lands exactly at the interval
        n = _commit(ms, p2);
        vm.warp(t0 + interval);
        vm.prank(ms);
        cu.updatePrices(ASSET, p2, n);
        assertEq(cu.ownerAnchorPrices(ASSET), p2);
        assertEq(cu.anchorMovedAt(ASSET), t0 + interval);
        assertEq(adapter.getPrice(), p2);

        // and a refresh is still bounded by the band: it cannot carry a move beyond one band either
        vm.warp(t0 + 2 * interval);
        uint256 far = p2 - p2 * (cu.maxPriceMoveBps() + 1) / cu.BPS_DENOMINATOR();
        _expectRevealReverts(ms, far, abi.encodeWithSelector(CuOracle.PriceMoveTooLarge.selector, p2, far));
    }

    /// @notice A refresh keeps the other anchor-slot bounds: the commit-reveal delay, the handoverPriceBound()
    ///         commitment age, and the half-band rule against a publisher that last revealed more than half a
    ///         band from the anchor (lifted by suspending it). A suspended publisher stays out only while the
    ///         refreshed price is younger than handoverPriceBound(), and is let back in after that.
    function test_Finding30i_refreshKeepsTheOtherBounds() public {
        _deploy(5 minutes);
        _openWindow();
        uint256 anchor = cu.ownerAnchorPrices(ASSET);
        uint256 bound = cu.handoverPriceBound();
        assertEq(bound, 2.5 minutes);

        // commit-reveal delay
        bytes32 n = _commit(ms, anchor);
        vm.prank(ms);
        vm.expectRevert(CuOracle.CommitRevealDelayNotMet.selector);
        cu.updatePrices(ASSET, anchor, n);
        // a commitment older than handoverPriceBound() cannot be revealed as a refresh
        vm.warp(vm.getBlockTimestamp() + bound + 1);
        vm.prank(ms);
        vm.expectRevert(CuOracle.CommitExpired.selector);
        cu.updatePrices(ASSET, anchor, n);

        // the publisher reveals at the band edge and falls silent: a refresh at the anchor is beyond half a band
        uint256 edge = anchor + anchor * cu.maxPriceMoveBps() / cu.BPS_DENOMINATOR();
        _commitReveal(pub, edge);
        vm.warp(vm.getBlockTimestamp() + 1);
        _expectRevealReverts(ms, anchor, abi.encodeWithSelector(CuOracle.PriceMoveTooLarge.selector, edge, anchor));

        // the anchor publisher suspends it, then refreshes freely
        vm.prank(ms);
        cu.suspendPublisher(pub);
        _commitReveal(ms, anchor);
        uint256 stamp = cu.getLatestPrice(ASSET).lastUpdatedAt;
        assertEq(adapter.getPrice(), anchor);
        assertTrue(cu.publisherSuspended(pub, ASSET));
        // the lockout runs on the refreshed price's stamp only
        vm.warp(stamp + bound - 1);
        assertTrue(cu.publisherSuspended(pub, ASSET));
        vm.warp(stamp + bound);
        assertFalse(cu.publisherSuspended(pub, ASSET));
        _commitReveal(pub, anchor);
        assertEq(adapter.getPrice(), anchor);
    }
}
