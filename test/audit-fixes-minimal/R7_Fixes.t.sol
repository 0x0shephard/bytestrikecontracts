// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, stdStorage, StdStorage} from "forge-std/Test.sol";
import {BaseTest} from "../BaseTest.sol";
import {Issue1LedgerBase} from "../issue1/Issue1LedgerBase.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {CutoverFixture} from "../utils/CutoverFixture.sol";
import {AuditFixesPart2Round33_30eTest} from "../AuditFixesPart2Round33_30e.t.sol";
import {AuditFixesPart2LiquidationImpactTest} from "../AuditFixesPart2LiquidationImpact.t.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {IVAMM} from "../../src/Interfaces/IVAMM.sol";
import {CuOracle} from "../../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../../src/Oracle/CuOracleAdapter.sol";
import {MultiAssetOracle} from "../../src/Oracle/MultiAssetOracle.sol";
import {UpdatableETHOracle} from "../../src/Oracle/UpdatableETHOracle.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {MarketRegistry} from "../../src/MarketRegistry.sol";
import {vAMM} from "../../src/vAMM.sol";
import {DeployConfig} from "../../script/DeployConfig.sol";
import {IndexWiring} from "../../script/IndexWiring.sol";
import {SafeOiCaps} from "../../script/SafeOiCaps.sol";
import {MultisigKeyCutover} from "../../script/MultisigKeyCutover.s.sol";
import {AcceptMultisigOwnership} from "../../script/AcceptMultisigOwnership.s.sol";
import {VerifyProtocolKeyState} from "../../script/VerifyProtocolKeyState.s.sol";
import {CutoverBase} from "../../script/CutoverBase.sol";

// ============================================================================
// Helpers for L-2 (short / zero-count / runtime-mutating history oracles)
// ============================================================================
contract R7ShortHistoryOracle {
    uint256 public price;
    uint256 public words;
    uint256 public countVal;
    uint256 immutable born = block.timestamp;
    address public reg;

    constructor(uint256 p, uint256 w, uint256 c, address r) {
        price = p;
        words = w;
        countVal = c;
        reg = r;
    }

    function setMalformed(uint256 w, uint256 c) external {
        words = w;
        countVal = c;
    }

    function getPrice() external view returns (uint256) {
        return price;
    }

    function getPrice(string memory) external view returns (uint256) {
        return price;
    }

    function marketRegistry() external view returns (address) {
        return reg;
    }

    function indexSource() external view returns (address, bytes32) {
        return (address(this), bytes32(0));
    }

    function priceUpdateCount() external view {
        uint256 c = countVal;
        uint256 n = words == 0 ? 0 : 32;
        assembly {
            let m := mload(0x40)
            mstore(m, c)
            return(m, n)
        }
    }

    function priceUpdateAt(uint256) external view {
        (uint256 b, uint256 p, uint256 n) = (born, price, words * 32);
        assembly {
            let m := mload(0x40)
            mstore(m, b)
            mstore(add(m, 32), p)
            mstore(add(m, 64), not(0))
            return(m, n)
        }
    }
}

// ============================================================================
// Helpers for I-5 (mock legacy unsigned vs signed negative wipeoutHole proxy)
// ============================================================================
contract R7MockLegacyUnsignedCH {
    uint256 public holeVal;

    constructor(uint256 h) {
        holeVal = h;
    }

    function wipeoutHole(address) external view returns (uint256) {
        return holeVal;
    }
}

contract R7MockNoGetterCH {}

contract R7ScriptHelperHarness is DeployConfig {
    function checkSignedHolePreflight(address proxyAddr, address quoteToken, uint128 rawHole) external view {
        if (rawHole > uint128(type(int128).max)) {
            (bool okHole, bytes memory retHole) =
                proxyAddr.staticcall(abi.encodeWithSignature("wipeoutHole(address)", quoteToken));
            require(
                okHole && retHole.length == 32 && abi.decode(retHole, (uint256)) == 0,
                "wipeout hole exceeds int128.max: cannot reinterpret as signed int128"
            );
        }
    }

    function requireListable(address oracle_, address reg_) external view {
        IndexWiring.requireListable(oracle_, reg_);
    }

    function requireSafePriceStep(CuOracle cu_, uint256 mmrBps, uint256 penBps) external view {
        SafeOiCaps.requireSafePriceStep(cu_, mmrBps, penBps);
    }

    function requireLaunchReady(
        ClearingHouse ch_,
        bytes32 marketId,
        IVAMM vamm_,
        uint256 imrBps,
        uint256 mmrBps,
        uint256 penBps
    ) external view {
        SafeOiCaps.requireLaunchReady(ch_, marketId, vamm_, imrBps, mmrBps, penBps);
    }

    function shouldReveal(CuOracle cu_, address adapter_, bytes32 assetId, uint256 px, bytes32 nonce)
        external
        view
        returns (bool)
    {
        return SafeOiCaps.shouldReveal(cu_, adapter_, assetId, px, nonce);
    }
}

