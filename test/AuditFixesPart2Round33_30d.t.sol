// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {CutoverFixture} from "./utils/CutoverFixture.sol";
import {CutoverBase} from "../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";

/// @notice Finding 30, round 33 (CuOracle anchor publisher): the anchor publisher takes the role only by
///         accepting it, a transfer needs an accepted one, and through a handover window (pending or
///         cooling down) its reveals move the anchor at most maxPriceMoveBps, once per
///         HANDOVER_ANCHOR_STEP_INTERVAL. A mistyped address therefore never holds the role, a second
///         key of the retiring owner can at most trail the price, and a 40% move is still followed
///         within hours while trades, closes and liquidations keep working.
contract AuditFixesPart2Round33_30dTest is BaseTest {
    bytes32 internal constant ASSET = keccak256("ETH_INDEX");
    uint256 internal constant MAX_AGE = 1 hours;
    bytes4 internal constant PENDING = bytes4(keccak256("OwnershipHandoverPending()"));

    CuOracle internal cu;
    CuOracleAdapter internal adapter;
    address internal pub;
    address internal ms;
    address internal typo;
    uint256 internal nonceSeq;

    function setUp() public override {
        super.setUp();
        pub = makeAddr("publisher");
        ms = makeAddr("oracleMultisig");
        typo = makeAddr("typoMultisig");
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

    function _reveal(address who, uint256 price) internal {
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

    function _nominateAndAccept(address who) internal {
        vm.prank(cu.owner());
        cu.setAnchorPublisher(who);
        vm.prank(who);
        cu.acceptAnchorPublisher();
    }

    /// @dev The largest single step from the current anchor towards `target`
    function _nextStep(uint256 target) internal view returns (uint256) {
        uint256 a = cu.ownerAnchorPrices(ASSET);
        uint256 maxMove = a * cu.maxPriceMoveBps() / cu.BPS_DENOMINATOR();
        if (target < a) return a - target > maxMove ? a - maxMove : target;
        return target - a > maxMove ? a + maxMove : target;
    }

    /// @dev Steps the anchor to `target` as fast as the window allows; the index stays fresh throughout.
    ///      The publisher reveals each step at the band edge first and the anchor publisher confirms it
    ///      (since the fifth commit an anchor publisher reveal must stay within half a band of a publisher
    ///      price revealed in the last hour)
    function _stepAnchorTo(address who, uint256 target) internal returns (uint256 steps) {
        while (cu.ownerAnchorPrices(ASSET) != target) {
            uint256 next = _nextStep(target);
            if (cu.getLatestPrice(ASSET).price != next) _reveal(pub, next);
            uint256 earliest = cu.anchorMovedAt(ASSET) + cu.HANDOVER_ANCHOR_STEP_INTERVAL();
            if (vm.getBlockTimestamp() + 1 < earliest) vm.warp(earliest - 1);
            _reveal(who, next);
            assertEq(adapter.getPrice(), next, "index fresh at every step");
            steps++;
        }
    }

    /// @notice Break 1 inverted: a nominee that never accepts never holds the role. A transfer is refused
    ///         while only a nomination exists, a nomination does not displace an accepted anchor
    ///         publisher, and starting or taking back a transfer withdraws it, so the mistyped address
    ///         can never accept later. With the right anchor publisher accepted, the typo'd transfer is
    ///         taken back and restarted, and the anchor is still followed through the cooldown.
    function test_Finding30d_typoNomineeNeverHoldsTheRole() public {
        vm.startPrank(admin);
        cu.setAnchorPublisher(typo);
        vm.expectRevert(CuOracle.AnchorPublisherRequired.selector);
        cu.transferOwnership(typo);
        vm.stopPrank();
        assertEq(cu.anchorPublisher(), address(0), "a nominee holds nothing");

        // the right multisig accepts; a later mistyped nomination does not displace it
        _nominateAndAccept(ms);
        vm.prank(admin);
        cu.setAnchorPublisher(typo);
        assertEq(cu.anchorPublisher(), ms);

        // a transfer to the typo is started (withdrawing the nomination), taken back and restarted
        vm.startPrank(admin);
        cu.transferOwnership(typo);
        assertEq(cu.pendingAnchorPublisher(), address(0), "nomination withdrawn by the transfer");
        cu.transferOwnership(address(0));
        cu.transferOwnership(ms);
        vm.stopPrank();
        vm.prank(typo);
        vm.expectRevert(CuOracle.NotPendingAnchorPublisher.selector);
        cu.acceptAnchorPublisher();
        vm.prank(ms);
        cu.acceptOwnership();
        assertGt(cu.handoverCooldownUntil(), block.timestamp + 6 days, "cooling down");
        assertEq(cu.anchorPublisher(), ms, "the accepted multisig stays anchor publisher");

        // even at the end of the cooldown the typo cannot accept anything
        vm.warp(cu.handoverCooldownUntil());
        vm.prank(typo);
        vm.expectRevert(CuOracle.NotPendingAnchorPublisher.selector);
        cu.acceptAnchorPublisher();
    }

    /// @notice Break 2 inverted: the retiring owner names a second key it controls (which accepts), then
    ///         starts, takes back and restarts the transfer. Through the 7-day cooldown that key cannot
    ///         reveal 10x or 1/10x: each reveal stays within maxPriceMoveBps of the anchor and of the
    ///         last price, and a second step within HANDOVER_ANCHOR_STEP_INTERVAL is refused. After the
    ///         cooldown the new owner removes it.
    function test_Finding30d_retiringKeysSecondKeyIsBounded() public {
        address second = makeAddr("retiringKeysSecondKey");
        address own = makeAddr("retiringKeysOwnTarget");
        _nominateAndAccept(second);
        vm.startPrank(admin);
        cu.transferOwnership(own);
        cu.transferOwnership(address(0));
        cu.transferOwnership(ms);
        vm.stopPrank();
        vm.prank(ms);
        cu.acceptOwnership();
        vm.prank(ms);
        vm.expectRevert(PENDING);
        cu.setAnchorPublisher(ms);

        vm.warp(vm.getBlockTimestamp() + cu.HANDOVER_ANCHOR_STEP_INTERVAL());
        uint256 p0 = INITIAL_ETH_PRICE;
        _expectRevealReverts(second, p0 * 10, abi.encodeWithSelector(CuOracle.PriceMoveTooLarge.selector, p0, p0 * 10));
        vm.warp(vm.getBlockTimestamp() + 1);
        _expectRevealReverts(second, p0 / 10, abi.encodeWithSelector(CuOracle.PriceMoveTooLarge.selector, p0, p0 / 10));
        // just over the band is refused, the band itself is one step
        uint256 band = p0 * cu.maxPriceMoveBps() / cu.BPS_DENOMINATOR();
        vm.warp(vm.getBlockTimestamp() + 1);
        _expectRevealReverts(
            second, p0 + band + 1, abi.encodeWithSelector(CuOracle.PriceMoveTooLarge.selector, p0, p0 + band + 1)
        );
        vm.warp(vm.getBlockTimestamp() + 1);
        _reveal(second, p0 + band);
        assertEq(adapter.getPrice(), p0 + band);
        uint256 p1 = p0 + band;
        // a publisher cannot extend the move beyond the band of the anchor
        vm.warp(vm.getBlockTimestamp() + 1);
        uint256 next = p1 + p1 * cu.maxPriceMoveBps() / cu.BPS_DENOMINATOR();
        _expectRevealReverts(pub, next + 1, abi.encodeWithSelector(CuOracle.PriceMoveTooLarge.selector, p1, next + 1));
        // and a second anchor step right away is refused
        vm.warp(vm.getBlockTimestamp() + 1);
        _expectRevealReverts(
            second,
            next,
            abi.encodeWithSelector(
                CuOracle.AnchorStepTooSoon.selector, cu.anchorMovedAt(ASSET) + cu.HANDOVER_ANCHOR_STEP_INTERVAL()
            )
        );

        // still bounded on the last day of the cooldown
        vm.warp(cu.handoverCooldownUntil() - 100);
        uint256 a = cu.ownerAnchorPrices(ASSET);
        _expectRevealReverts(second, a / 10, abi.encodeWithSelector(CuOracle.PriceMoveTooLarge.selector, a, a / 10));

        // once the cooldown ends the owner removes the retiring key's anchor publisher
        vm.warp(cu.handoverCooldownUntil());
        vm.prank(ms);
        cu.removeAnchorPublisher();
        assertEq(cu.anchorPublisher(), address(0));
    }

    /// @notice The 0x3b33 scenario stays fixed: the price falls 40% while a transfer is pending. The
    ///         publisher keeps the index fresh within the band at once, the anchor publisher trails the
    ///         price in 17 steps of 3% within 2 h 41 min, and a trade, a close and a liquidation go
    ///         through. A 40% rise is followed in 12 steps within 1 h 51 min.
    function test_Finding30d_fortyPercentMoveFollowedStepwise() public {
        _nominateAndAccept(ms);
        vm.prank(admin);
        cu.transferOwnership(ms);

        uint256 down = 1200 * PRICE_PRECISION;
        vm.warp(vm.getBlockTimestamp() + MAX_AGE + 1);
        vm.prank(alice);
        vm.expectRevert(CuOracleAdapter.CuOracleAdapter_PriceStale.selector);
        clearingHouse.closePosition(ETH_PERP, ethQty(1), 0, block.timestamp);

        // the publisher refreshes the index within the band at once: trades and closes work again
        _reveal(pub, INITIAL_ETH_PRICE - INITIAL_ETH_PRICE * 3 / 100);
        openShortPosition(bob, ethQty(20), 0);
        closePosition(bob, ethQty(1), type(uint256).max);

        uint256 start = vm.getBlockTimestamp();
        assertEq(_stepAnchorTo(ms, down), 17);
        assertLe(vm.getBlockTimestamp() - start, 16 * cu.HANDOVER_ANCHOR_STEP_INTERVAL() + 60, "40% fall in < 2h41m");
        assertEq(adapter.getPrice(), down);

        closePosition(bob, ethQty(1), type(uint256).max);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "alice liquidatable");
        int256 sizeBefore = clearingHouse.getPosition(alice, ETH_PERP).size;
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ethQty(2), 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertLt(clearingHouse.getPosition(alice, ETH_PERP).size, sizeBefore, "liquidated");

        // and back up 40% (timed from the first step)
        vm.warp(cu.anchorMovedAt(ASSET) + cu.HANDOVER_ANCHOR_STEP_INTERVAL());
        start = vm.getBlockTimestamp();
        uint256 up = down * 14 / 10;
        assertEq(_stepAnchorTo(ms, up), 12);
        assertLe(vm.getBlockTimestamp() - start, 11 * cu.HANDOVER_ANCHOR_STEP_INTERVAL() + 60, "40% rise in < 1h51m");
        closePosition(bob, ethQty(1), type(uint256).max);
    }

    /// @notice In a handover window no sequence of anchor publisher reveals moves the anchor more than
    ///         maxPriceMoveBps per HANDOVER_ANCHOR_STEP_INTERVAL, and every publisher reveal stays within
    ///         the band of the anchor. A step that respects both bounds (and, since the fifth commit, is
    ///         within half a band of a publisher price revealed in the last hour) always succeeds. A reveal
    ///         at exactly the anchor (a refresh) is not a step and needs no interval (ninth commit).
    function testFuzz_Finding30d_anchorBoundedPerIntervalInWindow(uint256 seed) public {
        _nominateAndAccept(ms);
        vm.prank(admin);
        cu.transferOwnership(ms);
        uint256 bps = cu.maxPriceMoveBps();
        uint256 interval = cu.HANDOVER_ANCHOR_STEP_INTERVAL();

        uint256 pubPrice;
        uint256 pubAt;
        for (uint256 i = 0; i < 12; i++) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 wait = 2 + (r % (2 * interval));
            uint256 moveBps = (r >> 64) % 1000; // up to 10%
            bool upMove = ((r >> 128) & 1) == 1;
            bool byPublisher = ((r >> 129) & 3) == 0;
            vm.warp(vm.getBlockTimestamp() + wait);

            uint256 anchor = cu.ownerAnchorPrices(ASSET);
            uint256 last = cu.getLatestPrice(ASSET).price;
            uint256 movedAt = cu.anchorMovedAt(ASSET);
            uint256 delta = anchor * moveBps / 10_000;
            uint256 price = upMove ? anchor + delta : anchor - delta;
            address who = byPublisher ? pub : ms;

            bytes32 nonce = _commit(who, price);
            vm.warp(vm.getBlockTimestamp() + 1);
            bool withinAnchor = _within(anchor, price, bps);
            bool withinLast = _within(last, price, bps);
            // a reveal at exactly the anchor (a refresh) is not a step: it needs no interval
            bool timely = byPublisher || price == anchor || vm.getBlockTimestamp() >= movedAt + interval;
            if (!byPublisher && pubPrice != 0 && vm.getBlockTimestamp() <= pubAt + cu.HANDOVER_PUBLISHER_PRICE_TTL()) {
                timely = timely && _within(pubPrice, price, bps / 2);
            }
            vm.prank(who);
            try cu.updatePrices(ASSET, price, nonce) {
                assertTrue(withinAnchor && withinLast, "accepted outside the band");
                if (!byPublisher) {
                    assertTrue(timely, "anchor moved twice within one interval");
                    assertEq(cu.ownerAnchorPrices(ASSET), price);
                    // a refresh leaves the step clock alone, so it never brings the next move forward
                    assertEq(cu.anchorMovedAt(ASSET), price == anchor ? movedAt : vm.getBlockTimestamp());
                } else {
                    assertEq(cu.ownerAnchorPrices(ASSET), anchor, "a publisher never moves the anchor");
                    pubPrice = price;
                    pubAt = vm.getBlockTimestamp();
                }
            } catch {
                assertFalse(withinAnchor && withinLast && timely, "a step within the bounds was refused");
                // drop the stale commitment so the next round starts clean
                vm.warp(vm.getBlockTimestamp() + cu.maxCommitAge() + 1);
            }
        }
    }

    function _within(uint256 ref, uint256 price, uint256 bps) internal pure returns (bool) {
        uint256 move = price > ref ? price - ref : ref - price;
        return move * 10_000 <= ref * bps;
    }
}

