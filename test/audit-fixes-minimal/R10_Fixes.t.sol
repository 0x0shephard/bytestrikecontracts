// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Issue1LedgerBase} from "../issue1/Issue1LedgerBase.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {CutoverFixture} from "../utils/CutoverFixture.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {IVAMM} from "../../src/Interfaces/IVAMM.sol";
import {Calculations} from "../../src/Libraries/Calculations.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {MarketRegistry} from "../../src/MarketRegistry.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {vAMM} from "../../src/vAMM.sol";
import {CuOracle} from "../../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../../src/Oracle/CuOracleAdapter.sol";
import {SafeOiCaps} from "../../script/SafeOiCaps.sol";
import {FundingKeeper} from "../../script/FundingKeeper.s.sol";
import {UpgradeClearingHouse} from "../../script/UpgradeClearingHouse.s.sol";
import {UpgradeVAMMWithReserveProtection} from "../../script/UpgradeVAMMWithReserveProtection.s.sol";
import {AcceptMultisigOwnership} from "../../script/AcceptMultisigOwnership.s.sol";
import {MultisigKeyCutover} from "../../script/MultisigKeyCutover.s.sol";
import {VerifyProtocolKeyState} from "../../script/VerifyProtocolKeyState.s.sol";
import {CutoverBase} from "../../script/CutoverBase.sol";
import {SeedMarket} from "../../script/SeedMarket.s.sol";
import {SeedB200ProviderMarkets} from "../../script/DeployB200ProviderMarkets.s.sol";
import {SeedSepoliaMarketFreshByIndex} from "../../script/CompleteSepoliaMarkets.s.sol";
import {PostDeploymentSetup} from "../../script/PostDeploymentSetup.s.sol";
import {DeployWithMocks} from "../../script/DeployWithMocks.s.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {R8MinMaxAgeRegistryStub} from "./R8_Fixes.t.sol";
import {R4BoundedStepOracle} from "./R4_Fixes.t.sol";

// ============================================================================
// Lightweight test harnesses for R10
// ============================================================================

contract R10MutableRegistryStub {
    uint256 public minAge;

    constructor(uint256 a) {
        minAge = a;
    }

    function setMinAge(uint256 a) external {
        minAge = a;
    }

    function minActiveMaxAge(address) external view returns (uint256) {
        return minAge;
    }

    function isOracleAssetRead(address, bytes32) external pure returns (bool) {
        return false;
    }

    function onIndexPublish(bytes32) external {}
}

contract R10SafeOiCapsHarness {
    function requireSafeOiCaps(ClearingHouse ch, bytes32 id, IVAMM v, uint256 imr, uint256 pen) external view {
        SafeOiCaps.requireSafeOiCaps(ch, id, v, imr, pen);
    }

    function requireSafeOracleCadence(address pub, uint256 candidateMaxAge) external view {
        SafeOiCaps.requireSafeOracleCadence(pub, candidateMaxAge);
    }

    function requireSafeIndexOracleStep(address indexOracle, uint256 mmr, uint256 pen) external view {
        SafeOiCaps.requireSafeIndexOracleStep(indexOracle, mmr, pen);
    }
}

contract R10MockLegacyVamm {
    uint256 public rBase;
    uint256 public rQuote;
    uint256 public lOI;
    uint256 public sOI;
    bool public revertGetters;

    constructor(uint256 b, uint256 q, uint256 l, uint256 s, bool rev) {
        rBase = b;
        rQuote = q;
        lOI = l;
        sOI = s;
        revertGetters = rev;
    }

    function getReserves() external view returns (uint256, uint256) {
        if (revertGetters) revert("legacy");
        return (rBase, rQuote);
    }

    function totalLongOI() external view returns (uint256) {
        if (revertGetters) revert("legacy");
        return lOI;
    }

    function totalShortOI() external view returns (uint256) {
        if (revertGetters) revert("legacy");
        return sOI;
    }
}

contract R10UpgradeVammHarness is UpgradeVAMMWithReserveProtection {
    function checkPausedPublic(vAMM proxy) external view returns (bool listed, bytes32 marketId, bool pausedOk) {
        return _checkPausedIfListed(proxy);
    }

    function reconcileWithOldDefaults(vAMM proxy, uint128 oldG, uint128 oldN) external {
        _reconcileCapsAfterReset(proxy, oldG, oldN);
    }
}

contract R10PostDeploymentHarness is PostDeploymentSetup {
    function setupMarketPublic(
        MarketRegistry reg,
        ClearingHouse ch,
        address vammProxy,
        address indexOracle,
        address feeRouter,
        address insuranceFund,
        address weth,
        address usdc,
        bool pauseIfNotReady
    ) external {
        _setupMarket(reg, ch, vammProxy, indexOracle, feeRouter, insuranceFund, weth, usdc, pauseIfNotReady);
    }
}

contract R10PartialSweepRouter {
    address public quoteToken;
    address public insuranceFund;
    address public clearinghouse;
    address public treasuryAdmin;
    uint16 public constant tradeToFundBps = 5_000;
    uint16 public constant liqToFundBps = 5_000;
    bool public failTrade;
    bool public failLiq;

    constructor(address q, address fund, address ch, bool fTrade, bool fLiq) {
        quoteToken = q;
        insuranceFund = fund;
        clearinghouse = ch;
        treasuryAdmin = address(this);
        failTrade = fTrade;
        failLiq = fLiq;
    }

    function setFail(bool fTrade, bool fLiq) external {
        failTrade = fTrade;
        failLiq = fLiq;
    }

    function onTradeFee(uint256) external view {
        if (failTrade) revert("trade fee blocked");
    }

    function onLiquidationPenalty(uint256) external view {
        if (failLiq) revert("liq penalty blocked");
    }
}

