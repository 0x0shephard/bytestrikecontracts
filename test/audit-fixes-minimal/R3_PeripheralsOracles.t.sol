// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {BaseTest} from "../BaseTest.sol";
import {CutoverFixture} from "../utils/CutoverFixture.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {CollateralVault} from "../../src/CollateralVault.sol";
import {MarketRegistry} from "../../src/MarketRegistry.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../../src/ClearingHouseLogic.sol";
import {ClearingHouseFunding} from "../../src/ClearingHouseFunding.sol";
import {vAMM} from "../../src/vAMM.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {IFeeRouter} from "../../src/Interfaces/IFeeRouter.sol";
import {AdminHandoverRules} from "../../src/Libraries/AdminHandoverRules.sol";
import {
    Oracle,
    Oracle_IncompatibleFeed,
    PriceIsStale
} from "../../src/Oracle/Oracle.sol";
import {CuOracle} from "../../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../../src/Oracle/CuOracleAdapter.sol";
import {CutoverBase} from "../../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../../script/MultisigKeyCutover.s.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

// =============================================================================
// Helper mocks (prefixed R3_ to avoid symbol collisions)
// =============================================================================

/// @dev OZ5 flat sender-surcharge token.
contract R3FlatSurchargeToken is MockERC20 {
    uint256 public immutable surcharge;

    constructor(uint256 surcharge_, uint8 dec_) MockERC20("R3FlatSurcharge", "R3FST", dec_) {
        surcharge = surcharge_;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 bal = balanceOf(from);
            uint256 need = value + surcharge;
            if (bal < need) revert ERC20InsufficientBalance(from, bal, need);
            if (surcharge > 0) super._update(from, address(0), surcharge);
        }
        super._update(from, to, value);
    }
}

/// @dev Recipient-side flat fee-on-transfer token delivering 0 when amount <= flatFee.
contract R3RecipientFlatFeeToken is MockERC20 {
    uint256 public immutable flatFee;

    constructor(uint256 flatFee_) MockERC20("R3RecipientFlatFee", "R3RFF", 6) {
        flatFee = flatFee_;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value < flatFee ? value : flatFee;
            super._update(from, address(0), fee);
            if (value > fee) super._update(from, to, value - fee);
            return;
        }
        super._update(from, to, value);
    }
}

/// @dev Legacy FeeRouter mock lacking totalOwed(), tradeFundOwed(), and liqFundOwed().
contract R3LegacyFeeRouter {
    address public immutable quoteToken;
    address public immutable insuranceFund;

    constructor(address quoteToken_, address insuranceFund_) {
        quoteToken = quoteToken_;
        insuranceFund = insuranceFund_;
    }
}

/// @dev Dual-entry / aliased token whose transfer moves the underlying quote token balance.
contract R3AliasedQuoteToken {
    MockERC20 public immutable underlying;

    constructor(MockERC20 underlying_) {
        underlying = underlying_;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        underlying.burn(msg.sender, amount);
        underlying.mint(to, amount);
        return true;
    }
}

/// @dev Malicious token whose transfer attempts to reenter InsuranceFund.payout().
contract R3ReentrantRescueToken {
    InsuranceFund public immutable fund;
    address public immutable target;
    uint256 public immutable drainAmount;

    constructor(InsuranceFund fund_, address target_, uint256 drainAmount_) {
        fund = fund_;
        target = target_;
        drainAmount = drainAmount_;
    }

    function transfer(address, uint256) external returns (bool) {
        fund.payout(target, drainAmount);
        return true;
    }
}

/// @dev Underlying aggregator contract for a single Chainlink phase.
contract R3PhaseAggregator {
    struct R {
        int256 answer;
        uint256 updatedAt;
    }

    mapping(uint80 => R) internal rounds;
    uint64 public aggRound;
    uint80 public latestAggId;

    function push(int256 answer) external {
        aggRound += 1;
        latestAggId = uint80(aggRound);
        rounds[latestAggId] = R(answer, block.timestamp);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        R memory r = rounds[latestAggId];
        return (latestAggId, r.answer, r.updatedAt, r.updatedAt, latestAggId);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        R memory r = rounds[id];
        return (id, r.answer, r.updatedAt, r.updatedAt, id);
    }

    function minAnswer() external pure returns (int192) {
        return 1;
    }

    function maxAnswer() external pure returns (int192) {
        return type(int192).max;
    }
}

/// @dev Chainlink-style proxy exposing phaseAggregators(uint16) across phase upgrades.
contract R3PhaseProxyWithAgg {
    mapping(uint16 => address) public phaseAggregators;
    uint16 public currentPhase = 1;

    constructor() {
        phaseAggregators[1] = address(new R3PhaseAggregator());
    }

    function push(int256 answer) public {
        R3PhaseAggregator(phaseAggregators[currentPhase]).push(answer);
    }

    function upgrade(int256 answer) external {
        currentPhase += 1;
        R3PhaseAggregator next = new R3PhaseAggregator();
        phaseAggregators[currentPhase] = address(next);
        next.push(answer);
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        (uint80 aggId, int256 ans, uint256 s, uint256 u, uint80 ansId) =
            R3PhaseAggregator(phaseAggregators[currentPhase]).latestRoundData();
        uint80 pId = (uint80(currentPhase) << 64) | uint80(uint64(aggId));
        uint80 pAns = (uint80(currentPhase) << 64) | uint80(uint64(ansId));
        return (pId, ans, s, u, pAns);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        uint16 p = uint16(id >> 64);
        address agg = phaseAggregators[p];
        if (agg == address(0)) return (id, 0, 0, 0, 0);
        uint80 aggId = uint80(uint64(id));
        (, int256 ans, uint256 s, uint256 u, uint80 ansId) = R3PhaseAggregator(agg).getRoundData(aggId);
        uint80 pAns = (uint80(p) << 64) | uint80(uint64(ansId));
        return (id, ans, s, u, pAns);
    }
}

/// @dev Chainlink-style phased proxy WITHOUT phaseAggregators(uint16) (exercises feedPhaseLastRound fallback).
contract R3PhaseProxyNoAgg {
    struct R {
        int256 answer;
        uint256 updatedAt;
    }

    mapping(uint80 => R) internal rounds;
    uint16 public phase = 1;
    uint64 public aggRound;
    uint80 public latestId;
    bool public revertLatest;

    function push(int256 answer) public {
        aggRound += 1;
        latestId = (uint80(phase) << 64) | uint80(aggRound);
        rounds[latestId] = R(answer, block.timestamp);
    }

    function pushAt(uint16 p, uint64 r, int256 answer, uint256 updatedAt, bool makeLatest) external {
        uint80 id = (uint80(p) << 64) | uint80(r);
        rounds[id] = R(answer, updatedAt);
        if (makeLatest) {
            phase = p;
            aggRound = r;
            latestId = id;
        }
    }

    function upgrade(int256 answer) external {
        phase += 1;
        aggRound = 0;
        push(answer);
    }

    function setRevertLatest(bool rev) external {
        revertLatest = rev;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        require(!revertLatest, "R3Feed: down");
        R memory r = rounds[latestId];
        return (latestId, r.answer, r.updatedAt, r.updatedAt, latestId);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        R memory r = rounds[id];
        return (id, r.answer, r.updatedAt, r.updatedAt, id);
    }

    function minAnswer() external pure returns (int192) {
        return 1;
    }

    function maxAnswer() external pure returns (int192) {
        return type(int192).max;
    }
}

/// @dev Sequencer uptime proxy supporting phase upgrades and multi-round histories.
contract R3UptimePhaseProxy {
    struct R {
        int256 status;
        uint256 startedAt;
    }

    mapping(uint80 => R) internal rounds;
    uint16 public phase = 1;
    uint64 public aggRound;
    uint80 public latestId;

    function record(int256 status, uint256 startedAt) public {
        aggRound += 1;
        latestId = (uint80(phase) << 64) | uint80(aggRound);
        rounds[latestId] = R(status, startedAt);
    }

    function upgrade(int256 status, uint256 startedAt) external {
        phase += 1;
        aggRound = 0;
        record(status, startedAt);
    }

    function decimals() external pure returns (uint8) {
        return 0;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        R memory r = rounds[latestId];
        return (latestId, r.status, r.startedAt, r.startedAt, latestId);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        R memory r = rounds[id];
        require(r.startedAt != 0, "No data present");
        return (id, r.status, r.startedAt, r.startedAt, id);
    }
}

/// @dev Simple bounded aggregator & proxy pair for cold-gas OOG testing (I-27).
contract R3SimpleAggregator {
    int256 public answer;
    uint256 public ts;
    int192 public constant minAnswer = -1;
    int192 public constant maxAnswer = type(int192).max;

    constructor(int256 a, uint256 t) {
        answer = a;
        ts = t;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, ts, ts, 1);
    }
}

contract R3SimpleProxy {
    R3SimpleAggregator public immutable aggregator;

    constructor(R3SimpleAggregator agg_) {
        aggregator = agg_;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return aggregator.latestRoundData();
    }
}

// =============================================================================
// Round 3 Batch 3a & 3b Peripherals, Oracles, Vault & Governance Tests
// =============================================================================