// ============================================================================
// 1. H-1: SafeOiCaps stops skew-migration insolvency, allows resetReserves
//    offsetting, and keeps depeg (safeNet, safeNet) protected.
// ============================================================================
contract R7_H1_SafeOiCapsTest is BaseTest {
    address internal honest = makeAddr("honest");

    function _migrateSize(uint256 index, uint256 totalSize) internal returns (int256 net) {
        fundAndDeposit(honest, 100_000e18);
        fundAndDeposit(alice, 30_000e18);
        fundAndDeposit(bob, 30_000e18);
        setOraclePrice(index);
        uint256 slice = totalSize / 10;
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, uint128(slice * 10), 0, vm.getBlockTimestamp());
        for (uint256 i = 0; i < 10; i++) {
            vm.prank(alice);
            clearingHouse.closePosition(ETH_PERP, uint128(slice), 0, vm.getBlockTimestamp());
            vm.prank(bob);
            clearingHouse.openPosition(ETH_PERP, false, uint128(slice), 0, vm.getBlockTimestamp());
        }
        uint256 a = getCollateralBalance(alice);
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), a);
        uint256 b = getCollateralBalance(bob) - clearingHouse._totalReservedMargin(bob) - 1e18;
        vm.prank(bob);
        clearingHouse.withdraw(address(usdc), b);
        net = int256(usdc.balanceOf(alice) + usdc.balanceOf(bob)) - 60_000e18;
    }

    function test_R7_H1_UncappedControlReproducesDeficit() public {
        // Control: without SafeOiCaps, -20% move lets pair extract >9,000 and honest withdrawal reverts
        uint256 x = 1_000e18 * _sqrtBase(uint256(2_000e36) / 1_600e18 * 1e18) / 1e18 - 1_000e18;
        int256 net = _migrateSize(1_600e18, x);
        assertGt(net, 9_000e18, "uncapped control should reproduce H-1 profit");
        assertLt(usdc.balanceOf(address(vault)), getCollateralBalance(honest), "uncapped control leaves vault short");
        vm.prank(honest);
        vm.expectRevert();
        clearingHouse.withdraw(address(usdc), 100_000e18);
    }

    function test_R7_H1_SafeOiCapsStopsProfitAndProtectsHonestDepositor() public {
        vm.startPrank(admin);
        (uint128 maxGross, uint128 maxNet) =
            SafeOiCaps.configureSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 150);
        vm.stopPrank();
        assertEq(maxNet, 34482758620689655172, "exact BaseTest net cap");
        assertEq(maxGross, 137931034482758620688, "exact BaseTest gross cap (4x net)");

        // Excess skew beyond maxNet is rejected (use fresh probe account so _migrateSize accounting stays exact)
        address probe = makeAddr("probe");
        fundAndDeposit(probe, 30_000e18);
        setOraclePrice(1_600e18);
        vm.prank(probe);
        vm.expectRevert(bytes4(keccak256("ExceedsMaxNetOI()")));
        clearingHouse.openPosition(ETH_PERP, false, maxNet + 1e18, 0, vm.getBlockTimestamp());

        // Maximum permitted skew migration yields negative net for pair and honest depositor withdraws 100%
        int256 net = _migrateSize(1_600e18, maxNet);
        assertLt(net, 0, "capped migration must lose money");
        assertGe(usdc.balanceOf(address(vault)), 100_000e18, "vault covers honest depositor");
        vm.prank(honest);
        clearingHouse.withdraw(address(usdc), 100_000e18);
        assertEq(usdc.balanceOf(honest), 100_000e18);
    }

    function test_R7_H1_OwnerOffsettingForResetReservesAndDepegSafeNet() public {
        vm.startPrank(admin);
        (uint128 maxGross, uint128 maxNet) =
            SafeOiCaps.configureSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 150);
        vm.stopPrank();
        assertEq(maxGross, maxNet * 4);

        // Index moves up +20%; trader opens maxNet long, pushing mark up
        fundAndDeposit(alice, 50_000e18);
        fundAndDeposit(bob, 50_000e18);
        setOraclePrice(2_400e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, maxNet, 0, vm.getBlockTimestamp());

        // Owner/operator opens offsetting short (moving AWAY from +20% index) to equalize OI for resetReserves
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, maxNet, 0, vm.getBlockTimestamp());
        assertEq(vamm.totalLongOI(), vamm.totalShortOI(), "OI equalized for resetReserves");

        // Depeg runbook: (safeNet, safeNet) is accepted and keeps maxNet active
        vm.prank(admin);
        clearingHouse.setOpenInterestCaps(ETH_PERP, maxNet, maxNet);
        (uint128 g, uint128 n) = clearingHouse.openInterestCaps(ETH_PERP);
        assertEq(g, maxNet);
        assertEq(n, maxNet);
    }

    function test_R7_H1_ExactH100CapFormula() public {
        // Verify exact Sepolia H100 formula: 10,000e18 base, 10% IMR, 2% penalty -> 784.3137... / 3,137.2549...
        uint256 x0 = 10_000e18;
        uint256 expectedNet = (x0 * (1_000 - 200)) / (10_000 + 200);
        assertEq(expectedNet, 784313725490196078431);
        assertEq(expectedNet * 4, 3137254901960784313724);
    }
}