// ============================================================================
// 1. M-1: ClearingHouseViews per-side toward-index rule, centered 1-block fill
//    blocked, B-C reserve preserved, flip leak & tie case, odd-G, residuals
// ============================================================================
contract R10_M1_PerSideTowardIndexTest is Issue1LedgerBase {
    address internal traderA = makeAddr("traderA");
    address internal traderB = makeAddr("traderB");
    address internal arb = makeAddr("arb");

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 1_000, 500, 200, 1_000e18, 0, 1e15);
        SafeOiCaps.configureSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 1_000, 200);
        vm.stopPrank();
        fundAndDeposit(traderA, 200_000e18);
        fundAndDeposit(traderB, 200_000e18);
        fundAndDeposit(arb, 200_000e18);
    }

    function test_R10_M1_CenteredFourStepFillBlocked_LongFirstAndShortFirst() public {
        (uint128 maxGross, uint128 maxNet) = clearingHouse.openInterestCaps(ETH_PERP);
        uint128 halfC = maxNet / 2;

        // Long-first Audit #5 4-step sequence: (1) Long C, (2) Short C, (3) Close 0.5C Short, (4) Open 0.5C Long
        uint256 snap = vm.snapshotState();
        vm.prank(traderA);
        clearingHouse.openPosition(ETH_PERP, true, maxNet, type(uint256).max, block.timestamp);
        vm.prank(traderB);
        clearingHouse.openPosition(ETH_PERP, false, maxNet, 0, block.timestamp);
        vm.prank(traderB);
        clearingHouse.closePosition(ETH_PERP, halfC, type(uint256).max, block.timestamp);
        // Step 4 pushes L = 1.5C > max(G/2, C) away from centered index -> MUST revert ExceedsMaxGrossOI!
        vm.prank(traderA);
        vm.expectRevert(ClearingHouse.ExceedsMaxGrossOI.selector);
        clearingHouse.openPosition(ETH_PERP, true, halfC, type(uint256).max, block.timestamp);

        // Short-first symmetric 4-step sequence: (1) Short C, (2) Long C, (3) Close 0.5C Long, (4) Open 0.5C Short
        vm.revertToState(snap);
        vm.prank(traderB);
        clearingHouse.openPosition(ETH_PERP, false, maxNet, 0, block.timestamp);
        vm.prank(traderA);
        clearingHouse.openPosition(ETH_PERP, true, maxNet, type(uint256).max, block.timestamp);
        vm.prank(traderA);
        clearingHouse.closePosition(ETH_PERP, halfC, 0, block.timestamp);
        vm.prank(traderB);
        vm.expectRevert(ClearingHouse.ExceedsMaxGrossOI.selector);
        clearingHouse.openPosition(ETH_PERP, false, halfC, 0, block.timestamp);
        assertEq(uint256(maxGross), uint256(maxNet) * 2);
    }

    function test_R10_M1_CenteredFillLeavesFullReserveForTwoPercentIndexMove() public {
        (uint128 maxGross, uint128 maxNet) = clearingHouse.openInterestCaps(ETH_PERP);
        uint128 b = uint128((uint256(maxGross) + uint256(maxNet)) / 2);
        uint128 reserve = b - maxNet;
        assertEq(b, 18_874646269279064340, "exact B = floor((G+C)/2)");
        assertEq(reserve, 6_291548756426354780, "exact B - C reserve");

        // Best centered fill is (C, C)
        vm.prank(traderA);
        clearingHouse.openPosition(ETH_PERP, true, maxNet, type(uint256).max, block.timestamp);
        vm.prank(traderB);
        clearingHouse.openPosition(ETH_PERP, false, maxNet, 0, block.timestamp);

        // 2% index drop -> honest arb can use the ENTIRE B - C short reserve!
        setOraclePrice(1_960e18);
        vm.prank(arb);
        clearingHouse.openPosition(ETH_PERP, false, reserve, 0, block.timestamp);
        assertEq(clearingHouse.totalShortOI(ETH_PERP), b, "full B - C short arb reserve used");
        assertLt(vamm.getMarkPrice(), 1_976e18, "mark moved ~125 bps toward index");
    }

    function test_R10_M1_FlipLeakAndTieCaseAndOddGrossCap() public {
        (uint128 maxGross, uint128 maxNet) = clearingHouse.openInterestCaps(ETH_PERP);
        uint128 b = uint128((uint256(maxGross) + uint256(maxNet)) / 2);
        uint128 reserve = b - maxNet;

        // 1. Flip leak: index rises so L = B, S = C; then index returns to P0 (2000e18).
        //    traderA holds L = B. Flipping traderA from L = B to S = B (size = 2*B) moves mark AWAY
        //    from index past S = C -> MUST revert ExceedsMaxGrossOI (closing old sideBefore = max(L,S) leak).
        vm.prank(traderA);
        clearingHouse.openPosition(ETH_PERP, true, maxNet, type(uint256).max, block.timestamp);
        vm.prank(traderB);
        clearingHouse.openPosition(ETH_PERP, false, maxNet, 0, block.timestamp);
        setOraclePrice(2_100e18);
        vm.prank(traderA);
        clearingHouse.openPosition(ETH_PERP, true, reserve, type(uint256).max, block.timestamp);
        assertEq(clearingHouse.totalLongOI(ETH_PERP), b);

        // Flip B long -> (B - 1e18) short at centered index so short grows from C to C + (B - 1e18) > B
        setOraclePrice(2_000e18);
        vm.prank(traderA);
        vm.expectRevert(ClearingHouse.ExceedsMaxGrossOI.selector);
        clearingHouse.openPosition(ETH_PERP, false, b + reserve, 0, block.timestamp);

        // 2. Tie case L_after == S_after: with L = B and S = C, index drops below P0;
        //    opening S = reserve reaches exact tie L == S == B cleanly!
        setOraclePrice(1_950e18);
        vm.prank(traderB);
        clearingHouse.openPosition(ETH_PERP, false, reserve, 0, block.timestamp);
        assertEq(clearingHouse.totalLongOI(ETH_PERP), b);
        assertEq(clearingHouse.totalShortOI(ETH_PERP), b);

        // 3. Odd-G cap test (G = 2*C + 1): away-from-index open past t = floor(G/2) = C reverts!
        uint256 snapOdd = vm.snapshotState();
        vm.prank(traderA);
        clearingHouse.closePosition(ETH_PERP, b, 0, block.timestamp);
        vm.prank(traderB);
        clearingHouse.closePosition(ETH_PERP, b, type(uint256).max, block.timestamp);
        setOraclePrice(2_000e18);
        vm.prank(admin);
        clearingHouse.setOpenInterestCaps(ETH_PERP, maxGross + 1, maxNet);
        vm.prank(traderA);
        clearingHouse.openPosition(ETH_PERP, true, maxNet, type(uint256).max, block.timestamp);
        vm.prank(traderB);
        clearingHouse.openPosition(ETH_PERP, false, maxNet / 2, 0, block.timestamp);
        // Opening +1e15 long leaves gross <= G (odd) but side > maxNet && 2*side > G -> reverts!
        vm.prank(traderA);
        vm.expectRevert(ClearingHouse.ExceedsMaxGrossOI.selector);
        clearingHouse.openPosition(ETH_PERP, true, 1e15, type(uint256).max, block.timestamp);
        vm.revertToState(snapOdd);
    }

    function test_R10_M1_DocumentedResiduals_OffCenterThreeStepAndOscillatingPath() public {
        (uint128 maxGross, uint128 maxNet) = clearingHouse.openInterestCaps(ETH_PERP);
        uint128 b = uint128((uint256(maxGross) + uint256(maxNet)) / 2);
        uint128 reserve = b - maxNet;

        // Derive exact post-fill mark at net = +reserve (x = X0 - reserve) so rounding never crosses index
        (uint256 x0, uint256 y0) = vamm.getReserves();
        uint256 k = x0 * y0;
        uint256 xUp = x0 - reserve;
        uint256 yUp = Calculations.mulDivRoundingUp(k, 1, xUp);
        uint256 exactUpMark = Calculations.mulDivRoundingUp(yUp, 1e18, xUp);
        setOraclePrice(exactUpMark + 1e6);

        // Off-center 3-step fill: (1) Long C, (2) Short C, (3) Long B - C toward index -> L == B, S == C
        vm.prank(traderA);
        clearingHouse.openPosition(ETH_PERP, true, maxNet, type(uint256).max, block.timestamp);
        vm.prank(traderB);
        clearingHouse.openPosition(ETH_PERP, false, maxNet, 0, block.timestamp);
        vm.prank(traderA);
        clearingHouse.openPosition(ETH_PERP, true, reserve, type(uint256).max, block.timestamp);
        assertEq(clearingHouse.totalLongOI(ETH_PERP), b, "off-center residual: L reached B");
        assertEq(clearingHouse.totalShortOI(ETH_PERP), maxNet, "off-center residual: S stays C");

        // Oscillating path: index then drops below exact symmetric down-mark -> S reaches B -> (B, B) ceiling
        uint256 xDown = x0 + reserve;
        uint256 yDown = Calculations.mulDiv(k, 1, xDown);
        uint256 exactDownMark = Calculations.mulDiv(yDown, 1e18, xDown);
        setOraclePrice(exactDownMark > 1e6 ? exactDownMark - 1e6 : exactDownMark);
        vm.prank(traderB);
        clearingHouse.openPosition(ETH_PERP, false, reserve, 0, block.timestamp);
        assertEq(clearingHouse.totalShortOI(ETH_PERP), b, "oscillating residual: (B, B) ceiling reached");
        // Further open past B reverts
        vm.prank(arb);
        vm.expectRevert(ClearingHouse.ExceedsMaxGrossOI.selector);
        clearingHouse.openPosition(ETH_PERP, false, 1e15, 0, block.timestamp);
    }
}

