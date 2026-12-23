// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {AdminHandoverRules} from "../src/Libraries/AdminHandoverRules.sol";

/// @dev Reports whatever the registry asks for, like the auditor's stub router and fund.
contract Round38_107Stub {
    address public quoteToken;
    address public clearinghouse;
    address public insuranceFund;
    uint16 public tradeToFundBps;
    uint16 public liqToFundBps;

    constructor(address quote, address ch) {
        quoteToken = quote;
        clearinghouse = ch;
        insuranceFund = address(this);
    }

    function isAuthorized(address) external pure returns (bool) {
        return true;
    }

    function isRouter(address) external pure returns (bool) {
        return true;
    }
}

/// @notice PARAM_ADMIN_ROLE can change only a market's fee rate; rotating its fee router or insurance
///         fund needs the (active) default admin.
contract Round38Finding107Test is BaseTest {
    address internal paramAdmin = makeAddr("paramAdmin");

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), paramAdmin);
        // the default admin also holds the parameter role, so the handover test isolates the routing gate
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        vm.stopPrank();
    }

    /// The auditor's attack: a parameter key points a live market at stub contracts.
    function test_ParamAdminCannotRedirectToStubs() public {
        Round38_107Stub stub = new Round38_107Stub(address(usdc), address(clearingHouse));
        bytes32 role = marketRegistry.DEFAULT_ADMIN_ROLE();
        vm.prank(paramAdmin);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, paramAdmin, role));
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(stub), address(stub));
        assertEq(marketRegistry.getMarket(ETH_PERP).feeRouter, address(feeRouter), "routing unchanged");
    }

    /// The parameter key still sets the fee rate.
    function test_ParamAdminSetsFeeRate() public {
        vm.prank(paramAdmin);
        marketRegistry.setMarketParams(ETH_PERP, 25, address(feeRouter), address(insuranceFund));
        assertEq(marketRegistry.getMarket(ETH_PERP).feeBps, 25);
    }

    /// The default admin rotates the pair, but not while a default admin handover is pending.
    function test_DefaultAdminRotatesRoutingOutsideHandover() public {
        vm.startPrank(admin);
        InsuranceFund fund2 = new InsuranceFund(address(usdc), address(clearingHouse));
        FeeRouter router2 = new FeeRouter(address(usdc), address(fund2), treasury, address(clearingHouse), 0, 0);

        // a transfer starts only once the admin holds no other registry role (issue 30)
        marketRegistry.revokeRole(marketRegistry.MARKET_ADMIN_ROLE(), admin);
        marketRegistry.revokeRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.revokeRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), admin);
        marketRegistry.beginDefaultAdminTransfer(makeAddr("newAdmin"));
        vm.expectRevert(AdminHandoverRules.AdminHandoverPending.selector);
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(router2), address(fund2));
        marketRegistry.cancelDefaultAdminTransfer();
        vm.warp(block.timestamp + marketRegistry.HANDOVER_CANCEL_DELAY() + 2 days);

        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(router2), address(fund2));
        vm.stopPrank();
        assertEq(marketRegistry.getMarket(ETH_PERP).feeRouter, address(router2));
        assertEq(marketRegistry.getMarket(ETH_PERP).insuranceFund, address(fund2));
    }

    /// An account with neither role is refused outright.
    function test_StrangerRefused() public {
        address stranger = makeAddr("stranger");
        bytes32 role = marketRegistry.PARAM_ADMIN_ROLE();
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, role));
        marketRegistry.setMarketParams(ETH_PERP, 25, address(feeRouter), address(insuranceFund));
    }
}
