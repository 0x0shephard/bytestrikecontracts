// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

// Finding 61, round 31.
// (1) Mode 0 of settleAccountFunding repeats episode ends and the funding-debt retry until neither
//     changes anything, so a position the retry cures has its episode ended (its owed share
//     collected) before the account withdraws or trades; withdraw also keeps owed shares backed.
// (2) A penalty episode end skips a quote-oracle outage instead of reverting settleFunding or an
//     unrelated withdrawal.
// (3) Credits below the RAY loss index reserve the value of the balance's actual growth.
// (4) A surplus draw on an underbacked account leaves the donor at or above maintenance.

contract Round31Mode0EpisodeFixpointTest is BaseTest {
    bytes32 internal constant MARKET_B = keccak256("ETH-B-PERP");
    uint16 internal constant USDC_HAIRCUT_BPS = 100;
    uint256 internal constant TARGET_DEBT = 0.5e18;

    MockOracle internal oracleB;
    vAMM internal vammB;
    address internal victim;
    address internal arb;

    function setUp() public override {
        super.setUp();
        victim = makeAddr("victim");
        arb = makeAddr("arb");

        vm.startPrank(admin);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = USDC_HAIRCUT_BPS;
        vault.setCollateralParams(address(usdc), cfg);

        oracleB = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(oracleB),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        vammB = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        vammB.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: MARKET_B,
                vamm: address(vammB),
                oracle: address(oracleB),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(
            MARKET_B, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
    }

    function _moveMarkTo(vAMM amm, bytes32 marketId, uint256 target) internal {
        (uint256 x, uint256 y) = amm.getReserves();
        uint256 xTarget = _sqrtBase((x * y / target) * 1e18);
        if (xTarget == x) return;
        vm.prank(arb);
        clearingHouse.openPosition(marketId, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0, block.timestamp);
    }

    function _unitsWorthHaircut(uint256 valueX18) internal pure returns (uint256) {
        return Calculations.mulDivRoundingUp(valueX18, 10_000, 10_000 - USDC_HAIRCUT_BPS);
    }

    /// @dev Tokens the protocol side holds: the fee router's vault balance and wallet, the insurance
    ///      fund and the treasury.
    function _protocolHeld() internal view returns (uint256) {
        return vault.balanceOf(address(feeRouter), address(usdc)) + usdc.balanceOf(address(feeRouter))
            + usdc.balanceOf(address(insuranceFund)) + usdc.balanceOf(treasury);
    }

    function _setupOpenEpisodesAndSmallDebt()
        internal
        returns (uint256 owedA, uint256 owedB, uint256 reservedB, uint256 keepTotal)
    {
        fundAndDeposit(bob, 500_000e18);
        fundAndDeposit(arb, 500_000e18);
        fundAndDeposit(victim, 40_000e18);

        vm.startPrank(victim);
        clearingHouse.openPosition(ETH_PERP, true, 50e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 50e18, 0, block.timestamp);
        vm.stopPrank();

        uint256 keep0 = _unitsWorthHaircut(clearingHouse._totalReservedMargin(victim));
        uint256 bal0 = getCollateralBalance(victim);
        vm.prank(victim);
        clearingHouse.withdraw(address(usdc), bal0 - keep0);

        setOraclePrice(1_850e18);
        oracleB.setPrice(1_850e18);
        vm.startPrank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 60e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, false, 60e18, 0, block.timestamp);
        vm.stopPrank();

        vm.startPrank(liquidator);
        clearingHouse.liquidate(victim, ETH_PERP, 10e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        clearingHouse.liquidate(victim, MARKET_B, 10e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        vm.stopPrank();

        owedA = clearingHouse.liquidationPenaltyOwedUnits(victim, ETH_PERP);
        owedB = clearingHouse.liquidationPenaltyOwedUnits(victim, MARKET_B);
        assertGt(owedA, 100e18, "A has no owed penalty");
        assertGt(owedB, 100e18, "B has no owed penalty");

        uint256 markB = vammB.getMarkPrice();
        setOraclePrice(1_000e18);
        oracleB.setPrice(markB);
        clearingHouse.settleFunding(ETH_PERP, bob);
        clearingHouse.settleFunding(MARKET_B, bob);

        uint256 t = vm.getBlockTimestamp();
        for (uint256 i; i < 40; ++i) {
            t += 1 hours;
            vm.warp(t);
            setOraclePrice(1_000e18);
            oracleB.setPrice(markB);
            clearingHouse.settleFunding(ETH_PERP, bob);
            clearingHouse.settleFunding(MARKET_B, bob);
        }

        setOraclePrice(2_600e18);
        oracleB.setPrice(2_400e18);
        _moveMarkTo(vamm, ETH_PERP, 2_600e18);

        clearingHouse.settleFunding(ETH_PERP, victim);
        uint256 debtA0 = clearingHouse.getPosition(victim, ETH_PERP).fundingDebt;
        assertGt(debtA0, TARGET_DEBT, "A fundingDebt too small");

        reservedB = clearingHouse._totalReservedMargin(victim);
        // The owed shares are held as token units, kept out of the balance before it is valued.
        keepTotal = owedA + owedB + _unitsWorthHaircut(reservedB);
        uint256 needBal = keepTotal + (debtA0 - TARGET_DEBT);
        fundAndDeposit(victim, needBal - getCollateralBalance(victim));

        clearingHouse.settleFunding(ETH_PERP, victim);
        assertEq(clearingHouse.getPosition(victim, ETH_PERP).fundingDebt, TARGET_DEBT, "A debt not calibrated");
        assertEq(getCollateralBalance(victim), keepTotal, "balance not calibrated");
        assertTrue(clearingHouse.isLiquidatable(victim, ETH_PERP), "A not liquidatable");
        assertFalse(clearingHouse.isLiquidatable(victim, MARKET_B), "B not healthy");

        // Collecting B's share frees none of A's debt's backing: the victim deposits what pays the
        // debt and leaves a little free collateral, without a settlement. A's debt is cured by the
        // next settlement, whose episode ends then collect both owed shares.
        fundUser(victim, _unitsWorthHaircut(TARGET_DEBT) + 2e18);
        vm.startPrank(victim);
        usdc.approve(address(vault), type(uint256).max);
        clearingHouse.deposit(address(usdc), _unitsWorthHaircut(TARGET_DEBT) + 2e18);
        vm.stopPrank();
    }

    /// The withdrawal that took the collateral backing A's owed share now reverts; a withdrawal of
    /// the collateral that is really free first collects that share, as A's episode ends once the
    /// retry has cured its debt.
    function test_Mode0RetryCuredEpisodeIsCollectedBeforeWithdraw() public {
        (uint256 owedA, uint256 owedB, uint256 reservedB, uint256 keepTotal) = _setupOpenEpisodesAndSmallDebt();

        uint256 entryB = clearingHouse.getPosition(victim, MARKET_B).entryPriceX18;
        uint256 lo = 1e18;
        uint256 hi = entryB;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            oracleB.setPrice(mid);
            if (clearingHouse.isLiquidatable(victim, MARKET_B)) lo = mid + 1;
            else hi = mid;
        }
        oracleB.setPrice(lo);

        // A's owed units: more than the free collateral the deposit left beside the debt.
        uint256 withdrawAmt = keepTotal - owedB - _unitsWorthHaircut(reservedB);
        assertEq(withdrawAmt, owedA, "setup: withdrawal covers owedA");
        assertGt(withdrawAmt, 2e18, "setup: withdrawal above the free collateral");
        vm.prank(victim);
        vm.expectRevert();
        clearingHouse.withdraw(address(usdc), withdrawAmt);

        uint256 protocolBefore = _protocolHeld();
        vm.prank(victim);
        clearingHouse.withdraw(address(usdc), 1e18);

        IClearingHouse.PositionView memory a = clearingHouse.getPosition(victim, ETH_PERP);
        assertEq(a.fundingDebt, 0, "A debt not paid");
        assertFalse(clearingHouse.isLiquidatable(victim, ETH_PERP), "A not healthy");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(victim, ETH_PERP), 0, "A episode left open");
        assertEq(a.liquidationPenaltyCharged, 0, "A charged not reset");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(victim, MARKET_B), 0, "B episode left open");
        // Both owed shares were collected (one unit per 1e18 of value at a $1 quote price).
        assertGe(_protocolHeld() - protocolBefore, owedA + owedB, "owed shares not collected");
        assertFalse(clearingHouse.isLiquidatable(victim, MARKET_B), "B pushed into liquidation");
    }

    /// Closing A through an opposite-side openPosition no longer leaves its owed share on the closed
    /// position: the share is collected before the trade.
    function test_Mode0OpenPositionCloseCollectsOwedShare() public {
        (uint256 owedA, uint256 owedB,,) = _setupOpenEpisodesAndSmallDebt();
        uint256 sizeA = uint256(clearingHouse.getPosition(victim, ETH_PERP).size);
        uint256 protocolBefore = _protocolHeld();

        vm.prank(victim);
        clearingHouse.openPosition(ETH_PERP, false, uint128(sizeA), 0, block.timestamp);

        assertEq(clearingHouse.getPosition(victim, ETH_PERP).size, 0, "A not closed");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(victim, ETH_PERP), 0, "owedA stranded");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(victim, MARKET_B), 0, "owedB not cleared");
        assertGe(_protocolHeld() - protocolBefore, owedA + owedB, "owed shares not collected");
    }
}

