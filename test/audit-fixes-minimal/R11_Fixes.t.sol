// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Issue1LedgerBase} from "../issue1/Issue1LedgerBase.sol";
import {CutoverFixture} from "../utils/CutoverFixture.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {IVAMM} from "../../src/Interfaces/IVAMM.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {ClearingHouseViews} from "../../src/ClearingHouseViews.sol";
import {ClearingHouseLogicBase} from "../../src/ClearingHouseLogicBase.sol";
import {CollateralVault} from "../../src/CollateralVault.sol";
import {MarketRegistry} from "../../src/MarketRegistry.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {vAMM} from "../../src/vAMM.sol";
import {CuOracle} from "../../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../../src/Oracle/CuOracleAdapter.sol";
import {Oracle} from "../../src/Oracle/Oracle.sol";
import {AggregatorV3Interface} from "../../src/Oracle/Interfaces/AggregatorV3Interface.sol";
import {SafeOiCaps} from "../../script/SafeOiCaps.sol";
import {FundingKeeper} from "../../script/FundingKeeper.s.sol";
import {UpgradeClearingHouse} from "../../script/UpgradeClearingHouse.s.sol";
import {UpgradeVAMMWithReserveProtection} from "../../script/UpgradeVAMMWithReserveProtection.s.sol";
import {AcceptMultisigOwnership} from "../../script/AcceptMultisigOwnership.s.sol";
import {MultisigKeyCutover} from "../../script/MultisigKeyCutover.s.sol";
import {VerifyProtocolKeyState} from "../../script/VerifyProtocolKeyState.s.sol";
import {SeedMarket} from "../../script/SeedMarket.s.sol";
import {PostDeploymentSetup} from "../../script/PostDeploymentSetup.s.sol";
import {DeployBytestrike} from "../../script/DeployBytestrike.s.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

// ============================================================================
// Lightweight harnesses & mocks for R11 regression tests
// ============================================================================

contract R11ViewsStubVamm {
    uint256 public markPrice;

    function setMarkPrice(uint256 p) external {
        markPrice = p;
    }

    function getMarkPrice() external view returns (uint256) {
        return markPrice;
    }
}

contract R11ViewsStubOracle {
    uint256 public price;

    function setPrice(uint256 p) external {
        price = p;
    }

    function getPrice() external view returns (uint256) {
        return price;
    }
}

contract R11ViewsStubRegistry {
    IMarketRegistry.Market internal _m;

    constructor(address vammAddr, address oracleAddr) {
        _m.vamm = vammAddr;
        _m.oracle = oracleAddr;
    }

    function getMarket(bytes32) external view returns (IMarketRegistry.Market memory) {
        return _m;
    }
}

contract R11ViewsHarness is ClearingHouseViews {
    function configure(address reg, bytes32 marketId, uint128 maxGross, uint128 maxNet, uint256 lAfter, uint256 sAfter)
        external
    {
        marketRegistry = reg;
        openInterestCaps[marketId] = IClearingHouse.OpenInterestCaps({maxGrossOI: maxGross, maxNetOI: maxNet});
        totalLongOI[marketId] = lAfter;
        totalShortOI[marketId] = sAfter;
    }
}

