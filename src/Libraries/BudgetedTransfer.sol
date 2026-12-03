// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @notice Sends tokens out of the calling contract within a budget on what the contract itself loses.
/// @dev A token can take a surcharge from the sender on top of the amount it delivers. The surcharge
///      shows only once the token moves, so a holder that may spend `budget` in total cannot know
///      beforehand how much of it to send. The amount is therefore sent in two parts when it is more
///      than half the budget: the first part shows the surcharge, and the second is cut by it.
///      Assumes the surcharge does not grow when the amount shrinks.
library BudgetedTransfer {
    using SafeERC20 for IERC20;

    /// @notice Transfers up to `amount` of `token` to `to` so that this contract's balance of the token
    ///         falls by at most `budget`, surcharge included. Reverts if even that cannot be kept.
    /// @return sent The amount passed to the token, in one or two transfers: `amount` (capped at
    ///         `budget`) for a token without a sender surcharge, less for one with it.
    /// @return loss By how much this contract's balance fell: `sent` plus the surcharge.
    function sendWithin(IERC20 token, address to, uint256 amount, uint256 budget)
        internal
        returns (uint256 sent, uint256 loss)
    {
        if (amount > budget) amount = budget;
        // Up to half the budget fits whatever the surcharge, as long as it is no more than the amount
        // sent. A larger amount goes half first.
        sent = amount > budget / 2 ? amount - amount / 2 : amount;
        loss = send(token, to, sent);
        if (sent < amount && loss < budget) {
            // The second part is no larger than the first, so its surcharge is no larger either: with
            // the first part's surcharge set aside, it fits what is left of the budget.
            uint256 surcharge = loss > sent ? loss - sent : 0;
            uint256 room = budget - loss;
            room = room > surcharge ? room - surcharge : 0;
            uint256 second = amount - sent;
            if (second > room) second = room;
            if (second != 0) {
                loss += send(token, to, second);
                sent += second;
            }
        }
        require(loss <= budget, "BT: over budget");
    }

    /// @dev Transfers `amount` and returns by how much this contract's balance fell.
    function send(IERC20 token, address to, uint256 amount) internal returns (uint256) {
        uint256 balanceBefore = token.balanceOf(address(this));
        token.safeTransfer(to, amount);
        uint256 balanceAfter = token.balanceOf(address(this));
        return balanceBefore > balanceAfter ? balanceBefore - balanceAfter : 0;
    }
}