contract Round31EpisodeEndSkipsQuoteOutageTest is BaseTest {
    bytes4 internal constant PRICE_IS_STALE = bytes4(keccak256("PriceIsStale()"));

    MockERC20 internal usdt;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        usdt = new MockERC20("Tether USD", "USDT", 18);
        oracle.setSymbolPrice("USDT", 1e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdt),
                baseUnit: 1e18,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDT"
            })
        );
        vm.stopPrank();
    }

    function _moveMarkTo(uint256 target) internal {
        (uint256 x, uint256 y) = vamm.getReserves();
        uint256 xTarget = _sqrtBase((x * y / target) * 1e18);
        if (xTarget == x) return;
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0, block.timestamp);
    }

    function _setup() internal {
        fundAndDeposit(bob, 1_000_000e18);
        fundAndDeposit(alice, 12_000e18);
        usdt.mint(alice, 1_000e18);
        vm.startPrank(alice);
        usdt.approve(address(vault), 1_000e18);
        clearingHouse.deposit(address(usdt), 1_000e18);
        clearingHouse.openPosition(ETH_PERP, true, 50e18, 0, block.timestamp);
        vm.stopPrank();
        uint256 freeUsdc = getCollateralBalance(alice) - clearingHouse._totalReservedMargin(alice);
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), freeUsdc);

        setOraclePrice(1_000e18);
        _moveMarkTo(1_000e18);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 20e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(getCollateralBalance(alice), 0, "USDC balance not emptied");
        assertGt(getPosition(alice).size, 0, "position fully closed");
        assertGt(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "no deferred penalty owed");
        assertGt(getPosition(alice).liquidationPenaltyCharged, 0, "no penalty charged");

        setOraclePrice(2_500e18);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "position not healthy after rally");
    }

    function test_SettleFundingAndOtherTokenWithdrawSkipQuoteOutage() public {
        _setup();
        uint256 owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);

        vm.mockCallRevert(
            address(oracle), abi.encodeWithSignature("getPrice(string)", "USDC"), abi.encodeWithSelector(PRICE_IS_STALE)
        );
        clearingHouse.settleFunding(ETH_PERP, alice);
        // The running total resets, the owed share waits for the price.
        assertEq(getPosition(alice).liquidationPenaltyCharged, 0, "charged not reset");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "owed share changed during outage");

        vm.prank(alice);
        clearingHouse.withdraw(address(usdt), 500e18);
        assertEq(usdt.balanceOf(alice), 500e18, "USDT withdrawal failed during USDC outage");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "owed share changed during outage");
    }

    /// An oracle that returns 0 is skipped as well (no division by zero).
    function test_ZeroQuotePriceIsSkipped() public {
        _setup();
        uint256 owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        vm.mockCall(address(oracle), abi.encodeWithSignature("getPrice(string)", "USDC"), abi.encode(uint256(0)));
        clearingHouse.settleFunding(ETH_PERP, alice);
        vm.prank(alice);
        clearingHouse.withdraw(address(usdt), 500e18);
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "owed share changed during outage");
    }

    /// Once the price is back the next action ends the episode (its running total resets). The empty
    /// USDC balance pays nothing of the share, which the open position keeps owed: an episode end that
    /// leaves the position open never forgives.
    function test_EpisodeEndsAfterRecovery() public {
        _setup();
        vm.mockCallRevert(
            address(oracle), abi.encodeWithSignature("getPrice(string)", "USDC"), abi.encodeWithSelector(PRICE_IS_STALE)
        );
        vm.prank(alice);
        clearingHouse.withdraw(address(usdt), 500e18);
        vm.clearMockedCalls();
        uint256 owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        vm.prank(alice);
        clearingHouse.withdraw(address(usdt), 1e18);
        assertEq(getPosition(alice).liquidationPenaltyCharged, 0, "episode not ended after recovery");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "owed share forgiven");
    }
}