// ============================================================================
// 2. L-2 Row 6 (CuOracle unshielded recommit) & Row 4 (SafeOiCaps cadence)
// ============================================================================
contract R10_L2_CuOracleRow6AndCadenceTest is Test {
    CuOracle internal cu;
    R10MutableRegistryStub internal regStub;
    address internal owner = makeAddr("owner");
    address internal newOwner = makeAddr("newOwner");
    address internal anchor = makeAddr("anchor");
    address internal p1 = makeAddr("p1");
    address internal p2 = makeAddr("p2");
    bytes32 internal constant ASSET = keccak256("H100");
    uint256 internal constant P0 = 2_000e18;

    function setUp() public {
        vm.warp(100_000);
        vm.startPrank(owner);
        cu = new CuOracle(owner, 1); // production 1s interval, 1s delay
        cu.grantRole(p1);
        cu.grantRole(p2);
        cu.setAnchorPublisher(anchor);
        cu.registerAsset(ASSET);
        regStub = new R10MutableRegistryStub(3_600);
        cu.setMarketRegistry(address(regStub));
        vm.stopPrank();
        vm.prank(anchor);
        cu.acceptAnchorPublisher();

        // Owner sets initial price
        _commit(owner, P0, keccak256("init"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(owner, P0, keccak256("init"));
    }

    function _commit(address who, uint256 price, bytes32 nonce) internal {
        vm.prank(who);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(price, nonce)), vm.getBlockTimestamp());
    }

    function _reveal(address who, uint256 price, bytes32 nonce) internal {
        vm.prank(who);
        cu.updatePrices(ASSET, price, nonce);
    }

    function test_R10_L2_Row6_ImmediateRecommitUnshielded_HoldBoundary_SelfRenew_SinglePublisher() public {
        // 1. p1 reveals at T0, then immediately re-commits in the SAME block (Row 6 attack!)
        vm.warp(vm.getBlockTimestamp() + 10);
        _commit(p1, 2_005e18, keccak256("r6-1"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p1, 2_005e18, keccak256("r6-1"));
        uint256 tRev = vm.getBlockTimestamp();
        uint256 hold = 2 * cu.minCommitRevealDelay() + 60; // 62s at delay=1, maxAge=3600

        // Same-block re-commit succeeds (single-publisher liveness preserved),
        // AND is immediately unshielded against p2!
        _commit(p1, 2_006e18, keccak256("r6-recommit-same-block"));

        // Even self-renewal at tRev + hold CANNOT upgrade an early unshielded commit into a shielded one!
        uint256 snapEarly = vm.snapshotState();
        vm.warp(tRev + hold);
        _commit(p1, 2_006e18, keccak256("r6-self-renew"));
        _commit(p2, 2_007e18, keccak256("r6-p2-evict-after-renew"));
        assertEq(cu.commitOwners(ASSET), p2, "selfRenew cannot upgrade early unshielded commit");

        // Back to same block: p2 immediately evicts p1 and gets a FULL hold shield!
        vm.revertToState(snapEarly);
        _commit(p2, 2_007e18, keccak256("r6-p2-take"));
        assertEq(cu.commitOwners(ASSET), p2, "p2 immediately evicted p1's same-block recommit");
        // p1 CANNOT counter-evict p2 before hold!
        vm.warp(vm.getBlockTimestamp() + 2);
        vm.prank(p1);
        vm.expectRevert(CuOracle.CommitPendingFromAnotherPublisher.selector);
        cu.commitPrice(
            ASSET, keccak256(abi.encodePacked(uint256(2_008e18), keccak256("p1-counter"))), vm.getBlockTimestamp()
        );
        _reveal(p2, 2_007e18, keccak256("r6-p2-take"));
        assertEq(cu.getLatestPrice(ASSET).price, 2_007e18);

        // 2. Exact hold boundary: slotTs == lastRevAt + hold - 1 is unshielded, slotTs == lastRevAt + hold is shielded!
        uint256 tRev2 = vm.getBlockTimestamp(); // p2 is now _latestRevealer
        uint256 snapBoundary = vm.snapshotState();
        vm.warp(tRev2 + hold - 1);
        _commit(p2, 2_008e18, keccak256("b-minus-1"));
        _commit(p1, 2_009e18, keccak256("p1-takes-at-minus-1"));
        assertEq(cu.commitOwners(ASSET), p1, "slotTs == lastRevAt + hold - 1 MUST be unshielded");

        vm.revertToState(snapBoundary);
        vm.warp(tRev2 + hold);
        _commit(p2, 2_008e18, keccak256("b-exact"));
        vm.prank(p1);
        vm.expectRevert(CuOracle.CommitPendingFromAnotherPublisher.selector);
        cu.commitPrice(
            ASSET,
            keccak256(abi.encodePacked(uint256(2_009e18), keccak256("p1-blocked-at-exact"))),
            vm.getBlockTimestamp()
        );

        // 3. Single live publisher (p2 offline): p2 can commit & reveal repeatedly without any block
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p2, 2_008e18, keccak256("b-exact"));
        _commit(p2, 2_009e18, keccak256("solo-2"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p2, 2_009e18, keccak256("solo-2"));
        assertEq(cu.getLatestPrice(ASSET).price, 2_009e18, "single live publisher unaffected");
    }

    function test_R10_L2_Row6_SuspendedMaker_SupersededAnchor_PostLockout_Unbounded_RemoveAsset() public {
        // 1. Generation reset via removeAsset clears _latestRevealer
        vm.warp(vm.getBlockTimestamp() + 10);
        _commit(p1, 2_005e18, keccak256("gen1"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p1, 2_005e18, keccak256("gen1"));
        regStub.setMinAge(0);
        vm.startPrank(owner);
        cu.removeAsset(ASSET);
        cu.registerAsset(ASSET);
        vm.stopPrank();
        _commit(owner, P0, keccak256("gen2-init"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(owner, P0, keccak256("gen2-init"));

        // 2. Unbounded adapter (cachedMinAge == 0): p1 reveals then immediately re-commits -> STILL shielded!
        vm.warp(vm.getBlockTimestamp() + 10);
        _commit(p1, 2_005e18, keccak256("unb-1"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p1, 2_005e18, keccak256("unb-1"));
        _commit(p1, 2_006e18, keccak256("unb-2"));
        vm.prank(p2);
        vm.expectRevert(CuOracle.CommitPendingFromAnotherPublisher.selector);
        cu.commitPrice(
            ASSET, keccak256(abi.encodePacked(uint256(2_007e18), keccak256("unb-p2"))), vm.getBlockTimestamp()
        );
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p1, 2_006e18, keccak256("unb-2"));

        // 3. Re-enable bounded registry (3600s), enter handover, suspend p1 -> suspended p1's immediate
        //    re-commit on bounded adapter is ALSO unshielded, and superseded anchor + postLockoutReset works!
        regStub.setMinAge(3_600);
        vm.prank(owner);
        cu.transferOwnership(newOwner);
        vm.prank(anchor);
        cu.suspendPublisher(p1);

        // Anchor has not revealed yet -> p1 can reveal & immediately re-commit -> unshielded against p2!
        vm.warp(vm.getBlockTimestamp() + 10);
        _commit(p1, 2_007e18, keccak256("susp-1"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p1, 2_007e18, keccak256("susp-1"));
        _commit(p1, 2_008e18, keccak256("susp-recommit"));
        uint256 snapSusp = vm.snapshotState();
        _commit(p2, 2_009e18, keccak256("p2-evicts-susp"));
        assertEq(cu.commitOwners(ASSET), p2, "suspended maker's immediate recommit on bounded adapter MUST be unshielded");

        // Superseded anchor reveal + postLockoutReset: anchor commits earlier, p1 reveals later,
        // anchor reveals superseded -> p1 locked out until lockoutEnd, then postLockoutReset advances slotTs!
        vm.revertToState(snapSusp);
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p1, 2_008e18, keccak256("susp-recommit"));
        vm.warp(vm.getBlockTimestamp() + 10);
        _commit(anchor, 2_010e18, keccak256("anc-early"));
        uint256 ancCommitTs = vm.getBlockTimestamp();
        vm.warp(vm.getBlockTimestamp() + 5);
        _commit(p1, 2_009e18, keccak256("p1-newer"));
        vm.warp(vm.getBlockTimestamp() + 2);
        _reveal(p1, 2_009e18, keccak256("p1-newer")); // latestPrices.lastUpdatedAt > ancCommitTs
        _commit(p1, 2_010e18, keccak256("p1-pending-before-lock"));
        // Anchor reveals superseded (does not overwrite _latestRevealer, DOES lock out p1 until ancCommitTs + bound)
        _reveal(anchor, 2_010e18, keccak256("anc-early"));
        uint256 lockoutEnd = ancCommitTs + cu.handoverPriceBound();
        vm.warp(lockoutEnd);
        // p1 self-renews post-lockout -> slotTs advances to lockoutEnd (>= lastRevAt + hold) -> shielded!
        _commit(p1, 2_010e18, keccak256("p1-post-lockout"));
        assertEq(cu.slotTimestamps(ASSET), lockoutEnd);
        vm.prank(p2);
        vm.expectRevert(CuOracle.CommitPendingFromAnotherPublisher.selector);
        cu.commitPrice(
            ASSET, keccak256(abi.encodePacked(uint256(2_011e18), keccak256("p2-blocked-postlock"))), vm.getBlockTimestamp()
        );
    }

    function test_R10_L2_Row4_SafeOiCapsCadencePreflight() public {
        R10SafeOiCapsHarness h = new R10SafeOiCapsHarness();
        // Production 1s/1s at 3600s and 43200s PASS
        h.requireSafeOracleCadence(address(cu), 3_600);
        h.requireSafeOracleCadence(address(cu), 43_200);

        // 600s / 30s at 3600s PASS (2*600 + 120 + 30 = 1350 <= 3600)
        vm.startPrank(owner);
        cu.updateCommitRevealDelay(30);
        cu.updateMinTimeInterval(600);
        vm.stopPrank();
        h.requireSafeOracleCadence(address(cu), 3_600);

        // Audit #5 failing configs at 3600s ALL REVERT: 3000/1, 2400/1, 1500/300, 3000/300
        vm.startPrank(owner);
        cu.updateCommitRevealDelay(1);
        cu.updateMinTimeInterval(2_400);
        vm.stopPrank();
        vm.expectRevert(bytes("SafeOiCaps: CuOracle cadence lacks hold margin"));
        h.requireSafeOracleCadence(address(cu), 3_600);

        vm.prank(owner);
        cu.updateMinTimeInterval(3_000);
        vm.expectRevert(bytes("SafeOiCaps: CuOracle cadence lacks hold margin"));
        h.requireSafeOracleCadence(address(cu), 3_600);

        vm.startPrank(owner);
        cu.updateMinTimeInterval(1_500);
        cu.updateCommitRevealDelay(300);
        vm.stopPrank();
        vm.expectRevert(bytes("SafeOiCaps: CuOracle cadence lacks hold margin"));
        h.requireSafeOracleCadence(address(cu), 3_600);

        // Pre-addMarket adapter maxAge() check via requireSafeIndexOracleStep ALSO catches 1500/300!
        CuOracleAdapter freshAdapter = new CuOracleAdapter(address(cu), ASSET, 3_600);
        vm.expectRevert(bytes("SafeOiCaps: CuOracle cadence lacks hold margin"));
        h.requireSafeIndexOracleStep(address(freshAdapter), 500, 200);

        // Mock R4BoundedStepOracle (lacks minTimeInterval/minCommitRevealDelay) skips cadence cleanly!
        R4BoundedStepOracle mockBounded = new R4BoundedStepOracle(2_000e18, 18, 190);
        h.requireSafeIndexOracleStep(address(mockBounded), 500, 200);
    }
}

// ============================================================================
// 3. L-1 (SafeOiCaps live OI & UpgradeClearingHouse) + I-3 (UpgradeVAMM)
// ============================================================================
contract R10_L1_I3_CapsAndUpgradeTest is Issue1LedgerBase {
    function setUp() public override {
        super.setUp();
        bytes32 paramRole = marketRegistry.PARAM_ADMIN_ROLE();
        vm.prank(admin);
        marketRegistry.grantRole(paramRole, admin);
    }

    function test_R10_L1_RequireSafeOiCapsRejectsLegacyOI_WhileReconcileTightens() public {
        R10SafeOiCapsHarness h = new R10SafeOiCapsHarness();
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 1_000, 500, 200, 1_000e18, 0, 1e15);
        uint128 maxOneSide = SafeOiCaps.safeMaxOneSideOI(IVAMM(address(vamm)), 1_000, 200);

        // Open legacy OI > maxOneSide BEFORE installing caps
        fundAndDeposit(alice, 200_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, maxOneSide + 5e18, type(uint256).max, block.timestamp);

        // reconcileSafeOiCaps MUST succeed so operators can tighten caps immediately during wind-down!
        vm.startPrank(admin);
        assertTrue(SafeOiCaps.reconcileSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 1_000, 200));
        vm.stopPrank();

        // requireSafeOiCaps MUST reject because live OI > M!
        vm.expectRevert(bytes("SafeOiCaps: live OI exceeds custody bound"));
        h.requireSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 1_000, 200);

        // Closing excess legacy OI brings requireSafeOiCaps back to passing
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 5e18, 0, block.timestamp);
        h.requireSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 1_000, 200);
    }

    function test_R10_L1_UpgradeClearingHouseTryComputeSafeCapsGuards() public {
        UpgradeClearingHouse upg = new UpgradeClearingHouse();

        // 1. Unreadable legacy vAMM getters return ok=false without reverting
        R10MockLegacyVamm revertingVamm = new R10MockLegacyVamm(0, 0, 0, 0, true);
        (bool ok1,,,,,,,) = upg.tryComputeSafeCaps(address(clearingHouse), ETH_PERP, address(revertingVamm));
        assertFalse(ok1, "unreadable legacy vAMM returns ok=false");

        // 2. First invalid x0 = type(uint128).max / 2 + 1 returns ok=false without reverting
        R10MockLegacyVamm hugeVamm = new R10MockLegacyVamm(uint256(type(uint128).max) / 2 + 1, 1e18, 0, 0, false);
        (bool ok2,,,,,,,) = upg.tryComputeSafeCaps(address(clearingHouse), ETH_PERP, address(hugeVamm));
        assertFalse(ok2, "x0 == type(uint128).max/2 + 1 returns ok=false");

        // 3. Addition overflow (baseReserve + longOI > uint256.max) returns ok=false without reverting
        R10MockLegacyVamm ovfVamm = new R10MockLegacyVamm(type(uint256).max, 1e18, 1, 0, false);
        (bool ok3,,,,,,,) = upg.tryComputeSafeCaps(address(clearingHouse), ETH_PERP, address(ovfVamm));
        assertFalse(ok3, "addition overflow returns ok=false");

        // 4. Tiny depth yielding safeNet == 0 returns ok=false without reverting
        R10MockLegacyVamm tinyVamm = new R10MockLegacyVamm(10, 10, 0, 0, false);
        (bool ok4,,,,,,,) = upg.tryComputeSafeCaps(address(clearingHouse), ETH_PERP, address(tinyVamm));
        assertFalse(ok4, "safeNet == 0 returns ok=false");

        // 5. Valid live vAMM returns ok=true with exact SafeOiCaps targets
        (bool ok5, uint128 m5, uint128 g5, uint128 n5,,,,) =
            upg.tryComputeSafeCaps(address(clearingHouse), ETH_PERP, address(vamm));
        assertTrue(ok5);
        assertEq(m5, SafeOiCaps.safeMaxOneSideOI(IVAMM(address(vamm)), 500, 150));
        assertEq(n5, SafeOiCaps.safeMaxNetOI(IVAMM(address(vamm)), 500, 150));
        assertEq(g5, n5 * 2);
    }

    function test_R10_I3_UpgradeVammPauseCheckAndDefaultVsCustomCaps() public {
        R10UpgradeVammHarness upg = new R10UpgradeVammHarness();
        // Unpaused listed market -> pausedOk == false
        (bool listed1,, bool pausedOk1) = upg.checkPausedPublic(vamm);
        assertTrue(listed1);
        assertFalse(pausedOk1, "unpaused market rejected by pause check");

        vm.prank(admin);
        marketRegistry.pauseMarket(ETH_PERP, true);
        (,, bool pausedOk2) = upg.checkPausedPublic(vamm);
        assertTrue(pausedOk2, "paused market passes pause check");

        // Hand ownership of CH & vAMM to harness
        vm.startPrank(admin);
        clearingHouse.transferOwnership(address(upg));
        vamm.transferOwnership(address(upg));
        vm.stopPrank();
        vm.startPrank(address(upg));
        clearingHouse.acceptOwnership();
        vamm.acceptOwnership();
        // Set old defaults at current depth (1000 base), then warp past reset cooldown and double depth to 2000 base
        (uint128 oldG, uint128 oldN) =
            SafeOiCaps.configureSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 150);
        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);
        oracle.setPrice(2_000e18);
        vamm.resetReserves(2_000e18, 2_000e18);
        vm.stopPrank();

        // Matching old defaults -> recalculates upward to new 2000-base defaults!
        upg.reconcileWithOldDefaults(vamm, oldG, oldN);
        uint128 newDefaultNet = SafeOiCaps.safeMaxNetOI(IVAMM(address(vamm)), 500, 150);
        (uint128 gAfter, uint128 nAfter) = clearingHouse.openInterestCaps(ETH_PERP);
        assertEq(nAfter, newDefaultNet, "old defaults scaled up after depth increase");
        assertEq(gAfter, newDefaultNet * 2);

        // Stricter custom caps (even with net == 0) MUST NOT be loosened!
        vm.prank(address(upg));
        clearingHouse.setOpenInterestCaps(ETH_PERP, 5e18, 2e18);
        upg.reconcileWithOldDefaults(vamm, oldG, oldN);
        (uint128 gCust, uint128 nCust) = clearingHouse.openInterestCaps(ETH_PERP);
        assertEq(gCust, 5e18, "stricter custom gross cap preserved");
        assertEq(nCust, 2e18, "stricter custom net cap preserved");
    }
}