contract R11MutableRegistryStub {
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

contract R11NoIsOracleAssetReadStub {
    function minActiveMaxAge(address) external pure returns (uint256) {
        return 3_600;
    }

    function onIndexPublish(bytes32) external {}
}

contract R11PostDeploymentHarness is PostDeploymentSetup {
    function requireClearingHouseBindingsPublic(CollateralVault vault_, MarketRegistry registry_, address chAddr)
        external
        view
    {
        _requireClearingHouseBindings(vault_, registry_, chAddr);
    }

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

contract R11UpgradeChHarness is UpgradeClearingHouse {
    function reconcileAndCheckPublic(ClearingHouse proxy, bytes32[] memory mids, address[] memory vamms, bool exec)
        external
    {
        _reconcileAndCheckCaps(proxy, mids, vamms, exec);
    }
}

contract R11MismatchedProxyStub {
    address public immutable marketRegistry;

    constructor(address reg) {
        marketRegistry = reg;
    }
}

contract R11UpgradeVammHarness is UpgradeVAMMWithReserveProtection {
    function reconcileWithOldDefaults(vAMM proxy, uint128 oldG, uint128 oldN) external {
        _reconcileCapsAfterReset(proxy, oldG, oldN);
    }
}

contract R11DeployBytestrikeHarness is DeployBytestrike {
    function validateBaseReservePublic(uint256 baseReserve) external pure {
        _validateBaseReserve(baseReserve);
    }
}

contract R11SafeOiCapsHarness {
    function requireSafeOiCaps(ClearingHouse ch, bytes32 id, IVAMM v, uint256 imr, uint256 pen) external view {
        SafeOiCaps.requireSafeOiCaps(ch, id, v, imr, pen);
    }
}

contract R11OracleHarness is Oracle {
    function answerBoundsPublic(AggregatorV3Interface feed)
        external
        view
        returns (bool bounded, int256 minAnswer, int256 maxAnswer, bool broken)
    {
        return _answerBounds(feed);
    }

    function answerBoundsForPhasePublic(AggregatorV3Interface feed, uint16 phase)
        external
        view
        returns (bool bounded, int256 minAnswer, int256 maxAnswer, bool broken)
    {
        return _answerBoundsForPhase(feed, phase);
    }
}

contract R11BoundedAggMock {
    int192 public minAnswer;
    int192 public maxAnswer;

    constructor(int192 lo, int192 hi) {
        minAnswer = lo;
        maxAnswer = hi;
    }
}

contract R11MalformedAggMock {
    /// @dev 1 = short (16B), 2 = oversized (64B), 3 = > int192.max, 4 = < int192.min, 5 = revert
    uint8 public mode;

    constructor(uint8 m) {
        mode = m;
    }

    function setMode(uint8 m) external {
        mode = m;
    }

    fallback() external {
        uint8 m = mode;
        if (m == 1) {
            assembly {
                mstore(0, 1)
                return(0, 16)
            }
        }
        if (m == 2) {
            assembly {
                mstore(0, 1)
                mstore(32, 2)
                return(0, 64)
            }
        }
        if (m == 3) {
            int256 overMax = int256(type(int192).max) + 1;
            assembly {
                mstore(0, overMax)
                return(0, 32)
            }
        }
        if (m == 4) {
            int256 underMin = int256(type(int192).min) - 1;
            assembly {
                mstore(0, underMin)
                return(0, 32)
            }
        }
        revert("agg bounds revert");
    }
}

contract R11PhasedFeedMock is AggregatorV3Interface {
    uint8 public constant override decimals = 8;
    string public constant override description = "ETH / USD";
    uint256 public constant override version = 4;

    address public currentAggregator;
    mapping(uint16 => address) public phaseAggregators;

    uint80 public latestId;
    mapping(uint80 => int256) internal _ans;
    mapping(uint80 => uint256) internal _ts;

    function setCurrentAggregator(address agg) external {
        currentAggregator = agg;
    }

    function setPhaseAggregator(uint16 phase, address agg) external {
        phaseAggregators[phase] = agg;
    }

    function pushRound(uint16 phase, uint64 aggRound, int256 answer, uint256 updatedAt) external {
        uint80 id = uint80((uint256(phase) << 64) | uint256(aggRound));
        latestId = id;
        _ans[id] = answer;
        _ts[id] = updatedAt;
    }

    function aggregator() external view override returns (address) {
        return currentAggregator;
    }

    function latestRoundData() external view override returns (uint80, int256, uint256, uint256, uint80) {
        uint80 id = latestId;
        require(_ts[id] != 0, "no latest");
        return (id, _ans[id], _ts[id], _ts[id], id);
    }

    function getRoundData(uint80 _roundId) external view override returns (uint80, int256, uint256, uint256, uint80) {
        uint256 ts = _ts[_roundId];
        require(ts != 0, "no round");
        return (_roundId, _ans[_roundId], ts, ts, _roundId);
    }
}

// ============================================================================
// 1 & 2. L-1 Part 2 (ClearingHouseViews growing-side check) & M-1 Characterization
// ============================================================================
contract R11_L1_M1_OiCapsTest is Issue1LedgerBase {
    address internal traderA = makeAddr("r11TraderA");
    address internal traderB = makeAddr("r11TraderB");
    address internal traderC = makeAddr("r11TraderC");

    R11ViewsHarness internal viewsHarness;
    R11ViewsStubVamm internal stubVamm;
    R11ViewsStubOracle internal stubOracle;
    R11ViewsStubRegistry internal stubReg;

    function setUp() public override {
        super.setUp();
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 1_000, 500, 200, 1_000e18, 0, 1e15);
        fundAndDeposit(traderA, 500_000e18);
        fundAndDeposit(traderB, 500_000e18);
        fundAndDeposit(traderC, 500_000e18);

        stubVamm = new R11ViewsStubVamm();
        stubOracle = new R11ViewsStubOracle();
        stubReg = new R11ViewsStubRegistry(address(stubVamm), address(stubOracle));
        viewsHarness = new R11ViewsHarness();
    }

    /// @dev Exact Round 10 reference outcome: 0 = pass, 1 = ExceedsMaxGrossOI, 2 = ExceedsMaxNetOI.
    function _round10Outcome(
        uint128 maxGrossOI,
        uint128 maxNetOI,
        uint256 longOIBefore,
        uint256 shortOIBefore,
        uint256 longOIAfter,
        uint256 shortOIAfter,
        bool toward
    ) internal pure returns (uint8) {
        uint256 gross = longOIAfter + shortOIAfter;
        bool longIsMax =
            longOIAfter > shortOIAfter || (longOIAfter == shortOIAfter && longOIAfter > longOIBefore);
        (uint256 side, uint256 sideBefore) =
            longIsMax ? (longOIAfter, longOIBefore) : (shortOIAfter, shortOIBefore);
        bool grows = maxNetOI != 0 && side > sideBefore;

        if (
            maxGrossOI != 0
                && (gross > maxGrossOI || (grows && side > maxNetOI && 2 * side > maxGrossOI))
        ) {
            if ((grows && 2 * side > uint256(maxGrossOI) + maxNetOI) || !toward) return 1;
        }

        if (maxNetOI != 0) {
            uint256 netAfter = 2 * side - gross;
            uint256 netBefore =
                longOIBefore > shortOIBefore ? longOIBefore - shortOIBefore : shortOIBefore - longOIBefore;
            bool sideChanged = (longOIAfter > shortOIAfter) != (longOIBefore > shortOIBefore);
            if (netAfter > maxNetOI && (netAfter > netBefore || sideChanged)) return 2;
        }
        return 0;
    }

    function testFuzz_R11_L1_GrowingSideMatchesRound10OnNormalMarkets(
        uint64 rawMaxGross,
        uint64 rawMaxNet,
        uint64 rawLBefore,
        uint64 rawSBefore,
        uint64 rawDelta,
        uint64 rawClose,
        uint8 mode,
        bool toward,
        bool zeroMaxNet
    ) public {
        uint128 maxNet = zeroMaxNet ? 0 : uint128(bound(uint256(rawMaxNet), 1, 100e18));
        // Include maxGross == 0, odd values, < maxNet, == 2*maxNet, and larger ratios
        uint128 maxGross =
            (mode & 16) != 0 ? 0 : uint128(bound(uint256(rawMaxGross), 1, 250e18));

        // Normal-market precondition: max(L_before, S_before) <= B = floor((G + C) / 2) when both caps nonzero
        uint256 upperBefore = (maxGross != 0 && maxNet != 0)
            ? (uint256(maxGross) + uint256(maxNet)) / 2
            : 150e18;
        uint256 lBefore = bound(uint256(rawLBefore), 0, upperBefore);
        uint256 sBefore = bound(uint256(rawSBefore), 0, upperBefore);

        uint256 delta = bound(uint256(rawDelta), 1, 200e18);
        uint256 lAfter = lBefore;
        uint256 sAfter = sBefore;
        uint8 m = mode % 6;
        if (m == 0) {
            // Long open
            lAfter = lBefore + delta;
        } else if (m == 1) {
            // Short open
            sAfter = sBefore + delta;
        } else if (m == 2) {
            // Flip short -> long (short shrinks, long grows)
            uint256 closeAmt = sBefore == 0 ? 0 : bound(uint256(rawClose), 0, sBefore);
            sAfter = sBefore - closeAmt;
            lAfter = lBefore + delta;
        } else if (m == 3) {
            // Flip long -> short (long shrinks, short grows)
            uint256 closeAmt = lBefore == 0 ? 0 : bound(uint256(rawClose), 0, lBefore);
            lAfter = lBefore - closeAmt;
            sAfter = sBefore + delta;
        } else if (m == 4) {
            // Exact tie reached by growing long (or shrinking short + growing long)
            uint256 target = lBefore < sBefore ? sBefore : lBefore + delta;
            if (target > lBefore) {
                lAfter = target;
                sAfter = target <= sBefore ? target : sBefore;
            } else {
                lAfter = lBefore + delta;
            }
        } else {
            // Exact tie reached by growing short
            uint256 target = sBefore < lBefore ? lBefore : sBefore + delta;
            if (target > sBefore) {
                sAfter = target;
                lAfter = target <= lBefore ? target : lBefore;
            } else {
                sAfter = sBefore + delta;
            }
        }

        uint256 markBefore = 2_000e18;
        stubVamm.setMarkPrice(2_010e18);
        stubOracle.setPrice(toward ? 2_050e18 : 1_950e18);
        viewsHarness.configure(address(stubReg), ETH_PERP, maxGross, maxNet, lAfter, sAfter);

        uint8 expectedR10 = _round10Outcome(maxGross, maxNet, lBefore, sBefore, lAfter, sAfter, toward);
        uint8 actualR11;
        try viewsHarness.checkOpenInterestCaps(ETH_PERP, lBefore, sBefore, markBefore) {
            actualR11 = 0;
        } catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            if (sel == ClearingHouseLogicBase.ExceedsMaxGrossOI.selector) actualR11 = 1;
            else if (sel == ClearingHouseLogicBase.ExceedsMaxNetOI.selector) actualR11 = 2;
            else actualR11 = 255;
        }
        assertEq(actualR11, expectedR10, "R11 growing-side check must match R10 on normal markets");
    }

    function test_R11_L1_LegacyPreCapSmallerSideAboveBReverts() public {
        // Legacy pre-cap state from Audit #6 L-1 PoC: L = 38e18, S = 5e18 while caps are unset (0, 0)
        vm.prank(traderA);
        clearingHouse.openPosition(ETH_PERP, true, 38e18, type(uint256).max, block.timestamp);
        vm.prank(traderB);
        clearingHouse.openPosition(ETH_PERP, false, 5e18, 0, block.timestamp);
        assertEq(clearingHouse.totalLongOI(ETH_PERP), 38e18);
        assertEq(clearingHouse.totalShortOI(ETH_PERP), 5e18);

        // Install reconciled safe OI caps (M ~= 18.87e18, maxNet ~= 12.58e18, maxGross = 2*maxNet)
        vm.startPrank(admin);
        assertTrue(SafeOiCaps.reconcileSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 1_000, 200));
        vm.stopPrank();
        (uint128 maxGross, uint128 maxNet) = clearingHouse.openInterestCaps(ETH_PERP);
        uint256 b = (uint256(maxGross) + uint256(maxNet)) / 2;
        assertGt(38e18, b, "legacy long exceeds B");
        assertLt(5e18, b, "legacy short below B");

        // Mark is ~2138e18 > index 2000e18: opening +32e18 short (S: 5 -> 37 < L = 38) moves mark
        // strictly toward index and reduces net OI (33 -> 1), yet pushes growing side S past B -> REVERTS!
        setOraclePrice(2_000e18);
        assertGt(vamm.getMarkPrice(), 2_100e18);
        vm.prank(traderC);
        vm.expectRevert(ClearingHouse.ExceedsMaxGrossOI.selector);
        clearingHouse.openPosition(ETH_PERP, false, 32e18, 0, block.timestamp);

        // A smaller toward-index short staying <= B (S: 5 -> 15 <= 18.87) succeeds cleanly!
        vm.prank(traderC);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0, block.timestamp);
        assertEq(clearingHouse.totalShortOI(ETH_PERP), 15e18, "smaller toward-index short <= B succeeded");
        assertLe(clearingHouse.totalShortOI(ETH_PERP), b);
    }

    function test_R11_M1_SmallAlternatingNoiseFillsToBWhileCustodyStaysCovered() public {
        vm.startPrank(admin);
        SafeOiCaps.configureSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 1_000, 200);
        vm.stopPrank();
        (uint128 maxGross, uint128 maxNet) = clearingHouse.openInterestCaps(ETH_PERP);
        uint128 mBound = SafeOiCaps.safeMaxOneSideOI(IVAMM(address(vamm)), 1_000, 200);
        uint128 b = uint128((uint256(maxGross) + uint256(maxNet)) / 2);
        assertLe(b, mBound, "B <= M custody bound");

        // Start from centered (C, C)
        vm.prank(traderA);
        clearingHouse.openPosition(ETH_PERP, true, maxNet, type(uint256).max, block.timestamp);
        vm.prank(traderB);
        clearingHouse.openPosition(ETH_PERP, false, maxNet, 0, block.timestamp);
        uint256 snapCC = vm.snapshotState();

        // 1. 0.5% alternating noise (2000 -> 2010 -> 2000): 3 round trips reach (B, B)
        _runAlternatingNoiseFill(2_010e18, 2.45e18, 3, b, mBound);

        // 2. 0.1% alternating noise (2000 -> 2002 -> 2000): 13 round trips reach (B, B)
        vm.revertToState(snapCC);
        _runAlternatingNoiseFill(2_002e18, 0.495e18, 13, b, mBound);

        // 3. 0.05% alternating noise (2000 -> 2001 -> 2000): 26 round trips reach (B, B)
        vm.revertToState(snapCC);
        _runAlternatingNoiseFill(2_001e18, 0.245e18, 26, b, mBound);
    }

    function _runAlternatingNoiseFill(
        uint256 highIndexX18,
        uint128 maxStepPerTrip,
        uint256 expectedTrips,
        uint128 b,
        uint128 mBound
    ) internal {
        uint256 trips;
        while (clearingHouse.totalLongOI(ETH_PERP) < b) {
            uint256 rem = uint256(b) - clearingHouse.totalLongOI(ETH_PERP);
            uint128 step = rem < uint256(maxStepPerTrip) ? uint128(rem) : maxStepPerTrip;
            setOraclePrice(highIndexX18);
            vm.prank(traderA);
            clearingHouse.openPosition(ETH_PERP, true, step, type(uint256).max, block.timestamp);

            setOraclePrice(2_000e18);
            vm.prank(traderB);
            clearingHouse.openPosition(ETH_PERP, false, step, 0, block.timestamp);
            trips++;
        }
        assertEq(trips, expectedTrips, "expected round trips to fill (C,C) -> (B,B)");
        assertEq(clearingHouse.totalLongOI(ETH_PERP), b, "long reached B");
        assertEq(clearingHouse.totalShortOI(ETH_PERP), b, "short reached B");

        // Further opens on either side revert ExceedsMaxGrossOI even when toward index
        setOraclePrice(2_100e18);
        vm.prank(traderC);
        vm.expectRevert(ClearingHouse.ExceedsMaxGrossOI.selector);
        clearingHouse.openPosition(ETH_PERP, true, 1e15, type(uint256).max, block.timestamp);

        setOraclePrice(1_900e18);
        vm.prank(traderC);
        vm.expectRevert(ClearingHouse.ExceedsMaxGrossOI.selector);
        clearingHouse.openPosition(ETH_PERP, false, 1e15, 0, block.timestamp);

        // Custody remains strictly covered (<= M)
        assertLe(clearingHouse.totalLongOI(ETH_PERP), mBound, "long OI <= M");
        assertLe(clearingHouse.totalShortOI(ETH_PERP), mBound, "short OI <= M");
        R11SafeOiCapsHarness capsH = new R11SafeOiCapsHarness();
        capsH.requireSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 1_000, 200);

        // Closes succeed cleanly on both sides
        setOraclePrice(2_000e18);
        vm.prank(traderA);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
        vm.prank(traderB);
        clearingHouse.closePosition(ETH_PERP, 1e18, type(uint256).max, block.timestamp);
        assertEq(clearingHouse.totalLongOI(ETH_PERP), b - 1e18, "long close succeeded");
        assertEq(clearingHouse.totalShortOI(ETH_PERP), b - 1e18, "short close succeeded");
    }
}

