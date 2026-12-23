// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {vAMM} from "../src/vAMM.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Finding 60: the registry only lists a market whose vAMM is bound to the registry's own
/// ClearingHouse, so a vAMM initialized with another ClearingHouse cannot consume a market ID.
contract AuditFixesPart2Rescan60Test is BaseTest {
    bytes32 internal constant NEW_MARKET = keccak256("NEW-MARKET");

    function _newVamm(address ch) internal returns (vAMM) {
        vAMM impl = new vAMM();
        return vAMM(address(new ERC1967Proxy(
            address(impl),
            abi.encodeWithSelector(
                vAMM.initialize.selector, ch, address(oracle), INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE, LIQUIDITY_INDEX, VAMM_FEE_BPS, FUNDING_MAX_BPS_PER_HOUR, FUNDING_K
            )
        )));
    }

    function _config(address vamm_) internal view returns (IMarketRegistry.AddMarketConfig memory) {
        return IMarketRegistry.AddMarketConfig({
            marketId: NEW_MARKET,
            vamm: vamm_,
            oracle: address(oracle),
            baseAsset: address(weth),
            quoteToken: address(usdc),
            baseUnit: 1e18,
            feeBps: TRADE_FEE_BPS,
            feeRouter: address(feeRouter),
            insuranceFund: address(insuranceFund)
        });
    }

    function test_VammBoundToAnotherClearingHouseIsRejected() public {
        vm.startPrank(admin);
        // A second ClearingHouse initialized before marketRegistry.setClearingHouse bound clearingHouse
        // (R4-I-10 rejects new ClearingHouse.initialize against an already-bound registry)
        ClearingHouseLogic secondLogic = new ClearingHouseLogic();
        ClearingHouse secondImpl = new ClearingHouse(address(secondLogic), address(new ClearingHouseFunding()));
        vm.mockCall(
            address(marketRegistry),
            abi.encodeWithSelector(IMarketRegistry.clearingHouse.selector),
            abi.encode(address(0))
        );
        ClearingHouse secondCH = ClearingHouse(address(new ERC1967Proxy(
            address(secondImpl),
            abi.encodeWithSelector(ClearingHouse.initialize.selector, address(vault), address(marketRegistry), admin)
        )));
        vm.clearMockedCalls();
        vAMM wrongVamm = _newVamm(address(secondCH));
        wrongVamm.setRegistry(address(marketRegistry));

        // Its fee router and fund are bound to that second ClearingHouse too, so the
        // router, fund, and vAMM agree with each other and every routing check passes: only the
        // registry's own ClearingHouse tells them apart
        InsuranceFund secondFund = new InsuranceFund(address(usdc), address(secondCH));
        IMarketRegistry.AddMarketConfig memory wrongConfig = _config(address(wrongVamm));
        wrongConfig.insuranceFund = address(secondFund);
        wrongConfig.feeRouter = address(new FeeRouter(
            address(usdc), address(secondFund), treasury, address(secondCH),
            FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS
        ));
        secondFund.setFeeRouter(wrongConfig.feeRouter, true);
        vm.expectRevert(bytes("vAMM CH mismatch"));
        marketRegistry.addMarket(wrongConfig);
        assertEq(marketRegistry.getMarket(NEW_MARKET).vamm, address(0), "market ID consumed");

        // The ID is still free for a vAMM bound to the registry's ClearingHouse, and it trades
        vAMM rightVamm = _newVamm(address(clearingHouse));
        rightVamm.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(_config(address(rightVamm)));
        clearingHouse.setRiskParams(
            NEW_MARKET, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS,
            PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();

        fundAndDeposit(alice, 10_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(NEW_MARKET, true, 1e18, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, NEW_MARKET).size, 1e18, "open failed");
    }

    function test_RegistryClearingHouseIsSetOnceAndMustReadTheRegistry() public {
        assertEq(marketRegistry.clearingHouse(), address(clearingHouse));

        vm.startPrank(admin);
        vm.expectRevert(bytes("CH already set"));
        marketRegistry.setClearingHouse(address(clearingHouse));

        // A fresh registry lists nothing until its ClearingHouse is named, and only accepts a
        // ClearingHouse that reads it
        MarketRegistry fresh = new MarketRegistry();
        vm.expectRevert(bytes("CH registry mismatch"));
        fresh.setClearingHouse(address(clearingHouse));
        vm.expectRevert(bytes("CH addr(0)"));
        fresh.setClearingHouse(address(0));
        vm.stopPrank();

        vm.prank(alice);
        vm.expectRevert();
        fresh.setClearingHouse(address(clearingHouse));
    }
}
