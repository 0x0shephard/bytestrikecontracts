// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console, stdStorage, StdStorage} from "forge-std/Test.sol";
import {Issue1LedgerBase} from "../issue1/Issue1LedgerBase.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {CutoverFixture} from "../utils/CutoverFixture.sol";
import {AuditFixesPart2Round33_30eTest} from "../AuditFixesPart2Round33_30e.t.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {IVAMM} from "../../src/Interfaces/IVAMM.sol";
import {Calculations} from "../../src/Libraries/Calculations.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {MarketRegistry} from "../../src/MarketRegistry.sol";
import {vAMM} from "../../src/vAMM.sol";
import {CuOracle} from "../../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../../src/Oracle/CuOracleAdapter.sol";
import {Oracle} from "../../src/Oracle/Oracle.sol";
import {SafeOiCaps} from "../../script/SafeOiCaps.sol";
import {MultisigKeyCutover} from "../../script/MultisigKeyCutover.s.sol";
import {AcceptMultisigOwnership} from "../../script/AcceptMultisigOwnership.s.sol";
import {VerifyProtocolKeyState} from "../../script/VerifyProtocolKeyState.s.sol";
import {CutoverBase} from "../../script/CutoverBase.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

// ============================================================================
// Lightweight harnesses & mocks for R8 regression suites
// ============================================================================

contract R8SafeOiCapsHarness {
    function safeMaxOneSideOI(IVAMM vamm, uint256 imrBps, uint256 liqPenaltyBps) external view returns (uint128) {
        return SafeOiCaps.safeMaxOneSideOI(vamm, imrBps, liqPenaltyBps);
    }

    function safeMaxNetOI(IVAMM vamm, uint256 imrBps, uint256 liqPenaltyBps) external view returns (uint128) {
        return SafeOiCaps.safeMaxNetOI(vamm, imrBps, liqPenaltyBps);
    }

    function requireSeedSlotCapacity(ClearingHouse ch, MarketRegistry reg, address wallet, bytes32[] memory targets)
        external
        view
    {
        SafeOiCaps.requireSeedSlotCapacity(ch, reg, wallet, targets, targets.length);
    }
}

contract R8MockReserveVamm {
    uint256 public reserveBase;
    uint256 public reserveQuote;
    uint256 public totalLongOI;
    uint256 public totalShortOI;

    constructor(uint256 b, uint256 q) {
        reserveBase = b;
        reserveQuote = q;
    }

    function getReserves() external view returns (uint256, uint256) {
        return (reserveBase, reserveQuote);
    }
}

contract R8ChainlinkFeed {
    uint8 public immutable decimals;
    int256 public answer;
    uint256 public updatedAt;
    uint80 public latestRound;
    mapping(uint80 => uint256) public roundTime;
    mapping(uint80 => int256) public roundAnswer;

    constructor(uint8 _decimals, int256 _answer, uint256 _ts) {
        decimals = _decimals;
        _push(_answer, _ts);
    }

    function _push(int256 _answer, uint256 _ts) internal {
        latestRound++;
        answer = _answer;
        updatedAt = _ts;
        roundTime[latestRound] = _ts;
        roundAnswer[latestRound] = _answer;
    }

    function setAnswer(int256 _answer, uint256 _ts) external {
        _push(_answer, _ts);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (latestRound, answer, updatedAt, updatedAt, latestRound);
    }

    function getRoundData(uint80 _id) external view returns (uint80, int256, uint256, uint256, uint80) {
        uint256 ts = roundTime[_id];
        require(ts != 0, "no round");
        return (_id, roundAnswer[_id], ts, ts, _id);
    }
}

contract R8MinMaxAgeRegistryStub {
    uint256 public immutable maxAge;

    constructor(uint256 _maxAge) {
        maxAge = _maxAge;
    }

    function minActiveMaxAge(address) external view returns (uint256) {
        return maxAge;
    }

    function isOracleAssetRead(address, bytes32) external pure returns (bool) {
        return false;
    }

    function onIndexPublish(bytes32) external {}
}

contract R8EmptyPriceOracle {
    uint256 public price;
    uint256 public immutable born;
    address public reg;
    bool public returnEmptyOnGetPrice;

    constructor(uint256 _price, address _reg) {
        price = _price;
        born = block.timestamp;
        reg = _reg;
    }

    function setReturnEmpty(bool v) external {
        returnEmptyOnGetPrice = v;
    }

    function getPrice() external view returns (uint256) {
        if (returnEmptyOnGetPrice) {
            assembly {
                return(0, 0)
            }
        }
        return price;
    }

    function priceUpdateCount() external pure returns (uint256) {
        return 1;
    }

    function priceUpdateAt(uint256) external view returns (uint256, uint256, uint256) {
        return (born, price, 0);
    }

    function indexSource() external view returns (address, bytes32) {
        return (address(this), bytes32(uint256(1)));
    }

    function marketRegistry() external view returns (address) {
        return reg;
    }

    function lastUpdatedAt() external view returns (uint256) {
        return block.timestamp;
    }
}

