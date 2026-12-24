// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title ICollateralVault
/// @notice Multi-collateral custodial vault for cross-margin accounts.
/// @dev Holds multiple ERC20 collaterals, exposes balances and USD valuation helpers,
///      and gates outflows to the Clearinghouse (implementation enforces roles/CH-only).
interface ICollateralVault {
    struct CollateralConfig {
        address token;            // ERC20 token address
        uint256 baseUnit;         // 10**decimals for the token
        uint16 haircutBps;        // risk haircut (bps) applied to value (e.g., 100 = 1%); below 10000
        uint16 liqIncentiveBps;   // stored and range-checked only; no liquidation path reads it
        uint256 cap;              // total token cap across all users, on the credited liability (totalBalances), not the raw token balance (0 = unlimited)
        uint256 accountCap;       // per-account cap for this token (0 = unlimited)
        bool enabled;             // if false, deposits blocked and token excluded from getAccountCollateralValueX18
                                  // (getTokenValueX18 and margin checks still count it; ClearingHouse.accountValue
                                  // counts it while the account has an open position quoted in it)
        bool depositPaused;       // per-token deposit pause
        bool withdrawPaused;      // per-token withdraw pause
        string oracleSymbol;      // symbol used to query the price from the Oracle (e.g., "USDC")
    }

    // ===== Events =====
    event CollateralRegistered(
        address indexed token,
        uint256 baseUnit,
        uint16 haircutBps,
        uint16 liqIncentiveBps,
        uint256 cap,
        uint256 accountCap,
        bool enabled,
        bool depositPaused,
        bool withdrawPaused,
        string oracleSymbol
    );

    event CollateralParamsUpdated(
        address indexed token,
        uint256 baseUnit,
        uint16 haircutBps,
        uint16 liqIncentiveBps,
        uint256 cap,
        uint256 accountCap,
        bool enabled,
        bool depositPaused,
        bool withdrawPaused,
        string oracleSymbol
    );

    /// @notice Emitted on vault deposits. Note: the first indexed field (`user`) is always the caller
    ///         (`msg.sender`, i.e., the `ClearingHouse`), not the end user; `onBehalfOf` is the credited trader.
    event Deposit(
        address indexed user,
        address indexed token,
        uint256 amount,
        address indexed onBehalfOf,
        uint256 received
    );

    /// @notice Extra amount the token took from the vault on a withdrawal (sender-side surcharge).
    ///         In `withdrawFor`, debited from `user`'s balance on top of the withdrawn amount; in
    ///         `withdrawWithin`, paid out of `budget` (debited from `user` when non-zero, or taken
    ///         from unowned vault holdings with no user debit when `user == address(0)`).
    event WithdrawSurcharge(address indexed user, address indexed token, uint256 surcharge);

    event Withdraw(
        address indexed operator,
        address indexed user,
        address indexed token,
        uint256 amount,
        address to,
        uint256 received
    );

    event Seize(
        address indexed from,
        address indexed to,
        address indexed token,
        uint256 amount
    );

    event PauseUpdated(address indexed token, bool depositsPaused, bool withdrawalsPaused);
    event OracleSet(address indexed oracle);
    event ClearinghouseSet(address indexed clearinghouse);
    event PnLSettled(address indexed user, address indexed token, int256 amount);
    /// @notice A liquidation shortfall was socialized over the token's balances.
    event LossSocialized(address indexed token, uint256 amount, uint256 newLossIndex, uint256 totalBalances);

    // ===== Admin wiring =====
    /// @notice Set the global Oracle used for valuation helpers.
    function setOracle(address oracle) external;
    /// @notice Address of the price Oracle used for valuation helpers.
    function oracle() external view returns (address);

    /// @notice Wire the Clearinghouse (one-time only; reverts if already set).
    function setClearinghouse(address clearinghouse) external;
    /// @notice Clearinghouse contract allowed to execute outflows.
    function clearinghouse() external view returns (address);

    // ===== Collateral admin =====
    function registerCollateral(CollateralConfig calldata cfg) external;
    function setCollateralParams(address token, CollateralConfig calldata cfg) external;
    function setPause(address token, bool depositsPaused, bool withdrawalsPaused) external;

    // ===== User inflow =====
    /// @notice Deposit collateral; implementation must pull tokens via transferFrom.
    /// @return received The amount accounted after fee-on-transfer adjustments.
    function deposit(address token, uint256 amount, address onBehalfOf) external returns (uint256 received);

    /// @notice Deposit collateral that ClearingHouse adds to an open position's margin (CH only). Ignores
    ///         ordinary deposit pauses, caps, and enabled flag, but still reverts while `wipedOut[token]` is
    ///         set until an admin reopens the token via `setPause`; ClearingHouse bounds the amount by
    ///         initial margin at the index (or carried funding debt cure when the index is readable),
    ///         or by 100% notional at `vAMM.cachedIndexPrice()` during an index outage.
    /// @return received The amount accounted after fee-on-transfer adjustments.
    function depositForMargin(address token, uint256 amount, address onBehalfOf) external returns (uint256 received);

    // ===== CH-gated outflows =====
    /// @notice Withdraw collateral on behalf of user to a destination address (CH only).
    /// @return received Actual amount received by destination (may be less due to transfer fees).
    function withdrawFor(address user, address token, uint256 amount, address to) external returns (uint256 received);