// ============================================================================
// 3 & 12. L-2 Effects 1 & 2 + I-13 (CuOracle)
// ============================================================================
contract R11_L2_I13_CuOracleTest is Test {
    address internal owner = makeAddr("r11CuOwner");
    address internal anchor = makeAddr("r11CuAnchor");
    address internal p1 = makeAddr("r11Pub1");
    address internal p2 = makeAddr("r11Pub2");
    bytes32 internal constant ASSET = keccak256("H100");
    uint256 internal constant P0 = 2_000e18;

    function _deployCu(uint256 interval, uint256 delay, uint256 maxAge)
        internal
        returns (CuOracle cu, R11MutableRegistryStub regStub, CuOracleAdapter adapter)
    {
        vm.warp(100_000);
        vm.startPrank(owner);
        cu = new CuOracle(owner, interval);
        cu.grantRole(p1);
        cu.grantRole(p2);
        cu.setAnchorPublisher(anchor);
        cu.registerAsset(ASSET);
        regStub = new R11MutableRegistryStub(maxAge);
        cu.setMarketRegistry(address(regStub));
        if (delay != 1) cu.updateCommitRevealDelay(delay);
        vm.stopPrank();

        vm.prank(anchor);
        cu.acceptAnchorPublisher();
        adapter = new CuOracleAdapter(address(cu), ASSET, maxAge);

        _commit(cu, owner, P0, keccak256("init"));
        vm.warp(vm.getBlockTimestamp() + delay);
        _reveal(cu, owner, P0, keccak256("init"));
    }

    function _commit(CuOracle cu, address who, uint256 price, bytes32 nonce) internal {
        vm.prank(who);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(price, nonce)), vm.getBlockTimestamp());
    }

    function _reveal(CuOracle cu, address who, uint256 price, bytes32 nonce) internal {
        vm.prank(who);
        cu.updatePrices(ASSET, price, nonce);
    }

    function test_R11_L2_Effect1_FreshnessBudgetPreventsStalenessAcrossAllThreeCadences() public {
        // Audit #6 Effect 1 report rows at maxAge = 1800: (550/400), (600/400), (850/300)
        _verifyEffect1Cadence(550, 400, 1_800, true);
        _verifyEffect1Cadence(600, 400, 1_800, true);
        _verifyEffect1Cadence(850, 300, 1_800, false);
    }

    function _verifyEffect1Cadence(uint256 interval, uint256 delay, uint256 maxAge, bool earliestEvictionAllowed)
        internal
    {
        (CuOracle cu,, CuOracleAdapter adapter) = _deployCu(interval, delay, maxAge);

        // p1 commits at t0, reveals at t0 + delay, then recommits at t0 + interval (< revealedAt + hold)
        vm.warp(vm.getBlockTimestamp() + interval);
        uint256 t0 = vm.getBlockTimestamp();
        _commit(cu, p1, 2_001e18, keccak256("c1"));
        vm.warp(t0 + delay);
        _reveal(cu, p1, 2_001e18, keccak256("c1"));
        assertEq(adapter.getPrice(), 2_001e18);

        uint256 tRecommit = t0 + interval;
        vm.warp(tRecommit);
        _commit(cu, p1, 2_002e18, keccak256("c2"));
        uint256 snapRecommit = vm.snapshotState();

        // A. Rival eviction 1s before reveal MUST be refused -> index stays fresh (0s staleness)
        vm.warp(tRecommit + delay - 1);
        vm.prank(p2);
        vm.expectRevert(CuOracle.CommitPendingFromAnotherPublisher.selector);
        cu.commitPrice(
            ASSET, keccak256(abi.encodePacked(uint256(2_003e18), keccak256("rival-late"))), vm.getBlockTimestamp()
        );
        assertEq(adapter.getPrice(), 2_001e18, "fresh 1s before reveal");

        vm.warp(tRecommit + delay);
        _reveal(cu, p1, 2_002e18, keccak256("c2"));
        assertEq(adapter.getPrice(), 2_002e18, "fresh after reveal (0s staleness)");

        // B. Earliest allowed eviction at tRecommit
        vm.revertToState(snapRecommit);
        if (earliestEvictionAllowed) {
            // p2 evicts at tRecommit and abandons; p1 retakes after max(hold, interval) and reveals <= maxAge
            _commit(cu, p2, 2_003e18, keccak256("rival-early"));
            assertEq(cu.commitOwners(ASSET), p2, "earliest eviction allowed when recovery fits budget");

            uint256 boundVal = maxAge / 2 < 3_600 ? maxAge / 2 : 3_600;
            uint256 want = 2 * delay + 60;
            uint256 cap = boundVal - delay;
            uint256 hold = want < cap ? want : cap;
            uint256 wait = hold > interval ? hold : interval;

            vm.warp(tRecommit + wait);
            assertEq(adapter.getPrice(), 2_001e18, "still fresh at retake");
            _commit(cu, p1, 2_004e18, keccak256("p1-recover"));
            assertEq(cu.commitOwners(ASSET), p1, "p1 reclaimed slot");

            vm.warp(tRecommit + wait + delay);
            assertEq(adapter.getPrice(), 2_001e18, "still fresh right before recovery reveal (0s staleness)");
            _reveal(cu, p1, 2_004e18, keccak256("p1-recover"));
            assertEq(adapter.getPrice(), 2_004e18, "recovered with 0s staleness");
        } else {
            // 850/300: even immediate eviction at tRecommit cannot recover within 1800 -> refused
            vm.prank(p2);
            vm.expectRevert(CuOracle.CommitPendingFromAnotherPublisher.selector);
            cu.commitPrice(
                ASSET, keccak256(abi.encodePacked(uint256(2_003e18), keccak256("rival-850"))), vm.getBlockTimestamp()
            );
            vm.warp(tRecommit + delay);
            _reveal(cu, p1, 2_002e18, keccak256("c2"));
            assertEq(adapter.getPrice(), 2_002e18, "850/300 stayed fresh (0s staleness)");
        }
    }

    function test_R11_L2_Effect2_ShortMaxCommitAgeCapsHoldAndAllowsPeerEviction() public {
        (CuOracle cu,,) = _deployCu(1, 1, 3_600);
        vm.prank(owner);
        cu.updateMaxCommitAge(60);

        // Initial revealer is `owner`, so `p1 != _latestRevealer` (tests hold shield directly, not Row 6)
        vm.warp(vm.getBlockTimestamp() + 10);
        uint256 tCommit = vm.getBlockTimestamp();
        _commit(cu, p1, 2_001e18, keccak256("short-age"));
        uint256 snapCommitted = vm.snapshotState();

        // At d = 1, maxCommitAge = 60 -> ageCap = ceil(60/2) = 30 -> hold == 30
        // At tCommit + 29 (< 30): peer eviction still refused (honest maker keeps > d shield)
        vm.warp(tCommit + 29);
        vm.prank(p2);
        vm.expectRevert(CuOracle.CommitPendingFromAnotherPublisher.selector);
        cu.commitPrice(
            ASSET, keccak256(abi.encodePacked(uint256(2_002e18), keccak256("p2-at-29"))), vm.getBlockTimestamp()
        );

        // Even after self-renewal at tCommit + 29, slotTs stays tCommit so peer evicts cleanly at tCommit + 30!
        _commit(cu, p1, 2_001e18, keccak256("p1-renew-29"));
        assertEq(cu.slotTimestamps(ASSET), tCommit, "self-renewal preserves slotTs");
        vm.warp(tCommit + 30);
        _commit(cu, p2, 2_002e18, keccak256("p2-at-30"));
        assertEq(cu.commitOwners(ASSET), p2, "peer evicted cleanly at hold == 30 inside [30, 60]");

        // Peer also evicts cleanly at tCommit + 60 (upper edge of live window)
        vm.revertToState(snapCommitted);
        vm.warp(tCommit + 60);
        _commit(cu, p2, 2_002e18, keccak256("p2-at-60"));
        assertEq(cu.commitOwners(ASSET), p2, "peer evicted cleanly at tCommit + 60");

        // Pending commitment across updateMaxCommitAge:
        // (1) Raising maxCommitAge from 60 -> 3600 raises live hold to 62 while slotExpiresAt stays tCommit + 60
        vm.revertToState(snapCommitted);
        vm.warp(tCommit + 10);
        vm.prank(owner);
        cu.updateMaxCommitAge(3_600);
        vm.warp(tCommit + 35);
        vm.prank(p2);
        vm.expectRevert(CuOracle.CommitPendingFromAnotherPublisher.selector);
        cu.commitPrice(
            ASSET, keccak256(abi.encodePacked(uint256(2_002e18), keccak256("p2-raised-35"))), vm.getBlockTimestamp()
        );
        // Once snapshotted slotExpiresAt (tCommit + 60) passes, live becomes false and p2 evicts at tCommit + 61
        vm.warp(tCommit + 61);
        _commit(cu, p2, 2_002e18, keccak256("p2-raised-61"));
        assertEq(cu.commitOwners(ASSET), p2, "snapshotted slotExpiresAt caps raised maxCommitAge");

        // (2) Lowering maxCommitAge from 3600 -> 60 narrows live hold from 62 -> 30 immediately
        (CuOracle cu2,,) = _deployCu(1, 1, 3_600);
        vm.warp(vm.getBlockTimestamp() + 10);
        uint256 t2 = vm.getBlockTimestamp();
        _commit(cu2, p1, 2_001e18, keccak256("long-to-short"));
        vm.warp(t2 + 10);
        vm.prank(owner);
        cu2.updateMaxCommitAge(60);
        vm.warp(t2 + 30);
        _commit(cu2, p2, 2_002e18, keccak256("p2-lowered-30"));
        assertEq(cu2.commitOwners(ASSET), p2, "lowering maxCommitAge narrowed live hold to 30");
    }

    function test_R11_L2_Row6MonopolyStillBlockedOnSafeCadence() public {
        // Production safe cadence (1/1 @ 3600) and mid safe cadence (100/30 @ 3600, where interval < delay + hold = 150)
        _assertRow6ImmediatelyEvictable(1, 1, 3_600);
        _assertRow6ImmediatelyEvictable(100, 30, 3_600);
    }

    function testFuzz_R11_L2_Row6MonopolyBlockedOnSafeCadences(uint16 rawMinAge, uint16 rawDelay, uint16 rawInterval)
        public
    {
        uint256 minAge = bound(uint256(rawMinAge), 600, 14_400);
        uint256 boundVal = minAge / 2 < 3_600 ? minAge / 2 : 3_600;
        // Keep 2*d < boundVal and 3*d + hold <= minAge (with default maxCommitAge = 3600)
        uint256 maxD = boundVal / 4;
        if (maxD < 1) maxD = 1;
        if (maxD > 600) maxD = 600;
        uint256 d = bound(uint256(rawDelay), 1, maxD);

        uint256 want = 2 * d + 60;
        uint256 cap = boundVal - d;
        uint256 hold = want < cap ? want : cap;
        if (1_800 < hold) hold = 1_800;

        // Safe cadence requirement: 2 * max(I, d) + hold + d <= minAge, and I < d + hold so immediate
        // recommit lands inside Row 6's `slotTs < revealedAt + hold` window.
        uint256 maxSafeI = (minAge - hold - d) / 2;
        uint256 maxRow6I = d + hold - 1;
        uint256 upperI = maxSafeI < maxRow6I ? maxSafeI : maxRow6I;
        vm.assume(upperI >= 1 && 2 * d + hold + d <= minAge);
        uint256 interval = bound(uint256(rawInterval), 1, upperI);

        _assertRow6ImmediatelyEvictable(interval, d, minAge);
    }

    function _assertRow6ImmediatelyEvictable(uint256 interval, uint256 delay, uint256 maxAge) internal {
        (CuOracle cu,,) = _deployCu(interval, delay, maxAge);

        vm.warp(vm.getBlockTimestamp() + (interval > delay ? interval : delay));
        uint256 t0 = vm.getBlockTimestamp();
        _commit(cu, p1, 2_005e18, keccak256("r6-first"));
        vm.warp(t0 + delay);
        _reveal(cu, p1, 2_005e18, keccak256("r6-first"));

        // Earliest recommit by p1: max(t0 + interval, t0 + delay)
        uint256 tRecommit = t0 + (interval > delay ? interval : delay);
        vm.warp(tRecommit);
        _commit(cu, p1, 2_006e18, keccak256("r6-recommit"));

        // Peer p2 immediately evicts p1 in the same block!
        _commit(cu, p2, 2_007e18, keccak256("r6-evict"));
        assertEq(cu.commitOwners(ASSET), p2, "Row 6 recommit must be immediately evictable on safe cadence");
    }

    function test_R11_I13_SetMarketRegistryRejectsIncompatibleStub() public {
        (CuOracle cu, R11MutableRegistryStub goodReg,) = _deployCu(1, 1, 3_600);
        R11NoIsOracleAssetReadStub badStub = new R11NoIsOracleAssetReadStub();

        // Stub lacking isOracleAssetRead reverts on setMarketRegistry
        vm.prank(owner);
        vm.expectRevert();
        cu.setMarketRegistry(address(badStub));
        assertEq(cu.marketRegistry(), address(goodReg), "marketRegistry unchanged after incompatible stub");

        // Codeless EOA also reverts
        vm.prank(owner);
        vm.expectRevert();
        cu.setMarketRegistry(makeAddr("eoaRegistry"));
        assertEq(cu.marketRegistry(), address(goodReg), "marketRegistry unchanged after EOA");

        // Compatible stub implementing isOracleAssetRead + minActiveMaxAge succeeds
        R11MutableRegistryStub newGoodReg = new R11MutableRegistryStub(3_600);
        vm.prank(owner);
        cu.setMarketRegistry(address(newGoodReg));
        assertEq(cu.marketRegistry(), address(newGoodReg), "compatible registry accepted");
    }
}