// ============================================================================
// 1. M-1: Exact sqrt SafeOiCaps stops fractional hand-over across all shares
//    f in [1%, 100%] (long & short), boundary math, and failing controls.
// ============================================================================
contract R8_M1_SqrtCapFractionalHandoverTest is Issue1LedgerBase {
    address honest = makeAddr("honest");
    address attackerA = makeAddr("attackerA");
    address attackerB = makeAddr("attackerB");

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        // Standard 10% IMR / 5% MMR / 2% penalty market (matching Sepolia H100 & PostDeploymentSetup)
        clearingHouse.setRiskParams(ETH_PERP, 1_000, 500, 200, 1_000e18, 0, 1e15);
        vm.stopPrank();
        // Passive honest depositor holds 100,000 USDC in the vault
        fundAndDeposit(honest, 100_000e18);
    }

    /// @dev Executes a fractional hand-over of `shareBps` (in [100..10_000]) of `capSize` on `isLong`
    ///      at the exact cap-peak index price, then withdraws all free balance of A and B.
    ///      Returns `(attackerNetProfit, custodyGap)` where `custodyGap > 0` means honest depositor
    ///      custody was breached (`vaultBalance < honestDeposit`).
    function _execFractionalHandover(uint128 capSize, uint128 grossMult, uint256 shareBps, bool isLong)
        internal
        returns (int256 attackerNetProfit, int256 custodyGap)
    {
        vm.prank(admin);
        clearingHouse.setOpenInterestCaps(ETH_PERP, capSize * grossMult, capSize);

        (uint256 x0, uint256 y0) = vamm.getReserves();
        uint256 xPeak = isLong ? x0 - uint256(capSize) : x0 + uint256(capSize);
        uint256 yPeak = (x0 * y0 + xPeak - 1) / xPeak;
        uint256 pPeak = Calculations.mulDiv(yPeak, 1e18, xPeak);
        setOraclePrice(pPeak);

        uint256 depositA = 200_000e18;
        uint256 depositB = 200_000e18;
        fundAndDeposit(attackerA, depositA);
        fundAndDeposit(attackerB, depositB);

        // 1. A opens up to full capSize (pushing mark to pPeak == index)
        vm.prank(attackerA);
        clearingHouse.openPosition(ETH_PERP, isLong, capSize, isLong ? type(uint256).max : 0, vm.getBlockTimestamp());

        // 2. Hand over `shareBps` of capSize from A to B in small slices at the peak of the curve
        uint256 bTarget = (uint256(capSize) * shareBps) / 10_000;
        uint256 slices = 10;
        uint128 slice = uint128(bTarget / slices);
        if (slice >= 1e15) {
            for (uint256 i = 0; i < slices; i++) {
                int256 curA = clearingHouse.getPosition(attackerA, ETH_PERP).size;
                uint128 absCurA = uint128(uint256(curA >= 0 ? curA : -curA));
                uint128 step = slice;
                if (absCurA <= step || absCurA - step < 1e15) step = absCurA;
                if (step == 0) break;
                vm.prank(attackerA);
                clearingHouse.closePosition(ETH_PERP, step, isLong ? 0 : type(uint256).max, vm.getBlockTimestamp());
                vm.prank(attackerB);
                clearingHouse.openPosition(
                    ETH_PERP, isLong, step, isLong ? type(uint256).max : 0, vm.getBlockTimestamp()
                );
            }
        }

        // 3. A closes remaining position down the curve and withdraws entire balance
        int256 remA = clearingHouse.getPosition(attackerA, ETH_PERP).size;
        uint128 absRemA = uint128(uint256(remA >= 0 ? remA : -remA));
        if (absRemA > 0) {
            vm.prank(attackerA);
            clearingHouse.closePosition(ETH_PERP, absRemA, isLong ? 0 : type(uint256).max, vm.getBlockTimestamp());
        }
        uint256 balA = vault.balanceOf(attackerA, address(usdc));
        if (balA > 0) {
            vm.prank(attackerA);
            clearingHouse.withdraw(address(usdc), balA);
        }

        // 4. B withdraws all free collateral (leaving only IMR margin locked in its abandoned position)
        uint256 balB = vault.balanceOf(attackerB, address(usdc));
        uint256 marginB = clearingHouse.getPosition(attackerB, ETH_PERP).margin;
        if (balB > marginB) {
            vm.prank(attackerB);
            clearingHouse.withdraw(address(usdc), balB - marginB);
        }

        uint256 returnedTotal = usdc.balanceOf(attackerA) + usdc.balanceOf(attackerB);
        attackerNetProfit = int256(returnedTotal) - int256(depositA + depositB);
        uint256 vaultBal = usdc.balanceOf(address(vault));
        uint256 honestBal = vault.balanceOf(honest, address(usdc));
        custodyGap = int256(honestBal) - int256(vaultBal);
    }

    function test_R8_M1_FailingControl_OldLinearAnd6xCapsDrainVault_SqrtCapStopsIt() public {
        uint256 snap = vm.snapshotState();

        // 1. Superseded linear cap (78.43 base) with 37% hand-over (long): extracts profit & breaches custody
        (int256 netLin, int256 gapLin) = _execFractionalHandover(78_431372549019607843, 4, 3_700, true);
        assertGt(netLin, 0, "M-1 control (linear): attacker MUST profit");
        assertGt(gapLin, 0, "M-1 control (linear): honest custody MUST be breached");

        // 2. 6x cap (derived directly from safeNet * 6) with 37% hand-over (long): breaches custody
        vm.revertToState(snap);
        uint128 sqrtCap = SafeOiCaps.safeMaxNetOI(IVAMM(address(vamm)), 1_000, 200);
        assertEq(sqrtCap, 12_583097512852709560, "exact cross-book net cap at 10%/2%");
        (int256 net6x, int256 gap6x) = _execFractionalHandover(sqrtCap * 6, 4, 3_700, true);
        assertGt(net6x, 0, "M-1 control (6x): attacker MUST profit");
        assertGt(gap6x, 0, "M-1 control (6x): honest custody MUST be breached");

        // 3. Round 9 exact cross-book cap (12.5831 base, 2x gross) on both long & short: net <= 0 AND custodyGap <= 0
        vm.revertToState(snap);
        (int256 netLong, int256 gapLong) = _execFractionalHandover(sqrtCap, 2, 3_700, true);
        assertLe(netLong, 0, "M-1 fixed (long): attacker cannot profit");
        assertLe(gapLong, 0, "M-1 fixed (long): honest depositor fully backed");
        vm.prank(honest);
        clearingHouse.withdraw(address(usdc), 100_000e18);
        assertEq(usdc.balanceOf(honest), 100_000e18);

        vm.revertToState(snap);
        (int256 netShort, int256 gapShort) = _execFractionalHandover(sqrtCap, 2, 3_700, false);
        assertLe(netShort, 0, "M-1 fixed (short): attacker cannot profit");
        assertLe(gapShort, 0, "M-1 fixed (short): honest depositor fully backed");
        vm.prank(honest);
        clearingHouse.withdraw(address(usdc), 100_000e18);
        assertEq(usdc.balanceOf(honest), 100_000e18);
    }

    function testFuzz_R8_M1_SqrtCapNoCustodyGapAcrossAllHandoverShares(uint16 shareRaw, bool isLong) public {
        uint256 shareBps = bound(uint256(shareRaw), 100, 10_000);
        uint128 sqrtCap = SafeOiCaps.safeMaxNetOI(IVAMM(address(vamm)), 1_000, 200);
        (int256 net, int256 gap) = _execFractionalHandover(sqrtCap, 2, shareBps, isLong);
        assertLe(net, 0, "M-1 fuzz: attacker net must be <= 0");
        assertLe(gap, 0, "M-1 fuzz: vault custody must cover honest depositor");
    }

    function test_R8_M1_SqrtBoundaryExactFloorAndRangeGuards() public {
        R8SafeOiCapsHarness harness = new R8SafeOiCapsHarness();

        // Exact max allowed x0 = type(uint128).max / 2 with imrBps = 10_000, liqPenaltyBps = 200
        uint256 maxX0 = uint256(type(uint128).max) / 2;
        R8MockReserveVamm maxVamm = new R8MockReserveVamm(maxX0, maxX0);
        uint128 m = harness.safeMaxOneSideOI(IVAMM(address(maxVamm)), 10_000, 200);
        uint128 cap = harness.safeMaxNetOI(IVAMM(address(maxVamm)), 10_000, 200);
        assertGt(m, 0);
        assertEq(cap, uint128((2 * uint256(m)) / 3));

        // Verify exact cross-book floor inequality without 256-bit overflow:
        // (X0 + M)^2 * B <= (X0 - M)^2 * A  <=>  ceil(sqrt((X0 + M)^2 * B / A)) <= X0 - M
        uint256 a = 20_000;
        uint256 b = 10_200;
        assertLe(
            Calculations.sqrtRatio(maxX0 + uint256(m), (maxX0 + uint256(m)) * b, a, true),
            maxX0 - uint256(m),
            "M must satisfy (X0 + M)^2 * B <= (X0 - M)^2 * A"
        );
        assertGt(
            Calculations.sqrtRatio(maxX0 + uint256(m) + 1, (maxX0 + uint256(m) + 1) * b, a, true),
            maxX0 - uint256(m) - 1,
            "M+1 must violate (X0 + M + 1)^2 * B <= (X0 - M - 1)^2 * A"
        );

        // x0 = maxX0 + 1 reverts cleanly
        R8MockReserveVamm overVamm = new R8MockReserveVamm(maxX0 + 1, maxX0);
        vm.expectRevert(bytes("SafeOiCaps: x0 out of range"));
        harness.safeMaxNetOI(IVAMM(address(overVamm)), 10_000, 200);

        // imrBps > 10_000 reverts cleanly
        vm.expectRevert(bytes("SafeOiCaps: invalid risk bps"));
        harness.safeMaxNetOI(IVAMM(address(maxVamm)), 10_001, 200);
    }
}

