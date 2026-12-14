// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {vAMM} from "../src/vAMM.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Finding 68: the registry only pairs a market with a fund that authorizes the ClearingHouse
/// for payouts and, while a fund share is routed, accepts the market's fee router; the fund cannot
/// withdraw either permission while a market depends on it or fees are still booked for the router.
contract AuditFixesPart2Rescan68Test is BaseTest {
    bytes32 internal constant NEW_MARKET = keccak256("NEW-MARKET");

    InsuranceFund internal fundB;
    FeeRouter internal routerB;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        fundB = new InsuranceFund(address(usdc), address(clearingHouse));
        routerB = new FeeRouter(
            address(usdc), address(fundB), treasury, address(clearingHouse), FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS
        );
        vm.stopPrank();
    }

    function _newVamm() internal returns (address) {
        vAMM impl = new vAMM();
        vAMM v = vAMM(address(new ERC1967Proxy(
            address(impl),
            abi.encodeWithSelector(
                vAMM.initialize.selector, address(clearingHouse), address(oracle), INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE, LIQUIDITY_INDEX, VAMM_FEE_BPS, FUNDING_MAX_BPS_PER_HOUR, FUNDING_K
            )
        )));
        v.setRegistry(address(marketRegistry));
        return address(v);
    }

    function _config(address vamm_, address router, address fund)
        internal
        view
        returns (IMarketRegistry.AddMarketConfig memory)
    {
        return IMarketRegistry.AddMarketConfig({
            marketId: NEW_MARKET,
            vamm: vamm_,
            oracle: address(oracle),
            baseAsset: address(weth),
            quoteToken: address(usdc),
            baseUnit: 1e18,
            feeBps: TRADE_FEE_BPS,
            feeRouter: router,
            insuranceFund: fund
        });
    }

    function test_RegistryRequiresPayoutAuthorization() public {
        vm.startPrank(admin);
        fundB.setFeeRouter(address(routerB), true);
        fundB.setAuthorized(address(clearingHouse), false); // no market uses fundB yet

        vm.expectRevert(bytes("IF: CH not authorized"));
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(routerB), address(fundB));
        address newVamm = _newVamm();
        vm.expectRevert(bytes("IF: CH not authorized"));
        marketRegistry.addMarket(_config(newVamm, address(routerB), address(fundB)));

        // A fund recorded for another ClearingHouse cannot be paired either
        InsuranceFund foreign = new InsuranceFund(address(usdc), address(0));
        foreign.setAuthorized(address(clearingHouse), true);
        vm.expectRevert(bytes("IF: CH record mismatch"));
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(routerB), address(foreign));

        fundB.setAuthorized(address(clearingHouse), true);
        marketRegistry.addMarket(_config(newVamm, address(routerB), address(fundB)));
        vm.stopPrank();
        assertEq(marketRegistry.fundMarketCount(address(fundB)), 1);
        assertEq(marketRegistry.fundRouterMarketCount(address(fundB), address(routerB)), 1);
    }

    function test_RegistryRequiresRouterPermissionForAPositiveSplit() public {
        vm.startPrank(admin);
        // routerB sends a share to fundB, which does not accept it yet
        vm.expectRevert(bytes("IF: router not authorized"));
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(routerB), address(fundB));
        address newVamm = _newVamm();
        vm.expectRevert(bytes("IF: router not authorized"));
        marketRegistry.addMarket(_config(newVamm, address(routerB), address(fundB)));

        // A treasury-only router needs no permission; enabling a share later does
        routerB.setSplits(0, 0);
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(routerB), address(fundB));
        vm.expectRevert(bytes("FR: fund does not accept router"));
        routerB.setSplits(FEE_TO_INSURANCE_BPS, 0);
        vm.expectRevert(bytes("FR: fund does not accept router"));
        routerB.setSplits(0, FEE_TO_INSURANCE_BPS);
        fundB.setFeeRouter(address(routerB), true);
        routerB.setSplits(FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS);
        vm.stopPrank();
    }

    function test_FundKeepsClearingHouseAuthorizedWhileAMarketUsesIt() public {
        assertEq(marketRegistry.fundMarketCount(address(insuranceFund)), 1);
        vm.startPrank(admin);
        vm.expectRevert(bytes("IF: fund in use"));
        insuranceFund.setAuthorized(address(clearingHouse), false);

        // Other callers can still be revoked
        insuranceFund.setAuthorized(alice, true);
        insuranceFund.setAuthorized(alice, false);

        // Once the market has moved to an authorized replacement, the old fund can revoke
        fundB.setFeeRouter(address(routerB), true);
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(routerB), address(fundB));
        assertEq(marketRegistry.fundMarketCount(address(insuranceFund)), 0);
        assertEq(marketRegistry.fundMarketCount(address(fundB)), 1);
        insuranceFund.setAuthorized(address(clearingHouse), false);
        assertFalse(insuranceFund.isAuthorized(address(clearingHouse)));

        vm.expectRevert(bytes("IF: fund in use"));
        fundB.setAuthorized(address(clearingHouse), false);
        vm.stopPrank();
    }

    function test_FundKeepsRouterWhileAMarketRoutesAShareThroughIt() public {
        vm.startPrank(admin);
        vm.expectRevert(bytes("IF: router in use"));
        insuranceFund.setFeeRouter(address(feeRouter), false);

        // With no fund share the permission is not needed and can be withdrawn
        feeRouter.setSplits(0, 0);
        insuranceFund.setFeeRouter(address(feeRouter), false);
        vm.expectRevert(bytes("FR: fund does not accept router"));
        feeRouter.setSplits(FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS);
        vm.stopPrank();
    }

    function test_FundKeepsRouterUntilItsPendingFeesAreSwept() public {
        // A trade whose fee cannot be pushed (withdrawals paused) leaves the fee booked for the router
        vm.prank(admin);
        vault.setPause(address(usdc), false, true);
        fundAndDeposit(alice, 10_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        uint256 pending = clearingHouse.pendingTradeFees(address(feeRouter), address(usdc));
        assertGt(pending, 0, "fee should be pending");

        vm.startPrank(admin);
        // The market moves to a new pair; the old router still has fees to deliver to the old fund
        fundB.setFeeRouter(address(routerB), true);
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(routerB), address(fundB));
        assertEq(marketRegistry.fundRouterMarketCount(address(insuranceFund), address(feeRouter)), 0);
        vm.expectRevert(bytes("IF: router in use"));
        insuranceFund.setFeeRouter(address(feeRouter), false);

        vault.setPause(address(usdc), false, false);
        vm.stopPrank();
        uint256 receivedBefore = insuranceFund.totalReceived();
        clearingHouse.sweepFees(address(feeRouter), address(usdc));
        assertEq(insuranceFund.totalReceived(), receivedBefore + pending * FEE_TO_INSURANCE_BPS / 10_000);

        vm.prank(admin);
        insuranceFund.setFeeRouter(address(feeRouter), false);
        assertFalse(insuranceFund.isRouter(address(feeRouter)));
    }

    function test_RouterCannotPointAtAFundThatRefusesIt() public {
        vm.startPrank(admin);
        InsuranceFund fundC = new InsuranceFund(address(usdc), address(clearingHouse));
        vm.expectRevert(bytes("FR: fund does not accept router"));
        routerB.setInsuranceFund(address(fundC));
        fundC.setFeeRouter(address(routerB), true);
        routerB.setInsuranceFund(address(fundC));
        assertEq(routerB.insuranceFund(), address(fundC));
        vm.stopPrank();
    }
}
