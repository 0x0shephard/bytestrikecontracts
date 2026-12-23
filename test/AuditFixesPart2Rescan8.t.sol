// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "test/BaseTest.sol";
import {FeeRouter} from "src/FeeRouter.sol";
import {InsuranceFund} from "src/InsuranceFund.sol";
import {ClearingHouse} from "src/ClearingHouse.sol";
import {IMarketRegistry} from "src/Interfaces/IMarketRegistry.sol";
import {vAMM} from "src/vAMM.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Finding 8: the registry refuses a fee router bound to another clearing house, and fees
///         pending on a route that cannot be pushed can be moved to a valid one.
contract AuditFixesPart2Rescan8Test is BaseTest {
    function _router(address ch) internal returns (FeeRouter) {
        vm.mockCall(address(insuranceFund), abi.encodeCall(InsuranceFund.clearinghouse, ()), abi.encode(ch));
        FeeRouter r = new FeeRouter(
            address(usdc), address(insuranceFund), treasury, ch, FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS
        );
        vm.clearMockedCalls();
        return r;
    }

    function test_SetMarketParams_RejectsRouterOfAnotherClearingHouse() public {
        vm.startPrank(admin);
        FeeRouter wrongRouter = _router(makeAddr("otherClearingHouse"));
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        vm.expectRevert(bytes("FeeRouter CH mismatch"));
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(wrongRouter), address(insuranceFund));
        vm.stopPrank();
    }

    function test_AddMarket_RejectsRouterOfAnotherClearingHouse() public {
        vm.startPrank(admin);
        FeeRouter wrongRouter = _router(makeAddr("otherClearingHouse"));
        IMarketRegistry.Market memory m = marketRegistry.getMarket(ETH_PERP);
        vAMM impl = new vAMM();
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (address(clearingHouse), m.oracle, INITIAL_ETH_PRICE, INITIAL_BASE_RESERVE, LIQUIDITY_INDEX, 0, 100, 1e18)
        );
        m.vamm = address(new ERC1967Proxy(address(impl), init));
        vAMM(m.vamm).setRegistry(address(marketRegistry));
        vm.expectRevert(bytes("FeeRouter CH mismatch"));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: keccak256("OTHER-PERP"),
                vamm: m.vamm,
                oracle: m.oracle,
                baseAsset: m.baseAsset,
                quoteToken: m.quoteToken,
                baseUnit: m.baseUnit,
                feeBps: m.feeBps,
                feeRouter: address(wrongRouter),
                insuranceFund: m.insuranceFund
            })
        );
        vm.stopPrank();
    }

    function test_ReroutePendingFees_MovesStrandedFeesToAValidRouter() public {
        // A router bound to another clearing house, as a market registered before the registry check
        // could still name: every push to it fails and the fee stays pending under its key.
        vm.startPrank(admin);
        FeeRouter wrongRouter = _router(makeAddr("otherClearingHouse"));
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        // The fund accepts the router, so the pairing checks pass and only the binding is wrong
        insuranceFund.setFeeRouter(address(wrongRouter), true);
        vm.stopPrank();
        vm.mockCall(address(wrongRouter), abi.encodeWithSignature("clearinghouse()"), abi.encode(address(clearingHouse)));
        vm.prank(admin);
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(wrongRouter), address(insuranceFund));
        vm.clearMockedCalls();

        fundAndDeposit(alice, 10_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        uint256 stranded = clearingHouse.pendingTradeFees(address(wrongRouter), address(usdc));
        assertGt(stranded, 0, "fee was not recorded as pending");
        vm.expectRevert(bytes("FR: not CH"));
        clearingHouse.sweepFees(address(wrongRouter), address(usdc));

        // Only the owner can move it, and only to a router this clearing house can push to.
        vm.expectRevert(ClearingHouse.NotAdmin.selector);
        clearingHouse.reroutePendingFees(address(wrongRouter), address(feeRouter), address(usdc));
        FeeRouter alsoWrong = _router(makeAddr("thirdClearingHouse"));
        vm.startPrank(admin);
        vm.expectRevert(ClearingHouse.InvalidFeeRoute.selector);
        clearingHouse.reroutePendingFees(address(wrongRouter), address(alsoWrong), address(usdc));
        clearingHouse.reroutePendingFees(address(wrongRouter), address(feeRouter), address(usdc));
        vm.stopPrank();

        assertEq(clearingHouse.pendingTradeFees(address(wrongRouter), address(usdc)), 0, "old ledger not cleared");
        assertEq(vault.balanceOf(address(wrongRouter), address(usdc)), 0, "old vault claim not moved");
        assertEq(clearingHouse.pendingTradeFees(address(feeRouter), address(usdc)), stranded);
        assertEq(vault.balanceOf(address(feeRouter), address(usdc)), stranded);

        uint256 routerBefore = usdc.balanceOf(address(feeRouter)) + usdc.balanceOf(address(insuranceFund));
        clearingHouse.sweepFees(address(feeRouter), address(usdc));
        assertEq(
            usdc.balanceOf(address(feeRouter)) + usdc.balanceOf(address(insuranceFund)) - routerBefore,
            stranded,
            "stranded fee not delivered"
        );
        assertEq(clearingHouse.pendingTradeFees(address(feeRouter), address(usdc)), 0);
    }
}
