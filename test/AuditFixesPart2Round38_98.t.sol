// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice addMarket refuses a quote token the ClearingHouse's vault has not registered, so no
///         market id or vAMM can be consumed by a market that could never take a deposit or trade.
contract Round38Finding98Test is BaseTest {
    bytes32 internal constant NEW_MARKET = keccak256("NEW-PERP");

    function _config(address quote) internal returns (IMarketRegistry.AddMarketConfig memory c) {
        InsuranceFund fund = new InsuranceFund(quote, address(clearingHouse));
        FeeRouter router = new FeeRouter(quote, address(fund), treasury, address(clearingHouse), 0, 0);
        MockOracle index = new MockOracle(10e18, 18);
        index.setMarketRegistry(address(marketRegistry));
        bytes memory init =
            abi.encodeCall(vAMM.initialize, (address(clearingHouse), address(index), 10e18, 100e18, 1e24, 0, 100, 1e18));
        vAMM v = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        v.setRegistry(address(marketRegistry));
        c = IMarketRegistry.AddMarketConfig({
            marketId: NEW_MARKET,
            vamm: address(v),
            oracle: address(index),
            baseAsset: address(weth),
            quoteToken: quote,
            baseUnit: 1e18,
            feeBps: 0,
            feeRouter: address(router),
            insuranceFund: address(fund)
        });
    }

    function test_UnregisteredQuoteIsRefused() public {
        vm.startPrank(admin);
        MockERC20 bridged = new MockERC20("Bridged USD", "USDC.e", 6);
        IMarketRegistry.AddMarketConfig memory c = _config(address(bridged));
        vm.expectRevert(bytes("Quote not collateral"));
        marketRegistry.addMarket(c);
        vm.stopPrank();
        assertFalse(marketRegistry.exists(NEW_MARKET), "market id not consumed");
        assertFalse(marketRegistry.vammInUse(c.vamm), "vAMM not consumed");
    }

    function test_RegisteredQuoteIsListed() public {
        vm.startPrank(admin);
        MockERC20 six = new MockERC20("Six", "SIX", 6);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(six),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 100,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC"
            })
        );
        marketRegistry.addMarket(_config(address(six)));
        vm.stopPrank();
        assertTrue(marketRegistry.exists(NEW_MARKET));
    }
}
