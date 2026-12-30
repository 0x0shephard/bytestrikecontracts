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
import {Calculations} from "../src/Libraries/Calculations.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

// Finding 61, round 30. (1) A capped funding debit is bounded by what the balance keeps as the vault
// values it (two floored steps, superadditive), not by the balance's average rate, so a healthy
// sibling whose margin the balance exactly backs stays backed and cannot be liquidated. (2) One
// public settlement is final and matches the settledMargin view taken before it, with a protocol
// penalty share owed beside a sibling's funding debt.

contract Round30ValuationFloorKeepsSiblingBackedTest is BaseTest {
    bytes32 internal constant MARKET_A = keccak256("ETH-A-HAIRCUT");
    bytes32 internal constant MARKET_B = keccak256("ETH-B-HAIRCUT");

    uint256 internal constant PLAN_IMR_BPS = 1000;
    uint256 internal constant PLAN_MMR_BPS = 500;
    uint256 internal constant PLAN_PENALTY_BPS = 200;

    MockERC20 internal usdcH;
    MockOracle internal oracleA;
    MockOracle internal oracleB;
    vAMM internal vammA;
    vAMM internal vammB;
    InsuranceFund internal fundH;
    FeeRouter internal routerH;
    address internal victim;

    function setUp() public override {
        super.setUp();
        victim = makeAddr("victim");

        vm.startPrank(admin);
        usdcH = new MockERC20("USDCH", "USDCH", 18);
        oracle.setSymbolPrice("USDCH", 0.99e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdcH),
                baseUnit: 1e18,
                haircutBps: 100,
                liqIncentiveBps: 0,
                cap: 1_000_000_000e18,
                accountCap: 1_000_000_000e18,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDCH"
            })
        );

        fundH = new InsuranceFund(address(usdcH), address(clearingHouse));
        routerH = new FeeRouter(address(usdcH), address(fundH), treasury, address(clearingHouse), 5000, 3000);
        fundH.setFeeRouter(address(routerH), true);
        fundH.setAuthorized(address(clearingHouse), true);

        (oracleA, vammA) = _deployMarket(MARKET_A);
        (oracleB, vammB) = _deployMarket(MARKET_B);
        vm.stopPrank();
    }

    function _deployMarket(bytes32 marketId) internal returns (MockOracle mkOracle, vAMM mkVamm) {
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
                quoteToken: address(usdcH),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(routerH),
                insuranceFund: address(fundH)
            })
        );
        clearingHouse.setRiskParams(marketId, PLAN_IMR_BPS, PLAN_MMR_BPS, PLAN_PENALTY_BPS, PENALTY_CAP, 0, 0);
    }

    function _depositH(address who, uint256 amt) internal {
        usdcH.mint(who, amt);
        vm.startPrank(who);
        usdcH.approve(address(vault), amt);
        clearingHouse.deposit(address(usdcH), amt);
        vm.stopPrank();
    }

    function _moveMarkTo(vAMM amm, bytes32 marketId, uint256 target) internal {
        (uint256 x, uint256 y) = amm.getReserves();
        uint256 xTarget = _sqrtBase((x * y / target) * 1e18);
        if (xTarget == x) return;
        vm.prank(bob);
        clearingHouse.openPosition(marketId, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0, block.timestamp);
    }

    /// @dev Margin value of `units` of USDCH (18 decimals, base unit 1e18, 1% haircut): par less the
    ///      haircut, as ClearingHouse values margin (finding 7), whatever the USD price of the token.
    function _marginValue(uint256 units) internal pure returns (uint256) {
        return units * 9_900 / 10_000;
    }

    function test_ValuationFloorKeepsHealthySiblingBacked() public {
        // Victim opens a 1 ETH long on Market A and a 1 ETH long on Market B
        _depositH(victim, 5_000e18);
        vm.startPrank(victim);
        clearingHouse.openPosition(MARKET_A, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 1e18, 0, block.timestamp);
        vm.stopPrank();

        // Target balance = 2 * x where x = 500e18 + 50:
        // V(2x) = floor(floor((1_000e18 + 100) * 99 / 100) * 99 / 100) = 980.1e18 + 98
        // V(x)  = floor(floor((500e18 + 50) * 99 / 100) * 99 / 100)    = 490.05e18 + 48
        // So V(2x) = 2 * V(x) + 2; each position reserves V(x) + 1 = 490.05e18 + 49
        uint256 targetHalf = 500e18 + 50;
        uint256 targetBal = targetHalf * 2;
        uint256 curBal = vault.balanceOf(victim, address(usdcH));
        if (curBal > targetBal) {
            vm.prank(victim);
            clearingHouse.withdraw(address(usdcH), curBal - targetBal);
        } else if (curBal < targetBal) {
            _depositH(victim, targetBal - curBal);
        }
        assertEq(vault.balanceOf(victim, address(usdcH)), targetBal, "unexpected balance");

        uint256 totalVal = vault.getTokenValueX18(address(usdcH), targetBal);
        uint256 halfVal = vault.getTokenValueX18(address(usdcH), targetHalf);
        assertEq(totalVal, halfVal * 2 + 2, "two-floor superadditivity not hit");
        uint256 targetMargin = totalVal / 2;

        // Note: targetMargin (~490.05 USD) < entryB (~2,002 USD), so 1 ETH long B hits exact MMR at P_B > 0
        uint256 mA0 = clearingHouse.getPosition(victim, MARKET_A).margin;
        uint256 mB0 = clearingHouse.getPosition(victim, MARKET_B).margin;
        vm.startPrank(victim);
        clearingHouse.addMargin(MARKET_A, targetMargin - mA0);
        clearingHouse.addMargin(MARKET_B, targetMargin - mB0);
        vm.stopPrank();
        assertEq(clearingHouse._totalReservedMargin(victim), totalVal, "account not exactly fully backed");

        // Find exact Market B index where 1 ETH long B sits at equity == MMR (1 value-wei above liquidation)
        uint256 entryB = clearingHouse.getPosition(victim, MARKET_B).entryPriceX18;
        uint256 targetPB = ((entryB - targetMargin) * 20) / 19;
        // Walk to exact boundary where targetPB is healthy and equity == mmr
        while (true) {
            int256 eq = int256(targetMargin) + int256(targetPB) - int256(entryB);
            uint256 mmr = Calculations.mulDivRoundingUp(targetPB, PLAN_MMR_BPS, clearingHouse.BPS_DENOMINATOR());
            if (eq < int256(mmr)) {
                targetPB += 1;
            } else if (eq > int256(mmr)) {
                targetPB -= 1;
            } else {
                break;
            }
        }
        oracleB.setPrice(targetPB);
        assertFalse(clearingHouse.isLiquidatable(victim, MARKET_B), "sibling B already liquidatable");
        oracleB.setPrice(targetPB - 1);
        assertTrue(clearingHouse.isLiquidatable(victim, MARKET_B), "sibling B not at exact 1-wei MMR boundary");
        oracleB.setPrice(targetPB);

        // Keep Market B's index equal to markB during warp so B accrues zero funding
        uint256 markB = vammB.getMarkPrice();
        oracleB.setPrice(markB);
        clearingHouse.settleFunding(MARKET_B, address(0));

        // Bob opens a 1 ETH short on Market A so settling Bob advances Market A funding
        _depositH(bob, 500_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(MARKET_A, false, 1e18, 0, block.timestamp);

        // Accrue funding on Market A exceeding targetMargin (~490.05 USD)
        oracleA.setPrice(1_000e18);
        clearingHouse.settleFunding(MARKET_A, bob);
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i; i < 65; ++i) {
            t += 1 hours;
            vm.warp(t);
            oracleA.setPrice(1_000e18);
            oracleB.setPrice(markB);
            clearingHouse.settleFunding(MARKET_A, bob);
            clearingHouse.settleFunding(MARKET_B, bob);
        }

        // Restore Market B's index to targetPB at the same timestamp (zero funding accrued on B)
        oracleB.setPrice(targetPB);
        assertEq(vault.lossIndex(address(usdcH)), 1e27, "lossIndex should stay at full RAY");

        // Settle Market A's capped funding: the cap bounds what the balance keeps, measured as margin is
        // valued (at par less the haircut, finding 7), so the units left are still worth sibling B's
        // reserved margin.
        uint256 resBefore = clearingHouse._totalReservedMargin(victim);
        clearingHouse.settleFunding(MARKET_A, victim);

        uint256 balAfter = vault.balanceOf(victim, address(usdcH));
        uint256 valAfter = _marginValue(balAfter);
        uint256 resAfter = clearingHouse._totalReservedMargin(victim);
        assertLe(resAfter, resBefore, "reserved grew");
        assertEq(clearingHouse.getPosition(victim, MARKET_B).margin, targetMargin, "sibling B margin moved");
        assertGe(valAfter, resAfter, "sibling B backing eroded");
        assertGt(clearingHouse.getPosition(victim, MARKET_A).fundingDebt, 0, "A debt not carried");
        // One unit fewer would leave B unbacked: the cap took everything else.
        assertLt(_marginValue(balAfter - 1), resAfter, "cap left payable units");

        // A second settlement in the same block pays nothing more.
        uint256 debtA = clearingHouse.getPosition(victim, MARKET_A).fundingDebt;
        clearingHouse.settleFunding(MARKET_A, victim);
        assertEq(vault.balanceOf(victim, address(usdcH)), balAfter, "second settlement moved the balance");
        assertEq(clearingHouse.getPosition(victim, MARKET_A).fundingDebt, debtA, "second settlement moved A debt");

        // Healthy sibling B stays healthy and cannot be liquidated.
        assertFalse(clearingHouse.isLiquidatable(victim, MARKET_B), "healthy sibling B pushed into liquidation");
        _moveMarkTo(vammB, MARKET_B, targetPB);
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.NotLiquidatable.selector);
        clearingHouse.liquidate(victim, MARKET_B, 1e18, 0);
        assertEq(clearingHouse.getPosition(victim, MARKET_B).size, 1e18, "sibling B closed");
    }
}