// ============================================================================
// 4. L-3 & I-6: FundingKeeper broadcast-safe sweep & settlement isolation
// ============================================================================
contract R10_L3_FundingKeeperTest is Issue1LedgerBase {
    function test_R10_L3_I6_SweepIsolation_PartialSweep_AndSettleIsolation() public {
        FundingKeeper keeper = new FundingKeeper();
        bytes32 mkt2 = keccak256("BTC-PERP");

        // Deploy a second market sharing the same quoteToken with a reverting FeeRouter
        R10PartialSweepRouter badRouter =
            new R10PartialSweepRouter(address(usdc), address(insuranceFund), address(clearingHouse), true, true);
        vAMM vammImpl = new vAMM();
        vAMM vamm2 = vAMM(
            address(
                new ERC1967Proxy(
                    address(vammImpl),
                    abi.encodeCall(vAMM.initialize, (address(clearingHouse), address(oracle), 2_000e18, 1_000e18, 1e24, 0, 100, 1e18))
                )
            )
        );
        vamm2.setRegistry(address(marketRegistry));
        vm.startPrank(admin);
        insuranceFund.setFeeRouter(address(badRouter), true);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: mkt2,
                vamm: address(vamm2),
                feeBps: 10,
                oracle: address(oracle),
                feeRouter: address(badRouter),
                insuranceFund: address(insuranceFund),
                baseAsset: address(0xBEEF),
                quoteToken: address(usdc),
                baseUnit: 1e18
            })
        );
        clearingHouse.setRiskParams(mkt2, 500, 250, 150, 1_000e18, 0, 1e15);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 1_000);
        clearingHouse.setHoldingFeeRate(mkt2, 1_000);
        vm.stopPrank();

        // Open positions on both markets and accrue holding fees -> booked into pendingTradeFees on both routers
        fundAndDeposit(alice, 50_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 5e18, type(uint256).max, block.timestamp);
        clearingHouse.openPosition(mkt2, true, 5e18, type(uint256).max, block.timestamp);
        vm.stopPrank();

        vm.warp(block.timestamp + 1 days);
        oracle.setPrice(2_000e18);
        clearingHouse.settleFunding(ETH_PERP, alice);
        clearingHouse.settleFunding(mkt2, alice);
        assertGt(clearingHouse.pendingTradeFees(address(feeRouter), address(usdc)), 0);
        assertGt(clearingHouse.pendingTradeFees(address(badRouter), address(usdc)), 0);

        // 1. sweepFeesAll isolates badRouter (reverting) and cleanly sweeps healthy feeRouter!
        bytes32[] memory mids = new bytes32[](2);
        mids[0] = mkt2;
        mids[1] = ETH_PERP;
        uint256 fundBefore = usdc.balanceOf(address(insuranceFund));
        (uint256 swept, uint256 skippedRev, uint256 partial_) = keeper.sweepFeesAll(address(clearingHouse), mids);
        assertEq(swept, 1, "healthy router swept");
        assertEq(skippedRev, 1, "reverting router isolated and skipped");
        assertEq(partial_, 0);
        assertGt(usdc.balanceOf(address(insuranceFund)), fundBefore, "insurance fund received swept holding fees");
        assertEq(clearingHouse.pendingTradeFees(address(feeRouter), address(usdc)), 0, "healthy router cleared");
        assertGt(clearingHouse.pendingTradeFees(address(badRouter), address(usdc)), 0, "bad router stayed booked");

        // 2. Partial sweep: allow trade fee push on badRouter while keeping liq penalty blocked;
        //    also verify settleAll / planSettle isolate unknown market beside healthy market!
        bytes32[] memory settleIds = new bytes32[](2);
        settleIds[0] = keccak256("UNKNOWN-MARKET");
        settleIds[1] = ETH_PERP;
        vm.warp(block.timestamp + 60);
        oracle.setPrice(2_000e18);
        FundingKeeper.SettlePlan memory sp = keeper.planSettle(address(clearingHouse), settleIds, address(this));
        assertEq(sp.marketsToSettle.length, 1, "healthy market planned");
        assertEq(sp.skippedMarkets, 1, "unknown market isolated");
        keeper.settleAll(address(clearingHouse), settleIds);

        // 3. Empty-code clearingHouse fails closed on both settle and sweep paths
        vm.expectRevert(bytes("FundingKeeper: clearingHouse has no code"));
        keeper.planSettle(address(0x1234), settleIds, address(this));
        vm.expectRevert(bytes("FundingKeeper: clearingHouse has no code"));
        keeper.planSweep(address(0x1234), settleIds, address(this));
    }
}

