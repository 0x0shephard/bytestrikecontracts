// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FinalPortsSixDecimalBase} from "../FinalPorts.t.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {vAMM} from "../../src/vAMM.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Issue #93: after a 1% sub-RAY socialized loss (lossIndex ~ 0.99e27), seizing a 1-unit trade
///         fee burns 2 vault shares and drops the balance by 2 raw units. The backing check's slack is
///         the value of what the seizure actually took beyond the fee, so tiny partial closes and a
///         dust-long full close beside a sibling go through.
contract SubRayFeeTinyClosePassesTest is FinalPortsSixDecimalBase {
    bytes32 internal constant C6 = keccak256("SUBRAY-FEE-CHEAP-USDC6");
    address internal carol = makeAddr("carol");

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

        // Carol deposits 313,000 raw USDC6 ($0.313), leaving ~307,949 after opening 10 base at 10 bps fee
        usdc6.mint(carol, 313_000);
        vm.startPrank(carol);
        usdc6.approve(address(vault), 313_000);
        clearingHouse.deposit(address(usdc6), 313_000);
        vm.stopPrank();
    }

    function test_PoC_SubRayFeeTinyClosePasses() public {
        uint256 ts = vm.getBlockTimestamp();
        uint256 startSnap = vm.snapshotState();

        // Part 1: Sub-$1.00 market C6 with standard 10 bps market fee after 1% socialized loss
        vm.prank(carol);
        clearingHouse.openPosition(C6, true, 10e18, 0, ts);
        vm.roll(vm.getBlockNumber() + 1);

        uint256 cut1 = vault.totalBalances(address(usdc6)) / 100;
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc6), cut1);

        assertFalse(vault.wipedOut(address(usdc6)), "not wiped");
        assertLt(vault.lossIndex(address(usdc6)), 1e27, "sub-RAY lossIndex");
        assertFalse(clearingHouse.isLiquidatable(carol, C6), "carol healthy");
        assertLt(
            vault.balanceOf(carol, address(usdc6)) * UNIT6_X18,
            clearingHouse.getPosition(carol, C6).margin,
            "carol under-backed"
        );

        uint256 snap1 = vm.snapshotState();

        // Control: larger partial close (1 base) succeeds cleanly
        vm.prank(carol);
        clearingHouse.closePosition(C6, 1e18, 0, ts);
        assertEq(clearingHouse.getPosition(carol, C6).size, 9e18, "1 base close passes");

        // Fixed: a 3-wei partial close pays the 1-unit fee (2 raw units burned) and goes through
        vm.revertToState(snap1);
        vm.prank(carol);
        clearingHouse.closePosition(C6, 3, 0, ts);

        // Part 2: Standard $2,000 ETH market M6 (30 bps fee) after exact 1% socialized loss (0.99e27)
        vm.revertToState(startSnap);
        vm.prank(alice);
        clearingHouse.openPosition(M6, true, 2e18, 0, ts);
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        uint256 keep = (((reserved + UNIT6_X18 - 1) / UNIT6_X18) / 100 + 10) * 100;
        uint256 aliceBal = vault.balanceOf(alice, address(usdc6));
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc6), aliceBal - keep);
        vm.roll(vm.getBlockNumber() + 1);

        uint256 cut2 = vault.totalBalances(address(usdc6)) / 100;
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc6), cut2);

        assertEq(vault.lossIndex(address(usdc6)), 99e25, "exact 0.99e27 lossIndex");
        assertFalse(clearingHouse.isLiquidatable(alice, M6), "alice healthy");
        assertLt(vault.balanceOf(alice, address(usdc6)) * UNIT6_X18, reserved, "alice under-backed");

        uint256 snap2 = vm.snapshotState();

        // Control: 1 ETH partial close succeeds
        vm.prank(alice);
        clearingHouse.closePosition(M6, 1e18, 0, ts);
        assertEq(clearingHouse.getPosition(alice, M6).size, 1e18, "1 ETH close passes");

        // Fixed: 1-wei and 3-wei partial closes go through
        vm.revertToState(snap2);
        vm.prank(alice);
        clearingHouse.closePosition(M6, 1, 0, ts);

        vm.prank(alice);
        clearingHouse.closePosition(M6, 3, 0, ts);

        // Part 3: Full close of a 3-wei dust long on C6 beside an open sibling M6 also reverts
        vm.revertToState(startSnap);
        vm.startPrank(alice);
        clearingHouse.openPosition(M6, true, 2e18, 0, ts);
        clearingHouse.openPosition(C6, true, 3, 0, ts);
        clearingHouse.addMargin(C6, 100);
        uint256 reservedBoth = clearingHouse._totalReservedMargin(alice);
        uint256 keepBoth = (((reservedBoth + UNIT6_X18 - 1) / UNIT6_X18) / 100 + 10) * 100;
        clearingHouse.withdraw(address(usdc6), vault.balanceOf(alice, address(usdc6)) - keepBoth);
        vm.stopPrank();
        vm.roll(vm.getBlockNumber() + 1);

        uint256 cut3 = vault.totalBalances(address(usdc6)) / 100;
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc6), cut3);

        assertEq(vault.lossIndex(address(usdc6)), 99e25, "exact 0.99e27 lossIndex");
        assertFalse(clearingHouse.isLiquidatable(alice, C6), "C6 healthy");
        assertFalse(clearingHouse.isLiquidatable(alice, M6), "M6 healthy");

        // Fixed: a full close of the 3-wei dust long on C6 goes through
        vm.prank(alice);
        clearingHouse.closePosition(C6, 3, 0, ts);
        assertEq(clearingHouse.getPosition(alice, C6).size, 0, "dust long closed");
    }
}
