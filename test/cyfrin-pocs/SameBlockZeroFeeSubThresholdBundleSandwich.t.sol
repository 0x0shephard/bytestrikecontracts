// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {vAMM} from "../../src/vAMM.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Demonstrates that on a market with feeBps < 10 (e.g., 0 bps, admitted by MarketRegistry),
///         a whitelisted liquidator can bundle three separate transactions in the same block
///         (openPosition -> liquidate < 0.1% reserveBase -> closePosition) without tripping either
///         the tx-scoped transient lock or the hardcoded 1e15 block volume lock, extracting risk-free profit
contract SameBlockZeroFeeSubThresholdBundleSandwichTest is BaseTest {
    bytes32 internal constant ZERO_ETH_PERP = keccak256("ZERO-FEE-ETH-PERP");
    MockOracle internal zeroOracle;
    vAMM internal zeroVamm;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        zeroOracle = new MockOracle(INITIAL_ETH_PRICE, 18);
        zeroOracle.setMarketRegistry(address(marketRegistry));
        zeroVamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (
                            address(clearingHouse),
                            address(zeroOracle),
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
        zeroVamm.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: ZERO_ETH_PERP,
                vamm: address(zeroVamm),
                oracle: address(zeroOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(ZERO_ETH_PERP, 800, 500, 200, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE);
        vm.stopPrank();
    }

    /// forge-config: default.isolate = true
    function test_PoC_SameBlockZeroFeeBundleSandwichBlocked() public {
        // Alice opens a 0.95 ETH long (< 0.1% of 1,000 ETH reserveBase)
        fundAndDeposit(alice, 200 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ZERO_ETH_PERP, true, 0.95e18, 0, vm.getBlockTimestamp());

        // Bob opens a 20 ETH short so vAMM mark sits near $1,926
        fundAndDeposit(bob, 50_000 * USDC_UNIT);
        vm.prank(bob);
        clearingHouse.openPosition(ZERO_ETH_PERP, false, 20e18, 0, vm.getBlockTimestamp());

        // Whitelisted liquidator holds margin for the front-run leg
        fundAndDeposit(liquidator, 50_000 * USDC_UNIT);

        // Index moves to $1,925, making Alice liquidatable yet solvent
        vm.prank(admin);
        zeroOracle.setPrice(1_925e18);
        assertTrue(clearingHouse.isLiquidatable(alice, ZERO_ETH_PERP), "alice liquidatable");

        vm.roll(vm.getBlockNumber() + 1);
        uint256 liqBalBefore = vault.balanceOf(liquidator, address(usdc));
        uint256 snap = vm.snapshotState();

        // Baseline: direct liquidation without same-block sandwich
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ZERO_ETH_PERP, 0.95e18, 0);
        assertEq(clearingHouse.getPosition(alice, ZERO_ETH_PERP).size, 0, "baseline liquidated");
        uint256 directLiquidatorGain = vault.balanceOf(liquidator, address(usdc)) - liqBalBefore;
        uint256 directAliceRemaining = vault.balanceOf(alice, address(usdc));

        // Cross-tx same-block bundle (isolate=true clears EIP-1153 tstore between calls, same block.number):
        // Tx 1: push mark down within the 300 bps liquidation band
        // Tx 2: liquidate 0.95 ETH (normX18 ~ 9.2e14 < 1e15 block lock threshold)
        // Tx 3: unwind the 12 ETH short in the SAME block with zero ending inventory
        vm.revertToState(snap);
        uint256 bundleBlock = vm.getBlockNumber();

        vm.prank(liquidator);
        clearingHouse.openPosition(ZERO_ETH_PERP, false, 12e18, 0, vm.getBlockTimestamp());

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ZERO_ETH_PERP, 0.95e18, 0);

        // Fixed: on a zero-fee market any liquidation locks the market for the rest of the block
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(ZERO_ETH_PERP, 12e18, 0, vm.getBlockTimestamp());
        assertEq(vm.getBlockNumber(), bundleBlock, "same block");
        (directLiquidatorGain, directAliceRemaining);

        // The next block trades again
        vm.roll(bundleBlock + 1);
        vm.prank(liquidator);
        clearingHouse.closePosition(ZERO_ETH_PERP, 12e18, 0, vm.getBlockTimestamp());
        assertEq(clearingHouse.getPosition(liquidator, ZERO_ETH_PERP).size, 0);
    }
}
