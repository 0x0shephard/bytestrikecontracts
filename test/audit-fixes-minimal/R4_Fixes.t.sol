// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {BaseTest} from "../BaseTest.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../../src/ClearingHouseLogic.sol";
import {ClearingHouseLogicBase} from "../../src/ClearingHouseLogicBase.sol";
import {ClearingHouseFunding} from "../../src/ClearingHouseFunding.sol";
import {ClearingHouseLiquidation} from "../../src/ClearingHouseLiquidation.sol";
import {ClearingHouseViews} from "../../src/ClearingHouseViews.sol";
import {CollateralVault} from "../../src/CollateralVault.sol";
import {MarketRegistry} from "../../src/MarketRegistry.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {vAMM} from "../../src/vAMM.sol";
import {Oracle} from "../../src/Oracle/Oracle.sol";
import {CuOracle} from "../../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../../src/Oracle/CuOracleAdapter.sol";
import {MultiAssetOracle} from "../../src/Oracle/MultiAssetOracle.sol";
import {UpdatableETHOracle} from "../../src/Oracle/UpdatableETHOracle.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {IFeeRouter} from "../../src/Interfaces/IFeeRouter.sol";
import {AdminHandoverRules} from "../../src/Libraries/AdminHandoverRules.sol";
import {BudgetedTransfer} from "../../src/Libraries/BudgetedTransfer.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {PostDeploymentSetup} from "../../script/PostDeploymentSetup.s.sol";
import {SeedAndUnpauseH100} from "../../script/SeedAndUnpauseH100.s.sol";
import {SeedMoreMarkets} from "../../script/SeedMoreMarkets.s.sol";
import {SeedB200ProviderMarkets} from "../../script/DeployB200ProviderMarkets.s.sol";
import {FundingKeeper} from "../../script/FundingKeeper.s.sol";
import {MultisigKeyCutover} from "../../script/MultisigKeyCutover.s.sol";

/// @dev Realistic Arbitrum One ACL-restricted Chainlink aggregator mock:
///      - `minAnswer()` and `maxAnswer()` are unrestricted public views.
///      - `latestRoundData()` reverts `"No access"` (matching AccessControlledOffchainAggregator ACL).
///      - `getRoundData()` is only served through the proxy (`msg.sender == proxy`).
contract R4ArbitrumPhaseAgg {
    struct RoundData {
        int256 answer;
        uint256 startedAt;
        uint256 updatedAt;
        uint80 answeredIn;
        bool revertRead;
    }

    address public immutable proxy;
    int192 public immutable minAnswer;
    int192 public immutable maxAnswer;
    bool public revertBounds;

    mapping(uint64 => RoundData) internal _rounds;
    uint64 public latestAggRound;

    constructor(address proxy_, int192 minA_, int192 maxA_) {
        proxy = proxy_;
        minAnswer = minA_;
        maxAnswer = maxA_;
    }

    function setRevertBounds(bool v) external {
        revertBounds = v;
    }

    function push(int256 answer, uint256 updatedAt) external returns (uint64 id) {
        id = ++latestAggRound;
        _rounds[id] = RoundData(answer, updatedAt, updatedAt, id, false);
    }

    function pushAt(uint64 id, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredIn) external {
        if (id > latestAggRound) latestAggRound = id;
        _rounds[id] = RoundData(answer, startedAt, updatedAt, answeredIn, false);
    }

    function setRevertRound(uint64 id, bool v) external {
        _rounds[id].revertRead = v;
    }

    function latestRoundData() external pure returns (uint80, int256, uint256, uint256, uint80) {
        revert("No access");
    }

    function getRoundDataFromProxy(uint64 aggId)
        external
        view
        returns (uint64, int256, uint256, uint256, uint80)
    {
        require(msg.sender == proxy, "No access");
        // Mirrors Arbitrum One OCR1 revert at 2^33 and zero-return for latest+1
        if (aggId >= (uint64(1) << 33)) revert("No data present");
        RoundData memory r = _rounds[aggId];
        if (r.revertRead) revert("No data present");
        return (aggId, r.answer, r.startedAt, r.updatedAt, r.answeredIn);
    }
}

/// @dev Realistic Arbitrum One EACAggregatorProxy mock exposing `phaseAggregators(uint16)` and
///      `aggregator()`, routing `latestRoundData()` and `getRoundData()` strictly through the proxy.
contract R4ArbitrumPhaseProxy {
    mapping(uint16 => address) public phaseAggregators;
    uint16 public currentPhase;

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function aggregator() external view returns (address) {
        return phaseAggregators[currentPhase];
    }

    function addPhase(uint16 phase, int192 minA, int192 maxA) external returns (R4ArbitrumPhaseAgg agg) {
        agg = new R4ArbitrumPhaseAgg(address(this), minA, maxA);
        phaseAggregators[phase] = address(agg);
    }

    function activatePhase(uint16 phase) external {
        currentPhase = phase;
    }

    function pushOn(uint16 phase, int256 answer, uint256 updatedAt) external returns (uint80 proxyId) {
        uint64 aggId = R4ArbitrumPhaseAgg(phaseAggregators[phase]).push(answer, updatedAt);
        proxyId = (uint80(phase) << 64) | uint80(aggId);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        R4ArbitrumPhaseAgg agg = R4ArbitrumPhaseAgg(phaseAggregators[currentPhase]);
        uint64 id = agg.latestAggRound();
        (, int256 ans, uint256 st, uint256 up, uint80 ansIn) = agg.getRoundDataFromProxy(id);
        uint80 pid = (uint80(currentPhase) << 64) | uint80(id);
        uint80 pans = (uint80(currentPhase) << 64) | uint80(uint64(ansIn));
        return (pid, ans, st, up, pans);
    }

    function getRoundData(uint80 roundId) external view returns (uint80, int256, uint256, uint256, uint80) {
        uint16 ph = uint16(roundId >> 64);
        address aggAddr = phaseAggregators[ph];
        if (aggAddr == address(0)) return (roundId, 0, 0, 0, 0);
        uint64 aggId = uint64(roundId);
        (, int256 ans, uint256 st, uint256 up, uint80 ansIn) =
            R4ArbitrumPhaseAgg(aggAddr).getRoundDataFromProxy(aggId);
        uint80 pans = ansIn == 0 ? 0 : ((uint80(ph) << 64) | uint80(uint64(ansIn)));
        return (roundId, ans, st, up, pans);
    }
}

/// @dev Phased uptime feed mock to verify conservative round-1 stop and persistent cursor across stretches.
contract R4PhasedUptimeProxy {
    struct U {
        int256 status;
        uint256 startedAt;
    }

    uint16 public phase = 1;
    uint64 public latestAgg;
    mapping(uint80 => U) internal _rounds;

    function push(int256 status, uint256 startedAt) external returns (uint80 id) {
        latestAgg++;
        id = (uint80(phase) << 64) | uint80(latestAgg);
        _rounds[id] = U(status, startedAt);
    }

    function setRoundStartedAt(uint80 id, uint256 startedAt) external {
        _rounds[id].startedAt = startedAt;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        uint80 id = (uint80(phase) << 64) | uint80(latestAgg);
        U memory u = _rounds[id];
        return (id, u.status, u.startedAt, u.startedAt, id);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        U memory u = _rounds[id];
        return (id, u.status, u.startedAt, u.startedAt, id);
    }
}

/// @dev Recipient-fee token (deducts `fee` from delivered amount) to verify R4-L-8 catches recipient fees too.
contract R4RecipientFeeToken is MockERC20 {
    uint256 public immutable flatFee;

    constructor(uint256 flatFee_) MockERC20("RecipientFee", "RFT", 6) {
        flatFee = flatFee_;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0) && flatFee != 0 && value > flatFee) {
            super._update(from, address(0), flatFee);
            super._update(from, to, value - flatFee);
            return;
        }
        super._update(from, to, value);
    }
}

/// @dev Sender-surcharge token (burns `surcharge` from sender on top of `value`) for FeeRouter R4-I-6..8 tests.
contract R4FlatSurchargeERC20 is MockERC20 {
    uint256 public immutable flatSurcharge;

    constructor(uint256 s_) MockERC20("FlatSurcharge", "FSU", 6) {
        flatSurcharge = s_;
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (from != address(0) && to != address(0) && flatSurcharge != 0 && value != 0) {
            super._update(from, address(0), flatSurcharge);
        }
    }
}

/// @dev Arbitrary non-funding contract lacking `viewsModule()` and `fundingModuleV4()` (R4-L-21).
contract R4DummyModule {}

/// @dev Local mock publisher exposing `maxPriceMoveBps()` within the 5%/2% L-4 step bound (194 bps).
contract R4BoundedStepOracle is MockOracle {
    uint256 public maxPriceMoveBps;

    constructor(uint256 initialPrice, uint8 decimals_, uint256 stepBps) MockOracle(initialPrice, decimals_) {
        maxPriceMoveBps = stepBps;
    }
}

/// @dev Harness exposing PostDeploymentSetup._setupMarket for R4-S-6 verification.
contract R4PostDeploymentHarness is PostDeploymentSetup {
    function setupMarketPublic(
        MarketRegistry registry,
        ClearingHouse ch,
        address vammProxy,
        address indexOracle,
        address feeRouterAddr,
        address insuranceFundAddr,
        address wethAddr,
        address usdcAddr
    ) external {
        _setupMarket(registry, ch, vammProxy, indexOracle, feeRouterAddr, insuranceFundAddr, wethAddr, usdcAddr);
    }
}

/// @dev Harness exposing SeedAndUnpauseH100 helpers for R4-S-9 & R5-S-1 verification.
contract R4SeedAndUnpauseHarness is SeedAndUnpauseH100 {
    function alreadyFreshAtTargetPublic(address h100Adapter) external view returns (bool) {
        return _alreadyFreshAtTarget(h100Adapter);
    }

    function requireAllowlistGuardPublic(bool allowlistWasEnforced, bool keepAllowlist) external pure {
        _requireAllowlistGuard(allowlistWasEnforced, keepAllowlist);
    }
}

/// @dev Harness exposing SeedMoreMarkets._parseBatchMarket directly (R5-S-5).
contract R5SeedMoreMarketsHarness is SeedMoreMarkets {
    function parseBatchMarketPublic(string memory batchJson, uint256 index)
        external
        pure
        returns (address, address, uint256, uint256, uint256, uint256)
    {
        return _parseBatchMarket(batchJson, index);
    }
}

/// @dev Harness exposing SeedB200ProviderMarkets._parseB200Market directly (R5-S-5).
contract R5SeedB200Harness is SeedB200ProviderMarkets {
    function parseB200MarketPublic(string memory b200Json, uint256 index)
        external
        pure
        returns (address, address)
    {
        return _parseB200Market(b200Json, index);
    }
}

/// @dev Harness exposing MultisigKeyCutover._requireCuOracleMaxAge directly (R5-L-7).
contract R5CutoverMaxAgeHarness is MultisigKeyCutover {
    function requireCuOracleMaxAgePublic(address cuOracle, address registry) external view {
        _requireCuOracleMaxAge(cuOracle, registry);
    }
}

/// @dev Minimal stub vAMM lacking funding-epoch & OI getters (L-3 regression fixture).
contract R6StubVamm {
    address public registry;
    address public clearinghouse;
    address public oracle;

    constructor(address r, address c, address o) {
        registry = r;
        clearinghouse = c;
        oracle = o;
    }

    function getMarkPrice() external pure returns (uint256) {
        return 2_000e18;
    }
}

/// @dev Control stub vAMM implementing all 8 funding-epoch & OI getters probed by MarketRegistry.addMarket (L-3).
contract R6FullStubVamm is R6StubVamm {
    constructor(address r, address c, address o) R6StubVamm(r, c, o) {}

    function cumulativeLongPayPerUnitX18() external pure returns (uint256) { return 0; }
    function cumulativeShortPayPerUnitX18() external pure returns (uint256) { return 0; }
    function cumulativeLongReceivePerUnitX18() external pure returns (uint256) { return 0; }
    function cumulativeShortReceivePerUnitX18() external pure returns (uint256) { return 0; }
    function cumulativeLongSurplusPerUnitX18() external pure returns (uint256) { return 0; }
    function cumulativeShortSurplusPerUnitX18() external pure returns (uint256) { return 0; }
    function totalLongOI() external pure returns (uint256) { return 0; }
    function totalShortOI() external pure returns (uint256) { return 0; }
}