contract Round31SubRayCreditKeepsSiblingBackedTest is BaseTest {
    bytes32 internal constant MARKET_A = keccak256("ETH-A-USDC6");
    bytes32 internal constant MARKET_B = keccak256("ETH-B-USDC6");

    uint256 internal constant PLAN_IMR_BPS = 1000;
    uint256 internal constant PLAN_MMR_BPS = 500;
    uint256 internal constant PLAN_PENALTY_BPS = 200;
    uint256 internal constant RAY = 1e27;

    MockERC20 internal usdc6;
    MockOracle internal oracleA;
    MockOracle internal oracleB;
    vAMM internal vammA;
    vAMM internal vammB;
    InsuranceFund internal fund6;
    FeeRouter internal router6;
    address internal victim;
    address internal whale;

    function setUp() public override {
        super.setUp();
        victim = makeAddr("victim");
        whale = makeAddr("whale");

        vm.startPrank(admin);
        usdc6 = new MockERC20("USD Coin 6", "USDC6", 6);
        oracle.setSymbolPrice("USDC6", 1e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc6),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: uint16(PLAN_PENALTY_BPS),
                cap: type(uint128).max,
                accountCap: type(uint128).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC6"
            })
        );
        fund6 = new InsuranceFund(address(usdc6), address(clearingHouse));
        router6 = new FeeRouter(address(usdc6), address(fund6), treasury, address(clearingHouse), 5000, 3000);
        fund6.setFeeRouter(address(router6), true);
        fund6.setAuthorized(address(clearingHouse), true);
        (oracleA, vammA) = _deployMarket6(MARKET_A);
        (oracleB, vammB) = _deployMarket6(MARKET_B);
        vm.stopPrank();
    }

    function _deployMarket6(bytes32 marketId) internal returns (MockOracle mkOracle, vAMM mkVamm) {
        mkOracle = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(mkOracle),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        mkVamm = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        mkVamm.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: marketId,
                vamm: address(mkVamm),
                oracle: address(mkOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc6),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(router6),
                insuranceFund: address(fund6)
            })
        );
        clearingHouse.setRiskParams(marketId, PLAN_IMR_BPS, PLAN_MMR_BPS, PLAN_PENALTY_BPS, PENALTY_CAP, 0, 0);
    }

    function _deposit6(address who, uint256 amt) internal {
        usdc6.mint(who, amt);
        vm.startPrank(who);
        usdc6.approve(address(vault), amt);
        clearingHouse.deposit(address(usdc6), amt);
        vm.stopPrank();
    }

    function _triggerProductionSocialization() internal returns (uint256 idx) {
        address bankrupt = makeAddr("bankrupt");
        _deposit6(bankrupt, 3_800e6);
        _deposit6(whale, 30_000e6);
        vm.prank(bankrupt);
        clearingHouse.openPosition(MARKET_A, true, 15e18, 0, block.timestamp);
        oracleA.setPrice(1_540e18);
        vm.prank(whale);
        clearingHouse.openPosition(MARKET_A, false, 150e18, 0, block.timestamp);
        vm.prank(liquidator);
        clearingHouse.liquidate(bankrupt, MARKET_A, 15e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        idx = vault.lossIndex(address(usdc6));
        assertLt(idx, RAY, "lossIndex not below RAY after socialization");
    }

    function _findExactMmrPriceB(uint256 marginB, uint256 entryB) internal pure returns (uint256 targetPB) {
        targetPB = ((entryB - marginB) * 20) / 19;
        for (uint256 i; i < 64; ++i) {
            int256 eq = int256(marginB) + int256(targetPB) - int256(entryB);
            uint256 mmr = Calculations.mulDivRoundingUp(targetPB, PLAN_MMR_BPS, 10_000);
            if (eq < int256(mmr)) targetPB += 1;
            else if (eq > int256(mmr)) targetPB -= 1;
            else break;
        }
        if (
            int256(marginB) + int256(targetPB - 1) - int256(entryB)
                == int256(Calculations.mulDivRoundingUp(targetPB - 1, PLAN_MMR_BPS, 10_000))
        ) targetPB -= 1;
    }

    function _alignShareRemainder(uint256 idx) internal returns (uint256 r0) {
        for (uint256 i; i < 32; ++i) {
            r0 = mulmod(vault.sharesOf(victim, address(usdc6)), idx, RAY);
            if (r0 < idx / 2) return r0;
            _deposit6(victim, 1);
        }
        revert("failed to align share remainder");
    }

    function _assertBacked() internal view {
        uint256 val = vault.getTokenValueX18(address(usdc6), vault.balanceOf(victim, address(usdc6)));
        assertLe(clearingHouse._totalReservedMargin(victim), val, "reserved margin exceeds balance value");
    }

    function test_SubRayFundingCreditKeepsSiblingBacked() public {
        uint256 idx = _triggerProductionSocialization();
        oracleA.setPrice(1_600e18);
        clearingHouse.settleFunding(MARKET_A, whale);
        clearingHouse.settleFunding(MARKET_B, address(0));

        _deposit6(victim, 1_000e6);
        vm.startPrank(victim);
        clearingHouse.openPosition(MARKET_A, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 1e18, 0, block.timestamp);
        vm.stopPrank();

        uint256 r0 = _alignShareRemainder(idx);
        uint256 bal0 = vault.balanceOf(victim, address(usdc6));
        uint256 val0 = vault.getTokenValueX18(address(usdc6), bal0);
        uint256 res0 = clearingHouse._totalReservedMargin(victim);
        vm.prank(victim);
        clearingHouse.addMargin(MARKET_A, val0 - res0);
        assertEq(clearingHouse._totalReservedMargin(victim), val0, "account not exactly backed");

        IClearingHouse.PositionView memory posB = clearingHouse.getPosition(victim, MARKET_B);
        uint256 targetPB = _findExactMmrPriceB(posB.margin, posB.entryPriceX18);
        oracleB.setPrice(targetPB - 1);
        assertTrue(clearingHouse.isLiquidatable(victim, MARKET_B), "sibling B not at exact MMR boundary");

        uint256 markB = vammB.getMarkPrice();
        oracleB.setPrice(markB);
        clearingHouse.settleFunding(MARKET_B, address(0));

        uint256 t = vm.getBlockTimestamp();
        uint256 credit;
        uint256 lastRecvA = clearingHouse.getPosition(victim, MARKET_A).lastFundingReceiveIndex;
        for (uint256 step; step < 64; ++step) {
            t += step == 0 ? 100 : 1;
            vm.warp(t);
            clearingHouse.settleFunding(MARKET_A, whale);
            clearingHouse.settleFunding(MARKET_B, address(0));
            uint256 dueX18 = vammA.currentCumulativeLongReceivePerUnitX18() - lastRecvA;
            uint256 pot = clearingHouse.fundingPot(MARKET_A);
            credit = Calculations.mulDiv(dueX18, 1e6, 1e18);
            if (credit > pot) credit = pot;
            if (credit > 0 && mulmod(credit, RAY, idx) > r0) break;
        }
        assertGt(mulmod(credit, RAY, idx), r0, "credit rounding condition not met");

        oracleB.setPrice(targetPB);
        // The view replays the credit at the balance's growth: B stays healthy.
        assertFalse(clearingHouse.isLiquidatable(victim, MARKET_B), "view projects sibling B liquidation");

        clearingHouse.settleFunding(MARKET_A, victim);
        assertEq(vault.balanceOf(victim, address(usdc6)), bal0 + credit - 1, "sub-RAY credit rounding not hit");
        _assertBacked();
        assertFalse(clearingHouse.isLiquidatable(victim, MARKET_B), "healthy sibling B liquidatable after credit");

        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.NotLiquidatable.selector);
        clearingHouse.liquidate(victim, MARKET_B, 1e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function test_SubRayDepositMarginKeepsSiblingBacked() public {
        uint256 idx = _triggerProductionSocialization();
        oracleA.setPrice(1_600e18);
        _deposit6(victim, 500e6);
        vm.startPrank(victim);
        clearingHouse.openPosition(MARKET_A, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 1e18, 0, block.timestamp);
        vm.stopPrank();

        uint256 r0 = _alignShareRemainder(idx);
        uint256 bal0 = vault.balanceOf(victim, address(usdc6));
        uint256 val0 = vault.getTokenValueX18(address(usdc6), bal0);
        uint256 res0 = clearingHouse._totalReservedMargin(victim);
        vm.prank(victim);
        clearingHouse.addMargin(MARKET_B, val0 - res0);

        oracleA.setPrice(1_450e18);
        IClearingHouse.PositionView memory posB = clearingHouse.getPosition(victim, MARKET_B);
        oracleB.setPrice(_findExactMmrPriceB(posB.margin, posB.entryPriceX18));
        assertFalse(clearingHouse.isLiquidatable(victim, MARKET_B), "sibling B liquidatable before top-up");

        uint256 topUpUnits = 10e6;
        for (uint256 i; i < 64; ++i) {
            if (mulmod(topUpUnits, RAY, idx) > r0) break;
            topUpUnits += 1;
        }
        usdc6.mint(victim, topUpUnits);
        vm.startPrank(victim);
        usdc6.approve(address(vault), topUpUnits);
        uint256 marginA = clearingHouse.getPosition(victim, MARKET_A).margin;
        clearingHouse.depositMargin(MARKET_A, topUpUnits);
        vm.stopPrank();

        assertEq(vault.balanceOf(victim, address(usdc6)), bal0 + topUpUnits - 1, "sub-RAY rounding not hit");
        // The margin added is the value of the balance's growth (topUpUnits - 1 units).
        assertEq(clearingHouse.getPosition(victim, MARKET_A).margin - marginA, (topUpUnits - 1) * 1e12, "margin added");
        _assertBacked();
        assertFalse(clearingHouse.isLiquidatable(victim, MARKET_B), "healthy sibling B liquidatable after top-up");

        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.NotLiquidatable.selector);
        clearingHouse.liquidate(victim, MARKET_B, 1e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
    }
}

contract Round31UnderbackedSurplusDrawKeepsDonorHealthyTest is BaseTest {
    bytes32 internal constant MARKET_B = keccak256("ETH-B-DONOR");
    bytes32 internal constant MARKET_C = keccak256("ETH-C-SIBLING");

    MockOracle internal oracleB;
    MockOracle internal oracleC;
    address internal victim;

    function setUp() public override {
        super.setUp();
        victim = makeAddr("victim");
        vm.startPrank(admin);
        oracleB = _deployMarket(MARKET_B);
        oracleC = _deployMarket(MARKET_C);
        vm.stopPrank();
    }

    function _deployMarket(bytes32 marketId) internal returns (MockOracle mkOracle) {
        mkOracle = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(mkOracle),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        vAMM mkVamm = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        mkVamm.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: marketId,
                vamm: address(mkVamm),
                oracle: address(mkOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(
            marketId, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
    }

    /// Index price for MARKET_B where the old rounding (take rounded up on the whole surplus) left
    /// donor B one value-wei below maintenance after ETH_PERP's liquidation.
    function _findDonorPrice(uint256 mB, uint256 mC, uint256 entryB, uint256 backedBPre, uint256 V1)
        internal
        pure
        returns (uint256 pB)
    {
        uint256 R1 = mB + mC;
        uint256 backedBPostA = Calculations.mulDiv(mB, V1, R1);
        pB = ((entryB - backedBPre + 1e18) * 10_000) / (10_000 - MMR_BPS);
        for (uint256 i; i < 128; ++i) {
            int256 uPnL = int256(pB) - int256(entryB);
            uint256 mmB = Calculations.mulDivRoundingUp(pB, MMR_BPS, 10_000);
            int256 eq1 = int256(backedBPostA) + uPnL;
            if (int256(backedBPre) + uPnL < int256(mmB) || eq1 <= int256(mmB)) {
                pB += 1;
                continue;
            }
            uint256 x1 = uint256(eq1 - int256(mmB));
            uint256 take1 = Calculations.mulDivRoundingUp(x1, R1, V1);
            uint256 R1After = R1 - take1;
            uint256 backedB1 = Calculations.mulDiv(mB - take1, V1, R1After);
            int256 eq2 = int256(backedB1) + uPnL;
            if (eq2 <= int256(mmB)) {
                pB += 1;
                continue;
            }
            uint256 x2 = uint256(eq2 - int256(mmB));
            uint256 take2 = Calculations.mulDivRoundingUp(x2, R1After, V1);
            if (int256(Calculations.mulDiv(mB - take1 - take2, V1 - x2, R1After - take2)) + uPnL < int256(mmB)) {
                return pB;
            }
            pB += 1;
        }
        revert("failed to find donor rounding price");
    }

    function test_UnderbackedSurplusDrawKeepsDonorAtMaintenance() public {
        fundAndDeposit(victim, 1_000e18);
        vm.startPrank(victim);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_C, true, 5e18, 0, block.timestamp);
        vm.stopPrank();

        uint256 free0 = getCollateralBalance(victim) - clearingHouse._totalReservedMargin(victim);
        vm.prank(victim);
        clearingHouse.withdraw(address(usdc), free0);
        uint256 bal0 = getCollateralBalance(victim);

        oracle.setSymbolPrice("USDC", 0.6e18);
        uint256 V0 = vault.getTokenValueX18(address(usdc), bal0);
        oracleC.setPrice(8_000e18);
        IClearingHouse.PositionView memory posC = clearingHouse.getPosition(victim, MARKET_C);
        setOraclePrice(1_850e18);
        assertTrue(clearingHouse.isLiquidatable(victim, ETH_PERP), "ETH_PERP not liquidatable");

        (uint256 X, uint256 Y) = vamm.getReserves();
        uint256 quoteOut = (Y * 1e18 * 10_000) / (X * 10_000 + 1e18 * 10_000);
        int256 realizedA = (int256(quoteOut) - int256(clearingHouse.getPosition(victim, ETH_PERP).entryPriceX18)) - 3;
        uint256 V1 = vault.getTokenValueX18(address(usdc), bal0 - uint256(-realizedA));

        IClearingHouse.PositionView memory posB = clearingHouse.getPosition(victim, MARKET_B);
        uint256 backedBPre = Calculations.mulDiv(posB.margin, V0, bal0);
        oracleB.setPrice(_findDonorPrice(posB.margin, posC.margin, posB.entryPriceX18, backedBPre, V1));
        assertFalse(clearingHouse.isLiquidatable(victim, MARKET_B), "donor B liquidatable before");
        assertFalse(clearingHouse.isLiquidatable(victim, MARKET_C), "sibling C liquidatable before");

        vm.prank(liquidator);
        clearingHouse.liquidate(victim, ETH_PERP, 1e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(clearingHouse.getPosition(victim, ETH_PERP).size, 0, "ETH_PERP not closed");

        assertFalse(clearingHouse.isLiquidatable(victim, MARKET_B), "healthy donor B pushed into liquidation");
        assertFalse(clearingHouse.isLiquidatable(victim, MARKET_C), "sibling C liquidatable");
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.NotLiquidatable.selector);
        clearingHouse.liquidate(victim, MARKET_B, 1e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
    }
}
