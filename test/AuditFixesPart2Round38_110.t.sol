// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {BaseTest} from "./BaseTest.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";

/// @dev Burns 1% of every transfer from the amount the recipient receives.
contract Round38_110FeeToken is MockERC20 {
    constructor() MockERC20("Fee1", "FEE1", 18) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value / 100;
            super._update(from, address(0), fee);
            value -= fee;
        }
        super._update(from, to, value);
    }
}

/// @notice Audit finding 110, round 38: events carry the executed values.
contract Round38Finding110Test is BaseTest {
    bytes32 internal constant FUNDING_POKED =
        keccak256("FundingPoked(uint256,uint256,uint256,uint256,uint64,int256)");
    bytes32 internal constant POSITION_OPENED =
        keccak256("PositionOpened(address,bytes32,bool,uint128,uint256,uint256)");
    bytes32 internal constant COLLATERAL_DEPOSITED = keccak256("CollateralDeposited(address,address,uint256)");

    /// 1. While shorts pay longs, FundingPoked reports a negative funding delta, not 0.
    function test_FundingPokedReportsShortPay() public {
        fundAndDeposit(alice, 10_000e18);
        fundAndDeposit(bob, 10_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 20e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        // No index publish in between: a publish accrues funding before the poke would.
        skipTime(1 hours);
        vm.recordLogs();
        vm.prank(address(clearingHouse));
        vamm.pokeFunding();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(vamm) && logs[i].topics[0] == FUNDING_POKED) {
                (,,,,, int256 delta) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint64, int256));
                assertLt(delta, 0, "short-pay delta not reported");
                found = true;
            }
        }
        assertTrue(found);
    }

    /// 2. An open the reserve floor clamps reports the filled size.
    function test_PositionOpenedReportsFilledSize() public {
        fundAndDeposit(alice, 10_000e18);
        (uint256 x,) = getReserves();
        forceMinReserves(x - 1e18, 0);
        vm.recordLogs();
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        assertEq(getPosition(alice).size, 1e18);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(clearingHouse) && logs[i].topics[0] == POSITION_OPENED) {
                (, uint128 size,,) = abi.decode(logs[i].data, (bool, uint128, uint256, uint256));
                assertEq(size, 1e18, "requested size reported");
                found = true;
            }
        }
        assertTrue(found);
    }

    /// 3. A deposit of a fee-on-transfer token reports what the vault credited.
    function test_CollateralDepositedReportsCredited() public {
        Round38_110FeeToken fee = new Round38_110FeeToken();
        vm.prank(admin);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(fee),
                baseUnit: 1e18,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC"
            })
        );
        fee.mint(alice, 1_000e18);
        vm.startPrank(alice);
        fee.approve(address(vault), 1_000e18);
        vm.recordLogs();
        clearingHouse.deposit(address(fee), 1_000e18);
        vm.stopPrank();
        assertEq(vault.balanceOf(alice, address(fee)), 990e18);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(clearingHouse) && logs[i].topics[0] == COLLATERAL_DEPOSITED) {
                assertEq(abi.decode(logs[i].data, (uint256)), 990e18, "requested amount reported");
                found = true;
            }
        }
        assertTrue(found);
    }
}
