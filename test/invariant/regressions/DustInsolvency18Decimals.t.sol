// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RegressionBase} from "./RegressionBase.sol";

/// @notice Found by the invariant campaign (terminal withdrawal, SOLV-1 with INV_STRICT_LEDGER=true):
///         on a market quoted in an 18-decimal token, ordinary opens and closes leave the vault's
///         liabilities above the tokens it holds. Once every position is closed, the last holder to
///         withdraw its whole balance is short by a few wei and reverts.
///
/// Root cause (line numbers at 1dbb6cc): src/ClearingHouseLogic.sol (_applyTrade) books PnL in 1e18 value
/// units with roundings that do not all favour the vault:
///   - :213 the execution price is floor(quote * 1e18 / size), so a position opened by a single fill
///     (:220) carries an entry below what the curve took for a long;
///   - :226 the averaged entry of an increase is rounded down for a long;
///   - :233 / :235 realized PnL is truncated toward zero by the `/ 1e18`, which shrinks every
///     realized loss.
/// The curve's own quote amounts are exact, so the gap between what the trader is booked and what
/// the curve booked is lost value (up to about a wei per fill and per rounding).
/// For a 6-decimal token the PnL-to-units conversion (_pnlToQuoteUnits, :937-943, rounding a loss
/// up by up to 1e12 value-wei) absorbs it; with baseUnit == 1e18 the conversion is exact, so the
/// error accrues as an unbacked vault liability. Here 40 round trips leave 722 wei unbacked.
///
/// Classification: real bug, low severity (dust: wei per fill, bounded by the number of fills, not
/// by value; but it makes the vault's last withdrawal revert, and the shortfall grows without bound
/// with activity on 18-decimal markets).
///
/// Status: fails at f9551fb and 1dbb6cc (722 wei short); passes from 1bc48b5 (realized PnL
/// lowered by 2 * ceil(size / 1e18) + 1 value-wei; the vault then ends in surplus).
contract DustInsolvency18DecimalsTest is RegressionBase {
    function test_closedBook_vaultCoversEveryBalance_18Decimals() public {
        address qt2 = address(sys.tok[1]);
        address trader = sys.traders[0];

        // 40 round trips on m2 (SOL, QT2) with odd sizes, alternating sides, the mark restored after
        // each fill so the price never drifts.
        for (uint256 k = 0; k < 40; k++) {
            bool isLong = k % 2 == 0;
            uint256 size = 300e18 + k * 7_919_000_001_234_567 + 123_456_789;
            vm.prank(trader);
            sys.ch.openPosition(sys.ids[2], isLong, uint128(size), 0, block.timestamp);
            _restore(2);
            vm.prank(trader);
            sys.ch.closePosition(sys.ids[2], uint128(size / 3), 0, block.timestamp);
            uint256 rest = _size(trader, 2);
            vm.prank(trader);
            sys.ch.closePosition(sys.ids[2], uint128(rest), 0, block.timestamp);
            _restore(2);
        }
        // The arbitrageur's restoring position is closed too: the book is empty.
        uint256 arbSize = _size(sys.arb, 2);
        if (arbSize != 0) {
            vm.prank(sys.arb);
            sys.ch.closePosition(sys.ids[2], uint128(arbSize), 0, block.timestamp);
        }
        assertEq(_size(trader, 2), 0);
        assertEq(_size(sys.arb, 2), 0);

        uint256 tokens = sys.tok[1].balanceOf(address(sys.vault));
        uint256 owed = sys.vault.totalBalances(qt2) + sys.ch.fundingPot(sys.ids[2]) + sys.ch.fundingSurplus(sys.ids[2]);
        emit log_named_uint("vault QT2 tokens", tokens);
        emit log_named_uint("QT2 owed (balances + pot + surplus)", owed);
        if (owed > tokens) emit log_named_uint("shortfall (wei)", owed - tokens);

        // Every holder withdraws its whole balance; each withdrawal must succeed.
        sys.ch.sweepFees(address(sys.routers[1]), qt2);
        address[8] memory holders = [
            sys.traders[1],
            sys.traders[2],
            sys.traders[3],
            sys.traders[4],
            sys.traders[5],
            sys.depositor,
            sys.arb,
            trader
        ];
        for (uint256 i = 0; i < holders.length; i++) {
            uint256 bal = sys.vault.balanceOf(holders[i], qt2);
            if (bal == 0) continue;
            vm.prank(holders[i]);
            sys.ch.withdraw(qt2, bal);
        }
        assertLe(owed, tokens, "vault liabilities exceed its tokens");
    }
}
