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
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {IVAMM} from "../../src/Interfaces/IVAMM.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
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
import {UpgradeClearingHouse} from "../../script/UpgradeClearingHouse.s.sol";
import {SeedAndUnpauseH100} from "../../script/SeedAndUnpauseH100.s.sol";
import {ChainGuard} from "../../script/ChainGuard.sol";
import {MultisigKeyCutover} from "../../script/MultisigKeyCutover.s.sol";
import {AcceptMultisigOwnership} from "../../script/AcceptMultisigOwnership.s.sol";
import {VerifyProtocolKeyState} from "../../script/VerifyProtocolKeyState.s.sol";
import {CutoverBase} from "../../script/CutoverBase.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MockERC20} from "../../script/MockERC20.sol";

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
    function requireListable(address oracle_, address reg_) external view {
        IndexWiring.requireListable(oracle_, reg_);
    }

    function safeMaxNetOI(IVAMM vamm_, uint256 imrBps, uint256 penBps) external view returns (uint128) {
        return SafeOiCaps.safeMaxNetOI(vamm_, imrBps, penBps);
    }

    function reconcileSafeOiCaps(ClearingHouse ch_, bytes32 marketId, IVAMM vamm_, uint256 imrBps, uint256 penBps)
        external
        returns (bool)
    {
        return SafeOiCaps.reconcileSafeOiCaps(ch_, marketId, vamm_, imrBps, penBps);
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
        assertEq(maxNet, 5650123326331108415, "exact BaseTest cross-book net cap");
        assertEq(maxGross, 11300246652662216830, "exact BaseTest gross cap (2x net)");

        // Identical initial vault funding to uncapped control (no extra probe deposit buffer!)
        int256 net = _migrateSize(1_600e18, maxNet);
        assertLt(net, 0, "capped migration must lose money");
        assertGe(usdc.balanceOf(address(vault)), 100_000e18, "vault covers honest depositor");
        vm.prank(honest);
        clearingHouse.withdraw(address(usdc), 100_000e18);
        assertEq(usdc.balanceOf(honest), 100_000e18);
    }

    function test_R7_H1_ExcessNetOIRejectedAndStricterCapsPreserved() public {
        vm.startPrank(admin);
        (, uint128 maxNet) =
            SafeOiCaps.configureSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 150);
        vm.stopPrank();

        fundAndDeposit(alice, 30_000e18);
        setOraclePrice(1_600e18);
        vm.prank(alice);
        vm.expectRevert(bytes4(keccak256("ExceedsMaxNetOI()")));
        clearingHouse.openPosition(ETH_PERP, false, maxNet + 1e18, 0, vm.getBlockTimestamp());

        // reconcileSafeOiCaps preserves stricter gross-only caps (gross < safeGross, net == 0)
        vm.startPrank(admin);
        clearingHouse.setOpenInterestCaps(ETH_PERP, 3e18, 0);
        assertTrue(SafeOiCaps.reconcileSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 150));
        (uint128 g1, uint128 n1) = clearingHouse.openInterestCaps(ETH_PERP);
        assertEq(g1, 3e18, "stricter grossCap < safeNet must not be loosened");
        assertEq(n1, 3e18, "netCap clamped to stricter grossCap");

        clearingHouse.setOpenInterestCaps(ETH_PERP, 8e18, 0);
        assertTrue(SafeOiCaps.reconcileSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 150));
        (uint128 g2, uint128 n2) = clearingHouse.openInterestCaps(ETH_PERP);
        assertEq(g2, 8e18, "stricter grossCap < safeGross must not be loosened");
        assertEq(n2, maxNet, "netCap tightened to safeNet");
        assertFalse(SafeOiCaps.reconcileSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 150), "already safe -> noop");
        vm.stopPrank();
    }

    function test_R7_H1_OwnerOffsettingForResetReservesAndDepegSafeNet() public {
        vm.startPrank(admin);
        (uint128 maxGross, uint128 maxNet) =
            SafeOiCaps.configureSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 150);
        vm.stopPrank();
        assertEq(maxGross, maxNet * 2);

        // Index moves up +20%; trader opens maxNet long, pushing mark up
        fundAndDeposit(alice, 50_000e18);
        fundAndDeposit(bob, 50_000e18);
        setOraclePrice(2_400e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, maxNet, 0, vm.getBlockTimestamp());

        // Owner/operator opens offsetting short (moving AWAY from +20% index) to offset net OI against index move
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

    function test_R7_H1_ExactH100CapFormulaViaSafeOiCaps() public {
        // Deploy a real vAMM with Sepolia H100 reserves (10,000e18 base, 42,200e18 quote) and call SafeOiCaps directly
        vAMM h100Impl = new vAMM();
        vAMM h100Vamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(h100Impl),
                    abi.encodeCall(vAMM.initialize, (address(clearingHouse), address(oracle), 422e16, 10_000e18, 1e18, 0, FUNDING_MAX_BPS_PER_HOUR, FUNDING_K))
                )
            )
        );
        R7ScriptHelperHarness helper = new R7ScriptHelperHarness();
        uint128 maxNet = helper.safeMaxNetOI(IVAMM(address(h100Vamm)), 1_000, 200);
        assertEq(maxNet, 125830975128527095610, "exact H100 cross-book safeMaxNetOI");
        assertEq(maxNet * 2, 251661950257054191220, "exact H100 maxGrossOI");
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

    function test_R7_L1_PostLockoutLeftoverSlotEvictableWithoutHanging() public {
        _setup(60, false);
        uint256 t0 = vm.getBlockTimestamp() + 10;
        vm.warp(t0);
        // Anchor commits at t0, p1 commits at t0 + 59 (shielded hold = 180s), anchor reveals at t0 + 60 -> lockout active
        vm.prank(key);
        cu.commitPrice(A, _h(2_000e18, "k"), t0);
        vm.warp(t0 + 59);
        vm.prank(p1);
        cu.commitPrice(A, _h(2_001e18, "a"), t0 + 59);
        vm.warp(t0 + 60);
        vm.prank(key);
        cu.updatePrices(A, 2_000e18, "k");
        assertTrue(cu.publisherSuspended(p1, A));

        // Lockout lapses at t0 + handoverPriceBound + 1 (3601s after anchor commit):
        // p1's leftover commit at t0 + 59 is STILL live under 3600s maxCommitAge (age = 3542s <= 3600s),
        // yet past the 180s bounded hold, so p2 evicts it cleanly via _suspendedCommitHold()!
        vm.warp(t0 + cu.handoverPriceBound() + 1);
        assertFalse(cu.publisherSuspended(p1, A));
        assertLe(vm.getBlockTimestamp() - cu.slotTimestamps(A), cu.maxCommitAge(), "commit still live under maxCommitAge");
        vm.prank(p2);
        cu.commitPrice(A, _h(2_002e18, "b"), vm.getBlockTimestamp());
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

        // Defense-in-depth: even if an accepted 3-word oracle later mutates to return 2 words or 0 bytes
        // while the market is ACTIVE (unpaused) and funding time has elapsed, vAMM._indexHistory / _indexUpdateAt
        // never panic, so BOTH live setOracle repair AND pauseMarket(true) succeed cleanly.
        R7ShortHistoryOracle mutableOracle = new R7ShortHistoryOracle(INITIAL_ETH_PRICE, 3, 1, address(marketRegistry));
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(mutableOracle));

        // Active market + elapsed funding + 0-byte history mutation -> setOracle repair exercises vAMM._indexHistory!
        uint256 snap = vm.snapshotState();
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        mutableOracle.setMalformed(0, 0);
        address good0 = address(new MockOracle(INITIAL_ETH_PRICE, 18));
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, good0);
        assertEq(marketRegistry.getMarket(ETH_PERP).oracle, good0);

        // Active market + elapsed funding + 2-word priceUpdateAt mutation -> pauseMarket AND setOracle succeed!
        vm.revertToState(snap);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        mutableOracle.setMalformed(2, 1);
        vm.prank(admin);
        marketRegistry.pauseMarket(ETH_PERP, true);
        assertTrue(marketRegistry.isPaused(ETH_PERP));

        address good2 = address(new MockOracle(INITIAL_ETH_PRICE, 18));
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, good2);
        assertEq(marketRegistry.getMarket(ETH_PERP).oracle, good2);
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

        // Exact short-side zero-shortfall boundary at 5% MMR / 2% penalty:
        // 190 bps (default) & 194 bps (exact floor) draw 0; 195 bps & 200 bps (old default) draw > 0!
        uint256 snap = vm.snapshotState();
        assertEq(_shortDraw(190), 0, "190 bps step must draw 0");
        vm.revertToState(snap);
        assertEq(_shortDraw(194), 0, "194 bps exact bound must draw 0");
        vm.revertToState(snap);
        assertGt(_shortDraw(195), 0, "195 bps exceeds short-side bound and draws from fund");
        vm.revertToState(snap);
        assertGt(_shortDraw(200), 0, "old 200 bps default draws from fund");
        vm.revertToState(snap);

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
        UpgradeClearingHouse upgrader = new UpgradeClearingHouse();
        uint128 negHole = uint128(int128(-500e6)); // bit 127 set

        // Signed proxy returns 0 for negative credit -> passes real UpgradeClearingHouse preflight
        R7MockLegacyUnsignedCH signedProxy = new R7MockLegacyUnsignedCH(0);
        upgrader.verifySignedHolePreflight(address(signedProxy), address(usdc), negHole);

        // Legacy unsigned proxy returns raw > int128.max -> reverts
        R7MockLegacyUnsignedCH legacyProxy = new R7MockLegacyUnsignedCH(uint256(negHole));
        vm.expectRevert(bytes("wipeout hole exceeds int128.max: cannot reinterpret as signed int128"));
        upgrader.verifySignedHolePreflight(address(legacyProxy), address(usdc), negHole);

        // Unknown proxy without getter -> reverts
        R7MockNoGetterCH unknownProxy = new R7MockNoGetterCH();
        vm.expectRevert(bytes("wipeout hole exceeds int128.max: cannot reinterpret as signed int128"));
        upgrader.verifySignedHolePreflight(address(unknownProxy), address(usdc), negHole);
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

        // Unlisted replacement market (adapter == address(0)): consumed fresh price skips, unrevealed reveals
        assertFalse(helper.shouldReveal(cu, address(0), asset, 422e16, n1), "unlisted already-revealed skips");
        assertTrue(helper.shouldReveal(cu, address(0), keccak256("UNLISTED"), 500e16, n1), "unlisted unrevealed reveals");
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