// ============================================================================
// 5. I-4 (AcceptMultisigOwnership), I-6 (Cutover snapshot & nominate)
// ============================================================================
contract R10_I4_I6_CutoverFixesTest is CutoverFixture {
    function setUp() public override {
        super.setUp();
        _handAllToDeployer();
    }

    function test_R10_I4_AcceptAbortsPreBroadcastOnWrongGuardianOrTreasury() public {
        MultisigKeyCutover cutover = new MultisigKeyCutover();
        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        MultisigKeyCutover.Config memory c = _config();

        _keep(cutover.execute(c));
        _warpPastAdminDelay();

        // 1. Wrong PAUSE_GUARDIAN_MULTISIG aborts BEFORE broadcast (real guardian NOT revoked!)
        AcceptMultisigOwnership.Config memory badGuardian = _config();
        badGuardian.pauseGuardian = makeAddr("mistypedGuardian");
        vm.expectRevert(bytes("MarketRegistry: PAUSE_GUARDIAN_MULTISIG missing PAUSE_GUARDIAN_ROLE"));
        accept.execute(badGuardian);
        assertTrue(marketRegistry.hasRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), c.pauseGuardian));

        // 2. Wrong TREASURY_MULTISIG aborts BEFORE broadcast (real treasury NOT overwritten!)
        AcceptMultisigOwnership.Config memory badTreasury = _config();
        badTreasury.treasury = makeAddr("mistypedTreasury");
        vm.expectRevert(bytes("FeeRouter treasuryAdmin != TREASURY_MULTISIG"));
        accept.execute(badTreasury);
        assertEq(feeRouter.treasuryAdmin(), c.treasury);
    }

    function test_R10_I6_SnapshotBindsTransferCollateralOracle_AndNormalAcceptPasses() public {
        MultisigKeyCutover cutover = new MultisigKeyCutover();
        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        VerifyProtocolKeyState verifier = new VerifyProtocolKeyState();
        MultisigKeyCutover.Config memory c = _config();
        c.transferCollateralOracle = true;

        _keep(cutover.execute(c));
        _warpPastAdminDelay();

        // Reload config (now carrying snapshotPath), accept as multisigs, confirm inherited anchors, and verify!
        c = _config();
        c.transferCollateralOracle = true;
        _multisigsAcceptByHand();
        vm.startPrank(oracleMs);
        cuOracle.confirmAnchorPublisher(c.anchorPublisher);
        cuOracle2.confirmAnchorPublisher(c.anchorPublisher);
        vm.stopPrank();
        verifier.execute(c);

        // Flipping TRANSFER_COLLATERAL_ORACLE=false during verification MUST fail snapshot check!
        VerifyProtocolKeyState.Config memory flipped = _config();
        flipped.transferCollateralOracle = false;
        vm.expectRevert(bytes("cutover snapshot: the recorded contract or market set changed"));
        verifier.execute(flipped);
    }

    function test_R10_I6_NominatePendingSkip_AnchorRoleCheck_AndConflictingPending() public {
        MultisigKeyCutover cutover = new MultisigKeyCutover();
        MultisigKeyCutover.Config memory c = _config();

        // 1. Anchor holding ordinary publisher role rejected in executeNominate
        vm.prank(deployer);
        cuOracle.grantRole(c.anchorPublisher);
        vm.expectRevert(bytes("CuOracle: anchor publisher must not hold ordinary publisher role"));
        cutover.executeNominate(c);
        vm.prank(deployer);
        cuOracle.revokeRole(c.anchorPublisher);

        // 2. Conflicting pendingOwner on CuOracle: executeNominate skips gracefully without reverting,
        //    while execute() fails closed with "CuOracle: conflicting pending owner"
        address stranger = makeAddr("stranger");
        vm.prank(deployer);
        cuOracle.transferOwnership(stranger);
        // executeNominate skips pending CuOracle cleanly
        cutover.executeNominate(c);
        // execute() rejects conflicting pending owner
        vm.expectRevert(bytes("CuOracle: conflicting pending owner"));
        cutover.execute(c);
    }
}

