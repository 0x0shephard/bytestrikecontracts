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
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {IFeeRouter} from "../../src/Interfaces/IFeeRouter.sol";
import {AdminHandoverRules} from "../../src/Libraries/AdminHandoverRules.sol";
import {BudgetedTransfer} from "../../src/Libraries/BudgetedTransfer.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {PostDeploymentSetup} from "../../script/PostDeploymentSetup.s.sol";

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

/// @title R4_FixesTest
/// @notice Permanent regression suite for Round 4 fixes (R4-M-1, R4-L-1/2/4/8/10..19/21, R4-I-2..10/16/18, R4-S-2/6).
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
        // Drain default insuranceFund to exactly 100 USDC (partial coverage)
        uint256 bal = insuranceFund.balance();
        if (bal > 100 * USDC_UNIT) {
            vm.prank(address(clearingHouse));
            insuranceFund.payout(treasury, bal - 100 * USDC_UNIT);
        }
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
        // Make Alice liquidatable by moving index
        oracle.setPrice(1_500e18);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 5e18, 0);

        // Hard solvency invariant: vault raw balance MUST cover ALL balances + fundingPot + fundingSurplus
        uint256 finalClaims = vault.totalBalances(address(usdc)) + clearingHouse.fundingPot(ETH_PERP)
            + clearingHouse.fundingSurplus(ETH_PERP);
        assertGe(
            usdc.balanceOf(address(vault)),
            finalClaims,
            "R4-L-2: fundingPot never inflated by unbacked haircut credit"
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

        vm.expectEmit(false, false, false, true, address(vamm));
        emit vAMM.FundingPublishDeferred(accBefore, uint64(t0 + 400));
        vm.prank(address(marketRegistry));
        vamm.onIndexPublish();
        assertEq(vamm.lastFundingTimestamp(), accBefore, "clock unchanged on deferred publish");
    }

    // =========================================================================
    // R4-L-19: lockMarginTopUp reverts QuoteOracleUnavailable on quote outage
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
        // R4-S-2: $['0'] bracket JSONPath parses numeric-key batch JSON
        string memory sample = '{"0":{"adapter":"0x00000000000000000000000000000000000000A1","imrBps":1000}}';
        string memory p = string.concat("$['", vm.toString(uint256(0)), "']");
        assertEq(vm.parseJsonAddress(sample, string.concat(p, ".adapter")), address(0xA1));
        assertEq(vm.parseJsonUint(sample, string.concat(p, ".imrBps")), 1000);

        // R4-S-6: PostDeploymentSetup._setupMarket executes addMarket + setRiskParams + setLiquidationPriceBand cleanly
        R4PostDeploymentHarness harness = new R4PostDeploymentHarness();
        MarketRegistry mr2 = new MarketRegistry();
        CollateralVault cv2 = new CollateralVault();
        MockOracle mo2 = new MockOracle(3_000e18, 18);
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
    }
}