// ============================================================================
// 2. L-1: Bounded suspended-maker shield (fixes L-1 AND keeps I-2 fixed)
// ============================================================================
contract R7_L1_CuOracleSuspendedShieldTest is Test {
    bytes32 constant A = keccak256("ETH");
    address p1 = makeAddr("p1");
    address p2 = makeAddr("p2");
    address key = makeAddr("anchor");
    CuOracle cu;
    CuOracleAdapter ad;

    function _h(uint256 p, bytes32 n) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(p, n));
    }

    function _setup(uint256 delay, bool bothSuspended) internal {
        vm.warp(1_760_000_000);
        cu = new CuOracle(address(this), 1);
        cu.registerAsset(A);
        cu.grantRole(p1);
        cu.grantRole(p2);
        cu.commitPrice(A, _h(2_000e18, "s"), vm.getBlockTimestamp());
        vm.warp(vm.getBlockTimestamp() + 2);
        cu.updatePrices(A, 2_000e18, "s");
        cu.updateCommitRevealDelay(delay);
        cu.setAnchorPublisher(key);
        vm.prank(key);
        cu.acceptAnchorPublisher();
        ad = new CuOracleAdapter(address(cu), A, 12 hours);
        cu.transferOwnership(makeAddr("next"));
        vm.startPrank(key);
        cu.suspendPublisher(p1);
        if (bothSuspended) cu.suspendPublisher(p2);
        vm.stopPrank();
    }

    function _run13Cycles() internal returns (uint256 evicted, uint256 revealed) {
        for (uint256 i = 0; i < 13; i++) {
            vm.warp(vm.getBlockTimestamp() + 3601);
            uint256 t = vm.getBlockTimestamp();
            vm.prank(p1);
            cu.commitPrice(A, _h(2_001e18, "a"), t);
            vm.warp(t + 1);
            vm.prank(p2);
            (bool ok,) = address(cu).call(abi.encodeCall(cu.commitPrice, (A, keccak256("junk"), t + 1)));
            if (ok) evicted++;
            vm.warp(t + 61);
            vm.prank(p1);
            cu.updatePrices(A, 2_001e18, "a");
            revealed++;
        }
    }

    function test_R7_L1_SuspendedPublisherReveals13of13_60sDelay() public {
        _setup(60, false);
        (uint256 e, uint256 r) = _run13Cycles();
        assertEq(e, 0, "p2 must not evict p1 inside hold window");
        assertEq(r, 13, "all 13 reveals must succeed");
        assertEq(ad.getPrice(), 2_001e18, "adapter stays fresh");
    }

    function test_R7_L1_TwoSuspendedPublishersDoNotEvictEachOther() public {
        _setup(60, true);
        (uint256 e, uint256 r) = _run13Cycles();
        assertEq(e, 0);
        assertEq(r, 13);
        assertEq(ad.getPrice(), 2_001e18);
    }

    function test_R7_L1_SelfRenewalCannotExtendShieldAndAbandonedCommitEvicts() public {
        _setup(1, false);
        uint256 t0 = vm.getBlockTimestamp() + 10;
        vm.warp(t0);
        vm.prank(p1);
        cu.commitPrice(A, _h(2_001e18, "a"), t0);

        // Self-renew at t0 + 30: slotTimestamps MUST remain t0 (live is still true)
        vm.warp(t0 + 30);
        vm.prank(p1);
        cu.commitPrice(A, _h(2_002e18, "b"), t0 + 30);
        assertEq(cu.slotTimestamps(A), t0, "self-renewal must not reset slotTimestamps");

        // At t0 + 61 (< 62s hold): p2 still blocked
        vm.warp(t0 + 61);
        vm.prank(p2);
        vm.expectRevert(CuOracle.CommitPendingFromAnotherPublisher.selector);
        cu.commitPrice(A, _h(2_003e18, "c"), t0 + 61);

        // At t0 + 62 (hold expired, far below 3600s maxCommitAge): p2 evicts abandoned commit
        vm.warp(t0 + 62);
        vm.prank(p2);
        cu.commitPrice(A, _h(2_003e18, "c"), t0 + 62);
        assertEq(cu.commitOwners(A), p2);
    }

    function test_R7_L1_FreshAnchorRevealRevokesShieldImmediately() public {
        _setup(60, false);
        uint256 t0 = vm.getBlockTimestamp() + 10;
        vm.warp(t0);
        vm.prank(p1);
        cu.commitPrice(A, _h(2_001e18, "a"), t0);

        // Anchor commits and reveals -> p1 becomes publisherSuspended -> p2 evicts immediately
        vm.prank(key);
        cu.commitPrice(A, _h(2_000e18, "k"), t0);
        vm.warp(t0 + 60);
        vm.prank(key);
        cu.updatePrices(A, 2_000e18, "k");
        assertTrue(cu.publisherSuspended(p1, A));

        vm.prank(p2);
        cu.commitPrice(A, _h(2_002e18, "b"), t0 + 60);
        assertEq(cu.commitOwners(A), p2);
    }
}

