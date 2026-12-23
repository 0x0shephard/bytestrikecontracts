// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RegressionBase} from "./RegressionBase.sol";
import {IClearingHouse} from "../../../src/Interfaces/IClearingHouse.sol";

/// @notice Found by the invariant campaign, terminal SOLV-6 "unwind stuck", twice:
///         - FUNDED 64x100 at f9551fb: trader 4 short on m0, margin 12,765e18, vault balance 0 after
///           socializations, not liquidatable, every close reverting InsufficientQuoteCollateral
///           (0x1410a475);
///         - NOGAP 256x200 at 1dbb6cc, with no socialization at all: trader 0 short 104 ETH on m0
///           (margin 43,712e18) and short 16 BTC on m1 (margin 121,241e18), balance 184,760 USDC,
///           underbacked only because the quote price had moved below par (quotePrice action), not
///           liquidatable; partial and full closes all reverting InsufficientQuoteCollateral.
///
/// Once an account's balance value falls below the margin reserved by its positions (value V <
/// reserved R), after a socialization or a quote-token depeg, a voluntary reduction on a market with
/// a fee passes only if that one trade lifts V back to at least R + fee (the released slice margin
/// plus the realized profit must cover the whole deficit). A small reduction of a healthy, profitable
/// position reverts InsufficientQuoteCollateral, though it realizes a profit and raises V / R. A full
/// close reverts the same way while the account's other positions on the token stay underbacked (the
/// NOGAP case), or when its slippage makes the fill a loss the backing cannot pay. The ways out are
/// a fresh deposit (refused after a wipe-out, which pauses deposits until the book is closed), a
/// quote price recovery, or waiting until the position becomes liquidatable.
///
/// Root cause: src/ClearingHouseLogic.sol:418-434 (at 1dbb6cc). The fee check of a pure reduction
/// calls _ensureAvailableCollateral(account, tradeFee, ...) at :433 (defined at :869-879), which
/// requires V >= R + owed penalty shares + fee. For an underbacked account that fails whatever the
/// fee, unless the one reduction restores full backing. The comment's intent ("A pure reduction
/// checks only its fee, so de-risking is not blocked") breaks exactly when de-risking matters most.
/// The fee could be paid from the realized profit, or the check could require only that V / R not
/// fall, as the loss path already does with BackingRatioLowered (:411-415).
/// In the regression: V = 24,758e18 against R = 28,755e18 after a 16% socialization, with the short in
/// profit at the index (entry 1906.6, index 1700) and not liquidatable. A 5% reduction reverts.
///
/// Classification: real bug, medium (liveness of de-risking for underbacked accounts, the accounts that
/// most need it; after a wipe-out pauses deposits and the admin waits for the book to close, such a
/// position is stuck until the price moves against it).
///
/// Status: fails at f9551fb and 1dbb6cc; passes from a27eb96 (an underbacked
/// pure reduction passes if, after its fee is taken from the balance, value / reserved does not fall).
contract UnderbackedReductionBlockedTest is RegressionBase {
    function test_underbackedAccount_canReduceProfitablePosition() public {
        address usdc = address(sys.tok[0]);
        address a = sys.traders[0];

        // A small pool, so the losers' shortfall cuts every USDC balance by about a quarter: the idle
        // depositor and trader 5 withdraw; the arbitrageur keeps 600k for restoring marks.
        _withdrawAll(sys.depositor);
        _withdrawAll(sys.traders[5]);
        vm.prank(sys.arb);
        sys.ch.withdraw(usdc, 19_400_000e6);

        // 1. A shorts m0 (ETH) close to its maximum leverage: nearly its whole balance is reserved.
        uint256 size;
        for (size = 140e18; size > 0; size -= 2e18) {
            vm.prank(a);
            try sys.ch.openPosition(sys.ids[0], false, uint128(size), 0, block.timestamp) {
                break;
            } catch {}
        }
        assertGt(size, 0, "A opened");
        _restore(0);

        // ETH's index falls 15%: A's short is well in profit at the index.
        _setIndex(0, 1_700e18);
        _restore(0);

        // 2. Three 5 BTC longs on m1 go bankrupt on a -40% owner gap and are liquidated with the mark
        //    restored; the fund is empty, so their losses are socialized over every USDC balance.
        for (uint256 i = 1; i <= 3; i++) {
            vm.prank(sys.traders[i]);
            sys.ch.openPosition(sys.ids[1], true, 5e18, 0, block.timestamp);
            _restore(1);
        }
        _setIndex(1, 18_000e18);
        _restore(1);
        for (uint256 i = 1; i <= 3; i++) {
            // the largest part whose fill stays inside the band (halving), the mark restored after each
            for (uint256 k = 0; k < 20 && _size(sys.traders[i], 1) != 0; k++) {
                uint256 part = _size(sys.traders[i], 1);
                for (; part != 0; part /= 2) {
                    vm.prank(sys.keeper);
                    try sys.ch.liquidate(sys.traders[i], sys.ids[1], uint128(part), 0) {
                        vm.roll(vm.getBlockNumber() + 1);
                        break;
                    } catch {}
                }
                _restore(1);
            }
            assertEq(_size(sys.traders[i], 1), 0, "loser liquidated");
        }
        emit log_named_uint("USDC loss index", sys.vault.lossIndex(usdc));

        // A is now underbacked (balance value V well below its reserved margin R), but healthy and in
        // profit at the index.
        IClearingHouse.PositionView memory p = sys.ch.getPosition(a, sys.ids[0]);
        uint256 value = sys.vault.balanceOf(a, usdc) * 1e12 * 99 / 100; // 1% haircut
        emit log_named_uint("A balance value V (1e18)", value);
        emit log_named_uint("A reserved margin R (1e18)", p.margin);
        emit log_named_uint("A entry price", p.entryPriceX18);
        assertLt(value * 100, p.margin * 90, "A underbacked by more than 10% after the socialization");
        assertFalse(sys.ch.isLiquidatable(a, sys.ids[0]), "A healthy");
        assertGt(p.entryPriceX18, 1_750e18, "A in profit at the index");

        // 4. A reduces its short by 5% at the restored mark. The reduction realizes a profit and raises
        //    V / R (de-risking); it must not revert. At f9551fb and 1dbb6cc it reverts
        //    InsufficientQuoteCollateral from the fee check.
        uint256 balBefore = sys.vault.balanceOf(a, usdc);
        uint256 part = _size(a, 0) / 20;
        vm.prank(a);
        sys.ch.closePosition(sys.ids[0], uint128(part), 0, block.timestamp);
        assertGt(sys.vault.balanceOf(a, usdc), balBefore, "reduction realized its profit");
    }

    function _withdrawAll(address who) internal {
        uint256 bal = sys.vault.balanceOf(who, address(sys.tok[0]));
        vm.prank(who);
        sys.ch.withdraw(address(sys.tok[0]), bal);
    }
}