// ============================================================================
// 2. M-2: MAX_ACTIVE_MARKETS = 12 production-oracle gas benchmark +
//    deterministic two-pair Sepolia seed-wallet partition & preflight
// ============================================================================
contract R8_M2_MaxActiveMarketsAndSeedSplitTest is Issue1LedgerBase {
    CuOracle internal cu;
    Oracle internal quoteOracle;
    R8ChainlinkFeed internal usdcFeed;
    R8ChainlinkFeed internal seqFeed;
    bytes32[12] internal prodMarkets;
    bytes32[12] internal prodAssets;
    CuOracleAdapter[12] internal prodAdapters;

    function _deployProdMarkets() internal {
        vm.warp(1_760_000_000);
        vm.startPrank(admin);
        cu = new CuOracle(admin, 1);
        cu.setMarketRegistry(address(marketRegistry));
        quoteOracle = new Oracle();
        usdcFeed = new R8ChainlinkFeed(8, 1e8, vm.getBlockTimestamp());
        seqFeed = new R8ChainlinkFeed(0, 0, vm.getBlockTimestamp() - 2 hours);
        quoteOracle.setSequencerUptimeFeed(address(seqFeed));
        quoteOracle.setPriceFeed("USDC", address(usdcFeed));
        quoteOracle.setPriceStalePeriodForToken("USDC", 1 hours);
        vault.setOracle(address(quoteOracle));

        for (uint256 i = 0; i < 12; i++) {
            bytes32 asset = keccak256(abi.encode("PROD_ASSET", i));
            bytes32 mId = keccak256(abi.encode("PROD_MKT", i));
            prodAssets[i] = asset;
            prodMarkets[i] = mId;

            cu.registerAsset(asset);
            bytes32 nonce = keccak256(abi.encode("init", i));
            cu.commitPrice(asset, keccak256(abi.encodePacked(uint256(2_000e18), nonce)), vm.getBlockTimestamp());
            vm.warp(vm.getBlockTimestamp() + 2);
            cu.updatePrices(asset, 2_000e18, nonce);

            CuOracleAdapter ad = new CuOracleAdapter(address(cu), asset, 2 hours);
            prodAdapters[i] = ad;

            vAMM mv = vAMM(
                address(
                    new ERC1967Proxy(
                        address(new vAMM()),
                        abi.encodeCall(
                            vAMM.initialize,
                            (address(clearingHouse), address(ad), 2_000e18, 1_000e18, LIQUIDITY_INDEX, 0, 100, 1e18)
                        )
                    )
                )
            );
            mv.setRegistry(address(marketRegistry));
            marketRegistry.addMarket(
                IMarketRegistry.AddMarketConfig({
                    marketId: mId,
                    vamm: address(mv),
                    oracle: address(ad),
                    baseAsset: address(weth),
                    quoteToken: address(usdc),
                    baseUnit: 1e18,
                    feeBps: TRADE_FEE_BPS,
                    feeRouter: address(feeRouter),
                    insuranceFund: address(insuranceFund)
                })
            );
            clearingHouse.setRiskParams(mId, 1_000, 500, 200, 1_000e18, 0, 1e15);
            clearingHouse.setHoldingFeeRate(mId, 10);
        }
        vm.stopPrank();
    }

    function test_R8_M2_ProductionOracleGasAt12MarketsWellBelowArbitrum32MLimit() public {
        _deployProdMarkets();
        fundAndDeposit(alice, 50_000e18);

        // Open 12 markets on Alice (all production CuOracle + CuOracleAdapter + Chainlink Oracle)
        for (uint256 i = 0; i < 12; i++) {
            vm.prank(alice);
            clearingHouse.openPosition(prodMarkets[i], true, i == 0 ? 10e18 : 1e18, type(uint256).max, vm.getBlockTimestamp());
        }

        // 13th market reverts TooManyActiveMarkets
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.TooManyActiveMarkets.selector);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, type(uint256).max, vm.getBlockTimestamp());

        // Advance time so funding & holding fees accrue across all 12 markets, refresh Chainlink feed
        vm.warp(vm.getBlockTimestamp() + 20 minutes);
        usdcFeed.setAnswer(1e8, vm.getBlockTimestamp());

        uint256 snap = vm.snapshotState();

        // 1. Healthy closePosition with all 12 production oracles live
        uint256 g0 = gasleft();
        vm.prank(alice);
        clearingHouse.closePosition(prodMarkets[0], 1e18, 0, vm.getBlockTimestamp());
        uint256 closeGas = g0 - gasleft();
        console.log("R8 M-2 12-market prod closePosition gas:", closeGas);
        assertLt(closeGas, 22_000_000, "closePosition at 12 prod markets must stay well below 32M Arbitrum limit");

        // 2. closePosition with 1 sibling oracle stale (forces outage-path history probe)
        vm.revertToState(snap);
        vm.warp(vm.getBlockTimestamp() + 3 hours);
        usdcFeed.setAnswer(1e8, vm.getBlockTimestamp());
        // Refresh 11 of 12 assets; leave prodAssets[11] stale
        vm.startPrank(admin);
        for (uint256 i = 0; i < 11; i++) {
            bytes32 nonce = keccak256(abi.encode("ref", i));
            cu.commitPrice(prodAssets[i], keccak256(abi.encodePacked(uint256(2_000e18), nonce)), vm.getBlockTimestamp());
        }
        vm.warp(vm.getBlockTimestamp() + 2);
        for (uint256 i = 0; i < 11; i++) {
            bytes32 nonce = keccak256(abi.encode("ref", i));
            cu.updatePrices(prodAssets[i], 2_000e18, nonce);
        }
        vm.stopPrank();
        uint256 g1 = gasleft();
        vm.prank(alice);
        clearingHouse.closePosition(prodMarkets[0], 1e18, 0, vm.getBlockTimestamp());
        uint256 outageCloseGas = g1 - gasleft();
        console.log("R8 M-2 12-market prod closePosition (1 sibling down) gas:", outageCloseGas);
        assertLt(outageCloseGas, 22_000_000, "outage closePosition at 12 prod markets must stay well below 32M");

        // 3. liquidate at 12 production markets
        vm.revertToState(snap);
        // Push market 0 down so Alice is liquidatable after removing free collateral
        uint256 freeBal = vault.balanceOf(alice, address(usdc)) - 6_000e18;
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), freeBal);
        vm.startPrank(admin);
        bytes32 liqNonce = keccak256("liq-drop");
        cu.commitPrice(prodAssets[0], keccak256(abi.encodePacked(uint256(1_200e18), liqNonce)), vm.getBlockTimestamp());
        vm.warp(vm.getBlockTimestamp() + 2);
        cu.updatePrices(prodAssets[0], 1_200e18, liqNonce);
        vm.stopPrank();
        assertTrue(clearingHouse.isLiquidatable(alice, prodMarkets[0]), "Alice must be liquidatable");

        uint256 g2 = gasleft();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, prodMarkets[0], 10e18, 0);
        uint256 liqGas = g2 - gasleft();
        console.log("R8 M-2 12-market prod liquidate gas:", liqGas);
        assertLt(liqGas, 22_000_000, "liquidate at 12 prod markets must stay well below 32M");
    }

    function test_R8_M2_SepoliaSeedPartitionAndSlotCapacityPreflight() public {
        // CompleteSepoliaMarkets 19 markets + H100-PERP
        string[19] memory completeNames = [
            "A100-PERP",
            "AWS-H100-PERP",
            "AWS-H200-PERP",
            "AZURE-H100-PERP",
            "B200-PERP-V2",
            "COREWEAVE-H200-PERP",
            "GCP-H100-PERP",
            "GCP-H200-PERP",
            "H200-PERP-V2",
            "H100-HyperScalers-PERP",
            "H100-non-HyperScalers-PERP-V2",
            "ORACLE-H200-PERP",
            "T4-PERP",
            "H100-GPU-PERP",
            "ORACLE-H200-PERPETUAL",
            "AWS-H200-PERPETUAL",
            "COREWEAVE-H200-PERPETUAL",
            "GCP-H200-PERPETUAL",
            "AZURE-H200-PERPETUAL"
        ];
        uint256 pair1;
        uint256 pair2;
        for (uint256 i = 0; i < 19; i++) {
            bytes32 id = keccak256(bytes(completeNames[i]));
            if (SafeOiCaps.useSecondSeedPair(id)) pair2++;
            else pair1++;
        }
        assertEq(pair1, 9, "CompleteSepoliaMarkets Pair 1 has 9 markets (+H100-PERP = 10 <= 12)");
        assertEq(pair2, 10, "CompleteSepoliaMarkets Pair 2 has 10 markets (<= 12)");
        assertFalse(SafeOiCaps.useSecondSeedPair(keccak256("H100-PERP")), "H100-PERP stays on Pair 1");

        // Even the 23-market union (V1 + V2 + H100-PERP) stays <= 12 per wallet!
        string[4] memory v1AndH100 = ["B200-PERP", "H200-PERP", "H100-non-HyperScalers-PERP", "H100-PERP"];
        for (uint256 i = 0; i < 4; i++) {
            if (SafeOiCaps.useSecondSeedPair(keccak256(bytes(v1AndH100[i])))) pair2++;
            else pair1++;
        }
        assertLe(pair1, 12, "Union V1+V2+H100 Pair 1 <= 12");
        assertLe(pair2, 12, "Union V1+V2+H100 Pair 2 <= 12");

        // requireSeedSlotCapacity reverts cleanly when existing + new > 12, and passes on reruns (new == 0)
        _deployProdMarkets();
        fundAndDeposit(alice, 50_000e18);
        for (uint256 i = 0; i < 12; i++) {
            vm.prank(alice);
            clearingHouse.openPosition(prodMarkets[i], true, 1e18, type(uint256).max, vm.getBlockTimestamp());
        }
        R8SafeOiCapsHarness h = new R8SafeOiCapsHarness();
        bytes32[] memory rerunTargets = new bytes32[](1);
        rerunTargets[0] = prodMarkets[0];
        h.requireSeedSlotCapacity(clearingHouse, marketRegistry, alice, rerunTargets); // already active -> 0 new opens -> OK!

        bytes32[] memory overflowTargets = new bytes32[](1);
        overflowTargets[0] = ETH_PERP;
        vm.expectRevert(bytes("SafeOiCaps: seed wallet would exceed MAX_ACTIVE_MARKETS (12)"));
        h.requireSeedSlotCapacity(clearingHouse, marketRegistry, alice, overflowTargets);

        // Duplicate planned IDs are deduplicated (11 active + [ETH_PERP, ETH_PERP] == 12 -> OK!)
        vm.prank(alice);
        clearingHouse.closePosition(prodMarkets[11], 1e18, 0, vm.getBlockTimestamp());
        bytes32[] memory dupTargets = new bytes32[](2);
        dupTargets[0] = ETH_PERP;
        dupTargets[1] = ETH_PERP;
        h.requireSeedSlotCapacity(clearingHouse, marketRegistry, alice, dupTargets);

        // resolveSeedWallet preserves legacy Pair-1 position even on a Pair-2 market ID
        bytes32 pair2Mkt = keccak256("T4-PERP");
        assertTrue(SafeOiCaps.useSecondSeedPair(pair2Mkt));
        (, address resolvedFresh) = SafeOiCaps.resolveSeedWallet(clearingHouse, pair2Mkt, 1, alice, 2, bob);
        assertEq(resolvedFresh, bob, "fresh Pair-2 market routes to Pair-2 wallet");
        (, address resolvedExisting) = SafeOiCaps.resolveSeedWallet(clearingHouse, prodMarkets[0], 1, alice, 2, bob);
        assertEq(resolvedExisting, alice, "existing Pair-1 position keeps Pair-1 wallet");
    }
}