// ============================================================================
// 3. L-2: MarketRegistry + IndexWiring reject malformed/empty priceUpdateAt,
//    and vAMM._indexHistory/_indexUpdateAt survive runtime mutation.
// ============================================================================
contract R7_L2_IndexHistoryProbeTest is Issue1LedgerBase {
    function test_R7_L2_RejectsShortAndZeroCountOracleAndSurvivesRuntimeMutation() public {
        vm.warp(1_760_000_000);
        fundAndDeposit(alice, 50_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, vm.getBlockTimestamp());

        R7ScriptHelperHarness helper = new R7ScriptHelperHarness();
        R7ShortHistoryOracle bad2 = new R7ShortHistoryOracle(INITIAL_ETH_PRICE, 2, 1, address(marketRegistry));
        R7ShortHistoryOracle bad0 = new R7ShortHistoryOracle(INITIAL_ETH_PRICE, 3, 0, address(marketRegistry));

        // Both rejected by MarketRegistry.setOracle and IndexWiring.requireListable
        vm.prank(admin);
        vm.expectRevert(bytes("Index oracle unsupported"));
        marketRegistry.setOracle(ETH_PERP, address(bad2));

        vm.prank(admin);
        vm.expectRevert(bytes("Index oracle unsupported"));
        marketRegistry.setOracle(ETH_PERP, address(bad0));

        vm.expectRevert(bytes("IndexWiring: index oracle priceUpdateAt malformed"));
        helper.requireListable(address(bad2), address(marketRegistry));

        vm.expectRevert(bytes("IndexWiring: index oracle has empty price history (reveal initial price first)"));
        helper.requireListable(address(bad0), address(marketRegistry));

        // Defense-in-depth: even if an accepted 3-word oracle later mutates to return 2 words or 0 bytes,
        // vAMM._indexHistory / _indexUpdateAt never panic, so pauseMarket(true) and setOracle repair succeed.
        R7ShortHistoryOracle mutableOracle = new R7ShortHistoryOracle(INITIAL_ETH_PRICE, 3, 1, address(marketRegistry));
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(mutableOracle));

        vm.warp(vm.getBlockTimestamp() + 1 hours);
        mutableOracle.setMalformed(2, 1);
        vm.prank(admin);
        marketRegistry.pauseMarket(ETH_PERP, true);
        assertTrue(marketRegistry.isPaused(ETH_PERP));

        mutableOracle.setMalformed(0, 0);
        address good = address(new MockOracle(INITIAL_ETH_PRICE, 18));
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, good);
        assertEq(marketRegistry.getMarket(ETH_PERP).oracle, good);
    }
}