/// @title R4_FixesTest
/// @notice Permanent regression suite for Round 4, Round 5 & Final Fresh-Audit fixes:
///         R4-M-1, R4-L-2/4/8/10..17/19/21, R4-I-2..10/18, R4-S-2/6/9,
///         R5-L-7/8/9, R5-S-1/5/6, and Final Audit L-3/L-4/L-5/I-2/I-4.
///         (R4-L-1 & R4-L-18 are covered in R3/Round33 tests.)
contract R4_FixesTest is BaseTest {
    using stdStorage for StdStorage;
    bytes32 internal constant MKT_A = keccak256("R4-MKT-A");
    bytes32 internal constant MKT_B = keccak256("R4-MKT-B");
    bytes32 internal constant CU_ASSET = keccak256("R4-CU-H100");

    function _signedHole(address q) internal view returns (int128) {
        bytes32 slot = keccak256(abi.encode(q, uint256(32)));
        uint256 raw = uint256(vm.load(address(clearingHouse), slot));
        return int128(uint128(raw >> 128));
    }

    function _setSignedHole(address q, uint128 epoch, int128 hole) internal {
        bytes32 slot = keccak256(abi.encode(q, uint256(32)));
        uint256 packed = uint256(epoch) | (uint256(uint128(hole)) << 128);
        vm.store(address(clearingHouse), slot, bytes32(packed));
    }

    function _deployIsolatedMarket(bytes32 mktId, InsuranceFund fund, FeeRouter router)
        internal
        returns (MockOracle mo, vAMM mv)
    {
        vm.startPrank(admin);
        mo = new MockOracle(INITIAL_ETH_PRICE, 18);
        mo.setMarketRegistry(address(marketRegistry));
        mv = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (
                            address(clearingHouse),
                            address(mo),
                            INITIAL_ETH_PRICE,
                            INITIAL_BASE_RESERVE,
                            LIQUIDITY_INDEX,
                            0,
                            FUNDING_MAX_BPS_PER_HOUR,
                            FUNDING_K
                        )
                    )
                )
            )
        );
        mv.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: mktId,
                vamm: address(mv),
                oracle: address(mo),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(router),
                insuranceFund: address(fund)
            })
        );
        clearingHouse.setRiskParams(mktId, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 0);
        vm.stopPrank();
    }

    // =========================================================================
    // R4-M-1 + R4-I-18: InsuranceFund & FundingSurplus ALWAYS pay BEFORE
    //                   Step 2.5 HaircutCreditUsed; ShortfallCovered sums match
    // =========================================================================

    function test_R4_M1_And_I18_InsuranceFundPaysBeforeHaircutCreditAndEmitsCompanionEvent() public {
        // Deploy a second market with its OWN funded InsuranceFund on the same quote token (USDC)
        vm.startPrank(admin);
        InsuranceFund fundB = new InsuranceFund(address(usdc), address(clearingHouse));
        FeeRouter routerB = new FeeRouter(address(usdc), address(fundB), treasury, address(clearingHouse), 5_000, 5_000);
        fundB.setFeeRouter(address(routerB), true);
        fundB.setAuthorized(address(clearingHouse), true);
        vm.stopPrank();

        (MockOracle moB,) = _deployIsolatedMarket(MKT_B, fundB, routerB);

        // Drain Market A's insurance fund; fund Market B's insurance fund with 50,000 USDC
        uint256 balA = insuranceFund.balance();
        if (balA > 0) {
            vm.prank(address(clearingHouse));
            insuranceFund.payout(treasury, balA);
        }
        usdc.mint(admin, 50_000 * USDC_UNIT);
        vm.startPrank(admin);
        usdc.approve(address(fundB), 50_000 * USDC_UNIT);
        fundB.donate(50_000 * USDC_UNIT);
        vm.stopPrank();

        // Setup: Alice & Bob open on MKT_B; wipe out vault with a pre-existing negative haircut credit (hole < 0)
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        fundAndDeposit(bob, 5_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(MKT_B, true, 10e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(MKT_B, false, 10e18, 0, block.timestamp);

        // Simulate wiped vault + prior winner haircut credit of -20,000 USDC
        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);
        _setSignedHole(address(usdc), 1, -int128(uint128(20_000 * USDC_UNIT)));

        // Move index against Alice so liquidating Alice produces a trade-loss shortfall on MKT_B
        moB.setPrice(1_500e18);
        uint256 fundBBefore = fundB.balance();
        int128 holeBefore = _signedHole(address(usdc));

        vm.recordLogs();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MKT_B, 10e18, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // R4-M-1: fundB paid the ENTIRE shortfall BEFORE touching haircut credit!
        uint256 paidByFundB = fundBBefore - fundB.balance();
        assertGt(paidByFundB, 0, "R4-M-1: funded InsuranceFund paid shortfall first");
        assertEq(_signedHole(address(usdc)), holeBefore, "R4-M-1: haircut credit untouched while fundB covered shortfall");

        // Now drain fundB and trigger a second shortfall to verify Step 2.5 HaircutCreditUsed fires cleanly
        uint256 remB = fundB.balance();
        vm.prank(address(clearingHouse));
        fundB.payout(treasury, remB);

        // Re-open / create new losing short on Bob: push mark up with a whale so Bob realizes a real trade-loss shortfall!
        moB.setPrice(3_500e18);
        address whale = makeAddr("m1Whale");
        usdc.mint(address(vault), 200_000 * USDC_UNIT);
        vm.startPrank(address(clearingHouse));
        vault.recordIn(address(usdc), 200_000 * USDC_UNIT);
        vault.settlePnL(whale, address(usdc), int256(200_000 * USDC_UNIT));
        vm.stopPrank();
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(whale);
        clearingHouse.openPosition(MKT_B, true, 300e18, 0, block.timestamp);
        moB.setPrice(3_970e18); // match post-whale mark so liquidation fills inside band
        vm.roll(vm.getBlockNumber() + 1);
        vm.recordLogs();
        vm.prank(liquidator);
        clearingHouse.liquidate(bob, MKT_B, 10e18, 0);
        logs = vm.getRecordedLogs();

        uint256 creditEmitted;
        bool sawShortfall;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(clearingHouse) && logs[i].topics[0] == IClearingHouse.HaircutCreditUsed.selector) {
                creditEmitted += abi.decode(logs[i].data, (uint256));
            }
            if (logs[i].emitter == address(clearingHouse) && logs[i].topics[0] == IClearingHouse.ShortfallCovered.selector) {
                (uint256 sh, uint256 fi, uint256 fs, uint256 soc, uint256 unc,) =
                    abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256, bool));
                assertEq(sh, fi + fs + soc + unc, "R4-I-18: ShortfallCovered sum equation holds");
                assertGe(soc, creditEmitted, "R4-I-18: creditUsed folded into socialized");
                sawShortfall = true;
            }
        }
        assertTrue(sawShortfall, "ShortfallCovered emitted");
        assertGt(creditEmitted, 0, "Step 2.5 HaircutCreditUsed emitted once fundB empty");
        assertGt(_signedHole(address(usdc)), holeBefore, "hole moved toward 0 by creditUsed");
    }

    // =========================================================================
    // R4-L-2: Funding-debt (toPot) shortfall snapshots pre-draw _excess so
    //         fromInsurance is NEVER double-counted as haircut credit backing
    // =========================================================================

    function test_R4_L2_ToPotShortfallDoesNotDoubleCountPartialInsuranceDraw() public {
        // Setup Alice long & Bob short on ETH_PERP
        fundAndDeposit(alice, 2_000 * USDC_UNIT);
        fundAndDeposit(bob, 2_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 5e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 5e18, 0, block.timestamp);

        // Push mark above index so longs pay funding, warp 1h, accrue funding
        fundAndDeposit(treasury, 50_000 * USDC_UNIT);
        vm.prank(treasury);
        clearingHouse.openPosition(ETH_PERP, true, 50e18, 0, block.timestamp);
        vm.warp(block.timestamp + 1 hours);
        clearingHouse.settleFunding(ETH_PERP, alice);

        // Drain insuranceFund AFTER opening positions so it holds exactly 100 USDC (partial coverage)
        uint256 bal = insuranceFund.balance();
        if (bal > 100 * USDC_UNIT) {
            vm.prank(address(clearingHouse));
            insuranceFund.payout(treasury, bal - 100 * USDC_UNIT);
        }
        assertEq(insuranceFund.balance(), 100 * USDC_UNIT, "insuranceFund at exact 100 USDC");

        // Wipe out vault, drain excess so vault holds 0 unowned tokens, set large negative hole (-5,000 USDC)
        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);
        // Set vault raw tokens equal to current claims (0 unowned excess!)
        uint256 claims = vault.totalBalances(address(usdc)) + clearingHouse.fundingPot(ETH_PERP)
            + clearingHouse.fundingSurplus(ETH_PERP);
        uint256 held = usdc.balanceOf(address(vault));
        if (held > claims) {
            vm.prank(address(vault));
            usdc.transfer(treasury, held - claims);
        }
        // Sync accounted to match held
        stdstore.target(address(vault)).sig("accounted(address)").with_key(address(usdc)).checked_write(claims);
        _setSignedHole(address(usdc), 1, -int128(uint128(5_000 * USDC_UNIT)));

        // Inject 500 USDC of fundingDebt on Alice (unpaid -> toPot shortfall > 100 USDC insurance)
        // Mapping `positions` is at ClearingHouse storage slot 3; `fundingDebt` is struct offset +6.
        bytes32 posSlot = keccak256(abi.encode(ETH_PERP, keccak256(abi.encode(alice, uint256(3)))));
        vm.store(address(clearingHouse), bytes32(uint256(posSlot) + 6), bytes32(uint256(500e18)));
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, 500e18, "fundingDebt injected");

        // Make Alice liquidatable by moving index
        uint256 surplusBefore = clearingHouse.fundingSurplus(ETH_PERP);
        oracle.setPrice(1_500e18);
        vm.roll(vm.getBlockNumber() + 1);
        vm.recordLogs();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 5e18, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bool sawToPot;
        uint256 pendingCredit;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(clearingHouse)) continue;
            if (logs[i].topics[0] == IClearingHouse.HaircutCreditUsed.selector) {
                pendingCredit += abi.decode(logs[i].data, (uint256));
            } else if (logs[i].topics[0] == IClearingHouse.ShortfallCovered.selector) {
                (uint256 units, uint256 fi, uint256 fs, uint256 soc, uint256 unc, bool toPot) =
                    abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256, bool));
                if (toPot) {
                    sawToPot = true;
                    assertEq(units, 500 * USDC_UNIT, "R4-L-2: exact 500 USDC toPot shortfall");
                    assertEq(fi, 100 * USDC_UNIT, "R4-L-2: partial 100 USDC insurance draw");
                    assertEq(fs, surplusBefore, "R4-L-2: drew existing funding surplus");
                    assertEq(pendingCredit, 0, "R4-L-2: zero haircut credit when pre-draw excess == 0");
                    assertEq(soc, 0, "R4-L-2: zero socialized (no depositors, no unbacked credit)");
                    assertEq(
                        unc,
                        500 * USDC_UNIT - 100 * USDC_UNIT - surplusBefore,
                        "R4-L-2: remainder uncovered instead of inflating pot"
                    );
                }
                pendingCredit = 0;
            }
        }
        assertTrue(sawToPot, "R4-L-2: toPot ShortfallCovered must have executed");

        // Hard solvency invariant: vault raw balance MUST cover ALL balances + fundingPot + fundingSurplus
        uint256 finalClaims = vault.totalBalances(address(usdc)) + clearingHouse.fundingPot(ETH_PERP)
            + clearingHouse.fundingSurplus(ETH_PERP);
        assertGe(
            usdc.balanceOf(address(vault)),
            finalClaims,
            "R4-L-2: fundingPot never inflated by unbacked haircut credit"
        );
    }

    function test_R4_L2_ToPotShortfallUsesUnownedExcessBeforeDepositors() public {
        // Alice opens long 5 ETH, Bob opens short 5 ETH, healthy depositor treasury holds 10,000 USDC
        fundAndDeposit(alice, 2_000 * USDC_UNIT);
        fundAndDeposit(bob, 2_000 * USDC_UNIT);
        fundAndDeposit(treasury, 10_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 5e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 5e18, 0, block.timestamp);

        // Drain insuranceFund to 0 AFTER trade fees so Step 2.5 is tested directly against live depositors
        uint256 bal = insuranceFund.balance();
        if (bal > 0) {
            vm.prank(address(clearingHouse));
            insuranceFund.payout(treasury, bal);
        }

        // Zero Alice's vault balance (making her bankrupt on fundingDebt) while treasury stays live & unpaused
        uint256 aliceBal = vault.balanceOf(alice, address(usdc));
        vm.prank(address(clearingHouse));
        vault.settlePnL(alice, address(usdc), -int256(aliceBal));
        assertEq(vault.balanceOf(alice, address(usdc)), 0, "alice bankrupt");

        // Give vault real unowned excess of 600 USDC (> 500 USDC fundingDebt) and negative hole (-5,000 USDC)
        uint256 claimsNow = vault.totalBalances(address(usdc)) + clearingHouse.fundingPot(ETH_PERP)
            + clearingHouse.fundingSurplus(ETH_PERP);
        uint256 targetHeld = claimsNow + 600 * USDC_UNIT;
        uint256 curHeld = usdc.balanceOf(address(vault));
        if (curHeld < targetHeld) {
            usdc.mint(address(vault), targetHeld - curHeld);
        } else if (curHeld > targetHeld) {
            vm.prank(address(vault));
            usdc.transfer(treasury, curHeld - targetHeld);
        }
        stdstore.target(address(vault)).sig("accounted(address)").with_key(address(usdc)).checked_write(targetHeld);
        _setSignedHole(address(usdc), 1, -int128(uint128(5_000 * USDC_UNIT)));

        uint256 depositorBefore = vault.balanceOf(treasury, address(usdc));
        assertEq(depositorBefore, 10_000 * USDC_UNIT, "healthy depositor funded");

        // Inject 500 USDC fundingDebt on bankrupt Alice (her vault balance is 0)
        bytes32 posSlot = keccak256(abi.encode(ETH_PERP, keccak256(abi.encode(alice, uint256(3)))));
        vm.store(address(clearingHouse), bytes32(uint256(posSlot) + 6), bytes32(uint256(500e18)));
        int128 holeBefore = _signedHole(address(usdc));

        vm.roll(vm.getBlockNumber() + 1);
        vm.recordLogs();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 5e18, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bool sawToPot;
        uint256 pendingCredit;
        uint256 toPotCredit;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(clearingHouse)) continue;
            if (logs[i].topics[0] == IClearingHouse.HaircutCreditUsed.selector) {
                pendingCredit += abi.decode(logs[i].data, (uint256));
            } else if (logs[i].topics[0] == IClearingHouse.ShortfallCovered.selector) {
                (uint256 units, uint256 fi,, uint256 soc, uint256 unc, bool toPot) =
                    abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256, bool));
                if (toPot) {
                    sawToPot = true;
                    toPotCredit = pendingCredit;
                    assertEq(units, 500 * USDC_UNIT, "500 USDC toPot shortfall");
                    assertEq(fi, 0, "empty insurance fund");
                    assertEq(pendingCredit, 500 * USDC_UNIT, "Step 2.5 used 500 USDC unowned excess credit");
                    assertEq(soc, 500 * USDC_UNIT, "credit folded into socialized");
                    assertEq(unc, 0, "fully covered");
                }
                pendingCredit = 0;
            }
        }
        assertTrue(sawToPot, "toPot ShortfallCovered fired");
        assertEq(toPotCredit, 500 * USDC_UNIT, "toPot covered by unowned excess");
        assertGe(_signedHole(address(usdc)), holeBefore + int128(uint128(500 * USDC_UNIT)), "hole rose by >= 500 USDC");
        assertEq(
            vault.balanceOf(treasury, address(usdc)),
            depositorBefore,
            "R4-L-2: healthy depositor completely uncut when unowned excess covers toPot shortfall"
        );
    }

    // =========================================================================
    // R4-L-4: Flip during wipe-out enforces amountLimit inclusive of ProfitHaircut
    // =========================================================================

    function test_R4_L4_FlipDuringWipeoutEnforcesAmountLimitWithHaircut() public {
        // Alice opens long 10 ETH, Bob pumps mark so Alice is in profit
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        fundAndDeposit(bob, 100_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        oracle.setPrice(2_400e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 100e18, 0, block.timestamp);

        // Wipe out vault with 0 unowned excess so Alice's profit receives a 100% ProfitHaircut
        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);
        uint256 held = usdc.balanceOf(address(vault));
        if (held > 0) {
            vm.prank(address(vault));
            usdc.transfer(treasury, held);
        }
        stdstore.target(address(vault)).sig("accounted(address)").with_key(address(usdc)).checked_write(uint256(0));

        // Mint Alice collateral for the flip's new short leg? Actually during wipeout deposits are paused,
        // so use a small positive vault balance (re-credit Alice post-wipeout) while keeping 0 excess:
        usdc.mint(address(vault), 2_000 * USDC_UNIT);
        vm.startPrank(address(clearingHouse));
        vault.recordIn(address(usdc), 2_000 * USDC_UNIT);
        vault.settlePnL(alice, address(usdc), int256(2_000 * USDC_UNIT));
        vm.stopPrank();

        // Alice flips from +10 ETH long to -1 ETH short (size = 11e18, isLong = false) with a tight minQuoteOut
        // that would pass pre-haircut quoteDelta - fee, but FAILS once ProfitHaircut is added to effFee!
        uint256 mark = vamm.getMarkPrice();
        // ~11 ETH * mark * 99% is tight enough that subtracting the full ~4000 USDC profit haircut breaches it
        uint256 tightMinOut = (11e18 * mark / 1e18) * 95 / 100;
        vm.prank(alice);
        vm.expectRevert(bytes("slippage"));
        clearingHouse.openPosition(ETH_PERP, false, 11e18, tightMinOut, block.timestamp);
    }

    // =========================================================================
    // R4-L-8: pushFeeEager reverts SweepBurnsRevenue() on recipient-fee tokens too
    // =========================================================================

    function test_R4_L8_RecipientFeeTokenEagerPushDefersAndOwnerSweepWorks() public {
        vm.startPrank(admin);
        R4RecipientFeeToken rft = new R4RecipientFeeToken(500);
        MockOracle mo = new MockOracle(100e18, 18);
        mo.setSymbolPrice("RFT", 1e18);
        CollateralVault cv = new CollateralVault();
        cv.setOracle(address(mo));
        MarketRegistry mr = new MarketRegistry();
        mo.setMarketRegistry(address(mr));
        ClearingHouse ch = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(new ClearingHouse(address(new ClearingHouseLogic()), address(new ClearingHouseFunding()))),
                    abi.encodeCall(ClearingHouse.initialize, (address(cv), address(mr), admin))
                )
            )
        );
        InsuranceFund f = new InsuranceFund(address(rft), address(ch));
        FeeRouter r = new FeeRouter(address(rft), address(f), treasury, address(ch), 5_000, 5_000);
        f.setFeeRouter(address(r), true);
        f.setAuthorized(address(ch), true);
        cv.setClearinghouse(address(ch));
        mr.setClearingHouse(address(ch));
        cv.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(rft),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 200,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "RFT"
            })
        );
        vAMM mv = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(vAMM.initialize, (address(ch), address(mo), 100e18, 1_000_000e18, 1e24, 0, 100, 1e18))
                )
            )
        );
        mv.setRegistry(address(mr));
        bytes32 mid = keccak256("RFT-MKT");
        mr.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: mid,
                vamm: address(mv),
                oracle: address(mo),
                baseAsset: address(weth),
                quoteToken: address(rft),
                baseUnit: 1e18,
                feeBps: 50,
                feeRouter: address(r),
                insuranceFund: address(f)
            })
        );
        ch.setRiskParams(mid, 1000, 500, 200, 0, 0, 0);
        vm.stopPrank();

        rft.mint(alice, 10_000e6);
        vm.startPrank(alice);
        rft.approve(address(cv), 10_000e6);
        ch.deposit(address(rft), 10_000e6);
        uint256 supplyBefore = rft.totalSupply();
        ch.openPosition(mid, true, 1e18, 0, block.timestamp);
        vm.stopPrank();

        assertEq(rft.totalSupply(), supplyBefore, "R4-L-8: zero burn on recipient-fee eager push");
        assertGt(ch.pendingTradeFees(address(r), address(rft)), 0, "fee booked for owner sweep");

        vm.prank(admin);
        ch.sweepFees(address(r), address(rft));
        assertEq(ch.pendingTradeFees(address(r), address(rft)), 0, "owner sweep drained booked fee");
    }

    // =========================================================================
    // R4-L-10 + R4-L-11: renounceRole blocked for last emergency holder during
    //                    handover; MarketRegistry requires BOTH guardian & market admin
    // =========================================================================

    function test_R4_L10_And_L11_RenounceRoleAndBothEmergencyRolesEnforced() public {
        address nextAdmin = makeAddr("r4NextAdmin");
        address g1 = makeAddr("r4Guard1");
        address g2 = makeAddr("r4Guard2");
        address ma1 = makeAddr("r4MktAdmin1");

        CollateralVault cv = new CollateralVault();
        MarketRegistry mr = new MarketRegistry();

        // R4-L-11: MarketRegistry refuses handover with only PAUSE_GUARDIAN_ROLE or only MARKET_ADMIN_ROLE
        mr.grantRole(mr.PAUSE_GUARDIAN_ROLE(), g1);
        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        mr.beginDefaultAdminTransfer(nextAdmin);

        mr.revokeRole(mr.PAUSE_GUARDIAN_ROLE(), g1);
        mr.grantRole(mr.MARKET_ADMIN_ROLE(), ma1);
        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        mr.beginDefaultAdminTransfer(nextAdmin);

        // With BOTH roles granted, beginDefaultAdminTransfer succeeds
        mr.grantRole(mr.PAUSE_GUARDIAN_ROLE(), g1);
        mr.grantRole(mr.PAUSE_GUARDIAN_ROLE(), g2);
        mr.beginDefaultAdminTransfer(nextAdmin);

        cv.grantRole(cv.VAULT_ADMIN_ROLE(), g1);
        cv.beginDefaultAdminTransfer(nextAdmin);

        // R4-L-10: Last emergency role holder CANNOT renounceRole while handover is frozen
        bytes32 vaultAdminRole = cv.VAULT_ADMIN_ROLE();
        bytes32 marketAdminRole = mr.MARKET_ADMIN_ROLE();
        bytes32 pauseGuardianRole = mr.PAUSE_GUARDIAN_ROLE();

        vm.prank(g1);
        vm.expectRevert(AdminHandoverRules.AdminHandoverPending.selector);
        cv.renounceRole(vaultAdminRole, g1);

        vm.prank(ma1);
        vm.expectRevert(AdminHandoverRules.AdminHandoverPending.selector);
        mr.renounceRole(marketAdminRole, ma1);

        // Renouncing when a second holder exists IS allowed; then the remaining last holder is blocked!
        vm.prank(g2);
        mr.renounceRole(pauseGuardianRole, g2);
        vm.prank(g1);
        vm.expectRevert(AdminHandoverRules.AdminHandoverPending.selector);
        mr.renounceRole(pauseGuardianRole, g1);

        // Once handover completes, renouncing works normally again
        vm.warp(block.timestamp + mr.INITIAL_DEFAULT_ADMIN_DELAY() + 1);
        vm.prank(nextAdmin);
        mr.acceptDefaultAdminTransfer();
        vm.prank(ma1);
        mr.renounceRole(marketAdminRole, ma1);
        assertFalse(mr.hasRole(marketAdminRole, ma1));
    }

    // =========================================================================
    // R4-L-12..16: Arbitrum One ACL-restricted phase upgrades, per-phase bounds,
    //              before/after ack parity, mid-phase revert/zero, skipped phases
    //              (1->2->3 and mixed 1->2[acked]->3->4), mid-search exhaustion,
    //              multi-upgrade acked, batch ordering, persistent UptimeCursor
    // =========================================================================

    function test_R4_L12_L13_L14_L15_ArbitrumACLPhaseUpgradesAndParity() public {
        uint256 t0 = 10_000_000;
        vm.warp(t0);

        R4ArbitrumPhaseProxy proxy = new R4ArbitrumPhaseProxy();
        // Phase 1 has bounds (0.5e8, 2e8)
        R4ArbitrumPhaseAgg agg1 = proxy.addPhase(1, 5e7, 2e8);
        proxy.activatePhase(1);
        // Push 50 historical rounds in phase 1 (agg1.latestRoundData() ALWAYS reverts "No access"!)
        for (uint256 k = 0; k < 50; k++) {
            proxy.pushOn(1, 1e8, t0 - 500 + k * 10);
        }

        Oracle o = new Oracle();
        o.setPriceFeed("USDC", address(proxy));
        o.setPriceStalePeriodForToken("USDC", 1 hours);

        // Push 30 more phase-1 rounds after setPriceFeed (beyond anchor!)
        for (uint256 k = 1; k <= 30; k++) {
            vm.warp(t0 + k * 20);
            proxy.pushOn(1, 1e8, t0 + k * 20);
        }

        // Phase 2 has DIFFERENT tighter bounds (0.9e8, 1.1e8); push round 1 at t0 + 600
        R4ArbitrumPhaseAgg agg2 = proxy.addPhase(2, 9e7, 11e7);
        proxy.activatePhase(2);
        vm.warp(t0 + 600);
        proxy.pushOn(2, 1e8, t0 + 600);
        vm.warp(t0 + 900);
        proxy.pushOn(2, 1e8, t0 + 900);
        vm.warp(t0 + 1_200);

        // R4-L-12 + R4-L-13: proxy-only binary search finds phase 1's end without calling agg1.latestRoundData()!
        uint256 beforeAck = o.priceLiveSeconds("USDC", t0, t0 + 1_200, 1 hours);
        assertEq(beforeAck, 1_200, "R4-L-12/13: full 1,200s credited across ACL-restricted phase upgrade before ack");

        // R4-L-15: After recordPriceResume(), live seconds over (t0, t0 + 1_200] are BIT-FOR-BIT IDENTICAL!
        o.recordPriceResume("USDC");
        uint256 afterAck = o.priceLiveSeconds("USDC", t0, t0 + 1_200, 1 hours);
        assertEq(afterAck, beforeAck, "R4-L-15: before-ack == after-ack parity");

        // R4-L-14: Phase 1 round with price 0.8e8 was INSIDE phase 1 bounds (0.5e8, 2e8) even though
        // it is OUTSIDE phase 2's narrower bounds (0.9e8, 1.1e8) -> per-phase bounds credit it!
        uint256 t1 = t0 + 2_000;
        vm.warp(t1);
        R4ArbitrumPhaseProxy proxy2 = new R4ArbitrumPhaseProxy();
        proxy2.addPhase(1, 5e7, 2e8);
        proxy2.activatePhase(1);
        proxy2.pushOn(1, 8e7, t1); // 0.8e8: valid on phase 1, out-of-bounds on phase 2!
        Oracle o2 = new Oracle();
        o2.setPriceFeed("USDC", address(proxy2));
        o2.setPriceStalePeriodForToken("USDC", 1 hours);
        vm.warp(t1 + 600);
        proxy2.addPhase(2, 9e7, 11e7);
        proxy2.activatePhase(2);
        proxy2.pushOn(2, 1e8, t1 + 600);
        o2.recordPriceResume("USDC");
        vm.warp(t1 + 900);
        assertEq(
            o2.priceLiveSeconds("USDC", t1, t1 + 900, 1 hours),
            900,
            "R4-L-14: phase 1 uses phase 1 bounds, not phase 2 bounds"
        );
        // Silence unused locals warning
        assertTrue(address(agg1) != address(0) && address(agg2) != address(0));
    }

    function test_R4_OracleSkippedMixedPhasesMidPhaseFailuresAndBatchGuards() public {
        uint256 t0 = 20_000_000;
        vm.warp(t0);

        // --- 1. Mixed acknowledged + skipped chain: 1 -> 2 [acked at t0+1200] -> 3 -> 4 ---
        // Phase 1 goes STALE on (t0+500, t0+1000] while phase 2 already prints readable rounds!
        R4ArbitrumPhaseProxy proxy = new R4ArbitrumPhaseProxy();
        proxy.addPhase(1, 1, 1e12);
        proxy.activatePhase(1);
        proxy.pushOn(1, 1e8, t0);

        Oracle o = new Oracle();
        o.setPriceFeed("USDC", address(proxy));
        o.setPriceStalePeriodForToken("USDC", 500); // stale after 500s!

        // Phase 2 prints readable rounds at t0+600 and t0+1000 while phase 1 is stale on (t0+500, t0+1000]
        proxy.addPhase(2, 1, 1e12);
        vm.warp(t0 + 600);
        proxy.pushOn(2, 1e8, t0 + 600);
        vm.warp(t0 + 1_000);
        proxy.activatePhase(2);
        proxy.pushOn(2, 1e8, t0 + 1_000);

        // Acknowledge phase 2 at t0+1200 (obsAt[2] = t0+1200, feedPrevPhase[2] = 1)
        vm.warp(t0 + 1_200);
        o.recordPriceResume("USDC");

        // Now skip phase 3 -> jump to phase 4 without acknowledging phase 3
        proxy.addPhase(3, 1, 1e12);
        proxy.addPhase(4, 1, 1e12);
        vm.warp(t0 + 1_300);
        proxy.pushOn(4, 1e8, t0 + 1_300); // pre-confirmation readable round on phase 4
        proxy.activatePhase(4);
        vm.warp(t0 + 1_600);

        // Expected over (t0+400, t0+1600]:
        // - (t0+1200, t0+1600]: skipped phase (4 > 2 + 1) -> 0!
        // - (t0+400, t0+1200]: normal phase 2 ∩ phase 1:
        //   phase 1 readable ONLY on (t0+400, t0+500] (100s, before round 1 of phase 2 at t0+600, so w.open vouches!)
        //   phase 1 STALE on (t0+500, t0+1200] -> 0!
        // Total MUST be exactly 100s (NOT 700s from falsely walking phase 2 alone below obsAt[2])!
        uint256 mixedBefore = o.priceLiveSeconds("USDC", t0 + 400, t0 + 1_600, 1 hours);
        assertEq(mixedBefore, 100, "mixed 1->2[acked]->3->4 credits exact 100s, zero on stale phase 1 & skipped 3");
        o.recordPriceResume("USDC");
        uint256 mixedAfter = o.priceLiveSeconds("USDC", t0 + 400, t0 + 1_600, 1 hours);
        assertEq(mixedAfter, mixedBefore, "mixed 1->2[acked]->3->4 before/after ack parity");

        // --- 2. Mid-phase revert above round 1 MUST NOT set reachedRound1 / trigger w.open ---
        uint256 t2 = t0 + 10_000;
        vm.warp(t2);
        R4ArbitrumPhaseProxy pMid = new R4ArbitrumPhaseProxy();
        pMid.addPhase(1, 1, 1e12);
        pMid.activatePhase(1);
        pMid.pushOn(1, 1e8, t2);
        Oracle oMid = new Oracle();
        oMid.setPriceFeed("USDC", address(pMid));
        oMid.setPriceStalePeriodForToken("USDC", 1 hours);

        R4ArbitrumPhaseAgg agg2Mid = pMid.addPhase(2, 1, 1e12);
        pMid.activatePhase(2);
        pMid.pushOn(2, 1e8, t2 + 100); // round 1
        pMid.pushOn(2, 1e8, t2 + 200); // round 2 -> make round 2 revert!
        pMid.pushOn(2, 1e8, t2 + 300); // round 3
        agg2Mid.setRevertRound(2, true);
        vm.warp(t2 + 400);
        // Phase 2 only reaches round 3 (t2+300..t2+400 = 100s), reverts at round 2 -> MUST NOT vouch for (t2, t2+300]!
        assertEq(
            oMid.priceLiveSeconds("USDC", t2, t2 + 400, 1 hours),
            100,
            "mid-phase revert above round 1 never credits pre-round-2 stretch"
        );

        // --- 3. Mid-_findPhaseEnd budget exhaustion returns ok=false (0 credit, exhausted=true) ---
        uint256[] memory st = new uint256[](1);
        uint256[] memory en = new uint256[](1);
        st[0] = t2;
        en[0] = t2 + 400;
        (uint256[] memory livesExh, bool exh) = oMid.priceLiveSecondsBatch("USDC", st, en, 1 hours, 2, 8);
        assertTrue(exh, "mid-search budget exhaustion flags exhausted");
        assertEq(livesExh[0], 0, "mid-search exhaustion credits 0");

        // --- 4. priceLiveSecondsBatch rejects unordered / invalid intervals ---
        uint256[] memory badSt = new uint256[](2);
        uint256[] memory badEn = new uint256[](2);
        badSt[0] = t2;
        badEn[0] = t2 + 100;
        badSt[1] = t2 + 100;
        badEn[1] = t2 + 200; // ascending instead of descending!
        vm.expectRevert(bytes("Oracle: unordered"));
        oMid.priceLiveSecondsBatch("USDC", badSt, badEn, 1 hours, 32, 8);

        // --- 5. R4-L-16: Persistent UptimeCursor shares uptime reads across 4 stretches & conservative round-1 stop ---
        uint256 t3 = t0 + 50_000;
        vm.warp(t3);
        R4PhasedUptimeProxy up = new R4PhasedUptimeProxy();
        uint80 r1Up = up.push(1, t3);
        Oracle oUp = new Oracle();
        R4ArbitrumPhaseProxy pUp = new R4ArbitrumPhaseProxy();
        pUp.addPhase(1, 1, 1e12);
        pUp.activatePhase(1);
        pUp.pushOn(1, 1e8, t3);
        oUp.setPriceFeed("USDC", address(pUp));
        oUp.setPriceStalePeriodForToken("USDC", 10 hours);
        oUp.setSequencerUptimeFeed(address(up));
        // Round 1 is DOWN starting at t3+500 (after epoch.from=t3) -> conservative stop MUST NOT fabricate UP on (t3, t3+500]!
        up.setRoundStartedAt(r1Up, t3 + 500);
        vm.warp(t3 + 600);
        up.push(0, t3 + 600); // Round 2 is UP -> grace ends at t3 + 4200
        vm.warp(t3 + 5_000);

        uint256[] memory s4 = new uint256[](4);
        uint256[] memory e4 = new uint256[](4);
        s4[0] = t3 + 4_800; e4[0] = t3 + 5_000;
        s4[1] = t3 + 4_500; e4[1] = t3 + 4_700;
        s4[2] = t3 + 4_200; e4[2] = t3 + 4_400;
        s4[3] = t3 + 100;   e4[3] = t3 + 400; // before phased round 1 (DOWN) -> 0!
        // Only 2 uptime reads total needed across ALL 4 stretches (vs 4*2 = 8 previously)!
        (uint256[] memory l4, bool exh4) = oUp.priceLiveSecondsBatch("USDC", s4, e4, 1 hours, 32, 2);
        assertFalse(exh4, "R4-L-16: persistent UptimeCursor completes 4 stretches in 2 uptime reads");
        assertEq(l4[0], 200);
        assertEq(l4[1], 200);
        assertEq(l4[2], 200);
        assertEq(l4[3], 0, "phased uptime round 1 DOWN does not fabricate earlier UP time");
    }

    // =========================================================================
    // R4-L-17: vAMM emits FundingPublishDeferred when onIndexPublish defers
    // =========================================================================

    function test_R4_L17_EmitsFundingPublishDeferredOnExhaustedPublish() public {
        uint256 t0 = 30_000_000;
        vm.warp(t0);
        R4ArbitrumPhaseProxy qFeed = new R4ArbitrumPhaseProxy();
        qFeed.addPhase(1, 1, 1e12);
        qFeed.activatePhase(1);
        qFeed.pushOn(1, 1e8, t0);

        vm.startPrank(admin);
        Oracle qOracle = new Oracle();
        qOracle.setPriceFeed("USDC", address(qFeed));
        qOracle.setPriceStalePeriodForToken("USDC", 1 hours);
        vault.setOracle(address(qOracle));
        vm.stopPrank();

        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        fundAndDeposit(bob, 5_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);
        clearingHouse.settleFunding(ETH_PERP, address(0));
        uint64 accBefore = vamm.lastFundingTimestamp();

        // Push 40 quote rounds (> 32 publish budget)
        for (uint256 i = 1; i <= 40; i++) {
            vm.warp(t0 + i * 10);
            qFeed.pushOn(1, 1e8, t0 + i * 10);
        }

        uint256 liveSecsBefore = vamm.liveFundingSeconds();
        uint256 liveIdxBefore = vamm.liveIndexSeconds();
        vm.expectEmit(false, false, false, true, address(vamm));
        emit vAMM.FundingPublishDeferred(accBefore, uint64(t0 + 400));
        vm.prank(address(marketRegistry));
        vamm.onIndexPublish();
        assertEq(vamm.lastFundingTimestamp(), accBefore, "clock unchanged on deferred publish");
        assertEq(vamm.liveFundingSeconds(), liveSecsBefore, "liveFundingSeconds unchanged on deferred publish");

        // R5-S-6: verify the next settleFunding catches up all 400 live seconds and advances liveIndexSeconds
        clearingHouse.settleFunding(ETH_PERP, address(0));
        assertEq(vamm.lastFundingTimestamp(), uint64(t0 + 400), "R5-S-6: settleFunding caught up timestamp");
        assertEq(vamm.liveFundingSeconds(), liveSecsBefore + 400, "R5-S-6: settleFunding caught up 400 liveFundingSeconds");
        assertGt(vamm.liveIndexSeconds(), liveIdxBefore, "R5-S-6: settleFunding grew liveIndexSeconds");
    }

    // =========================================================================
    // R4-L-19 + R5-S-6: lockMarginTopUp reverts QuoteOracleUnavailable on quote
    //                   outage (both without and with stored fundingDebt)
    // =========================================================================

    function test_R4_L19_LockMarginTopUpRevertsDuringQuoteOnlyOutage() public {
        fundAndDeposit(alice, 2_000 * USDC_UNIT);
        fundAndDeposit(bob, 2_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);

        // Break quote oracle ("USDC") while keeping ETH index oracle live
        vm.mockCallRevert(address(oracle), abi.encodeWithSignature("getPrice(string)", "USDC"), "down");
        usdc.mint(alice, 100 * USDC_UNIT);
        vm.startPrank(alice);
        usdc.approve(address(vault), 100 * USDC_UNIT);
        vm.expectRevert(ClearingHouseLogicBase.QuoteOracleUnavailable.selector);
        clearingHouse.depositMargin(ETH_PERP, 100 * USDC_UNIT);
        vm.stopPrank();

        // R5-S-6: also verify when Alice has stored fundingDebt > 0 (positions[alice][ETH_PERP].fundingDebt)
        vm.clearMockedCalls();
        // Drain Alice's vault balance so she cannot pay funding and accrues stored fundingDebt
        uint256 aliceBal = vault.balanceOf(alice, address(usdc));
        vm.prank(address(clearingHouse));
        vault.seize(alice, treasury, address(usdc), aliceBal);
        oracle.setPrice(vamm.getMarkPrice() * 90 / 100); // mark > index -> longs pay shorts
        vm.warp(block.timestamp + 1 hours);
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertGt(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, 0, "R5-S-6: Alice has stored fundingDebt");

        vm.mockCallRevert(address(oracle), abi.encodeWithSignature("getPrice(string)", "USDC"), "down");
        vm.startPrank(alice);
        vm.expectRevert(ClearingHouseLogicBase.QuoteOracleUnavailable.selector);
        clearingHouse.depositMargin(ETH_PERP, 100 * USDC_UNIT);
        vm.stopPrank();
        vm.clearMockedCalls();
    }

    // =========================================================================
    // R4-L-21 + R4-I-10: Positive fundingModuleV4() probe & registry CH binding
    // =========================================================================

    function test_R4_L21_And_I10_ConstructorFundingMarkerAndRegistryBindingCheck() public {
        ClearingHouseLogic logic = new ClearingHouseLogic();
        ClearingHouseFunding funding = new ClearingHouseFunding();
        R4DummyModule dummy = new R4DummyModule();

        // R4-L-21: arbitrary contract lacking viewsModule() AND fundingModuleV4() is rejected!
        vm.expectRevert(ClearingHouse.InvalidLogic.selector);
        new ClearingHouse(address(logic), address(dummy));

        // R4-I-10: initialize rejects a MarketRegistry already bound to another ClearingHouse
        ClearingHouse impl = new ClearingHouse(address(logic), address(funding));
        vm.expectRevert(ClearingHouse.InvalidRegistry.selector);
        new ERC1967Proxy(
            address(impl),
            abi.encodeCall(ClearingHouse.initialize, (address(vault), address(marketRegistry), admin))
        );

        // Control: unbound fresh MarketRegistry succeeds
        MarketRegistry freshReg = new MarketRegistry();
        ERC1967Proxy okProxy = new ERC1967Proxy(
            address(impl),
            abi.encodeCall(ClearingHouse.initialize, (address(vault), address(freshReg), admin))
        );
        assertEq(ClearingHouse(address(okProxy)).marketRegistry(), address(freshReg));
    }

    // =========================================================================
    // R4-I-4 + R4-I-5: vAMM.resetReserves upward 1-wei fallback & clamped no-op
    // =========================================================================

    function test_R4_I4_And_I5_VammResetReservesUpwardFallbackAndNoOpRevert() public {
        vm.warp(block.timestamp + vamm.RESET_COOLDOWN() + 1);
        uint256 mark = vamm.getMarkPrice();
        (uint256 baseRes,) = vamm.getReserves();

        // R4-I-5: target opposite side of index gets clamped to mark at unchanged depth -> reverts without consuming cooldown!
        oracle.setPrice(mark * 95 / 100);
        uint64 tsBefore = vamm.lastResetTimestamp();
        vm.prank(admin);
        vm.expectRevert(bytes("target clamped to mark"));
        vamm.resetReserves(mark * 105 / 100, baseRes);
        assertEq(vamm.lastResetTimestamp(), tsBefore, "R4-I-5: cooldown NOT consumed by clamped no-op");

        // Explicit requested == currentPrice at unchanged depth still succeeds
        vm.prank(admin);
        vamm.resetReserves(mark, baseRes);
        assertEq(vamm.lastResetTimestamp(), uint64(block.timestamp), "explicit keep-price succeeded");

        // R4-I-4: tiny upward step (mark + 1 wei) on base reserve 6e17 succeeds via ++newQuoteReserve!
        // floor(6e17 * (smallMark + 1) / 1e18) == floor(6e17 * smallMark / 1e18), so initial newMark == smallMark,
        // and ++newQuoteReserve lifts newMark by floor(1e18 / 6e17) = 1 wei == smallMark + 1 <= index!
        vm.warp(block.timestamp + vamm.RESET_COOLDOWN() + 1);
        vm.startPrank(admin);
        vAMM smallVamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (address(clearingHouse), address(oracle), 2_000e18, 6e17, 1e24, 0, 100, 1e18)
                    )
                )
            )
        );
        uint256 smallMark = smallVamm.getMarkPrice();
        oracle.setPrice(smallMark + 10);
        vm.warp(block.timestamp + smallVamm.RESET_COOLDOWN() + 1);
        smallVamm.resetReserves(smallMark + 1, 6e17);
        assertEq(smallVamm.getMarkPrice(), smallMark + 1, "R4-I-4: upward 1-wei fallback moved mark upward");
        vm.stopPrank();
    }

    // =========================================================================
    // R4-I-6..9: FeeRouter sendCatchUp guard + uneconomic deferral,
    //            withdrawTreasury/settleOwed DeferredTreasuryReleased,
    //            FeeRouter & InsuranceFund transferOwnership side-role guards
    // =========================================================================

    function test_R4_I6_I7_I8_I9_FeeRouterAndInsuranceFundFixes() public {
        uint256 S = 1_000;
        R4FlatSurchargeERC20 fsu = new R4FlatSurchargeERC20(S);

        vm.startPrank(admin);
        InsuranceFund fund = new InsuranceFund(address(fsu), address(clearingHouse));
        FeeRouter router = new FeeRouter(address(fsu), address(fund), treasury, address(clearingHouse), 5_000, 5_000);
        fund.setFeeRouter(address(router), true);
        fund.setAuthorized(address(clearingHouse), true);

        // R4-I-9: transferOwnership rejects side-role holders on BOTH FeeRouter and InsuranceFund
        vm.expectRevert(bytes("FR: new owner is treasury admin"));
        router.transferOwnership(treasury);
        vm.expectRevert(bytes("IF: new owner has role"));
        fund.transferOwnership(address(clearingHouse));
        vm.expectRevert(bytes("IF: new owner has role"));
        fund.transferOwnership(address(router));
        vm.stopPrank();

        // R4-I-6 (direct-call guard): external caller cannot invoke sendCatchUp
        vm.prank(alice);
        vm.expectRevert(BudgetedTransfer.NotSelf.selector);
        router.sendCatchUp(100, 100, 100);

        // R4-I-6 (uneconomic catch-up deferral): seed deferred pool (owed=500, pool=1000 < S=1000+1),
        // then send a tiny 2-unit receipt: surcharge (1000) > actualAmount (2) and 1000 - 2 > toFund (501) -> defers!
        fsu.mint(address(router), 1_000);
        vm.prank(address(clearingHouse));
        router.onTradeFee(1_000);
        assertEq(router.tradeFundOwed(), 500, "initial 500 deferred");
        assertEq(router.tradePool(), 1_000, "initial 1000 pooled");

        uint256 balBeforeTiny = fsu.balanceOf(address(router));
        fsu.mint(address(router), 2);
        vm.prank(address(clearingHouse));
        router.onTradeFee(2);
        assertEq(fund.balance(), 0, "R4-I-6: uneconomic catch-up deferred instead of burning pool");
        assertEq(fsu.balanceOf(address(router)), balBeforeTiny + 2, "R4-I-6: 0 surcharge burned on tiny receipt");

        // R4-I-7 + R4-I-8: treasuryAdmin stays floored at tradePool + liqPool, while active owner can withdraw
        // down to totalOwed(), trimming tradePool and emitting DeferredTreasuryReleased!
        uint256 excessPool = router.tradePool() - router.tradeFundOwed();
        assertGt(excessPool, 0);
        // Top up fsu router by 5,000 so withdrawals have room for flat surcharge S = 1,000
        fsu.mint(address(router), 5_000);
        // treasuryAdmin trying to leave postBal = 602 < tradePool(1002) MUST revert "FR: owed to fund"
        vm.prank(treasury);
        vm.expectRevert(bytes("FR: owed to fund"));
        router.withdrawTreasury(treasury, 4_400);

        // Active owner CAN withdraw 4,400 (postBal = 602 >= totalOwed(501) and < tradePool(1002)), trimming tradePool!
        vm.prank(admin);
        vm.expectEmit(false, false, false, true, address(router));
        emit IFeeRouter.DeferredTreasuryReleased(400);
        router.withdrawTreasury(treasury, 4_400);
        assertGe(fsu.balanceOf(address(router)), router.totalOwed(), "balance >= totalOwed preserved");
        assertGe(router.tradePool(), router.tradeFundOwed(), "tradePool >= tradeFundOwed preserved");
        assertEq(router.tradePool(), fsu.balanceOf(address(router)), "tradePool trimmed to postBal");

        // Top up and settleOwed emits FundOwedSettled
        fsu.mint(address(router), 2_000);
        vm.prank(admin);
        router.settleOwed();
        assertEq(router.totalOwed(), 0, "settleOwed cleared debt");
        assertEq(router.tradePool(), 0, "settleOwed cleared pool");
    }

    // =========================================================================
    // R4-S-2 + R4-S-6: Bracket JSONPath & PostDeploymentSetup._setupMarket
    // =========================================================================

    function test_R4_S2_And_S6_BracketJsonPathAndPostDeploymentSetupMarket() public {
        // R4-S-2 + R5-S-5: invoke SeedMoreMarkets._parseBatchMarket & SeedB200ProviderMarkets._parseB200Market directly
        string memory batchSample =
            '{"0":{"adapter":"0x00000000000000000000000000000000000000A1","vamm":"0x00000000000000000000000000000000000000B2","imrBps":1000,"mmrBps":500,"liqPenaltyBps":250,"penaltyCap":1000000}}';
        R5SeedMoreMarketsHarness seedMore = new R5SeedMoreMarketsHarness();
        (address a1, address v1, uint256 imr1, uint256 mmr1, uint256 liq1, uint256 cap1) =
            seedMore.parseBatchMarketPublic(batchSample, 0);
        assertEq(a1, address(0xA1));
        assertEq(v1, address(0xB2));
        assertEq(imr1, 1000);
        assertEq(mmr1, 500);
        assertEq(liq1, 250);
        assertEq(cap1, 1_000_000);

        R5SeedB200Harness seedB200 = new R5SeedB200Harness();
        (address a2, address v2) = seedB200.parseB200MarketPublic(batchSample, 0);
        assertEq(a2, address(0xA1));
        assertEq(v2, address(0xB2));

        // R4-S-6: PostDeploymentSetup._setupMarket executes addMarket + setRiskParams + setLiquidationPriceBand cleanly
        R4PostDeploymentHarness harness = new R4PostDeploymentHarness();
        MarketRegistry mr2 = new MarketRegistry();
        CollateralVault cv2 = new CollateralVault();
        R4BoundedStepOracle mo2 = new R4BoundedStepOracle(3_000e18, 18, 190);
        mo2.setSymbolPrice("USDC", 1e18);
        mo2.setMarketRegistry(address(mr2));
        cv2.setOracle(address(mo2));
        cv2.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc),
                baseUnit: USDC_UNIT,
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
        ClearingHouse ch2 = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(new ClearingHouse(address(new ClearingHouseLogic()), address(new ClearingHouseFunding()))),
                    abi.encodeCall(ClearingHouse.initialize, (address(cv2), address(mr2), address(harness)))
                )
            )
        );
        cv2.setClearinghouse(address(ch2));
        mr2.setClearingHouse(address(ch2));
        InsuranceFund f2 = new InsuranceFund(address(usdc), address(ch2));
        FeeRouter r2 = new FeeRouter(address(usdc), address(f2), treasury, address(ch2), 5_000, 5_000);
        f2.setFeeRouter(address(r2), true);
        f2.setAuthorized(address(ch2), true);
        vAMM mv2 = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(vAMM.initialize, (address(ch2), address(mo2), 3_000e18, 1_000e18, 1e24, 0, 100, 1e18))
                )
            )
        );
        mv2.setRegistry(address(mr2));
        mr2.grantRole(mr2.MARKET_ADMIN_ROLE(), address(harness));

        harness.setupMarketPublic(mr2, ch2, address(mv2), address(mo2), address(r2), address(f2), address(weth), address(usdc));
        bytes32 ethId = keccak256("ETH-PERP");
        assertEq(mr2.getMarket(ethId).vamm, address(mv2), "R4-S-6: market listed");
        assertEq(ch2.liquidationPriceBandBps(ethId), 300, "R4-S-6: 300 bps band set cleanly");
        (uint256 imr, uint256 mmr, uint256 pen,,, uint256 minSz) = ch2.marketRiskParams(ethId);
        assertEq(imr, 1000);
        assertEq(mmr, 500);
        assertEq(pen, 200);
        assertEq(minSz, 1e15);
        (uint128 maxGross, uint128 maxNet) = ch2.openInterestCaps(ethId);
        assertEq(maxNet, 12583097512852709560, "H-1/M-1: exact cross-book safe net OI cap set");
        assertEq(maxGross, 25166195025705419120, "H-1/M-1: safe gross OI cap set (2x net)");
    }

    // =========================================================================
    // Stage 4 R1 Regressions: Oracle phased uptime startedAt==0, 3-phase ack
    // chain, mid-phase updatedAt==0, R4-I-2/I-3 reserve floor room, R4-L-10
    // post-cancel cooldown, R4-I-8 settleOwed event, R4-S-9 stale target check
    // =========================================================================

    function test_R4_Oracle_PhasedUptimeZeroStartedAtAndThreePhaseChain() public {
        uint256 t0 = 1_750_000_000;
        vm.warp(t0);

        // 1. Phased uptime round returning startedAt==0 beneath a DOWN round MUST NOT fabricate UP time
        R4ArbitrumPhaseProxy pUp = new R4ArbitrumPhaseProxy();
        pUp.addPhase(1, 1, 1e12);
        pUp.activatePhase(1);
        pUp.pushOn(1, 1e8, t0);
        R4PhasedUptimeProxy up = new R4PhasedUptimeProxy();
        uint80 r1Up = up.push(0, t0); // UP at setup so setSequencerUptimeFeed accepts the feed

        Oracle oUp = new Oracle();
        oUp.setPriceFeed("USDC", address(pUp));
        oUp.setPriceStalePeriodForToken("USDC", 10 hours);
        oUp.setSequencerUptimeFeed(address(up));

        up.push(1, t0 + 500); // round 2: DOWN since t0+500
        up.setRoundStartedAt(r1Up, 0); // round 1 returns startedAt==0 (unwritten/pruned)
        vm.warp(t0 + 1_000);
        assertEq(
            oUp.priceLiveSeconds("USDC", t0, t0 + 1_000, 10 hours),
            0,
            "phased uptime startedAt==0 beneath DOWN round credits 0 (never fabricates UP)"
        );

        // 2. Fully acknowledged 3-phase chain (1 -> 2 -> 3) inside one window + before/after ack parity
        uint256 t1 = t0 + 20_000;
        vm.warp(t1);
        R4ArbitrumPhaseProxy p3 = new R4ArbitrumPhaseProxy();
        p3.addPhase(1, 1, 1e12);
        p3.activatePhase(1);
        p3.pushOn(1, 1e8, t1); // phase 1 live (t1, t1+300]
        Oracle o3 = new Oracle();
        o3.setPriceFeed("USDC", address(p3));
        o3.setPriceStalePeriodForToken("USDC", 300);

        p3.addPhase(2, 1, 1e12);
        vm.warp(t1 + 200);
        p3.pushOn(2, 1e8, t1 + 200); // phase 2 round 1 at t1+200 -> covers (t1+200, t1+500]
        p3.activatePhase(2);
        vm.warp(t1 + 400);
        o3.recordPriceResume("USDC"); // obsAt[2] = t1+400, prev = 1

        p3.addPhase(3, 1, 1e12);
        vm.warp(t1 + 450);
        p3.pushOn(3, 1e8, t1 + 450); // phase 3 round 1 at t1+450 -> covers (t1+450, t1+750]
        p3.activatePhase(3);
        vm.warp(t1 + 600);
        // Window (t1+100, t1+600]:
        //   (t1+400, t1+600]: phase 3 ∩ phase 2:
        //     phase 3: round 1 at t1+450 (t1+450..t1+600) + open before t1+450 (t1+400..t1+450)
        //     phase 2: round 1 at t1+200 -> stale after t1+500! So phase 2 readable only on (t1+400, t1+500] -> 100s
        //   (t1+100, t1+400]: phase 2 ∩ phase 1:
        //     phase 2: round 1 at t1+200 (t1+200..t1+400) + open before t1+200 (t1+100..t1+200)
        //     phase 1: round 1 at t1 -> stale after t1+300! So phase 1 readable only on (t1+100, t1+300] -> 200s
        // Total = 100 + 200 = 300s!
        uint256 beforeAck = o3.priceLiveSeconds("USDC", t1 + 100, t1 + 600, 1 hours);
        assertEq(beforeAck, 300, "3-phase chain (1->2->3) credits exact 300s");
        o3.recordPriceResume("USDC"); // obsAt[3] = t1+600, prev = 2
        uint256 afterAck = o3.priceLiveSeconds("USDC", t1 + 100, t1 + 600, 1 hours);
        assertEq(afterAck, beforeAck, "3-phase chain before/after ack parity");

        // 3. Mid-phase updatedAt==0 above round 1 MUST NOT trigger w.open
        uint256 t2 = t0 + 40_000;
        vm.warp(t2);
        R4ArbitrumPhaseProxy pZ = new R4ArbitrumPhaseProxy();
        pZ.addPhase(1, 1, 1e12);
        pZ.activatePhase(1);
        pZ.pushOn(1, 1e8, t2);
        Oracle oZ = new Oracle();
        oZ.setPriceFeed("USDC", address(pZ));
        oZ.setPriceStalePeriodForToken("USDC", 1 hours);

        R4ArbitrumPhaseAgg agg2Z = pZ.addPhase(2, 1, 1e12);
        pZ.activatePhase(2);
        agg2Z.pushAt(1, 1e8, t2 + 100, t2 + 100, 1);
        agg2Z.pushAt(2, 1e8, 0, 0, 2); // mid-phase round 2 has updatedAt==0!
        agg2Z.pushAt(3, 1e8, t2 + 300, t2 + 300, 3);
        vm.warp(t2 + 400);
        // Round 3 gives (t2+300, t2+400] = 100s; round 2 has updatedAt==0 -> unreadable, does NOT reach round 1
        assertEq(
            oZ.priceLiveSeconds("USDC", t2, t2 + 400, 1 hours),
            100,
            "mid-phase updatedAt==0 above round 1 never vouches for pre-round-2 stretch"
        );
    }

    function test_R4_I2_And_I3_ReserveFloorRoomChecks() public {
        // Set minPositionSize = 1e18, minReserveBase = 500e18 (MAX_FLOOR_BPS = 50% of initial 1,000e18 base reserve)
        vm.startPrank(admin);
        clearingHouse.setRiskParams(ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 1e18);
        vamm.setMinReserves(500e18, 0);
        clearingHouse.setLiquidationPriceBand(ETH_PERP, 0);
        vm.stopPrank();

        // Alice opens short 2e18 (x: 1000 -> 1002e18); Bob buys 499.5e18 (x: 1002 -> 502.5e18).
        // Now room above floor = 2.5e18. Closing Alice's 2e18 short leaves 0.5e18 (< minPositionSize = 1e18).
        fundAndDeposit(alice, 500_000 * USDC_UNIT);
        fundAndDeposit(bob, 5_000_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 2e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 4995e17, 0, block.timestamp);

        // R4-I-2: Flipping long 5e18 cleanly closes the 2e18 short to 0 and skips the 0.5e18 < minSize open leg
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 5e18, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "R4-I-2: flip cleanly closed to 0 without BelowMinSize");

        // R4-I-3 (PoC_K07): Existing long Alice (1e18) adds 1e18 with 0.9e18 room (< needRoom = 1e18) while
        // index is slightly above mark so _maxBandMarkBase = b ~ 0.25e18 < 0.9e18.
        // Because _room(..., b) is true, _bandSwap falls through to normal _swap and fills the full 0.9e18 to the floor
        // instead of cutting Alice's order down to b ~ 0.25e18 at the index!
        // First have Bob sell 1.4e18 (x: 500.5 -> 501.9e18), then Alice opens long 1e18 (x: 501.9 -> 500.9e18 -> room = 0.9e18).
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 14e17, 0, block.timestamp);
        uint256 markPre = vamm.getMarkPrice();
        oracle.setPrice(markPre); // keep oracle close to mark so Alice can open 1e18 cleanly
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        // Now x == 500.9e18 (room = 0.9e18 < minPositionSize = 1e18). Set index slightly above mark (~0.1% -> b ~ 0.25e18 < 0.9e18).
        uint256 markNow = vamm.getMarkPrice();
        oracle.setPrice(markNow * 10_010 / 10_000);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        assertEq(
            clearingHouse.getPosition(alice, ETH_PERP).size,
            int256(19e17),
            "R4-I-3: 1.0 add order with 0.9 room fills to full floor (1.0 + 0.9 = 1.9) instead of cutting at index"
        );
    }

    function test_R4_L10_PostCancelCooldownBlocksRenounce() public {
        address newAdmin = makeAddr("r4NewAdminCooldown");
        address guardian = makeAddr("r4CooldownGuardian");
        address mktAdmin = makeAddr("r4CooldownMktAdmin");

        MarketRegistry reg = new MarketRegistry();
        reg.grantRole(reg.PAUSE_GUARDIAN_ROLE(), guardian);
        reg.grantRole(reg.MARKET_ADMIN_ROLE(), mktAdmin);
        reg.revokeRole(reg.PAUSE_GUARDIAN_ROLE(), address(this));
        reg.revokeRole(reg.MARKET_ADMIN_ROLE(), address(this));
        reg.revokeRole(reg.PARAM_ADMIN_ROLE(), address(this));
        reg.beginDefaultAdminTransfer(newAdmin);
        reg.cancelDefaultAdminTransfer();

        // During the 7-day post-cancel cooldown, last PAUSE_GUARDIAN / MARKET_ADMIN cannot renounce
        bytes32 pgRole = reg.PAUSE_GUARDIAN_ROLE();
        bytes32 maRole = reg.MARKET_ADMIN_ROLE();
        vm.prank(guardian);
        vm.expectRevert(AdminHandoverRules.AdminHandoverPending.selector);
        reg.renounceRole(pgRole, guardian);

        vm.prank(mktAdmin);
        vm.expectRevert(AdminHandoverRules.AdminHandoverPending.selector);
        reg.renounceRole(maRole, mktAdmin);
    }

    function test_R4_I8_SettleOwedEmitsDeferredTreasuryReleasedAndS9StalePriceCheck() public {
        // R4-I-8: settleOwed emits FundOwedSettled then DeferredTreasuryReleased(pooled - loss) when pooled > loss.
        // flatSurcharge = 500, tradeToFundBps = 1_000 (10%):
        //   1. bal = 500, onTradeFee(500) -> 50 + 500 > 500 -> defers owed = 50, tradePool = 500.
        //   2. mint 100 (bal = 600), onTradeFee(100) -> uneconomic catch-up (500 - 100 = 400 > 60) -> defers owed = 60, tradePool = 600.
        //   3. settleOwed(): sends 60 + 500 surcharge (loss = 560), released = 600 - 560 = 40!
        R4FlatSurchargeERC20 fsu = new R4FlatSurchargeERC20(500);
        InsuranceFund fund = new InsuranceFund(address(fsu), address(clearingHouse));
        FeeRouter router = new FeeRouter(address(fsu), address(fund), treasury, address(clearingHouse), 1_000, 1_000);
        fund.setFeeRouter(address(router), true);
        fsu.mint(address(router), 500);
        vm.prank(address(clearingHouse));
        router.onTradeFee(500);
        fsu.mint(address(router), 100);
        vm.prank(address(clearingHouse));
        router.onTradeFee(100);
        assertEq(router.tradeFundOwed(), 60);
        assertEq(router.tradePool(), 600);

        vm.expectEmit(false, false, false, true, address(router));
        emit IFeeRouter.FundOwedSettled(60, 560);
        vm.expectEmit(false, false, false, true, address(router));
        emit IFeeRouter.DeferredTreasuryReleased(40);
        router.settleOwed();
        assertEq(router.tradeFundOwed(), 0);
        assertEq(router.tradePool(), 0);

        // R4-S-9: Exercise SeedAndUnpauseH100._alreadyFreshAtTarget directly via harness:
        // fresh $4.22 skips reveal (true), while expired $4.22 triggers reveal (false) even though CuOracle still holds $4.22.
        R4SeedAndUnpauseHarness seedHarness = new R4SeedAndUnpauseHarness();
        CuOracle cu = new CuOracle(address(this), 1);
        bytes32 h100 = keccak256("H100");
        cu.registerAsset(h100);
        uint256 target = 4_22e16;
        bytes32 nonce1 = keccak256("n1");
        cu.commitPrice(h100, keccak256(abi.encodePacked(target, nonce1)), block.timestamp + 10);
        vm.warp(block.timestamp + 2);
        cu.updatePrices(h100, target, nonce1);
        CuOracleAdapter adapter = new CuOracleAdapter(address(cu), h100, 1 hours);
        assertTrue(
            seedHarness.alreadyFreshAtTargetPublic(address(adapter)),
            "R4-S-9: fresh target price skips reveal"
        );

        // Warp past maxAge: CuOracle still stores target, but script helper returns false -> rerun reveals!
        vm.warp(block.timestamp + 2 hours);
        assertEq(cu.getLatestPrice(h100).price, target, "CuOracle still holds target");
        assertFalse(
            seedHarness.alreadyFreshAtTargetPublic(address(adapter)),
            "R4-S-9: stale target price does NOT skip reveal"
        );
    }

    // =========================================================================
    // R5-L-8: Superseded anchor reveal cannot empty dual-band overlap window
    // =========================================================================

    function test_R5_L8_SupersededAnchorStepPreservesDualBandOverlap() public {
        address pub = makeAddr("r5Pub");
        address anchor = makeAddr("r5Anchor");
        address newOwner = makeAddr("r5NewOwner");
        bytes32 asset = keccak256("R5-H100");
        uint256 maxAge = 1 hours;

        vm.warp(1_750_000_000);
        // Scenario 1 (control): overlapping superseded anchor step (98e18 vs live 102e18 at 2% band -> touches at 99.96e18) succeeds.
        CuOracle cu = new CuOracle(address(this), 1);
        cu.setMarketRegistry(address(marketRegistry));
        cu.updateMaxPriceMoveBps(200);
        cu.registerAsset(asset);
        cu.grantRole(pub);
        cu.setAnchorPublisher(anchor);
        vm.prank(anchor);
        cu.acceptAnchorPublisher();

        bytes32 n0 = keccak256("seed0");
        cu.commitPrice(asset, keccak256(abi.encodePacked(uint256(100e18), n0)), block.timestamp + 10);
        vm.warp(block.timestamp + 2);
        cu.updatePrices(asset, 100e18, n0);

        // Bind a real 1h adapter through a listed market so handoverPriceBound() == 30 minutes
        CuOracleAdapter adapter = new CuOracleAdapter(address(cu), asset, maxAge);
        vm.startPrank(admin);
        vAMM vCu1 = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(vAMM.initialize, (address(clearingHouse), address(adapter), 100e18, 1_000e18, 1e24, 0, 100, 1e18))
                )
            )
        );
        vCu1.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: keccak256("R5-CU-MKT1"),
                vamm: address(vCu1),
                oracle: address(adapter),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        vm.stopPrank();
        assertEq(cu.handoverPriceBound(), 30 minutes, "listed 1h adapter sets handoverPriceBound to 30m");

        cu.transferOwnership(newOwner);
        vm.prank(anchor);
        cu.suspendPublisher(pub);

        // Anchor commits 98e18 at tA1; pub commits & reveals 102e18 at tP1 > tA1; anchor reveals superseded 98e18.
        vm.warp(vm.getBlockTimestamp() + 31 minutes);
        uint256 tA1 = vm.getBlockTimestamp();
        bytes32 nA1 = keccak256("a1");
        vm.prank(anchor);
        cu.commitPrice(asset, keccak256(abi.encodePacked(uint256(98e18), nA1)), tA1 + 20);
        vm.warp(tA1 + 2);
        bytes32 nP1 = keccak256("p1");
        vm.prank(pub);
        cu.commitPrice(asset, keccak256(abi.encodePacked(uint256(102e18), nP1)), tA1 + 22);
        vm.warp(tA1 + 4);
        vm.prank(pub);
        cu.updatePrices(asset, 102e18, nP1);
        assertEq(cu.getLatestPrice(asset).price, 102e18);

        vm.expectEmit(true, true, false, true, address(cu));
        emit CuOracle.PriceRevealSuperseded(asset, anchor, 98e18, tA1, true);
        vm.prank(anchor);
        cu.updatePrices(asset, 98e18, nA1);
        assertEq(cu.ownerAnchorPrices(asset), 98e18, "Control: overlapping superseded anchor step succeeds");
        assertEq(cu.getLatestPrice(asset).price, 102e18, "live price unchanged on superseded reveal");
        (bytes32 remC1, uint256 remT1) = cu.anchorCommitOf(asset);
        assertEq(remC1, bytes32(0), "control anchor commit cleared");
        assertEq(remT1, 0, "control anchor commit time cleared");

        // Scenario 2 (disjoint rejection): at 250 bps, 975 ([951, 999]) and 1025 ([1000, 1050]) are disjoint via floor rounding.
        bytes32 asset2 = keccak256("R5-DISJOINT");
        CuOracle cu2 = new CuOracle(address(this), 1);
        cu2.setMarketRegistry(address(marketRegistry));
        cu2.updateMaxPriceMoveBps(250);
        cu2.registerAsset(asset2);
        cu2.grantRole(pub);
        cu2.setAnchorPublisher(anchor);
        vm.prank(anchor);
        cu2.acceptAnchorPublisher();
        bytes32 nS2 = keccak256("seed2");
        cu2.commitPrice(asset2, keccak256(abi.encodePacked(uint256(1000), nS2)), block.timestamp + 10);
        vm.warp(block.timestamp + 2);
        cu2.updatePrices(asset2, 1000, nS2);

        CuOracleAdapter adapter2 = new CuOracleAdapter(address(cu2), asset2, 2 hours);
        vm.startPrank(admin);
        vAMM vCu2 = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(vAMM.initialize, (address(clearingHouse), address(adapter2), 1000, 1_000e18, 1e24, 0, 100, 1e18))
                )
            )
        );
        vCu2.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: keccak256("R5-CU-MKT2"),
                vamm: address(vCu2),
                oracle: address(adapter2),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        vm.stopPrank();
        assertEq(cu2.handoverPriceBound(), 1 hours, "listed 2h adapter caps handoverPriceBound at 1h");

        cu2.transferOwnership(newOwner);
        vm.prank(anchor);
        cu2.suspendPublisher(pub);
        vm.warp(vm.getBlockTimestamp() + 61 minutes);

        uint256 tA2 = vm.getBlockTimestamp();
        bytes32 nA2 = keccak256("a2");
        vm.prank(anchor);
        cu2.commitPrice(asset2, keccak256(abi.encodePacked(uint256(975), nA2)), tA2 + 20);
        vm.warp(tA2 + 2);
        bytes32 nP2 = keccak256("p2");
        vm.prank(pub);
        cu2.commitPrice(asset2, keccak256(abi.encodePacked(uint256(1025), nP2)), tA2 + 22);
        vm.warp(tA2 + 4);
        vm.prank(pub);
        cu2.updatePrices(asset2, 1025, nP2);
        assertEq(cu2.getLatestPrice(asset2).price, 1025);

        // R5-L-8 fix rejects moving anchor -> emits anchorMoved=false, clears commit, updates suspension watermark
        vm.expectEmit(true, true, false, true, address(cu2));
        emit CuOracle.PriceRevealSuperseded(asset2, anchor, 975, tA2, false);
        vm.prank(anchor);
        cu2.updatePrices(asset2, 975, nA2);
        assertEq(cu2.ownerAnchorPrices(asset2), 1000, "R5-L-8: disjoint superseded anchor step rejected");
        (bytes32 remC2, uint256 remT2) = cu2.anchorCommitOf(asset2);
        assertEq(remC2, bytes32(0), "R5-L-8: rejected superseded anchor commit cleared");
        assertEq(remT2, 0, "R5-L-8: rejected superseded anchor commit time cleared");
        assertTrue(cu2.publisherSuspended(pub, asset2), "R5-L-8: suspension watermark active right after superseded reveal");

        // After anchor stays silent past handoverPriceBound (1h), lockout lifts and pub refreshes before maxAge (2h)
        vm.warp(block.timestamp + 61 minutes);
        assertFalse(cu2.publisherSuspended(pub, asset2), "R5-L-8: lockout expired after handoverPriceBound");
        bytes32 nP3 = keccak256("p3");
        vm.prank(pub);
        cu2.commitPrice(asset2, keccak256(abi.encodePacked(uint256(1000), nP3)), block.timestamp + 20);
        vm.warp(block.timestamp + 2);
        vm.prank(pub);
        cu2.updatePrices(asset2, 1000, nP3);
        assertEq(adapter2.getPrice(), 1000, "R5-L-8: regular publisher refreshes index cleanly, never goes stale");
    }

    // =========================================================================
    // R5-L-9: FundingKeeper.settleAll view-probes phase upgrades before settle
    //         and stays broadcast-safe on mocks / unchanged phases / duplicates
    // =========================================================================

    function test_R5_L9_FundingKeeperAcknowledgesPhaseUpgradeBeforeSettling() public {
        uint256 t0 = 40_000_000;
        vm.warp(t0);
        R4ArbitrumPhaseProxy qFeed = new R4ArbitrumPhaseProxy();
        qFeed.addPhase(1, 1, 1e12);
        qFeed.activatePhase(1);
        qFeed.pushOn(1, 1e8, t0);

        vm.startPrank(admin);
        Oracle qOracle = new Oracle();
        qOracle.setPriceFeed("USDC", address(qFeed));
        qOracle.setPriceStalePeriodForToken("USDC", 30 minutes);
        vault.setOracle(address(qOracle));
        vm.stopPrank();

        // Deploy a second market sharing the same USDC quote token to test quote deduplication
        (, vAMM mvB) = _deployIsolatedMarket(MKT_B, insuranceFund, feeRouter);
        fundAndDeposit(alice, 10_000 * USDC_UNIT);
        fundAndDeposit(bob, 10_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.openPosition(MKT_B, true, 1e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(MKT_B, false, 1e18, 0, block.timestamp);
        clearingHouse.settleFunding(ETH_PERP, address(0));
        clearingHouse.settleFunding(MKT_B, address(0));

        // Across BOTH runs below (unchanged phase + phase upgrade across 2 duplicate USDC markets),
        // recordPriceResume("USDC") MUST be invoked exactly once total (0 on run 1, 1 on run 2).
        vm.expectCall(address(qOracle), abi.encodeCall(Oracle.recordPriceResume, ("USDC")), 1);

        // 1. No phase change: settleAll settles both markets without calling recordPriceResume
        FundingKeeper keeper = new FundingKeeper();
        bytes32[] memory ids = new bytes32[](2);
        ids[0] = ETH_PERP;
        ids[1] = MKT_B;
        vm.warp(t0 + 5 minutes);
        keeper.settleAll(address(clearingHouse), ids);
        assertEq(qOracle.feedPhase("USDC"), 1, "R5-L-9: feedPhase still 1 when phase unchanged");

        // 2. Phase upgrade 1 -> 2 at t0 + 10m; settleAll at t0 + 20m MUST call recordPriceResume once BEFORE settleFunding!
        qFeed.addPhase(2, 1, 1e12);
        vm.warp(t0 + 10 minutes);
        qFeed.pushOn(2, 1e8, t0 + 10 minutes);
        qFeed.activatePhase(2);

        vm.warp(t0 + 20 minutes);
        vm.recordLogs();
        keeper.settleAll(address(clearingHouse), ids);
        Vm.Log[] memory upgradeLogs = vm.getRecordedLogs();
        uint256 resumeLogIdx = type(uint256).max;
        uint256 firstFundingLogIdx = type(uint256).max;
        uint256 resumeCount;
        for (uint256 i = 0; i < upgradeLogs.length; i++) {
            if (upgradeLogs[i].emitter == address(qOracle) && upgradeLogs[i].topics[0] == Oracle.PriceRestoredAtRecorded.selector) {
                resumeCount++;
                if (resumeLogIdx == type(uint256).max) resumeLogIdx = i;
            }
            if (upgradeLogs[i].emitter == address(vamm) && upgradeLogs[i].topics[0] == vAMM.FundingPoked.selector) {
                if (firstFundingLogIdx == type(uint256).max) firstFundingLogIdx = i;
            }
        }
        assertEq(resumeCount, 1, "R5-L-9: recordPriceResume called exactly once across duplicate USDC markets");
        assertTrue(resumeLogIdx != type(uint256).max, "R5-L-9: PriceRestoredAtRecorded emitted");
        assertTrue(firstFundingLogIdx != type(uint256).max, "R5-L-9: FundingPoked emitted");
        assertLt(resumeLogIdx, firstFundingLogIdx, "R5-L-9: recordPriceResume executed BEFORE settleFunding");
        assertEq(qOracle.feedPhase("USDC"), 2, "R5-L-9: feedPhase updated to 2");

        // Warp past phase 1 stale period (t0 + 30m) while phase 2 stays fresh -> funding still accrues!
        vm.warp(t0 + 35 minutes);
        qFeed.pushOn(2, 1e8, t0 + 35 minutes);
        vm.warp(t0 + 50 minutes);
        qFeed.pushOn(2, 1e8, t0 + 50 minutes);
        assertEq(
            qOracle.priceLiveSeconds("USDC", t0 + 20 minutes, t0 + 50 minutes, 1 hours),
            30 minutes,
            "R5-L-9: FundingKeeper acknowledged phase 2 so post-upgrade live seconds keep accruing"
        );
        assertTrue(address(mvB) != address(0));

        // 3. MockOracle (lacks feedPhase / sequencerFeedPhase): settleAll skips probes cleanly with zero reverts
        vm.prank(admin);
        vault.setOracle(address(oracle));
        vm.warp(t0 + 55 minutes);
        keeper.settleAll(address(clearingHouse), ids);
    }

    // =========================================================================
    // R5-L-7 & R5-S-1: Cutover CuOracle maxAge preflight & SeedAndUnpause guard
    // =========================================================================

    function test_R5_L7_And_S1_CutoverMaxAgeAndSeedAllowlistGuard() public {
        // R5-L-7: MultisigKeyCutover._requireCuOracleMaxAge rejects 15m maxAge, accepts 12h & 0
        R5CutoverMaxAgeHarness cutHarness = new R5CutoverMaxAgeHarness();
        CuOracle cuShort = new CuOracle(address(this), 1);
        cuShort.setMarketRegistry(address(marketRegistry));
        bytes32 aShort = keccak256("R5-SHORT");
        cuShort.registerAsset(aShort);
        bytes32 nShort = keccak256("ns1");
        cuShort.commitPrice(aShort, keccak256(abi.encodePacked(uint256(100e18), nShort)), block.timestamp + 10);
        vm.warp(block.timestamp + 2);
        cuShort.updatePrices(aShort, 100e18, nShort);

        // Unbounded (no markets yet -> minActiveMaxAge == 0) passes
        cutHarness.requireCuOracleMaxAgePublic(address(cuShort), address(marketRegistry));

        // Mock minActiveMaxAge = 15 minutes (< 2 * (10 min + 1s)) -> reverts
        vm.mockCall(
            address(marketRegistry),
            abi.encodeWithSignature("minActiveMaxAge(address)", address(cuShort)),
            abi.encode(uint256(15 minutes))
        );
        vm.expectRevert(bytes("CuOracle adapter maxAge too short for handover lockout"));
        cutHarness.requireCuOracleMaxAgePublic(address(cuShort), address(marketRegistry));

        // Mock minActiveMaxAge = 12 hours -> passes
        vm.mockCall(
            address(marketRegistry),
            abi.encodeWithSignature("minActiveMaxAge(address)", address(cuShort)),
            abi.encode(uint256(12 hours))
        );
        cutHarness.requireCuOracleMaxAgePublic(address(cuShort), address(marketRegistry));
        vm.clearMockedCalls();

        // R5-S-1: SeedAndUnpauseH100 refuses to turn off a pre-existing enforced allowlist
        R4SeedAndUnpauseHarness seedHarness = new R4SeedAndUnpauseHarness();
        seedHarness.requireAllowlistGuardPublic(false, false);
        seedHarness.requireAllowlistGuardPublic(false, true);
        seedHarness.requireAllowlistGuardPublic(true, true);
        vm.expectRevert(bytes("allowlist already enforced; set KEEP_ALLOWLIST_ENFORCED=true"));
        seedHarness.requireAllowlistGuardPublic(true, false);
    }

    // =========================================================================
    // Final Fresh-Audit Fixes: L-3 (MarketRegistry vAMM funding probe),
    // L-4 (CuOracle.removeAnchorPublisher clears nomination), L-5 (vAMM
    // price-only reset with balanced OI >= reserveBase), I-2 (suspended maker
    // commit replaceable in handover), I-4 (oracle setMarketRegistry probe)
    // =========================================================================

    function test_FinalAudit_L3_L4_L5_I2_I4_Regressions() public {
        // --- L-3: MarketRegistry.addMarket rejects stub vAMM lacking funding-epoch / OI getters (and accepts control with them) ---
        R6StubVamm stubVamm = new R6StubVamm(address(marketRegistry), address(clearingHouse), address(oracle));
        vm.prank(admin);
        vm.expectRevert();
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: keccak256("R6-STUB-MKT"),
                vamm: address(stubVamm),
                oracle: address(oracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        // Control: identical stub implementing the 8 funding-epoch & OI getters lists cleanly at exact 2,000e18 mark
        R6FullStubVamm fullStub = new R6FullStubVamm(address(marketRegistry), address(clearingHouse), address(oracle));
        bytes32 ctrlId = keccak256("R6-STUB-CTRL");
        vm.prank(admin);
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: ctrlId,
                vamm: address(fullStub),
                oracle: address(oracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        assertEq(marketRegistry.getMarket(ctrlId).vamm, address(fullStub), "L-3 control: full stub lists cleanly");

        // --- L-4 + I-2: removeAnchorPublisher clears pendingAnchorPublisher; suspended publisher commit replaceable ---
        vm.warp(1_760_000_000);
        address pub1 = makeAddr("r6Pub1");
        address pub2 = makeAddr("r6Pub2");
        address keyA = makeAddr("r6KeyA");
        address keyB = makeAddr("r6KeyB");
        address newOwner = makeAddr("r6NewOwner");
        bytes32 asset = keccak256("R6-ETH");

        CuOracle cu = new CuOracle(address(this), 1);
        cu.registerAsset(asset);
        cu.setMarketRegistry(address(marketRegistry));
        cu.grantRole(pub1);
        cu.grantRole(pub2);
        bytes32 nSeed = keccak256("r6seed");
        cu.commitPrice(asset, keccak256(abi.encodePacked(uint256(2_000e18), nSeed)), vm.getBlockTimestamp() + 10);
        vm.warp(vm.getBlockTimestamp() + 2);
        cu.updatePrices(asset, 2_000e18, nSeed);

        cu.setAnchorPublisher(keyA);
        vm.prank(keyA);
        cu.acceptAnchorPublisher();
        cu.setAnchorPublisher(keyB); // open nomination
        assertEq(cu.pendingAnchorPublisher(), keyB);

        // L-4: removeAnchorPublisher MUST clear pendingAnchorPublisher so keyB cannot accept
        cu.removeAnchorPublisher();
        assertEq(cu.anchorPublisher(), address(0), "L-4: anchorPublisher cleared");
        assertEq(cu.pendingAnchorPublisher(), address(0), "L-4: pendingAnchorPublisher cleared");
        vm.prank(keyB);
        vm.expectRevert(CuOracle.NotPendingAnchorPublisher.selector);
        cu.acceptAnchorPublisher();

        // I-2: during handover with idle anchor, a suspended publisher's pending commit can be replaced by pub2
        cu.setAnchorPublisher(keyA);
        vm.prank(keyA);
        cu.acceptAnchorPublisher();
        cu.transferOwnership(newOwner);
        vm.prank(keyA);
        cu.suspendPublisher(pub1); // anchor has NOT revealed -> publisherSuspended(pub1) is false, _suspendedInWindow(pub1) is true

        vm.warp(vm.getBlockTimestamp() + 10);
        bytes32 c1 = keccak256(abi.encodePacked(uint256(2_010e18), keccak256("c1")));
        vm.prank(pub1);
        cu.commitPrice(asset, c1, vm.getBlockTimestamp() + 10);

        // L-1 + I-2: pub1's commitment is protected inside the short hold window (62s at D=1s),
        // then replaceable by pub2 once the short hold lapses (far below maxCommitAge = 1h).
        vm.warp(vm.getBlockTimestamp() + 2);
        bytes32 c2 = keccak256(abi.encodePacked(uint256(2_005e18), keccak256("c2")));
        vm.prank(pub2);
        vm.expectRevert(CuOracle.CommitPendingFromAnotherPublisher.selector);
        cu.commitPrice(asset, c2, vm.getBlockTimestamp() + 10);

        vm.warp(vm.getBlockTimestamp() + 60); // t0 + 62s: short hold expired
        vm.prank(pub2);
        cu.commitPrice(asset, c2, vm.getBlockTimestamp() + 10);
        assertEq(cu.commitOwners(asset), pub2, "I-2: non-suspended publisher replaced abandoned commit after short hold");

        // --- L-5: price-only resetReserves succeeds when balanced OI >= reserveBase ---
        fundAndDeposit(alice, 5_000_000 * USDC_UNIT);
        fundAndDeposit(bob, 5_000_000 * USDC_UNIT);
        // Initial base reserve is 1,000e18; open balanced 1,020e18 per side (> reserveBase)
        for (uint256 i = 0; i < 51; i++) {
            vm.prank(alice);
            clearingHouse.openPosition(ETH_PERP, true, 20e18, 0, vm.getBlockTimestamp());
            vm.prank(bob);
            clearingHouse.openPosition(ETH_PERP, false, 20e18, 0, vm.getBlockTimestamp());
        }
        (uint256 baseRes,) = vamm.getReserves();
        assertGt(vamm.totalShortOI(), baseRes, "balanced OI exceeds base reserve");
        assertEq(vamm.totalLongOI(), vamm.totalShortOI(), "OI balanced");

        vm.warp(vm.getBlockTimestamp() + vamm.RESET_COOLDOWN() + 1);
        uint256 target = vamm.getMarkPrice() * 105 / 100;
        oracle.setPrice(target);
        vm.prank(admin);
        vamm.resetReserves(target, baseRes);
        assertApproxEqAbs(vamm.getMarkPrice(), target, 1e6, "L-5: price-only reset succeeded with balanced OI > reserveBase");

        // --- I-4: MultiAssetOracle & UpdatableETHOracle setMarketRegistry reject non-registry addresses ---
        MultiAssetOracle mao = new MultiAssetOracle();
        vm.expectRevert();
        mao.setMarketRegistry(address(0xBEEF));
        mao.setMarketRegistry(address(marketRegistry));
        assertEq(mao.marketRegistry(), address(marketRegistry), "I-4: MultiAssetOracle accepted valid registry");

        UpdatableETHOracle ueo = new UpdatableETHOracle(2_000e18);
        vm.expectRevert();
        ueo.setMarketRegistry(address(0xBEEF));
        ueo.setMarketRegistry(address(marketRegistry));
        assertEq(ueo.marketRegistry(), address(marketRegistry), "I-4: UpdatableETHOracle accepted valid registry");
    }
}