/// @notice The cutover scripts take the anchor publisher as its own checked variable
///         (ORACLE_ANCHOR_PUBLISHER, required and apart from ORACLE_ADMIN_MULTISIG) and refuse to start unless
///         it accepted.
contract AuditFixesPart2Round33_30dScriptTest is CutoverFixture {
    function setUp() public override {
        super.setUp();
        _handAllToDeployer();
    }

    /// @notice A mistyped ORACLE_ANCHOR_PUBLISHER is nominated but can never accept, so the cutover stops
    ///         before anything is sent: no transfer starts anywhere
    function test_Finding30d_scriptStopsBeforeAnyTransferWithoutAcceptance() public {
        address typo = makeAddr("typoAnchorPublisher");
        CutoverBase.Config memory c = _config();
        c.anchorPublisher = typo;
        MultisigKeyCutover cutover = new MultisigKeyCutover();
        cutover.executeNominate(c);
        assertEq(cuOracle.pendingAnchorPublisher(), typo);
        assertEq(cuOracle2.pendingAnchorPublisher(), typo);
        assertEq(cuOracle.anchorPublisher(), anchorMs, "a nomination displaces nothing");

        vm.expectRevert(bytes("CuOracle: ORACLE_ANCHOR_PUBLISHER has not accepted the anchor publisher role"));
        cutover.execute(c);
        assertEq(clearingHouse.pendingOwner(), address(0), "no transfer started");
        assertEq(cuOracle.pendingOwner(), address(0), "no transfer started");
        assertEq(cuOracle2.pendingOwner(), address(0), "no transfer started");
        (address pendingAdmin,) = marketRegistry.pendingDefaultAdmin();
        assertEq(pendingAdmin, address(0), "no transfer started");

        // the right anchor publisher accepted, and a nomination still pending also stops the run
        c.anchorPublisher = anchorMs;
        vm.expectRevert(bytes("CuOracle: anchor publisher nomination pending"));
        cutover.execute(c);
    }

    /// @notice The anchor publisher is its own variable: with ORACLE_ANCHOR_PUBLISHER the right multisig
    ///         and a mistyped transfer target, the transfer is taken back and restarted, and the accepted
    ///         anchor publisher trails a 20% move through the cooldown in steps
    function test_Finding30d_separateAnchorPublisherSurvivesATypoedTransfer() public {
        address typo = makeAddr("typoOracleMultisig");
        CutoverBase.Config memory c = _config();
        c.oracleAdmin = typo;
        new MultisigKeyCutover().execute(c);
        assertEq(cuOracle.pendingOwner(), typo);
        assertEq(cuOracle.anchorPublisher(), anchorMs);

        vm.startPrank(deployer);
        cuOracle.transferOwnership(address(0));
        cuOracle.transferOwnership(oracleMs);
        vm.stopPrank();
        vm.prank(oracleMs);
        cuOracle.acceptOwnership();
        assertGt(cuOracle.handoverCooldownUntil(), block.timestamp, "cooling down");

        uint256 steps;
        uint256 n;
        while (cuOracle.ownerAnchorPrices(B200_ASSET) != 6e18) {
            uint256 a = cuOracle.ownerAnchorPrices(B200_ASSET);
            uint256 next = a + a * cuOracle.maxPriceMoveBps() / cuOracle.BPS_DENOMINATOR();
            if (next > 6e18) next = 6e18;
            uint256 earliest = cuOracle.anchorMovedAt(B200_ASSET) + cuOracle.HANDOVER_ANCHOR_STEP_INTERVAL();
            if (vm.getBlockTimestamp() + 1 < earliest) vm.warp(earliest - 1);
            bytes32 nonce = keccak256(abi.encode("n", ++n));
            vm.prank(anchorMs);
            cuOracle.commitPrice(B200_ASSET, keccak256(abi.encodePacked(next, nonce)));
            vm.warp(vm.getBlockTimestamp() + 1);
            vm.prank(anchorMs);
            cuOracle.updatePrices(B200_ASSET, next, nonce);
            steps++;
        }
        assertEq(steps, 7, "1.03^7 > 1.2");
    }
}