    /// @notice Withdraw up to `budget` of a user's collateral to a destination so that `debited`
    ///         (amount sent plus any sender-side surcharge) is at most `budget` (CH only). After a
    ///         socialized loss cut (`lossIndex < 1e27`), the user's balance can still fall by up to 1
    ///         raw unit more than `budget` because burned shares are rounded up. Used for the protocol's
    ///         own withdrawals, which hold exactly what they send.
    ///         With `user` 0 it sends tokens the vault holds for no account (a market's funding
    ///         surplus, booked by the clearing house) and debits no balance, capped to vault holdings
    ///         not accounted to user accounts (`totalBalances` / credited liabilities), so less than
    ///         `budget` (or 0) is also sent whenever vault tokens are accounted to user accounts, not
    ///         only when a transfer surcharge does not fit. Under a supported quote
    ///         token (a plain token, or a sender-surcharge token that reports a shortage with
    ///         OpenZeppelin 5's ERC20InsufficientBalance naming the vault) a surcharge never makes it
    ///         revert: it sends less, or nothing (received and debited 0), and the caller keeps the
    ///         rest of `budget` booked. A surcharge token that reports a shortage with its own message
    ///         can still make it revert where no transfer that goes through proves what fits.
    /// @return received Actual amount received by destination.
    /// @return debited What the user's balance was debited: the amount sent plus any surcharge.
    function withdrawWithin(address user, address token, uint256 budget, address to)
        external
        returns (uint256 received, uint256 debited);

    /// @notice Seize collateral from a user to a recipient (e.g., liquidator) (CH only).
    function seize(address from, address to, address token, uint256 amount) external;

    /// @notice Settle realized PnL by crediting (profit) or debiting (loss) a user's balance (CH only).
    /// @dev No token transfer occurs. The vault does not enforce that credits are backed by other
    ///      traders' debited losses; solvency is enforced by ClearingHouse, and credits can also come
    ///      from funding settlements and fees.
    /// @param user Account whose balance is adjusted.
    /// @param token Collateral token for the settlement.
    /// @param amount Signed PnL in token's native decimals. Positive = profit, negative = loss.
    function settlePnL(address user, address token, int256 amount) external;

    // ===== Views =====
    function balanceOf(address user, address token) external view returns (uint256);
    /// @notice Lowers every balance in `token` pro rata so that their sum falls by `amount` (capped at
    ///         that sum), through the token's share index. ClearingHouse only, for a liquidation
    ///         shortfall that insurance and funding surplus did not cover. Returns the amount removed,
    ///         which is the whole sum when `floor(lossIndex * left / total) == 0` (i.e. `left == 0` or
    ///         `left / total < 1 / lossIndex`, which depends on the current `lossIndex` in `[1e18, 1e27]`),
    ///         or when less than max(baseUnit / 1e4, min(baseUnit, 1e6)) raw units would be left while
    ///         the clearing house reports open interest on the token (a wipe-out, which voids every
    ///         balance and pauses the token's deposits). A positive `amount` with no balance left
    ///         removes nothing and also pauses deposits; `amount` 0 is a no-op. This is the only path
    ///         that wipes the ledger out (CollateralVault.wipedOut): an ordinary debit never does,
    ///         however little it leaves. Deposits stay refused until the admin reopens them.
    function socializeLoss(address token, uint256 amount) external returns (uint256 removed);
    /// @notice The vault's liability in `token`, derived from the holders' shares: at least the sum
    ///         of `balanceOf` over every holder. Within one epoch after a socialized loss it exceeds
    ///         that sum by less than one unit per holder; across multiple deep-cut epoch rollovers,
    ///         unsynced stale holders round down once per rolled epoch (plus current-epoch rounding),
    ///         and sub-unit dust shares can keep `totalBalances > 0` until synced or cleared via
    ///         `burnDust`. It is 0 when no holder has live shares.
    function totalBalances(address token) external view returns (uint256);
    /// @notice The token's share index (1e27 = no loss socialized since the last wipe-out or deep-cut
    ///         epoch rollover when `newIndex < MIN_INDEX`).
    function lossIndex(address token) external view returns (uint256);
    /// @notice A holder's shares in `token`; balanceOf is shares * lossIndex / 1e27, rounded down.
    function sharesOf(address user, address token) external view returns (uint256);
    function totalOf(address token) external view returns (uint256);
    /// @notice Accounted vault custody of `token` (tracks deposits, CH-recorded inflows, and withdrawals; excludes raw transfers).
    function accounted(address token) external view returns (uint256);
    /// @notice Records a sanctioned external token inflow (insurance payout, wipeout recap, close payment) into accounted custody. CH only.
    function recordIn(address token, uint256 amount) external;
    function getConfig(address token) external view returns (CollateralConfig memory);

    /// @notice Valuation helpers using the configured Oracle.
    /// @dev Returns USD value scaled to 1e18.
    function getTokenValueX18(address token, uint256 amount) external view returns (uint256 usdX18);
    function getAccountCollateralValueX18(address user) external view returns (uint256 usdX18);

    function isDepositPaused(address token) external view returns (bool);
    function isWithdrawPaused(address token) external view returns (bool);
    function isEnabled(address token) external view returns (bool);
    function wipedOut(address token) external view returns (bool);

    /// @notice Syncs `user`'s shares to the current epoch and burns sub-unit dust shares whose
    ///         withdrawable balance rounds to 0, reclaiming phantom liability and cap headroom.
    function burnDust(address user, address token) external;
}