contract Round30SettlementFinalityTest is BaseTest {
    bytes32 internal constant MARKET_B = keccak256("ETH-B-PERP");

    MockOracle internal oracleB;
    vAMM internal vammB;
    address internal victim;

    function setUp() public override {
        super.setUp();
        victim = makeAddr("victim");

        vm.startPrank(admin);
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

    function test_SettlementIsFinalWithOwedPenaltyBesideFundingDebt() public {
        // Bob provides counterparty liquidity and mark-moving trades
        fundAndDeposit(bob, 500_000e18);

        // Victim opens a 10 ETH long on ETH_PERP (Market A) and a 50 ETH long on MARKET_B
        fundAndDeposit(victim, 15_000e18);
        vm.startPrank(victim);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 50e18, 0, block.timestamp);
        vm.stopPrank();

        // Withdraw all free collateral so victim holds only reserved margin
        uint256 free0 = getCollateralBalance(victim) - clearingHouse._totalReservedMargin(victim);
        vm.prank(victim);
        clearingHouse.withdraw(address(usdc), free0);

        // Move Market B index down so Market B is liquidatable; perform a partial liquidation that leaves
        // B still liquidatable and creates a nonzero deferred protocol penalty share (liquidationPenaltyOwed)
        oracleB.setPrice(1_850e18);
        vm.prank(bob);
        clearingHouse.openPosition(MARKET_B, false, 60e18, 0, block.timestamp);
        assertTrue(clearingHouse.isLiquidatable(victim, MARKET_B), "B not liquidatable for partial liq");

        vm.prank(liquidator);
        clearingHouse.liquidate(victim, MARKET_B, 10e18, 0);
        uint256 owedB = clearingHouse.liquidationPenaltyOwedUnits(victim, MARKET_B);
        assertGt(owedB, 0, "B has no deferred liquidationPenaltyOwed");
        assertTrue(clearingHouse.isLiquidatable(victim, MARKET_B), "B episode ended during partial liq");

        // Market B's index recovers above entry so B is now healthy while still holding liquidationPenaltyOwed
        oracleB.setPrice(2_100e18);
        assertFalse(clearingHouse.isLiquidatable(victim, MARKET_B), "B did not recover to healthy");

        // Bob takes a small short on ETH_PERP so longs pay large funding on Market A while Market B stays neutral
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);
        uint256 markB = vammB.getMarkPrice();
        oracleB.setPrice(markB);
        clearingHouse.settleFunding(MARKET_B, address(0));

        // Accrue heavy funding on Market A exceeding A's margin + victim's whole balance
        setOraclePrice(1_000e18);
        clearingHouse.settleFunding(ETH_PERP, bob);
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i; i < 200; ++i) {
            t += 1 hours;
            vm.warp(t);
            setOraclePrice(1_000e18);
            oracleB.setPrice(markB);
            clearingHouse.settleFunding(ETH_PERP, bob);
            clearingHouse.settleFunding(MARKET_B, bob);
        }

        // Restore Market B's index to 2,200 (healthy) and move Market A index to 5,000 so A has positive
        // effective margin (making getMarginRatio sensitive to settledMargin's debtLeft)
        oracleB.setPrice(2_200e18);
        setOraclePrice(5_000e18);

        // Settle Market A alone (sameQuoteOnly=true for ETH_PERP does NOT end B's penalty episode)
        // A spends its entire margin and carries fundingDebt exceeding victim's whole balance
        clearingHouse.settleFunding(ETH_PERP, victim);
        uint256 debtA0 = clearingHouse.getPosition(victim, ETH_PERP).fundingDebt;
        assertEq(clearingHouse.getPosition(victim, ETH_PERP).margin, 0, "A margin not spent");
        assertGt(clearingHouse.liquidationPenaltyOwedUnits(victim, MARKET_B), 0, "B owed cleared early");

        // Ensure free collateral equals B's owed protocol penalty share (blocked from A by owedB)
        uint256 reservedB = clearingHouse._totalReservedMargin(victim);
        uint256 curBal = getCollateralBalance(victim);
        uint256 targetBal = reservedB + owedB;
        if (curBal < targetBal) {
            fundAndDeposit(victim, targetBal - curBal);
        }
        uint256 balBefore = getCollateralBalance(victim);
        assertEq(balBefore, targetBal, "free collateral does not equal owedB");
        assertGt(debtA0, balBefore, "A fundingDebt must exceed balance so _capToLossRoom returns 0");

        // Record getMarginRatio(victim, ETH_PERP) before the first settlement (reads settledMargin)
        uint256 ratioBefore = clearingHouse.getMarginRatio(victim, ETH_PERP);
        assertGt(ratioBefore, 0, "margin ratio is zero before settlement");

        (uint256 dA0, int256 mA0) = _sm(ETH_PERP);
        (uint256 dB0, int256 mB0) = _sm(MARKET_B);
        assertEq(dA0, debtA0, "view debt A");

        // A public settlement is final and matches the pre-call view: with A carrying debt the
        // settlement leaves B's owed share in place, so nothing the view replays changes. B is
        // healthy, so its running penalty total is reset: a later liquidation pays a full penalty.
        assertGt(clearingHouse.getPosition(victim, MARKET_B).liquidationPenaltyCharged, 0, "no running total");
        clearingHouse.settleFunding(MARKET_B, victim);
        _assertUnchanged(debtA0, owedB, balBefore, ratioBefore, dA0, mA0, dB0, mB0);
        assertEq(clearingHouse.getPosition(victim, MARKET_B).liquidationPenaltyCharged, 0, "cap not reset");

        // A second identical settlement in the same block changes nothing either.
        clearingHouse.settleFunding(MARKET_B, victim);
        _assertUnchanged(debtA0, owedB, balBefore, ratioBefore, dA0, mA0, dB0, mB0);
        clearingHouse.settleFunding(ETH_PERP, victim);
        _assertUnchanged(debtA0, owedB, balBefore, ratioBefore, dA0, mA0, dB0, mB0);

        // An action that ends B's episode (a top-up) resets its running total but forgives nothing:
        // A's funding debt is in the loss room, so B's share stays owed (A's counterparties are paid
        // ahead of it by A's liquidation), and A's debt is unchanged; a settlement afterwards changes
        // nothing.
        // B's index is lowered (same block, no funding) until B is below its initial margin, so a
        // top-up is allowed, while it stays healthy.
        fundUser(victim, 1e18);
        vm.prank(victim);
        usdc.approve(address(vault), 1e18);
        bool toppedUp;
        for (uint256 px = 2_200e18; px > 1_500e18 && !toppedUp; px -= 5e18) {
            oracleB.setPrice(px);
            if (clearingHouse.isLiquidatable(victim, MARKET_B)) break;
            vm.prank(victim);
            try clearingHouse.depositMargin(MARKET_B, 1e18) {
                toppedUp = true;
            } catch {}
        }
        assertTrue(toppedUp, "no top-up");
        assertEq(clearingHouse.getPosition(victim, MARKET_B).liquidationPenaltyCharged, 0, "B episode did not end");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(victim, MARKET_B), owedB, "B share forgiven");
        uint256 debtA1 = clearingHouse.getPosition(victim, ETH_PERP).fundingDebt;
        assertEq(debtA1, debtA0, "A debt paid from the owed share");
        uint256 bal1 = getCollateralBalance(victim);
        (uint256 dA1, int256 mA1) = _sm(ETH_PERP);
        assertEq(dA1, debtA1, "view debt A after top-up");
        clearingHouse.settleFunding(MARKET_B, victim);
        clearingHouse.settleFunding(ETH_PERP, victim);
        assertEq(clearingHouse.getPosition(victim, ETH_PERP).fundingDebt, debtA1, "settlement after top-up paid more");
        assertEq(getCollateralBalance(victim), bal1, "settlement after top-up moved the balance");
        (uint256 dA2, int256 mA2) = _sm(ETH_PERP);
        assertEq(dA2, dA1, "view debt moved");
        assertEq(mA2, mA1, "view margin moved");
    }

    function _sm(bytes32 mid) internal returns (uint256 d, int256 m) {
        vm.prank(address(clearingHouse));
        bytes memory ret =
            clearingHouse.delegateView(abi.encodeWithSignature("settledMargin(address,bytes32)", victim, mid));
        (d, m) = abi.decode(ret, (uint256, int256));
    }

    function _assertUnchanged(
        uint256 debtA0,
        uint256 owedB,
        uint256 bal0,
        uint256 ratio0,
        uint256 dA0,
        int256 mA0,
        uint256 dB0,
        int256 mB0
    ) internal {
        assertEq(clearingHouse.getPosition(victim, ETH_PERP).fundingDebt, debtA0, "A debt moved");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(victim, MARKET_B), owedB, "B owed moved");
        assertEq(getCollateralBalance(victim), bal0, "balance moved");
        assertEq(clearingHouse.getMarginRatio(victim, ETH_PERP), ratio0, "margin ratio diverged");
        (uint256 dA, int256 mA) = _sm(ETH_PERP);
        (uint256 dB, int256 mB) = _sm(MARKET_B);
        assertEq(dA, dA0, "view debt A");
        assertEq(mA, mA0, "view margin A");
        assertEq(dB, dB0, "view debt B");
        assertEq(mB, mB0, "view margin B");
    }
}
