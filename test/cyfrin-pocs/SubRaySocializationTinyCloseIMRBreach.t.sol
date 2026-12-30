// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FinalPortsSixDecimalBase} from "../FinalPorts.t.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {vAMM} from "../../src/vAMM.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Demonstrates that after a non-integer-inverse sub-RAY socialized loss (1% cut -> lossIndex = 0.99e27),
///         a 1-unit realized loss debit burns 2 shares and drops vault balance by 2 raw units, exceeding the
///         1-unit rounding exemption in ClearingHouseLogic::_applyTrade and reverting tiny partial closes with IMRBreach
contract SubRaySocializationTinyCloseIMRBreachTest is FinalPortsSixDecimalBase {
    bytes32 internal constant C6 = keccak256("SUBRAY-CHEAP-USDC6");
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
                feeBps: 0,
                feeRouter: address(router6),
                insuranceFund: address(fund6)
            })
        );
        clearingHouse.setRiskParams(C6, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 0);
        vm.stopPrank();

        // Carol deposits 308,000 raw USDC6 ($0.308), just above the ~$0.3056 open margin
        usdc6.mint(carol, 308_000);
        vm.startPrank(carol);
        usdc6.approve(address(vault), 308_000);
        clearingHouse.deposit(address(usdc6), 308_000);
        vm.stopPrank();
    }

    function test_PoC_SubRayTinyClosePasses() public {
        vm.prank(carol);
        clearingHouse.openPosition(C6, true, 10e18, 0, vm.getBlockTimestamp());
        vm.roll(vm.getBlockNumber() + 1);

        // 1% socialized loss -> lossIndex = 0.99e27 (1e27 / 0.99e27 = 1.0101... -> 1-unit debit burns 2 shares)
        uint256 cut = vault.totalBalances(address(usdc6)) / 100;
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc6), cut);

        assertFalse(vault.wipedOut(address(usdc6)), "not wiped");
        assertEq(vault.lossIndex(address(usdc6)), 99e25, "exact 0.99e27 lossIndex");
        assertFalse(clearingHouse.isLiquidatable(carol, C6), "carol healthy");
        assertLt(
            vault.balanceOf(carol, address(usdc6)) * UNIT6_X18,
            clearingHouse.getPosition(carol, C6).margin,
            "carol under-backed"
        );

        uint256 snap = vm.snapshotState();

        // Control: a larger partial close (1 ETH) succeeds cleanly
        vm.prank(carol);
        clearingHouse.closePosition(C6, 1e18, 0, vm.getBlockTimestamp());
        assertEq(clearingHouse.getPosition(carol, C6).size, 9e18, "1 ETH close passes");

        // Fixed: the slack now covers the extra unit a share burn can drop below a 1e27 loss index
        vm.revertToState(snap);
        vm.prank(carol);
        clearingHouse.closePosition(C6, 3, 0, vm.getBlockTimestamp());
        assertEq(clearingHouse.getPosition(carol, C6).size, 10e18 - 3, "3-wei close passes");
    }
}