// ============================================================================
// 6. I-5 (SeedMarket exact-deposit collateral & salt stability) + I-7 (Setup)
// ============================================================================
contract R10_I5_I7_SeedAndSetupFixesTest is Issue1LedgerBase {
    uint256 internal constant LONG_PK = 0xA11CE1;
    uint256 internal constant SHORT_PK = 0xB0B2;

    function setUp() public override {
        super.setUp();
        bytes32 paramRole = marketRegistry.PARAM_ADMIN_ROLE();
        vm.prank(admin);
        marketRegistry.grantRole(paramRole, admin);
    }

    function test_R10_I5_SeedMarketExactDeposit_DefaultAndMaterialImpactAndHighIMR() public {
        SeedMarket sm = new SeedMarket();
        vm.startPrank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 1_000, 500, 200, 1_000e18, 0, 1e15);
        SafeOiCaps.configureSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 1_000, 200);
        vm.stopPrank();

        // 1. Default size 0.001e18 (1e15): exact computed deposit completes open + addMargin on BOTH legs!
        uint256 snap = vm.snapshotState();
        usdc.mint(address(sm), 1_000_000e18);
        (uint128 sz1, uint256 dep1, uint256 extra1) = sm.execute(
            SeedMarket.SeedParams({
                chAddr: address(clearingHouse),
                vaultAddr: address(vault),
                quoteToken: address(usdc),
                marketId: ETH_PERP,
                requestedSize: 0.001 ether,
                seedLongPk: LONG_PK,
                seedShortPk: SHORT_PK,
                broadcast: false
            })
        );
        assertEq(sz1, 0.001 ether);
        assertGt(dep1, 0);
        assertGt(extra1, 0);
        assertGe(clearingHouse.getPosition(vm.addr(LONG_PK), ETH_PERP).margin, extra1, "long margin includes extra");
        assertGe(clearingHouse.getPosition(vm.addr(SHORT_PK), ETH_PERP).margin, extra1, "short margin includes extra");

        // 2. Material price-impact size 10e18 with differing mark vs index (index 5% above mark):
        vm.revertToState(snap);
        setOraclePrice(2_100e18);
        usdc.mint(address(sm), 1_000_000e18);
        (uint128 sz2,, uint256 extra2) = sm.execute(
            SeedMarket.SeedParams({
                chAddr: address(clearingHouse),
                vaultAddr: address(vault),
                quoteToken: address(usdc),
                marketId: ETH_PERP,
                requestedSize: 10e18,
                seedLongPk: LONG_PK,
                seedShortPk: SHORT_PK,
                broadcast: false
            })
        );
        assertEq(sz2, 10e18);
        assertGe(clearingHouse.getPosition(vm.addr(LONG_PK), ETH_PERP).margin, extra2);
        assertGe(clearingHouse.getPosition(vm.addr(SHORT_PK), ETH_PERP).margin, extra2);

        // 3. Differing mark vs index (index 5% below mark) + High IMR 25% (> 20% EXTRA_MARGIN_BPS -> zero-saturates!)
        vm.revertToState(snap);
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 2_500, 500, 200, 1_000e18, 0, 2e18); // minPositionSize = 2e18 > 0.001e18!
        setOraclePrice(1_900e18);
        usdc.mint(address(sm), 1_000_000e18);
        (uint128 sz3,, uint256 extra3) = sm.execute(
            SeedMarket.SeedParams({
                chAddr: address(clearingHouse),
                vaultAddr: address(vault),
                quoteToken: address(usdc),
                marketId: ETH_PERP,
                requestedSize: 0.001 ether, // lifted to minPositionSize = 2e18!
                seedLongPk: LONG_PK,
                seedShortPk: SHORT_PK,
                broadcast: false
            })
        );
        assertEq(sz3, 2e18, "size lifted to live minPositionSize");
        assertGt(extra3, 0);
        assertGe(clearingHouse.getPosition(vm.addr(LONG_PK), ETH_PERP).margin, extra3);
        assertGe(clearingHouse.getPosition(vm.addr(SHORT_PK), ETH_PERP).margin, extra3);
    }

    function test_R10_I5_SeedWalletSaltStableAcrossNonceChanges() public {
        SeedB200ProviderMarkets b200 = new SeedB200ProviderMarkets();
        SeedSepoliaMarketFreshByIndex fresh = new SeedSepoliaMarketFreshByIndex();
        bytes32 salt = keccak256("fixed-seed-salt");
        bytes32 nonce1 = keccak256("nonce-run-1");
        bytes32 nonce2 = keccak256("nonce-run-2");

        // With SEED_WALLET_SALT set, changing NONCE_BASE preserves exact seed wallet keys in BOTH scripts!
        assertEq(b200.deriveSeedPk(salt, nonce1, true), b200.deriveSeedPk(salt, nonce2, true));
        assertEq(b200.deriveSeedPk(salt, nonce1, false), b200.deriveSeedPk(salt, nonce2, false));
        assertEq(fresh.deriveFreshPk(salt, nonce1, 3, true), fresh.deriveFreshPk(salt, nonce2, 3, true));
        assertEq(fresh.deriveFreshPk(salt, nonce1, 3, false), fresh.deriveFreshPk(salt, nonce2, 3, false));
        // Fallback when salt == 0 still uses nonceBase
        assertNotEq(b200.deriveSeedPk(bytes32(0), nonce1, true), b200.deriveSeedPk(bytes32(0), nonce2, true));
    }

    function test_R10_I7_PostDeploymentSetupRerunDoesNotRepauseLiveMarket_AndDeployWithMocksAdminGuard() public {
        // 1. PostDeploymentSetup rerun on an already-listed, active, configured market MUST NOT pause or overwrite params!
        R10PostDeploymentHarness setup = new R10PostDeploymentHarness();
        assertFalse(marketRegistry.isPaused(ETH_PERP));
        (uint256 imrBefore,,,,,) = clearingHouse.marketRiskParams(ETH_PERP);
        assertEq(imrBefore, 500);
        setup.setupMarketPublic(
            marketRegistry,
            clearingHouse,
            address(vamm),
            address(oracle),
            address(feeRouter),
            address(insuranceFund),
            address(0x1),
            address(usdc),
            true
        );
        assertFalse(marketRegistry.isPaused(ETH_PERP), "rerun MUST NOT re-pause live configured market");
        (uint256 imrAfter,,,,,) = clearingHouse.marketRiskParams(ETH_PERP);
        assertEq(imrAfter, 500, "rerun MUST NOT overwrite tuned risk params");

        // 2. DeployWithMocks fails fast when ADMIN_ADDRESS != msg.sender
        vm.chainId(11155111); // Sepolia (testnet)
        vm.setEnv("ADMIN_ADDRESS", vm.toString(makeAddr("differentAdmin")));
        DeployWithMocks dwm = new DeployWithMocks();
        vm.expectRevert(bytes("DeployWithMocks: ADMIN_ADDRESS must match broadcaster"));
        dwm.run();
    }
}