// ============================================================================
// 4 & 5. I-1 (AcceptMultisigOwnership allowlistManager) & I-2 (EOA multisigs)
// ============================================================================
contract R11_I1_I2_CutoverFixesTest is CutoverFixture {
    function setUp() public override {
        super.setUp();
        vm.etch(mainMs, hex"00");
        vm.etch(oracleMs, hex"00");
        vm.etch(treasuryMs, hex"00");
        vm.etch(pauseMs, hex"00");
        vm.etch(deployer, hex"00");
        _handAllToDeployer();
    }

    function test_R11_I1_AcceptMainRevertsOnAllowlistManagerMismatch() public {
        MultisigKeyCutover cutover = new MultisigKeyCutover();
        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();

        address liveMgr = makeAddr("r11LiveAllowlistManager");
        MultisigKeyCutover.Config memory c = _config();
        c.allowlistManager = liveMgr;

        _keep(cutover.execute(c));
        _warpPastAdminDelay();
        assertEq(clearingHouse.allowlistManager(), liveMgr);

        // 1. Mistyped ALLOWLIST_MANAGER reverts pre-broadcast without overwriting
        AcceptMultisigOwnership.Config memory mistyped = _config();
        mistyped.allowlistManager = makeAddr("r11MistypedAllowlistManager");
        vm.expectRevert(bytes("ClearingHouse: ALLOWLIST_MANAGER mismatch"));
        accept.execute(mistyped);
        assertEq(clearingHouse.allowlistManager(), liveMgr, "mistyped run must not overwrite allowlistManager");
        assertEq(clearingHouse.owner(), deployer, "aborted pre-broadcast");

        // 2. Unset (address(0)) ALLOWLIST_MANAGER reverts pre-broadcast without clearing live manager
        AcceptMultisigOwnership.Config memory unset = _config();
        unset.allowlistManager = address(0);
        vm.expectRevert(bytes("ClearingHouse: ALLOWLIST_MANAGER mismatch"));
        accept.execute(unset);
        assertEq(clearingHouse.allowlistManager(), liveMgr, "unset run must not clear allowlistManager");
    }

    function test_R11_I2_CutoverAcceptAndVerifyRejectEOAMultisigs() public {
        MultisigKeyCutover cutover = new MultisigKeyCutover();
        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        VerifyProtocolKeyState verifier = new VerifyProtocolKeyState();

        // 1. MultisigKeyCutover.execute rejects EOA (codeless) multisigs for every multisig role
        MultisigKeyCutover.Config memory cMainEoa = _config();
        cMainEoa.mainAdmin = makeAddr("eoaMain");
        vm.expectRevert(bytes("MAIN_ADMIN_MULTISIG has no code"));
        cutover.execute(cMainEoa);

        MultisigKeyCutover.Config memory cOracleEoa = _config();
        cOracleEoa.oracleAdmin = makeAddr("eoaOracle");
        vm.expectRevert(bytes("ORACLE_ADMIN_MULTISIG has no code"));
        cutover.execute(cOracleEoa);

        MultisigKeyCutover.Config memory cRiskEoa = _config();
        cRiskEoa.riskParamAdmin = makeAddr("eoaRisk");
        vm.expectRevert(bytes("RISK_PARAM_MULTISIG has no code"));
        cutover.execute(cRiskEoa);

        MultisigKeyCutover.Config memory cPauseEoa = _config();
        cPauseEoa.pauseGuardian = makeAddr("eoaPause");
        vm.expectRevert(bytes("PAUSE_GUARDIAN_MULTISIG has no code"));
        cutover.execute(cPauseEoa);

        MultisigKeyCutover.Config memory cTreasEoa = _config();
        cTreasEoa.treasury = makeAddr("eoaTreasury");
        vm.expectRevert(bytes("TREASURY_MULTISIG has no code"));
        cutover.execute(cTreasEoa);

        // 2. Execute valid cutover, warp past delay
        MultisigKeyCutover.Config memory c = _config();
        _keep(cutover.execute(c));
        _warpPastAdminDelay();

        // Preserve live guardian / treasury / allowlist mismatch error precedence over EOA code check!
        AcceptMultisigOwnership.Config memory badGuardian = _config();
        badGuardian.pauseGuardian = makeAddr("codelessWrongGuardian");
        vm.expectRevert(bytes("MarketRegistry: PAUSE_GUARDIAN_MULTISIG missing PAUSE_GUARDIAN_ROLE"));
        accept.execute(badGuardian);

        AcceptMultisigOwnership.Config memory badTreasury = _config();
        badTreasury.treasury = makeAddr("codelessWrongTreasury");
        vm.expectRevert(bytes("FeeRouter treasuryAdmin != TREASURY_MULTISIG"));
        accept.execute(badTreasury);

        AcceptMultisigOwnership.Config memory badAllowlist = _config();
        badAllowlist.allowlistManager = makeAddr("wrongAllowlist");
        vm.expectRevert(bytes("ClearingHouse: ALLOWLIST_MANAGER mismatch"));
        accept.execute(badAllowlist);

        // AcceptMultisigOwnership.execute rejects codeless multisigs once live role checks match
        uint256 snapPreAccept = vm.snapshotState();
        vm.etch(mainMs, bytes(""));
        AcceptMultisigOwnership.Config memory cAccept = _config();
        vm.expectRevert(bytes("MAIN_ADMIN_MULTISIG has no code"));
        accept.execute(cAccept);

        vm.revertToState(snapPreAccept);
        vm.etch(oracleMs, bytes(""));
        AcceptMultisigOwnership.Config memory cAcceptOracle = _config();
        cAcceptOracle.acceptMain = false;
        cAcceptOracle.acceptOracles = true;
        vm.expectRevert(bytes("ORACLE_ADMIN_MULTISIG has no code"));
        accept.execute(cAcceptOracle);

        // 3. Complete acceptance and verify VerifyProtocolKeyState rejects codeless multisigs
        vm.revertToState(snapPreAccept);
        _multisigsAcceptByHand();
        vm.startPrank(oracleMs);
        cuOracle.confirmAnchorPublisher(c.anchorPublisher);
        cuOracle2.confirmAnchorPublisher(c.anchorPublisher);
        vm.stopPrank();

        VerifyProtocolKeyState.Config memory cVerify = _config();
        verifier.execute(cVerify);

        vm.etch(treasuryMs, bytes(""));
        vm.expectRevert(bytes("TREASURY_MULTISIG has no code"));
        verifier.execute(cVerify);
    }
}