// ============================================================================
// 4. L-3: Inherited anchorPublisher deactivated post-window until confirmed
// ============================================================================
contract R7_L3_InheritedAnchorTest is AuditFixesPart2Round33_30eTest {
    function test_R7_L3_HostileAnchorBlockedAtCooldownExpiryAndChainedTransferBlocked() public {
        _secondKeyInCooldown();
        uint256 T = cu.handoverCooldownUntil();
        assertTrue(cu.anchorInherited(), "anchorInherited must be set after acceptOwnership");

        // At T = handoverCooldownUntil, hostile anchor can neither commit nor reveal unbounded price
        vm.warp(T);
        vm.prank(second);
        vm.expectRevert(CuOracle.OnlyAllowedRole.selector);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(INITIAL_ETH_PRICE / 10, bytes32("n"))), T);

        // Chained transferOwnership is refused while anchorInherited == true
        vm.prank(ms);
        vm.expectRevert(CuOracle.AnchorPublisherRequired.selector);
        cu.transferOwnership(makeAddr("third"));

        // Wrong expected address reverts
        vm.prank(ms);
        vm.expectRevert(CuOracle.AnchorPublisherRequired.selector);
        cu.confirmAnchorPublisher(makeAddr("wrong"));

        // Removing clears anchorInherited cleanly
        vm.prank(ms);
        cu.removeAnchorPublisher();
        assertFalse(cu.anchorInherited());
        assertEq(cu.anchorPublisher(), address(0));
    }

    function test_R7_L3_UnbatchedCleanHandoverDeactivatesUntilConfirmAndOwnerSelfTransferClears() public {
        // Clean handover (no cooldown): ms accepts -> anchorInherited = true -> old anchor blocked until confirmed
        _nominateAndAccept(second);
        vm.prank(admin);
        cu.transferOwnership(ms);
        vm.prank(ms);
        cu.acceptOwnership();
        assertTrue(cu.anchorInherited(), "clean handover must set anchorInherited");

        vm.prank(second);
        vm.expectRevert(CuOracle.OnlyAllowedRole.selector);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(INITIAL_ETH_PRICE / 2, bytes32("x"))), vm.getBlockTimestamp());

        // Confirming restores anchor rights and permits subsequent handover
        vm.prank(ms);
        cu.confirmAnchorPublisher(second);
        assertFalse(cu.anchorInherited());
        bytes32 n = _commit(second, INITIAL_ETH_PRICE / 2);
        vm.warp(vm.getBlockTimestamp() + 1);
        _revealCommitted(second, INITIAL_ETH_PRICE / 2, n);
        assertEq(adapter.getPrice(), INITIAL_ETH_PRICE / 2);

        // Transferring ownership to `second` itself clears anchorInherited (owner == anchorPublisher)
        vm.prank(ms);
        cu.transferOwnership(second);
        vm.prank(second);
        cu.acceptOwnership();
        assertFalse(cu.anchorInherited(), "accepting ownership as anchorPublisher clears anchorInherited");
    }
}