contract R3_PeripheralsOraclesTest is BaseTest {
    bytes32 internal constant R3_CU_ASSET = keccak256("R3-H100");
    uint256 internal _cuSalt;

    // =========================================================================
    // I-18: FeeRouter constructor validates insuranceFund.clearinghouse()
    // =========================================================================

    function test_I18_FeeRouterConstructorRejectsMismatchedFundClearingHouse() public {
        InsuranceFund wrongChFund = new InsuranceFund(address(usdc), makeAddr("otherCH"));
        vm.expectRevert(bytes("FR: fund CH mismatch"));
        new FeeRouter(address(usdc), address(wrongChFund), treasury, address(clearingHouse), 5_000, 5_000);
    }

    // =========================================================================
    // L-17 + I-17 + I-19: Gross tradePool / liqPool, atomic settleOwed, events
    // =========================================================================

    function test_L17_I17_I19_GrossPoolsReserveWithdrawTreasuryAndSettleOwedIsAllOrNothing() public {
        uint256 surcharge = 10_000;
        address chAddr = makeAddr("r3FeeCh");
        R3FlatSurchargeToken tkn = new R3FlatSurchargeToken(surcharge, 6);
        InsuranceFund ifund = new InsuranceFund(address(tkn), chAddr);
        FeeRouter router = new FeeRouter(address(tkn), address(ifund), treasury, chAddr, 5_000, 5_000);
        ifund.setFeeRouter(address(router), true);

        // 1. Trade fee deferral: 9_000 < surcharge -> gross tradePool = 9_000, tradeFundOwed = 4_500
        tkn.mint(address(router), 9_000);
        vm.expectEmit(true, false, false, true, address(router));
        emit IFeeRouter.FundShareDeferred(false, 4_500, 4_500);
        vm.expectEmit(false, false, false, true, address(router));
        emit IFeeRouter.TradeFeeRouted(9_000, 0, 0);
        vm.prank(chAddr);
        router.onTradeFee(9_000);

        assertEq(router.tradeFundOwed(), 4_500, "tradeFundOwed recorded");
        assertEq(router.tradePool(), 9_000, "gross tradePool reserved");
        assertEq(router.totalOwed(), 4_500, "totalOwed matches");

        // 2. tradePool (9_000), not merely tradeFundOwed (4_500), is reserved against withdrawTreasury:
        //    mint 10_000 extra -> bal = 19_000; withdrawing 1 costs 10_001 leaving 8_999 (>= 4_500 but < 9_000)
        uint256 snap = vm.snapshotState();
        tkn.mint(address(router), 10_000);
        vm.prank(treasury);
        vm.expectRevert(bytes("FR: owed to fund"));
        router.withdrawTreasury(treasury, 1);

        // With 1 more unit (bal = 19_001), withdrawing 1 leaves exactly 9_000 == tradePool -> succeeds
        tkn.mint(address(router), 1);
        vm.prank(treasury);
        router.withdrawTreasury(treasury, 1);
        assertEq(tkn.balanceOf(address(router)), 9_000, "exact gross tradePool preserved");
        vm.revertToState(snap);

        // 3. Liquidation penalty deferral: 9_000 -> liqPool = 9_000, liqFundOwed = 4_500
        tkn.mint(address(router), 9_000);
        vm.expectEmit(true, false, false, true, address(router));
        emit IFeeRouter.FundShareDeferred(true, 4_500, 4_500);
        vm.expectEmit(false, false, false, true, address(router));
        emit IFeeRouter.LiquidationPenaltyRouted(9_000, 0, 0);
        vm.prank(chAddr);
        router.onLiquidationPenalty(9_000);

        assertEq(router.liqFundOwed(), 4_500, "liqFundOwed recorded");
        assertEq(router.liqPool(), 9_000, "gross liqPool reserved");
        assertEq(router.totalOwed(), 9_000, "combined totalOwed");

        // Verify liqPool + tradePool (18_000) reserved against withdrawTreasury
        uint256 snap2 = vm.snapshotState();
        tkn.mint(address(router), 10_000); // bal = 28_000; withdraw(1) leaves 17_999 < 18_000
        vm.prank(treasury);
        vm.expectRevert(bytes("FR: owed to fund"));
        router.withdrawTreasury(treasury, 1);
        vm.revertToState(snap2);

        // 4. settleOwed() is all-or-nothing: bal = 18_000 can deliver at most 8_000 < 9_000 -> reverts
        vm.expectRevert(bytes("FR: settle short"));
        router.settleOwed();
        assertEq(router.tradeFundOwed(), 4_500, "tradeFundOwed unchanged on revert");
        assertEq(router.liqFundOwed(), 4_500, "liqFundOwed unchanged on revert");
        assertEq(router.tradePool(), 9_000, "tradePool unchanged on revert");
        assertEq(router.liqPool(), 9_000, "liqPool unchanged on revert");

        // 5. Top up 1_000 (bal = 19_000 = 9_000 owed + 10_000 surcharge) -> settleOwed() succeeds atomically
        tkn.mint(address(router), 1_000);
        vm.expectEmit(false, false, false, true, address(router));
        emit IFeeRouter.FundOwedSettled(9_000, 19_000);
        router.settleOwed();

        assertEq(tkn.balanceOf(address(ifund)), 9_000, "InsuranceFund paid full owed amount");
        assertEq(router.tradeFundOwed(), 0, "tradeFundOwed cleared");
        assertEq(router.liqFundOwed(), 0, "liqFundOwed cleared");
        assertEq(router.tradePool(), 0, "tradePool cleared");
        assertEq(router.liqPool(), 0, "liqPool cleared");
        assertEq(router.totalOwed(), 0, "totalOwed cleared");

        // Subsequent settleOwed() when totalOwed == 0 is a clean no-op
        router.settleOwed();
    }

    function test_I17_I19_GrossPoolCatchUpAndFundShareWrittenOffEmission() public {
        uint256 surcharge = 10_000;
        address chAddr = makeAddr("r3WriteOffCh");
        R3FlatSurchargeToken tkn = new R3FlatSurchargeToken(surcharge, 6);
        InsuranceFund ifund = new InsuranceFund(address(tkn), chAddr);
        FeeRouter router = new FeeRouter(address(tkn), address(ifund), treasury, chAddr, 5_000, 5_000);
        ifund.setFeeRouter(address(router), true);

        // Push 1: 9_000 deferred -> tradeFundOwed = 4_500, tradePool = 9_000
        tkn.mint(address(router), 9_000);
        vm.prank(chAddr);
        router.onTradeFee(9_000);

        // Push 2: 9_000 -> combined budget = 18_000, target = 9_000 -> sends 8_000 (cost 18_000),
        // writes off unbacked 1_000 shortfall and emits FundShareWrittenOff(false, 1_000)
        tkn.mint(address(router), 9_000);
        vm.expectEmit(true, false, false, true, address(router));
        emit IFeeRouter.FundShareWrittenOff(false, 1_000);
        vm.expectEmit(false, false, false, true, address(router));
        emit IFeeRouter.TradeFeeRouted(9_000, 8_000, 0);
        vm.prank(chAddr);
        router.onTradeFee(9_000);

        assertEq(tkn.balanceOf(address(ifund)), 8_000, "gross pool paid 8_000 instead of 3_500");
        assertEq(router.tradeFundOwed(), 0, "owed cleared");
        assertEq(router.tradePool(), 0, "pool cleared");

        // Recipient-side NothingDelivered also emits FundShareWrittenOff
        R3RecipientFlatFeeToken rff = new R3RecipientFlatFeeToken(100);
        InsuranceFund rffFund = new InsuranceFund(address(rff), chAddr);
        FeeRouter rffRouter = new FeeRouter(address(rff), address(rffFund), treasury, chAddr, 5_000, 5_000);
        rffFund.setFeeRouter(address(rffRouter), true);

        rff.mint(address(rffRouter), 50);
        vm.expectEmit(true, false, false, true, address(rffRouter));
        emit IFeeRouter.FundShareWrittenOff(false, 25);
        vm.expectEmit(false, false, false, true, address(rffRouter));
        emit IFeeRouter.TradeFeeRouted(50, 0, 50);
        vm.prank(chAddr);
        rffRouter.onTradeFee(50);
    }

    // =========================================================================
    // L-15: setInsuranceFund and setSplits(0) blocked while owed > 0
    // =========================================================================

    function test_L15_SetInsuranceFundAndZeroingSplitsBlockedUntilSettleOwed() public {
        uint256 surcharge = 10_000;
        address chAddr = makeAddr("r3L15Ch");
        R3FlatSurchargeToken tkn = new R3FlatSurchargeToken(surcharge, 6);
        InsuranceFund fund1 = new InsuranceFund(address(tkn), chAddr);
        InsuranceFund fund2 = new InsuranceFund(address(tkn), chAddr);
        FeeRouter router = new FeeRouter(address(tkn), address(fund1), treasury, chAddr, 5_000, 5_000);
        fund1.setFeeRouter(address(router), true);
        fund2.setFeeRouter(address(router), true);

        // Accrue tradeFundOwed only (liqFundOwed == 0)
        tkn.mint(address(router), 9_000);
        vm.prank(chAddr);
        router.onTradeFee(9_000);
        assertEq(router.tradeFundOwed(), 4_500);
        assertEq(router.liqFundOwed(), 0);

        // Zeroing trade split reverts; zeroing liq split succeeds while liqFundOwed == 0
        vm.expectRevert(bytes("FR: owed to fund"));
        router.setSplits(0, 5_000);

        router.setSplits(5_000, 0);
        router.setSplits(5_000, 5_000);

        // setInsuranceFund reverts while tradeFundOwed > 0
        vm.expectRevert(bytes("FR: owed to fund"));
        router.setInsuranceFund(address(fund2));

        // Accrue liqFundOwed as well
        tkn.mint(address(router), 9_000);
        vm.prank(chAddr);
        router.onLiquidationPenalty(9_000);
        assertEq(router.liqFundOwed(), 4_500);

        vm.expectRevert(bytes("FR: owed to fund"));
        router.setSplits(5_000, 0);
        vm.expectRevert(bytes("FR: owed to fund"));
        router.setInsuranceFund(address(fund2));

        // After top-up and settleOwed(), both zeroing splits and setInsuranceFund succeed
        tkn.mint(address(router), 1_000);
        router.settleOwed();
        assertEq(router.totalOwed(), 0);

        router.setSplits(0, 0);
        router.setInsuranceFund(address(fund2));
        assertEq(router.insuranceFund(), address(fund2));
    }

    // =========================================================================
    // L-16: InsuranceFund.setFeeRouter(router, false) checks router owed even
    //       when registry == address(0) and tolerates legacy routers
    // =========================================================================

    function test_L16_SetFeeRouterBlocksDisableWhileOwedWithoutRegistryAndAllowsLegacyRouter() public {
        uint256 surcharge = 10_000;
        // EOA clearinghouse -> InsuranceFund._marketRegistry() returns address(0)
        address eoaCh = makeAddr("r3L16EoaCh");
        R3FlatSurchargeToken tkn = new R3FlatSurchargeToken(surcharge, 6);
        InsuranceFund standaloneFund = new InsuranceFund(address(tkn), eoaCh);
        FeeRouter router = new FeeRouter(address(tkn), address(standaloneFund), treasury, eoaCh, 5_000, 5_000);
        standaloneFund.setFeeRouter(address(router), true);

        // Defer a fund share so router owes standaloneFund
        tkn.mint(address(router), 9_000);
        vm.prank(eoaCh);
        router.onTradeFee(9_000);
        assertGt(router.totalOwed(), 0);

        // Disabling router MUST revert even though registry == address(0)
        vm.expectRevert(bytes("IF: router in use"));
        standaloneFund.setFeeRouter(address(router), false);

        // Once settled, disabling router succeeds
        tkn.mint(address(router), 6_000); // bal = 15_000 >= 4_500 + 10_000
        router.settleOwed();
        standaloneFund.setFeeRouter(address(router), false);
        assertFalse(standaloneFund.isRouter(address(router)), "router disabled after settleOwed");

        // Legacy router lacking totalOwed() / tradeFundOwed() / liqFundOwed() can still be disabled cleanly
        R3LegacyFeeRouter legacy = new R3LegacyFeeRouter(address(tkn), address(standaloneFund));
        standaloneFund.setFeeRouter(address(legacy), true);
        assertTrue(standaloneFund.isRouter(address(legacy)));
        standaloneFund.setFeeRouter(address(legacy), false);
        assertFalse(standaloneFund.isRouter(address(legacy)), "legacy router disabled cleanly");
    }

    // =========================================================================
    // L-28: InsuranceFund.rescueToken blocks aliased quote drain & reentrancy
    // =========================================================================

    function test_L28_RescueTokenBlocksAliasedQuoteDrainAndReentrancy() public {
        uint256 fundBefore = usdc.balanceOf(address(insuranceFund));
        assertGt(fundBefore, 1_000e18);

        // 1. Aliased token draining underlying quote balance reverts
        R3AliasedQuoteToken aliasTkn = new R3AliasedQuoteToken(usdc);
        vm.prank(admin);
        vm.expectRevert(bytes("IF: cannot rescue quote"));
        insuranceFund.rescueToken(address(aliasTkn), alice, 100e18);
        assertEq(usdc.balanceOf(address(insuranceFund)), fundBefore, "quote reserves untouched after alias attempt");

        // 2. Reentrant token calling back into payout() reverts with ReentrancyGuardReentrantCall
        R3ReentrantRescueToken reentTkn = new R3ReentrantRescueToken(insuranceFund, alice, 100e18);
        vm.startPrank(admin);
        insuranceFund.setAuthorized(address(reentTkn), true);
        vm.expectRevert(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        insuranceFund.rescueToken(address(reentTkn), alice, 1);
        insuranceFund.setAuthorized(address(reentTkn), false);
        vm.stopPrank();
        assertEq(usdc.balanceOf(address(insuranceFund)), fundBefore, "quote reserves untouched after reentry attempt");

        // 3. Control: rescuing a legitimate unrelated ERC20 still succeeds
        MockERC20 stray = new MockERC20("Stray", "STR", 18);
        stray.mint(address(insuranceFund), 50e18);
        vm.prank(admin);
        insuranceFund.rescueToken(address(stray), alice, 50e18);
        assertEq(stray.balanceOf(alice), 50e18, "unrelated stray token rescued");
        assertEq(usdc.balanceOf(address(insuranceFund)), fundBefore, "quote reserves intact");
    }

    // =========================================================================
    // L-19: Oracle K51 phase-split credit, cold 500k-gas publish, 100-round
    //       parity, and 300-round active-uptime-feed 255s bound
    // =========================================================================

    function test_L19_K51_AcknowledgedContinuousPhaseUpgradeCreditsFull1800sBothProxies() public {
        uint256 t0 = 1_000_000;
        vm.warp(t0);

        // --- Proxy A: exposes phaseAggregators(1) ---
        R3PhaseProxyWithAgg proxyA = new R3PhaseProxyWithAgg();
        proxyA.push(1e8);
        Oracle oA = new Oracle();
        oA.setPriceFeed("USDC", address(proxyA));
        oA.setPriceStalePeriodForToken("USDC", 1 hours);

        // Push a later phase-1 round (beyond initial observation) to verify phaseAggregators(1).latestRoundData()
        vm.warp(t0 + 15 minutes);
        proxyA.push(1e8);

        // Upgrade to phase 2 at +29m and acknowledge immediately
        vm.warp(t0 + 29 minutes);
        proxyA.upgrade(1e8);
        oA.recordPriceResume("USDC");

        vm.warp(t0 + 30 minutes);
        assertEq(
            oA.priceLiveSeconds("USDC", t0, t0 + 30 minutes, 1 hours),
            1_800,
            "phaseAggregators proxy credits full 1,800s across phase 1 + phase 2"
        );

        // --- Proxy B: no phaseAggregators -> feedPhaseLastRound + forward probe fallback ---
        vm.warp(t0);
        R3PhaseProxyNoAgg proxyB = new R3PhaseProxyNoAgg();
        proxyB.push(1e8);
        Oracle oB = new Oracle();
        oB.setPriceFeed("USDC", address(proxyB));
        oB.setPriceStalePeriodForToken("USDC", 1 hours);

        vm.warp(t0 + 15 minutes);
        proxyB.push(1e8);

        vm.warp(t0 + 29 minutes);
        proxyB.upgrade(1e8);
        oB.recordPriceResume("USDC");

        vm.warp(t0 + 30 minutes);
        assertEq(
            oB.priceLiveSeconds("USDC", t0, t0 + 30 minutes, 1 hours),
            1_800,
            "fallback feedPhaseLastRound proxy credits full 1,800s across phase 1 + phase 2"
        );
    }

    function test_L19_K51_UnseenUpgradeCreditsOldPhase1740sAndZeroForNewPhase() public {
        uint256 t0 = 1_000_000;
        vm.warp(t0);

        R3PhaseProxyWithAgg proxyA = new R3PhaseProxyWithAgg();
        R3PhaseProxyNoAgg proxyB = new R3PhaseProxyNoAgg();
        proxyA.push(1e8);
        proxyB.push(1e8);

        Oracle oA = new Oracle();
        oA.setPriceFeed("USDC", address(proxyA));
        oA.setPriceStalePeriodForToken("USDC", 1 hours);

        Oracle oB = new Oracle();
        oB.setPriceFeed("USDC", address(proxyB));
        oB.setPriceStalePeriodForToken("USDC", 1 hours);

        // Upgrade at +29m WITHOUT calling recordPriceResume: R4-L-13 + R4-L-15 intersect both readable
        // phases on (obsAt[prev], hi] so before-ack and after-ack produce identical live seconds (1,800s / 60s),
        // while priceResumedAt still holds the reaction window open until recordPriceResume runs!
        vm.warp(t0 + 29 minutes);
        proxyA.upgrade(1e8);
        proxyB.upgrade(1e8);

        vm.warp(t0 + 30 minutes);
        assertEq(
            oA.priceLiveSeconds("USDC", t0, t0 + 30 minutes, 1 hours),
            1_800,
            "unseen upgrade (phaseAggregators): 1,800s when both phases readable"
        );
        assertEq(
            oA.priceLiveSeconds("USDC", t0 + 29 minutes, t0 + 30 minutes, 1 hours),
            60,
            "unseen upgrade (phaseAggregators): 60s when both phases readable"
        );
        assertEq(oA.priceResumedAt("USDC", 30 minutes), t0 + 30 minutes, "reaction window held open (A)");

        assertEq(
            oB.priceLiveSeconds("USDC", t0, t0 + 30 minutes, 1 hours),
            1_800,
            "unseen upgrade (fallback): 1,800s when both phases readable"
        );
        assertEq(
            oB.priceLiveSeconds("USDC", t0 + 29 minutes, t0 + 30 minutes, 1 hours),
            60,
            "unseen upgrade (fallback): 60s when both phases readable"
        );
        assertEq(oB.priceResumedAt("USDC", 30 minutes), t0 + 30 minutes, "reaction window held open (B)");
    }

    function _setupL19LiveMarket(uint256 t0)
        internal
        returns (Oracle q, R3PhaseProxyNoAgg qFeed, R3UptimePhaseProxy uptime)
    {
        vm.warp(t0);
        qFeed = new R3PhaseProxyNoAgg();
        qFeed.push(1e8);
        uptime = new R3UptimePhaseProxy();
        uptime.record(0, t0 - 5 days);

        vm.startPrank(admin);
        q = new Oracle();
        q.setPriceFeed("USDC", address(qFeed));
        q.setPriceStalePeriodForToken("USDC", 1 hours);
        q.setSequencerUptimeFeed(address(uptime));
        vault.setOracle(address(q));
        vm.stopPrank();

        fundAndDeposit(alice, 20_000e18);
        fundAndDeposit(bob, 20_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 2e18, 0, block.timestamp);
        clearingHouse.settleFunding(ETH_PERP, alice);
    }

    function _coolL19(Oracle q, address qFeed, address uptime) internal {
        vm.cool(address(vamm));
        vm.cool(address(oracle));
        vm.cool(address(q));
        vm.cool(qFeed);
        vm.cool(uptime);
        vm.cool(address(vault));
        vm.cool(address(clearingHouse));
        vm.cool(address(marketRegistry));
    }

    function test_L19_ColdState500kGasOnIndexPublishCompletesWithinBudgetAndDefersCleanlyOnExhaustion() public {
        uint256 t0 = 10 days;
        (Oracle q, R3PhaseProxyNoAgg qFeed, R3UptimePhaseProxy uptime) = _setupL19LiveMarket(t0);
        uint256 baseSnap = vm.snapshotState();

        // --- (a) Within publish budget (32 price / 8 uptime): 4 index segments, 4 quote rounds ---
        oracle.setMarketRegistry(address(0));
        for (uint256 i = 1; i <= 4; i++) {
            vm.warp(t0 + i * 100);
            qFeed.push(1e8);
            if (i < 4) oracle.setPrice(INITIAL_ETH_PRICE + i * 5e18);
        }
        oracle.setMarketRegistry(address(marketRegistry));

        uint256 liveBeforeA = vamm.liveFundingSeconds();
        _coolL19(q, address(qFeed), address(uptime));
        vm.prank(address(marketRegistry));
        vamm.onIndexPublish{gas: 500_000}();

        assertEq(vamm.lastFundingTimestamp(), t0 + 400, "(a) onIndexPublish advanced lastFundingTimestamp");
        assertEq(vamm.liveFundingSeconds() - liveBeforeA, 400, "(a) accrued all 400s across 4 segments");

        // --- (b) Exceeding publish budget (40 quote rounds across 4 segments -> >32 price reads) ---
        vm.revertToState(baseSnap);
        oracle.setMarketRegistry(address(0));
        for (uint256 step = 1; step <= 40; step++) {
            vm.warp(t0 + step * 10);
            qFeed.push(1e8);
            if (step == 10) oracle.setPrice(INITIAL_ETH_PRICE + 5e18);
            else if (step == 20) oracle.setPrice(INITIAL_ETH_PRICE + 10e18);
            else if (step == 30) oracle.setPrice(INITIAL_ETH_PRICE + 15e18);
        }
        oracle.setMarketRegistry(address(marketRegistry));

        uint256 liveBeforeB = vamm.liveFundingSeconds();
        // Direct cold 500k-gas call must NOT revert and must NOT advance lastFundingTimestamp
        _coolL19(q, address(qFeed), address(uptime));
        vm.prank(address(marketRegistry));
        vamm.onIndexPublish{gas: 500_000}();
        assertEq(vamm.lastFundingTimestamp(), t0, "(b) deferred without advancing lastFundingTimestamp");
        assertEq(vamm.liveFundingSeconds(), liveBeforeB, "(b) no partial live seconds booked");

        // Registry-routed publish callback emits ZERO IndexPokeFailed events
        _coolL19(q, address(qFeed), address(uptime));
        vm.recordLogs();
        vm.prank(address(oracle));
        marketRegistry.onIndexPublish(bytes32(0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(
                logs[i].topics[0] != MarketRegistry.IndexPokeFailed.selector,
                "(b) zero IndexPokeFailed emitted on clean defer"
            );
        }
        assertEq(vamm.lastFundingTimestamp(), t0, "(b) lastFundingTimestamp still at t0 after registry poke");

        // Subsequent pokeFunding() (256 price read budget) catches up all 400s cleanly
        vm.prank(address(clearingHouse));
        vamm.pokeFunding();
        assertEq(vamm.lastFundingTimestamp(), t0 + 400, "(b) pokeFunding caught up lastFundingTimestamp");
        assertEq(vamm.liveFundingSeconds() - liveBeforeB, 400, "(b) pokeFunding accrued exact 400s");
    }

    function test_L19_HundredRoundPublishVsSettlementParity() public {
        uint256 t0 = 10 days;
        (, R3PhaseProxyNoAgg qFeed,) = _setupL19LiveMarket(t0);
        uint256 liveBefore = vamm.liveFundingSeconds();
        uint256 baseSnap = vm.snapshotState();

        // Path 1: 100 quote rounds over 1,000s -> oracle.setPrice triggers deferred onIndexPublish -> settleFunding
        for (uint256 i = 1; i <= 100; i++) {
            vm.warp(t0 + i * 10);
            qFeed.push(1e8);
        }
        vm.recordLogs();
        oracle.setPrice(INITIAL_ETH_PRICE + 20e18);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(
                logs[i].topics[0] != MarketRegistry.IndexPokeFailed.selector,
                "deferred publish emits no IndexPokeFailed"
            );
        }
        assertEq(vamm.lastFundingTimestamp(), t0, "100-round publish cleanly deferred");

        clearingHouse.settleFunding(ETH_PERP, alice);
        uint256 live1 = vamm.liveFundingSeconds() - liveBefore;
        uint256 lp1 = vamm.cumulativeLongPayPerUnitX18();
        uint256 lr1 = vamm.cumulativeLongReceivePerUnitX18();
        uint256 sp1 = vamm.cumulativeShortPayPerUnitX18();
        uint256 sr1 = vamm.cumulativeShortReceivePerUnitX18();
        uint256 aliceBal1 = vault.balanceOf(alice, address(usdc));

        // Path 2: identical 100 quote rounds -> direct settleFunding without onIndexPublish
        vm.revertToState(baseSnap);
        for (uint256 i = 1; i <= 100; i++) {
            vm.warp(t0 + i * 10);
            qFeed.push(1e8);
        }
        oracle.setMarketRegistry(address(0));
        oracle.setPrice(INITIAL_ETH_PRICE + 20e18);
        clearingHouse.settleFunding(ETH_PERP, alice);

        assertEq(live1, vamm.liveFundingSeconds() - liveBefore, "parity: liveFundingSeconds");
        assertEq(live1, 1_000, "exact 1,000 live seconds accrued");
        assertEq(lp1, vamm.cumulativeLongPayPerUnitX18(), "parity: longPay");
        assertEq(lr1, vamm.cumulativeLongReceivePerUnitX18(), "parity: longReceive");
        assertEq(sp1, vamm.cumulativeShortPayPerUnitX18(), "parity: shortPay");
        assertEq(sr1, vamm.cumulativeShortReceivePerUnitX18(), "parity: shortReceive");
        assertEq(aliceBal1, vault.balanceOf(alice, address(usdc)), "parity: alice balance");
    }

    function test_L19_ThreeHundredRoundsWithActiveUptimeFeedReturnsExact255s() public {
        uint256 t0 = 10 days;
        vm.warp(t0);

        R3PhaseProxyNoAgg qFeed = new R3PhaseProxyNoAgg();
        R3UptimePhaseProxy uptime = new R3UptimePhaseProxy();
        uptime.record(0, t0 - 5 days);

        Oracle q = new Oracle();
        qFeed.push(1e8);
        q.setPriceFeed("USDC", address(qFeed));
        q.setPriceStalePeriodForToken("USDC", 1 hours);
        q.setSequencerUptimeFeed(address(uptime));

        // Push 299 more rounds (300 total at t0, t0+1, ..., t0+299)
        for (uint256 i = 1; i < 300; i++) {
            vm.warp(t0 + i);
            qFeed.push(1e8);
        }

        // At block.timestamp == t0 + 299: round 300 has updatedAt == cursor (0s);
        // rounds 299..45 consume the remaining 255 reads -> 255s closed against active uptime feed
        uint256 liveSingle = q.priceLiveSeconds("USDC", t0, t0 + 299, 1 hours);
        assertEq(liveSingle, 255, "priceLiveSeconds returns exact 255s with active uptime feed");

        uint256[] memory starts = new uint256[](1);
        uint256[] memory ends = new uint256[](1);
        starts[0] = t0;
        ends[0] = t0 + 299;
        (uint256[] memory lives, bool exhausted) = q.priceLiveSecondsBatch("USDC", starts, ends, 1 hours, 256, 8);
        assertEq(lives.length, 1);
        assertEq(lives[0], 255, "priceLiveSecondsBatch(256, 8) returns exact 255s");
        assertTrue(exhausted, "priceLiveSecondsBatch reports budget exhausted");
    }

    function test_Stage4R1_SettlementUses256UptimeReadsAfterPublishDefersOn8() public {
        uint256 t0 = 10 days;
        (Oracle q, R3PhaseProxyNoAgg qFeed, R3UptimePhaseProxy uptime) = _setupL19LiveMarket(t0);

        // Push 9 distinct sequencer uptime rounds across the interval so single-pass UptimeCursor
        // genuinely exhausts maxU = 8 on onIndexPublish, while settlement (maxU = 256) settles all 550s.
        oracle.setMarketRegistry(address(0));
        vm.warp(t0 + 100);
        qFeed.push(1e8);
        oracle.setPrice(INITIAL_ETH_PRICE + 5e18);

        vm.warp(t0 + 200);
        uptime.record(1, t0 + 200); // DOWN
        qFeed.push(1e8);
        oracle.setPrice(INITIAL_ETH_PRICE + 10e18);

        // Additional down transitions inside the outage window (> 8 total uptime rounds to walk)
        for (uint256 k = 1; k <= 7; k++) {
            vm.warp(t0 + 200 + k * 5);
            uptime.record(1, t0 + 200 + k * 5);
        }

        vm.warp(t0 + 250);
        uptime.record(0, t0 + 250); // UP -> grace ends at t0 + 250 + 3600 = t0 + 3850

        vm.warp(t0 + 3_700);
        qFeed.push(1e8); // keep quote feed fresh across the grace-period boundary

        vm.warp(t0 + 4_000);
        qFeed.push(1e8);
        oracle.setPrice(INITIAL_ETH_PRICE + 15e18);

        vm.warp(t0 + 4_200);
        qFeed.push(1e8);
        oracle.setMarketRegistry(address(marketRegistry));

        // Publish callback (maxU = 8) cleanly defers without advancing clock
        uint256 liveBefore = vamm.liveFundingSeconds();
        vm.prank(address(marketRegistry));
        vamm.onIndexPublish{gas: 500_000}();
        assertEq(vamm.lastFundingTimestamp(), t0, "publish deferred when uptimeReads(8) exhausted");

        // Ordinary settlement (maxU = 256) settles all live seconds cleanly without dropping segments
        vm.prank(address(clearingHouse));
        vamm.pokeFunding();
        assertEq(vamm.lastFundingTimestamp(), t0 + 4_200, "pokeFunding settled full interval");
        // Live stretches: (t0, t0+200] = 200s + (t0+3850, t0+4200] = 350s => 550s total
        assertEq(vamm.liveFundingSeconds() - liveBefore, 550, "settlement accrued exact 550s across sequencer restart");
        assertEq(q.sequencerFeedPhase(), 1);
    }

    function test_Stage4R1_SetSequencerUptimeFeedPreservesUnacknowledgedPhaseUpgradeWindow() public {
        uint256 t0 = 10 days;
        vm.warp(t0);
        R3UptimePhaseProxy up1 = new R3UptimePhaseProxy();
        R3UptimePhaseProxy up2 = new R3UptimePhaseProxy();
        up1.record(0, t0 - 2 hours);
        up2.record(0, t0 - 2 hours);

        Oracle o = new Oracle();
        o.setSequencerUptimeFeed(address(up1));
        assertEq(o.sequencerFeedPhase(), 1);

        // Sequencer feed upgrades to phase 2 (unacknowledged -> holds sequencerGraceEndsAt open at block.timestamp)
        vm.warp(t0 + 1 hours);
        up1.upgrade(0, t0 + 1 hours - 2 hours);
        assertEq(o.sequencerGraceEndsAt(), t0 + 1 hours, "unacknowledged phase 2 holds reaction window open");

        // Replacing sequencer feed while phase 2 is unacknowledged must record sequencerRestoredAt = block.timestamp
        o.setSequencerUptimeFeed(address(up2));
        assertEq(o.sequencerRestoredAt(), t0 + 1 hours, "setSequencerUptimeFeed preserved reaction window");
    }

    function test_Stage4R1_OracleBatchCapCompletionNotExhausted() public {
        uint256 t0 = 10 days;
        vm.warp(t0);
        R3PhaseProxyNoAgg qFeed = new R3PhaseProxyNoAgg();
        Oracle o = new Oracle();
        qFeed.push(1e8);
        o.setPriceFeed("USDC", address(qFeed));
        o.setPriceStalePeriodForToken("USDC", 100);

        // Two separated live runs of 60s each separated by a 200s stale gap (total 120s >= cap 100s)
        vm.warp(t0 + 60);
        qFeed.push(1e8); // run 1: (t0, t0+60] = 60s; stale at t0+160
        vm.warp(t0 + 300);
        qFeed.push(1e8); // gap (t0+160, t0+300]
        vm.warp(t0 + 360); // run 2: (t0+300, t0+360] = 60s -> combined 120s >= cap 100s in just 3 reads!

        uint256[] memory starts = new uint256[](1);
        uint256[] memory ends = new uint256[](1);
        starts[0] = t0;
        ends[0] = t0 + 360;
        // Budget of 3 reads is exact for the 3 rounds needed to satisfy cap=100; must NOT report exhausted
        (uint256[] memory lives, bool exhausted) = o.priceLiveSecondsBatch("USDC", starts, ends, 100, 3, 8);
        assertGe(lives[0], 100, "reached cap across two runs");
        assertFalse(exhausted, "cap satisfied is not reported as exhausted");
    }

    // =========================================================================
    // L-22: keepsPriceRecovery does not silently acknowledge unreadable phase
    // =========================================================================

    function test_L22_KeepsPriceRecoveryDoesNotAcknowledgeUnreadablePhaseUpgradeOrZeroPhase() public {
        uint256 t0 = 1_000_000;
        vm.warp(t0);

        R3PhaseProxyNoAgg feed = new R3PhaseProxyNoAgg();
        feed.push(1e8);

        Oracle o = new Oracle();
        o.setPriceFeed("USDC", address(feed));
        o.setPriceStalePeriodForToken("USDC", 1 hours);
        assertEq(o.feedPhase("USDC"), 1);
        assertEq(o.feedMaxObservedPhase(address(feed)), 1);

        // Case A: feed upgrades to phase 2 with unreadable round (answer = 0, updatedAt = 0)
        vm.warp(t0 + 10 minutes);
        feed.pushAt(2, 0, 0, 0, true);
        o.setPriceStalePeriodForToken("USDC", 2 hours);

        assertEq(o.feedPhase("USDC"), 1, "unreadable phase 2 not silently acknowledged");
        assertEq(o.feedMaxObservedPhase(address(feed)), 1, "feedMaxObservedPhase unchanged");

        // Once phase 2 publishes a valid round, reaction window stays open until recordPriceResume
        vm.warp(t0 + 15 minutes);
        feed.pushAt(2, 1, 1e8, t0 + 15 minutes, true);
        assertEq(o.priceResumedAt("USDC", 30 minutes), t0 + 15 minutes, "phase 2 mismatch holds window open");

        // Case B: reverting feed during setPriceStalePeriodForToken preserves feedPhase (never stores 0)
        Oracle o2 = new Oracle();
        R3PhaseProxyNoAgg feed2 = new R3PhaseProxyNoAgg();
        feed2.push(1e8);
        o2.setPriceFeed("USDC", address(feed2));
        o2.setPriceStalePeriodForToken("USDC", 1 hours);
        assertEq(o2.feedPhase("USDC"), 1);

        feed2.setRevertLatest(true);
        o2.setPriceStalePeriodForToken("USDC", 2 hours);
        assertEq(o2.feedPhase("USDC"), 1, "reverting feed keeps prior feedPhase instead of 0");
    }

    // =========================================================================
    // I-24: sequencerFeedPhase holds sequencerGraceEndsAt() open until resume
    // =========================================================================

    function test_I24_SequencerFeedPhaseHoldsGraceOpenUntilRecordSequencerResumeWhileUpPastGrace() public {
        uint256 t0 = 10 days;
        vm.warp(t0);

        R3UptimePhaseProxy uptime = new R3UptimePhaseProxy();
        uptime.record(0, t0 - 5 days);

        Oracle o = new Oracle();
        o.setSequencerUptimeFeed(address(uptime));
        assertEq(o.sequencerFeedPhase(), 1, "phase 1 recorded on setSequencerUptimeFeed");
        assertLt(o.sequencerGraceEndsAt(), t0, "past grace initially");

        // Unacknowledged phase 2 upgrade (UP and past grace) holds sequencerGraceEndsAt() open
        vm.warp(t0 + 10 minutes);
        uptime.upgrade(0, t0 - 2 days);
        assertEq(o.sequencerFeedPhase(), 1, "phase 2 not yet acknowledged");
        assertEq(o.sequencerGraceEndsAt(), t0 + 10 minutes, "grace held open at t0 + 10m");

        vm.warp(t0 + 15 minutes);
        assertEq(o.sequencerGraceEndsAt(), t0 + 15 minutes, "grace continues sliding until acknowledged");

        // Permissionless recordSequencerResume() acknowledges phase 2 and anchors sequencerRestoredAt
        vm.prank(alice);
        o.recordSequencerResume();
        assertEq(o.sequencerFeedPhase(), 2, "phase 2 acknowledged");
        assertEq(o.sequencerRestoredAt(), t0 + 15 minutes, "sequencerRestoredAt anchored");

        vm.warp(t0 + 25 minutes);
        assertEq(o.sequencerGraceEndsAt(), t0 + 15 minutes, "grace no longer slides after acknowledgement");

        // Phase 3 while DOWN or inside 1h grace: recordSequencerResume() is a no-op
        vm.warp(t0 + 30 minutes);
        uptime.upgrade(1, t0 + 30 minutes);
        o.recordSequencerResume();
        assertEq(o.sequencerFeedPhase(), 2, "DOWN phase 3 not acknowledged");

        vm.warp(t0 + 35 minutes);
        uptime.record(0, t0 + 35 minutes);
        vm.warp(t0 + 40 minutes);
        o.recordSequencerResume();
        assertEq(o.sequencerFeedPhase(), 2, "in-grace phase 3 not acknowledged");

        // Past 1h grace -> recordSequencerResume() acknowledges phase 3
        vm.warp(t0 + 35 minutes + 1 hours + 1);
        o.recordSequencerResume();
        assertEq(o.sequencerFeedPhase(), 3, "phase 3 acknowledged once UP and past grace");
        assertEq(o.sequencerRestoredAt(), block.timestamp, "sequencerRestoredAt updated");
    }

    // =========================================================================
    // I-26: Activating stale period (0 -> nonzero) validates existing feed
    // =========================================================================

    function test_I26_SetPriceStalePeriodRejectsBrokenOrStaleFeedOnActivation() public {
        uint256 t0 = 1_000_000;
        vm.warp(t0);

        Oracle o = new Oracle();
        R3PhaseProxyNoAgg feed = new R3PhaseProxyNoAgg();
        feed.push(1e8);

        // Set feed while stale period == 0 (unactivated)
        o.setPriceFeed("USDC", address(feed));
        assertEq(o.priceStalePeriods("USDC"), 0);

        // 1. Stale feed on activation (0 -> 1h) reverts Oracle_IncompatibleFeed
        vm.warp(t0 + 2 hours);
        vm.expectRevert(Oracle_IncompatibleFeed.selector);
        o.setPriceStalePeriodForToken("USDC", 1 hours);

        // 2. Broken / reverting feed on activation reverts Oracle_IncompatibleFeed
        feed.setRevertLatest(true);
        vm.expectRevert(Oracle_IncompatibleFeed.selector);
        o.setPriceStalePeriodForToken("USDC", 1 hours);

        // 3. Zero-answer feed on activation reverts Oracle_IncompatibleFeed
        feed.setRevertLatest(false);
        feed.push(0);
        vm.expectRevert(Oracle_IncompatibleFeed.selector);
        o.setPriceStalePeriodForToken("USDC", 1 hours);

        // 4. Fresh valid feed activates cleanly
        feed.push(1e8);
        o.setPriceStalePeriodForToken("USDC", 1 hours);
        assertEq(o.priceStalePeriods("USDC"), 1 hours);
        assertEq(o.getPrice("USDC"), 1e18);

        // 5. Updating an already-active period (nonzero -> nonzero) during staleness remains allowed
        vm.warp(block.timestamp + 2 hours);
        o.setPriceStalePeriodForToken("USDC", 3 hours);
        assertEq(o.priceStalePeriods("USDC"), 3 hours);
    }

    // =========================================================================
    // L-20: CuOracle superseded cross-slot anchor reveal executes non-reverting
    //       _tryHandoverAnchorStep & emits PriceRevealSuperseded
    // =========================================================================

    function _cuCommit(CuOracle cu, address who, bytes32 assetId, uint256 px) internal returns (bytes32 nonce) {
        nonce = bytes32(++_cuSalt);
        vm.prank(who);
        cu.commitPrice(assetId, keccak256(abi.encodePacked(px, nonce)), block.timestamp);
    }

    function test_L20_SupersededCrossSlotAnchorRevealTriesNonRevertingStepAndEmitsEvent() public {
        vm.warp(10_000);
        address pub = makeAddr("r3L20Pub");
        address pub2 = makeAddr("r3L20Pub2");
        address anc = makeAddr("r3L20Anc");

        vm.startPrank(admin);
        CuOracle cu = new CuOracle(admin, 1);
        cu.registerAsset(R3_CU_ASSET);
        cu.grantRole(pub);
        cu.grantRole(pub2);
        cu.setAnchorPublisher(anc);
        CuOracleAdapter adapter = new CuOracleAdapter(address(cu), R3_CU_ASSET, 3600);
        vm.stopPrank();

        vm.prank(anc);
        cu.acceptAnchorPublisher();

        // Seed initial price $100 and advance past HANDOVER_ANCHOR_STEP_INTERVAL (10m)
        bytes32 seedNonce = _cuCommit(cu, admin, R3_CU_ASSET, 100e18);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(admin);
        cu.updatePrices(R3_CU_ASSET, 100e18, seedNonce);
        vm.warp(vm.getBlockTimestamp() + 11 minutes);

        // Start handover window and suspend publisher so half-band does not block 2% anchor step
        vm.prank(admin);
        cu.transferOwnership(alice);
        vm.prank(anc);
        cu.suspendPublisher(pub);

        // --- Case 1: Eligible superseded anchor reveal moves anchor, preserves _windowAnchors, & locks out pub (R4-L-18) ---
        uint256 tA = vm.getBlockTimestamp();
        bytes32 ancNonce = _cuCommit(cu, anc, R3_CU_ASSET, 98.1e18);

        vm.warp(tA + 1);
        bytes32 pubNonce = _cuCommit(cu, pub, R3_CU_ASSET, 100e18);

        vm.warp(tA + 2);
        vm.prank(pub);
        cu.updatePrices(R3_CU_ASSET, 100e18, pubNonce);
        uint256 histCountBefore = adapter.priceUpdateCount();

        // Anchor reveals superseded commit (commitTime = tA < prevTime = tA + 1)
        vm.expectEmit(true, true, false, true, address(cu));
        emit CuOracle.PriceRevealSuperseded(R3_CU_ASSET, anc, 98.1e18, tA, true);
        vm.prank(anc);
        cu.updatePrices(R3_CU_ASSET, 98.1e18, ancNonce);

        assertEq(cu.ownerAnchorPrices(R3_CU_ASSET), 98.1e18, "eligible superseded anchor step moved anchor");
        assertEq(cu.handoverWindowAnchor(R3_CU_ASSET), 100e18, "_windowAnchors preserved window-start anchor");
        assertEq(cu.anchorMovedAt(R3_CU_ASSET), tA + 2, "anchorMovedAt updated");
        assertEq(cu.getLatestPrice(R3_CU_ASSET).price, 100e18, "live price not mutated");
        assertEq(cu.getLatestPrice(R3_CU_ASSET).lastUpdatedAt, tA + 1, "live timestamp not mutated");
        assertEq(adapter.priceUpdateCount(), histCountBefore, "history not mutated");
        assertTrue(cu.publisherSuspended(pub, R3_CU_ASSET), "R4-L-18: superseded anchor reveal still triggers lockout");
        (bytes32 remCommit, uint256 remTs) = cu.anchorCommitOf(R3_CU_ASSET);
        assertEq(remCommit, bytes32(0), "anchor slot cleared");
        assertEq(remTs, 0);

        // --- Case 2: Ineligible superseded anchor reveal (inside step interval) does NOT revert (uses non-suspended pub2) ---
        uint256 tB = tA + 5;
        vm.warp(tB);
        bytes32 ancNonce2 = _cuCommit(cu, anc, R3_CU_ASSET, 97e18);

        vm.warp(tB + 1);
        bytes32 pubNonce2 = _cuCommit(cu, pub2, R3_CU_ASSET, 99e18);

        vm.warp(tB + 2);
        vm.prank(pub2);
        cu.updatePrices(R3_CU_ASSET, 99e18, pubNonce2);
        uint256 histCountBefore2 = adapter.priceUpdateCount();

        vm.expectEmit(true, true, false, true, address(cu));
        emit CuOracle.PriceRevealSuperseded(R3_CU_ASSET, anc, 97e18, tB, false);
        vm.prank(anc);
        cu.updatePrices(R3_CU_ASSET, 97e18, ancNonce2);

        assertEq(cu.ownerAnchorPrices(R3_CU_ASSET), 98.1e18, "ineligible superseded reveal left anchor untouched");
        assertEq(cu.handoverWindowAnchor(R3_CU_ASSET), 100e18, "_windowAnchors preserved");
        assertEq(cu.getLatestPrice(R3_CU_ASSET).price, 99e18, "live price untouched");
        assertEq(adapter.priceUpdateCount(), histCountBefore2, "history untouched");
        assertTrue(cu.publisherSuspended(pub, R3_CU_ASSET), "R4-L-18: suspended pub remains locked out");
        assertFalse(cu.publisherSuspended(pub2, R3_CU_ASSET), "non-suspended pub2 not locked out");
    }

    // =========================================================================
    // L-24: CuOracle.commitPrice enforces deadline
    // =========================================================================

    function test_L24_CuOracleCommitPriceEnforcesDeadline() public {
        vm.warp(50_000);
        vm.startPrank(admin);
        CuOracle cu = new CuOracle(admin, 1);
        cu.registerAsset(R3_CU_ASSET);

        bytes32 commit = keccak256(abi.encodePacked(uint256(100e18), bytes32(uint256(1))));

        // block.timestamp > deadline -> reverts DeadlineExpired()
        vm.expectRevert(CuOracle.DeadlineExpired.selector);
        cu.commitPrice(R3_CU_ASSET, commit, block.timestamp - 1);

        // block.timestamp == deadline -> succeeds
        cu.commitPrice(R3_CU_ASSET, commit, block.timestamp);
        assertEq(cu.priceCommits(R3_CU_ASSET), commit, "commit accepted at exact deadline");
        vm.stopPrank();
    }

    // =========================================================================
    // L-21 + I-27: CollateralVault preserves recovery across setOracle &
    //              _storeConfig, and propagates OOG in getAccountCollateralValueX18
    // =========================================================================

    function _setupL21RecoveredPosition()
        internal
        returns (Oracle primary, Oracle standby, R3PhaseProxyNoAgg mainFeed, R3PhaseProxyNoAgg backupFeed, uint256 t0)
    {
        t0 = 10 days;
        vm.warp(t0);
        mainFeed = new R3PhaseProxyNoAgg();
        backupFeed = new R3PhaseProxyNoAgg();
        mainFeed.push(1e8);
        backupFeed.push(1e8);

        vm.startPrank(admin);
        primary = new Oracle();
        primary.setPriceFeed("USDC", address(mainFeed));
        primary.setPriceStalePeriodForToken("USDC", 10 minutes);
        primary.setPriceFeed("USDC_BACKUP", address(backupFeed));
        primary.setPriceStalePeriodForToken("USDC_BACKUP", 10 minutes);

        standby = new Oracle();
        standby.setPriceFeed("USDC", address(backupFeed));
        standby.setPriceStalePeriodForToken("USDC", 10 minutes);

        vault.setOracle(address(primary));
        clearingHouse.setRiskParams(ETH_PERP, 1000, 500, 250, PENALTY_CAP, 0, 0);
        vm.stopPrank();

        fundAndDeposit(alice, 3_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        uint256 free = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        if (free > 0) clearingHouse.withdraw(address(usdc), free);
        vm.stopPrank();
        vm.roll(block.number + 1);
    }

    function test_L21_VaultPreservesRecoveryAcrossSetOracleAndStoreConfigFromPriceAndSequencer() public {
        (Oracle primary, Oracle standby, R3PhaseProxyNoAgg mainFeed, R3PhaseProxyNoAgg backupFeed, uint256 t0) =
            _setupL21RecoveredPosition();
        uint256 baseSnap = vm.snapshotState();

        // --- Part 1 & 2: priceResumedAt preservation across setOracle and _storeConfig ---
        vm.warp(t0 + 8 minutes);
        backupFeed.push(1e8);
        vm.warp(t0 + 15 minutes);
        backupFeed.push(1e8);
        oracle.setPrice(1_870e18);
        mainFeed.push(1e8); // recovered at t0 + 15m -> 30m reaction window active
        assertEq(primary.priceResumedAt("USDC", 30 minutes), t0 + 15 minutes);

        vm.warp(t0 + 20 minutes);
        backupFeed.push(1e8);
        uint256 recoveredSnap = vm.snapshotState();

        // 1a. setOracle(standby) while primary is readable preserves t0 + 15m
        vm.prank(admin);
        vault.setOracle(address(standby));
        assertEq(vault.quoteOracleRestoredAt(address(usdc)), t0 + 15 minutes, "setOracle preserved priceResumedAt");
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.LiquidationReactionWindow.selector);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);

        // 1b. setCollateralParams (_storeConfig) symbol switch preserves t0 + 15m
        vm.revertToState(recoveredSnap);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.oracleSymbol = "USDC_BACKUP";
        vm.prank(admin);
        vault.setCollateralParams(address(usdc), cfg);
        assertEq(vault.quoteOracleRestoredAt(address(usdc)), t0 + 15 minutes, "_storeConfig preserved priceResumedAt");
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.LiquidationReactionWindow.selector);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);

        // --- Part 3: sequencerGraceEndsAt() preservation across setOracle & _storeConfig ---
        vm.revertToState(baseSnap);
        R3UptimePhaseProxy uptime = new R3UptimePhaseProxy();
        uptime.record(0, t0 - 5 days);
        vm.prank(admin);
        primary.setSequencerUptimeFeed(address(uptime));

        vm.warp(t0 + 5 minutes);
        mainFeed.push(1e8);
        backupFeed.push(1e8);
        oracle.setPrice(1_870e18);
        // Unacknowledged uptime phase upgrade holds sequencerGraceEndsAt() == now while priceResumedAt == 0
        uptime.upgrade(0, t0 - 2 days);
        assertEq(primary.priceResumedAt("USDC", 30 minutes), 0, "price itself never went stale");
        assertEq(primary.sequencerGraceEndsAt(), t0 + 5 minutes, "sequencerGraceEndsAt held open");

        uint256 seqSnap = vm.snapshotState();
        vm.prank(admin);
        vault.setOracle(address(standby));
        assertEq(vault.quoteOracleRestoredAt(address(usdc)), t0 + 5 minutes, "setOracle preserved sequencerGraceEndsAt");
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.LiquidationReactionWindow.selector);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);

        vm.revertToState(seqSnap);
        ICollateralVault.CollateralConfig memory cfg2 = vault.getConfig(address(usdc));
        cfg2.oracleSymbol = "USDC_BACKUP";
        vm.prank(admin);
        vault.setCollateralParams(address(usdc), cfg2);
        assertEq(
            vault.quoteOracleRestoredAt(address(usdc)), t0 + 5 minutes, "_storeConfig preserved sequencerGraceEndsAt"
        );
    }

    function test_I27_GetAccountCollateralValuePropagatesOOGUnderLowGas() public {
        vm.warp(10 days);
        R3SimpleAggregator priceAgg = new R3SimpleAggregator(1e8, block.timestamp);
        R3SimpleProxy priceFeed = new R3SimpleProxy(priceAgg);
        R3SimpleAggregator upAgg = new R3SimpleAggregator(0, 1 days);
        R3SimpleProxy upFeed = new R3SimpleProxy(upAgg);

        vm.startPrank(admin);
        Oracle q = new Oracle();
        q.setPriceFeed("USDC", address(priceFeed));
        q.setPriceStalePeriodForToken("USDC", 1 hours);
        q.setSequencerUptimeFeed(address(upFeed));
        vault.setOracle(address(q));
        vm.stopPrank();

        fundAndDeposit(alice, 1_000e18);
        assertEq(vault.getAccountCollateralValueX18(alice), 1_000e18, "full gas returns exact collateral value");

        uint256 revertsObserved;
        uint256 successesObserved;
        for (uint256 g = 5_000; g <= 160_000; g += 500) {
            vm.cool(address(vault));
            vm.cool(address(q));
            vm.cool(address(priceFeed));
            vm.cool(address(priceAgg));
            vm.cool(address(upFeed));
            vm.cool(address(upAgg));
            try vault.getAccountCollateralValueX18{gas: g}(alice) returns (uint256 val) {
                assertEq(val, 1_000e18, "gas-starved call must never silently omit priced token");
                successesObserved++;
            } catch {
                revertsObserved++;
            }
        }
        assertGt(revertsObserved, 0, "low gas limits reverted (OOG propagated)");
        assertGt(successesObserved, 0, "sufficient gas limits succeeded with exact value");
    }

    // =========================================================================
    // L-25, L-26, L-27, I-28, I-35, I-36: Governance & Wiring Guards
    // =========================================================================

    function test_L25_BeginDefaultAdminTransferRequiresEmergencyRoleHolder() public {
        address newAdmin = makeAddr("r3L25NewAdmin");
        address guardian = makeAddr("r3L25Guardian");

        CollateralVault cv = new CollateralVault();
        MarketRegistry mr = new MarketRegistry();

        // Without VAULT_ADMIN_ROLE / PAUSE_GUARDIAN_ROLE holder -> HandoverNotCancellable()
        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        cv.beginDefaultAdminTransfer(newAdmin);

        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        mr.beginDefaultAdminTransfer(newAdmin);

        // Once emergency role holder exists -> beginDefaultAdminTransfer succeeds
        cv.grantRole(cv.VAULT_ADMIN_ROLE(), guardian);
        mr.grantRole(mr.PAUSE_GUARDIAN_ROLE(), guardian);
        mr.grantRole(mr.MARKET_ADMIN_ROLE(), guardian);

        cv.beginDefaultAdminTransfer(newAdmin);
        mr.beginDefaultAdminTransfer(newAdmin);
        (address cvPending,) = cv.pendingDefaultAdmin();
        (address mrPending,) = mr.pendingDefaultAdmin();
        assertEq(cvPending, newAdmin);
        assertEq(mrPending, newAdmin);
    }

    function test_L26_ClearingHouseTransferOwnershipAuthAndRoleSeparation() public {
        address mgr = makeAddr("r3L26AllowlistMgr");
        address cleanAdmin = makeAddr("r3L26CleanAdmin");

        // 1. Non-owner reverts OwnableUnauthorizedAccount
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, alice));
        clearingHouse.transferOwnership(cleanAdmin);

        // 2. Nominating whitelisted liquidator reverts InvalidAdmin()
        vm.startPrank(admin);
        vm.expectRevert(ClearingHouse.InvalidAdmin.selector);
        clearingHouse.transferOwnership(liquidator);

        // 3. Nominating allowlistManager reverts InvalidAdmin()
        clearingHouse.setAllowlistManager(mgr);
        vm.expectRevert(ClearingHouse.InvalidAdmin.selector);
        clearingHouse.transferOwnership(mgr);

        // 4. Nominating clean address succeeds
        clearingHouse.transferOwnership(cleanAdmin);
        vm.stopPrank();
        assertEq(clearingHouse.pendingOwner(), cleanAdmin);
    }

    function test_L27_ClearingHouseConstructorRejectsSwappedModules() public {
        ClearingHouseLogic logic = new ClearingHouseLogic();
        ClearingHouseFunding funding = new ClearingHouseFunding();

        // Swapped (funding, logic) reverts InvalidLogic()
        vm.expectRevert(ClearingHouse.InvalidLogic.selector);
        new ClearingHouse(address(funding), address(logic));

        // Duplicate (logic, logic) reverts InvalidLogic() because funding answers viewsModule()
        vm.expectRevert(ClearingHouse.InvalidLogic.selector);
        new ClearingHouse(address(logic), address(logic));

        // Duplicate (funding, funding) reverts InvalidLogic() because logic lacks viewsModule()
        vm.expectRevert(ClearingHouse.InvalidLogic.selector);
        new ClearingHouse(address(funding), address(funding));

        // Valid (logic, funding) succeeds
        ClearingHouse valid = new ClearingHouse(address(logic), address(funding));
        assertTrue(address(valid).code.length > 0);
    }

    function test_I28_PinnedAcceptBlocksForeignNomineeDuringCancelCooldownAndAllowsCancelledRecipient() public {
        vm.warp(1_000_000);
        address next = makeAddr("r3I28Next");
        address other = makeAddr("r3I28Other");
        address guardian = makeAddr("r3I28Guardian");

        CollateralVault cv = new CollateralVault();
        MarketRegistry mr = new MarketRegistry();
        cv.grantRole(cv.VAULT_ADMIN_ROLE(), guardian);
        mr.grantRole(mr.PAUSE_GUARDIAN_ROLE(), guardian);
        mr.grantRole(mr.MARKET_ADMIN_ROLE(), guardian);

        // Same-second double cancel sets adminHandoverCancelledTo = HANDOVER_CANCELLED_MIXED != next
        cv.beginDefaultAdminTransfer(next);
        mr.beginDefaultAdminTransfer(next);
        (, uint48 cvPin) = cv.pendingDefaultAdmin();
        (, uint48 mrPin) = mr.pendingDefaultAdmin();

        cv.cancelDefaultAdminTransfer();
        cv.beginDefaultAdminTransfer(other);
        cv.cancelDefaultAdminTransfer();
        cv.beginDefaultAdminTransfer(next);

        mr.cancelDefaultAdminTransfer();
        mr.beginDefaultAdminTransfer(other);
        mr.cancelDefaultAdminTransfer();
        mr.beginDefaultAdminTransfer(next);

        vm.warp(uint256(cvPin) + 1);

        // Foreign nominee (adminHandoverCancelledTo != msg.sender) reverts AdminHandoverPending()
        vm.startPrank(next);
        vm.expectRevert(AdminHandoverRules.AdminHandoverPending.selector);
        cv.acceptDefaultAdminTransfer(cvPin);
        vm.expectRevert(AdminHandoverRules.AdminHandoverPending.selector);
        mr.acceptDefaultAdminTransfer(mrPin);
        vm.stopPrank();

        // Control: cancelled recipient accepting its own restarted transfer succeeds and clears cooldown
        CollateralVault cv2 = new CollateralVault();
        MarketRegistry mr2 = new MarketRegistry();
        cv2.grantRole(cv2.VAULT_ADMIN_ROLE(), guardian);
        mr2.grantRole(mr2.PAUSE_GUARDIAN_ROLE(), guardian);
        mr2.grantRole(mr2.MARKET_ADMIN_ROLE(), guardian);

        cv2.beginDefaultAdminTransfer(next);
        mr2.beginDefaultAdminTransfer(next);
        (, uint48 cv2Pin) = cv2.pendingDefaultAdmin();
        (, uint48 mr2Pin) = mr2.pendingDefaultAdmin();

        cv2.cancelDefaultAdminTransfer();
        cv2.beginDefaultAdminTransfer(next);
        mr2.cancelDefaultAdminTransfer();
        mr2.beginDefaultAdminTransfer(next);

        vm.warp(uint256(cv2Pin) + 1);
        vm.startPrank(next);
        cv2.acceptDefaultAdminTransfer(cv2Pin);
        mr2.acceptDefaultAdminTransfer(mr2Pin);
        vm.stopPrank();

        assertEq(cv2.defaultAdmin(), next, "cancelled recipient accepted vault admin");
        assertEq(cv2.adminHandoverCooldownUntil(), 0, "vault cooldown cleared");
        assertEq(mr2.defaultAdmin(), next, "cancelled recipient accepted registry admin");
        assertEq(mr2.adminHandoverCooldownUntil(), 0, "registry cooldown cleared");
    }

    function test_I35_MarketRegistrySetClearingHouseRequiresVaultClearingHouseMatch() public {
        vm.startPrank(admin);
        CollateralVault cv = new CollateralVault();
        MarketRegistry mr = new MarketRegistry();
        ClearingHouse impl = new ClearingHouse(address(new ClearingHouseLogic()), address(new ClearingHouseFunding()));
        ClearingHouse ch = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(impl), abi.encodeCall(ClearingHouse.initialize, (address(cv), address(mr), admin))
                )
            )
        );

        // cv.clearinghouse() == address(0) != address(ch) -> reverts "Vault CH mismatch"
        vm.expectRevert(bytes("Vault CH mismatch"));
        mr.setClearingHouse(address(ch));

        // Once vault is bound to ch, setClearingHouse succeeds
        cv.setClearinghouse(address(ch));
        mr.setClearingHouse(address(ch));
        vm.stopPrank();
        assertEq(mr.clearingHouse(), address(ch));
    }

    function test_I36_ClearingHouseInitializeRejectsNonRegistryWithoutClearingHouseGetter() public {
        ClearingHouse impl = new ClearingHouse(address(new ClearingHouseLogic()), address(new ClearingHouseFunding()));

        // CollateralVault exposes clearinghouse() (lowercase h), not clearingHouse() -> reverts InvalidRegistry()
        vm.expectRevert(ClearingHouse.InvalidRegistry.selector);
        new ERC1967Proxy(
            address(impl), abi.encodeCall(ClearingHouse.initialize, (address(vault), address(vault), admin))
        );
    }
}

