// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice A market can only be pointed at a fee router that routes the market's quote token, so trade
/// fees and liquidation-penalty shares never leave the vault for a router that can neither split nor
/// withdraw them
contract AuditFixesPart2Review27dTest is BaseTest {
    bytes32 internal constant ETH2_PERP = keccak256("ETH2-PERP");

    MockERC20 internal usdc6;
    FeeRouter internal otherRouter;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        // A fee router built for a 6-decimal stablecoin
        usdc6 = new MockERC20("USD Coin 6", "USDC6", 6);
        // Its fund holds the same token (FeeRouter requires it)
        otherRouter = new FeeRouter(
            address(usdc6),
            address(new InsuranceFund(address(usdc6), address(clearingHouse))),
            treasury,
            address(clearingHouse),
            FEE_TO_INSURANCE_BPS,
            FEE_TO_INSURANCE_BPS
        );
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        vm.stopPrank();
        assertTrue(otherRouter.quoteToken() != marketRegistry.getMarket(ETH_PERP).quoteToken, "tokens match");
    }

    function _newVamm(MockOracle index2) internal returns (vAMM v) {
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(index2),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        v = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        v.setRegistry(address(marketRegistry));
    }

    function _config(address vamm_, address oracle_, address router)
        internal
        view
        returns (IMarketRegistry.AddMarketConfig memory)
    {
        return IMarketRegistry.AddMarketConfig({
            marketId: ETH2_PERP,
            vamm: vamm_,
            oracle: oracle_,
            baseAsset: address(weth),
            quoteToken: address(usdc),
            baseUnit: 1e18,
            feeBps: TRADE_FEE_BPS,
            feeRouter: router,
            insuranceFund: address(insuranceFund)
        });
    }

    function test_SetMarketParams_RejectsRouterWithOtherQuoteToken() public {
        vm.prank(admin);
        vm.expectRevert(bytes("FeeRouter quote mismatch"));
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(otherRouter), address(insuranceFund));
        assertEq(marketRegistry.getMarket(ETH_PERP).feeRouter, address(feeRouter), "router changed");

        // Trades keep routing their fees through the market's own router, so nothing is stranded
        uint256 fundReceivedBefore = insuranceFund.totalReceived();
        fundAndDeposit(alice, 10_000 * USDC_UNIT);
        openLongPosition(alice, 1e18, 0);
        openLongPosition(alice, 1e18, 0);
        assertEq(usdc.balanceOf(address(otherRouter)), 0, "fee stranded in the other router");
        assertGt(insuranceFund.totalReceived(), fundReceivedBefore, "fund received no share");
    }

    function test_SetMarketParams_AcceptsRouterWithSameQuoteToken() public {
        vm.startPrank(admin);
        FeeRouter usdcRouter = new FeeRouter(
            address(usdc),
            address(insuranceFund),
            treasury,
            address(clearingHouse),
            FEE_TO_INSURANCE_BPS,
            FEE_TO_INSURANCE_BPS
        );
        insuranceFund.setFeeRouter(address(usdcRouter), true); // the fund must accept the router (audit finding 68)
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(usdcRouter), address(insuranceFund));
        vm.stopPrank();
        assertEq(marketRegistry.getMarket(ETH_PERP).feeRouter, address(usdcRouter), "router not set");
    }

    function test_AddMarket_RejectsRouterWithOtherQuoteToken() public {
        vm.startPrank(admin);
        MockOracle index2 = new MockOracle(INITIAL_ETH_PRICE, 18);
        vAMM v = _newVamm(index2);
        vm.expectRevert(bytes("FeeRouter quote mismatch"));
        marketRegistry.addMarket(_config(address(v), address(index2), address(otherRouter)));

        // The same market with a router for its quote token lists fine
        marketRegistry.addMarket(_config(address(v), address(index2), address(feeRouter)));
        vm.stopPrank();
        assertEq(marketRegistry.getMarket(ETH2_PERP).feeRouter, address(feeRouter), "market not listed");
    }
}