// ============================================================================
// 5. L-4: Default 190 bps & exact short-side bound (194 bps at 5%/2%)
// ============================================================================
contract R7_L4_ShortPriceStepTest is AuditFixesPart2LiquidationImpactTest {
    function _shortDraw(uint256 bps) internal returns (uint256 draw) {
        fundAndDeposit(alice, 10_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 10 ether, 0, block.timestamp);
        uint256 free = getCollateralBalance(alice) - clearingHouse._totalReservedMargin(alice);
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), free);
        fundAndDeposit(bob, 500_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 10 ether, 0, block.timestamp);
        IClearingHouse.PositionView memory p = getPosition(alice);
        uint256 m = p.margin / 10;
        uint256 e = p.entryPriceX18;
        uint256 p0 = (e + m) * 100 / 105 - 1e12;
        setOraclePrice(p0);
        assertFalse(isLiquidatable(alice));
        uint256 p1 = p0 * (10_000 + bps) / 10_000;
        setOraclePrice(p1);
        assertTrue(isLiquidatable(alice));
        (uint256 x, uint256 y) = getReserves();
        uint256 b = p1 * 103 / 100;
        b = b - b / 1e6;
        uint256 root = _sqrtBase(100e36 + 4 * (x * y / b) * 1e18);
        uint256 xp = (root + 10e18) / 2;
        address carol = makeAddr("carol");
        fundAndDeposit(carol, 500_000e18);
        vm.prank(carol);
        if (xp < x) clearingHouse.openPosition(ETH_PERP, true, uint128(x - xp), 0, block.timestamp);
        else clearingHouse.openPosition(ETH_PERP, false, uint128(xp - x), 0, block.timestamp);
        vm.roll(block.number + 1);
        uint256 beforeFund = _fundTracked();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10 ether, 0);
        uint256 afterFund = _fundTracked();
        draw = beforeFund > afterFund ? beforeFund - afterFund : 0;
    }

    function test_R7_L4_Default190BpsAndShortSideFormula() public {
        CuOracle cu = new CuOracle(address(this), 1);
        assertEq(cu.DEFAULT_MAX_PRICE_MOVE_BPS(), 190);
        assertEq(cu.maxPriceMoveBps(), 190);

        // 190 bps default draws 0 from insurance fund on prompt short liquidation at MMR edge
        assertEq(_shortDraw(190), 0, "190 bps step must draw 0");

        R7ScriptHelperHarness helper = new R7ScriptHelperHarness();
        // 5%/2% -> bound 194 bps: 190 passes, 194 passes, 200 reverts
        helper.requireSafePriceStep(cu, 500, 200);
        cu.updateMaxPriceMoveBps(194);
        helper.requireSafePriceStep(cu, 500, 200);
        cu.updateMaxPriceMoveBps(200);
        vm.expectRevert(bytes("SafeOiCaps: CuOracle maxPriceMoveBps exceeds short-side bound"));
        helper.requireSafePriceStep(cu, 500, 200);

        // 10%/2% -> bound 185 bps: 190 reverts, 185 passes
        cu.updateMaxPriceMoveBps(190);
        vm.expectRevert(bytes("SafeOiCaps: CuOracle maxPriceMoveBps exceeds short-side bound"));
        helper.requireSafePriceStep(cu, 1_000, 200);
        cu.updateMaxPriceMoveBps(185);
        helper.requireSafePriceStep(cu, 1_000, 200);
    }
}

