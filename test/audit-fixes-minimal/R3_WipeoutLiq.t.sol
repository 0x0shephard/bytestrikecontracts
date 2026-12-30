// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {CollateralVault} from "../../src/CollateralVault.sol";
import {MarketRegistry} from "../../src/MarketRegistry.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../../src/ClearingHouseLogic.sol";
import {ClearingHouseFunding} from "../../src/ClearingHouseFunding.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {IOracle, IOracleHistory, IIndexSource, IIndexPublisher} from "../../src/Interfaces/IOracle.sol";
import {Calculations} from "../../src/Libraries/Calculations.sol";
import {vAMM} from "../../src/vAMM.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";

// =============================================================================
// Helper Contracts
// =============================================================================

/// @notice Flat sender-surcharge ERC20 for L-18 eager fee push threshold tests.
contract R3FlatSurchargeToken is MockERC20 {
    uint256 public immutable surcharge;

    constructor(uint256 surcharge_) MockERC20("FlatSurcharge", "FST", 6) {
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

/// @notice Index oracle whose getPrice() always reverts (for I-15 listing checks).
contract R3RevertingOracle is IOracle, IOracleHistory, IIndexSource, IIndexPublisher {
    address private immutable _registry;

    constructor(address registry_) {
        _registry = registry_;
    }

    function marketRegistry() external view override returns (address) {
        return _registry;
    }

    function indexSource() external view override returns (address, bytes32) {
        return (address(this), bytes32(0));
    }

    function priceUpdateCount() external pure override returns (uint256) {
        return 1;
    }

    function priceUpdateAt(uint256) external pure override returns (uint256, uint256, uint256) {
        return (0, 0, 0);
    }

    function getPrice() external pure override returns (uint256) {
        revert("oracle down");
    }

    function getPrice(string memory) external pure override returns (uint256) {
        revert("oracle down");
    }
}

/// @notice Helper executing two calls inside a single EVM transaction (shared EIP-1153 transient storage).
contract R3AtomicLiqHelper {
    ClearingHouse public immutable ch;

    constructor(ClearingHouse _ch) {
        ch = _ch;
    }

    function liquidateTwo(bytes32 marketId, address victim1, uint128 size1, address victim2, uint128 size2) external {
        ch.liquidate(victim1, marketId, size1, 0);
        ch.liquidate(victim2, marketId, size2, 0);
    }

    function liquidateAndOpen(bytes32 marketId, address victim, uint128 liqSize, bool isLong, uint128 tradeSize)
        external
    {
        ch.liquidate(victim, marketId, liqSize, 0);
        ch.openPosition(marketId, isLong, tradeSize, 0, block.timestamp);
    }
}

// =============================================================================
// Round 3 Batch 1 & Batch 2 Regression Tests: Wipeout, Funding, Liquidation & vAMM
// =============================================================================

/// @notice Regression tests for Round 3 Batch 1 & Batch 2 fixes:
///         M-1, M-2, M-3, M-4, M-5, L-6, L-7, L-8, L-9, L-10, L-13, L-14, L-18, L-30, L-31,
///         I-11, I-14, I-15, I-38.
contract R3_WipeoutLiqTest is BaseTest {
    using stdStorage for StdStorage;

    bytes32 internal constant BTC_PERP = keccak256("R3-BTC-PERP");
    bytes32 internal constant SOL_PERP = keccak256("R3-SOL-PERP");

    struct QuoteEnv {
        MockERC20 token;
        InsuranceFund fund;
        FeeRouter router;
    }

    struct Mkt {
        bytes32 id;
        MockOracle o;
        vAMM v;
    }

    // =========================================================================
    // Shared Helpers
    // =========================================================================

    function _deployVamm(MockOracle mOracle, uint256 initPrice, uint256 initBase, uint256 kFunding)
        internal
        returns (vAMM v)
    {
        v = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (
                            address(clearingHouse),
                            address(mOracle),
                            initPrice,
                            initBase,
                            LIQUIDITY_INDEX,
                            VAMM_FEE_BPS,
                            FUNDING_MAX_BPS_PER_HOUR,
                            kFunding
                        )
                    )
                )
            )
        );
        v.setRegistry(address(marketRegistry));
    }

    function _deployUsdcMarket(
        bytes32 marketId,
        uint256 initPrice,
        uint256 initBase,
        uint16 feeBps,
        uint256 kFunding,
        uint256 imr,
        uint256 mmr,
        uint256 pen
    ) internal returns (MockOracle mOracle, vAMM mVamm) {
        vm.startPrank(admin);
        mOracle = new MockOracle(initPrice, 18);
        mOracle.setMarketRegistry(address(marketRegistry));
        mVamm = _deployVamm(mOracle, initPrice, initBase, kFunding);
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: marketId,
                vamm: address(mVamm),
                oracle: address(mOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: feeBps,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(marketId, imr, mmr, pen, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE);
        vm.stopPrank();
    }

    function _deployExtraUsdcMarket(bytes32 marketId) internal returns (MockOracle mOracle, vAMM mVamm) {
        return _deployUsdcMarket(
            marketId,
            INITIAL_ETH_PRICE,
            INITIAL_BASE_RESERVE,
            TRADE_FEE_BPS,
            FUNDING_K,
            IMR_BPS,
            MMR_BPS,
            LIQUIDATION_PENALTY_BPS
        );
    }

    function _initFreshQuote(string memory sym) internal returns (QuoteEnv memory env) {
        vm.startPrank(admin);
        env.token = new MockERC20(sym, sym, 18);
        oracle.setSymbolPrice(sym, 1e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(env.token),
                baseUnit: 1e18,
                haircutBps: 0,
                liqIncentiveBps: uint16(LIQUIDATION_PENALTY_BPS),
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: sym
            })
        );
        env.fund = new InsuranceFund(address(env.token), address(clearingHouse));
        env.router = new FeeRouter(
            address(env.token),
            address(env.fund),
            treasury,
            address(clearingHouse),
            FEE_TO_INSURANCE_BPS,
            FEE_TO_INSURANCE_BPS
        );
        env.fund.setFeeRouter(address(env.router), true);
        env.fund.setAuthorized(address(clearingHouse), true);
        vm.stopPrank();
    }

    function _addQuoteMarket(QuoteEnv memory env, string memory name, uint256 reserve, uint16 feeBps)
        internal
        returns (Mkt memory m)
    {
        m.id = keccak256(bytes(name));
        vm.startPrank(admin);
        m.o = new MockOracle(INITIAL_ETH_PRICE, 18);
        m.o.setMarketRegistry(address(marketRegistry));
        m.v = _deployVamm(m.o, INITIAL_ETH_PRICE, reserve, FUNDING_K);
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: m.id,
                vamm: address(m.v),
                oracle: address(m.o),
                baseAsset: address(weth),
                quoteToken: address(env.token),
                baseUnit: 1e18,
                feeBps: feeBps,
                feeRouter: address(env.router),
                insuranceFund: address(env.fund)
            })
        );
        clearingHouse.setRiskParams(m.id, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 0);
        vm.stopPrank();
    }

    function _depQuote(MockERC20 tok, address who, uint256 amt) internal {
        tok.mint(who, amt);
        vm.startPrank(who);
        tok.approve(address(vault), amt);
        clearingHouse.deposit(address(tok), amt);
        vm.stopPrank();
    }

    function _absSize(address who, bytes32 id) internal view returns (uint256) {
        int256 s = clearingHouse.getPosition(who, id).size;
        return uint256(s >= 0 ? s : -s);
    }

    function _liquidateAll(address who, Mkt memory m) internal {
        for (uint256 i = 0; i < 60; i++) {
            uint256 s = _absSize(who, m.id);
            if (s == 0) return;
            vm.roll(vm.getBlockNumber() + 1);
            m.o.setPrice(m.v.getMarkPrice());
            vm.prank(liquidator);
            clearingHouse.liquidate(who, m.id, uint128(s), 0);
        }
        assertEq(_absSize(who, m.id), 0, "liquidation did not finish");
    }

    function _setEmptyUsdcFund() internal returns (InsuranceFund emptyFund, FeeRouter emptyRouter) {
        vm.startPrank(admin);
        emptyFund = new InsuranceFund(address(usdc), address(clearingHouse));
        emptyRouter = new FeeRouter(address(usdc), address(emptyFund), treasury, address(clearingHouse), 5000, 5000);
        emptyFund.setFeeRouter(address(emptyRouter), true);
        emptyFund.setAuthorized(address(clearingHouse), true);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(emptyRouter), address(emptyFund));
        vm.stopPrank();
    }

    function _signedWipeoutHole(address token) internal view returns (int128) {
        bytes32 slot32 = keccak256(abi.encode(token, uint256(32)));
        return int128(uint128(uint256(vm.load(address(clearingHouse), slot32)) >> 128));
    }

    function _setSignedWipeoutHole(address token, uint128 epoch, int128 hole) internal {
        bytes32 slot32 = keccak256(abi.encode(token, uint256(32)));
        uint256 packed = (uint256(uint128(hole)) << 128) | uint256(epoch);
        vm.store(address(clearingHouse), slot32, bytes32(packed));
    }

    function _setOwedPenalty(address account, bytes32 marketId, uint256 units) internal {
        bytes32 owedSlot = keccak256(abi.encode(marketId, keccak256(abi.encode(account, uint256(27)))));
        bytes32 epochSlot = keccak256(abi.encode(marketId, keccak256(abi.encode(account, uint256(33)))));
        vm.store(address(clearingHouse), owedSlot, bytes32(units));
        vm.store(address(clearingHouse), epochSlot, bytes32(uint256(0)));
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(account, marketId), units, "owed penalty slot mismatch");
    }

    function _setFundingDebt(address account, bytes32 marketId, uint256 debt) internal {
        bytes32 posBase = keccak256(abi.encode(marketId, keccak256(abi.encode(account, uint256(3)))));
        vm.store(address(clearingHouse), bytes32(uint256(posBase) + 6), bytes32(debt));
        assertEq(clearingHouse.getPosition(account, marketId).fundingDebt, debt, "fundingDebt slot mismatch");
    }

    function _setFundingDebtSurplus(address account, bytes32 marketId, uint256 debtSurp) internal {
        bytes32 posBase = keccak256(abi.encode(marketId, keccak256(abi.encode(account, uint256(3)))));
        vm.store(address(clearingHouse), bytes32(uint256(posBase) + 8), bytes32(debtSurp));
        assertEq(
            clearingHouse.getPosition(account, marketId).fundingDebtSurplus,
            debtSurp,
            "fundingDebtSurplus slot mismatch"
        );
    }

    function _setRawFundingClaim(address account, bytes32 marketId, uint256 claimX18) internal {
        bytes32 claimSlot = keccak256(abi.encode(marketId, keccak256(abi.encode(account, uint256(22)))));
        vm.store(address(clearingHouse), claimSlot, bytes32(claimX18));
    }

    function _marginSpent(address account, bytes32 marketId) internal view returns (uint256) {
        bytes32 slot = keccak256(abi.encode(marketId, keccak256(abi.encode(account, uint256(34)))));
        return uint256(vm.load(address(clearingHouse), bytes32(uint256(slot) + 1)));
    }

    function _setMarginSpent(address account, bytes32 marketId, uint256 val) internal {
        bytes32 slot = keccak256(abi.encode(marketId, keccak256(abi.encode(account, uint256(34)))));
        vm.store(address(clearingHouse), bytes32(uint256(slot) + 1), bytes32(val));
    }

    function _moveToReservePrice(vAMM v, bytes32 id, address trader, uint256 targetPx, uint256 room) internal {
        (uint256 x, uint256 y) = v.getReserves();
        uint256 xTarget = Math.sqrt(Math.mulDiv(x, y, targetPx) * 1e18);
        if (xTarget > room / 2) xTarget -= room / 2;
        if (xTarget == x) return;
        bool isLong = xTarget < x;
        uint128 amount = uint128(isLong ? x - xTarget : xTarget - x);
        vm.prank(trader);
        clearingHouse.openPosition(id, isLong, amount, 0, block.timestamp);
    }

    function _drainVaultCustody(address token, uint256 leaveAmount) internal {
        uint256 bal = MockERC20(token).balanceOf(address(vault));
        if (bal > leaveAmount) {
            vm.prank(address(vault));
            MockERC20(token).transfer(address(0xdead), bal - leaveAmount);
        } else if (bal < leaveAmount) {
            MockERC20(token).mint(address(vault), leaveAmount - bal);
        }
        stdstore.target(address(vault)).sig("accounted(address)").with_key(token).checked_write(leaveAmount);
    }

    function _fromInsurance(address token) internal view returns (uint256 v) {
        (v,,,,) = clearingHouse.shortfallStats(token);
    }

    // =========================================================================
    // M-1: Symmetric epoch roll voids receiver-destined payer debt in BOTH open
    //      and closed (size == 0) branches while preserving surplus/holding-fee
    //      debt (debtSurplus); bankrupt liquidation after reopen produces 0
    //      post-reopen depositor cut and 0 stranded pot funds.
    // =========================================================================

    function test_R3_M1_OpenPositionRollVoidsReceiverDebtPreservesSurplusAndNoPostReopenCut() public {
        QuoteEnv memory env = _initFreshQuote("M1QT");
        Mkt memory m1 = _addQuoteMarket(env, "M1-WIPE", 10_000e18, 0);
        Mkt memory m2 = _addQuoteMarket(env, "M1-BAL", 10_000e18, 0); // 1:1 OI -> 100% receiver-destined
        Mkt memory m3 = _addQuoteMarket(env, "M1-SURP", 10_000e18, 0); // 1:2 OI -> 50% surplus, 50% receiver

        address dan = makeAddr("m1Dan");
        address eve = makeAddr("m1Eve");
        address carl = makeAddr("m1Carl");
        address bea = makeAddr("m1Bea");
        address carl3 = makeAddr("m1Carl3");
        address bea3 = makeAddr("m1Bea3");

        // M2: balanced 1:1 OI, index > mark so shorts pay longs (0 surplus share)
        m2.o.setPrice(2_400e18);
        _depQuote(env.token, carl, 1_000e18);
        _depQuote(env.token, bea, 1_000e18);
        vm.prank(carl);
        clearingHouse.openPosition(m2.id, true, 1e18, 0, block.timestamp);
        vm.prank(bea);
        clearingHouse.openPosition(m2.id, false, 1e18, 0, block.timestamp);

        // M3: asymmetric 1:2 OI (1 long vs 2 short), index > mark so 50% of short funding is surplus
        m3.o.setPrice(2_400e18);
        _depQuote(env.token, carl3, 1_000e18);
        _depQuote(env.token, bea3, 2_000e18);
        vm.prank(carl3);
        clearingHouse.openPosition(m3.id, true, 1e18, 0, block.timestamp);
        vm.prank(bea3);
        clearingHouse.openPosition(m3.id, false, 2e18, 0, block.timestamp);

        // M1: dan goes bankrupt on funding
        _depQuote(env.token, dan, 1_200e18);
        _depQuote(env.token, eve, 1_200e18);
        vm.prank(dan);
        clearingHouse.openPosition(m1.id, true, 10e18, 0, block.timestamp);
        vm.prank(eve);
        clearingHouse.openPosition(m1.id, false, 10e18, 0, block.timestamp);
        m1.o.setPrice(1_600e18);

        uint256 startPay = clearingHouse.getPosition(dan, m1.id).lastFundingPayIndex;
        for (uint256 hrs = 0; hrs < 200; hrs++) {
            if ((m1.v.cumulativeLongPayPerUnitX18() - startPay) * 10 > vault.totalBalances(address(env.token)) + 100e18) {
                break;
            }
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            clearingHouse.settleFunding(m1.id, address(0));
            clearingHouse.settleFunding(m2.id, address(0));
            clearingHouse.settleFunding(m3.id, address(0));
        }

        uint256 m2Accrued = m2.v.cumulativeShortPayPerUnitX18()
            - clearingHouse.getPosition(bea, m2.id).lastFundingPayIndex;
        uint256 m3TotalPay = (
            m3.v.cumulativeShortPayPerUnitX18() - clearingHouse.getPosition(bea3, m3.id).lastFundingPayIndex
        ) * 2;
        uint256 m3Surplus = (
            m3.v.cumulativeShortSurplusPerUnitX18() - clearingHouse.getPosition(bea3, m3.id).lastFundingSurplusIndex
        ) * 2;
        assertGt(m2Accrued, 400e18, "material M2 receiver-destined funding accrued");
        assertGt(m3Surplus, 200e18, "material M3 surplus funding accrued");
        assertLt(m3Surplus, m3TotalPay, "M3 also has receiver-destined funding");

        // Liquidate dan -> wipes token cleanly with 0 hole, then reopen (rolling epochs on M2 and M3)
        _liquidateAll(dan, m1);
        assertTrue(vault.wipedOut(address(env.token)), "wiped out");
        assertEq(vault.totalBalances(address(env.token)), 0, "all balances wiped");
        assertEq(clearingHouse.wipeoutHole(address(env.token)), 0, "no hole");

        vm.prank(admin);
        vault.setPause(address(env.token), false, false);
        assertFalse(vault.wipedOut(address(env.token)), "reopened");

        // M2 (pure receiver-destined): bea's payer debt is symmetrically voided to 0 alongside carl's claim
        IClearingHouse.PositionView memory beaPos = clearingHouse.getPosition(bea, m2.id);
        assertEq(beaPos.fundingDebt, 0, "M-1: M2 receiver-destined payer debt voided");
        assertEq(beaPos.fundingDebtSurplus, 0, "M-1: M2 surplus debt is 0");
        assertEq(clearingHouse.fundingClaims(carl, m2.id), 0, "M-1: M2 receiver claim voided");

        // M3 (asymmetric OI): receiver-destined debt voided, surplus debt (debtSurplus) preserved!
        IClearingHouse.PositionView memory bea3Pos = clearingHouse.getPosition(bea3, m3.id);
        assertEq(bea3Pos.fundingDebt, bea3Pos.fundingDebtSurplus, "M-1: only surplus debt survives roll");
        assertApproxEqAbs(bea3Pos.fundingDebtSurplus, m3Surplus, 2, "M-1: exact surplus debt preserved");
        assertLt(bea3Pos.fundingDebt, m3TotalPay - 200e18, "M-1: receiver share voided on M3 too");

        // Post-reopen newcomer deposits; newcomer opens a 1 ETH short on M2 (feeBps == 0, vault balance
        // unchanged) so bankrupt bea's liquidation buyback realizes >= 0 trade PnL with zero rounding loss.
        // Because M-1 voided bea's receiver-destined funding debt, liquidating bea produces 0 depositor cut
        // and 0 stranded pot funds.
        address newcomer = makeAddr("m1Newcomer");
        _depQuote(env.token, newcomer, 5_000e18);
        m2.o.setPrice(m2.v.getMarkPrice());
        vm.prank(newcomer);
        clearingHouse.openPosition(m2.id, false, 1e18, 0, block.timestamp);
        uint256 newcomerBefore = vault.balanceOf(newcomer, address(env.token));
        uint256 potBefore = clearingHouse.fundingPot(m2.id);

        _liquidateAll(bea, m2);

        assertEq(
            newcomerBefore - vault.balanceOf(newcomer, address(env.token)),
            0,
            "M-1: 0 post-reopen depositor cut"
        );
        assertEq(clearingHouse.fundingPot(m2.id), potBefore, "M-1: 0 stranded funds in M2 pot");
    }

    function test_R3_M1_ClosedPositionRollVoidsReceiverDebtAndPreservesClampedSurplusDebt() public {
        QuoteEnv memory env = _initFreshQuote("M1CL");
        Mkt memory m1 = _addQuoteMarket(env, "M1CL-M1", 10_000e18, 0);

        address closedA = makeAddr("closedA"); // debt=100, debtSurplus=30, claim=10 -> due=90 -> keeps 30
        address closedB = makeAddr("closedB"); // debt=100, debtSurplus=80, claim=60 -> due=40 -> clamped to 40

        // Inject closed-position (size == 0) fundingDebt, fundingDebtSurplus, and claim before epoch roll
        _setFundingDebt(closedA, m1.id, 100e18);
        _setFundingDebtSurplus(closedA, m1.id, 30e18);
        _setRawFundingClaim(closedA, m1.id, 10e18);

        _setFundingDebt(closedB, m1.id, 100e18);
        _setFundingDebtSurplus(closedB, m1.id, 80e18);
        _setRawFundingClaim(closedB, m1.id, 60e18);

        // Trigger wipeout + reopen to roll funding epoch on m1 (fundingPot == 0)
        _depQuote(env.token, alice, 100e18);
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(env.token), 100e18);
        assertTrue(vault.wipedOut(address(env.token)));
        vm.prank(admin);
        vault.setPause(address(env.token), false, false);

        // View path (getPosition -> _effectivePosition size == 0 branch)
        IClearingHouse.PositionView memory posA = clearingHouse.getPosition(closedA, m1.id);
        assertEq(posA.size, 0);
        assertEq(posA.fundingDebt, 30e18, "M-1 closedA: receiver-destined debt voided, surplus kept");
        assertEq(posA.fundingDebtSurplus, 30e18, "M-1 closedA: surplus preserved");
        assertEq(clearingHouse.fundingClaims(closedA, m1.id), 0, "M-1 closedA: claim voided");

        IClearingHouse.PositionView memory posB = clearingHouse.getPosition(closedB, m1.id);
        assertEq(posB.size, 0);
        assertEq(posB.fundingDebt, 40e18, "M-1 closedB: surplus clamped to due = debt - claim");
        assertEq(posB.fundingDebtSurplus, 40e18, "M-1 closedB: debtSurplus clamped to 40");
        assertEq(clearingHouse.fundingClaims(closedB, m1.id), 0, "M-1 closedB: claim voided");

        // Sync via settleFunding -> _syncFundingEpoch commits closed-branch roll to storage identically
        clearingHouse.settleFunding(m1.id, closedA);
        clearingHouse.settleFunding(m1.id, closedB);

        bytes32 posBaseA = keccak256(abi.encode(m1.id, keccak256(abi.encode(closedA, uint256(3)))));
        bytes32 posBaseB = keccak256(abi.encode(m1.id, keccak256(abi.encode(closedB, uint256(3)))));
        assertEq(uint256(vm.load(address(clearingHouse), bytes32(uint256(posBaseA) + 6))), 30e18, "closedA stored debt");
        assertEq(
            uint256(vm.load(address(clearingHouse), bytes32(uint256(posBaseA) + 8))),
            30e18,
            "closedA stored debtSurplus"
        );
        assertEq(uint256(vm.load(address(clearingHouse), bytes32(uint256(posBaseB) + 6))), 40e18, "closedB stored debt");
        assertEq(
            uint256(vm.load(address(clearingHouse), bytes32(uint256(posBaseB) + 8))),
            40e18,
            "closedB stored debtSurplus"
        );
        assertEq(clearingHouse.fundingClaims(closedA, m1.id), 0);
        assertEq(clearingHouse.fundingClaims(closedB, m1.id), 0);
    }

    // =========================================================================
    // M-2: Signed int128 hole — winner haircut exceeding positive hole creates
    //      negative hole credit; subsequent shortfall absorbs credit before
    //      socializing; closing last OI clears negative hole so fresh book
    //      does not inherit credit.
    // =========================================================================

    function _setupM2Book()
        internal
        returns (QuoteEnv memory env, Mkt memory m1, Mkt memory m2, address b1, address b2, address w, address x1, address x2)
    {
        env = _initFreshQuote("M2QT");
        m1 = _addQuoteMarket(env, "M2-M1", 10_000e18, 0);
        m2 = _addQuoteMarket(env, "M2-M2", INITIAL_BASE_RESERVE, 0);

        b1 = makeAddr("m2B1");
        b2 = makeAddr("m2B2");
        w = makeAddr("m2W");
        x1 = makeAddr("m2X1");
        x2 = makeAddr("m2X2");

        _depQuote(env.token, x1, 150e18);
        _depQuote(env.token, x2, 150e18);
        vm.prank(x1);
        clearingHouse.openPosition(m1.id, true, 0.1e18, 0, block.timestamp);
        vm.prank(x2);
        clearingHouse.openPosition(m1.id, false, 0.1e18, 0, block.timestamp);

        _depQuote(env.token, b1, 7_000e18);
        _depQuote(env.token, b2, 2_500e18);
        _depQuote(env.token, w, 15_100e18);

        m2.o.setPrice(2_300e18);
        vm.prank(b1);
        clearingHouse.openPosition(m2.id, true, 60e18, 0, block.timestamp);
        m2.o.setPrice(2_400e18);
        vm.prank(b2);
        clearingHouse.openPosition(m2.id, true, 20e18, 0, block.timestamp);
        m2.o.setPrice(1_900e18);
        vm.prank(w);
        clearingHouse.openPosition(m2.id, false, 150e18, 0, block.timestamp);

        // b1's liquidation wipes out the quote token and leaves a positive hole
        _liquidateAll(b1, m2);
        assertTrue(vault.wipedOut(address(env.token)), "b1 wiped quote token");
        assertGt(clearingHouse.wipeoutHole(address(env.token)), 3_000e18, "positive hole recorded");
    }

    function test_R3_M2_SignedHoleCreditAbsorbsSubsequentShortfallAndClearsOnZeroOI() public {
        (QuoteEnv memory env, Mkt memory m1, Mkt memory m2,, address b2, address w, address x1, address x2) =
            _setupM2Book();
        uint256 snapAfterWipe = vm.snapshotState();

        // --- Branch A: winner closes & withdraws, creating negative hole credit; b2's shortfall absorbs it ---
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(w);
        clearingHouse.closePosition(m2.id, 150e18, 0, block.timestamp);
        int128 negHole = _signedWipeoutHole(address(env.token));
        assertLt(negHole, -4_000e18, "M-2: excess haircut created negative hole credit");
        assertEq(clearingHouse.wipeoutHole(address(env.token)), 0, "external view clamps negative hole to 0");

        uint256 wBal = vault.balanceOf(w, address(env.token));
        vm.prank(w);
        clearingHouse.withdraw(address(env.token), wBal);

        _liquidateAll(b2, m2);
        uint256 holeAfterB2 = clearingHouse.wipeoutHole(address(env.token));
        assertLt(holeAfterB2, 1e18, "M-2: b2 shortfall absorbed negative credit, no phantom hole");
        if (holeAfterB2 != 0) {
            env.token.mint(admin, holeAfterB2);
            vm.startPrank(admin);
            env.token.approve(address(clearingHouse), holeAfterB2);
            clearingHouse.coverWipeoutHole(address(env.token), holeAfterB2);
            vm.stopPrank();
        }
        vm.prank(admin);
        vault.setPause(address(env.token), false, false);
        assertFalse(vault.wipedOut(address(env.token)), "M-2: reopened cleanly");

        // --- Branch B: winner closes & stays in vault; b2 shortfall absorbs negative credit BEFORE socializing ---
        vm.revertToState(snapAfterWipe);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(w);
        clearingHouse.closePosition(m2.id, 150e18, 0, block.timestamp);
        uint256 wStayedBefore = vault.balanceOf(w, address(env.token));
        assertLt(_signedWipeoutHole(address(env.token)), -4_000e18, "negative hole credit active");

        _liquidateAll(b2, m2);
        uint256 wStayedAfter = vault.balanceOf(w, address(env.token));
        assertLt(wStayedBefore - wStayedAfter, 1e18, "M-2: staying winner NOT socialized a second time");

        // --- Branch C: closing last OI clears negative hole so fresh book does not inherit credit ---
        vm.revertToState(snapAfterWipe);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(w);
        clearingHouse.closePosition(m2.id, 150e18, 0, block.timestamp);
        wBal = vault.balanceOf(w, address(env.token));
        vm.prank(w);
        clearingHouse.withdraw(address(env.token), wBal);
        assertLt(_signedWipeoutHole(address(env.token)), -4_000e18, "negative credit before final closes");

        // b2 closes via wallet (no shortfall consumed -> hole stays strictly negative), then x1 & x2 close last OI
        m2.o.setPrice(2_400e18); // healthy at index so b2 can voluntarily close via wallet
        env.token.mint(b2, 20_000e18);
        vm.startPrank(b2);
        env.token.approve(address(clearingHouse), 20_000e18);
        clearingHouse.closePosition(m2.id, 20e18, 0, block.timestamp);
        vm.stopPrank();
        assertLt(_signedWipeoutHole(address(env.token)), -4_000e18, "still negative while M1 OI open");

        // Liquidate the last tiny M1 positions (0.1 ETH each) -> R4-L-1 keeps negative hole credit across zero OI
        // until reopen (`setPause` -> `pokeQuoteMarkets`) books the unowned excess and clears `hole = 0`.
        _liquidateAll(x1, m1);
        _liquidateAll(x2, m1);

        assertFalse(clearingHouse.hasOpenInterest(address(env.token)), "all OI closed");
        assertLt(_signedWipeoutHole(address(env.token)), -4_000e18, "R4-L-1: negative credit persists until reopen");

        // Reopen fresh book on M2: pokeQuoteMarkets books unowned excess & clears hole = 0 so fresh book inherits 0 credit
        vm.prank(admin);
        vault.setPause(address(env.token), false, false);
        assertEq(_signedWipeoutHole(address(env.token)), 0, "reopen cleared negative hole credit");
        address freshL = makeAddr("m2FreshL");
        address freshS = makeAddr("m2FreshS");
        _depQuote(env.token, freshL, 7_000e18);
        _depQuote(env.token, freshS, 100_000e18);
        m2.o.setPrice(m2.v.getMarkPrice());
        vm.prank(freshL);
        clearingHouse.openPosition(m2.id, true, 30e18, 0, block.timestamp);
        m2.o.setPrice(1_300e18);
        vm.prank(freshS);
        clearingHouse.openPosition(m2.id, false, 200e18, 0, block.timestamp);
        m2.o.setPrice(m2.v.getMarkPrice());
        uint256 freshSBefore = vault.balanceOf(freshS, address(env.token));
        _liquidateAll(freshL, m2);
        assertLt(
            vault.balanceOf(freshS, address(env.token)),
            freshSBefore - 2_000e18,
            "M-2: fresh shortfall socialized normally with 0 inherited credit"
        );
    }

    // =========================================================================
    // M-3: Two debt-only zero-vault-balance positions in a wiped quote token
    //      can BOTH fully close out-of-band without blocking each other;
    //      nonzero-vault-balance sibling still enforces band.
    // =========================================================================

    function test_R3_M3_ZeroBalanceDebtOnlySiblingsExitOutOfBandWhileNonZeroEnforcesBand() public {
        _setEmptyUsdcFund();
        (MockOracle btcOracle, vAMM btcVamm) = _deployExtraUsdcMarket(BTC_PERP);
        (MockOracle solOracle, vAMM solVamm) = _deployExtraUsdcMarket(SOL_PERP);

        vm.startPrank(admin);
        clearingHouse.setHoldingFeeRate(BTC_PERP, 500);
        clearingHouse.setHoldingFeeRate(SOL_PERP, 500);
        vm.stopPrank();

        address pump = makeAddr("m3Pump");
        address mallory = makeAddr("m3Mallory");

        fundAndDeposit(alice, 2_000e18);
        fundAndDeposit(pump, 10_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(BTC_PERP, true, 2e18, 0, type(uint256).max);
        clearingHouse.openPosition(SOL_PERP, true, 2e18, 0, type(uint256).max);
        clearingHouse.addMargin(BTC_PERP, 800e18); // BTC margin ~1000, SOL margin ~200
        vm.stopPrank();

        // Lift marks so both of Alice's positions are in profit
        btcOracle.setPrice(2_135e18);
        solOracle.setPrice(2_135e18);
        vm.startPrank(pump);
        clearingHouse.openPosition(BTC_PERP, true, 30e18, 0, type(uint256).max);
        clearingHouse.openPosition(SOL_PERP, true, 30e18, 0, type(uint256).max);
        vm.stopPrank();

        // Accrue pre-wipeout holding fees on both markets
        vm.warp(vm.getBlockTimestamp() + 30 minutes);
        clearingHouse.settleFunding(BTC_PERP, address(0));
        clearingHouse.settleFunding(SOL_PERP, address(0));

        // Production wipeout on ETH_PERP
        oracle.setPrice(2_500e18);
        fundAndDeposit(bob, 13_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 100e18, 0, type(uint256).max);
        oracle.setPrice(1_500e18);
        fundAndDeposit(mallory, 25_000e18);
        vm.prank(mallory);
        clearingHouse.openPosition(ETH_PERP, false, 300e18, 0, type(uint256).max);
        oracle.setPrice(1_250e18);
        vm.prank(liquidator);
        clearingHouse.liquidate(bob, ETH_PERP, 100e18, 0);
        assertTrue(vault.wipedOut(address(usdc)), "USDC wiped");
        assertEq(vault.balanceOf(alice, address(usdc)), 0, "Alice zero balance");
        vm.roll(block.number + 1);

        // Move both indices 5% above mark -> fills are OUT OF BAND
        btcOracle.setPrice(btcVamm.getMarkPrice() * 105 / 100);
        solOracle.setPrice(solVamm.getMarkPrice() * 105 / 100);
        assertTrue(clearingHouse.isLiquidatable(alice, BTC_PERP), "BTC debt-only liquidatable");
        assertTrue(clearingHouse.isLiquidatable(alice, SOL_PERP), "SOL debt-only liquidatable");
        assertGe(clearingHouse.getMarginRatio(alice, BTC_PERP), MMR_BPS * 1e14);
        assertGe(clearingHouse.getMarginRatio(alice, SOL_PERP), MMR_BPS * 1e14);

        uint256 snap = vm.snapshotState();

        // Part A: zero vault balance -> BOTH positions fully close out-of-band without blocking each other
        vm.startPrank(alice);
        clearingHouse.closePosition(BTC_PERP, 2e18, 0, type(uint256).max);
        clearingHouse.closePosition(SOL_PERP, 2e18, 0, type(uint256).max);
        vm.stopPrank();
        assertEq(clearingHouse.getPosition(alice, BTC_PERP).size, 0, "M-3: BTC closed out-of-band");
        assertEq(clearingHouse.getPosition(alice, SOL_PERP).size, 0, "M-3: SOL closed out-of-band");
        assertGt(vault.balanceOf(alice, address(usdc)), 100e18, "M-3: Alice received realized profit");

        // Part B: nonzero vault balance with debt-only sibling STILL enforces band -> reverts LiquidationPriceOutOfBand
        vm.revertToState(snap);
        // Settle once to store debt, give SOL a 50 USDC debt (still << unrealized profit ~250 USDC),
        // and give Alice 60 USDC recognized vault balance. Because SOL margin (~200) / total (~1200) * 60 ~ 10 < 50,
        // _settleAccountFunding leaves SOL with ~40 USDC debt AND Alice with ~50 USDC nonzero vault balance!
        clearingHouse.settleFunding(BTC_PERP, alice);
        clearingHouse.settleFunding(SOL_PERP, alice);
        _setFundingDebt(alice, SOL_PERP, 50e18);
        usdc.mint(address(vault), 60e18);
        vm.startPrank(address(clearingHouse));
        vault.recordIn(address(usdc), 60e18);
        vault.settlePnL(alice, address(usdc), int256(60e18));
        vm.stopPrank();

        assertGt(vault.balanceOf(alice, address(usdc)), 0, "Alice has nonzero balance");
        assertTrue(clearingHouse.isLiquidatable(alice, SOL_PERP), "SOL still debt-only liquidatable");
        assertGe(clearingHouse.getMarginRatio(alice, SOL_PERP), MMR_BPS * 1e14, "SOL still healthy on ratio");

        vm.prank(alice);
        vm.expectPartialRevert(ClearingHouse.LiquidationPriceOutOfBand.selector);
        clearingHouse.closePosition(BTC_PERP, 2e18, 0, type(uint256).max);
    }

    // =========================================================================
    // L-31: coverWipeoutHole covers deficit + hole when anyOI, preserves
    //       negative hole, and drops hole only by max(0, received - deficit).
    // =========================================================================

    function test_R3_L31_CoverWipeoutHoleCoversDeficitPlusHoleAndPreservesNegativeHole() public {
        _setEmptyUsdcFund();
        address winnerA = makeAddr("l31WinA");
        address winnerB = makeAddr("l31WinB");
        address loser = makeAddr("l31Loser");
        address sponsor = makeAddr("l31Sponsor");
        address depositor = makeAddr("l31Dep");

        fundAndDeposit(loser, 13_000e18);
        fundAndDeposit(winnerA, 5_000e18);
        fundAndDeposit(winnerB, 20_000e18);

        setOraclePrice(2_469e18);
        vm.prank(loser);
        clearingHouse.openPosition(ETH_PERP, true, 100e18, 0, block.timestamp);
        setOraclePrice(2_312e18);
        vm.prank(winnerA);
        clearingHouse.openPosition(ETH_PERP, false, 30e18, 0, block.timestamp);
        setOraclePrice(1_653e18);
        vm.prank(winnerB);
        clearingHouse.openPosition(ETH_PERP, false, 170e18, 0, block.timestamp);

        setOraclePrice(1_000e18);
        vm.prank(liquidator);
        clearingHouse.liquidate(loser, ETH_PERP, 100e18, 0);
        vm.roll(block.number + 1);
        assertTrue(vault.wipedOut(address(usdc)), "wiped");

        vm.prank(winnerB);
        clearingHouse.closePosition(ETH_PERP, 170e18, 0, block.timestamp);
        uint256 hole0 = clearingHouse.wipeoutHole(address(usdc));
        assertGt(hole0, 1_000e18, "positive hole");
        assertTrue(clearingHouse.hasOpenInterest(address(usdc)), "winnerA OI open");

        // Confiscate half of hole from vault custody -> creates custody deficit disjoint from hole
        uint256 seized = hole0 / 2;
        usdc.burn(address(vault), seized);
        uint256 claims = vault.totalBalances(address(usdc)) + clearingHouse.fundingPot(ETH_PERP)
            + clearingHouse.fundingSurplus(ETH_PERP);
        uint256 held = Math.min(vault.totalOf(address(usdc)), vault.accounted(address(usdc)));
        uint256 deficit = claims - held;
        assertApproxEqRel(deficit, seized, 1e12, "custody deficit equals seized");

        uint256 snap = vm.snapshotState();

        // Part A: Partial cover <= deficit drops hole by 0; next cover drops hole by exact (received - remainingDeficit)
        usdc.mint(sponsor, deficit + hole0 + 1_000e18);
        vm.startPrank(sponsor);
        usdc.approve(address(clearingHouse), type(uint256).max);

        uint256 part1 = deficit / 2;
        uint256 applied1 = clearingHouse.coverWipeoutHole(address(usdc), part1);
        assertEq(applied1, part1, "pulled first partial toward deficit");
        assertEq(clearingHouse.wipeoutHole(address(usdc)), hole0, "L-31: hole unchanged while received <= deficit");

        uint256 remDeficit = deficit - part1;
        uint256 extraForHole = 250e18;
        uint256 applied2 = clearingHouse.coverWipeoutHole(address(usdc), remDeficit + extraForHole);
        assertEq(applied2, remDeficit + extraForHole);
        assertEq(
            clearingHouse.wipeoutHole(address(usdc)),
            hole0 - extraForHole,
            "L-31: hole dropped only by max(0, received - deficit)"
        );

        // Final call covers exact remaining hole and nothing more
        uint256 applied3 = clearingHouse.coverWipeoutHole(address(usdc), type(uint256).max);
        assertEq(applied3, hole0 - extraForHole, "pulled exact remaining hole");
        assertEq(clearingHouse.wipeoutHole(address(usdc)), 0);
        vm.stopPrank();

        // Part B: Single max cover pulls exact (deficit + hole), reopens solvent, depositor withdraws in full
        vm.revertToState(snap);
        usdc.mint(sponsor, deficit + hole0 + 5_000e18);
        vm.startPrank(sponsor);
        usdc.approve(address(clearingHouse), type(uint256).max);
        uint256 appliedFull = clearingHouse.coverWipeoutHole(address(usdc), type(uint256).max);
        vm.stopPrank();
        assertEq(appliedFull, deficit + hole0, "L-31: pulled exact deficit + hole");
        assertEq(clearingHouse.wipeoutHole(address(usdc)), 0);

        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        assertFalse(vault.wipedOut(address(usdc)));

        fundAndDeposit(depositor, 10_000e18);
        vm.prank(winnerA);
        clearingHouse.closePosition(ETH_PERP, 30e18, 0, block.timestamp);
        uint256 wbBal = vault.balanceOf(winnerB, address(usdc));
        uint256 waBal = vault.balanceOf(winnerA, address(usdc));
        vm.prank(winnerB);
        clearingHouse.withdraw(address(usdc), wbBal);
        vm.prank(winnerA);
        clearingHouse.withdraw(address(usdc), waBal);
        vm.prank(depositor);
        clearingHouse.withdraw(address(usdc), 10_000e18 - 1e12);
        assertGe(usdc.balanceOf(depositor), 10_000e18 - 1e12, "L-31: post-reopen depositor withdraws whole");

        // Part C: Negative hole is preserved when coverWipeoutHole covers a custody deficit
        vm.revertToState(snap);
        uint128 curEpoch =
            uint128(uint256(vm.load(address(clearingHouse), keccak256(abi.encode(address(usdc), uint256(32))))));
        _setSignedWipeoutHole(address(usdc), curEpoch, -int128(500e18));
        usdc.mint(sponsor, deficit + 1_000e18);
        vm.startPrank(sponsor);
        usdc.approve(address(clearingHouse), type(uint256).max);
        uint256 appliedNeg = clearingHouse.coverWipeoutHole(address(usdc), deficit + 500e18);
        vm.stopPrank();
        assertEq(appliedNeg, deficit, "L-31: pulled only deficit when hole < 0");
        assertEq(_signedWipeoutHole(address(usdc)), -int128(500e18), "L-31: negative hole preserved");
    }

    // =========================================================================
    // L-6: Non-liquidation pure-reduction partial closes with (a) wallet-only
    //      settlement, (b) mixed vault+wallet settlement, and (c) reserve-clamped
    //      vault balance compute lossMargin correctly without falsely entering
    //      liquidation shortfall fallback.
    // =========================================================================

    function _setupL6WipeoutWithSibling(address eve) internal returns (MockOracle btcOracle) {
        _setEmptyUsdcFund();
        (btcOracle,) = _deployExtraUsdcMarket(BTC_PERP);
        address mallory = makeAddr("l6Mallory");

        oracle.setPrice(2_500e18);
        fundAndDeposit(bob, 13_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 100e18, 0, type(uint256).max);

        fundAndDeposit(eve, 4_000e18);
        vm.startPrank(eve);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, type(uint256).max);
        clearingHouse.openPosition(BTC_PERP, true, 1e18, 0, type(uint256).max);
        clearingHouse.addMargin(BTC_PERP, 800e18); // BTC margin ~1000, ETH margin ~2500
        vm.stopPrank();

        oracle.setPrice(1_500e18);
        fundAndDeposit(mallory, 25_000e18);
        vm.prank(mallory);
        clearingHouse.openPosition(ETH_PERP, false, 300e18, 0, type(uint256).max);

        oracle.setPrice(1_250e18);
        vm.prank(liquidator);
        clearingHouse.liquidate(bob, ETH_PERP, 100e18, 0);
        assertTrue(vault.wipedOut(address(usdc)), "wiped");
        vm.roll(block.number + 1);

        // Both ETH and BTC healthy at index while ETH mark (~1200) is far below Eve's entry (~2500)
        // Oracle at $2,750 keeps 5 ETH healthy (> 5% MMR) even when ETH margin drops to 0 in L-6b/c
        oracle.setPrice(2_750e18);
        btcOracle.setPrice(2_200e18);
        assertFalse(clearingHouse.isLiquidatable(eve, ETH_PERP), "ETH healthy");
        assertFalse(clearingHouse.isLiquidatable(eve, BTC_PERP), "BTC healthy");
    }

    function test_R3_L6_PureReductionPartialCloseLossMarginAllThreeSettlementModes() public {
        address eve = makeAddr("l6Eve");
        _setupL6WipeoutWithSibling(eve);
        uint256 snap = vm.snapshotState();

        // --- (a) Wallet-only settlement (vaultBalance == 0, moved == 0 -> lossMargin == 0) ---
        uint256 ethMarginBefore = clearingHouse.getPosition(eve, ETH_PERP).margin;
        uint256 walletFund = 7_000e18;
        usdc.mint(eve, walletFund);
        uint256 accBefore = vault.accounted(address(usdc));

        vm.startPrank(eve);
        usdc.approve(address(clearingHouse), type(uint256).max);
        clearingHouse.closePosition(ETH_PERP, 5e18, 0, type(uint256).max);
        vm.stopPrank();

        uint256 walletPaid = walletFund - usdc.balanceOf(eve);
        assertEq(clearingHouse.getPosition(eve, ETH_PERP).size, 5e18, "L-6a: 50% reduced");
        assertEq(
            clearingHouse.getPosition(eve, ETH_PERP).margin,
            ethMarginBefore - Calculations.mulDiv(ethMarginBefore, 5e18, 10e18),
            "L-6a: lossMargin == 0 so margin drops ONLY by sliceMargin"
        );
        assertEq(vault.balanceOf(eve, address(usdc)), 0, "L-6a: 0 vault shares minted");
        assertGt(walletPaid, 5_000e18, "L-6a: loss paid from wallet");
        assertEq(vault.accounted(address(usdc)) - accBefore, walletPaid, "L-6a: custody recorded");

        // --- (b) Mixed vault+wallet PARTIAL close underbacked (pre[1] < pre[2], 0 < moved < lossUnits) ---
        // 50% partial close of ETH while sibling BTC stays open: ETH consumes its pro-rata vault share and pays
        // the remainder from wallet, preserving sibling BTC's exact backing ratio and NOT reverting IMRBreach!
        vm.revertToState(snap);
        uint256 ethM = clearingHouse.getPosition(eve, ETH_PERP).margin;
        uint256 btcM = clearingHouse.getPosition(eve, BTC_PERP).margin;
        uint256 resBefore = ethM + btcM;
        uint256 seedBal = 500e18; // strictly < resBefore (~3500) -> underbacked
        assertLt(seedBal, resBefore);

        usdc.mint(address(vault), seedBal);
        vm.startPrank(address(clearingHouse));
        vault.recordIn(address(usdc), seedBal);
        vault.settlePnL(eve, address(usdc), int256(seedBal));
        vm.stopPrank();

        uint256 ethVaultCap = Calculations.mulDiv(ethM, seedBal, resBefore);
        usdc.mint(eve, 15_000e18);
        vm.startPrank(eve);
        usdc.approve(address(clearingHouse), type(uint256).max);
        clearingHouse.closePosition(ETH_PERP, 5e18, 0, type(uint256).max);
        vm.stopPrank();

        uint256 balAfterB = vault.balanceOf(eve, address(usdc));
        assertEq(clearingHouse.getPosition(eve, ETH_PERP).size, 5e18, "L-6b: mixed 50% partial close succeeded");
        assertApproxEqAbs(balAfterB, seedBal - ethVaultCap, 2, "L-6b: vault debited only ETH pro-rata share");
        assertEq(clearingHouse.getPosition(eve, BTC_PERP).margin, btcM, "L-6b: BTC margin intact");
        // BTC backing ratio preserved: balAfterB / totalReserved >= seedBal / resBefore
        assertGe(
            Calculations.mulDiv(balAfterB, resBefore, clearingHouse._totalReservedMargin(eve)) + 2,
            seedBal,
            "L-6b: sibling BTC backing ratio preserved"
        );

        // --- (c) Reserve-clamped vault balance PARTIAL close (pre[1] >= pre[2], 0 < moved < lossUnits) ---
        // 50% partial close of ETH while sibling BTC stays open: vault debits ETH's reserve + free balance and
        // clamps cleanly at sibling BTC's reserve while wallet pays the remaining loss.
        vm.revertToState(snap);
        uint256 fullBal = resBefore + 200e18; // overbacked: free = 200, ETH cap = ethM + 200 < loss (~6500)
        usdc.mint(address(vault), fullBal);
        vm.startPrank(address(clearingHouse));
        vault.recordIn(address(usdc), fullBal);
        vault.settlePnL(eve, address(usdc), int256(fullBal));
        vm.stopPrank();

        usdc.mint(eve, 15_000e18);
        vm.startPrank(eve);
        usdc.approve(address(clearingHouse), type(uint256).max);
        clearingHouse.closePosition(ETH_PERP, 5e18, 0, type(uint256).max);
        vm.stopPrank();

        assertEq(clearingHouse.getPosition(eve, ETH_PERP).size, 5e18, "L-6c: reserve-clamped 50% partial close succeeded");
        assertEq(vault.balanceOf(eve, address(usdc)), btcM, "L-6c: vault balance clamped to sibling BTC reserve");
        assertFalse(clearingHouse.isLiquidatable(eve, BTC_PERP), "L-6c: sibling BTC remains 100% backed");

        // --- (d) 1-unit vault balance mixed partial close (Claude Stage 4 R1 B-1 edge case) ---
        vm.revertToState(snap);
        uint256 dustBal = 1e18;
        usdc.mint(address(vault), dustBal);
        vm.startPrank(address(clearingHouse));
        vault.recordIn(address(usdc), dustBal);
        vault.settlePnL(eve, address(usdc), int256(dustBal));
        vm.stopPrank();

        usdc.mint(eve, 15_000e18);
        vm.startPrank(eve);
        usdc.approve(address(clearingHouse), type(uint256).max);
        clearingHouse.closePosition(ETH_PERP, 5e18, 0, type(uint256).max);
        vm.stopPrank();
        assertEq(clearingHouse.getPosition(eve, ETH_PERP).size, 5e18, "L-6d: tiny-vault mixed 50% partial close succeeded");
    }

    // =========================================================================
    // L-7: applyTrade includes actual wipeout haircut in deferred slippage
    //      check (amountLimit > 0 reverts when haircut exceeds slippage bound;
    //      amountLimit == 0 opts out).
    // =========================================================================

    function test_R3_L7_DeferredSlippageBoundsWipeoutHaircut() public {
        _setEmptyUsdcFund();
        address mallory = makeAddr("l7Mallory");
        address trent = makeAddr("l7Trent");

        oracle.setPrice(2_500e18);
        fundAndDeposit(bob, 13_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 100e18, 0, type(uint256).max);

        fundAndDeposit(trent, 5_000e18);
        vm.prank(trent);
        clearingHouse.openPosition(ETH_PERP, false, 20e18, 0, type(uint256).max);

        oracle.setPrice(1_500e18);
        fundAndDeposit(mallory, 25_000e18);
        vm.prank(mallory);
        clearingHouse.openPosition(ETH_PERP, false, 300e18, 0, type(uint256).max);

        oracle.setPrice(1_250e18);
        vm.prank(liquidator);
        clearingHouse.liquidate(bob, ETH_PERP, 100e18, 0);
        assertTrue(vault.wipedOut(address(usdc)), "wiped");
        vm.roll(block.number + 1);

        // Mallory closes first and drains all recognized custody
        vm.prank(mallory);
        clearingHouse.closePosition(ETH_PERP, 300e18, 0, type(uint256).max);
        uint256 snap = vm.snapshotState();

        // 1. closePosition with amountLimit > 0 reverts "slippage" because haircut breaches limit
        vm.prank(trent);
        vm.expectRevert(bytes("slippage"));
        clearingHouse.closePosition(ETH_PERP, 20e18, 40_000e18, type(uint256).max);

        // 2. Pure-reduction openPosition with amountLimit > 0 also reverts "slippage"
        vm.prank(trent);
        vm.expectRevert(bytes("slippage"));
        clearingHouse.openPosition(ETH_PERP, true, 20e18, 40_000e18, type(uint256).max);
        assertEq(clearingHouse.getPosition(trent, ETH_PERP).size, -20e18, "trent position untouched");

        // 3. After recapitalization via coverWipeoutHole, the SAME amountLimit succeeds and delivers profit
        uint256 hole = clearingHouse.wipeoutHole(address(usdc));
        usdc.mint(admin, hole);
        vm.startPrank(admin);
        usdc.approve(address(clearingHouse), hole);
        clearingHouse.coverWipeoutHole(address(usdc), hole);
        vm.stopPrank();

        vm.prank(trent);
        clearingHouse.closePosition(ETH_PERP, 20e18, 40_000e18, type(uint256).max);
        assertEq(clearingHouse.getPosition(trent, ETH_PERP).size, 0, "L-7: closed after recap");
        assertGt(vault.balanceOf(trent, address(usdc)), 8_000e18, "L-7: protected profit delivered");

        // 4. amountLimit == 0 explicitly opts out of slippage protection and succeeds even under 100% haircut
        vm.revertToState(snap);
        vm.prank(trent);
        clearingHouse.closePosition(ETH_PERP, 20e18, 0, type(uint256).max);
        assertEq(clearingHouse.getPosition(trent, ETH_PERP).size, 0, "L-7: amountLimit == 0 opted out cleanly");
        assertEq(vault.balanceOf(trent, address(usdc)), 0, "took haircut with opt-out");
    }

    // =========================================================================
    // L-10: marginSpent scales proportionally across _drawSurplusMargin,
    //       _releasePartialPenaltyMargin, _rebaseMargins, and removeMargin.
    // =========================================================================

    function test_R3_L10_DrawSurplusMarginScalesMarginSpent() public {
        (MockOracle btcOracle, vAMM btcVamm) =
            _deployUsdcMarket(BTC_PERP, 2_000e18, 1_000e18, TRADE_FEE_BPS, 1, 1000, 500, 250);

        fundAndDeposit(alice, 8_169 * USDC_UNIT);
        vm.startPrank(alice);
        clearingHouse.openPosition(BTC_PERP, true, 28e18, 0, type(uint256).max);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, type(uint256).max);
        clearingHouse.addMargin(
            ETH_PERP, vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice)
        );
        vm.stopPrank();
        fundAndDeposit(bob, 200_000 * USDC_UNIT);

        // First BTC partial liquidation during ETH oracle outage books owed penalty
        btcOracle.setPrice(1_844e18);
        _moveToReservePrice(btcVamm, BTC_PERP, bob, 1_844e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        oracle.setPrice(0);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, BTC_PERP, 25e18, 0);
        oracle.setPrice(2_000e18);
        vm.roll(vm.getBlockNumber() + 1);
        assertGt(clearingHouse.liquidationPenaltyOwedUnits(alice, BTC_PERP), 0, "owed penalty booked");

        // ETH pays holding fee while owed > 0, recording positive marginSpent
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 10_000);
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i = 0; i < 700; i++) {
            t += 1 hours;
            vm.warp(t);
            clearingHouse.settleFunding(ETH_PERP, address(0));
        }
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, 0);

        uint256 ethMarginBefore = clearingHouse.getPosition(alice, ETH_PERP).margin;
        uint256 ethSpentBefore = _marginSpent(alice, ETH_PERP);
        assertGt(ethSpentBefore, 0, "ETH marginSpent recorded");

        // ETH rallies; second BTC partial liquidation draws ETH's surplus margin via _drawSurplusMargin
        oracle.setPrice(2_200e18);
        _moveToReservePrice(vamm, ETH_PERP, bob, 2_200e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        _moveToReservePrice(btcVamm, BTC_PERP, bob, 1_847.688e18, 0);
        vm.roll(vm.getBlockNumber() + 1);

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, BTC_PERP, 0.1e18, 0);
        vm.roll(vm.getBlockNumber() + 1);

        uint256 ethMarginAfter = clearingHouse.getPosition(alice, ETH_PERP).margin;
        uint256 ethSpentAfter = _marginSpent(alice, ETH_PERP);
        assertLt(ethMarginAfter, ethMarginBefore, "ETH surplus margin was drawn");
        assertLt(ethSpentAfter, ethMarginAfter, "L-10: ETH retains unconsumed weight after draw");
        assertApproxEqAbs(
            ethSpentAfter,
            Calculations.mulDiv(ethSpentBefore, ethMarginAfter, ethMarginBefore),
            2,
            "L-10: marginSpent scaled proportionally in _drawSurplusMargin"
        );

        // Next 10 hours of holding fee is paid in full; healthy ETH donor stays non-liquidatable
        for (uint256 i = 0; i < 10; i++) {
            t += 1 hours;
            vm.warp(t);
            clearingHouse.settleFunding(ETH_PERP, address(0));
        }
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, 0, "L-10: next holding fee paid in full");
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "L-10: healthy ETH donor NOT liquidatable");
    }

    function test_R3_L10_RemoveMarginRebaseAndPartialPenaltyReleaseScaleMarginSpent() public {
        uint256 snapClean = vm.snapshotState();
        (MockOracle btcOracle,) = _deployExtraUsdcMarket(BTC_PERP);

        // --- Path 1: removeMargin ---
        fundAndDeposit(alice, 1_550 * USDC_UNIT);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(BTC_PERP, true, 1e18, 0, block.timestamp);
        clearingHouse.addMargin(ETH_PERP, 900e18);
        clearingHouse.addMargin(BTC_PERP, 400e18);
        vm.stopPrank();
        uint256 excessFree = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        if (excessFree > 0) {
            vm.prank(alice);
            clearingHouse.withdraw(address(usdc), excessFree);
        }

        _setOwedPenalty(alice, BTC_PERP, 300e18);
        _setFundingDebt(alice, ETH_PERP, 100e18);
        clearingHouse.settleFunding(ETH_PERP, alice);

        // Keep BTC_PERP's oracle unreadable so _settleAccountFunding does not end BTC_PERP's penalty episode
        btcOracle.setPrice(0);

        uint256 mBeforeRem = clearingHouse.getPosition(alice, ETH_PERP).margin;
        uint256 xBeforeRem = _marginSpent(alice, ETH_PERP);
        assertGt(xBeforeRem, 0, "marginSpent > 0 before removeMargin");

        uint256 snap = vm.snapshotState();

        vm.prank(alice);
        clearingHouse.removeMargin(ETH_PERP, 400e18);
        uint256 mAfterRem = clearingHouse.getPosition(alice, ETH_PERP).margin;
        assertEq(mAfterRem, mBeforeRem - 400e18);
        assertEq(
            _marginSpent(alice, ETH_PERP),
            Calculations.mulDiv(xBeforeRem, mAfterRem, mBeforeRem),
            "L-10: removeMargin scales marginSpent proportionally"
        );

        // --- Path 2: _rebaseMargins (via depositMargin on underbacked vault) ---
        vm.revertToState(snap);
        uint256 curBal = vault.balanceOf(alice, address(usdc));
        uint256 cutLoss = curBal - 50e18; // leaves parValue == 50e18 < IMR (~170e18) so depositMargin(50e18) fits
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), cutLoss);
        uint256 parValue = vault.balanceOf(alice, address(usdc)); // 18-dec USDC par
        uint256 reservedBefore = clearingHouse._totalReservedMargin(alice);
        assertLt(parValue, reservedBefore, "underbacked for rebase");

        oracle.setPrice(1_700e18); // creates IMR top-up room on ETH_PERP
        uint256 expectedRebasedM = Calculations.mulDiv(mBeforeRem, parValue, reservedBefore);
        uint256 expectedRebasedX = Calculations.mulDiv(xBeforeRem, expectedRebasedM, mBeforeRem);

        usdc.mint(alice, 50e18);
        vm.startPrank(alice);
        usdc.approve(address(vault), 50e18);
        clearingHouse.depositMargin(ETH_PERP, 50e18);
        vm.stopPrank();

        assertEq(
            _marginSpent(alice, ETH_PERP),
            expectedRebasedX,
            "L-10: _rebaseMargins scales marginSpent proportionally"
        );

        // --- Path 3: _releasePartialPenaltyMargin ---
        vm.revertToState(snapClean);
        address carol = makeAddr("l10Carol");
        fundAndDeposit(carol, 2_100 * USDC_UNIT);
        vm.startPrank(carol);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        uint256 cFree = vault.balanceOf(carol, address(usdc)) - clearingHouse._totalReservedMargin(carol);
        if (cFree > 0) clearingHouse.addMargin(ETH_PERP, cFree);
        vm.stopPrank();
        // Set carol's balance == margin (~2100), owed = 400 on ETH_PERP -> unowed < reserved even after 10% slice release
        uint256 cBal0 = vault.balanceOf(carol, address(usdc));
        uint256 cRes0 = clearingHouse._totalReservedMargin(carol);
        assertEq(cBal0, cRes0, "carol fully reserved");

        _setOwedPenalty(carol, ETH_PERP, 350e18);
        _setFundingDebt(carol, ETH_PERP, 100e18);
        clearingHouse.settleFunding(ETH_PERP, carol);
        uint256 cM0 = clearingHouse.getPosition(carol, ETH_PERP).margin;
        uint256 cX0 = _marginSpent(carol, ETH_PERP);
        assertGt(cX0, 0, "carol marginSpent > 0");

        // Push mark well above carol's entry so partial liquidation realizes positive PnL (lifting vPost > minKeep
        // while unowed < mPostTrade so free == 0), while index at $1,850 makes 10 ETH liquidatable.
        fundAndDeposit(bob, 500_000 * USDC_UNIT);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 100e18, 0, block.timestamp);
        oracle.setPrice(1_850e18);
        assertTrue(clearingHouse.isLiquidatable(carol, ETH_PERP), "carol liquidatable");

        uint256 keeperBefore = vault.balanceOf(liquidator, address(usdc));
        int256 realizedBefore = clearingHouse.getPosition(carol, ETH_PERP).realizedPnL;
        vm.prank(liquidator);
        clearingHouse.liquidate(carol, ETH_PERP, 1e18, 0);

        uint256 keeperPaid = vault.balanceOf(liquidator, address(usdc)) - keeperBefore;
        assertGt(keeperPaid, 0, "keeper paid via _releasePartialPenaltyMargin");
        int256 realizedDelta = clearingHouse.getPosition(carol, ETH_PERP).realizedPnL - realizedBefore;
        assertGt(realizedDelta, 0, "positive realized PnL");

        uint256 mBeforeSlice = cM0 + uint256(realizedDelta);
        uint256 mPostTrade = mBeforeSlice - Calculations.mulDiv(mBeforeSlice, 1e18, 10e18);
        uint256 uAfterTrade = Calculations.mulDiv(mBeforeSlice - cX0, 9e18, 10e18);
        uint256 xPostTrade = mPostTrade - uAfterTrade;
        uint256 mFinal = clearingHouse.getPosition(carol, ETH_PERP).margin;
        uint256 xFinal = _marginSpent(carol, ETH_PERP);

        assertLt(mFinal, mPostTrade, "penalty margin cut applied in _releasePartialPenaltyMargin");
        assertEq(
            xFinal,
            Calculations.mulDiv(xPostTrade, mFinal, mPostTrade),
            "L-10: _releasePartialPenaltyMargin scales marginSpent proportionally"
        );
    }

    // =========================================================================
    // L-18: Eager fee sweep reverts SweepBurnsRevenue() when burned > amount / 20
    //       (> 5% single-hop, bounding symmetric 2-hop burn to <= 10%).
    // =========================================================================

    function test_R3_L18_EagerFeeSweepThreshold5PctSingleHopCapsTwoHopBurnAt10Pct() public {
        uint256 S = 1_000;
        bytes32 mkt = keccak256("L18-MKT");

        vm.startPrank(admin);
        R3FlatSurchargeToken fst = new R3FlatSurchargeToken(S);
        MockOracle mOracle = new MockOracle(100e18, 18);
        mOracle.setSymbolPrice("FST", 1e18);
        CollateralVault cv = new CollateralVault();
        cv.setOracle(address(mOracle));
        MarketRegistry mr = new MarketRegistry();
        mOracle.setMarketRegistry(address(mr));
        ClearingHouse ch = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(new ClearingHouse(address(new ClearingHouseLogic()), address(new ClearingHouseFunding()))),
                    abi.encodeCall(ClearingHouse.initialize, (address(cv), address(mr), admin))
                )
            )
        );
        InsuranceFund fund = new InsuranceFund(address(fst), address(ch));
        FeeRouter router = new FeeRouter(address(fst), address(fund), treasury, address(ch), 5_000, 5_000);
        fund.setFeeRouter(address(router), true);
        fund.setAuthorized(address(ch), true);
        cv.setClearinghouse(address(ch));
        mr.setClearingHouse(address(ch));
        cv.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(fst),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 200,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "FST"
            })
        );
        vAMM mVamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (address(ch), address(mOracle), 100e18, 1_000_000e18, uint128(1e24), uint16(0), 100, 1e18)
                    )
                )
            )
        );
        mVamm.setRegistry(address(mr));
        mr.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: mkt,
                vamm: address(mVamm),
                oracle: address(mOracle),
                baseAsset: address(weth),
                quoteToken: address(fst),
                baseUnit: 1e18,
                feeBps: 10,
                feeRouter: address(router),
                insuranceFund: address(fund)
            })
        );
        ch.setRiskParams(mkt, 1000, 500, 200, 0, 0, 0);
        vm.stopPrank();

        fst.mint(alice, 20_000e6);
        vm.startPrank(alice);
        fst.approve(address(cv), 10_000e6);
        ch.deposit(address(fst), 10_000e6);
        vm.stopPrank();

        // Trade 1: fee ~10_010 (10 * S) -> single-hop burn S = 1_000 > amount / 20 (500) -> eager push aborts!
        uint256 supplyBefore = fst.totalSupply();
        vm.prank(alice);
        ch.openPosition(mkt, true, 0.1001e18, 0, block.timestamp);

        assertEq(fst.totalSupply(), supplyBefore, "L-18: 0 surcharge burned when single-hop > 5%");
        uint256 booked = ch.pendingTradeFees(address(router), address(fst));
        assertGt(booked, 10 * S, "L-18: fee kept booked for batched sweep");
        assertLt(booked, 20 * S, "L-18: fee is between 10*S and 20*S");

        // Direct self-call check: pushFeeEager explicitly reverts SweepBurnsRevenue() when burned > amount / 20
        vm.prank(address(ch));
        vm.expectRevert(ClearingHouse.SweepBurnsRevenue.selector);
        ch.pushFeeEager(address(router), address(fst), booked, false);

        // Trade 2: R4-L-8 reverts pushFeeEager on ANY nonzero transit burn (burned != 0),
        // keeping the fee booked for explicit owner sweepFees instead of burning flat surcharge per trade.
        vm.prank(alice);
        ch.addMargin(mkt, 1_000e18);
        uint256 supplyBefore2 = fst.totalSupply();
        vm.prank(alice);
        ch.openPosition(mkt, true, 0.21e18, 0, block.timestamp);

        assertEq(fst.totalSupply(), supplyBefore2, "R4-L-8: eager push burns 0 even on larger fee");
        uint256 bookedAfter2 = ch.pendingTradeFees(address(router), address(fst));
        assertGt(bookedAfter2, booked, "R4-L-8: new fee booked alongside earlier fee for batched owner sweep");

        // Explicit owner sweepFees batches both fees into a single transfer pair
        vm.prank(admin);
        ch.sweepFees(address(router), address(fst));
        uint256 burnedSweep = supplyBefore2 - fst.totalSupply();
        assertEq(burnedSweep, 2 * S, "R4-L-8: single batched owner sweep paid 2*S once");
        assertEq(ch.pendingTradeFees(address(router), address(fst)), 0, "all booked fees swept");
    }

    // =========================================================================
    // L-30: lockMarginTopUp skips payTopUpDebt when market oracle is unreadable.
    // =========================================================================

    function test_R3_L30_LockMarginTopUpSkipsPayTopUpDebtDuringOracleOutage() public {
        address dave = makeAddr("l30Dave");
        fundAndDeposit(alice, 1_500e18);
        fundAndDeposit(bob, 10_000e18);
        fundAndDeposit(dave, 10_000e18);

        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, type(uint256).max);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0, type(uint256).max);

        // Phase 1: longs pay; bob closes with a funding claim, alice carries fundingDebt with 0 balance
        setOraclePrice(1_700e18);
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i = 0; i < 14; i++) {
            t += 1 hours;
            vm.warp(t);
            clearingHouse.settleFunding(ETH_PERP, address(0));
        }
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 10e18, 0, type(uint256).max);
        clearingHouse.settleFunding(ETH_PERP, alice);
        uint256 debt = clearingHouse.getPosition(alice, ETH_PERP).fundingDebt;
        assertGt(debt, 0, "alice has carried debt");
        clearingHouse.settleFunding(ETH_PERP, bob);
        assertGe(clearingHouse.fundingClaims(bob, ETH_PERP) + 1e6, debt, "bob holds claim");
        assertEq(getCollateralBalance(alice), 0, "alice at 0 balance");

        // Phase 2: premium reverses; alice accrues unsettled receiving funding > debt
        setOraclePrice(2_000e18);
        vm.prank(dave);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0, type(uint256).max);
        setOraclePrice(2_300e18);
        for (uint256 i = 0; i < 3; i++) {
            t += 1 hours;
            vm.warp(t);
            clearingHouse.settleFunding(ETH_PERP, address(0));
        }

        fundUser(alice, debt);
        vm.prank(alice);
        usdc.approve(address(vault), type(uint256).max);

        // Oracle outage: depositMargin skips payTopUpDebt -> deposit stays with alice, bob takes 0
        oracle.setPrice(0);
        uint256 bobBefore = getCollateralBalance(bob);
        vm.prank(alice);
        clearingHouse.depositMargin(ETH_PERP, debt);

        assertEq(getCollateralBalance(alice), debt, "L-30: full deposit retained in vault balance");
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).margin, debt, "L-30: full deposit added to margin");
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, debt, "L-30: debt deferred until oracle live");

        clearingHouse.settleFunding(ETH_PERP, bob);
        assertEq(getCollateralBalance(bob), bobBefore, "L-30: bob took 0 of alice's outage top-up");

        // Oracle recovery: alice's receiving funding nets her debt cleanly while keeping her full deposit
        oracle.setPrice(2_300e18);
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, 0, "L-30: debt netted on recovery");
        assertGe(getCollateralBalance(alice), debt, "L-30: alice kept her entire deposit");
        assertGe(clearingHouse.getPosition(alice, ETH_PERP).margin, debt, "L-30: margin preserved");
    }

    // =========================================================================
    // I-11: _replayDebit resets marginSpent = 0 when net collateral drops to 0.
    // =========================================================================

    function test_R3_I11_ReplayDebitResetsMarginSpentAtZeroNetCollateral() public {
        (MockOracle btcOracle,) = _deployExtraUsdcMarket(BTC_PERP);
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(BTC_PERP, 10_000); // 100% APR

        fundAndDeposit(alice, 5_000e18);
        fundAndDeposit(bob, 20_000e18);

        // Open ETH_PERP first (index 0 in _userActiveMarkets[alice]), BTC_PERP second (index 1)
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(BTC_PERP, true, 10e18, 0, block.timestamp);
        vm.stopPrank();
        vm.prank(bob);
        clearingHouse.openPosition(BTC_PERP, false, 10e18, 0, block.timestamp);

        // Accrue 2 hours with BTC index at $2,400 -> bob pays ~480 USDC into fundingPot[BTC_PERP],
        // and alice accrues ~5.5 USDC holding fee + ~480 USDC receiving funding on BTC_PERP.
        btcOracle.setPrice(2_400e18);
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i = 0; i < 2; i++) {
            t += 1 hours;
            vm.warp(t);
            clearingHouse.settleFunding(BTC_PERP, address(0));
        }
        clearingHouse.settleFunding(BTC_PERP, bob);
        assertGt(clearingHouse.fundingPot(BTC_PERP), 300e18, "BTC fundingPot funded by bob");

        // Configure I-11 state for alice:
        // owed = 500, bal = 300 (< owed -> net == 0), both margins = 0 (resBefore == 0),
        // stale BTC marginSpent = 1000, ETH fundingDebt = 10 (triggers _replayDebit at net == 0 == resBefore).
        uint256 curBal = vault.balanceOf(alice, address(usdc));
        vm.prank(address(clearingHouse));
        vault.settlePnL(alice, address(usdc), -int256(curBal - 300e18));
        assertEq(vault.balanceOf(alice, address(usdc)), 300e18);

        bytes32 ethPosSlot = keccak256(abi.encode(ETH_PERP, keccak256(abi.encode(alice, uint256(3)))));
        bytes32 btcPosSlot = keccak256(abi.encode(BTC_PERP, keccak256(abi.encode(alice, uint256(3)))));
        vm.store(address(clearingHouse), bytes32(uint256(ethPosSlot) + 1), bytes32(uint256(0)));
        vm.store(address(clearingHouse), bytes32(uint256(btcPosSlot) + 1), bytes32(uint256(0)));
        vm.store(address(clearingHouse), keccak256(abi.encode(alice, uint256(4))), bytes32(uint256(0)));
        _setOwedPenalty(alice, ETH_PERP, 500e18);
        _setFundingDebt(alice, ETH_PERP, 10e18);
        _setMarginSpent(alice, BTC_PERP, 1_000e18);

        // View replay BEFORE live settlement: ETH's _replayDebit sees net == 0 >= resBefore == 0
        // and resets q[BTC].mSpent = 0, allowing BTC's holding fee to be paid out of its +480 credit.
        bool liqViewBefore = clearingHouse.isLiquidatable(alice, BTC_PERP);
        uint256 ratioViewBefore = clearingHouse.getMarginRatio(alice, BTC_PERP);
        assertFalse(liqViewBefore, "I-11: view replay resets stale mSpent so BTC holding fee is paid");

        // Live settlement parity: settle ETH (which settles all active markets for alice: ETH clears stale
        // 1000e18 marginSpent -> 0, then BTC pays its fresh ~$8.22 holding fee cleanly)
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertLt(_marginSpent(alice, BTC_PERP), 100e18, "live settlement cleared stale 1000e18 marginSpent");
        clearingHouse.settleFunding(BTC_PERP, alice);
        assertEq(clearingHouse.getPosition(alice, BTC_PERP).fundingDebt, 0, "BTC holding fee paid in full");
        assertEq(clearingHouse.isLiquidatable(alice, BTC_PERP), liqViewBefore, "I-11: view matches live isLiquidatable");
        assertEq(
            clearingHouse.getMarginRatio(alice, BTC_PERP),
            ratioViewBefore,
            "I-11: view matches live getMarginRatio"
        );
    }

    // =========================================================================
    // M-4 + M-5: Decoupled transient same-tx lock & normalized volume trade lock
    // =========================================================================

    function _setupDualSideLiquidatable() internal returns (address longLeg, address shortLeg) {
        longLeg = makeAddr("m4LongLeg");
        shortLeg = makeAddr("m4ShortLeg");
        address arb = makeAddr("m4Arb");

        fundAndDeposit(longLeg, 1_500 * USDC_UNIT);
        vm.prank(longLeg);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);

        setOraclePrice(1_800e18);
        fundAndDeposit(arb, 100_000 * USDC_UNIT);
        _moveToReservePrice(vamm, ETH_PERP, arb, 1_800e18, 0);

        fundAndDeposit(shortLeg, 1_100 * USDC_UNIT);
        vm.prank(shortLeg);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0, block.timestamp);

        vm.roll(vm.getBlockNumber() + 1);
        setOraclePrice(1_860e18);
        _moveToReservePrice(vamm, ETH_PERP, arb, 1_860e18, 0);
        assertTrue(clearingHouse.isLiquidatable(longLeg, ETH_PERP), "long liquidatable");
        assertTrue(clearingHouse.isLiquidatable(shortLeg, ETH_PERP), "short liquidatable");
    }

    function test_R3_M4_M5_AtomicSameTxOppositeLiqAndDustLiqTradeRevert() public {
        (address longLeg, address shortLeg) = _setupDualSideLiquidatable();

        R3AtomicLiqHelper helper = new R3AtomicLiqHelper(clearingHouse);
        vm.prank(admin);
        clearingHouse.setWhitelistedLiquidator(address(helper), true);
        fundAndDeposit(address(helper), 50_000 * USDC_UNIT);

        // 1. Atomic same-tx opposite-side liquidation reverts SameBlockPostLiquidationTrade
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        helper.liquidateTwo(ETH_PERP, longLeg, 10e18, shortLeg, 10e18);

        // 2. Atomic same-tx dust liquidation (band-capped normX18 < 1e15) + trade STILL reverts via transient txKey
        _moveToReservePrice(vamm, ETH_PERP, address(helper), 1_860e18 * 9_900 / 10_000, 1e13);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        helper.liquidateAndOpen(ETH_PERP, longLeg, 10e18, true, 1e18);
    }

    /// forge-config: default.isolate = true
    function test_R3_M4_IndependentTxOppositeSideLiqSucceedsSameBlockZeroShielding() public {
        (address longLeg, address shortLeg) = _setupDualSideLiquidatable();
        address keeper2 = makeAddr("m4Keeper2");
        vm.prank(admin);
        clearingHouse.setWhitelistedLiquidator(keeper2, true);
        fundAndDeposit(liquidator, 100_000 * USDC_UNIT);

        uint256 snap = vm.snapshotState();

        // Case 1: Dust long liquidation (tx 1) does NOT block opposite-side short liquidation (tx 2) in SAME block
        _moveToReservePrice(vamm, ETH_PERP, liquidator, 1_860e18 * 9_900 / 10_000, 1e13);
        uint256 longBefore = _absSize(longLeg, ETH_PERP);
        vm.prank(liquidator);
        clearingHouse.liquidate(longLeg, ETH_PERP, uint128(longBefore), 0);
        assertLt(longBefore - _absSize(longLeg, ETH_PERP), 1e14, "dust long liquidation");

        vm.prank(keeper2);
        clearingHouse.liquidate(shortLeg, ETH_PERP, 10e18, 0);
        assertEq(_absSize(shortLeg, ETH_PERP), 0, "M-4: opposite-side short liquidated in SAME block (0 blocks shielded)");
        assertEq(_fromInsurance(address(usdc)), 0, "M-4: 0 insurance bad debt");

        // Case 2: Large long liquidation (normX18 >= 1e15, tx 1) STILL allows opposite-side short liq (tx 2) same block
        vm.revertToState(snap);
        vm.prank(liquidator);
        clearingHouse.liquidate(longLeg, ETH_PERP, 10e18, 0);
        vm.prank(keeper2);
        clearingHouse.liquidate(shortLeg, ETH_PERP, 10e18, 0);
        assertEq(_absSize(shortLeg, ETH_PERP), 0, "M-4: full opposite-side liq succeeds cross-tx in same block");
    }

    /// forge-config: default.isolate = true
    function test_R3_M5_NormalizedVolumeThresholdBoundaryBlock0ZeroFeeAndHighReserve() public {
        // --- Part A: Exact lock boundary + cumulative crossing. ETH_PERP's fee is 10 bps, so a fill counts
        //     filled * 2e18 / preX (half the fee's share of the reserve trips the 1e15 lock) ---
        fundAndDeposit(alice, 1_500 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);

        fundAndDeposit(bob, 2_000 * USDC_UNIT);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        _topUpMargin(bob, ETH_PERP, 500 * USDC_UNIT);

        setOraclePrice(1_920e18);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "alice liquidatable");
        assertFalse(clearingHouse.isLiquidatable(bob, ETH_PERP), "bob healthy");

        vm.roll(100);
        uint256 snapBoundary = vm.snapshotState();

        // A1: 1 wei below the boundary -> does NOT lock same-block trades
        (uint256 preX,) = vamm.getReserves();
        uint128 justBelow = uint128(Calculations.mulDiv(preX, 5e14, 1e18) - 1);
        assertLt(Calculations.mulDiv(justBelow, 2e18, preX), 1e15, "normX18 below 1e15");
        assertGe(Calculations.mulDiv(justBelow + 2, 2e18, preX), 1e15, "not at the boundary");

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, justBelow, 0);

        uint256 snapAfterBelow = vm.snapshotState();
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
        assertEq(_absSize(bob, ETH_PERP), 0, "M-5: normX18 just below 1e15 does NOT lock same-block trade");

        // A2: A tiny second liquidation in the SAME block pushes cumulative sum >= 1e15 -> LOCKS same-block trades!
        vm.revertToState(snapAfterBelow);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 0.01e18, 0);

        vm.startPrank(bob);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.openPosition(ETH_PERP, false, 0.5e18, 0, block.timestamp);
        vm.stopPrank();

        // A3: Single liquidation at the exact boundary -> LOCKS same-block trades immediately
        vm.revertToState(snapBoundary);
        uint128 exactThresh = uint128(Calculations.mulDivRoundingUp(preX, 5e14, 1e18));
        assertGe(Calculations.mulDiv(exactThresh, 2e18, preX), 1e15, "normX18 >= 1e15");
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, exactThresh, 0);

        vm.prank(bob);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);

        // --- Part B: Block-0 safety (vm.roll(0)) ---
        vm.revertToState(snapBoundary);
        vm.roll(0);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 0.2e18, 0); // normX18 ~ 4e14 < 1e15
        uint256 snapBlk0 = vm.snapshotState();
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
        assertEq(_absSize(bob, ETH_PERP), 0, "M-5 block-0: dust liq does not lock");

        vm.revertToState(snapBlk0);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 1e18, 0); // cumulative >= 1e15 at block 0
        vm.prank(bob);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
        vm.roll(1);
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
        assertEq(_absSize(bob, ETH_PERP), 0, "M-5 block-0: unlocks at block 1");

        // --- Part C: Zero-fee market ---
        vm.revertToState(snapBoundary);
        bytes32 zeroFeeMkt = keccak256("M5-ZERO-FEE");
        (MockOracle zOracle,) = _deployUsdcMarket(
            zeroFeeMkt, INITIAL_ETH_PRICE, INITIAL_BASE_RESERVE, 0, FUNDING_K, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS
        );
        address zAlice = makeAddr("m5ZAlice");
        address zBob = makeAddr("m5ZBob");
        fundAndDeposit(zAlice, 1_500 * USDC_UNIT);
        vm.prank(zAlice);
        clearingHouse.openPosition(zeroFeeMkt, true, 10e18, 0, block.timestamp);
        fundAndDeposit(zBob, 2_000 * USDC_UNIT);
        vm.prank(zBob);
        clearingHouse.openPosition(zeroFeeMkt, true, 1e18, 0, block.timestamp);
        _topUpMargin(zBob, zeroFeeMkt, 500 * USDC_UNIT);
        zOracle.setPrice(1_920e18);

        vm.roll(200);
        vm.prank(liquidator);
        clearingHouse.liquidate(zAlice, zeroFeeMkt, 0.2e18, 0); // below the 10 bps threshold
        uint256 snapZF = vm.snapshotState();
        // A zero-fee market has no fee to price a sandwich out, so any fill locks the block (#105).
        vm.prank(zBob);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(zeroFeeMkt, 1e18, 0, block.timestamp);
        vm.roll(201);
        vm.prank(zBob);
        clearingHouse.closePosition(zeroFeeMkt, 1e18, 0, block.timestamp);
        assertEq(_absSize(zBob, zeroFeeMkt), 0, "M-5 zero-fee: unlocks next block");
        vm.revertToState(snapZF);
        vm.prank(liquidator);
        clearingHouse.liquidate(zAlice, zeroFeeMkt, 1e18, 0); // cumulative >= 1e15
        vm.prank(zBob);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(zeroFeeMkt, 1e18, 0, block.timestamp);

        // --- Part D: High-reserve market (preX == 1_000_000e18 -> 100e18 fill is 2e14 < 1e15 at 10 bps) ---
        vm.revertToState(snapBoundary);
        bytes32 hiResMkt = keccak256("M5-HI-RES");
        (MockOracle hiOracle,) = _deployUsdcMarket(
            hiResMkt, INITIAL_ETH_PRICE, 1_000_000e18, TRADE_FEE_BPS, FUNDING_K, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS
        );
        address hAlice = makeAddr("m5HAlice");
        address hBob = makeAddr("m5HBob");
        fundAndDeposit(hAlice, 300_000 * USDC_UNIT);
        vm.prank(hAlice);
        clearingHouse.openPosition(hiResMkt, true, 2_000e18, 0, block.timestamp);
        fundAndDeposit(hBob, 2_000 * USDC_UNIT);
        vm.prank(hBob);
        clearingHouse.openPosition(hiResMkt, true, 1e18, 0, block.timestamp);
        _topUpMargin(hBob, hiResMkt, 500 * USDC_UNIT);
        hiOracle.setPrice(1_920e18);

        vm.roll(300);
        // 100 ETH fill on 1,000,000 ETH reserve -> normX18 = 2e14 < 1e15 -> NOT locked
        vm.prank(liquidator);
        clearingHouse.liquidate(hAlice, hiResMkt, 100e18, 0);
        uint256 snapHi = vm.snapshotState();
        vm.prank(hBob);
        clearingHouse.closePosition(hiResMkt, 1e18, 0, block.timestamp);
        assertEq(_absSize(hBob, hiResMkt), 0, "M-5 high-reserve: 100 ETH (2e14 norm) does NOT lock");

        // 1,000 ETH more -> cumulative normX18 ~ 2.2e15 >= 1e15 -> LOCKED
        vm.revertToState(snapHi);
        vm.prank(liquidator);
        clearingHouse.liquidate(hAlice, hiResMkt, 1_000e18, 0);
        vm.prank(hBob);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(hiResMkt, 1e18, 0, block.timestamp);
    }

    // =========================================================================
    // L-8 + L-9: Partial liquidation penalty + margin release with multi-market
    //            vault leaves position properly collateralized (no post-liq
    //            under-collateralization for both capped and uncapped penalties).
    // =========================================================================

    function test_R3_L8_CappedPartialLiquidationPreservesMarginRatioAndRecovers() public {
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 800, 500, 200, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE);

        fundAndDeposit(alice, 3_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 14e18, 0, block.timestamp);
        _topUpMargin(alice, ETH_PERP, type(uint256).max);

        IClearingHouse.PositionView memory p = getPosition(alice);
        uint256 sz = uint256(p.size);
        uint256 index = (sz * p.entryPriceX18 / 1e18 - p.margin) * 1e18 / (sz * 958 / 1000);
        setOraclePrice(index);

        fundAndDeposit(bob, 100_000 * USDC_UNIT);
        _moveToReservePrice(vamm, ETH_PERP, bob, index, 0);
        fundAndDeposit(liquidator, 50_000 * USDC_UNIT);
        vm.roll(vm.getBlockNumber() + 1);

        // Liquidator pushes mark so requesting full 14 ETH produces a band-capped ~7 ETH partial
        _moveToReservePrice(vamm, ETH_PERP, liquidator, index * 9_700 / 10_000, 7e18);
        uint256 ratioBefore = getMarginRatio(alice);

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 14e18, 0);

        uint256 remaining = _absSize(alice, ETH_PERP);
        assertGt(remaining, 6.5e18, "band-capped partial fill");
        assertLt(remaining, 7.5e18, "band-capped partial fill");
        assertGe(getMarginRatio(alice) + 1e13, ratioBefore, "L-8: capped partial preserves pre-liq margin ratio");

        // Index recovers by $24 -> capped remainder is healthy and closes voluntarily without 2nd penalty
        vm.roll(vm.getBlockNumber() + 1);
        setOraclePrice(index + 24e18);
        _moveToReservePrice(vamm, ETH_PERP, bob, index + 24e18, 0);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "L-8: capped remainder recovers cleanly");
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, uint128(remaining), 0, block.timestamp);
        assertEq(_absSize(alice, ETH_PERP), 0, "L-8: alice exited voluntarily");
    }

    function test_R3_L9_UnderbackedPartialLiquidationSingleAndMultiMarketCappedAndUncapped() public {
        // --- Part A: Single-market underbacked small uncapped partial pays keeper & preserves ratio ---
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 1000, 500, 200, 0, 0, 0);
        uint256 snapClean = vm.snapshotState();

        fundAndDeposit(alice, 300 * USDC_UNIT);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        uint256 free = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        if (free > 0) clearingHouse.addMargin(ETH_PERP, free);
        vm.stopPrank();

        oracle.setPrice(1_820e18);
        setQuoteMarginValue(0.8e18); // underbacked (20% haircut)
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP));
        uint256 ratioSingleBefore = getMarginRatio(alice);
        uint256 keeperBefore = vault.balanceOf(liquidator, address(usdc));

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 0.1e18, 0);

        assertGt(
            vault.balanceOf(liquidator, address(usdc)) - keeperBefore,
            0,
            "L-9: small uncapped partial pays keeper on underbacked account"
        );
        assertGe(getMarginRatio(alice), ratioSingleBefore, "L-9: single-market margin ratio preserved");

        // --- Part B: Multi-market underbacked vault (R > position.margin) for BOTH uncapped & capped ---
        vm.revertToState(snapClean);
        (MockOracle btcOracle,) = _deployUsdcMarket(BTC_PERP, INITIAL_ETH_PRICE, INITIAL_BASE_RESERVE, 0, FUNDING_K, 1000, 500, 200);

        address carol = makeAddr("l9Carol");
        fundAndDeposit(carol, 900 * USDC_UNIT);
        vm.startPrank(carol);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(BTC_PERP, true, 1e18, 0, block.timestamp);
        clearingHouse.addMargin(ETH_PERP, 100e18); // ETH margin ~300
        uint256 cFree = vault.balanceOf(carol, address(usdc)) - clearingHouse._totalReservedMargin(carol);
        if (cFree > 0) clearingHouse.addMargin(BTC_PERP, cFree); // BTC margin ~600, R ~900
        vm.stopPrank();

        btcOracle.setPrice(2_300e18); // BTC deeply healthy
        oracle.setPrice(1_820e18);
        setQuoteMarginValue(0.8e18); // vault value ~720 < R ~900 (multi-market underbacked)
        assertTrue(clearingHouse.isLiquidatable(carol, ETH_PERP), "carol ETH liquidatable");
        assertFalse(clearingHouse.isLiquidatable(carol, BTC_PERP), "carol BTC healthy");

        uint256 snapMulti = vm.snapshotState();

        // B1: Uncapped partial on multi-market underbacked vault
        uint256 ratioMultiBefore = clearingHouse.getMarginRatio(carol, ETH_PERP);
        uint256 keeperB1Before = vault.balanceOf(liquidator, address(usdc));
        vm.prank(liquidator);
        clearingHouse.liquidate(carol, ETH_PERP, 0.2e18, 0);
        assertGt(vault.balanceOf(liquidator, address(usdc)), keeperB1Before, "R4-S-15: B1 paid keeper");
        assertGe(
            clearingHouse.getMarginRatio(carol, ETH_PERP) + 1e13,
            ratioMultiBefore,
            "L-9 multi-market uncapped: margin ratio preserved"
        );
        assertFalse(clearingHouse.isLiquidatable(carol, BTC_PERP), "L-9 multi-market uncapped: BTC stays healthy");

        // B2: Band-capped partial on multi-market underbacked vault
        vm.revertToState(snapMulti);
        fundAndDeposit(bob, 100_000 * USDC_UNIT);
        // Push ETH mark near band edge so requesting full 1e18 clamps to ~0.4e18 capped partial
        _moveToReservePrice(vamm, ETH_PERP, bob, 1_820e18 * 9_700 / 10_000, 0.4e18);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 ratioCappedBefore = clearingHouse.getMarginRatio(carol, ETH_PERP);
        uint256 keeperB2Before = vault.balanceOf(liquidator, address(usdc));

        vm.prank(liquidator);
        clearingHouse.liquidate(carol, ETH_PERP, 1e18, 0);
        assertGt(vault.balanceOf(liquidator, address(usdc)), keeperB2Before, "R4-S-15: B2 paid keeper");
        assertGt(_absSize(carol, ETH_PERP), 0, "capped partial left open remainder");
        assertGe(
            clearingHouse.getMarginRatio(carol, ETH_PERP) + 1e13,
            ratioCappedBefore,
            "L-8 + L-9 multi-market capped: margin ratio preserved"
        );
        assertFalse(clearingHouse.isLiquidatable(carol, BTC_PERP), "L-8 + L-9 multi-market capped: BTC stays healthy");
    }

    // =========================================================================
    // L-13 + I-14: Mark-restoring open only bypasses reserve floor when
    //              !_hasRoom; small add that fits above floor does NOT bypass;
    //              flip checks _hasRoom(..., 1, ...) after closing leg before
    //              opening leg.
    // =========================================================================

    function _setupFloorParkedMarket(bytes32 mktId, uint256 minSize)
        internal
        returns (MockOracle mOracle, vAMM mVamm, address charlie, address arb)
    {
        charlie = makeAddr("l13Charlie");
        arb = makeAddr("l13Arb");

        vm.startPrank(admin);
        mOracle = new MockOracle(100e18, 18);
        mOracle.setMarketRegistry(address(marketRegistry));
        mVamm = _deployVamm(mOracle, 100e18, 1_000e18, 100e18);
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: mktId,
                vamm: address(mVamm),
                oracle: address(mOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(mktId, 1000, 500, 200, 0, 0, minSize);
        mVamm.setMinReserves(500e18, 0);
        vm.stopPrank();

        fundAndDeposit(bob, 5_000_000e18);
        fundAndDeposit(charlie, 5_000_000e18);
        fundAndDeposit(arb, 5_000_000e18);
        uint256 nowTs = vm.getBlockTimestamp();

        vm.prank(bob);
        clearingHouse.openPosition(mktId, false, 100e18, 0, nowTs);
        mOracle.setPrice(380e18);
        vm.prank(charlie);
        clearingHouse.openPosition(mktId, true, 590e18, 0, nowTs);
        mOracle.setPrice(400e18);
        fundAndDeposit(alice, 2_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(mktId, true, 10e18, 0, nowTs);
        clearingHouse.withdraw(
            address(usdc), vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice)
        );
        vm.stopPrank();
        (uint256 x,) = mVamm.getReserves();
        assertEq(x, mVamm.minReserveBase(), "parked on base floor");

        mOracle.setPrice(390e18);
        for (uint256 i = 0; i < 120; i++) {
            nowTs += 1 hours;
            vm.warp(nowTs);
            clearingHouse.settleFunding(mktId, alice);
        }
        assertTrue(clearingHouse.isLiquidatable(alice, mktId), "alice liquidatable via funding debt");
        mOracle.setPrice(430e18);
        assertLt(mVamm.getMarkPrice(), 417.1e18, "mark below liquidation band");
    }

    function test_R3_L13_MarkRestoringOpenBypassesOnlyWhenNoRoomAndSmallAddRespectsFloor() public {
        bytes32 mktId = keccak256("L13-FLOOR");
        (, vAMM mVamm, address charlie, address arb) = _setupFloorParkedMarket(mktId, 1e18);
        uint256 nowTs = vm.getBlockTimestamp();
        uint256 floor = mVamm.minReserveBase();

        // Case 1: 2-wei dust close lifts x to floor + 2 (< floor + minSize = floor + 1e18 -> !_hasRoom).
        // Fresh arb's 15e18 mark-restoring open STILL bypasses floor, restores mark, and unblocks liquidation!
        uint256 snap = vm.snapshotState();
        vm.prank(charlie);
        clearingHouse.closePosition(mktId, 2, 0, nowTs);
        (uint256 xAfterDust,) = mVamm.getReserves();
        assertEq(xAfterDust, floor + 2, "2 wei above floor");

        vm.prank(arb);
        clearingHouse.openPosition(mktId, true, 15e18, 0, nowTs);
        assertGe(mVamm.getMarkPrice(), 417.1e18, "L-13: mark restored past floor despite 2-wei dust lift");
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, mktId, 10e18, 0);
        assertLt(_absSize(alice, mktId), 10e18, "L-13: liquidation unblocked");

        // Case 2: Small add (size = 3 wei) when x == floor + 5 fits above floor -> does NOT bypass floor!
        vm.revertToState(snap);
        vm.startPrank(charlie);
        clearingHouse.addMargin(mktId, 100_000e18);
        clearingHouse.closePosition(mktId, 5, 0, nowTs);
        (uint256 x5,) = mVamm.getReserves();
        assertEq(x5, floor + 5, "5 wei above floor");

        clearingHouse.openPosition(mktId, true, 3, 0, nowTs);
        vm.stopPrank();
        (uint256 xAfterSmallAdd,) = mVamm.getReserves();
        assertEq(xAfterSmallAdd, floor + 2, "L-13: small add fitting above floor stayed strictly above floor");

        // Case 3: When room >= minSize (x == floor + 2e18), a 15e18 open is clamped at floor (no bypass!)
        vm.revertToState(snap);
        vm.prank(charlie);
        clearingHouse.closePosition(mktId, 2e18, 0, nowTs);
        (uint256 x2e18,) = mVamm.getReserves();
        assertEq(x2e18, floor + 2e18, "2e18 room above floor >= minSize");

        vm.prank(arb);
        clearingHouse.openPosition(mktId, true, 15e18, 0, nowTs);
        (uint256 xClamped,) = mVamm.getReserves();
        assertEq(xClamped, floor, "L-13: open with >= minSize room clamped at floor without bypassing");
        assertEq(_absSize(arb, mktId), 2e18, "L-13: filled exact room above floor");
    }

    function test_R3_I14_FlipChecksRoomAfterClosingLegBeforeOpeningLeg() public {
        bytes32 mktId = keccak256("I14-FLIP");
        (MockOracle mOracle, vAMM mVamm) = _deployUsdcMarket(mktId, 100e18, 1_000e18, 0, FUNDING_K, 1000, 500, 200);
        vm.prank(admin);
        mVamm.setMinReserves(500e18, 0);

        fundAndDeposit(alice, 200_000e18);
        fundAndDeposit(bob, 5_000_000e18);
        uint256 nowTs = vm.getBlockTimestamp();

        vm.startPrank(alice);
        clearingHouse.openPosition(mktId, false, 10e18, 0, nowTs);
        clearingHouse.addMargin(mktId, 100_000e18);
        vm.stopPrank();
        vm.prank(bob);
        clearingHouse.openPosition(mktId, true, 500e18, 0, nowTs);
        mOracle.setPrice(430e18);

        (uint256 x0,) = mVamm.getReserves();
        assertEq(x0 - mVamm.minReserveBase(), 10e18, "room equals alice's 10e18 short exactly");
        uint256 snap = vm.snapshotState();

        // Case 1: Flip whose closing leg lands EXACTLY on base floor ends cleanly at size == 0 (no revert!)
        vm.prank(alice);
        clearingHouse.openPosition(mktId, true, 15e18, 0, nowTs);
        assertEq(clearingHouse.getPosition(alice, mktId).size, 0, "I-14: flip landing on base floor ends at close");
        (uint256 xEnd,) = mVamm.getReserves();
        assertEq(xEnd, mVamm.minReserveBase(), "landed cleanly on base floor");

        // Case 2: With room > 0 after closing leg (bob closes 2e18 first), flip closes AND opens into available room
        vm.revertToState(snap);
        vm.prank(bob);
        clearingHouse.closePosition(mktId, 2e18, 0, nowTs);
        vm.prank(alice);
        clearingHouse.openPosition(mktId, true, 15e18, 0, nowTs);
        assertEq(clearingHouse.getPosition(alice, mktId).size, 2e18, "I-14: flip opens into remaining 2e18 room");

        // Case 3: Sell-side flip landing on quote floor (minReserveQuote > 0) ends cleanly at size == 0
        bytes32 qMkt = keccak256("I14-QUOTE-FLIP");
        (MockOracle qOracle, vAMM qVamm) = _deployUsdcMarket(qMkt, 100e18, 1_000e18, 0, FUNDING_K, 1000, 500, 200);
        vm.startPrank(alice);
        clearingHouse.openPosition(qMkt, true, 10e18, 0, nowTs);
        clearingHouse.addMargin(qMkt, 1_000e18); // keep Alice healthy after Bob pushes mark down
        vm.stopPrank();
        vm.prank(bob);
        clearingHouse.openPosition(qMkt, false, 600e18, 0, nowTs);
        (uint256 xNow, uint256 yNow) = qVamm.getReserves();
        uint256 yAfterClose = yNow - Calculations.mulDiv(yNow, 10e18, xNow + 10e18);
        vm.store(address(qVamm), bytes32(uint256(9)), bytes32(yAfterClose));
        assertEq(qVamm.minReserveQuote(), yAfterClose);
        qOracle.setPrice(qVamm.getMarkPrice());

        vm.prank(alice);
        clearingHouse.openPosition(qMkt, false, 15e18, 0, nowTs);
        assertEq(clearingHouse.getPosition(alice, qMkt).size, 0, "I-14: sell-side flip landing on quote floor ends at close");
    }

    // =========================================================================
    // L-14 + I-15: MarketRegistry.addMarket accepts exact 5% mark-vs-index
    //              deviation, reverts "Mark off index" at 5.01%, and reverts
    //              when oracle returns 0 or reverts.
    // =========================================================================

    function _tryAddMarketWithPrice(bytes32 mktId, address idxOracle, uint256 vammInitPrice) internal {
        vm.startPrank(admin);
        vAMM v = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (
                            address(clearingHouse),
                            idxOracle,
                            vammInitPrice,
                            INITIAL_BASE_RESERVE,
                            LIQUIDITY_INDEX,
                            VAMM_FEE_BPS,
                            FUNDING_MAX_BPS_PER_HOUR,
                            FUNDING_K
                        )
                    )
                )
            )
        );
        v.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: mktId,
                vamm: address(v),
                oracle: idxOracle,
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        vm.stopPrank();
    }

    function test_R3_L14_I15_AddMarketMarkDeviationBoundsAndOracleLiveness() public {
        // oracle live price is INITIAL_ETH_PRICE = 2_000e18; 5% = 100e18; 5.01% = 100.2e18

        // 1. Exact +5% (2_100e18) -> ACCEPTED
        bytes32 mPlus5 = keccak256("L14-PLUS-5");
        _tryAddMarketWithPrice(mPlus5, address(oracle), 2_100e18);
        assertTrue(marketRegistry.isActive(mPlus5), "L-14: exact +5% accepted");

        // 2. Exact -5% (1_900e18) -> ACCEPTED
        bytes32 mMinus5 = keccak256("L14-MINUS-5");
        _tryAddMarketWithPrice(mMinus5, address(oracle), 1_900e18);
        assertTrue(marketRegistry.isActive(mMinus5), "L-14: exact -5% accepted");

        // 3. +5.01% (2_100.2e18) -> REVERTS "Mark off index"
        vm.startPrank(admin);
        vAMM vPlus501 = _deployVamm(oracle, 2_100.2e18, INITIAL_BASE_RESERVE, FUNDING_K);
        vm.expectRevert(bytes("Mark off index"));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: keccak256("L14-PLUS-501"),
                vamm: address(vPlus501),
                oracle: address(oracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );

        // 4. -5.01% (1_899.8e18) -> REVERTS "Mark off index"
        vAMM vMinus501 = _deployVamm(oracle, 1_899.8e18, INITIAL_BASE_RESERVE, FUNDING_K);
        vm.expectRevert(bytes("Mark off index"));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: keccak256("L14-MINUS-501"),
                vamm: address(vMinus501),
                oracle: address(oracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );

        // 5. I-15: Oracle returning 0 (even when vAMM already names it!) -> REVERTS "Oracle price 0"
        MockOracle zeroOracle = new MockOracle(0, 18);
        zeroOracle.setMarketRegistry(address(marketRegistry));
        vAMM vZero = _deployVamm(zeroOracle, INITIAL_ETH_PRICE, INITIAL_BASE_RESERVE, FUNDING_K);
        vm.expectRevert(bytes("Oracle price 0"));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: keccak256("I15-ZERO"),
                vamm: address(vZero),
                oracle: address(zeroOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );

        // 6. I-15: Oracle reverting on getPrice() -> REVERTS with oracle error
        R3RevertingOracle revOracle = new R3RevertingOracle(address(marketRegistry));
        vAMM vRev = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (
                            address(clearingHouse),
                            address(revOracle),
                            INITIAL_ETH_PRICE,
                            INITIAL_BASE_RESERVE,
                            LIQUIDITY_INDEX,
                            VAMM_FEE_BPS,
                            FUNDING_MAX_BPS_PER_HOUR,
                            FUNDING_K
                        )
                    )
                )
            )
        );
        vRev.setRegistry(address(marketRegistry));
        vm.expectRevert(bytes("oracle down"));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: keccak256("I15-REVERT"),
                vamm: address(vRev),
                oracle: address(revOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        vm.stopPrank();
    }

    // =========================================================================
    // I-38: vAMM.resetReserves reverts when newPriceX18 != currentPrice rounds
    //       to unchanged newMark, without consuming the 1-hour cooldown.
    // =========================================================================

    function test_R3_I38_ResetReservesRevertsOnUnchangedRoundedMarkWithoutConsumingCooldown() public {
        // currentPrice == 2_000e18, totalLongOI == totalShortOI == 0
        uint256 currentPrice = vamm.getMarkPrice();
        assertEq(currentPrice, INITIAL_ETH_PRICE);

        // Move index 5 wei above currentPrice; with shallow newBaseReserve = 1e17,
        // floor(1e17 * (2000e18 + 5) / 1e18) == 200e18 -> newMark == 2000e18 == currentPrice!
        uint256 targetPrice = currentPrice + 5;
        oracle.setPrice(targetPrice);
        vm.warp(vm.getBlockTimestamp() + vamm.RESET_COOLDOWN());
        uint64 tsBefore = vamm.lastResetTimestamp();

        vm.prank(admin);
        vm.expectRevert(bytes("depth cannot hold the price"));
        vamm.resetReserves(targetPrice, 1e17);

        // Cooldown was NOT consumed
        assertEq(vamm.lastResetTimestamp(), tsBefore, "I-38: 1-hour cooldown not consumed on revert");
        assertEq(vamm.getMarkPrice(), currentPrice, "mark unchanged");

        // Immediately in the SAME block (without waiting 1 hour), a deeper reserve that can represent
        // the 5-wei price change succeeds!
        vm.prank(admin);
        vamm.resetReserves(targetPrice, 1_000e18);
        assertEq(vamm.getMarkPrice(), targetPrice, "I-38: valid reset succeeded immediately");
        assertEq(vamm.lastResetTimestamp(), uint64(block.timestamp), "cooldown recorded on valid reset");

        // Control: pure depth reset with newPriceX18 == currentPrice still succeeds after cooldown
        vm.warp(vm.getBlockTimestamp() + vamm.RESET_COOLDOWN());
        vm.prank(admin);
        vamm.resetReserves(targetPrice, 500e18);
        (uint256 baseAfter,) = vamm.getReserves();
        assertEq(baseAfter, 500e18, "I-38 control: pure depth change with unchanged price allowed");
    }
}
