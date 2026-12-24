// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";
import {Round38Finding61Test} from "./AuditFixesPart2Round38_61.t.sol";

// Finding 10, round 38. (1) A profitable partial liquidation of a position carrying funding debt
// pays the debt before it releases the closed slice's proportional margin, so the closed slice and
// the size that stays open share the debt. (2) removeMargin refuses a position that the settlement
// leaves carrying funding debt, and values the balance without the owed penalty share units.
contract Round38Finding10Test is Test {
    MockERC20 internal usdc;
    MockERC20 internal baseAsset;
    MockOracle internal oracle;
    CollateralVault internal vault;
    MarketRegistry internal registry;
    ClearingHouse internal ch;
    vAMM internal vamm;
    FeeRouter internal feeRouter;
    InsuranceFund internal insuranceFund;

    address internal admin = makeAddr("admin");
    address internal treasury = makeAddr("treasury");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal maker = makeAddr("maker");
    address internal keeper = makeAddr("keeper");

    bytes32 internal constant MARKET = keccak256("MKT-ETH");

    function setUp() public {
        vm.startPrank(admin);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        baseAsset = new MockERC20("Base", "BASE", 18);
        oracle = new MockOracle(100e18, 18);
        oracle.setSymbolPrice("USDC", 1e18);

        vault = new CollateralVault();
        vault.setOracle(address(oracle));
        registry = new MarketRegistry();
        oracle.setMarketRegistry(address(registry));

        ClearingHouseLogic logic = new ClearingHouseLogic();
        ClearingHouse impl = new ClearingHouse(address(logic), address(new ClearingHouseFunding()));
        ch = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(impl),
                    abi.encodeWithSelector(ClearingHouse.initialize.selector, address(vault), address(registry), admin)
                )
            )
        );

        insuranceFund = new InsuranceFund(address(usdc), address(ch));
        feeRouter = new FeeRouter(address(usdc), address(insuranceFund), treasury, address(ch), 5000, 5000);
        insuranceFund.setFeeRouter(address(feeRouter), true);
        vault.setClearinghouse(address(ch));
        registry.setClearingHouse(address(ch));

        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 100,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC"
            })
        );

        vAMM vImpl = new vAMM();
        vamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(vImpl),
                    abi.encodeWithSelector(
                        vAMM.initialize.selector,
                        address(ch),
                        address(oracle),
                        100e18,
                        100_000e18,
                        uint128(1e24),
                        uint16(0),
                        100, // 1%/hr max funding
                        100e18
                    )
                )
            )
        );
        vamm.setRegistry(address(registry));
        registry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: MARKET,
                vamm: address(vamm),
                oracle: address(oracle),
                baseAsset: address(baseAsset),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        ch.setRiskParams(MARKET, 1000, 500, 100, 0, 0, 0);
        ch.setWhitelistedLiquidator(keeper, true);
        vm.stopPrank();

        _deposit(bob, 5_000_000e6);
        _deposit(maker, 50_000_000e6);
    }

    function _deposit(address user, uint256 amt) internal {
        usdc.mint(user, amt);
        vm.startPrank(user);
        usdc.approve(address(vault), amt);
        ch.deposit(address(usdc), amt);
        vm.stopPrank();
    }

    function _moveMark(uint256 targetPriceX18) internal {
        (uint256 x, uint256 y) = vamm.getReserves();
        uint256 xTarget = Calculations.sqrt(Calculations.mulDiv(x, y, targetPriceX18 / 1e18));
        vm.prank(maker);
        if (xTarget > x) {
            ch.openPosition(MARKET, false, uint128(xTarget - x), 0, vm.getBlockTimestamp());
        } else if (x > xTarget) {
            ch.openPosition(MARKET, true, uint128(x - xTarget), 0, vm.getBlockTimestamp());
        }
    }

    function test_ProfitablePartialLiquidationSharesFundingDebt() public {
        uint256 nowTs = vm.getBlockTimestamp();

        // 1. Alice opens a 100 base long at ~100 with exact IMR margin (~1000e18) and 0 free collateral
        _deposit(alice, 1_500e6);
        vm.startPrank(alice);
        ch.openPosition(MARKET, true, 100e18, 0, nowTs);
        uint256 keepUnits = (ch._totalReservedMargin(alice) + 1e12 - 1) / 1e12;
        ch.withdraw(address(usdc), vault.balanceOf(alice, address(usdc)) - keepUnits);
        vm.stopPrank();

        // Bob holds a short so funding accrues
        vm.prank(bob);
        ch.openPosition(MARKET, false, 100e18, 0, nowTs);

        // 2. Price rises to 110 (Alice is in +1000e18 profit), while mark trades at 114 so longs pay 1%/hr funding
        oracle.setPrice(110e18);
        _moveMark(114e18);
        // Top up maker's margin so maker stays healthy across 11 hours of paying funding
        vm.prank(maker);
        ch.addMargin(MARKET, 5_000_000e18);

        // Accrue 11 hours of funding (11% of 11,000 = 1,210e18): drains Alice's 1,000e6 margin and leaves ~210e18 fundingDebt
        for (uint256 i = 0; i < 11; i++) {
            nowTs += 1 hours;
            vm.warp(nowTs);
            ch.settleFunding(MARKET, alice);
        }

        // Return mark to 110 so 50% partial liquidation realizes ~+500e18 profit
        _moveMark(110e18);

        uint256 marginBefore = ch.getPosition(alice, MARKET).margin;
        uint256 debtBefore = ch.getPosition(alice, MARKET).fundingDebt;
        uint256 balBefore = vault.balanceOf(alice, address(usdc));
        console2.log("Before partial liq - margin:", marginBefore);
        console2.log("Before partial liq - fundingDebt:", debtBefore);
        console2.log("Before partial liq - vault balance (6d):", balBefore);

        assertEq(marginBefore, 0, "Funding wiped nominal margin to 0");
        assertGt(debtBefore, 180e18, "Position carries >180e18 fundingDebt");
        assertTrue(ch.isLiquidatable(alice, MARKET), "Position is debt-only liquidatable");

        // 3. Keeper executes a profitable 50% partial liquidation (50 of 100 base)
        //    Realized profit (~500e18) is credited to balance and added to position.margin (~500e18)
        //    BUG: _applyTrade releases 50% (~250e18) BEFORE calling _settleFundingDebt,
        //    so _settleFundingDebt charges 100% of fundingDebt (~210e18) onto the surviving slice's
        //    ~250e18 margin, leaving only ~40e18 reserved margin while leaving ~250e18 unreserved free collateral!
        //    (Had _settleFundingDebt run before marginRelease, the surviving slice would keep ~(500 - 210)/2 = ~145e18!)
        int256 realizedBefore = ch.getPosition(alice, MARKET).realizedPnL;
        vm.prank(keeper);
        ch.liquidate(alice, MARKET, 50e18, 0);

        int256 realizedDelta = ch.getPosition(alice, MARKET).realizedPnL - realizedBefore;
        uint256 marginAfter = ch.getPosition(alice, MARKET).margin;
        uint256 debtAfter = ch.getPosition(alice, MARKET).fundingDebt;
        uint256 balAfter = vault.balanceOf(alice, address(usdc));

        // Expected margin if debt were settled BEFORE releasing proportional 50% slice margin:
        //   (creditValue - debtBefore) / 2
        // Actual margin because marginRelease ran BEFORE _settleFundingDebt:
        //   creditValue / 2 - debtBefore  (lower by debtBefore / 2!)
        uint256 creditX18 = (uint256(realizedDelta) / 1e12) * 1e12; // pnlToQuoteUnits floors to 6d
        uint256 expectedProportionalMargin = (creditX18 - debtBefore) / 2;
        uint256 actualExpectedBugMargin = creditX18 / 2 > debtBefore ? creditX18 / 2 - debtBefore : 0;

        console2.log("Realized profit on 50% partial liq:", uint256(realizedDelta));
        console2.log("Surviving slice margin (ACTUAL, full debt charged to survivor):", marginAfter);
        console2.log("Surviving slice margin (EXPECTED if debt settled before release):", expectedProportionalMargin);
        console2.log("Margin under-retained on surviving slice (debtBefore / 2):", expectedProportionalMargin - marginAfter);
        console2.log("Unreserved free collateral left in vault (18d):", balAfter * 1e12 - marginAfter);

        assertEq(debtAfter, 0, "Funding debt fully paid");
        // The surviving half keeps half of what the profit left after the debt
        assertApproxEqAbs(marginAfter, expectedProportionalMargin, 2e12, "debt not shared with the closed slice");
        assertGt(marginAfter, actualExpectedBugMargin + debtBefore / 4, "surviving slice absorbed the whole debt");
        balAfter;
    }

    function test_RemoveMarginRefusesPositionInFundingDebt() public {
        uint256 nowTs = vm.getBlockTimestamp();
        _deposit(alice, 1_500e6);
        vm.startPrank(alice);
        ch.openPosition(MARKET, true, 10e18, 0, nowTs);
        uint256 free = vault.balanceOf(alice, address(usdc)) * 1e12 - ch._totalReservedMargin(alice);
        ch.addMargin(MARKET, free);
        vm.stopPrank();
        oracle.setPrice(110e18);

        // Every unit of the balance is an owed penalty share unit: no funding debit can be paid.
        uint256 bal = vault.balanceOf(alice, address(usdc));
        bytes32 slot = keccak256(abi.encode(MARKET, keccak256(abi.encode(alice, uint256(27)))));
        vm.store(address(ch), slot, bytes32(bal));
        assertEq(ch.liquidationPenaltyOwedUnits(alice, MARKET), bal, "owed slot");

        vm.prank(admin);
        ch.setHoldingFeeRate(MARKET, 10_000);
        for (uint256 i = 0; i < 10; i++) {
            nowTs += 1 hours;
            vm.warp(nowTs);
            ch.settleFunding(MARKET, address(0));
        }
        ch.settleFunding(MARKET, alice);
        assertGt(ch.getPosition(alice, MARKET).fundingDebt, 0, "debt");
        assertGt(ch.getPosition(alice, MARKET).margin, 1_000e18, "margin kept");
        assertTrue(ch.isLiquidatable(alice, MARKET), "liquidatable");

        vm.prank(alice);
        vm.expectRevert(ClearingHouse.WouldBeLiquidatable.selector);
        ch.removeMargin(MARKET, 1e18);
    }
}