// ============================================================================
// 6. I-2, I-5, I-7, I-8 & SafeOiCaps.shouldReveal
// ============================================================================
contract R7_InfoAndScriptHelpersTest is BaseTest {
    function test_R7_I2_MaxPriceRejectedOnAllThreePublisherOracles() public {
        uint256 tooBig = uint256(type(uint128).max) + 1;
        uint256 maxOk = uint256(type(uint128).max);
        bytes32 asset = keccak256("X");

        // CuOracle
        CuOracle cu = new CuOracle(address(this), 1);
        cu.registerAsset(asset);
        cu.commitPrice(asset, keccak256(abi.encodePacked(tooBig, bytes32("n"))), vm.getBlockTimestamp());
        vm.warp(vm.getBlockTimestamp() + 2);
        vm.expectRevert(CuOracle.InvalidPrice.selector);
        cu.updatePrices(asset, tooBig, "n");
        cu.commitPrice(asset, keccak256(abi.encodePacked(maxOk, bytes32("m"))), vm.getBlockTimestamp());
        vm.warp(vm.getBlockTimestamp() + 2);
        cu.updatePrices(asset, maxOk, "m");
        assertEq(cu.getLatestPrice(asset).price, maxOk);

        // MultiAssetOracle (registerAsset, updatePrice, batchUpdatePrices)
        MultiAssetOracle mao = new MultiAssetOracle();
        vm.expectRevert(MultiAssetOracle.InvalidPrice.selector);
        mao.registerAsset(asset, tooBig);
        mao.registerAsset(asset, maxOk);
        vm.expectRevert(MultiAssetOracle.InvalidPrice.selector);
        mao.updatePrice(asset, tooBig, vm.getBlockTimestamp());
        bytes32[] memory ids = new bytes32[](1);
        uint256[] memory pxs = new uint256[](1);
        ids[0] = asset;
        pxs[0] = tooBig;
        vm.expectRevert(MultiAssetOracle.InvalidPrice.selector);
        mao.batchUpdatePrices(ids, pxs, vm.getBlockTimestamp());

        // UpdatableETHOracle (constructor, updatePrice)
        vm.expectRevert(UpdatableETHOracle.InvalidPrice.selector);
        new UpdatableETHOracle(tooBig);
        UpdatableETHOracle ueo = new UpdatableETHOracle(maxOk);
        vm.expectRevert(UpdatableETHOracle.InvalidPrice.selector);
        ueo.updatePrice(tooBig, vm.getBlockTimestamp());
    }

    function test_R7_I5_SignedNegativeHolePreflight() public {
        R7ScriptHelperHarness helper = new R7ScriptHelperHarness();
        uint128 negHole = uint128(int128(-500e6)); // bit 127 set

        // Signed proxy returns 0 for negative credit -> passes
        R7MockLegacyUnsignedCH signedProxy = new R7MockLegacyUnsignedCH(0);
        helper.checkSignedHolePreflight(address(signedProxy), address(usdc), negHole);

        // Legacy unsigned proxy returns raw > int128.max -> reverts
        R7MockLegacyUnsignedCH legacyProxy = new R7MockLegacyUnsignedCH(uint256(negHole));
        vm.expectRevert(bytes("wipeout hole exceeds int128.max: cannot reinterpret as signed int128"));
        helper.checkSignedHolePreflight(address(legacyProxy), address(usdc), negHole);

        // Unknown proxy without getter -> reverts
        R7MockNoGetterCH unknownProxy = new R7MockNoGetterCH();
        vm.expectRevert(bytes("wipeout hole exceeds int128.max: cannot reinterpret as signed int128"));
        helper.checkSignedHolePreflight(address(unknownProxy), address(usdc), negHole);
    }

    function test_R7_I7_I8_DeployConfigFee20_LaunchReady_And_ShouldReveal() public {
        R7ScriptHelperHarness helper = new R7ScriptHelperHarness();
        assertEq(helper.getDefaultTradingParams().feeBps, 20, "I-8: default feeBps must be 20");

        // SafeOiCaps.requireLaunchReady checks liquidator, all 3 live risk params, caps, and floors
        vm.prank(admin);
        clearingHouse.setWhitelistedLiquidator(liquidator, false);
        vm.expectRevert(bytes("SafeOiCaps: no whitelisted liquidator"));
        helper.requireLaunchReady(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 250, 150);

        vm.prank(admin);
        clearingHouse.setWhitelistedLiquidator(liquidator, true);
        // Wrong expected IMR rejected
        vm.expectRevert(bytes("SafeOiCaps: risk params mismatch"));
        helper.requireLaunchReady(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 1000, 250, 150);

        // Missing OI caps rejected
        vm.expectRevert(bytes("SafeOiCaps: netCap unsafe or unset"));
        helper.requireLaunchReady(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 250, 150);

        vm.startPrank(admin);
        SafeOiCaps.configureSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 150);
        vm.stopPrank();
        // Missing reserve floors rejected
        vm.expectRevert(bytes("SafeOiCaps: reserve floors unset"));
        helper.requireLaunchReady(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 250, 150);

        (uint256 b, uint256 q) = vamm.getReserves();
        vm.prank(admin);
        vamm.setMinReserves(b / 4, q / 4);
        helper.requireLaunchReady(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 250, 150);

        // SafeOiCaps.shouldReveal: reveals pending matching refresh even when fresh; skips consumed fresh commit
        bytes32 asset = keccak256("H100");
        CuOracle cu = new CuOracle(address(this), 1);
        cu.registerAsset(asset);
        CuOracleAdapter ad = new CuOracleAdapter(address(cu), asset, 1 hours);
        bytes32 n1 = keccak256("n1");
        cu.commitPrice(asset, keccak256(abi.encodePacked(uint256(422e16), n1)), vm.getBlockTimestamp());
        vm.warp(vm.getBlockTimestamp() + 2);
        assertTrue(helper.shouldReveal(cu, address(ad), asset, 422e16, n1), "pending initial commit reveals");
        cu.updatePrices(asset, 422e16, n1);
        assertFalse(helper.shouldReveal(cu, address(ad), asset, 422e16, n1), "consumed commit + fresh skips");

        // Intentional same-price refresh: pending commit matches -> MUST return true even though adapter is fresh!
        bytes32 n2 = keccak256("n2");
        cu.commitPrice(asset, keccak256(abi.encodePacked(uint256(422e16), n2)), vm.getBlockTimestamp());
        assertTrue(helper.shouldReveal(cu, address(ad), asset, 422e16, n2), "pending refresh commit MUST reveal");
    }
}