// ============================================================================
// 3. L-2: Partial liquidation during active wipe-out waives new protocol share,
//    allowing healthy multi-market traders to close (full & partial) on recovery
// ============================================================================
contract R8_L2_WipeoutPartialLiqExitTest is Issue1LedgerBase {
    bytes32 constant M2 = keccak256("BTC-PERP");
    MockOracle internal o2;
    vAMM internal v2;

    function _setupSecondMarket() internal {
        o2 = new MockOracle(INITIAL_ETH_PRICE, 18);
        vm.startPrank(admin);
        v2 = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (address(clearingHouse), address(o2), INITIAL_ETH_PRICE, INITIAL_BASE_RESERVE, LIQUIDITY_INDEX, 0, 100, 1e18)
                    )
                )
            )
        );
        v2.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: M2,
                vamm: address(v2),
                oracle: address(o2),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(M2, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE);
        clearingHouse.setLiquidationPriceBand(ETH_PERP, 100);
        clearingHouse.setLiquidationPriceBand(M2, 100);
        vm.stopPrank();
    }

    function test_R8_L2_TwoMarketPartialLiquidationDuringWipeoutAllowsFullAndPartialCloseOnRecovery() public {
        _setupSecondMarket();
        // Empty insurance fund so wipeout triggers cleanly
        uint256 insBal = usdc.balanceOf(address(insuranceFund));
        if (insBal > 0) {
            vm.prank(address(insuranceFund));
            usdc.transfer(address(0xdead), insBal);
        }

        fundAndDeposit(bob, 3_000e18);
        fundAndDeposit(alice, 8_000e18);

        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, type(uint256).max, vm.getBlockTimestamp());
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 20e18, type(uint256).max, vm.getBlockTimestamp());
        clearingHouse.openPosition(M2, true, 20e18, type(uint256).max, vm.getBlockTimestamp());
        vm.stopPrank();

        // Trigger quote-token wipe-out
        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);
        assertTrue(vault.wipedOut(address(usdc)), "vault must be wiped out");

        // Band-capped partial liquidation of Alice on BOTH markets during active wipe-out (100 bps band caps 20 ETH -> ~14.4 ETH)
        setOraclePrice(vamm.getMarkPrice());
        o2.setPrice(v2.getMarkPrice());
        uint256 keeperBefore = vault.balanceOf(liquidator, address(usdc));
        vm.startPrank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 20e18, 0);
        clearingHouse.liquidate(alice, M2, 20e18, 0);
        vm.stopPrank();

        int256 rem1 = clearingHouse.getPosition(alice, ETH_PERP).size;
        int256 rem2 = clearingHouse.getPosition(alice, M2).size;
        assertGt(rem1, 1e18, "M1 partially liquidated");
        assertLt(rem1, int256(20e18), "M1 size strictly reduced");
        assertGt(rem2, 1e18, "M2 partially liquidated");
        assertLt(rem2, int256(20e18), "M2 size strictly reduced");
        assertGt(vault.balanceOf(liquidator, address(usdc)), keeperBefore, "keeper still paid during wipeout");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "M1 owed must be 0 during wipeout");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, M2), 0, "M2 owed must be 0 during wipeout");

        // Prices recover strongly so Alice is healthy in both markets (advance 1 block past liquidation)
        vm.roll(block.number + 1);
        setOraclePrice(2_600e18);
        o2.setPrice(2_600e18);
        usdc.mint(alice, 50_000e18);
        vm.prank(alice);
        usdc.approve(address(clearingHouse), type(uint256).max);
        uint256 snap = vm.snapshotState();

        // 1. Partial close of ETH_PERP succeeds (previously reverted InsufficientQuoteCollateral!)
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, vm.getBlockTimestamp());
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, rem1 - int256(1e18), "partial close succeeded");

        // 2. Full close of both ETH_PERP and M2 succeeds (previously reverted PenaltyShareNotCovered!)
        vm.revertToState(snap);
        vm.startPrank(alice);
        clearingHouse.closePosition(ETH_PERP, uint128(uint256(rem1)), 0, vm.getBlockTimestamp());
        clearingHouse.closePosition(M2, uint128(uint256(rem2)), 0, vm.getBlockTimestamp());
        vm.stopPrank();
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "M1 full close succeeded");
        assertEq(clearingHouse.getPosition(alice, M2).size, 0, "M2 full close succeeded");
    }
}