// =============================================================================
// Round 3 Cutover Script Regression Tests (S-1, S-14, S-15, S-17, I-37)
// =============================================================================

contract R3_CutoverScriptsTest is CutoverFixture {
    // =========================================================================
    // S-1: EXTRA_FEE_ROUTERS / EXTRA_INSURANCE_FUNDS discovery & CH validation
    // =========================================================================

    function test_S1_ExtraFeeRoutersAndInsuranceFundsDiscoveryAndCHValidation() public {
        _handAllToDeployer();
        MultisigKeyCutover cutover = new MultisigKeyCutover();

        vm.startPrank(deployer);
        InsuranceFund extraFund = new InsuranceFund(address(usdc), address(clearingHouse));
        FeeRouter extraRouter =
            new FeeRouter(address(usdc), address(extraFund), treasury, address(clearingHouse), 5_000, 5_000);

        address wrongCh = makeAddr("r3S1WrongCH");
        InsuranceFund wrongFund = new InsuranceFund(address(usdc), wrongCh);
        FeeRouter wrongRouter = new FeeRouter(address(usdc), address(wrongFund), treasury, wrongCh, 5_000, 5_000);
        vm.stopPrank();

        // 1. Wrong-CH extra feeRouter rejected
        CutoverBase.Config memory badRouterCfg = _config();
        badRouterCfg.extraFeeRouters = new address[](1);
        badRouterCfg.extraFeeRouters[0] = address(wrongRouter);
        vm.expectRevert(bytes("extra feeRouter clearinghouse mismatch"));
        cutover.execute(badRouterCfg);

        // 2. Wrong-CH extra insuranceFund rejected
        CutoverBase.Config memory badFundCfg = _config();
        badFundCfg.extraInsuranceFunds = new address[](1);
        badFundCfg.extraInsuranceFunds[0] = address(wrongFund);
        vm.expectRevert(bytes("extra insuranceFund clearinghouse mismatch"));
        cutover.execute(badFundCfg);

        // 3. Valid retired/standby extras discovered and handed over alongside live targets
        CutoverBase.Config memory okCfg = _config();
        okCfg.extraFeeRouters = new address[](1);
        okCfg.extraFeeRouters[0] = address(extraRouter);
        okCfg.extraInsuranceFunds = new address[](1);
        okCfg.extraInsuranceFunds[0] = address(extraFund);

        CutoverBase.Targets memory targets = cutover.cutoverTargets(okCfg);
        bool foundRouter;
        for (uint256 i = 0; i < targets.routers.length; i++) {
            if (targets.routers[i] == address(extraRouter)) foundRouter = true;
        }
        bool foundFund;
        for (uint256 i = 0; i < targets.funds.length; i++) {
            if (targets.funds[i] == address(extraFund)) foundFund = true;
        }
        assertTrue(foundRouter, "extraFeeRouter discovered in targets");
        assertTrue(foundFund, "extraInsuranceFund discovered in targets");

        cutover.execute(okCfg);
        assertEq(extraRouter.pendingOwner(), mainMs, "extraFeeRouter handed to mainMs");
        assertEq(extraRouter.treasuryAdmin(), treasuryMs, "extraFeeRouter treasury rotated");
        assertEq(extraFund.pendingOwner(), mainMs, "extraInsuranceFund handed to mainMs");
    }

    // =========================================================================
    // S-14: MultisigKeyCutover.execute resumes cleanly after partial handover
    // =========================================================================

    function test_S14_MultisigKeyCutoverResumesCleanlyAfterPartialHandover() public {
        _handAllToDeployer();

        // Simulate a partial first broadcast that already handed over CH, feeRouter, insuranceFund,
        // vamm, and MarketRegistry, leaving vault, other vAMMs/routers/funds, and all oracles pending
        vm.startPrank(deployer);
        clearingHouse.setWhitelistedLiquidator(keeper, true);
        clearingHouse.setWhitelistedLiquidator(liquidator, false);
        clearingHouse.transferOwnership(mainMs);

        feeRouter.setTreasuryAdmin(treasuryMs);
        feeRouter.transferOwnership(mainMs);
        insuranceFund.transferOwnership(mainMs);
        vamm.transferOwnership(mainMs);

        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), mainMs);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), mainMs);
        marketRegistry.grantRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), pauseMs);
        marketRegistry.revokeRole(marketRegistry.MARKET_ADMIN_ROLE(), deployer);
        marketRegistry.revokeRole(marketRegistry.PARAM_ADMIN_ROLE(), deployer);
        marketRegistry.revokeRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), deployer);
        marketRegistry.beginDefaultAdminTransfer(mainMs);
        vm.stopPrank();

        // Re-running execute() skips already-handed-over contracts and completes the rest cleanly
        MultisigKeyCutover cutover = new MultisigKeyCutover();
        cutover.execute(_config());

        (address vaultPending,) = vault.pendingDefaultAdmin();
        assertEq(vaultPending, mainMs, "vault default admin handover completed on resume");
        assertEq(feeRouter2.pendingOwner(), mainMs, "feeRouter2 handed over on resume");
        assertEq(insuranceFund2.pendingOwner(), mainMs, "insuranceFund2 handed over on resume");
        assertEq(vamm2.pendingOwner(), mainMs, "vamm2 handed over on resume");
        assertEq(cuOracle.pendingOwner(), oracleMs, "cuOracle handed over on resume");
        assertEq(collateralOracle.pendingOwner(), oracleMs, "collateralOracle handed over on resume");
    }

    // =========================================================================
    // S-15: requireFreshKeys rejects newLiquidator == mainAdmin & treasury == mainAdmin
    // =========================================================================

    function test_S15_RequireFreshKeysRejectsMainAdminAsLiquidatorOrTreasury() public {
        _handAllToDeployer();
        MultisigKeyCutover cutover = new MultisigKeyCutover();

        CutoverBase.Config memory c1 = _config();
        c1.newLiquidator = mainMs;
        vm.expectRevert(bytes("NEW_LIQUIDATOR is MAIN_ADMIN_MULTISIG"));
        cutover.requireFreshKeys(c1);
        vm.expectRevert(bytes("NEW_LIQUIDATOR is MAIN_ADMIN_MULTISIG"));
        cutover.execute(c1);

        CutoverBase.Config memory c2 = _config();
        c2.treasury = mainMs;
        vm.expectRevert(bytes("TREASURY_MULTISIG is MAIN_ADMIN_MULTISIG"));
        cutover.requireFreshKeys(c2);
        vm.expectRevert(bytes("TREASURY_MULTISIG is MAIN_ADMIN_MULTISIG"));
        cutover.execute(c2);
    }

    // =========================================================================
    // S-17: Pending default admin delay blocks cutover
    // =========================================================================

    function test_S17_PendingDefaultAdminDelayBlocksCutover() public {
        _handAllToDeployer();
        MultisigKeyCutover cutover = new MultisigKeyCutover();
        uint256 snap = vm.snapshotState();

        // 1. Pending delay change on MarketRegistry blocks execute()
        vm.prank(deployer);
        marketRegistry.changeDefaultAdminDelay(2 days);
        vm.expectRevert(bytes("MarketRegistry: pending default admin delay change"));
        cutover.execute(_config());

        // 2. Pending delay change on CollateralVault blocks execute()
        vm.revertToState(snap);
        vm.prank(deployer);
        vault.changeDefaultAdminDelay(2 days);
        vm.expectRevert(bytes("CollateralVault: pending default admin delay change"));
        cutover.execute(_config());
    }

    // =========================================================================
    // I-37: ALLOWLIST_MANAGER == 0 rejected when allowlistEnforced == true
    // =========================================================================

    function test_I37_ZeroAllowlistManagerRejectedWhenAllowlistEnforced() public {
        _handAllToDeployer();
        MultisigKeyCutover cutover = new MultisigKeyCutover();

        vm.prank(deployer);
        clearingHouse.setAllowlistEnforced(true);

        CutoverBase.Config memory c = _config();
        assertEq(c.allowlistManager, address(0));
        vm.expectRevert(bytes("ALLOWLIST_MANAGER required while allowlistEnforced"));
        cutover.execute(c);

        // Providing a distinct non-zero allowlistManager succeeds
        address mgr = makeAddr("r3I37AllowlistManager");
        c.allowlistManager = mgr;
        cutover.execute(c);
        assertEq(clearingHouse.allowlistManager(), mgr, "allowlistManager configured on cutover");
    }

    function test_Stage4R1_CutoverAcceptsRetiredExtraFundZeroGranteesAndRetiredRouterZeroSplits() public {
        _handAllToDeployer();
        // Deploy retired extra fund (de-authorized ClearingHouse -> 0 grantees) & retired extra router (0/0 splits)
        vm.startPrank(deployer);
        InsuranceFund retiredFund = new InsuranceFund(address(usdc), address(clearingHouse));
        retiredFund.setAuthorized(address(clearingHouse), false);
        assertEq(retiredFund.authorizedCount(), 0);
        FeeRouter retiredRouter =
            new FeeRouter(address(usdc), address(retiredFund), deployer, address(clearingHouse), 0, 0);
        vm.stopPrank();

        CutoverBase.Config memory c = _config();
        c.extraInsuranceFunds = new address[](1);
        c.extraInsuranceFunds[0] = address(retiredFund);
        c.extraFeeRouters = new address[](1);
        c.extraFeeRouters[0] = address(retiredRouter);
        c.expected.set = true;
        c.expected.tradeToFundBps = feeRouter.tradeToFundBps();
        c.expected.liqToFundBps = feeRouter.liqToFundBps();
        c.expected.maxPriceMoveBps = cuOracle.maxPriceMoveBps();
        c.expected.minTimeInterval = cuOracle.minTimeInterval();
        c.expected.minCommitRevealDelay = cuOracle.minCommitRevealDelay();
        c.expected.maxCommitAge = cuOracle.maxCommitAge();

        MultisigKeyCutover cutover = new MultisigKeyCutover();
        cutover.execute(c);
        assertEq(retiredFund.pendingOwner(), mainMs, "retired extra fund handed over with 0 grantees");
        assertEq(retiredRouter.pendingOwner(), mainMs, "retired extra router handed over with 0/0 splits");
    }

    function test_Stage4R3_BracketJsonPathParsesHyphenatedSepoliaKeys() public view {
        string memory sample =
            '{"H100-non-HyperScalers-PERP-V2_adapter":"0x0000000000000000000000000000000000001234","H100-non-HyperScalers-PERP-V2_vamm":"0x0000000000000000000000000000000000005678"}';
        assertEq(
            vm.parseJsonAddress(sample, "$['H100-non-HyperScalers-PERP-V2_adapter']"),
            address(0x1234),
            "bracket jsonpath parses hyphenated adapter key"
        );
        assertEq(
            vm.parseJsonAddress(sample, "$['H100-non-HyperScalers-PERP-V2_vamm']"),
            address(0x5678),
            "bracket jsonpath parses hyphenated vamm key"
        );
    }
}