// ============================================================================
// 7. I-6 (+ R6-I-11 + legacy roster) & L-3 Cutover Script Regressions
// ============================================================================
contract R7_I6_L3_CutoverScriptTest is CutoverFixture {
    using stdStorage for StdStorage;

    function setUp() public override {
        super.setUp();
        _handAllToDeployer();
    }

    function _whitelistOutsideRoster(address who) internal {
        // Replicate pre-upgrade mapping-only liquidator without pushing to the enumerable roster
        stdstore.target(address(clearingHouse)).sig("whitelistedLiquidators(address)").with_key(who).checked_write(true);
    }

    function test_R7_I6_CooldownRerunSkipsFrozenLiquidatorSettersAndLegacyRosterReconciled() public {
        // 1) Legacy mapping-only NEW_LIQUIDATOR is reconciled into enumerable roster BEFORE old revoked
        address legacyKeeper = makeAddr("legacyKeeper");
        _whitelistOutsideRoster(legacyKeeper);
        assertTrue(clearingHouse.whitelistedLiquidators(legacyKeeper));

        CutoverBase.Config memory c = _config();
        c.newLiquidator = legacyKeeper;

        MultisigKeyCutover cutover = new MultisigKeyCutover();
        _keep(cutover.execute(c));
        assertEq(clearingHouse.whitelistedLiquidatorCount(), 1, "legacy keeper reconciled into roster");
        assertEq(clearingHouse.whitelistedLiquidatorAt(0), legacyKeeper);

        // 2) Simulate cancelled ClearingHouse transfer -> 7-day cooldown where setWhitelistedLiquidator reverts
        vm.prank(deployer);
        clearingHouse.transferOwnership(address(0));
        assertGt(clearingHouse.handoverCooldownUntil(), block.timestamp);
        // Rerun cutover during cooldown: liquidators already configured -> skips frozen setters & restarts transfer!
        _keep(cutover.execute(c));
        assertEq(clearingHouse.pendingOwner(), mainMs, "CH transfer restarted during cooldown");
    }

    function test_R7_L3_AcceptScriptAutoConfirmsAndVerifierRejectsUnconfirmedInheritedAnchor() public {
        CutoverBase.Config memory c = _config();
        MultisigKeyCutover cutover = new MultisigKeyCutover();
        _keep(cutover.execute(c));
        c = _config();

        // Manual acceptance WITHOUT confirmAnchorPublisher -> VerifyProtocolKeyState MUST reject!
        _warpPastAdminDelay();
        vm.startPrank(mainMs);
        address[] memory main = _mainOwnables();
        for (uint256 i = 0; i < main.length; i++) {
            ClearingHouse(payable(main[i])).acceptOwnership();
        }
        marketRegistry.acceptDefaultAdminTransfer();
        vault.acceptDefaultAdminTransfer();
        marketRegistry.revokeRole(marketRegistry.MARKET_ADMIN_ROLE(), deployer);
        marketRegistry.revokeRole(marketRegistry.PARAM_ADMIN_ROLE(), deployer);
        marketRegistry.revokeRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), deployer);
        vault.revokeRole(vault.VAULT_ADMIN_ROLE(), deployer);
        vm.stopPrank();
        vm.startPrank(oracleMs);
        cuOracle.acceptOwnership();
        cuOracle2.acceptOwnership();
        multiOracle.acceptOwnership();
        updatableOracle.acceptOwnership();
        collateralOracle.acceptOwnership();
        vm.stopPrank();

        assertTrue(cuOracle.anchorInherited());
        VerifyProtocolKeyState verifier = new VerifyProtocolKeyState();
        vm.expectRevert(bytes("CuOracle: inherited anchor publisher not confirmed"));
        verifier.execute(c);

        // Confirm manually -> verifier passes
        vm.startPrank(oracleMs);
        cuOracle.confirmAnchorPublisher(anchorMs);
        cuOracle2.confirmAnchorPublisher(anchorMs);
        vm.stopPrank();
        verifier.execute(c);

        // Now hand oracle ownership from oracleMs to deployer (default broadcast signer) and run
        // AcceptMultisigOwnership.execute(c) -> must auto-confirm inherited anchor on both CuOracles!
        _oracleMsHandsOraclesTo(deployer);
        c = _config();
        c.oldAdmin = oracleMs;
        c.oracleAdmin = deployer;
        c.oldOraclePublisher = oracleMs;
        c.acceptMain = false;
        c.acceptOracles = true;
        new AcceptMultisigOwnership().execute(c);

        assertFalse(cuOracle.anchorInherited(), "AcceptMultisigOwnership must auto-confirm cuOracle");
        assertFalse(cuOracle2.anchorInherited(), "AcceptMultisigOwnership must auto-confirm cuOracle2");
        assertEq(cuOracle.owner(), deployer);
        assertEq(cuOracle2.owner(), deployer);
        verifier.execute(c);
    }
}
