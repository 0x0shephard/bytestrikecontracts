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
import {ClearingHouseLiquidation} from "../src/ClearingHouseLiquidation.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";

/// @dev On an 18-decimal below-par haircutted quote token (lossIndex == 1e27) a single surplus draw
///      in ClearingHouseLiquidation._collectQuote can release a value-wei less than asked, because
///      the valuation floors twice (price, haircut). The draw is repeated until the reserved margin
///      reaches its target, so a voluntary full close beside a sibling with ample surplus collects
///      its owed share in full instead of reverting PenaltyShareNotCovered.
contract Round38Finding4Test is Test {
    MockERC20 internal quote;
    MockERC20 internal baseAsset;
    MockOracle internal oracleA;
    MockOracle internal oracleB;
    CollateralVault internal vault;
    MarketRegistry internal registry;
    ClearingHouse internal ch;
    vAMM internal vammA;
    vAMM internal vammB;
    FeeRouter internal feeRouter;
    InsuranceFund internal insuranceFund;

    address internal admin = makeAddr("admin");
    address internal treasury = makeAddr("treasury");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal keeper = makeAddr("keeper");

    bytes32 internal constant MARKET_A = keccak256("MKT-A");
    bytes32 internal constant MARKET_B = keccak256("MKT-B");

    uint256 internal constant QUOTE_PX_INIT = 7e17; // $0.70 (below par)
    uint256 internal constant QUOTE_PX = 695e15; // $0.695 (below par after tiny dip)
    uint256 internal constant HAIRCUT_BPS = 3333; // 33.33% haircut
    uint256 internal constant BPS = 10_000;

    function setUp() public {
        vm.startPrank(admin);
        quote = new MockERC20("BelowPar", "BPAR", 18);
        baseAsset = new MockERC20("Base", "BASE", 18);
        oracleA = new MockOracle(100e18, 18);
        oracleB = new MockOracle(100e18, 18);
        oracleA.setSymbolPrice("BPAR", QUOTE_PX_INIT);

        vault = new CollateralVault();
        vault.setOracle(address(oracleA));
        registry = new MarketRegistry();
        oracleA.setMarketRegistry(address(registry));
        oracleB.setMarketRegistry(address(registry));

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

        insuranceFund = new InsuranceFund(address(quote), address(ch));
        feeRouter = new FeeRouter(address(quote), address(insuranceFund), treasury, address(ch), 5000, 5000);
        insuranceFund.setFeeRouter(address(feeRouter), true);
        vault.setClearinghouse(address(ch));
        registry.setClearingHouse(address(ch));

        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(quote),
                baseUnit: 1e18,
                haircutBps: uint16(HAIRCUT_BPS),
                liqIncentiveBps: 200,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "BPAR"
            })
        );

        // Market A: small position that will be voluntarily full-closed
        vammA = _addMarket(MARKET_A, oracleA, 1000, 500, 200, 1000e18);
        // Market B: high MMR / low penalty floor so after partial liq and recovery it holds huge surplus margin
        vammB = _addMarket(MARKET_B, oracleB, 3000, 2000, 200, 500e18);

        ch.setWhitelistedLiquidator(keeper, true);
        vm.stopPrank();

        _deposit(bob, 50_000_000e18);
    }

    function _addMarket(
        bytes32 id,
        MockOracle idxOracle,
        uint256 imrBps,
        uint256 mmrBps,
        uint256 liqPenaltyBps,
        uint256 penaltyCap
    ) internal returns (vAMM v) {
        vAMM vImpl = new vAMM();
        v = vAMM(
            address(
                new ERC1967Proxy(
                    address(vImpl),
                    abi.encodeWithSelector(
                        vAMM.initialize.selector,
                        address(ch),
                        address(idxOracle),
                        100e18,
                        100_000e18,
                        uint128(1e24),
                        uint16(0),
                        100,
                        1e18
                    )
                )
            )
        );
        v.setRegistry(address(registry));
        registry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: id,
                vamm: address(v),
                oracle: address(idxOracle),
                baseAsset: address(baseAsset),
                quoteToken: address(quote),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        ch.setRiskParams(id, imrBps, mmrBps, liqPenaltyBps, penaltyCap, 0, 0);
    }

    function _deposit(address user, uint256 amt) internal {
        quote.mint(user, amt);
        vm.startPrank(user);
        quote.approve(address(vault), amt);
        ch.deposit(address(quote), amt);
        vm.stopPrank();
    }

    function _moveMark(bytes32 id, vAMM v, uint256 targetPriceX18) internal {
        (uint256 x, uint256 y) = v.getReserves();
        uint256 xTarget = Calculations.sqrt(Calculations.mulDiv(x, y, targetPriceX18 / 1e18));
        vm.prank(bob);
        if (xTarget > x) {
            ch.openPosition(id, false, uint128(xTarget - x), 0, vm.getBlockTimestamp());
        } else if (x > xTarget) {
            ch.openPosition(id, true, uint128(x - xTarget), 0, vm.getBlockTimestamp());
        }
    }

    function _parValue(uint256 amt) internal pure returns (uint256) {
        uint256 v = Calculations.mulDiv(QUOTE_PX, amt, 1e18);
        return Calculations.mulDiv(v, BPS - HAIRCUT_BPS, BPS);
    }

    function _unitsWorth(uint256 valX18) internal pure returns (uint256) {
        if (valX18 == 0) return 0;
        return Calculations.mulDivRoundingUp(
            Calculations.mulDivRoundingUp(valX18, BPS, BPS - HAIRCUT_BPS), 1e18, QUOTE_PX
        );
    }

    function test_DoubleFloorDrawDoesNotRevertFullClose() public {
        uint256 nowTs = vm.getBlockTimestamp();

        // 1. Alice opens Market A (10 base) and Market B (200 base) with exact backing
        _deposit(alice, 25_000e18);
        vm.startPrank(alice);
        ch.openPosition(MARKET_A, true, 10e18, 0, nowTs);
        ch.openPosition(MARKET_B, true, 200e18, 0, nowTs);
        uint256 reservedInit = ch._totalReservedMargin(alice);
        uint256 keepInit = _unitsWorth(reservedInit);
        ch.withdraw(address(quote), vault.balanceOf(alice, address(quote)) - keepInit);
        vm.stopPrank();

        // 2. Partially liquidate Market B (50 of 200 base) at index/mark = 85 so Alice owes protocol penalty
        //    units on Market B while Market B retains massive nominal margin (~4500e18 vs 500e18 penaltyCap)
        _moveMark(MARKET_B, vammB, 85e18);
        oracleB.setPrice(85e18);
        vm.prank(keeper);
        ch.liquidate(alice, MARKET_B, 50e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 owedB = ch.liquidationPenaltyOwedUnits(alice, MARKET_B);
        assertGt(owedB, 0, "Market B must owe protocol penalty units");

        // 3. Partially liquidate Market A (8 of 10 base) at index/mark = 92 so Alice owes protocol penalty
        //    units on Market A with a tiny remaining position (2 base)
        _moveMark(MARKET_A, vammA, 92e18);
        oracleA.setPrice(92e18);
        vm.prank(keeper);
        ch.liquidate(alice, MARKET_A, 8e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 owedA = ch.liquidationPenaltyOwedUnits(alice, MARKET_A);
        assertGt(owedA, 0, "Market A must owe protocol penalty units");

        // 4. Lock excess free collateral into Market B's margin while Market B is still liquidatable
        //    (at oracleB = 60, even after adding margin Market B stays liquidatable so its penalty episode
        //    does NOT end and owedB stays intact!)
        oracleB.setPrice(60e18);
        uint256 balMid = vault.balanceOf(alice, address(quote));
        uint256 valNetMid =
            Calculations.mulDiv(Calculations.mulDiv(QUOTE_PX_INIT, balMid - owedA - owedB, 1e18), BPS - HAIRCUT_BPS, BPS);
        uint256 freeValMid = valNetMid > ch._totalReservedMargin(alice) ? valNetMid - ch._totalReservedMargin(alice) : 0;
        if (freeValMid > 0) {
            vm.prank(alice);
            ch.addMargin(MARKET_B, freeValMid);
        }
        assertEq(ch.liquidationPenaltyOwedUnits(alice, MARKET_B), owedB, "owedB must remain intact");

        // Tiny dip in quote price ($0.70 -> $0.695, still below par with lossIndex == 1e27):
        // Market B stays fully backed (value >= marginB), while freeAfterClose < owedB so _collectQuote
        // must draw sibling surplus margin from Market B with keepUnits = owedB > 0
        oracleA.setSymbolPrice("BPAR", QUOTE_PX);

        // 5. Both markets recover so both positions are healthy and Market B has huge surplus margin
        _moveMark(MARKET_A, vammA, 100e18);
        oracleA.setPrice(100e18);
        _moveMark(MARKET_B, vammB, 105e18);
        oracleB.setPrice(105e18);

        assertFalse(ch.isLiquidatable(alice, MARKET_A), "Market A must be healthy");
        assertFalse(ch.isLiquidatable(alice, MARKET_B), "Market B must be healthy");
        assertEq(vault.lossIndex(address(quote)), 1e27, "lossIndex must be 1e27 (no socialization)");

        // 6. Measure the exact balance right after Market A's close swap (before _collectQuote seizes owedA)
        //    using a snapshot dry-run, so we can tune the exact post-swap balance B to the single wei
        uint128 sizeA = uint128(uint256(ch.getPosition(alice, MARKET_A).size));
        uint256 marginB = ch.getPosition(alice, MARKET_B).margin;
        uint256 balBeforeDry = vault.balanceOf(alice, address(quote));

        uint256 snap = vm.snapshotState();
        // Dry-run with extra collateral so closePosition succeeds and pays owedA cleanly
        _deposit(alice, 1_000e18);
        vm.prank(alice);
        ch.closePosition(MARKET_A, sizeA, 0, nowTs);
        // Post-swap balance before owedA seize = vault.balanceOf(alice) + owedA - 1_000e18
        int256 swapBalDelta = int256(vault.balanceOf(alice, address(quote)) + owedA - 1_000e18) - int256(balBeforeDry);
        vm.revertToState(snap);

        // Compute post-swap balance base without extra deposit, ensure it covers marginB
        uint256 postSwapBase = uint256(int256(balBeforeDry) + swapBalDelta);
        uint256 minBalForB = _unitsWorth(marginB);
        if (postSwapBase < minBalForB) {
            uint256 topUp = minBalForB - postSwapBase + 100;
            _deposit(alice, topUp);
            postSwapBase += topUp;
        }

        // Find a small dust deposit d in [0, 50_000] wei such that at exact post-swap balance B = postSwapBase + d:
        //  - freeAfterClose <= owedB (so _collectQuote enters keepUnits != 0 with seized == 0)
        //  - value = f(B) >= marginB (fully backed)
        //  - double flooring in _parValueX18 causes needX18 = f(B) - f(B - needUnits) < marginB - target
        uint256 dustFound;
        bool found;
        uint256 loggedUnderRelease;
        for (uint256 d = 0; d < 50_000; d++) {
            uint256 B = postSwapBase + d;
            uint256 freeAfterClose = B - _unitsWorth(marginB);
            if (freeAfterClose > owedB) break;
            uint256 val = _parValue(B);
            if (val < marginB) continue;
            uint256 target = _parValue(B - owedA - owedB);
            if (marginB <= target) continue;
            uint256 deltaR = marginB - target;
            uint256 needUnits = Calculations.mulDivRoundingUp(deltaR, B, val);
            uint256 needX18 = val - _parValue(B - needUnits);
            if (needX18 < deltaR) {
                dustFound = d;
                found = true;
                loggedUnderRelease = deltaR - needX18;
                break;
            }
        }
        assertTrue(found, "Must find exact balance hitting double-floor under-release");
        if (dustFound > 0) _deposit(alice, dustFound);

        uint256 BFinal = postSwapBase + dustFound;
        uint256 valFinal = _parValue(BFinal);
        uint256 targetFinal = _parValue(BFinal - owedA - owedB);
        uint256 deltaRFinal = marginB - targetFinal;
        uint256 needUnitsFinal = Calculations.mulDivRoundingUp(deltaRFinal, BFinal, valFinal);
        uint256 needX18Final = valFinal - _parValue(BFinal - needUnitsFinal);

        console2.log("Exact post-swap balance B:", BFinal);
        console2.log("value = f(B):", valFinal);
        console2.log("reserved (marginB):", marginB);
        console2.log("target = f(B - owedA - owedB):", targetFinal);
        console2.log("deltaR (marginB - target):", deltaRFinal);
        console2.log("needX18 released by _drawSurplusMargin:", needX18Final);
        console2.log("under-release (wei):", loggedUnderRelease);
        assertGt(loggedUnderRelease, 0, "Double floor must under-release sibling margin");

        // Confirm Market B has ample surplus margin (well above MMR and penaltyFloor)
        uint256 notionalB = Calculations.mulDivRoundingUp(150e18, 105e18, 1e18);
        uint256 mmB = Calculations.mulDivRoundingUp(notionalB, 2000, BPS);
        int256 uPnlB = (int256(105e18) - int256(ch.getPosition(alice, MARKET_B).entryPriceX18)) * 150;
        int256 surplusB = int256(marginB) + uPnlB - int256(mmB);
        console2.log("Market B surplus equity above MMR:", uint256(surplusB));
        assertGt(uint256(surplusB), deltaRFinal * 10, "Market B has ample surplus margin (>10x deltaR)");

        // 7. The voluntary full close of Market A collects its owed share in full.
        uint256 routerBefore = quote.balanceOf(address(feeRouter)) + vault.balanceOf(address(feeRouter), address(quote))
            + quote.balanceOf(address(insuranceFund)) + quote.balanceOf(treasury);
        vm.prank(alice);
        ch.closePosition(MARKET_A, sizeA, 0, nowTs);
        assertEq(ch.getPosition(alice, MARKET_A).size, 0, "Market A closed");
        assertEq(ch.liquidationPenaltyOwedUnits(alice, MARKET_A), 0, "share settled");
        uint256 routerAfter = quote.balanceOf(address(feeRouter)) + vault.balanceOf(address(feeRouter), address(quote))
            + quote.balanceOf(address(insuranceFund)) + quote.balanceOf(treasury);
        assertGe(routerAfter - routerBefore, owedA, "share collected in full");
        // Market B's owed share is still backed by free collateral, and B stays healthy.
        assertEq(ch.liquidationPenaltyOwedUnits(alice, MARKET_B), owedB, "owedB kept");
        assertFalse(ch.isLiquidatable(alice, MARKET_B), "Market B stays healthy");
    }
}

/// @dev On an underbacked account with a same-quote sibling owing penalty units, a profitable
///      partial liquidation of a debt-only liquidatable position cures it. The keeper payment draws
///      surplus margin only from the other positions, never from the liquidated remainder before
///      the partial-liquidation check, so the curing liquidation does not revert MustLiquidateMore.
contract Round38Finding4bTest is Test {
    MockERC20 internal usdc;
    MockERC20 internal baseAsset;
    MockOracle internal oracleA;
    MockOracle internal oracleB;
    MockOracle internal oracleC;
    CollateralVault internal vault;
    MarketRegistry internal registry;
    ClearingHouse internal ch;
    vAMM internal vammA;
    vAMM internal vammB;
    vAMM internal vammC;
    FeeRouter internal feeRouter;
    InsuranceFund internal insuranceFund;

    address internal admin = makeAddr("admin");
    address internal treasury = makeAddr("treasury");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal maker = makeAddr("maker");
    address internal keeper = makeAddr("keeper");

    bytes32 internal constant MARKET_A = keccak256("MKT-A");
    bytes32 internal constant MARKET_B = keccak256("MKT-B");
    bytes32 internal constant MARKET_C = keccak256("MKT-C");

    function setUp() public {
        vm.startPrank(admin);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        baseAsset = new MockERC20("Base", "BASE", 18);
        oracleA = new MockOracle(100e18, 18);
        oracleB = new MockOracle(100e18, 18);
        oracleC = new MockOracle(100e18, 18);
        oracleA.setSymbolPrice("USDC", 1e18);

        vault = new CollateralVault();
        vault.setOracle(address(oracleA));
        registry = new MarketRegistry();
        oracleA.setMarketRegistry(address(registry));
        oracleB.setMarketRegistry(address(registry));
        oracleC.setMarketRegistry(address(registry));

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
                liqIncentiveBps: 200,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC"
            })
        );

        // Market A: small penaltyCap (10e18) so _drawSurplusMargin can strip its margin down to 10e18
        vammA = _addMarket(MARKET_A, oracleA, 1000, 500, 200, 10e18);
        // Market B: high penalty (890 bps, mmr 990 bps -> band 100 bps) so partial liq books large owedB cleanly
        vammB = _addMarket(MARKET_B, oracleB, 1000, 990, 890, 0);
        // Market C: used to realize a clean loss via full liquidation so Alice's balance drops <= owedB
        vammC = _addMarket(MARKET_C, oracleC, 1000, 500, 200, 0);

        ch.setWhitelistedLiquidator(keeper, true);
        vm.stopPrank();

        _deposit(bob, 5_000_000e6);
        _deposit(maker, 500_000_000e6);
    }

    function _addMarket(
        bytes32 id,
        MockOracle idxOracle,
        uint256 imrBps,
        uint256 mmrBps,
        uint256 liqPenaltyBps,
        uint256 penaltyCap
    ) internal returns (vAMM v) {
        vAMM vImpl = new vAMM();
        v = vAMM(
            address(
                new ERC1967Proxy(
                    address(vImpl),
                    abi.encodeWithSelector(
                        vAMM.initialize.selector,
                        address(ch),
                        address(idxOracle),
                        100e18,
                        1_000_000e18,
                        uint128(1e24),
                        uint16(0),
                        100,
                        100e18
                    )
                )
            )
        );
        v.setRegistry(address(registry));
        registry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: id,
                vamm: address(v),
                oracle: address(idxOracle),
                baseAsset: address(baseAsset),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        ch.setRiskParams(id, imrBps, mmrBps, liqPenaltyBps, penaltyCap, 0, 0);
    }

    function _deposit(address user, uint256 amt) internal {
        usdc.mint(user, amt);
        vm.startPrank(user);
        usdc.approve(address(vault), amt);
        ch.deposit(address(usdc), amt);
        vm.stopPrank();
    }

    function _moveMark(bytes32 id, vAMM v, uint256 targetPriceX18) internal {
        (uint256 x, uint256 y) = v.getReserves();
        uint256 xTarget = Calculations.sqrt(Calculations.mulDiv(x, y * 1e18, targetPriceX18));
        vm.prank(maker);
        if (xTarget > x) {
            ch.openPosition(id, false, uint128(xTarget - x), 0, vm.getBlockTimestamp());
        } else if (x > xTarget) {
            ch.openPosition(id, true, uint128(x - xTarget), 0, vm.getBlockTimestamp());
        }
    }

    function test_KeeperDrawSkipsLiquidatedRemainder() public {
        uint256 nowTs = vm.getBlockTimestamp();

        // 1. Alice opens Market A (100 base long) first (index 0 in _userActiveMarkets),
        //    Market B (2000 base long), and Market C (100 base long), then withdraws free collateral
        _deposit(alice, 30_000e6);
        vm.startPrank(alice);
        ch.openPosition(MARKET_A, true, 100e18, 0, nowTs);
        ch.openPosition(MARKET_B, true, 2000e18, 0, nowTs);
        ch.openPosition(MARKET_C, true, 100e18, 0, nowTs);
        uint256 keepUnits = (ch._totalReservedMargin(alice) + 1e12 - 1) / 1e12;
        uint256 bal = vault.balanceOf(alice, address(usdc));
        if (bal > keepUnits) ch.withdraw(address(usdc), bal - keepUnits);
        vm.stopPrank();

        // Bob opens a short on Market A so funding accrues on Market A (needs both long & short OI)
        vm.prank(bob);
        ch.openPosition(MARKET_A, false, 100e18, 0, nowTs);

        // 2. Market B dips slightly to 99 -> keeper partially liquidates 1800 of 2000 base on Market B
        //    Loss (~1800) + penalty (~15,860) <= slice margin (18,000), so partial liq passes MustLiquidateMore
        //    cleanly and books ~7,930e6 protocol penalty units owed on Market B
        _moveMark(MARKET_B, vammB, 99e18);
        oracleB.setPrice(99e18);
        vm.prank(keeper);
        ch.liquidate(alice, MARKET_B, 1800e18, 0);
        vm.roll(vm.getBlockNumber() + 1);

        uint256 owedB = ch.liquidationPenaltyOwedUnits(alice, MARKET_B);
        assertGt(owedB, 7_000e6, "Market B must owe large protocol penalty units");

        // 3. Market C crashes to 58 -> keeper fully liquidates Alice's 100 base Market C position,
        //    realizing ~-4200e6 loss so Alice's vault balance drops <= owedB (leaving only Markets A & B open)
        _moveMark(MARKET_C, vammC, 58e18);
        oracleC.setPrice(58e18);
        vm.prank(keeper);
        ch.liquidate(alice, MARKET_C, 100e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(ch.getPosition(alice, MARKET_C).size, 0, "Market C closed");

        // Quote token dips to $0.30 -> account is deeply underbacked (value < reserved) even after Market A profit
        oracleA.setSymbolPrice("USDC", 0.3e18);

        uint256 balAfterC = vault.balanceOf(alice, address(usdc));
        uint256 reservedAfterC = ch._totalReservedMargin(alice);
        console2.log("Before Market A liq - bal (6d):", balAfterC);
        console2.log("Before Market A liq - owedB (6d):", owedB);
        console2.log("Before Market A liq - reserved (18d):", reservedAfterC);
        console2.log("Before Market A liq - quote value at $0.30 (18d):", balAfterC * 3e11);
        assertLt(balAfterC * 3e11, reservedAfterC, "Account must be underbacked");
        assertLe(balAfterC, owedB, "Balance <= owedB so funding debit leaves Market A margin intact");

        // 4. Recover Market B to 100 (so room.need == 0 on Market B) and move Market A to 109 (in profit!)
        _moveMark(MARKET_B, vammB, 100e18);
        oracleB.setPrice(100e18);
        oracleA.setPrice(109e18);
        // Push Market A mark slightly above index (111) so longs pay funding
        _moveMark(MARKET_A, vammA, 111e18);

        // Warp 10 minutes and settle funding on Market A: because bal <= owedB, _capUnits returns 0,
        // so Market A accrues fundingDebt > 0 WITHOUT reducing its nominal margin!
        vm.warp(nowTs + 600);
        ch.settleFunding(MARKET_A, alice);

        // Bring Market A mark back to 109 so 50% partial liquidation realizes ~+450e6 profit,
        // lifting bal > owedB while keeping the account underbacked
        _moveMark(MARKET_A, vammA, 109e18);

        uint256 marginABefore = ch.getPosition(alice, MARKET_A).margin;
        uint256 debtABefore = ch.getPosition(alice, MARKET_A).fundingDebt;
        uint256 marginRatioBefore = ch.getMarginRatio(alice, MARKET_A);
        console2.log("Market A margin before liq:", marginABefore);
        console2.log("Market A fundingDebt before liq:", debtABefore);
        console2.log("Market A marginRatio before liq (mmr=0.05e18):", marginRatioBefore);

        assertGt(marginABefore, 0, "Market A keeps nominal margin");
        assertGt(debtABefore, 0, "Market A carries fundingDebt");
        assertGe(marginRatioBefore, 0.05e18, "Market A is healthy on margin ratio (debt-only liquidatable)");
        assertTrue(ch.isLiquidatable(alice, MARKET_A), "Market A must be debt-only liquidatable");

        // 5. Keeper attempts a profitable 50% partial liquidation of Market A
        //    - Realized profit (~+450e6) lifts balance above owedB, pays off Market A's fundingDebt,
        //      and leaves Market A's remainder healthier than before
        //    - BUG: liquidate() calls _collectQuote(..., bytes32(0)) BEFORE the MustLiquidateMore check!
        //    - Because the account is underbacked with owedB > 0, _collectQuote calls _drawSurplusMargin
        //      with skipMarket = bytes32(0), stripping Market A's remaining margin down to its 10e18
        //      penaltyFloor and reverting MustLiquidateMore!
        uint256 marginBBefore = ch.getPosition(alice, MARKET_B).margin;
        vm.prank(keeper);
        ch.liquidate(alice, MARKET_A, 50e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(ch.getPosition(alice, MARKET_A).size, 50e18, "half of A liquidated");
        assertEq(ch.getPosition(alice, MARKET_A).fundingDebt, 0, "A's funding debt settled");
        assertGt(ch.getPosition(alice, MARKET_A).margin, 10e18, "A's remainder not stripped to its penalty floor");
        assertLe(ch.getPosition(alice, MARKET_B).margin, marginBBefore, "B only gives surplus");
    }
}
