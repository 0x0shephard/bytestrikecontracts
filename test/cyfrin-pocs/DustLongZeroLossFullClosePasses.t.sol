// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FinalPortsSixDecimalBase} from "../FinalPorts.t.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {vAMM} from "../../src/vAMM.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice A healthy dust long whose close has no loss before the fixed PnL rounding charge closes
///         beside an open sibling on an under-backed account: the charge is not debited as a whole
///         quote unit. A 1-wei long whose open paid 1 wei of quote has a real loss, collected as a
///         whole unit like every loss, which never comes from the sibling's backing (#93)
contract DustLongZeroLossFullClosePassesTest is FinalPortsSixDecimalBase {
    bytes32 internal constant C6 = keccak256("DUST-CHEAP-USDC6");

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        MockOracle idx = new MockOracle(0.5e18, 18);
        idx.setMarketRegistry(address(marketRegistry));
        vAMM v = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (address(clearingHouse), address(idx), 0.5e18, 1_000e18, LIQUIDITY_INDEX, 0, 100, 1e18)
                    )
                )
            )
        );
        v.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: C6,
                vamm: address(v),
                oracle: address(idx),
                baseAsset: address(weth),
                quoteToken: address(usdc6),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(router6),
                insuranceFund: address(fund6)
            })
        );
        clearingHouse.setRiskParams(C6, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 0);
        vm.stopPrank();
    }

    function test_DustLongZeroLossFullClosePasses() public {
        uint256 ts = vm.getBlockTimestamp();
        uint256 startSnap = vm.snapshotState();

        // Part 1: 1-wei zero-quote dust long beside sibling M6 after a 1% sub-RAY socialized loss
        vm.startPrank(alice);
        clearingHouse.openPosition(M6, true, 2e18, 0, ts);
        clearingHouse.openPosition(C6, true, 1, 0, ts);
        uint256 reserved1 = clearingHouse._totalReservedMargin(alice);
        uint256 keep1 = (((reserved1 + UNIT6_X18 - 1) / UNIT6_X18) / 100 + 10) * 100;
        clearingHouse.withdraw(address(usdc6), vault.balanceOf(alice, address(usdc6)) - keep1);
        vm.stopPrank();
        vm.roll(vm.getBlockNumber() + 1);

        uint256 cut1 = vault.totalBalances(address(usdc6)) / 100;
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc6), cut1);

        assertLt(vault.lossIndex(address(usdc6)), 1e27, "sub-RAY lossIndex");
        assertFalse(clearingHouse.isLiquidatable(alice, C6), "1-wei dust long healthy");
        assertFalse(clearingHouse.isLiquidatable(alice, M6), "sibling M6 healthy");
        assertLt(
            vault.getTokenValueX18(address(usdc6), vault.balanceOf(alice, address(usdc6))),
            clearingHouse._totalReservedMargin(alice),
            "under-backed"
        );

        uint256 sibBacking1 = vault.balanceOf(alice, address(usdc6));
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.InsufficientQuoteCollateral.selector);
        clearingHouse.closePosition(C6, 1, 0, ts);
        assertEq(vault.balanceOf(alice, address(usdc6)), sibBacking1, "sibling backing untouched");

        // Part 2: 3-wei dust long beside sibling M6 after a 1% sub-RAY socialized loss (no artificial addMargin)
        vm.revertToState(startSnap);
        vm.startPrank(alice);
        clearingHouse.openPosition(M6, true, 2e18, 0, ts);
        clearingHouse.openPosition(C6, true, 3, 0, ts);
        uint256 reserved2 = clearingHouse._totalReservedMargin(alice);
        uint256 keep2 = (((reserved2 + UNIT6_X18 - 1) / UNIT6_X18) / 100 + 10) * 100;
        clearingHouse.withdraw(address(usdc6), vault.balanceOf(alice, address(usdc6)) - keep2);
        vm.stopPrank();
        vm.roll(vm.getBlockNumber() + 1);

        uint256 cut2 = vault.totalBalances(address(usdc6)) / 100;
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc6), cut2);

        assertFalse(clearingHouse.isLiquidatable(alice, C6), "3-wei dust long healthy");
        assertFalse(clearingHouse.isLiquidatable(alice, M6), "sibling M6 healthy");

        vm.prank(alice);
        clearingHouse.closePosition(C6, 3, 0, ts);
        assertEq(clearingHouse.getPosition(alice, C6).size, 0, "3-wei zero-loss dust long closed");
        assertFalse(clearingHouse.isLiquidatable(alice, M6), "sibling M6 still healthy");

        // Part 3: 1-wei zero-quote dust long at RAY lossIndex under 1% collateral haircut (no socialization)
        vm.revertToState(startSnap);
        vm.startPrank(alice);
        clearingHouse.openPosition(M6, true, 2e18, 0, ts);
        clearingHouse.openPosition(C6, true, 1, 0, ts);
        uint256 reserved3 = clearingHouse._totalReservedMargin(alice);
        uint256 keep3 = (reserved3 + UNIT6_X18 - 1) / UNIT6_X18;
        clearingHouse.withdraw(address(usdc6), vault.balanceOf(alice, address(usdc6)) - keep3);
        vm.stopPrank();

        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc6));
        cfg.haircutBps = 100;
        vm.prank(admin);
        vault.setCollateralParams(address(usdc6), cfg);

        assertEq(vault.lossIndex(address(usdc6)), 1e27, "RAY lossIndex");
        assertFalse(clearingHouse.isLiquidatable(alice, C6), "1-wei dust long healthy under haircut");
        assertFalse(clearingHouse.isLiquidatable(alice, M6), "sibling M6 healthy under haircut");
        assertLt(
            vault.getTokenValueX18(address(usdc6), vault.balanceOf(alice, address(usdc6))),
            clearingHouse._totalReservedMargin(alice),
            "under-backed by 1% haircut"
        );

        vm.prank(alice);
        vm.expectRevert(ClearingHouse.InsufficientQuoteCollateral.selector);
        clearingHouse.closePosition(C6, 1, 0, ts);
        assertFalse(clearingHouse.isLiquidatable(alice, M6), "sibling M6 still healthy");
    }
}
