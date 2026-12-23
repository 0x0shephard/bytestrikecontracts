// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BudgetedTransfer} from "./BudgetedTransfer.sol";

/// @title VaultTransfers
/// @notice CollateralVault's budgeted transfer (BudgetedTransfer.sendWithin) as an external library
///         function, deployed once and linked into the vault, so its probing code does not count
///         against the vault's own contract size (EIP-170).
/// @dev Reached by DELEGATECALL: address(this) is the vault, so the self-calls the library makes
///      (IBudgetedSender.budgetedSend) and every balance it reads are the vault's, exactly as when
///      the code was inlined.
library VaultTransfers {
    /// @notice See BudgetedTransfer.sendWithin.
    function sendWithin(IERC20 token, address to, uint256 amount, uint256 budget)
        external
        returns (uint256 sent, uint256 loss)
    {
        return BudgetedTransfer.sendWithin(token, to, amount, budget);
    }
}