// ============================================================================
// 4. L-3: CuOracle suspended renewal does not shift lastCommitTimestamp,
//    enforces minTimeInterval across maxCommitAge, dead pre-anchor commit is
//    replaceable, and post-lockout leftover recommit gets one fresh hold reset
// ============================================================================
contract R8_L3_CuOracleCommitSemanticsTest is Test {
    bytes32 constant A = keccak256("ETH");
    address p1 = makeAddr("p1");
    address p2 = makeAddr("p2");
    address anchor = makeAddr("anchor");
    CuOracle cu;

    function _h(uint256 p, bytes32 n) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(p, n));
    }

    function _setupCu(uint256 delay, uint256 minInt) internal {
        vm.warp(1_760_000_000);
        cu = new CuOracle(address(this), 1);
        cu.registerAsset(A);
        cu.grantRole(p1);
        cu.grantRole(p2);
        cu.commitPrice(A, _h(2_000e18, "init"), vm.getBlockTimestamp());
        vm.warp(vm.getBlockTimestamp() + 2);
        cu.updatePrices(A, 2_000e18, "init");
        cu.updateCommitRevealDelay(delay);
        if (minInt != 1) cu.updateMinTimeInterval(minInt);
    }

    function test_R8_L3_SuspendedSelfRenewalDoesNotDelayHonestCommitAndEnforcesCadenceAcrossExpiry() public {
        _setupCu(10, 60);
        // Trigger handover & suspend p1 via anchor
        cu.setAnchorPublisher(anchor);
        vm.prank(anchor);
        cu.acceptAnchorPublisher();
        cu.transferOwnership(makeAddr("ms"));
        vm.prank(anchor);
        cu.suspendPublisher(p1);

        // p1 starts a fresh commit at t0
        vm.warp(vm.getBlockTimestamp() + 61);
        uint256 t0 = vm.getBlockTimestamp();
        vm.prank(p1);
        cu.commitPrice(A, _h(2_010e18, "c0"), t0);
        assertEq(cu.lastCommitTimestamp(A), t0);
        uint256 hold = 2 * cu.minCommitRevealDelay() + 60;

        // Near the end of hold (t0 + hold - 1, >= minTimeInterval after t0), p1 self-renews:
        // must NOT advance slotTimestamps OR lastCommitTimestamp!
        vm.warp(t0 + hold - 1);
        vm.prank(p1);
        cu.commitPrice(A, _h(2_011e18, "c1"), vm.getBlockTimestamp());
        assertEq(cu.slotTimestamps(A), t0, "slotTimestamps must not advance");
        assertEq(cu.lastCommitTimestamp(A), t0, "lastCommitTimestamp must NOT advance on suspended self-renewal");

        // Immediately after hold expires (t0 + hold + 1), honest p2 commits without hitting MinTimeIntervalNotMet!
        vm.warp(t0 + hold + 1);
        vm.prank(p2);
        cu.commitPrice(A, _h(2_015e18, "honest"), vm.getBlockTimestamp());
        assertEq(cu.commitOwners(A), p2, "honest p2 takes slot immediately at hold expiry");
    }

    function test_R8_L3_SuspendedCadenceEnforcedAcrossMaxCommitAgeExpiry() public {
        _setupCu(10, 60);
        // maxCommitAge = 85 (> minTimeInterval = 60, > hold = 80) so p1 can self-renew at t0+65
        // leaving lastCommitTimestamp == t0, then warp past BOTH lastCommitTimestamp+60 AND slot+85
        // while still < commitTimestamps+60 -> specifically exercises the new individual commitTimestamps check!
        cu.updateMaxCommitAge(85);
        cu.setAnchorPublisher(anchor);
        vm.prank(anchor);
        cu.acceptAnchorPublisher();
        cu.transferOwnership(makeAddr("ms"));
        vm.prank(anchor);
        cu.suspendPublisher(p1);

        vm.warp(vm.getBlockTimestamp() + 61);
        uint256 t0 = vm.getBlockTimestamp();
        vm.prank(p1);
        cu.commitPrice(A, _h(2_010e18, "e0"), t0);

        // Self-renew at t0 + 65: lastCommitTimestamp stays t0, slotTimestamps stays t0, commitTimestamps becomes t0 + 65
        vm.warp(t0 + 65);
        vm.prank(p1);
        cu.commitPrice(A, _h(2_011e18, "e1"), t0 + 65);
        assertEq(cu.lastCommitTimestamp(A), t0, "shared lastCommitTimestamp stayed at t0");
        assertEq(cu.slotTimestamps(A), t0, "slotTimestamps stayed at t0");
        assertEq(cu.commitTimestamps(A), t0 + 65, "individual commitTimestamps advanced to t0+65");

        // At t0 + 90: BOTH shared cadence (t0+60) AND maxCommitAge (t0+85) have elapsed,
        // so ONLY the new individual commitTimestamps (t0+65+60 = t0+125) guard rejects!
        vm.warp(t0 + 90);
        assertLe(cu.lastCommitTimestamp(A) + cu.minTimeInterval(), vm.getBlockTimestamp(), "shared cadence passed");
        assertGt(vm.getBlockTimestamp(), cu.slotTimestamps(A) + cu.maxCommitAge(), "commit expired past maxCommitAge");
        assertGt(cu.commitTimestamps(A) + cu.minTimeInterval(), vm.getBlockTimestamp(), "individual cadence still active");
        vm.prank(p1);
        vm.expectRevert(CuOracle.MinTimeIntervalNotMet.selector);
        cu.commitPrice(A, _h(2_012e18, "e2"), vm.getBlockTimestamp());
    }

    function test_R8_L3_DeadPreAnchorCommitImmediatelyReplaceableAfterLockout() public {
        _setupCu(60, 1);
        cu.setAnchorPublisher(anchor);
        vm.prank(anchor);
        cu.acceptAnchorPublisher();
        cu.transferOwnership(makeAddr("ms"));

        // 1. p1 commits to the normal publisher slot at t1 (after initial anchor step cadence has elapsed)
        vm.warp(vm.getBlockTimestamp() + 601);
        uint256 t1 = vm.getBlockTimestamp();
        vm.prank(p1);
        cu.commitPrice(A, _h(2_010e18, "dead"), t1);

        // 2. Anchor commits & reveals on the separate anchor slot at t2 > t1 -> lastUpdatedAt = t2 > t1!
        vm.warp(t1 + 5);
        uint256 tAncCommit = vm.getBlockTimestamp();
        vm.prank(anchor);
        cu.commitPrice(A, _h(2_020e18, "anc"), tAncCommit);
        vm.warp(tAncCommit + 61);
        vm.prank(anchor);
        cu.updatePrices(A, 2_020e18, "anc");
        (, uint256 lastUpdatedAt) = cu.latestPrices(A);
        assertGt(lastUpdatedAt, cu.commitTimestamps(A), "p1 commit is now dead (pre-anchor)");

        // 3. Even immediately after anchor reveals (well before maxCommitAge = 1 hour), honest p2 replaces dead p1 commit!
        vm.warp(tAncCommit + 62);
        assertLt(vm.getBlockTimestamp() - t1, cu.maxCommitAge(), "still inside maxCommitAge");
        vm.prank(p2);
        cu.commitPrice(A, _h(2_025e18, "live2"), vm.getBlockTimestamp());
        assertEq(cu.commitOwners(A), p2, "p2 immediately replaced dead pre-anchor commit");
        vm.warp(vm.getBlockTimestamp() + 61);
        vm.prank(p2);
        cu.updatePrices(A, 2_025e18, "live2");
        (uint256 px2,) = cu.latestPrices(A);
        assertEq(px2, 2_025e18, "p2 revealed cleanly");
    }

    function test_R8_L3_PostLockoutLeftoverRecommitGetsFreshHoldReset() public {
        _setupCu(60, 1);
        cu.setAnchorPublisher(anchor);
        vm.prank(anchor);
        cu.acceptAnchorPublisher();
        cu.transferOwnership(makeAddr("ms"));
        vm.prank(anchor);
        cu.suspendPublisher(p1);

        // Anchor commits; at the exact reveal second, suspended p1 commits before anchor reveals (so commitTime == lastUpdatedAt,
        // meaning p1's commit stays `live` with slotTimestamps < tAncCommit + handoverPriceBound across the lockout!)
        vm.warp(vm.getBlockTimestamp() + 601);
        uint256 tAncCommit = vm.getBlockTimestamp();
        vm.prank(anchor);
        cu.commitPrice(A, _h(2_010e18, "anc"), tAncCommit);

        vm.warp(tAncCommit + 61);
        uint256 tPreLock = vm.getBlockTimestamp();
        vm.prank(p1);
        cu.commitPrice(A, _h(2_012e18, "lock"), tPreLock);
        assertEq(cu.slotTimestamps(A), tPreLock);

        vm.prank(anchor);
        cu.updatePrices(A, 2_010e18, "anc");
        assertTrue(cu.publisherSuspended(p1, A), "p1 locked out during anchor window");

        // Lockout ends; p1 recommits a fresh commit -> postLockoutReset anchors slotTimestamps to lockoutEnd
        // (NOT block.timestamp) and leaves lastCommitTimestamp unchanged at tPreLock!
        uint256 lockoutEnd = tAncCommit + cu.handoverPriceBound();
        uint256 tPost = lockoutEnd + 5;
        vm.warp(tPost);
        vm.prank(p1);
        cu.commitPrice(A, _h(2_015e18, "post"), tPost);
        assertEq(cu.slotTimestamps(A), lockoutEnd, "S3b: post-lockout recommit anchors slotTimestamps at lockoutEnd");
        assertEq(cu.lastCommitTimestamp(A), tPreLock, "S3b: post-lockout recommit does not advance lastCommitTimestamp");
        // Now p1 can reveal after delay without being sniped immediately!
        vm.warp(tPost + 61);
        vm.prank(p1);
        cu.updatePrices(A, 2_015e18, "post");
        (uint256 pxPost,) = cu.latestPrices(A);
        assertEq(pxPost, 2_015e18);
    }

    /// @notice Stage 4 R1 Claude regression: under README's guaranteed refresh parameters
    ///         (minTimeInterval=599, delay=300, maxAge=1800 -> handoverPriceBound=900),
    ///         a suspended publisher recommitting over a pre-lockout leftover at +999 CANNOT
    ///         push honest p2's reveal past +1800!
    function test_R8_L3_PostLockoutRecommitCannotStaleIndexUnderGuaranteedParams() public {
        _setupCu(300, 599);
        CuOracleAdapter ad = new CuOracleAdapter(address(cu), A, 1_800);
        R8MinMaxAgeRegistryStub regStub = new R8MinMaxAgeRegistryStub(1_800);
        cu.setMarketRegistry(address(regStub));
        assertEq(cu.handoverPriceBound(), 900, "handoverPriceBound == maxAge / 2 == 900");

        cu.setAnchorPublisher(anchor);
        vm.prank(anchor);
        cu.acceptAnchorPublisher();
        cu.transferOwnership(makeAddr("ms"));
        vm.prank(anchor);
        cu.suspendPublisher(p1);

        // +0: anchor commits
        vm.warp(vm.getBlockTimestamp() + 601);
        uint256 t0 = vm.getBlockTimestamp();
        vm.prank(anchor);
        cu.commitPrice(A, _h(2_010e18, "anc"), t0);

        // +400: suspended p1 commits; +401: anchor reveals & goes silent (lockout lasts until t0 + 900)
        vm.warp(t0 + 400);
        vm.prank(p1);
        cu.commitPrice(A, _h(2_012e18, "p1-leftover"), t0 + 400);
        vm.warp(t0 + 401);
        vm.prank(anchor);
        cu.updatePrices(A, 2_010e18, "anc");
        assertEq(ad.getPrice(), 2_010e18);

        // +999: p1 recommits over its leftover commit -> hold is anchored at lockoutEnd (t0+900),
        //       NOT t0+999, and lastCommitTimestamp stays at t0+400. With delay=300 and bound=900,
        //       _suspendedCommitHold() = min(2*300+60=660, 900-300=600) = 600, so hold ends at t0+1500.
        vm.warp(t0 + 999);
        vm.prank(p1);
        cu.commitPrice(A, _h(2_014e18, "p1-recommit"), t0 + 999);
        assertEq(cu.slotTimestamps(A), t0 + 900, "slotTimestamps anchored at lockoutEnd");
        assertEq(cu.lastCommitTimestamp(A), t0 + 400, "lastCommitTimestamp NOT advanced to t0+999");

        // +1500: honest p2 takes slot immediately when hold expires, reveals at +1800 -> index stays FRESH!
        vm.warp(t0 + 1_500);
        vm.prank(p2);
        cu.commitPrice(A, _h(2_015e18, "p2-fresh"), t0 + 1_500);
        vm.warp(t0 + 1_800);
        vm.prank(p2);
        cu.updatePrices(A, 2_015e18, "p2-fresh");
        assertEq(ad.getPrice(), 2_015e18, "index stayed fresh at +1800");
    }
}

