// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";

/// @notice In a handover window a suspended publisher is locked out only while the asset's price is the anchor
///         publisher's and younger than handoverPriceBound(), and the anchor publisher cannot land a price
///         older than that bound, so no single key can keep the index stale.
contract AuditFixesPart2Round33_30gTest is BaseTest {
    bytes32 internal constant ASSET = keccak256("ETH_INDEX");
    uint256 internal constant MAX_AGE = 1 hours;

    CuOracle internal cu;
    CuOracleAdapter internal adapter;
    address internal pub;
    address internal ms;
    address internal evil;
    uint256 internal nonceSeq;

    function setUp() public override {
        super.setUp();
        pub = makeAddr("publisher");
        ms = makeAddr("oracleMultisig");
        evil = makeAddr("retiringSecondKey");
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
        fundAndDeposit(alice, 50_000 * USDC_UNIT);
        vm.prank(admin);
        cu.setAnchorPublisher(evil);
        vm.prank(evil);
        cu.acceptAnchorPublisher();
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

    function _startCooldown() internal returns (uint256 until) {
        vm.startPrank(admin);
        cu.transferOwnership(makeAddr("typo"));
        cu.transferOwnership(address(0));
        cu.transferOwnership(ms);
        vm.stopPrank();
        vm.prank(ms);
        cu.acceptOwnership();
        until = cu.handoverCooldownUntil();
    }

    function _age() internal view returns (uint256) {
        return vm.getBlockTimestamp() - cu.getLatestPrice(ASSET).lastUpdatedAt;
    }

    function _tryCommit(address who, uint256 price) internal returns (bool ok, bytes32 nonce) {
        nonce = keccak256(abi.encode("nonce", ++nonceSeq));
        vm.prank(who);
        try cu.commitPrice(ASSET, keccak256(abi.encodePacked(price, nonce))) {
            ok = true;
        } catch {}
    }

    function _tryUpdate(address who, uint256 price, bytes32 nonce) internal returns (bool ok) {
        vm.prank(who);
        try cu.updatePrices(ASSET, price, nonce) {
            ok = true;
        } catch {}
    }

    /// @notice The bound is half of the smallest adapter maxAge (1h) and never above the TTL
    function test_Finding30g_boundFollowsSmallestMaxAge() public view {
        assertEq(cu.handoverPriceBound(), MAX_AGE / 2);
        assertLe(cu.handoverPriceBound(), cu.HANDOVER_PUBLISHER_PRICE_TTL());
    }

    /// @notice The attack's pre-aged reveal (commit, wait 59:59, reveal) is refused in the window; the
    ///         latest the anchor publisher can reveal is at the bound, which leaves the publisher free
    function test_Finding30g_preAgedAnchorRevealRefused() public {
        openLongPosition(alice, ethQty(1), type(uint256).max);
        _startCooldown();
        _reveal(pub, INITIAL_ETH_PRICE);
        vm.prank(evil);
        cu.suspendPublisher(pub);
        uint256 bound = cu.handoverPriceBound();

        bytes32 n = _commit(evil, INITIAL_ETH_PRICE);
        uint256 c = vm.getBlockTimestamp();
        vm.warp(c + cu.HANDOVER_PUBLISHER_PRICE_TTL() - 1);
        vm.prank(evil);
        vm.expectRevert(CuOracle.CommitExpired.selector);
        cu.updatePrices(ASSET, INITIAL_ETH_PRICE, n);

        vm.warp(c + bound + 1);
        vm.prank(evil);
        vm.expectRevert(CuOracle.CommitExpired.selector);
        cu.updatePrices(ASSET, INITIAL_ETH_PRICE, n);

        // revealed exactly at the bound: accepted, but the publisher is not locked out by it
        n = _commit(evil, INITIAL_ETH_PRICE);
        c = vm.getBlockTimestamp();
        vm.warp(c + bound);
        vm.prank(evil);
        cu.updatePrices(ASSET, INITIAL_ETH_PRICE, n);
        assertEq(cu.getLatestPrice(ASSET).lastUpdatedAt, c);
        assertFalse(cu.publisherSuspended(pub, ASSET), "price already at the bound");
        _reveal(pub, INITIAL_ETH_PRICE);
        assertEq(adapter.getPrice(), INITIAL_ETH_PRICE);
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, ethQty(1), 0, block.timestamp);
    }

    /// @notice A fresh anchor price still locks the suspended publisher out, but only until the price is
    ///         handoverPriceBound() old
    function test_Finding30g_lockoutRunsOnTheFreshnessClock() public {
        _startCooldown();
        vm.prank(evil);
        cu.suspendPublisher(pub);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        bytes32 n = _commit(evil, INITIAL_ETH_PRICE);
        uint256 c = vm.getBlockTimestamp();
        vm.warp(c + 1);
        vm.prank(evil);
        cu.updatePrices(ASSET, INITIAL_ETH_PRICE, n);
        assertTrue(cu.publisherSuspended(pub, ASSET));
        vm.prank(pub);
        vm.expectRevert(CuOracle.PublisherIsSuspended.selector);
        cu.commitPrice(ASSET, keccak256("x"));

        vm.warp(c + cu.handoverPriceBound() - 1);
        assertTrue(cu.publisherSuspended(pub, ASSET));
        vm.warp(c + cu.handoverPriceBound());
        assertFalse(cu.publisherSuspended(pub, ASSET));
        _reveal(pub, INITIAL_ETH_PRICE);
        // a publisher price never locks the suspended publisher out
        assertFalse(cu.publisherSuspended(pub, ASSET));
        assertEq(adapter.getPrice(), INITIAL_ETH_PRICE);
    }

    /// @notice The attack inverted: for the whole cooldown the hostile anchor publisher reveals as late as
    ///         it may (every commitment revealed at the bound, re-committed at once), and the suspended
    ///         publisher publishes whenever it is not locked out. Sampled every 5 minutes: the index is
    ///         never stale, the publisher is never locked out by a price at least handoverPriceBound()
    ///         old, and closes work at the end.
    function test_Finding30g_hostileAnchorPublisherCannotKeepTheIndexStale() public {
        openLongPosition(alice, ethQty(1), type(uint256).max);
        uint256 until = _startCooldown();
        _reveal(pub, INITIAL_ETH_PRICE);
        vm.prank(evil);
        cu.suspendPublisher(pub);
        uint256 bound = cu.handoverPriceBound();
        uint256 p = INITIAL_ETH_PRICE;

        bytes32 evilNonce;
        uint256 evilCommitAt;
        bool evilPending;
        bytes32 pubNonce;
        bool pubPending;
        uint256 samples;
        uint256 lockedSamples;
        uint256 evilAttempts;
        uint256 maxAgeSeen;
        while (vm.getBlockTimestamp() + 10 minutes < until) {
            // hostile anchor publisher: reveal its commitment exactly at the bound, then re-commit
            if (evilPending && vm.getBlockTimestamp() >= evilCommitAt + bound) {
                // An aged commitment the honest publisher has revealed past is refused as stale (finding
                // 30, round 38); either way the index stays fresh
                _tryUpdate(evil, p, evilNonce);
                evilAttempts++;
                evilPending = false;
            }
            if (!evilPending) {
                (bool ok, bytes32 n) = _tryCommit(evil, p);
                if (ok) (evilPending, evilNonce, evilCommitAt) = (true, n, vm.getBlockTimestamp());
            }
            // honest suspended publisher: reveal its commitment, or commit, whenever it is not locked out
            if (!cu.publisherSuspended(pub, ASSET)) {
                if (pubPending && _tryUpdate(pub, p, pubNonce)) pubPending = false;
                if (!pubPending) {
                    (bool ok, bytes32 n) = _tryCommit(pub, p);
                    if (ok) (pubPending, pubNonce) = (true, n);
                }
            } else {
                lockedSamples++;
                assertLt(_age(), bound, "locked out only by a price younger than the bound");
            }

            vm.warp(vm.getBlockTimestamp() + 5 minutes);
            uint256 a = _age();
            if (a > maxAgeSeen) maxAgeSeen = a;
            assertEq(adapter.getPrice(), p, "index fresh");
            samples++;
        }
        assertGt(samples, 1900, "about a week sampled");
        assertGt(evilAttempts, 100, "the anchor publisher kept trying");
        assertLe(maxAgeSeen, MAX_AGE, "index never older than maxAge");
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, ethQty(1), 0, block.timestamp);
    }
}
