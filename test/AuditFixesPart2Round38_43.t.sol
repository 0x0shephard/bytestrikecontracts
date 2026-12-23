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

/// @notice After a reduction left reserveBase below minReserveBase and a capped liquidation left the
///         mark below the liquidation band with reserveBase still below the floor, a single-account
///         long openPosition that brings the mark back toward the index fills through the floor
///         (never past the index), so the liquidation can finish.
contract Round38Finding43Test is Test {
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
    address internal charlie = makeAddr("charlie");
    address internal arb = makeAddr("arb");
    address internal keeper = makeAddr("keeper");

    bytes32 internal constant MARKET = keccak256("MKT-FLOOR");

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
                liqIncentiveBps: 200,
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
                        1_000e18, // initialBaseReserve = 1000e18, initialQuoteReserve = 100_000e18
                        uint128(1e24),
                        uint16(0),
                        100, // 1%/hr max funding
                        100e18
                    )
                )
            )
        );
        vamm.setRegistry(address(registry));
        // Set minReserveBase to 50% of live reserve (500e18, valid per MAX_FLOOR_BPS = 5000)
        vamm.setMinReserves(500e18, 0);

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
        // imr = 10%, mmr = 5%, penalty = 2% -> liquidation band = 3% (300 bps)
        ch.setRiskParams(MARKET, 1000, 500, 200, 0, 0, 0);
        ch.setWhitelistedLiquidator(keeper, true);
        vm.stopPrank();

        _deposit(bob, 5_000_000e6);
        _deposit(charlie, 5_000_000e6);
        _deposit(arb, 5_000_000e6);
    }

    function _deposit(address user, uint256 amt) internal {
        usdc.mint(user, amt);
        vm.startPrank(user);
        usdc.approve(address(vault), amt);
        ch.deposit(address(usdc), amt);
        vm.stopPrank();
    }

    function test_MarkRestoringOpenCrossesFloorTowardIndex() public {
        uint256 nowTs = vm.getBlockTimestamp();

        // 1. Bob opens a 200 base short (X: 1000 -> 1200) and adds generous margin so he stays healthy up to 500
        vm.startPrank(bob);
        ch.openPosition(MARKET, false, 200e18, 0, nowTs);
        ch.addMargin(MARKET, 200_000e18);
        vm.stopPrank();

        // 2. Charlie opens a 675 base long (X: 1200 -> 525, mark ~362.8), index tracks up to 380
        oracle.setPrice(380e18);
        vm.prank(charlie);
        ch.openPosition(MARKET, true, 675e18, 0, nowTs);

        // 3. Alice opens a 25 base long at the floor boundary (X: 525 -> 500 == minReserveBase, mark = 400)
        //    Alice withdraws any free collateral so she has 0 free collateral
        oracle.setPrice(400e18);
        _deposit(alice, 2_000e6);
        vm.startPrank(alice);
        ch.openPosition(MARKET, true, 25e18, 0, nowTs);
        uint256 keepUnits = (ch._totalReservedMargin(alice) + 1e12 - 1) / 1e12;
        ch.withdraw(address(usdc), vault.balanceOf(alice, address(usdc)) - keepUnits);
        vm.stopPrank();

        (uint256 x0,) = vamm.getReserves();
        assertEq(x0, 500e18, "reserveBase sits right on minReserveBase");

        // 4. Index rises to 462; Bob closes 35 base of his short via closePosition
        //    _reduceSwap routes through vamm.liquidationSwap(true, ...), crossing minReserveBase!
        //    reserveBase drops to 465e18 (< 500e18 = minReserveBase) and mark rises to ~462.48e18
        oracle.setPrice(462e18);
        vm.prank(bob);
        ch.closePosition(MARKET, 35e18, 0, nowTs);

        (uint256 xBelow,) = vamm.getReserves();
        uint256 markBelow = vamm.getMarkPrice();
        console2.log("After Bob short-close - reserveBase:", xBelow);
        console2.log("After Bob short-close - minReserveBase:", vamm.minReserveBase());
        console2.log("After Bob short-close - mark:", markBelow);
        assertLt(xBelow, vamm.minReserveBase(), "reserveBase pushed below minReserveBase");

        // 5. Make Alice's 25 base long deeply liquidatable via funding debt (40 hrs @ 1%/hr) so she stays
        //    liquidatable even after the first capped liquidation realizes profit on ~14.88 base
        oracle.setPrice(455e18);
        for (uint256 i = 0; i < 40; i++) {
            nowTs += 1 hours;
            vm.warp(nowTs);
            ch.settleFunding(MARKET, alice);
        }
        assertGt(ch.getPosition(alice, MARKET).fundingDebt, 0, "Alice carries fundingDebt");
        assertTrue(ch.isLiquidatable(alice, MARKET), "Alice is liquidatable");

        // Set index = 462 so mark (~462.48) is right inside the 3% liquidation band (floor = 448.14)
        oracle.setPrice(462e18);

        // 6. Keeper liquidates Alice's 25 base long; _liquidationFill caps the fill at ~14.88 base!
        //    Post-liquidation:
        //    - Alice still has ~10.12 base open and liquidatable
        //    - reserveBase (~479.88e18) is STILL < minReserveBase (500e18)
        //    - mark (~434.24e18) is BELOW floorPx (462 * 0.97 = 448.14e18)
        vm.prank(keeper);
        ch.liquidate(alice, MARKET, 25e18, 0);

        (uint256 xAfterCap,) = vamm.getReserves();
        uint256 markAfterCap = vamm.getMarkPrice();
        uint128 aliceRem = uint128(uint256(ch.getPosition(alice, MARKET).size));
        uint256 floorPx = (462e18 * 9700) / 10_000;

        console2.log("After capped liquidation - alice remaining size:", aliceRem);
        console2.log("After capped liquidation - reserveBase:", xAfterCap);
        console2.log("After capped liquidation - minReserveBase:", vamm.minReserveBase());
        console2.log("After capped liquidation - mark:", markAfterCap);
        console2.log("After capped liquidation - liquidation floorPx:", floorPx);

        assertGt(aliceRem, 0, "Liquidation was capped, leaving remaining position");
        assertLt(xAfterCap, vamm.minReserveBase(), "reserveBase is STILL below minReserveBase");
        assertLt(markAfterCap, floorPx, "mark is BELOW liquidation band");

        // 7. Confirm second liquidation is blocked by LiquidationPriceOutOfBand
        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(
                ClearingHouseLiquidation.LiquidationPriceOutOfBand.selector, markAfterCap, uint256(462e18)
            )
        );
        ch.liquidate(alice, MARKET, aliceRem, 0);

        // 8. A single-account long open that brings the mark back toward the index fills through the
        //    floor (never past the index), and the liquidation can go on in the next block
        vm.roll(vm.getBlockNumber() + 1);
        uint256 idx = 462e18;
        vm.prank(arb);
        ch.openPosition(MARKET, true, 15e18, 0, nowTs);
        uint256 markRestored = vamm.getMarkPrice();
        (uint256 xRestored,) = vamm.getReserves();
        assertLt(xRestored, vamm.minReserveBase(), "reserveBase stays below minReserveBase");
        assertGe(markRestored, floorPx, "open did not restore the mark into the band");
        assertLe(markRestored, idx, "open moved the mark past the index");

        vm.prank(keeper);
        ch.liquidate(alice, MARKET, aliceRem, 0);
        assertEq(ch.getPosition(alice, MARKET).size, 0, "Alice not liquidated after the open restored the mark");
    }
}
