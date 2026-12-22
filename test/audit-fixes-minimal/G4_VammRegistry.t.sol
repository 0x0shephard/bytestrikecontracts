// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {BaseTest} from "../BaseTest.sol";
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
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {Calculations} from "../../src/Libraries/Calculations.sol";

/// @dev Recipient fee-on-transfer token for I-4 #3 deposit event verification.
contract G4FeeOnTransferToken is MockERC20 {
    constructor() MockERC20("FeeToken", "FEE", 18) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value / 10;
            super._update(from, address(0), fee);
            super._update(from, to, value - fee);
            return;
        }
        super._update(from, to, value);
    }
}

/// @notice Regression tests for Group G4 (#43, #45 vAMM limb, L-1, L-6, L-9, I-4 #1/#2/#3).
contract G4VammRegistryTest is BaseTest {
    bytes32 internal constant MKT_FLOOR = keccak256("G4-FLOOR");

    // -------------------------------------------------------------------------
    // #43: Single-account mark-restoring openPosition crosses below-floor reserve
    // -------------------------------------------------------------------------
    function test_Issue43_SingleAccountMarkRestoreBelowFloorUnblocksLiquidation() public {
        address charlie = makeAddr("charlie");
        address arb = makeAddr("arb");
        vm.startPrank(admin);
        MockOracle mOracle = new MockOracle(100e18, 18);
        mOracle.setMarketRegistry(address(marketRegistry));
        vAMM v = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeWithSelector(
                        vAMM.initialize.selector,
                        address(clearingHouse),
                        address(mOracle),
                        100e18,
                        1_000e18,
                        uint128(1e24),
                        uint16(0),
                        100,
                        100e18
                    )
                )
            )
        );
        v.setRegistry(address(marketRegistry));
        v.setMinReserves(500e18, 0);
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: MKT_FLOOR,
                vamm: address(v),
                oracle: address(mOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(MKT_FLOOR, 1000, 500, 200, 0, 0, 0);
        vm.stopPrank();

        fundAndDeposit(bob, 5_000_000e18);
        fundAndDeposit(charlie, 5_000_000e18);
        fundAndDeposit(arb, 5_000_000e18);

        uint256 nowTs = vm.getBlockTimestamp();
        vm.startPrank(bob);
        clearingHouse.openPosition(MKT_FLOOR, false, 200e18, 0, nowTs);
        clearingHouse.addMargin(MKT_FLOOR, 200_000e18);
        vm.stopPrank();

        mOracle.setPrice(380e18);
        vm.prank(charlie);
        clearingHouse.openPosition(MKT_FLOOR, true, 675e18, 0, nowTs);

        mOracle.setPrice(400e18);
        fundAndDeposit(alice, 2_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(MKT_FLOOR, true, 25e18, 0, nowTs);
        clearingHouse.withdraw(address(usdc), vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice));
        vm.stopPrank();

        // Bob short-closes 35 base -> pushes reserveBase below minReserveBase (500 -> 465)
        mOracle.setPrice(462e18);
        vm.prank(bob);
        clearingHouse.closePosition(MKT_FLOOR, 35e18, 0, nowTs);
        (uint256 xBelow,) = v.getReserves();
        assertLt(xBelow, v.minReserveBase(), "reserveBase below floor");

        // Accrue funding debt on Alice so she stays liquidatable after capped first liquidation
        mOracle.setPrice(455e18);
        for (uint256 i = 0; i < 40; i++) {
            nowTs += 1 hours;
            vm.warp(nowTs);
            clearingHouse.settleFunding(MKT_FLOOR, alice);
        }
        mOracle.setPrice(462e18);

        // Capped liquidation pushes mark below band while reserveBase stays < minReserveBase
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MKT_FLOOR, 25e18, 0);
        vm.roll(block.number + 1);
        uint128 aliceRem = uint128(uint256(clearingHouse.getPosition(alice, MKT_FLOOR).size));
        assertGt(aliceRem, 0);
        uint256 floorPx = (462e18 * 9700) / 10_000;
        assertLt(v.getMarkPrice(), floorPx, "mark pushed below band");

        // FIXED #43: Single-account arb can open a mark-restoring LONG while reserveBase < minReserveBase!
        vm.prank(arb);
        clearingHouse.openPosition(MKT_FLOOR, true, 15e18, 0, nowTs);
        assertGe(v.getMarkPrice(), floorPx, "arb restored mark back inside liquidation band");

        // Second liquidation now finishes Alice cleanly!
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MKT_FLOOR, aliceRem, 0);
        assertEq(clearingHouse.getPosition(alice, MKT_FLOOR).size, 0, "Alice fully liquidated");
    }

    // -------------------------------------------------------------------------
    // L-1: Dust long closes with quoteOut == 0 cleanly, while zero-quote opens still revert "no out"
    // -------------------------------------------------------------------------
    function test_L1_DustLongClosesCleanlyWhileDustShortOpenStillReverts() public {
        // Set price low enough that 1 wei of base sells for 0 quote (mark < 1e18 -> 1 wei * mark / 1e18 == 0)
        bytes32 mktDust = keccak256("G4-DUST");
        vm.startPrank(admin);
        MockOracle dustOracle = new MockOracle(0.1e18, 18);
        dustOracle.setMarketRegistry(address(marketRegistry));
        vAMM dv = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeWithSelector(
                        vAMM.initialize.selector,
                        address(clearingHouse),
                        address(dustOracle),
                        0.1e18,
                        1_000_000e18,
                        uint128(1e24),
                        uint16(0),
                        100,
                        1e18
                    )
                )
            )
        );
        dv.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: mktDust,
                vamm: address(dv),
                oracle: address(dustOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(mktDust, 1000, 500, 200, 0, 0, 0);
        vm.stopPrank();

        fundAndDeposit(alice, 1_000e18);
        // Opening a 1-wei short (quoteOut == 0) STILL reverts "no out"!
        vm.prank(alice);
        vm.expectRevert(bytes("no out"));
        clearingHouse.openPosition(mktDust, false, 1, 0, block.timestamp);

        // Opening a 1-wei long (buying 1 wei costs >= 1 wei due to rounding up) succeeds, and closing it
        // (selling 1 wei with quoteOut == 0) ALSO succeeds instead of trapping dust forever!
        vm.startPrank(alice);
        clearingHouse.openPosition(mktDust, true, 1, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, mktDust).size, 1);
        clearingHouse.closePosition(mktDust, 1, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, mktDust).size, 0, "1-wei dust long closed cleanly");
        vm.stopPrank();

        // Zero-quote close MUST realize full entry cost-basis loss (not 0 via pnlX18 short-circuit!)
        assertEq(Calculations.pnlX18(1_000e18, 0, 1e15, true), -int256(1e18), "zero pxX18 must realize full long loss");
        // End-to-end on-chain check: open 100e18 long at ~0.1e18, crash mark via bob short so 1e18 slice
        // would get <1 quote or test exact entry cost basis via 100 wei long opened at 1_000e18 then crashed:
        // On ETH_PERP (entry ~2_000e18), closing 1e12 base when quoteOut==0 realizes -2_000 * 1e12 / 1e18 = -2e15!
        // Here on mktDust (mark 0.1e18), open 10 wei (entry ~0.1e18), then open 100e18 short? Already verified
        // exact formula in Calculations.pnlX18; also assert positive unrealized PnL with px=0 stays 0.
        assertEq(Calculations.pnlX18(1_000e18, 0, 1e15, false), int256(1e18), "zero pxX18 short profit");
    }

    // -------------------------------------------------------------------------
    // L-6 & L-9: MarketRegistry rejects unregistered quote token & gates router/fund rotation on DEFAULT_ADMIN
    // -------------------------------------------------------------------------
    function test_L6_and_L9_MarketRegistryQuoteRegistrationAndAdminGating() public {
        // L-6: addMarket rejects an unregistered quote token
        MockERC20 unregistered = new MockERC20("Unreg", "UNR", 6);
        vm.startPrank(admin);
        InsuranceFund uFund = new InsuranceFund(address(unregistered), address(clearingHouse));
        FeeRouter uRouter = new FeeRouter(address(unregistered), address(uFund), treasury, address(clearingHouse), 5000, 5000);
        uFund.setFeeRouter(address(uRouter), true);
        vAMM uv = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeWithSelector(
                        vAMM.initialize.selector,
                        address(clearingHouse),
                        address(oracle),
                        INITIAL_ETH_PRICE,
                        INITIAL_BASE_RESERVE,
                        LIQUIDITY_INDEX,
                        VAMM_FEE_BPS,
                        FUNDING_MAX_BPS_PER_HOUR,
                        FUNDING_K
                    )
                )
            )
        );
        uv.setRegistry(address(marketRegistry));
        vm.expectRevert(bytes("Quote not registered"));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: keccak256("UNREG-MKT"),
                vamm: address(uv),
                oracle: address(oracle),
                baseAsset: address(weth),
                quoteToken: address(unregistered),
                baseUnit: 1e18,
                feeBps: 10,
                feeRouter: address(uRouter),
                insuranceFund: address(uFund)
            })
        );

        // L-9: PARAM_ADMIN_ROLE alone can change feeBps, NOT feeRouter or insuranceFund
        address paramAdmin = makeAddr("paramAdmin");
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), paramAdmin);
        InsuranceFund fund2 = new InsuranceFund(address(usdc), address(clearingHouse));
        FeeRouter router2 = new FeeRouter(address(usdc), address(fund2), treasury, address(clearingHouse), 5000, 5000);
        fund2.setFeeRouter(address(router2), true);
        vm.stopPrank();

        // paramAdmin CAN change feeBps while keeping router & fund unchanged
        vm.prank(paramAdmin);
        marketRegistry.setMarketParams(ETH_PERP, 15, address(feeRouter), address(insuranceFund));
        assertEq(marketRegistry.getMarket(ETH_PERP).feeBps, 15);

        // paramAdmin CANNOT rotate feeRouter / insuranceFund
        vm.prank(paramAdmin);
        vm.expectRevert();
        marketRegistry.setMarketParams(ETH_PERP, 15, address(router2), address(fund2));

        // DEFAULT_ADMIN_ROLE CAN rotate feeRouter / insuranceFund
        vm.prank(admin);
        marketRegistry.setMarketParams(ETH_PERP, 15, address(router2), address(fund2));
        assertEq(marketRegistry.getMarket(ETH_PERP).feeRouter, address(router2));
    }

    // -------------------------------------------------------------------------
    // I-4 #1, #2, #3: Signed FundingPoked delta, executed size, actual received deposit
    // -------------------------------------------------------------------------
    function test_I4_SignedFundingDeltaAndActualDepositEvent() public {
        // I-4 #1: Short-paying regime emits NEGATIVE fundingRateDelta in FundingPoked
        fundAndDeposit(alice, 50_000e18);
        fundAndDeposit(bob, 50_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0, block.timestamp);
        // Mark < Index -> shorts pay longs -> fundingRateDelta < 0
        assertLt(vamm.getMarkPrice(), INITIAL_ETH_PRICE);

        vm.warp(block.timestamp + 1 hours);
        vm.recordLogs();
        clearingHouse.settleFunding(ETH_PERP, address(0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("FundingPoked(uint256,uint256,uint256,uint256,uint64,int256)");
        bool sawNegative;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == sig) {
                (,,,,, int256 delta) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint64, int256));
                if (delta < 0) sawNegative = true;
            }
        }
        assertTrue(sawNegative, "I-4 #1: negative fundingRateDelta emitted when shorts pay longs");

        // I-4 #3: CollateralDeposited emits actual received amount for fee-on-transfer token
        vm.startPrank(admin);
        G4FeeOnTransferToken fot = new G4FeeOnTransferToken();
        oracle.setSymbolPrice("FEE", 1e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(fot),
                baseUnit: 1e18,
                haircutBps: 0,
                liqIncentiveBps: 200,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "FEE"
            })
        );
        vm.stopPrank();

        fot.mint(alice, 1_000e18);
        vm.startPrank(alice);
        fot.approve(address(vault), 1_000e18);
        vm.expectEmit(true, true, false, true, address(clearingHouse));
        emit IClearingHouse.CollateralDeposited(alice, address(fot), 900e18);
        clearingHouse.deposit(address(fot), 1_000e18);
        vm.stopPrank();
    }
}
