// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ICollateralVault} from "../../../src/Interfaces/ICollateralVault.sol";
import {RegressionBase} from "./RegressionBase.sol";
import {ClearingHouse} from "../../../src/ClearingHouse.sol";

/// @notice Found by the invariant campaign (FUNDED 1024x200 at 1dbb6cc, seed
///         0x69390d9d0d80b61319165e165f01541b47653483cff7a24e1b1f8fe4d10be7a2): VIEW-MIRROR,
///         "isLiquidatable true but liquidate reverted NotLiquidatable". Campaign state: a BTC long on
///         m1 with margin 2,355e18, the account's USDC balance 1,014.9 USDC with USDC at 0.8 (balance
///         value below the reserved margin), unrealized profit large (margin ratio 52.9%).
///
/// isLiquidatable is not stable across the settlement it replays. Root cause (line numbers at
/// 1dbb6cc): ClearingHouseLogic._chargeFunding (src/ClearingHouseLogic.sol:700-725) caps a funding
/// or holding-fee debit in value at the quote token's oracle price (_unowedBacking/_capX18, :707-708)
/// but pays it in token units at par (_pnlToQuoteUnits, :710). Below par, each pass therefore spends
/// fewer tokens than the account holds and carries the rest as funding debt. settleAccountFunding
/// (:112-137) runs one pass and one retry. ClearingHouseViews.settledMargin (:245) replays exactly
/// that, finds debt left, and ClearingHouse._isLiquidatable reports the position liquidatable. But
/// liquidate settles first and re-checks (src/ClearingHouse.sol:735-736): the view then replays the
/// next settlement's pass and retry, which pay the carried debt from the tokens still held. debtLeft
/// is 0, the position (in profit) is not liquidatable, and liquidate reverts NotLiquidatable.
/// So a keeper acting on isLiquidatable reverts, and the account carries funding debt (here
/// 1,218e18 of value) while holding enough tokens to pay it at par (26,929 USDC), until enough
/// settlements happen. The same instability also lets isLiquidatable flip on any settleFunding call
/// by anyone.
///
/// Classification: real bug, low (view/settlement inconsistency under a quote-token depeg; keeper
/// calls revert and UIs misreport the position; no loss of funds, and liquidate's own re-check
/// prevents a wrongful liquidation). A fix is to cap the debit in tokens consistently (convert the
/// value cap at the oracle price, or retry until no progress), or to have the view and liquidate
/// agree on the number of passes.
///
/// Status: fails at 1dbb6cc; passes from 013f1e7 (_chargeFunding and settledMargin's replay cap the
/// debit in tokens at the balance's own rate).
contract LiquidatableViewNotStableAcrossSettlementTest is RegressionBase {
    function test_isLiquidatable_matchesLiquidateAfterSettlement() public {
        address a = sys.traders[0];

        // 1. A goes long m0 (ETH, holding fee 10%/yr) near its maximum leverage.
        uint256 size;
        for (size = 140e18; size > 0; size -= 2e18) {
            vm.prank(a);
            try sys.ch.openPosition(sys.ids[0], true, uint128(size), 0, block.timestamp) {
                break;
            } catch {}
        }
        assertGt(size, 0, "A opened");
        _restore(0);

        // 2. ETH's index rises 30%: A is well in profit. The arbitrageur, short from restoring, is
        //    margined first so it can restore the mark again (no funding flows with mark == index).
        vm.prank(sys.arb);
        sys.ch.addMargin(sys.ids[0], 400_000e18);
        _setIndex(0, 2_600e18);
        _restore(0);

        // 3. USDC backs margin at 0.05 (a 95% haircut): A's balance value is far below its reserved
        //    margin.
        ICollateralVault.CollateralConfig memory cfg = sys.vault.getConfig(address(sys.tok[0]));
        cfg.haircutBps = 9_500;
        vm.prank(sys.admin);
        sys.vault.setCollateralParams(address(sys.tok[0]), cfg);

        // 4. The holding fee accrues for 1500 hours (the vAMM accrues at most one hour per update;
        //    another account's settlement pokes it): more than one settlement (a pass and a retry, each
        //    paying at most the balance's value, in tokens at par) can pay, less than two can.
        for (uint256 h = 0; h < 1500; h++) {
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            sys.ch.settleFunding(sys.ids[0], sys.traders[2]);
        }
        vm.roll(vm.getBlockNumber() + 1);

        bool viewLiq = sys.ch.isLiquidatable(a, sys.ids[0]);
        emit log_named_string("isLiquidatable before settlement", viewLiq ? "true" : "false");

        // isLiquidatable must say what liquidate (which settles first) will find.
        uint256 snap = vm.snapshotState();
        sys.ch.settleFunding(sys.ids[0], a);
        bool afterSettle = sys.ch.isLiquidatable(a, sys.ids[0]);
        emit log_named_string("isLiquidatable after settlement", afterSettle ? "true" : "false");
        emit log_named_uint("funding debt after settlement", sys.ch.getPosition(a, sys.ids[0]).fundingDebt);
        emit log_named_uint("margin after settlement", sys.ch.getPosition(a, sys.ids[0]).margin);
        emit log_named_uint("balance after settlement", sys.vault.balanceOf(a, address(sys.tok[0])));
        vm.revertToState(snap);

        // At 1dbb6cc the view reported A liquidatable here and liquidate reverted NotLiquidatable.
        assertEq(afterSettle, viewLiq, "isLiquidatable changed across the settlement it replays");

        // A keeper acting on the view: liquidate (which settles first) agrees with it.
        uint256 full = _size(a, 0);
        vm.prank(sys.keeper);
        try sys.ch.liquidate(a, sys.ids[0], uint128(full), 0) {
            assertTrue(viewLiq, "liquidated though the view said not liquidatable");
        } catch (bytes memory err) {
            if (viewLiq) {
                assertTrue(bytes4(err) != ClearingHouse.NotLiquidatable.selector, "isLiquidatable true but liquidate reverted NotLiquidatable");
            }
        }
        // One settlement is final: it leaves no funding debt while the account still holds tokens
        // its cap allows it to spend (the debit is capped in tokens at the balance's own rate).
        sys.ch.settleFunding(sys.ids[0], a);
        uint256 debt1 = sys.ch.getPosition(a, sys.ids[0]).fundingDebt;
        uint256 bal1 = sys.vault.balanceOf(a, address(sys.tok[0]));
        sys.ch.settleFunding(sys.ids[0], a);
        assertEq(sys.vault.balanceOf(a, address(sys.tok[0])), bal1, "a second settlement paid more");
        assertEq(sys.ch.getPosition(a, sys.ids[0]).fundingDebt, debt1, "a second settlement changed the debt");
    }
}