// ============================================================================
// 6, 7, 8, 9, 10. Script fixes (SeedMarket, PostDeploymentSetup, SafeOiCaps /
//                 UpgradeVAMM, UpgradeClearingHouse, DeployBytestrike)
// ============================================================================
contract R11_I3_I7_I8_I9_I10_ScriptsTest is Issue1LedgerBase {
    uint256 internal constant LONG_PK = 0x11A1;
    uint256 internal constant SHORT_PK = 0x11B2;

    function setUp() public override {
        super.setUp();
        bytes32 paramRole = marketRegistry.PARAM_ADMIN_ROLE();
        vm.prank(admin);
        marketRegistry.grantRole(paramRole, admin);
    }

    function test_R11_I3_SeedMarketSurvivesIndexMoveBetweenComputeAndExecute() public {
        SeedMarket sm = new SeedMarket();
        MockERC20 usdc6 = new MockERC20("USD Coin", "USDC6", 6);
        bytes32 mkt6 = keccak256("ETH6-R11-PERP");
        vAMM vammImpl = new vAMM();
        vAMM vamm6 = vAMM(
            address(
                new ERC1967Proxy(
                    address(vammImpl),
                    abi.encodeCall(
                        vAMM.initialize, (address(clearingHouse), address(oracle), 2_000e18, 1_000e18, 1e24, 0, 100, 1e18)
                    )
                )
            )
        );
        vamm6.setRegistry(address(marketRegistry));
        InsuranceFund fund6 = new InsuranceFund(address(usdc6), address(clearingHouse));
        FeeRouter router6 = new FeeRouter(address(usdc6), address(fund6), admin, address(clearingHouse), 5_000, 5_000);
        fund6.setFeeRouter(address(router6), true);

        vm.startPrank(admin);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc6),
                baseUnit: 1e6,
                haircutBps: 100, // 1% haircut
                liqIncentiveBps: 200,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC"
            })
        );
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: mkt6,
                vamm: address(vamm6),
                feeBps: 20,
                oracle: address(oracle),
                feeRouter: address(router6),
                insuranceFund: address(fund6),
                baseAsset: address(weth),
                quoteToken: address(usdc6),
                baseUnit: 1e18
            })
        );
        vm.stopPrank();

        // Test both 10% IMR and 25% IMR across +0.05% and +1.9% index moves (and -1.9% at 25% IMR)
        uint256 snapBase = vm.snapshotState();
        _verifySeedSurvivesMove(sm, usdc6, vamm6, mkt6, 1_000, 2_001e18); // 10% IMR, +0.05%
        vm.revertToState(snapBase);
        _verifySeedSurvivesMove(sm, usdc6, vamm6, mkt6, 1_000, 2_038e18); // 10% IMR, +1.9%
        vm.revertToState(snapBase);
        _verifySeedSurvivesMove(sm, usdc6, vamm6, mkt6, 2_500, 2_001e18); // 25% IMR, +0.05%
        vm.revertToState(snapBase);
        _verifySeedSurvivesMove(sm, usdc6, vamm6, mkt6, 2_500, 2_038e18); // 25% IMR, +1.9%
        vm.revertToState(snapBase);
        _verifySeedSurvivesMove(sm, usdc6, vamm6, mkt6, 2_500, 1_962e18); // 25% IMR, -1.9%
    }

    function _verifySeedSurvivesMove(
        SeedMarket sm,
        MockERC20 usdc6,
        vAMM vamm6,
        bytes32 mkt6,
        uint256 imrBps,
        uint256 movedIndexX18
    ) internal {
        uint128 seedSize = 0.01 ether;
        vm.startPrank(admin);
        clearingHouse.setRiskParams(mkt6, imrBps, 500, 200, 1_000e18, 0, 1e15);
        SafeOiCaps.configureSafeOiCaps(clearingHouse, mkt6, IVAMM(address(vamm6)), imrBps, 200);
        vm.stopPrank();

        // Compute seed collateral BEFORE the oracle index moves
        (uint256 preDep, uint256 preExtra) =
            sm.computeSeedCollateral(clearingHouse, address(vault), address(usdc6), mkt6, seedSize);

        // Index moves between computation and execution
        setOraclePrice(movedIndexX18);

        address seedLong = vm.addr(LONG_PK);
        address seedShort = vm.addr(SHORT_PK);
        usdc6.mint(seedLong, preDep);
        usdc6.mint(seedShort, preDep);

        vm.startPrank(seedLong);
        usdc6.approve(address(vault), preDep);
        clearingHouse.deposit(address(usdc6), preDep);
        clearingHouse.openPosition(mkt6, true, seedSize, type(uint256).max, block.timestamp);
        clearingHouse.addMargin(mkt6, preExtra);
        vm.stopPrank();

        vm.startPrank(seedShort);
        usdc6.approve(address(vault), preDep);
        clearingHouse.deposit(address(usdc6), preDep);
        clearingHouse.openPosition(mkt6, false, seedSize, 0, block.timestamp);
        clearingHouse.addMargin(mkt6, preExtra);
        vm.stopPrank();

        assertEq(clearingHouse.getPosition(seedLong, mkt6).size, int256(uint256(seedSize)), "long opened");
        assertEq(clearingHouse.getPosition(seedShort, mkt6).size, -int256(uint256(seedSize)), "short opened");
        assertGt(clearingHouse.getPosition(seedLong, mkt6).margin, preExtra, "long margin includes IMR + extra");
        assertGt(clearingHouse.getPosition(seedShort, mkt6).margin, preExtra, "short margin includes IMR + extra");
    }

    function test_R11_I7_RejectsWrongClearingHouseBindingAndMissingCaps() public {
        R11PostDeploymentHarness setup = new R11PostDeploymentHarness();

        // 1. _requireClearingHouseBindings: unbound or matching passes; mismatched vault or registry reverts
        CollateralVault vFresh = new CollateralVault();
        MarketRegistry rFresh = new MarketRegistry();
        address chB = makeAddr("chB");
        setup.requireClearingHouseBindingsPublic(vFresh, rFresh, address(clearingHouse));
        setup.requireClearingHouseBindingsPublic(vault, marketRegistry, address(clearingHouse));

        vm.expectRevert(bytes("PostDeploymentSetup: vault.clearinghouse != CLEARING_HOUSE"));
        setup.requireClearingHouseBindingsPublic(vault, marketRegistry, chB);

        vm.expectRevert(bytes("PostDeploymentSetup: registry.clearingHouse != CLEARING_HOUSE"));
        setup.requireClearingHouseBindingsPublic(vFresh, marketRegistry, chB);

        // 2. _setupMarket rejects existing configured market (imrBps != 0) with missing or unsafe OI caps
        (uint256 imrLive,,,,,) = clearingHouse.marketRiskParams(ETH_PERP);
        assertGt(imrLive, 0, "ETH-PERP already has imrBps != 0");
        (uint128 g0, uint128 n0) = clearingHouse.openInterestCaps(ETH_PERP);
        assertEq(g0, 0);
        assertEq(n0, 0);

        vm.expectRevert(bytes("SafeOiCaps: netCap unsafe or unset"));
        setup.setupMarketPublic(
            marketRegistry,
            clearingHouse,
            address(vamm),
            address(oracle),
            address(feeRouter),
            address(insuranceFund),
            address(weth),
            address(usdc),
            true
        );

        // Unsafe caps (netCap <= M, grossCap + netCap > 2 * M) also rejected
        uint128 m500 = SafeOiCaps.safeMaxOneSideOI(IVAMM(address(vamm)), 500, 150);
        vm.prank(admin);
        clearingHouse.setOpenInterestCaps(ETH_PERP, m500 * 2, m500);
        vm.expectRevert(bytes("SafeOiCaps: caps exceed sweep bound"));
        setup.setupMarketPublic(
            marketRegistry,
            clearingHouse,
            address(vamm),
            address(oracle),
            address(feeRouter),
            address(insuranceFund),
            address(weth),
            address(usdc),
            true
        );

        // Once valid safe OI caps are installed, rerun succeeds cleanly without re-pausing
        vm.startPrank(admin);
        SafeOiCaps.configureSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 500, 150);
        vm.stopPrank();
        setup.setupMarketPublic(
            marketRegistry,
            clearingHouse,
            address(vamm),
            address(oracle),
            address(feeRouter),
            address(insuranceFund),
            address(weth),
            address(usdc),
            true
        );
        assertFalse(marketRegistry.isPaused(ETH_PERP), "rerun with safe caps keeps market unpaused");
    }

    function test_R11_I8_ReconcileWritesExact2xNetAndResetRecognizesLegacyOvershoot() public {
        // Choose a base reserve depth x0 where (2 * M) % 3 == 2 (where old formula overshot by +2 wei)
        uint256 x0 = 1_000e18;
        while ((2 * uint256(SafeOiCaps.computeSafeMaxOneSideOI(x0, 1_000, 200))) % 3 != 2) {
            x0 += 1e18;
        }
        uint128 m0 = SafeOiCaps.computeSafeMaxOneSideOI(x0, 1_000, 200);
        uint128 safeNet0 = uint128((2 * uint256(m0)) / 3);
        assertEq(2 * uint256(m0) - uint256(safeNet0), uint256(safeNet0) * 2 + 2, "legacy +2 wei overshoot depth");

        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);
        setOraclePrice(2_000e18);
        vm.startPrank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 1_000, 500, 200, 1_000e18, 0, 1e15);
        vamm.resetReserves(2_000e18, x0);
        clearingHouse.setOpenInterestCaps(ETH_PERP, 500e18, 250e18); // oversized caps
        vm.stopPrank();

        // 1. UpgradeClearingHouse.tryComputeSafeCaps and SafeOiCaps.reconcileSafeOiCaps write exact 2 * safeNet
        R11UpgradeChHarness upgCh = new R11UpgradeChHarness();
        (bool ok, uint128 mCalc, uint128 tGross, uint128 tNet,,,,) =
            upgCh.tryComputeSafeCaps(address(clearingHouse), ETH_PERP, address(vamm));
        assertTrue(ok);
        assertEq(mCalc, m0);
        assertEq(tNet, safeNet0);
        assertEq(tGross, safeNet0 * 2, "tryComputeSafeCaps writes exact 2 * safeNet (no +2 wei overshoot)");

        vm.startPrank(admin);
        assertTrue(SafeOiCaps.reconcileSafeOiCaps(clearingHouse, ETH_PERP, IVAMM(address(vamm)), 1_000, 200));
        vm.stopPrank();
        (uint128 gRec, uint128 nRec) = clearingHouse.openInterestCaps(ETH_PERP);
        assertEq(nRec, safeNet0);
        assertEq(gRec, safeNet0 * 2, "reconcileSafeOiCaps writes exact 2 * safeNet");

        // 2. UpgradeVAMMWithReserveProtection recognizes BOTH exact 2 * oldDefaultNet AND oldDefaultGross + 2
        //    after a 10x depth increase
        R11UpgradeVammHarness upgVamm = new R11UpgradeVammHarness();
        vm.startPrank(admin);
        clearingHouse.transferOwnership(address(upgVamm));
        vamm.transferOwnership(address(upgVamm));
        vm.stopPrank();
        vm.startPrank(address(upgVamm));
        clearingHouse.acceptOwnership();
        vamm.acceptOwnership();
        vm.stopPrank();

        uint128 oldDefaultNet = safeNet0;
        uint128 oldDefaultGross = safeNet0 * 2;
        uint256 snapBefore10x = vm.snapshotState();

        // 2a. Exact 2 * oldDefaultNet scales up to 10x defaults
        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);
        setOraclePrice(2_000e18);
        vm.prank(address(upgVamm));
        vamm.resetReserves(2_000e18, x0 * 10);
        uint128 newSafeNet = SafeOiCaps.safeMaxNetOI(IVAMM(address(vamm)), 1_000, 200);
        upgVamm.reconcileWithOldDefaults(vamm, oldDefaultGross, oldDefaultNet);
        (uint128 gExact, uint128 nExact) = clearingHouse.openInterestCaps(ETH_PERP);
        assertEq(nExact, newSafeNet, "exact old default net scaled up 10x");
        assertEq(gExact, newSafeNet * 2, "exact old default gross scaled up 10x");

        // 2b. Legacy +2 wei overshoot (oldDefaultGross + 2) ALSO recognized and scaled up to 10x defaults
        vm.revertToState(snapBefore10x);
        vm.startPrank(address(upgVamm));
        clearingHouse.setOpenInterestCaps(ETH_PERP, oldDefaultGross + 2, oldDefaultNet);
        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);
        setOraclePrice(2_000e18);
        vamm.resetReserves(2_000e18, x0 * 10);
        vm.stopPrank();
        upgVamm.reconcileWithOldDefaults(vamm, oldDefaultGross, oldDefaultNet);
        (uint128 gLegacy, uint128 nLegacy) = clearingHouse.openInterestCaps(ETH_PERP);
        assertEq(nLegacy, newSafeNet, "legacy +2 wei overshoot recognized and scaled up 10x");
        assertEq(gLegacy, newSafeNet * 2);

        // 3. formatUsd2 prints exact WAD dollars.cents (not 100x too large)
        assertEq(upgVamm.formatUsd2(2_000_050_000_000_000_000_000), "2000.05", "exact $2000.05 formatting");
        assertEq(upgVamm.formatUsd2(3_790_000_000_000_000_000), "3.79");
        assertEq(upgVamm.formatUsd2(0), "0.00");
    }

    function test_R11_I9_RegistryClearingHouseMismatchReverts() public {
        // 1. UpgradeClearingHouse.run() reverts when registry.clearingHouse() != proxyAddr.
        //    Uses repo-unique CLEARING_HOUSE_PROXY env var (unused by any other test; run() has no param helper).
        R11MismatchedProxyStub wrongProxy = new R11MismatchedProxyStub(address(marketRegistry));
        vm.setEnv("CLEARING_HOUSE_PROXY", vm.toString(address(wrongProxy)));
        UpgradeClearingHouse upg = new UpgradeClearingHouse();
        vm.expectRevert(bytes("MarketRegistry clearingHouse mismatch"));
        upg.run();

        // 2. _reconcileAndCheckCaps handles execute = false vs execute = true cleanly (even with live OI > M)
        R11UpgradeChHarness upgH = new R11UpgradeChHarness();
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 1_000, 500, 200, 1_000e18, 0, 1e15);
        uint128 mLive = SafeOiCaps.safeMaxOneSideOI(IVAMM(address(vamm)), 1_000, 200);
        fundAndDeposit(alice, 200_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, mLive + 3e18, type(uint256).max, block.timestamp);

        vm.prank(admin);
        clearingHouse.setOpenInterestCaps(ETH_PERP, 500e18, 250e18);

        bytes32[] memory mids = new bytes32[](1);
        address[] memory vamms = new address[](1);
        mids[0] = ETH_PERP;
        vamms[0] = address(vamm);

        // execute = false: print-only, leaves oversized caps untouched without reverting
        upgH.reconcileAndCheckPublic(clearingHouse, mids, vamms, false);
        (uint128 gFalse,) = clearingHouse.openInterestCaps(ETH_PERP);
        assertEq(gFalse, 500e18, "execute=false leaves caps unchanged");

        // execute = true: reconciles caps cleanly without reverting despite live OI > M
        vm.prank(admin);
        clearingHouse.transferOwnership(address(upgH));
        vm.prank(address(upgH));
        clearingHouse.acceptOwnership();
        upgH.reconcileAndCheckPublic(clearingHouse, mids, vamms, true);
        (uint128 gTrue, uint128 nTrue) = clearingHouse.openInterestCaps(ETH_PERP);
        uint128 expectedNet = SafeOiCaps.safeMaxNetOI(IVAMM(address(vamm)), 1_000, 200);
        assertEq(nTrue, expectedNet, "execute=true reconciled net cap");
        assertEq(gTrue, expectedNet * 2, "execute=true reconciled exact 2*net gross cap");
    }

    function test_R11_I10_ValidateBaseReserveRejectsTinyAndExcessiveDepths() public {
        R11DeployBytestrikeHarness dep = new R11DeployBytestrikeHarness();

        // Unscaled human number (10,000 wei) and anything < 1e18 revert
        vm.expectRevert(bytes("DeployBytestrike: BASE_RESERVE must be >= 1e18 (18-dec WAD)"));
        dep.validateBaseReservePublic(10_000);

        vm.expectRevert(bytes("DeployBytestrike: BASE_RESERVE must be >= 1e18 (18-dec WAD)"));
        dep.validateBaseReservePublic(1e18 - 1);

        // Excessive depth > type(uint128).max / 2 reverts
        vm.expectRevert(bytes("DeployBytestrike: BASE_RESERVE exceeds max safe depth"));
        dep.validateBaseReservePublic(uint256(type(uint128).max) / 2 + 1);

        // Valid WAD depths pass cleanly
        dep.validateBaseReservePublic(1_000e18);
        dep.validateBaseReservePublic(uint256(type(uint128).max) / 2);
    }
}