// ============================================================================
// 8. I-7: SeedAndUnpauseH100 end-to-end fresh run, 0-tx idempotent rerun,
//    paused-market + stale-JSON live oracle + stricter cap preservation,
//    and interrupted open-without-addMargin recovery
// ============================================================================
contract R7_I7_SeedAndUnpauseH100Test is BaseTest {
    bytes32 internal constant H100_PERP = keccak256("H100-PERP");
    bytes32 internal constant H100_ASSET = keccak256("H100");
    uint256 internal constant H100_PX = 422e16;
    uint256 internal constant LONG_PK = 0xA11CE;
    uint256 internal constant SHORT_PK = 0xB0B;

    MockERC20 internal usdc6;
    CuOracle internal cuH100;
    CuOracleAdapter internal adH100;
    vAMM internal vammH100;
    InsuranceFund internal fund6;
    FeeRouter internal router6;
    address internal seedLong;
    address internal seedShort;

    function setUp() public override {
        super.setUp();
        vm.chainId(ChainGuard.SEPOLIA);
        seedLong = vm.addr(LONG_PK);
        seedShort = vm.addr(SHORT_PK);

        // Hand admin/owner control to DEFAULT_SENDER (the script broadcast signer)
        vm.startPrank(admin);
        usdc6 = new MockERC20("USD Coin", "USDC", 6);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc6),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 200,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC"
            })
        );
        fund6 = new InsuranceFund(address(usdc6), address(clearingHouse));
        router6 = new FeeRouter(address(usdc6), address(fund6), treasury, address(clearingHouse), 5000, 5000);
        fund6.setFeeRouter(address(router6), true);
        fund6.setAuthorized(address(clearingHouse), true);

        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), DEFAULT_SENDER);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), DEFAULT_SENDER);
        marketRegistry.grantRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), DEFAULT_SENDER);
        clearingHouse.transferOwnership(DEFAULT_SENDER);
        vm.stopPrank();

        vm.startPrank(DEFAULT_SENDER);
        clearingHouse.acceptOwnership();
        cuH100 = new CuOracle(DEFAULT_SENDER, 1);
        cuH100.setMarketRegistry(address(marketRegistry));
        cuH100.registerAsset(H100_ASSET);
        adH100 = new CuOracleAdapter(address(cuH100), H100_ASSET, 12 hours);

        vAMM vammImpl = new vAMM();
        vammH100 = vAMM(
            address(
                new ERC1967Proxy(
                    address(vammImpl),
                    abi.encodeCall(vAMM.initialize, (address(clearingHouse), address(adH100), H100_PX, 10_000e18, 1e18, 0, FUNDING_MAX_BPS_PER_HOUR, FUNDING_K))
                )
            )
        );
        vammH100.setRegistry(address(marketRegistry));
        vm.stopPrank();

        usdc6.mint(seedLong, 5_000e6);
        usdc6.mint(seedShort, 5_000e6);
    }

    function _baseCtx() internal view returns (SeedAndUnpauseH100.RunCtx memory ctx) {
        ctx.cuOracle = address(cuH100);
        ctx.h100Adapter = address(adH100);
        ctx.registryAddr = address(marketRegistry);
        ctx.chAddr = address(clearingHouse);
        ctx.vault = address(vault);
        ctx.usdc = address(usdc6);
        ctx.feeRouter = address(router6);
        ctx.insuranceFund = address(fund6);
        ctx.targetVamm = address(vammH100);
        ctx.minPosSize = 1e18;
        ctx.keepAllowlist = false;
    }

    function test_R7_I7_FreshRun_IdempotentRerun_PausedStaleJsonAndPartialMarginRecovery() public {
        bytes32 nonce = keccak256("h100-r7");
        vm.prank(DEFAULT_SENDER);
        cuH100.commitPrice(H100_ASSET, keccak256(abi.encodePacked(H100_PX, nonce)), vm.getBlockTimestamp());
        vm.warp(vm.getBlockTimestamp() + 2);

        SeedAndUnpauseH100 script = new SeedAndUnpauseH100();
        SeedAndUnpauseH100.RunCtx memory ctx = _baseCtx();

        // 1. Fresh public run: lists H100-PERP, sets SafeOiCaps & reserve floors, seeds both sides, opens public
        script.execute(ctx, DEFAULT_SENDER, LONG_PK, SHORT_PK, nonce);
        assertFalse(clearingHouse.allowlistEnforced(), "public trading must be open");
        assertFalse(marketRegistry.isPaused(H100_PERP), "market must be unpaused");
        (uint128 gCap, uint128 nCap) = clearingHouse.openInterestCaps(H100_PERP);
        assertEq(nCap, 125830975128527095610, "exact H100 cross-book net cap");
        assertEq(gCap, 251661950257054191220, "exact H100 gross cap");
        assertGt(vammH100.minReserveBase(), 0);
        assertGt(vammH100.minReserveQuote(), 0);

        IClearingHouse.PositionView memory longBefore = clearingHouse.getPosition(seedLong, H100_PERP);
        IClearingHouse.PositionView memory shortBefore = clearingHouse.getPosition(seedShort, H100_PERP);
        assertEq(longBefore.size, int256(uint256(100e18)));
        assertEq(shortBefore.size, -int256(uint256(100e18)));

        // 2. Immediate rerun: MUST leave both seedLong and seedShort margins and vault balances unchanged
        uint256 longVaultBefore = vault.balanceOf(seedLong, address(usdc6));
        uint256 shortVaultBefore = vault.balanceOf(seedShort, address(usdc6));
        script.execute(ctx, DEFAULT_SENDER, LONG_PK, SHORT_PK, nonce);
        assertEq(clearingHouse.getPosition(seedLong, H100_PERP).margin, longBefore.margin, "seedLong margin unchanged on rerun");
        assertEq(clearingHouse.getPosition(seedShort, H100_PERP).margin, shortBefore.margin, "seedShort margin unchanged on rerun");
        assertEq(vault.balanceOf(seedLong, address(usdc6)), longVaultBefore, "seedLong vault balance unchanged on rerun");
        assertEq(vault.balanceOf(seedShort, address(usdc6)), shortVaultBefore, "seedShort vault balance unchanged on rerun");

        // 3. Paused-market + stale-JSON oracle + stricter gross-only cap (200e18, 0) rerun
        vm.startPrank(DEFAULT_SENDER);
        marketRegistry.pauseMarket(H100_PERP, true);
        clearingHouse.setOpenInterestCaps(H100_PERP, 200e18, 0);
        vm.stopPrank();
        SeedAndUnpauseH100.RunCtx memory staleCtx = _baseCtx();
        staleCtx.cuOracle = makeAddr("staleJsonCuOracle");
        staleCtx.h100Adapter = makeAddr("staleJsonAdapter");
        script.execute(staleCtx, DEFAULT_SENDER, LONG_PK, SHORT_PK, nonce);
        assertFalse(marketRegistry.isPaused(H100_PERP), "paused rerun must unpause");
        (uint128 gPreserved, uint128 nPreserved) = clearingHouse.openInterestCaps(H100_PERP);
        assertEq(gPreserved, 200e18, "stricter gross cap preserved");
        assertEq(nPreserved, 125830975128527095610, "net cap set to safeNet under stricter gross cap");

        // 4. Interrupted run recovery: close existing seeds and restore clean zero-OI state first,
        //    then simulate long2 opened WITHOUT addMargin and short2 not yet opened.
        uint256 snap = vm.snapshotState();
        vm.prank(seedLong);
        clearingHouse.closePosition(H100_PERP, 100e18, 0, vm.getBlockTimestamp());
        vm.prank(seedShort);
        clearingHouse.closePosition(H100_PERP, 100e18, type(uint256).max, vm.getBlockTimestamp());
        vm.prank(DEFAULT_SENDER);
        clearingHouse.setOpenInterestCaps(H100_PERP, 0, 0);
        uint256 long2Pk = 0xA11CE2;
        uint256 short2Pk = 0xB0B2;
        address long2 = vm.addr(long2Pk);
        address short2 = vm.addr(short2Pk);
        usdc6.mint(long2, 5_000e6);
        usdc6.mint(short2, 5_000e6);
        // Simulate partial run: long2 deposited and opened 100e18 WITHOUT addMargin
        vm.startPrank(long2);
        usdc6.approve(address(vault), 1_000e6);
        clearingHouse.deposit(address(usdc6), 1_000e6);
        clearingHouse.openPosition(H100_PERP, true, 100e18, type(uint256).max, vm.getBlockTimestamp());
        vm.stopPrank();
        uint256 long2MarginBefore = clearingHouse.getPosition(long2, H100_PERP).margin;
        uint256 long2VaultBefore = vault.balanceOf(long2, address(usdc6));
        assertLt(long2MarginBefore, 200e18, "long2 lacks SEED_MARGIN_X18 top-up");

        script.execute(staleCtx, DEFAULT_SENDER, long2Pk, short2Pk, nonce);
        IClearingHouse.PositionView memory long2After = clearingHouse.getPosition(long2, H100_PERP);
        IClearingHouse.PositionView memory short2After = clearingHouse.getPosition(short2, H100_PERP);
        assertEq(long2After.size, int256(uint256(100e18)), "long2 not double-opened");
        assertGe(long2After.margin, 242e18, "long2 margin recovered on rerun");
        assertEq(vault.balanceOf(long2, address(usdc6)), long2VaultBefore, "long2 not double-deposited on margin recovery");
        assertEq(short2After.size, -int256(uint256(100e18)), "short2 opened on rerun");
        assertGe(short2After.margin, 242e18, "short2 margined on rerun");
        vm.revertToState(snap);
    }
}
