// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {vAMM} from "../src/vAMM.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Finding 69: a market's fee router must send its fund share to the market's own insurance
/// fund, and a router that a registered market uses cannot be pointed at another fund.
contract AuditFixesPart2Rescan69Test is BaseTest {
    bytes32 internal constant NEW_MARKET = keccak256("NEW-MARKET");

    InsuranceFund internal fundB;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        // A second fund on the same token that also accepts the market's router
        fundB = new InsuranceFund(address(usdc), address(clearingHouse));
        fundB.setFeeRouter(address(feeRouter), true);
        vm.stopPrank();
    }

    function test_RegistryRejectsARouterThatFeedsAnotherFund() public {
        vm.startPrank(admin);
        // feeRouter sends its share to insuranceFund, not to fundB
        vm.expectRevert(bytes("FeeRouter fund mismatch"));
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(feeRouter), address(fundB));

        vAMM impl = new vAMM();
        vAMM v = vAMM(address(new ERC1967Proxy(
            address(impl),
            abi.encodeWithSelector(
                vAMM.initialize.selector, address(clearingHouse), address(oracle), INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE, LIQUIDITY_INDEX, VAMM_FEE_BPS, FUNDING_MAX_BPS_PER_HOUR, FUNDING_K
            )
        )));
        v.setRegistry(address(marketRegistry));
        IMarketRegistry.AddMarketConfig memory config = IMarketRegistry.AddMarketConfig({
            marketId: NEW_MARKET,
            vamm: address(v),
            oracle: address(oracle),
            baseAsset: address(weth),
            quoteToken: address(usdc),
            baseUnit: 1e18,
            feeBps: TRADE_FEE_BPS,
            feeRouter: address(feeRouter),
            insuranceFund: address(fundB)
        });
        vm.expectRevert(bytes("FeeRouter fund mismatch"));
        marketRegistry.addMarket(config);

        config.insuranceFund = address(insuranceFund);
        marketRegistry.addMarket(config);
        vm.stopPrank();
        assertEq(marketRegistry.routerMarketCount(address(feeRouter)), 2);
        assertEq(feeRouter.liveMarketCount(), 2);
    }

    function test_LiveRouterCannotBeRetargeted() public {
        assertEq(feeRouter.liveMarketCount(), 1);
        vm.prank(admin);
        vm.expectRevert(bytes("FR: router in use"));
        feeRouter.setInsuranceFund(address(fundB));
        assertEq(feeRouter.insuranceFund(), address(insuranceFund));
    }

    function test_DestinationRotatesByMovingTheMarketToANewPair() public {
        vm.startPrank(admin);
        FeeRouter routerB = new FeeRouter(
            address(usdc), address(fundB), treasury, address(clearingHouse), FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS
        );
        fundB.setFeeRouter(address(routerB), true);
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(routerB), address(fundB));
        vm.stopPrank();
        assertEq(marketRegistry.routerMarketCount(address(feeRouter)), 0);
        assertEq(marketRegistry.routerMarketCount(address(routerB)), 1);

        // Fees now build the fund the market's losses are drawn from
        uint256 oldReceived = insuranceFund.totalReceived();
        uint256 newReceived = fundB.totalReceived();
        fundAndDeposit(alice, 10_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        assertGt(fundB.totalReceived(), newReceived, "market fund received no fee share");
        assertEq(insuranceFund.totalReceived(), oldReceived, "old fund still receives fees");

        // The router no market uses can be retargeted again; the live one cannot
        vm.startPrank(admin);
        feeRouter.setInsuranceFund(address(fundB));
        vm.expectRevert(bytes("FR: router in use"));
        routerB.setInsuranceFund(address(insuranceFund));
        vm.stopPrank();
    }
}
