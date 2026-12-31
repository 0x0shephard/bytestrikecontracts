// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {vAMM} from "../../src/vAMM.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Issue #7 residual: a balance the vault values at 0 below par (dust on an 18-decimal quote
///         token at $0.50) is still valued at par less the haircut, so _unitsWorth stays the exact
///         inverse of _quoteValueX18 and a sibling liquidation's seizure leaves a healthy dust sibling
///         backed. The USD-index branch is closed by the listing rule that every index is published
///         in its quote token (README, deployments/sepolia-h100.md).
contract ParValuationAndUsdIndexResidualTest is BaseTest {
    function test_PoC_ParValueDustBelowParKeepsSiblingBacked() public {
        bytes32 marketB = keccak256("DUST-SIBLING-PERP");
        vm.startPrank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 1_000, 500, 200, PENALTY_CAP, 0, 0);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = 100; // 1% planned haircut
        vault.setCollateralParams(address(usdc), cfg);

        MockOracle oracleB = new MockOracle(10e18, 18);
        oracleB.setMarketRegistry(address(marketRegistry));
        vAMM vammB = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (address(clearingHouse), address(oracleB), 10e18, 1_000e18, LIQUIDITY_INDEX, 0, 100, 1e18)
                    )
                )
            )
        );
        vammB.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: marketB,
                vamm: address(vammB),
                oracle: address(oracleB),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(marketB, 1_000, 500, 200, PENALTY_CAP, 0, 0);
        vm.stopPrank();

        fundAndDeposit(alice, 210e18);
        uint256 nowTs = vm.getBlockTimestamp();
        vm.startPrank(alice);
        clearingHouse.openPosition(marketB, true, 1, 0, nowTs);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, nowTs);
        vm.stopPrank();

        uint256 entryB = clearingHouse.getPosition(alice, marketB).entryPriceX18;
        oracleB.setPrice(entryB);
        assertEq(clearingHouse.getPosition(alice, marketB).margin, 2, "sibling margin should equal 2 wei");

        uint256 targetIdx = 1_810e18;
        setOraclePrice(targetIdx);
        fundAndDeposit(bob, 500_000e18);
        (uint256 x, uint256 y) = getReserves();
        uint256 xTarget = _sqrtBase((x * y / targetIdx) * 1e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, uint128(xTarget - x), 0, nowTs);

        oracle.setSymbolPrice("USDC", 0.5e18);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "ETH_PERP should be liquidatable");
        assertFalse(clearingHouse.isLiquidatable(alice, marketB), "sibling healthy before liquidation");

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 1e18, 0);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "ETH_PERP should close in full");

        // The keeper's share is collected from free units above _unitsWorth(reserved) and the
        // sibling's surplus margin, leaving a dust balance the vault values at 0 at $0.50
        uint256 balAfter = vault.balanceOf(alice, address(usdc));
        uint256 marginAfter = clearingHouse.getPosition(alice, marketB).margin;
        assertLe(balAfter, 3, "dust balance");
        assertEq(vault.getTokenValueX18(address(usdc), balAfter), 0, "vault USD value rounds to 0 at $0.50");

        // Fixed: the dust is valued at par less the haircut, so it still backs the sibling's margin
        assertGe(balAfter * 9_900 / 10_000, marginAfter, "par value backs the sibling margin");
        assertFalse(clearingHouse.isLiquidatable(alice, marketB), "sibling stays healthy below par");
        oracle.setSymbolPrice("USDC", 1e18);
        assertFalse(clearingHouse.isLiquidatable(alice, marketB), "and at par");
    }
}