/// @dev (3) A partial liquidation at a loss of a position carrying funding debt pays the debt before
///      it releases the closed slice's share, so the slice bears its share of the debt too. The
///      account owes penalty share units and its balance net of them backs half its reserved margin,
///      so the settlement pays the holding fee once, capped, and leaves debt; the liquidation's trade
///      pays part of it. The keeper asks for the whole position and the fill bound caps the fill at
///      a slice sold just below the entry (a small realized loss), which also exempts the remainder
///      from the margin ratio check.
contract Round38Finding10LossTest is Round38Finding61Test {
    uint256 internal constant HOURS = 105;

    function test_LossPartialLiquidationSharesFundingDebt() public {
        fundAndDeposit(alice, 1_300 * U);
        uint256 t = vm.getBlockTimestamp();
        vm.startPrank(alice);
        clearingHouse.openPosition(M0, true, 5e18, 0, t);
        clearingHouse.openPosition(M1, true, 5e18, 0, t);
        vm.stopPrank();
        idx[1].setPrice(_vamm(1).getMarkPrice());
        {
            uint256 free = vault.balanceOf(alice, address(usdc)) * 1e12 - clearingHouse._totalReservedMargin(alice);
            vm.prank(alice);
            clearingHouse.addMargin(M1, free);
        }
        // No funding (index at the mark); M0 charges a 100%/year holding fee.
        idx[0].setPrice(_vamm(0).getMarkPrice());
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(M0, 10_000);
        uint256 bal = vault.balanceOf(alice, address(usdc));
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        bytes32 slot = keccak256(abi.encode(M1, keccak256(abi.encode(alice, uint256(27)))));
        vm.store(address(clearingHouse), slot, bytes32(bal - reserved / 2 / 1e12));

        for (uint256 h = 0; h < HOURS; h++) {
            t += 1 hours;
            vm.warp(t);
            clearingHouse.settleFunding(M0, address(0));
        }

        // The fill bound (index less the 1% band) sits 0.2% below alice's entry, and bob's short
        // brings the mark to 0.09% above it: the fill stops at the bound, on average below the entry.
        {
            uint256 entry = clearingHouse.getPosition(alice, M0).entryPriceX18;
            idx[0].setPrice(entry * 9_980 / 9_900);
            (uint256 x, uint256 y) = _vamm(0).getReserves();
            uint256 xT = Calculations.sqrt(x * y / (entry * 10_009 / 10_000) * 1e18);
            fundAndDeposit(bob, 100_000 * U);
            vm.prank(bob);
            clearingHouse.openPosition(M0, false, uint128(xT - x), 0, t);
        }

        clearingHouse.settleFunding(M0, alice);
        uint256 debt = _debt(0);
        uint256 before = clearingHouse.getPosition(alice, M0).margin;
        assertGt(debt, 0, "debt left by the settlement");
        assertTrue(clearingHouse.isLiquidatable(alice, M0), "liquidatable");

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, M0, 5e18, 0);
        uint256 left = uint256(clearingHouse.getPosition(alice, M0).size);
        assertTrue(left > 0 && left < 5e18, "partial fill");
        assertLt(clearingHouse.getPosition(alice, M0).realizedPnL, 0, "loss");
        uint256 paid = debt - _debt(0);
        assertGt(paid, 0, "debt paid by the trade");
        uint256 kept = clearingHouse.getPosition(alice, M0).margin;
        uint256 share = before * (5e18 - left) / 5e18;
        console2.log("margin before", before);
        console2.log("slice share  ", share);
        console2.log("debt paid    ", paid);
        console2.log("margin kept  ", kept);
        // The size that stays open keeps its share of what the debt payment left (within 2%: the
        // realized loss leaves the balance below the reserved margin, so the payment uses slightly
        // more margin than its value); before, it kept its share of the margin less the whole payment.
        assertApproxEqRel(kept, (before - share) * (before - paid) / before, 2e16, "slice did not share the debt");
        assertGt(kept + paid, before - share + paid * share / before / 2, "surviving size absorbed the whole payment");
    }
}