// ============================================================================
// 5. L-4 Runbook Control: Reopening with old loser still open (hole < 0)
//    protects new depositors (cut == 0) when that old loser liquidates
// ============================================================================
contract R8_L4_NegativeCreditReopenControlTest is Issue1LedgerBase {
    using stdStorage for StdStorage;

    function test_R8_L4_ReopenWithOldLoserOpenPreservesNegativeCreditProtectionForNewDepositor() public {
        // Empty insurance fund so shortfalls reach Step 2.5 haircut credit
        uint256 insBal = usdc.balanceOf(address(insuranceFund));
        if (insBal > 0) {
            vm.prank(address(insuranceFund));
            usdc.transfer(address(0xdead), insBal);
        }

        address winner = makeAddr("winner");
        address oldLoser = makeAddr("oldLoser");
        address newDep = makeAddr("newDep");

        fundAndDeposit(winner, 5_000e18);
        fundAndDeposit(oldLoser, 2_000e18);
        fundAndDeposit(bob, 60_000e18);

        vm.prank(winner);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, type(uint256).max, vm.getBlockTimestamp());
        vm.prank(oldLoser);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0, vm.getBlockTimestamp());
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 60e18, type(uint256).max, vm.getBlockTimestamp());

        // Trigger wipeout with hole == 0, then winner closes and gets haircut -> creates negative credit (hole < 0)
        setOraclePrice(2_350e18);
        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);
        assertTrue(vault.wipedOut(address(usdc)));

        // Close winner (gets haircut because vault custody is drained to 0 -> generates negative credit in _wipeoutState)
        uint256 vBal = usdc.balanceOf(address(vault));
        vm.prank(address(vault));
        usdc.transfer(address(0xdead), vBal);
        stdstore.target(address(vault)).sig("accounted(address)").with_key(address(usdc)).checked_write(uint256(0));

        vm.prank(winner);
        clearingHouse.closePosition(ETH_PERP, 10e18, 0, vm.getBlockTimestamp());

        // Inspect raw _wipeoutState[usdc] upper 128 bits as int128 -> must be negative!
        bytes32 slot32 = keccak256(abi.encode(address(usdc), uint256(32)));
        int128 rawHole = int128(uint128(uint256(vm.load(address(clearingHouse), slot32)) >> 128));
        assertLt(rawHole, 0, "winner haircut created negative credit (hole < 0)");
        assertEq(clearingHouse.wipeoutHole(address(usdc)), 0, "view clamps negative credit to 0");

        // Reopen while oldLoser is still open, then newDep deposits 10,000 USDC
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        fundAndDeposit(newDep, 10_000e18);

        // Old loser liquidates -> Step 2.5 negative credit absorbs oldLoser's shortfall -> newDep cut == 0!
        vm.prank(liquidator);
        clearingHouse.liquidate(oldLoser, ETH_PERP, 10e18, type(uint256).max);
        assertEq(clearingHouse.getPosition(oldLoser, ETH_PERP).size, 0, "oldLoser fully liquidated");
        int128 rawHoleAfter = int128(uint128(uint256(vm.load(address(clearingHouse), slot32)) >> 128));
        assertGt(rawHoleAfter, rawHole, "negative haircut credit was consumed by oldLoser shortfall");
        assertEq(vault.balanceOf(newDep, address(usdc)), 10_000e18, "new depositor cut must be 0");
    }
}

