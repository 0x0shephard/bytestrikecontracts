// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FinalPortsSixDecimalBase} from "../FinalPorts.t.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {vAMM} from "../../src/vAMM.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice On a fully backed account at lossIndex == RAY, closing a healthy 3-wei dust long with no
///         loss before the fixed PnL rounding charge debits no loss unit: only its trade fee, a whole
///         unit under the native-unit fee rounding (#76), which free collateral pays like any trade's
///         fee and which never comes from the sibling's backing (#93)
contract ExactlyBackedDustCloseChargesOnlyFeeTest is FinalPortsSixDecimalBase {
    bytes32 internal constant C6 = keccak256("EXACT-BACKED-DUST-USDC6");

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

    function test_ExactlyBackedDustCloseChargesOnlyFee() public {
        uint256 ts = vm.getBlockTimestamp();

        vm.startPrank(alice);
        clearingHouse.openPosition(M6, true, 2e18, 0, ts);
        clearingHouse.openPosition(C6, true, 3, 0, ts);
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        uint256 keep = (reserved + UNIT6_X18 - 1) / UNIT6_X18;
        clearingHouse.withdraw(address(usdc6), vault.balanceOf(alice, address(usdc6)) - keep);
        vm.stopPrank();

        assertEq(vault.lossIndex(address(usdc6)), 1e27, "RAY lossIndex");
        assertGe(
            vault.getTokenValueX18(address(usdc6), vault.balanceOf(alice, address(usdc6))),
            clearingHouse._totalReservedMargin(alice),
            "fully backed after max withdrawal"
        );
        assertFalse(clearingHouse.isLiquidatable(alice, C6), "3-wei dust long healthy");
        assertFalse(clearingHouse.isLiquidatable(alice, M6), "sibling M6 healthy");

        // With no free unit the fee cannot be paid, and the sibling's backing is not taken.
        uint256 bal = vault.balanceOf(alice, address(usdc6));
        if (bal * UNIT6_X18 < clearingHouse._totalReservedMargin(alice) + UNIT6_X18 - 2) {
            vm.prank(alice);
            vm.expectRevert(ClearingHouse.InsufficientQuoteCollateral.selector);
            clearingHouse.closePosition(C6, 3, 0, ts);
            assertEq(vault.balanceOf(alice, address(usdc6)), bal, "sibling backing untouched");
        }

        // With the fee's one unit free, the close takes that unit and nothing for the PnL charge.
        vm.startPrank(alice);
        usdc6.approve(address(vault), 1);
        clearingHouse.deposit(address(usdc6), 1);
        vm.stopPrank();
        bal = vault.balanceOf(alice, address(usdc6));
        vm.prank(alice);
        clearingHouse.closePosition(C6, 3, 0, ts);
        assertEq(clearingHouse.getPosition(alice, C6).size, 0, "dust long closed");
        assertEq(bal - vault.balanceOf(alice, address(usdc6)), 1, "only the fee unit debited");
        assertFalse(clearingHouse.isLiquidatable(alice, M6), "sibling M6 healthy");
    }
}
