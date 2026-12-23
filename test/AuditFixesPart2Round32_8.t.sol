// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";

// Finding 8, round 32: a fee ledger, or a fund share of it, that a recipient-side transfer fee
// delivers as zero no longer reverts the sweep of a fee router's ledgers. A zero receipt skips the
// router hook, and a fund share the token delivers as zero stays with the treasury.

/// @dev Takes a flat 2 units from every transfer before the recipient receives it.
contract Round32FlatRecipientFeeToken is MockERC20 {
    constructor() MockERC20("Flat", "FLT", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value < 2 ? value : 2;
            super._update(from, address(0), fee);
            super._update(from, to, value - fee);
        } else {
            super._update(from, to, value);
        }
    }
}

contract Round32Finding8DustLedgerTest is Test {
    CollateralVault internal vault;
    Round32FlatRecipientFeeToken internal token;
    InsuranceFund internal fund;
    FeeRouter internal router;
    address internal alice = makeAddr("alice");
    address internal treasury = makeAddr("treasury");

    function setUp() public {
        vault = new CollateralVault();
        // the test plays the ClearingHouse, which must name the vault (CollateralVault.setClearinghouse)
        vm.mockCall(address(this), abi.encodeWithSignature("vault()"), abi.encode(address(vault)));
        vault.setClearinghouse(address(this)); // the test plays the ClearingHouse
        token = new Round32FlatRecipientFeeToken();
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(token),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "FLT"
            })
        );
        fund = new InsuranceFund(address(token), address(this));
        router = new FeeRouter(address(token), address(fund), treasury, address(this), 5000, 5000);
        fund.setFeeRouter(address(router), true);

        token.mint(alice, 10_000);
        vm.prank(alice);
        token.approve(address(vault), type(uint256).max);
        vault.deposit(address(token), 10_000, alice);
    }

    /// @dev The calls of ClearingHouseFunding.sweepFees, trade ledger first, then penalty ledger.
    function sweep(uint256 tradeLedger, uint256 penaltyLedger) external {
        if (tradeLedger > 0) {
            (uint256 received,) = vault.withdrawWithin(address(router), address(token), tradeLedger, address(router));
            router.onTradeFee(received);
        }
        if (penaltyLedger > 0) {
            (uint256 received,) = vault.withdrawWithin(address(router), address(token), penaltyLedger, address(router));
            router.onLiquidationPenalty(received);
        }
    }

    /// @dev A penalty ledger of 2 reaches the router as 0 and does not block the trade ledger.
    function test_ZeroReceiptLedgerDoesNotBlockSweep() public {
        vault.seize(alice, address(router), address(token), 1_002);
        this.sweep(1_000, 2);
        assertEq(vault.balanceOf(address(router), address(token)), 0);
        assertGt(fund.totalReceived(), 0);
    }

    /// @dev A penalty ledger of 6 reaches the router as 4, whose fund share of 2 the token delivers
    ///      as 0: the share stays with the treasury and the sweep goes through.
    function test_ZeroDeliveredFundShareStaysWithTreasury() public {
        vault.seize(alice, address(router), address(token), 1_006);
        uint256 routerBefore = token.balanceOf(address(router));
        this.sweep(1_000, 6);
        assertEq(vault.balanceOf(address(router), address(token)), 0);
        // the trade ledger: 998 received, 499 pulled by the fund (497 arrive)
        assertEq(fund.totalReceived(), 497);
        // the penalty's 4 stay with the treasury: its fund share would have arrived as 0
        assertEq(token.balanceOf(address(router)) - routerBefore, 998 - 499 + 4);
    }

    /// @dev Any fund share the token delivers as zero is kept by the router, on both hooks.
    function test_DustFundSharesOnBothHooks() public {
        vault.seize(alice, address(router), address(token), 12);
        this.sweep(6, 6);
        assertEq(fund.totalReceived(), 0);
        assertEq(token.balanceOf(address(router)), 8);
    }
}