// ============================================================================
// 6. I-2: Cancelled handover allows restart during 7-day cooldown, and if not
//    restarted deactivates anchor at handoverCooldownUntil until confirmed
// ============================================================================
contract R8_I2_CancelledHandoverAnchorTest is AuditFixesPart2Round33_30eTest {
    function test_R8_I2_CancelAllowsRestartDuringCooldownAndDeactivatesAnchorAfterExpiry() public {
        _nominateAndAccept(second);
        // Start handover, then cancel it (leaving old owner in control during 7-day cooldown)
        vm.prank(admin);
        cu.transferOwnership(ms);
        vm.prank(admin);
        cu.transferOwnership(address(0));

        assertTrue(cu.anchorInherited(), "cancel sets anchorInherited");
        uint256 cdUntil = cu.handoverCooldownUntil();
        assertGt(cdUntil, vm.getBlockTimestamp());

        uint256 snap = vm.snapshotState();

        // 1. Restart during 7-day cooldown MUST still succeed (cancel-and-restart preserved!)
        vm.prank(admin);
        cu.transferOwnership(ms);
        assertEq(cu.pendingOwner(), ms, "restart during cooldown succeeded");

        // 2. If NOT restarted, at cdUntil expiry anchor reverts OnlyAllowedRole until confirmAnchorPublisher!
        vm.revertToState(snap);
        vm.warp(cdUntil);
        vm.prank(second);
        vm.expectRevert(CuOracle.OnlyAllowedRole.selector);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(INITIAL_ETH_PRICE / 10, bytes32("x"))), cdUntil);

        // Starting a fresh transfer AFTER cooldown expiry is blocked until owner confirms or removes anchor
        vm.prank(admin);
        vm.expectRevert(CuOracle.AnchorPublisherRequired.selector);
        cu.transferOwnership(ms);

        // Owner confirms anchor -> anchor active again and transferOwnership succeeds
        vm.prank(admin);
        cu.confirmAnchorPublisher(second);
        assertFalse(cu.anchorInherited());
        vm.prank(admin);
        cu.transferOwnership(ms);
        assertEq(cu.pendingOwner(), ms);
    }
}