// ============================================================================
// 11. I-11 (FundingKeeper dedup, extraRouters, checkMarkets, all-skipped guard)
// ============================================================================
contract R11_I11_FundingKeeperTest is Issue1LedgerBase {
    function setUp() public override {
        super.setUp();
        bytes32 paramRole = marketRegistry.PARAM_ADMIN_ROLE();
        vm.prank(admin);
        marketRegistry.grantRole(paramRole, admin);
    }

    function test_R11_I11_SettleAllDeduplicatesCalls() public {
        FundingKeeper keeper = new FundingKeeper();
        bytes32 unknownId = keccak256("UNKNOWN-R11-MARKET");
        bytes32[] memory dupIds = new bytes32[](4);
        dupIds[0] = ETH_PERP;
        dupIds[1] = ETH_PERP;
        dupIds[2] = unknownId;
        dupIds[3] = unknownId;

        uint256 tsBefore = vamm.lastFundingTimestamp();
        vm.warp(vm.getBlockTimestamp() + 120);
        setOraclePrice(2_000e18);
        vm.expectCall(
            address(clearingHouse), abi.encodeCall(ClearingHouse.settleFunding, (ETH_PERP, address(0))), 1
        );
        keeper.settleAll(address(clearingHouse), dupIds);
        assertGt(vamm.lastFundingTimestamp(), tsBefore, "settleAll settled deduplicated healthy market");
    }

    function test_R11_I11_DedupExtraRoutersCheckAndAllSkippedGuard() public {
        FundingKeeper keeper = new FundingKeeper();
        bytes32 unknownId = keccak256("UNKNOWN-R11-MARKET");

        // 1. marketIds deduplication in planSettle (healthy & unknown IDs)
        bytes32[] memory dupIds = new bytes32[](4);
        dupIds[0] = ETH_PERP;
        dupIds[1] = ETH_PERP;
        dupIds[2] = unknownId;
        dupIds[3] = unknownId;

        FundingKeeper.SettlePlan memory plan = keeper.planSettle(address(clearingHouse), dupIds, address(this));
        assertEq(plan.marketsToSettle.length, 1, "healthy market deduplicated");
        assertEq(plan.marketsToSettle[0], ETH_PERP);
        assertEq(plan.skippedMarkets, 1, "unknown market deduplicated in skippedMarkets");

        // 2. requireActionablePlan: reverts when all markets skipped & no resumes planned, PASSES when a resume IS planned
        FundingKeeper.SettlePlan memory emptyPlan;
        emptyPlan.skippedMarkets = 2;
        vm.expectRevert(bytes("FundingKeeper: all markets skipped and no oracle resumes planned"));
        keeper.requireActionablePlan(2, emptyPlan);

        FundingKeeper.SettlePlan memory seqResumePlan;
        seqResumePlan.doSequencerResume = true;
        seqResumePlan.skippedMarkets = 2;
        keeper.requireActionablePlan(2, seqResumePlan);

        FundingKeeper.SettlePlan memory priceResumePlan;
        priceResumePlan.priceResumeSymbols = new string[](1);
        priceResumePlan.priceResumeSymbols[0] = "USDC";
        priceResumePlan.skippedMarkets = 2;
        keeper.requireActionablePlan(2, priceResumePlan);

        // 3. checkMarkets: passes when 0 skipped, reverts when any market skipped
        bytes32[] memory healthyOnly = new bytes32[](1);
        healthyOnly[0] = ETH_PERP;
        FundingKeeper.SettlePlan memory checked = keeper.checkMarkets(address(clearingHouse), healthyOnly);
        assertEq(checked.skippedMarkets, 0);
        assertEq(checked.marketsToSettle.length, 1);

        vm.expectRevert(bytes("FundingKeeper: skipped markets detected"));
        keeper.checkMarkets(address(clearingHouse), dupIds);

        // 4. planSweep / sweepFeesAll with extraRouters sweeps a retired router and counts unreadable markets
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 1_000);
        fundAndDeposit(alice, 50_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 5e18, type(uint256).max, block.timestamp);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        setOraclePrice(2_000e18);
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertGt(clearingHouse.pendingTradeFees(address(feeRouter), address(usdc)), 0, "old router accrued fees");

        // Rotate ETH-PERP to a brand-new router so `feeRouter` becomes a genuinely retired off-list router
        FeeRouter replacementRouter =
            new FeeRouter(address(usdc), address(insuranceFund), admin, address(clearingHouse), 5_000, 5_000);
        vm.startPrank(admin);
        insuranceFund.setFeeRouter(address(replacementRouter), true);
        marketRegistry.setMarketParams(ETH_PERP, 10, address(replacementRouter), address(insuranceFund));
        vm.stopPrank();

        bytes32[] memory sweepIds = new bytes32[](3);
        sweepIds[0] = ETH_PERP;
        sweepIds[1] = unknownId;
        sweepIds[2] = unknownId;

        // Without extraRouters, retired feeRouter is missed and unknownId is counted in skippedMarkets
        FundingKeeper.SweepPlan memory spNoExtra = keeper.planSweep(address(clearingHouse), sweepIds, address(this));
        assertEq(spNoExtra.pairsToSweep.length, 0, "retired router not discovered from marketIds alone");
        assertEq(spNoExtra.skippedMarkets, 1, "unreadable/unknown market counted once in SweepPlan.skippedMarkets");

        // With extraRouters (duplicated to verify dedup), retired feeRouter IS planned and swept!
        address[] memory extraRouters = new address[](2);
        extraRouters[0] = address(feeRouter);
        extraRouters[1] = address(feeRouter);
        FundingKeeper.SweepPlan memory spWithExtra =
            keeper.planSweep(address(clearingHouse), sweepIds, address(this), extraRouters);
        assertEq(spWithExtra.skippedMarkets, 1, "skippedMarkets preserved with extraRouters");
        assertEq(spWithExtra.pairsToSweep.length, 1, "extraRouters deduplicated");
        assertEq(spWithExtra.pairsToSweep[0].router, address(feeRouter));
        assertEq(spWithExtra.pairsToSweep[0].token, address(usdc));

        uint256 fundBalBefore = usdc.balanceOf(address(insuranceFund));
        (uint256 swept, uint256 skippedRev, uint256 partial_) =
            keeper.sweepFeesAll(address(clearingHouse), sweepIds, extraRouters);
        assertEq(swept, 1, "retired router swept via extraRouters");
        assertEq(skippedRev, 0);
        assertEq(partial_, 0);
        assertEq(clearingHouse.pendingTradeFees(address(feeRouter), address(usdc)), 0, "retired router cleared");
        assertGt(usdc.balanceOf(address(insuranceFund)), fundBalBefore, "insurance fund received retired router fees");
    }
}

