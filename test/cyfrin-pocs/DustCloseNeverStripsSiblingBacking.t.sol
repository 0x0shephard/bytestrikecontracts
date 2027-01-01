// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FinalPortsSixDecimalBase} from "../FinalPorts.t.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {vAMM} from "../../src/vAMM.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice A voluntary close's realized loss is never debited beyond the position's margin and free
///         collateral: closing a 1-wei dust long beside a boundary sibling on an exactly backed
///         account cannot take the sibling's backing or make it liquidatable (#93)
contract DustCloseNeverStripsSiblingBackingTest is FinalPortsSixDecimalBase {
    bytes32 internal constant C6 = keccak256("CAP-BUMP-CHEAP-USDC6");
    MockOracle internal cheapOracle;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        cheapOracle = new MockOracle(0.5e18, 18);
        cheapOracle.setMarketRegistry(address(marketRegistry));
        vAMM v = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (address(clearingHouse), address(cheapOracle), 0.5e18, 1_000e18, LIQUIDITY_INDEX, 0, 100, 1e18)
                    )
                )
            )
        );
        v.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: C6,
                vamm: address(v),
                oracle: address(cheapOracle),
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

    function test_DustCloseNeverStripsSiblingBacking() public {
        uint256 ts = vm.getBlockTimestamp();

        // Fully backed account (lossValue == lossReserved, lossIndex == RAY, 0% haircut):
        // closing a 1-wei zero-quote dust long on fee-bearing C6 triggers tradeFee == 0, skipping
        // both BackingRatioLowered and _ensureAvailableCollateral while lossCapUnits bumps 0 -> 2
        vm.startPrank(alice);
        clearingHouse.openPosition(M6, true, 2e18, 0, ts);
        clearingHouse.openPosition(C6, true, 1, 0, ts);
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        uint256 pad = (UNIT6_X18 - (reserved % UNIT6_X18)) % UNIT6_X18;
        if (pad != 0) {
            clearingHouse.addMargin(M6, pad);
        }
        reserved = clearingHouse._totalReservedMargin(alice);
        clearingHouse.withdraw(address(usdc6), vault.balanceOf(alice, address(usdc6)) - (reserved / UNIT6_X18));
        vm.stopPrank();

        // Move M6 oracle right to its maintenance margin edge while keeping M6 healthy
        IClearingHouse.PositionView memory posM6 = clearingHouse.getPosition(alice, M6);
        uint256 edgePx = ((2 * posM6.entryPriceX18 - posM6.margin) * 10 + 18) / 19;
        MockOracle(marketRegistry.getMarket(M6).oracle).setPrice(edgePx);
        if (clearingHouse.isLiquidatable(alice, M6)) {
            edgePx += 1e6;
            MockOracle(marketRegistry.getMarket(M6).oracle).setPrice(edgePx);
        }

        assertEq(
            vault.getTokenValueX18(address(usdc6), vault.balanceOf(alice, address(usdc6))),
            clearingHouse._totalReservedMargin(alice),
            "exactly fully backed"
        );
        assertFalse(clearingHouse.isLiquidatable(alice, M6), "sibling M6 healthy before C6 close");
        assertFalse(clearingHouse.isLiquidatable(alice, C6), "C6 healthy before close");

        uint256 balBefore = vault.balanceOf(alice, address(usdc6));
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.InsufficientQuoteCollateral.selector);
        clearingHouse.closePosition(C6, 1, 0, ts);
        assertEq(vault.balanceOf(alice, address(usdc6)), balBefore, "sibling backing untouched");
        assertFalse(clearingHouse.isLiquidatable(alice, M6), "boundary sibling M6 still healthy");
    }
}