// ============================================================================
// 7. I-3: MultisigKeyCutover rerun skips manually-accepted unconfirmed CuOracle
//    and executeNominate confirms inherited anchor / skips handed-over oracles
// ============================================================================
contract R8_I3_CutoverScriptRerunAndNominateTest is CutoverFixture {
    function setUp() public override {
        super.setUp();
        _handAllToDeployer();
    }

    function test_R8_I3_ExecuteSkipsManuallyAcceptedUnconfirmedCuOracleAndNominateConfirms() public {
        CutoverBase.Config memory c = _config();
        MultisigKeyCutover cutover = new MultisigKeyCutover();

        // Simulate deployer rotating publisher & manually handing over cuOracle (accepted by oracleAdmin without confirming anchor)
        vm.startPrank(deployer);
        cuOracle.grantRole(c.oraclePublisher);
        cuOracle.revokeRole(c.oldOraclePublisher);
        cuOracle.setAnchorPublisher(c.anchorPublisher);
        vm.stopPrank();
        vm.prank(c.anchorPublisher);
        cuOracle.acceptAnchorPublisher();
        vm.prank(deployer);
        cuOracle.transferOwnership(c.oracleAdmin);
        vm.prank(c.oracleAdmin);
        cuOracle.acceptOwnership();
        assertTrue(cuOracle.anchorInherited(), "cuOracle accepted with inherited unconfirmed anchor");

        // 1. execute() MUST NOT abort on the already-accepted unconfirmed CuOracle; it finishes all remaining contracts
        _keep(cutover.execute(c));
        c = _config();
        assertEq(clearingHouse.pendingOwner(), c.mainAdmin, "remaining contracts still nominated");

        // Complete acceptance of all remaining contracts (leaving cuOracle's inherited anchor unconfirmed)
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
        cuOracle2.acceptOwnership();
        cuOracle2.confirmAnchorPublisher(c.anchorPublisher);
        multiOracle.acceptOwnership();
        updatableOracle.acceptOwnership();
        collateralOracle.acceptOwnership();
        vm.stopPrank();

        // 2. VerifyProtocolKeyState STILL rejects the unconfirmed anchor on cuOracle until oracleAdmin confirms it
        VerifyProtocolKeyState verifier = new VerifyProtocolKeyState();
        vm.expectRevert(bytes("CuOracle: inherited anchor publisher not confirmed"));
        verifier.execute(c);

        // 3. executeNominate skips already-handed-over cuOracle cleanly
        cutover.executeNominate(c);

        // 4. After cooldown, oracleAdmin confirms anchor; simulate fresh deployer-owned inherited anchor -> executeNominate confirms!
        vm.warp(cuOracle.handoverCooldownUntil());
        vm.prank(c.oracleAdmin);
        cuOracle.confirmAnchorPublisher(c.anchorPublisher);
        assertFalse(cuOracle.anchorInherited());

        // Hand cuOracle back to deployer (setting anchorInherited on deployer), wait cooldown, then executeNominate confirms!
        vm.prank(c.oracleAdmin);
        cuOracle.transferOwnership(deployer);
        vm.prank(deployer);
        cuOracle.acceptOwnership();
        assertTrue(cuOracle.anchorInherited(), "deployer now holds inherited anchor");
        vm.warp(cuOracle.handoverCooldownUntil());

        cutover.executeNominate(c);
        assertFalse(cuOracle.anchorInherited(), "executeNominate confirmed inherited anchor");
    }
}

// ============================================================================
// 8. I-10: vAMM._indexPrice bounded low-level staticcall survives empty
//    returndata on pauseMarket(true), pauseMarket(false), and setOracle
// ============================================================================
contract R8_I10_EmptyReturndataIndexRecoveryTest is Issue1LedgerBase {
    function test_R8_I10_EmptyReturndataIndexOraclePauseUnpauseAndReplaceSucceed() public {
        vm.warp(1_760_000_000);
        fundAndDeposit(alice, 50_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 5e18, type(uint256).max, vm.getBlockTimestamp());

        R8EmptyPriceOracle mutOracle = new R8EmptyPriceOracle(INITIAL_ETH_PRICE, address(marketRegistry));
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, address(mutOracle));

        // Index oracle mutates to return 0 bytes on getPrice() (revert-free ABI failure)
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        mutOracle.setReturnEmpty(true);

        // 1. pauseMarket(true) succeeds (exercises vAMM._indexPrice during funding sync)
        vm.prank(admin);
        marketRegistry.pauseMarket(ETH_PERP, true);
        assertTrue(marketRegistry.isPaused(ETH_PERP));

        // 2. pauseMarket(false) succeeds (exercises vAMM.pauseSwaps(false) -> _indexPrice) and preserves cached index
        uint256 cachedBefore = vamm.cachedIndexPrice();
        assertEq(cachedBefore, INITIAL_ETH_PRICE, "initial cached index price set");
        vm.prank(admin);
        marketRegistry.pauseMarket(ETH_PERP, false);
        assertFalse(marketRegistry.isPaused(ETH_PERP));
        assertEq(vamm.cachedIndexPrice(), cachedBefore, "empty-returndata unpause preserves cached index");

        // 3. setOracle replacement succeeds cleanly
        address goodOracle = address(new MockOracle(INITIAL_ETH_PRICE, 18));
        vm.prank(admin);
        marketRegistry.setOracle(ETH_PERP, goodOracle);
        assertEq(marketRegistry.getMarket(ETH_PERP).oracle, goodOracle);
    }
}