// ============================================================================
// 13. I-14 (Oracle._readAggBounds safe decoding & historical phase resilience)
// ============================================================================
contract R11_I14_OracleAggBoundsTest is Test {
    function test_R11_I14_ReadAggBoundsHandlesHealthyNegativeCodelessAndMalformed() public {
        vm.warp(100_000);
        R11OracleHarness o = new R11OracleHarness();
        R11PhasedFeedMock feed = new R11PhasedFeedMock();

        R11BoundedAggMock healthyAgg = new R11BoundedAggMock(1, 1e12);
        R11BoundedAggMock negBoundAgg = new R11BoundedAggMock(-100, 1e12);
        address codelessAgg = makeAddr("r11CodelessAgg");
        R11MalformedAggMock malformedAgg = new R11MalformedAggMock(1);

        // 1. Healthy bounded aggregator (1, 1e12) via _answerBounds and _answerBoundsForPhase
        feed.setCurrentAggregator(address(healthyAgg));
        feed.setPhaseAggregator(1, address(healthyAgg));
        (bool b1, int256 lo1, int256 hi1, bool brk1) = o.answerBoundsPublic(feed);
        assertTrue(b1);
        assertEq(lo1, 1);
        assertEq(hi1, 1e12);
        assertFalse(brk1);
        (bool b1p, int256 lo1p, int256 hi1p, bool brk1p) = o.answerBoundsForPhasePublic(feed, 1);
        assertTrue(b1p);
        assertEq(lo1p, 1);
        assertEq(hi1p, 1e12);
        assertFalse(brk1p);

        // 2. Valid negative-bound aggregator (-100, 1e12)
        feed.setCurrentAggregator(address(negBoundAgg));
        feed.setPhaseAggregator(2, address(negBoundAgg));
        (bool b2, int256 lo2, int256 hi2, bool brk2) = o.answerBoundsPublic(feed);
        assertTrue(b2);
        assertEq(lo2, -100);
        assertEq(hi2, 1e12);
        assertFalse(brk2);
        (bool b2p, int256 lo2p, int256 hi2p, bool brk2p) = o.answerBoundsForPhasePublic(feed, 2);
        assertTrue(b2p);
        assertEq(lo2p, -100);
        assertEq(hi2p, 1e12);
        assertFalse(brk2p);

        // 3. Codeless aggregator returns broken = true cleanly (zero revert)
        feed.setCurrentAggregator(codelessAgg);
        feed.setPhaseAggregator(3, codelessAgg);
        (bool b3,,, bool brk3) = o.answerBoundsPublic(feed);
        assertFalse(b3);
        assertTrue(brk3, "codeless agg must return broken=true");
        (bool b3p,,, bool brk3p) = o.answerBoundsForPhasePublic(feed, 3);
        assertFalse(b3p);
        assertTrue(brk3p, "codeless phase agg must return broken=true");

        // 4. Short (16B), oversized (64B), > int192.max, < int192.min, and reverting aggregators -> broken = true
        feed.setCurrentAggregator(address(malformedAgg));
        feed.setPhaseAggregator(4, address(malformedAgg));
        for (uint8 mode = 1; mode <= 5; mode++) {
            malformedAgg.setMode(mode);
            (bool bm,,, bool brkm) = o.answerBoundsPublic(feed);
            assertFalse(bm, "malformed agg must not be bounded");
            assertTrue(brkm, "malformed agg must return broken=true without reverting");
            (bool bmp,,, bool brkmp) = o.answerBoundsForPhasePublic(feed, 4);
            assertFalse(bmp);
            assertTrue(brkmp, "malformed phase agg must return broken=true without reverting");
        }

        // 5. End-to-end priceLiveSeconds: broken historical phase credits 0 without reverting!
        feed.setCurrentAggregator(address(healthyAgg));
        feed.setPhaseAggregator(1, address(healthyAgg));
        feed.setPhaseAggregator(2, address(healthyAgg));
        feed.pushRound(1, 1, 2_000e8, 100_000);

        o.setPriceFeed("ETH", address(feed));
        o.setBaseUnit("ETH", 1e18);
        o.setPriceStalePeriodForToken("ETH", 3_600);

        vm.warp(100_600);
        feed.pushRound(1, 2, 2_005e8, 100_600);

        // Upgrade to phase 2 and acknowledge at t = 101_100
        vm.warp(101_000);
        feed.pushRound(2, 1, 2_010e8, 101_000);
        vm.warp(101_100);
        o.recordPriceResume("ETH");

        vm.warp(101_500);
        feed.pushRound(2, 2, 2_012e8, 101_500);
        vm.warp(101_600);

        // Baseline with healthy phase 1: full 1600s credited across [100_000, 101_600]
        assertEq(o.priceLiveSeconds("ETH", 100_000, 101_600, 3_600), 1_600, "healthy historical phase credits full 1600s");

        // Break historical phase 1 with oversized (64B) / out-of-int192 / codeless aggregator:
        // priceLiveSeconds MUST NOT revert and MUST credit only phase 2's 500s solo window (0 credit on phase 1)!
        malformedAgg.setMode(2); // 64-byte oversized return
        feed.setPhaseAggregator(1, address(malformedAgg));
        assertEq(o.priceLiveSeconds("ETH", 100_000, 101_600, 3_600), 500, "oversized historical phase gives 0 credit");

        malformedAgg.setMode(3); // > int192.max
        assertEq(o.priceLiveSeconds("ETH", 100_000, 101_600, 3_600), 500, "out-of-int192 historical phase gives 0 credit");

        feed.setPhaseAggregator(1, codelessAgg);
        assertEq(o.priceLiveSeconds("ETH", 100_000, 101_600, 3_600), 500, "codeless historical phase gives 0 credit");
    }
}
