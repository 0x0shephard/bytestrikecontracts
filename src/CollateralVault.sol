// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IClearingHouse} from "./Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "./Interfaces/ICollateralVault.sol";
import {Oracle} from "./Oracle/Oracle.sol";
import {AccessControlDefaultAdminRules} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import {AdminHandoverRules} from "./Libraries/AdminHandoverRules.sol";
import {AccessControlEnumerable} from "@openzeppelin/contracts/access/extensions/AccessControlEnumerable.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {BudgetedTransfer, IBudgetedSender} from "./Libraries/BudgetedTransfer.sol";

interface IVaultClearingHouse {
    function vault() external view returns (address);
    function hasOpenInterest(address quoteToken) external view returns (bool);
    function pokeQuoteMarkets(address quoteToken) external;
}


/// @title CollateralVault
/// @notice Custodial multi-collateral vault for cross-margin accounts.
/// @dev
/// - Holds ERC20 balances per user for a set of registered collateral tokens.
/// - Admins configure per-token risk params, caps, and per-token pause flags.
/// - Only Clearinghouse can move funds out (withdrawFor / withdrawWithin / seize / settlePnL / socializeLoss).
/// - Valuation helpers call an external Oracle by symbol and apply haircuts.
/// - While a default admin transfer is pending or cooling down, all `DEFAULT_ADMIN_ROLE`-gated powers
///   are frozen (AdminHandoverRules), though the outgoing default admin can still cancel a pending
///   transfer or restart a nomination; `VAULT_ADMIN_ROLE` holders keep working, so a token can still be paused.
contract CollateralVault is ICollateralVault, IBudgetedSender, AdminHandoverRules, AccessControlEnumerable {

    using SafeERC20 for IERC20;

    /// @notice Address of the price Oracle used for valuation helpers.
    address public oracle;
    /// @notice Clearinghouse contract allowed to execute outflows.
    address public clearinghouse;
    uint256 public constant BPS_DENOMINATOR = 10_000;
    /// @dev Per-token configuration keyed by token address (read externally via getConfig).
    mapping(address token => CollateralConfig) internal collateralConfigs;
    /// @dev Per-user shares of each token held in the vault. A balance is shares * lossIndex / 1e27,
    ///      rounded down (balanceOf); a credit mints shares rounded down and a debit burns them rounded
    ///      up (all of them when the balance left would be 0); share-index reductions or sub-RAY credits
    ///      can leave dust shares that round to 0 balance (clearable via burnDust).
    mapping(address user => mapping(address token => uint256 shares)) internal _shares;
    /// @notice List of registered collateral token addresses for iteration in views.
    address[] public registeredTokens;
    /// @notice Current-epoch shares per token: exactly the sum of the shares of every holder whose
    ///         shares are in the current epoch (holders still in an earlier epoch are in _stale).
    ///         The vault's liability (totalBalances) is derived from it, so it moves with the shares
    ///         every credit and debit mints and burns and never keeps a remainder no holder owns.
    mapping(address token => uint256 shares) public totalShares;
    /// @dev Holders a new epoch left behind (synced lazily, on their next credit or debit). `shares`
    ///      is exactly the sum of their stored shares (each in its own epoch), `value` an upper bound
    ///      on what those shares convert to in the current epoch (each conversion rounds down), and
    ///      `liveFrom` the first epoch after the last wipe-out: shares minted before it are worth
    ///      nothing and were dropped from both sums when it happened.
    struct Stale {
        uint256 shares;
        uint256 value;
        uint256 liveFrom;
    }
    mapping(address token => Stale) internal _stale;
    /// @dev Share index per token (RAY = 1e27, stored as 0 until the first socialization). Never rises
    ///      except back to RAY when a new epoch starts, or when a wipe-out of an empty ledger resets it
    ///      without advancing `lossEpoch`.
    mapping(address token => uint256 index) internal _lossIndex;
    /// @notice Epoch counter per token. A socialization that would take the index below MIN_INDEX
    ///         starts a new epoch at RAY, so the index never loses precision; a wipe-out (nothing
    ///         left) is the case whose carry is 0.
    mapping(address token => uint256 epoch) public lossEpoch;
    /// @dev Epoch the holder's shares were minted in.
    mapping(address user => mapping(address token => uint256 epoch)) internal _shareEpoch;
    /// @notice The index an epoch ended at, by which its shares convert into the next epoch's
    ///         (0 for a wipe-out: the epoch's shares are worth nothing).
    mapping(address token => mapping(uint256 epoch => uint256 index)) public epochCarry;
    /// @notice Precision of the share index.
    uint256 public constant RAY = 1e27;
    /// @notice Below this index a non-zero socialization starts a new epoch at RAY, carrying live
    ///         balances over (rounded down) so in-epoch `newIndex` rounding stays under 1e-18
    ///         relative (`newIndex >= MIN_INDEX`); credits still round down by `< 1` share (`< 1` raw
    ///         unit, and dust deposits that add 0 balance revert). When `newIndex == 0` (a wipe-out),
    ///         balances are voided rather than carried over (and `lossEpoch` does not advance if no
    ///         shares exist).
    uint256 public constant MIN_INDEX = 1e18;
    /// @notice Set by a wipe-out of the token's balances, which only a liquidation shortfall reaching
    ///         the vault (socializeLoss) causes: (1) one that finds no balance left (`total == 0`),
    ///         (2) one that removes the whole total (`left == 0`), (3) one so deep that the share
    ///         index rounds down to zero (`floor(lossIndex * left / total) == 0`, regardless of open
    ///         interest), or (4) one that leaves the liability (`totalBalances`) below
    ///         max(baseUnit / 1e4, min(baseUnit, 1e6)) raw units while a market quoted in the token has
    ///         open interest (ClearingHouse.hasOpenInterest), which voids what is left. Every deposit path, depositForMargin
    ///         included, is then refused until the admin reopens deposits (setPause), because the
    ///         token's open positions have no collateral and new money would bear their later losses.
    ///         An ordinary debit (a withdrawal, a loss or funding debit, a fee sweep) never wipes the
    ///         ledger out or pauses deposits, however little it leaves: until a shortfall reaches the
    ///         vault, a deposit shares later losses pro rata like any other balance.
    ///         setPause(token, false, ...) clears the flag via ClearingHouse.pokeQuoteMarkets:
    ///         recognized custody must cover all liabilities, pots, and surplus, and reopening while
    ///         open interest remains also requires `wipeoutHole == 0` (reverts `WipeoutHoleUnfunded`
    ///         otherwise, until winners' haircuts or `coverWipeoutHole` clear the hole). Once those
    ///         conditions hold, reopening while positions are still open is the admin's explicit
    ///         choice (for instance to let an arbitrageur deposit and trade the mark back so the book
    ///         can be liquidated), and a later shortfall that empties the ledger again sets it again.
    mapping(address token => bool) public wipedOut;
    /// @notice Additional admin role besides DEFAULT_ADMIN_ROLE.
    bytes32 public constant VAULT_ADMIN_ROLE = keccak256("VAULT_ADMIN_ROLE");
    /// @notice Accounted custody per token (tracks deposits, CH-recorded inflows, and withdrawals; excludes raw transfers).
    mapping(address token => uint256 amount) public accounted;
    /// @notice Latest timestamp at which a token's quote price transitioned from unreadable to readable
    ///         via setOracle or registerCollateral/setCollateralParams, or an earlier active recovery
    ///         timestamp (`priceResumedAt` / `sequencerGraceEndsAt`) carried over from the previous
    ///         oracle source (probed by ClearingHouse liquidation window).
    mapping(address token => uint256 restoredAt) public quoteOracleRestoredAt;

    /// @dev Allow DEFAULT_ADMIN_ROLE or VAULT_ADMIN_ROLE.
    modifier onlyAllowed() {
        _checkAllowed();
        _;
    }

    /// @dev Restrict to the wired Clearinghouse.
    modifier onlyClearingHouse() {
        _checkCH();
        _;
    }

    function _checkAllowed() internal view {
        require(_isActiveAdmin(msg.sender) || hasRole(VAULT_ADMIN_ROLE, msg.sender), "CV: not allowed");
    }

    function _checkCH() internal view {
        require(msg.sender == clearinghouse, "CV: not clearinghouse");
    }

    /// @notice Delay before a scheduled DEFAULT_ADMIN_ROLE transfer can be accepted.
    uint48 public constant INITIAL_DEFAULT_ADMIN_DELAY = 1 days;

    /// @notice Initializes the admin to the deployer.
    /// @dev DEFAULT_ADMIN_ROLE has a single holder and moves only in two steps
    ///      (beginDefaultAdminTransfer, then acceptDefaultAdminTransfer by the new admin after the
    ///      delay); it cannot be renounced to zero.
    constructor() AccessControlDefaultAdminRules(INITIAL_DEFAULT_ADMIN_DELAY, msg.sender) {}

    // Role membership is enumerable (getRoleMemberCount, getRoleMember) so a key handover can list and
    // revoke every holder of the roles the default admin administers. The overrides below only join
    // AccessControlDefaultAdminRules and AccessControlEnumerable.

    function supportsInterface(bytes4 interfaceId)
        public
        view
        override(AccessControlDefaultAdminRules, AccessControlEnumerable)
        returns (bool)
    {
        return super.supportsInterface(interfaceId);
    }

    function grantRole(bytes32 role, address account)
        public
        override(AccessControl, AccessControlDefaultAdminRules, IAccessControl)
    {
        super.grantRole(role, account);
    }

    function revokeRole(bytes32 role, address account)
        public
        override(AccessControl, AccessControlDefaultAdminRules, IAccessControl)
    {
        super.revokeRole(role, account);
    }

    function renounceRole(bytes32 role, address account)
        public
        override(AccessControl, AdminHandoverRules, IAccessControl)
    {
        super.renounceRole(role, account);
    }

    function _grantRole(bytes32 role, address account)
        internal
        override(AccessControlDefaultAdminRules, AccessControlEnumerable)
        returns (bool)
    {
        return super._grantRole(role, account);
    }

    function _revokeRole(bytes32 role, address account)
        internal
        override(AccessControlDefaultAdminRules, AccessControlEnumerable)
        returns (bool)
    {
        return super._revokeRole(role, account);
    }

    function _checkRole(bytes32 role, address account) internal view override(AccessControl, AdminHandoverRules) {
        super._checkRole(role, account);
    }

    function _holdsOperationalRole(address account) internal view override returns (bool) {
        return hasRole(VAULT_ADMIN_ROLE, account);
    }

    function _hasEmergencyRoleHolder() internal view override returns (bool) {
        return getRoleMemberCount(VAULT_ADMIN_ROLE) != 0;
    }

    function _setRoleAdmin(bytes32 role, bytes32 adminRole) internal override(AccessControl, AccessControlDefaultAdminRules) {
        super._setRoleAdmin(role, adminRole);
    }

    /// @notice Set the global Oracle contract used for valuation.
    /// @dev The oracle cannot be zero, and it must return a non-zero price now for the symbol of every
    ///      registered token the vault owes to a holder (a positive liability, totalBalances), or on
    ///      which a market still has open interest (ClearingHouse.hasOpenInterest): valuing
    ///      a credited balance through an oracle that cannot price it reverts top-ups, closes,
    ///      liquidations and withdrawals for its holders. Which tokens need a price is read from the
    ///      vault's own ledger, never from its raw token balance: tokens sent to the vault outside
    ///      deposit belong to no holder and are never valued, so a plain transfer cannot make a
    ///      migration revert.
    /// @param _oracle Oracle address implementing getPrice(symbol) returning 1e18 price.
    function setOracle(address _oracle) external onlyAllowed override {
        require(_oracle != address(0), "CV: oracle=0");
        require(_oracle.code.length > 0, "CV: oracle cannot price");
        address oldOracle = oracle;
        uint256 n = registeredTokens.length;
        for (uint256 i = 0; i < n; i++) {
            address t = registeredTokens[i];
            string memory sym = collateralConfigs[t].oracleSymbol;
            if (_liability(t) != 0 || (clearinghouse != address(0) && _openInterest(t))) _requirePrice(_oracle, sym);
            if (oldOracle != address(0)) _preserveRecovery(t, oldOracle, sym, _oracle, sym);
        }
        oracle = _oracle;
        emit OracleSet(_oracle);
    }

    /// @notice Wire the Clearinghouse that can initiate outflows. Can only be called once.
    /// @param _clearinghouse Clearinghouse proxy address (UUPS — address never changes).
    function setClearinghouse(address _clearinghouse) external onlyRole(DEFAULT_ADMIN_ROLE) override {
        require(clearinghouse == address(0), "CV: CH already set");
        require(_clearinghouse != address(0), "CV: CH=0");
        require(IVaultClearingHouse(_clearinghouse).vault() == address(this), "CV: CH vault mismatch");
        clearinghouse = _clearinghouse;
        emit ClearinghouseSet(_clearinghouse);
    }

    /// @notice Register a new collateral token with full params.
    /// @dev If the token already exists, config is updated but not re-added to array, and its stored
    /// pause flags are kept (see _storeConfig).
    /// baseUnit must be 10**decimals of the token and cannot change once the token is registered.
    /// Be mindful that changing oracleSymbol affects valuation.
    function registerCollateral(CollateralConfig calldata cfg) external onlyAllowed override {
        require(cfg.token != address(0), "CV: token=0");
        (bool dp, bool wp) = _storeConfig(cfg);
        emit CollateralRegistered(
            cfg.token,
            cfg.baseUnit,
            cfg.haircutBps,
            cfg.liqIncentiveBps,
            cfg.cap,
            cfg.accountCap,
            cfg.enabled,
            dp,
            wp,
            cfg.oracleSymbol
        );
    }

    /// @notice Update an existing token's configuration.
    /// @dev The stored pause flags of a registered token are kept (see _storeConfig).
    /// @param token Collateral token address to update.
    /// @param cfg New configuration values.
    function setCollateralParams(address token, CollateralConfig calldata cfg) external onlyAllowed override {
        require(cfg.token == token, "CV: token mismatch");
        _registered(token);
        (bool dp, bool wp) = _storeConfig(cfg);
        emit CollateralParamsUpdated(
            token,
            cfg.baseUnit,
            cfg.haircutBps,
            cfg.liqIncentiveBps,
            cfg.cap,
            cfg.accountCap,
            cfg.enabled,
            dp,
            wp,
            cfg.oracleSymbol
        );
    }

    /// @dev Validates and stores `cfg`. A token registered for the first time is added to
    ///      registeredTokens and takes the supplied pause flags. An already registered token keeps
    ///      its stored depositPaused and withdrawPaused: only setPause changes them (and a wipe-out
    ///      sets depositPaused), so a parameter update composed before an emergency pause cannot
    ///      lift it.
    function _storeConfig(CollateralConfig calldata cfg) internal returns (bool dp, bool wp) {
        CollateralConfig storage slot = collateralConfigs[cfg.token];
        _validateAndPreserveRecovery(slot, cfg);
        if (slot.token == address(0)) {
            registeredTokens.push(cfg.token);
            dp = cfg.depositPaused;
            wp = cfg.withdrawPaused;
        } else {
            dp = slot.depositPaused;
            wp = slot.withdrawPaused;
        }
        slot.token = cfg.token;
        slot.baseUnit = cfg.baseUnit;
        slot.haircutBps = cfg.haircutBps;
        slot.liqIncentiveBps = cfg.liqIncentiveBps;
        slot.cap = cfg.cap;
        slot.accountCap = cfg.accountCap;
        slot.enabled = cfg.enabled;
        slot.depositPaused = dp;
        slot.withdrawPaused = wp;
        slot.oracleSymbol = cfg.oracleSymbol;
    }

    /// @notice Update per-token deposit/withdraw pause flags.
    function setPause(address token, bool depositsPaused, bool withdrawalsPaused) external onlyAllowed override {
        CollateralConfig storage cfg = _registered(token);
        if (!depositsPaused && wipedOut[token]) {
            require(BudgetedTransfer.tokenBalance(token, address(this)) >= _liability(token), "CV: underbacked");
            if (clearinghouse != address(0)) IVaultClearingHouse(clearinghouse).pokeQuoteMarkets(token);
            wipedOut[token] = false;
        }
        cfg.depositPaused = depositsPaused;
        cfg.withdrawPaused = withdrawalsPaused;
        emit PauseUpdated(token, depositsPaused, withdrawalsPaused);
    }

    function _checkWithdraw(address token, uint256 amount, address to) internal view {
        require(!collateralConfigs[token].withdrawPaused, "CV: withdrawals paused");
        require(amount > 0, "CV: amount=0");
        require(to != address(0), "CV: to zero address");
    }

    function _pull(address token, uint256 amount, address from) internal returns (uint256 received) {
        require(amount > 0, "CV: amount=0");
        require(from != address(0), "CV: zero address");
        uint256 beforeBal = BudgetedTransfer.tokenBalance(token, address(this));
        IERC20(token).safeTransferFrom(from, address(this), amount);
        received = BudgetedTransfer.tokenBalance(token, address(this)) - beforeBal;
        require(received > 0, "CV: received=0");
        accounted[token] += received;
    }

    /// @inheritdoc ICollateralVault
    function recordIn(address token, uint256 amount) external onlyClearingHouse override {
        accounted[token] += amount;
    }

    function _creditDeposit(address onBehalfOf, address token, uint256 received) internal {
        uint256 balBefore = _balanceOf(onBehalfOf, token);
        _credit(onBehalfOf, token, received);
        require(_balanceOf(onBehalfOf, token) > balBefore, "CV: dust deposit");
    }

    /// @notice Deposit collateral into the vault for a user.
    /// @dev Uses balance delta to support fee-on-transfer tokens. Caps of 0 mean unlimited. Both caps
    /// are read from the ledger: accountCap against the holder's balance, cap against the token's
    /// total credited liability (totalBalances), never against the vault's raw token balance.
    /// Reverts if token disabled or deposits paused. `onBehalfOf` must have approved the vault for `amount`.
    /// @param token ERC20 collateral token.
    /// @param amount Amount to transferFrom.
    /// @param onBehalfOf Account whose internal balance increases.
    /// @return received Actual amount credited after transfer fees, if any.
    function deposit(address token, uint256 amount, address onBehalfOf) external onlyClearingHouse override returns (uint256 received) {
        CollateralConfig storage cfg = collateralConfigs[token];
        require(cfg.enabled, "CV: token disabled");
        // After a wipe-out only setPause reopens deposits (setCollateralParams does not clear wipedOut).
        require(!cfg.depositPaused && !wipedOut[token], "CV: deposits paused");
        received = _pull(token, amount, onBehalfOf);
        if (cfg.accountCap != 0) {
            require(_balanceOf(onBehalfOf, token) + received <= cfg.accountCap, "CV: account cap");
        }
        _creditDeposit(onBehalfOf, token, received);
        if (cfg.cap != 0) {
            require(_liability(token) <= cfg.cap, "CV: token cap");
        }
        emit Deposit(msg.sender, token, amount, onBehalfOf, received);
    }

    /// @notice Deposit collateral that ClearingHouse adds to an open position's margin. CH only.
    /// @dev Refused after a wipe-out until the admin reopens deposits (wipedOut). Otherwise ignores
    /// the deposit pause, the caps and the enabled flag, so a position can be topped up
    /// while they bind, including while its quote token is being retired (disabled for new deposits);
    /// ClearingHouse.depositMargin bounds each top-up by the position's initial margin at the index
    /// (allowing exact carried-funding-debt cures while the index is readable, with up to 1 raw unit
    /// sub-RAY rounding slack), or by 100% notional at vAMM.cachedIndexPrice() during an index outage;
    /// dust deposits that add 0 balance revert (`"CV: dust deposit"`).
    /// @param token ERC20 collateral token.
    /// @param amount Amount to transferFrom.
    /// @param onBehalfOf Account whose internal balance increases.
    /// @return received Actual amount credited after transfer fees, if any.
    function depositForMargin(address token, uint256 amount, address onBehalfOf) external onlyClearingHouse override returns (uint256 received) {
        require(!wipedOut[token], "CV: deposits paused");
        received = _pull(token, amount, onBehalfOf);
        _creditDeposit(onBehalfOf, token, received);
        emit Deposit(msg.sender, token, amount, onBehalfOf, received);
    }

    /// @notice Withdraw collateral on behalf of a user to a destination address. CH only.
    /// @dev Uses balance deltas on both sides. `received` is what the destination actually got (less
    /// than `amount` for a recipient-side transfer fee). If the token takes more than `amount` from
    /// the vault (a sender-side surcharge), the extra is debited from the same user's balance too in
    /// one share-burning pass, so the vault never holds less than the remaining claims and a surcharge
    /// is never double-rounded; the withdrawal reverts when the user's balance cannot cover it.
    /// @param user Account whose balance is decreased.
    /// @param token ERC20 token to withdraw.
    /// @param amount Amount to transfer out of the vault.
    /// @param to Destination address receiving the tokens.
    /// @return received Actual amount received by destination (may be less due to transfer fees).
    function withdrawFor(address user, address token, uint256 amount, address to) external onlyClearingHouse override returns (uint256 received) {
        _checkWithdraw(token, amount, to);
        require(user != address(0), "CV: zero address");
        _syncShares(user, token);
        uint256 idx = _index(token);
        uint256 sh0 = _shares[user][token];
        uint256 balBefore = sh0 == 0 ? 0 : Math.mulDiv(sh0, idx, RAY);
        require(balBefore >= amount, "CV: insufficient balance");

        // Strict CEI: debit `amount` and decrement accounted custody before the external transfer.
        _writeDebit(user, token, sh0, amount, idx);
        uint256 acc = accounted[token];
        accounted[token] = acc > amount ? acc - amount : 0;

        // Balance deltas: what the destination received and what the vault actually lost
        uint256 balanceBefore = BudgetedTransfer.tokenBalance(token, to);
        uint256 vaultBefore = BudgetedTransfer.tokenBalance(token, address(this));
        IERC20(token).safeTransfer(to, amount);
        received = BudgetedTransfer.tokenBalance(token, to) - balanceBefore;
        uint256 vaultAfter = BudgetedTransfer.tokenBalance(token, address(this));

        // Sender-side surcharge: update share burn cumulatively from `sh0` in a single pass.
        uint256 loss = vaultBefore > vaultAfter ? vaultBefore - vaultAfter : 0;
        if (loss > amount) {
            require(balBefore >= loss, "CV: surcharge exceeds balance");
            _writeDebit(user, token, sh0, loss, idx);
            uint256 extra = loss - amount;
            uint256 accNow = accounted[token];
            accounted[token] = accNow > extra ? accNow - extra : 0;
            emit WithdrawSurcharge(user, token, extra);
        }

        emit Withdraw(msg.sender, user, token, amount, to, received);
    }

    function _writeDebit(address user, address token, uint256 sh0, uint256 cumulative, uint256 idx) internal {
        uint256 cur = _shares[user][token];
        uint256 burn = Math.mulDiv(cumulative, RAY, idx, Math.Rounding.Ceil);
        uint256 rest = burn < sh0 ? sh0 - burn : 0;
        if (Math.mulDiv(rest, idx, RAY) == 0) rest = 0;
        _shares[user][token] = rest;
        totalShares[token] = totalShares[token] - cur + rest;
    }

    /// @inheritdoc ICollateralVault
    /// @dev withdrawFor sends `amount` and charges a sender-side surcharge to the rest of the user's
    ///      balance, which suits a trader. The protocol's own withdrawals (a fee router's booked fees,
    ///      a market's funding surplus) hold exactly the amount they send, so here the surcharge comes
    ///      out of `budget` itself: less is sent (BudgetedTransfer.sendWithin), possibly nothing, and
    ///      the caller keeps what was not debited booked. For a non-zero `user`, less than `budget` is
    ///      sent only on proof that the whole does not fit `budget` and the vault's balance; for
    ///      `user == address(0)`, less than `budget` (or `0`) is also sent when
    ///      `budget > max(held - totalBalances, 0)` (capping the withdrawal to unallocated free
    ///      holdings, not only when a transfer surcharge does not fit). Any other failure reverts
    ///      (see BudgetedTransfer).
    function withdrawWithin(address user, address token, uint256 budget, address to)
        external
        onlyClearingHouse
        override
        returns (uint256 received, uint256 debited)
    {
        _checkWithdraw(token, budget, to);
        // `user` 0 sends tokens the vault holds for no account (a market's funding surplus, which the
        // clearing house books): capped to vault holdings above credited liabilities so depositor
        // custody is never touched.
        if (user != address(0)) {
            require(_balanceOf(user, token) >= budget, "CV: insufficient balance");
        } else {
            uint256 held = BudgetedTransfer.tokenBalance(token, address(this));
            uint256 liab = _liability(token);
            uint256 free = held > liab ? held - liab : 0;
            if (free == 0) return (0, 0);
            if (budget > free) budget = free;
        }

        uint256 balanceBefore = BudgetedTransfer.tokenBalance(token, to);
        // A token without a surcharge goes out whole in one transfer; with one, less is sent so the
        // vault's loss fits `budget`, possibly nothing.
        uint256 sent;
        (sent, debited) = BudgetedTransfer.sendWithin(IERC20(token), to, budget, budget);
        received = BudgetedTransfer.tokenBalance(token, to) - balanceBefore;
        // The ledger never keeps more than the vault kept.
        if (debited < sent) debited = sent;
        if (user != address(0)) _debit(user, token, debited);
        uint256 acc = accounted[token];
        accounted[token] = acc > debited ? acc - debited : 0;

        if (debited > sent) emit WithdrawSurcharge(user, token, debited - sent);
        emit Withdraw(msg.sender, user, token, sent, to, received);
    }

    /// @inheritdoc IBudgetedSender
    /// @dev Self-call of withdrawWithin (BudgetedTransfer.sendWithin): transfers `amount` and reverts,
    ///      undoing the transfer, when the vault's balance fell by more than `maxLoss`.
    function budgetedSend(address token, address to, uint256 amount, uint256 maxLoss)
        external
        override
        returns (uint256 loss)
    {
        return BudgetedTransfer.sendCapped(token, to, amount, maxLoss);
    }

    /// @notice Move collateral internally between users (e.g., liquidation). CH only.
    function seize(address from, address to, address token, uint256 amount) external onlyClearingHouse override {
        require(amount > 0, "CV: amount=0");
        require(from != address(0) && to != address(0), "CV: zero address");
        // No accountCap check: seize only moves existing collateral between internal balances
        // (liquidator incentive, fee router) and adds no deposit, so the deposit cap does not apply.
        _debit(from, token, amount);
        _credit(to, token, amount);
        emit Seize(from, to, token, amount);
    }

    /// @notice Settle realized PnL by adjusting a user's internal balance.
    /// @dev Positive amount credits (profit), negative debits (loss). No token transfer occurs.
    /// The vault does not check that credits match other traders' debits; solvency is enforced by
    /// ClearingHouse, and credits can also come from funding settlements and fees.
    /// @param user Account whose balance is adjusted.
    /// @param token Collateral token for the settlement.
    /// @param amount Signed PnL in token's native decimals. Positive = profit, negative = loss.
    function settlePnL(address user, address token, int256 amount) external onlyClearingHouse override {
        require(user != address(0), "CV: zero address");
        if (amount > 0) {
            _credit(user, token, uint256(amount));
        } else if (amount < 0) {
            _debit(user, token, uint256(-amount));
        }
        emit PnLSettled(user, token, amount);
    }

    /// @inheritdoc ICollateralVault
    /// @dev The index falls by the ratio (total - removed) / total, rounded down, so every balance
    ///      falls in proportion and the liability (derived from the shares) by at least `removed`.
    ///      Removing the whole total (`left == 0`, a wipe-out) starts a new epoch: every existing share
    ///      is worth nothing and the index is reset, so later deposits are not cut by the past loss. A
    ///      loss that finds no balance left (`total == 0`) removes nothing but is a wipe-out all the
    ///      same: deposits pause, so a new deposit cannot join a book whose open positions have no
    ///      collateral, and any remaining dust shares worth less than one unit in all are voided (if
    ///      no shares exist at all, `_lossIndex` resets to RAY without advancing `lossEpoch`). A deep
    ///      cut where `left > 0` yet `floor(lossIndex * left / total) == 0` (the share index rounds
    ///      down to zero) is a wipe-out too, voiding every balance and removing the whole `total`
    ///      regardless of open interest. Finally, a cut that would leave the liability below
    ///      max(baseUnit / 1e4, min(baseUnit, 1e6)) raw units while a market quoted in the token still
    ///      has open interest is a wipe-out too: the shortfall shows the book is insolvent, and that
    ///      dust cannot back what is still open. These four cases are the only wipe-outs: an ordinary
    ///      debit never sets wipedOut or pauses deposits. amount == 0 is a no-op.
    function socializeLoss(address token, uint256 amount) external onlyClearingHouse override returns (uint256 removed) {
        if (amount == 0) return 0;
        uint256 total = _liability(token);
        removed = amount < total ? amount : total;
        uint256 left = total - removed;
        uint256 newIndex = left == 0 ? 0 : Math.mulDiv(_index(token), left, total);
        if (newIndex != 0) {
            uint256 bu = collateralConfigs[token].baseUnit;
            uint256 dust = bu / 1e4;
            if (dust < 1e6) dust = bu < 1e6 ? bu : 1e6;
            // The liability the cut leaves (the shares valued at the new index, as _liability reads
            // them after either branch below).
            if (
                Math.mulDiv(totalShares[token] + _stale[token].value, newIndex, RAY) < dust
                    && _openInterest(token)
            ) newIndex = 0;
        }
        if (newIndex == 0) {
            // A wipe-out (nothing, `floor(lossIndex * left / total) == 0`, or dust behind open interest left):
            // every balance goes, and deposits pause, because the token's open positions now have
            // no collateral and a new deposit would bear their later losses. The admin reopens
            // deposits (setPause) once that book is closed or any wipeout hole is funded. The whole
            // total is removed; what that takes beyond `amount` stays in recognized vault custody
            // without an owner (not immediately booked as surplus; allocated on zero-OI reopen or
            // reclaimVaultExcess).
            removed = total;
            left = 0;
            wipedOut[token] = true;
            CollateralConfig storage cfg = collateralConfigs[token];
            if (!cfg.depositPaused) {
                cfg.depositPaused = true;
                emit PauseUpdated(token, true, cfg.withdrawPaused);
            }
            // No share is left to void: no epoch to move, but the index restarts at RAY, so deposits
            // after the reopen carry no rounding from a past cut.
            if (totalShares[token] == 0 && _stale[token].shares == 0) {
                delete _lossIndex[token];
                return 0;
            }
        }
        if (newIndex < MIN_INDEX) {
            // New epoch: shares carry over at newIndex (each balance is kept, rounded down), and the
            // index restarts at RAY with full precision. The current shares join the stale holders,
            // whose converted value is bounded by the total's conversion; a wipe-out drops them all.
            uint256 epoch = lossEpoch[token];
            epochCarry[token][epoch] = newIndex;
            lossEpoch[token] = epoch + 1;
            delete _lossIndex[token];
            Stale storage st = _stale[token];
            uint256 cur = totalShares[token];
            if (newIndex == 0) {
                st.shares = 0;
                st.value = 0;
                st.liveFrom = epoch + 1;
            } else {
                st.value = Math.mulDiv(cur + st.value, newIndex, RAY);
                st.shares += cur;
            }
            totalShares[token] = 0;
            newIndex = RAY;
        } else {
            _lossIndex[token] = newIndex;
        }
        emit LossSocialized(token, removed, newIndex, _liability(token));
    }

    /// @inheritdoc ICollateralVault
    /// @dev Derived from the shares: (totalShares + stale value) * lossIndex / 1e27, rounded down. It
    ///      is at least the sum of balanceOf (each balance rounds down on its own). Within a single
    ///      epoch (after a socialized loss moves `lossIndex < 1e27`), it exceeds the sum of `balanceOf`
    ///      by less than one unit per holder; across `k` deep-cut epoch rollovers, unsynced stale
    ///      holders' `_sharesOf` also round down once per rolled epoch, so the excess can reach up to
    ///      `< 1` unit per unsynced holder per rolled epoch (plus `< 1` unit from current-epoch index
    ///      rounding), and sub-unit dust shares can keep `totalBalances > 0` even when every holder's
    ///      `balanceOf` is 0 until synced or cleared via `burnDust`. A credit raises it by at most the
    ///      amount credited and a debit lowers it by at least the amount debited, so the vault's
    ///      tokens keep covering it. It is 0 when no holder has live shares.
    function totalBalances(address token) external view override returns (uint256) {
        return _liability(token);
    }

    /// @inheritdoc ICollateralVault
    function burnDust(address user, address token) external override {
        _debit(user, token, 0);
    }

    /// @dev Whether a market quoted in `token` has open interest (ClearingHouse.hasOpenInterest).
    function _openInterest(address token) private view returns (bool) {
        return IVaultClearingHouse(clearinghouse).hasOpenInterest(token);
    }

    function _liability(address token) internal view returns (uint256) {
        return Math.mulDiv(totalShares[token] + _stale[token].value, _index(token), RAY);
    }

    /// @dev The token's share index (RAY until the first socialization of the epoch).
    function _index(address token) internal view returns (uint256 idx) {
        idx = _lossIndex[token];
        if (idx == 0) idx = RAY;
    }

    /// @dev The holder's shares, 0 if they were minted before the token's last wipe-out.
    function _sharesOf(address user, address token) internal view returns (uint256 sh) {
        sh = _shares[user][token];
        uint256 current = lossEpoch[token];
        for (uint256 e = _shareEpoch[user][token]; e < current && sh != 0; e++) {
            sh = Math.mulDiv(sh, epochCarry[token][e], RAY);
        }
    }

    /// @dev Converts the holder's shares into the current epoch's, moving them from the stale sums
    ///      (when minted after the last wipe-out) into totalShares.
    function _syncShares(address user, address token) internal {
        uint256 epoch = lossEpoch[token];
        uint256 from = _shareEpoch[user][token];
        if (from == epoch) return;
        uint256 raw = _shares[user][token];
        if (raw != 0) {
            uint256 sh = _sharesOf(user, token);
            Stale storage st = _stale[token];
            if (from >= st.liveFrom) {
                uint256 restShares = st.shares - raw;
                uint256 v = st.value;
                st.shares = restShares;
                // The last stale holder takes the conversions' rounding remainder with it.
                st.value = restShares == 0 || v <= sh ? 0 : v - sh;
            }
            _shares[user][token] = sh;
            totalShares[token] += sh;
        }
        _shareEpoch[user][token] = epoch;
    }

    function _balanceOf(address user, address token) internal view returns (uint256) {
        uint256 sh = _sharesOf(user, token);
        return sh == 0 ? 0 : Math.mulDiv(sh, _index(token), RAY);
    }

    /// @dev Credits `amount` to the holder: shares minted rounded down, and added to totalShares.
    function _credit(address user, address token, uint256 amount) internal {
        if (amount == 0) return;
        _syncShares(user, token);
        uint256 minted = Math.mulDiv(amount, RAY, _index(token));
        _shares[user][token] += minted;
        totalShares[token] += minted;
    }

    /// @dev Debits `amount` from the holder: shares burned rounded up, and every share when the
    ///      balance left would be 0, so a holder emptied by a debit (or synced via burnDust with
    ///      amount == 0) holds no dust share; totalShares falls by the shares burned.
    function _debit(address user, address token, uint256 amount) internal {
        require(_balanceOf(user, token) >= amount, "CV: insufficient balance");
        _syncShares(user, token);
        _writeDebit(user, token, _shares[user][token], amount, _index(token));
    }

    function _registered(address token) internal view returns (CollateralConfig storage cfg) {
        cfg = collateralConfigs[token];
        require(cfg.token != address(0), "CV: not registered");
    }

    function _staticUint(address target, bytes memory data, bool checkGas)
        internal
        view
        returns (bool ok, uint256 val)
    {
        if (target.code.length == 0) return (false, 0);
        uint256 g = gasleft();
        assembly ("memory-safe") {
            let success := staticcall(gas(), target, add(data, 32), mload(data), 0x00, 0x20)
            if and(checkGas, iszero(success)) {
                if lt(gas(), div(g, 2)) { revert(0, 0) }
            }
            if and(success, iszero(lt(returndatasize(), 0x20))) {
                ok := 1
                val := mload(0x00)
            }
        }
    }

    function _tryPrice(address _oracle, string memory symbol, bool checkGas)
        internal
        view
        returns (bool ok, uint256 pxX18)
    {
        return _staticUint(_oracle, abi.encodeWithSignature("getPrice(string)", symbol), checkGas);
    }

    function _preserveRecovery(
        address token,
        address oldOracle,
        string memory oldSym,
        address newOracle,
        string memory newSym
    ) internal {
        uint256 prev = quoteOracleRestoredAt[token];
        uint256 best = prev;
        (bool oldOk, uint256 oldPx) = _tryPrice(oldOracle, oldSym, false);
        if (!oldOk || oldPx == 0) {
            (bool newOk, uint256 newPx) = _tryPrice(newOracle, newSym, false);
            if (newOk && newPx > 0 && block.timestamp > best) best = block.timestamp;
        } else {
            (, uint256 r) = _staticUint(
                oldOracle, abi.encodeWithSignature("priceResumedAt(string,uint256)", oldSym, uint256(30 minutes)), false
            );
            if (r > block.timestamp) r = block.timestamp;
            if (r > best) best = r;
            (, uint256 s) = _staticUint(oldOracle, abi.encodeWithSignature("sequencerGraceEndsAt()"), false);
            if (s > block.timestamp) s = block.timestamp;
            if (s > best) best = s;
        }
        if (best > prev && block.timestamp < best + 30 minutes) quoteOracleRestoredAt[token] = best;
    }

    function _requirePrice(address _oracle, string memory symbol) internal view {
        (bool ok, uint256 pxX18) = _tryPrice(_oracle, symbol, false);
        require(ok, "CV: oracle cannot price");
        require(pxX18 > 0, "CV: oracle price 0");
    }

    function _value(CollateralConfig storage cfg, uint256 pxX18, uint256 amount) internal view returns (uint256 usdX18) {
        usdX18 = Math.mulDiv(pxX18, amount, cfg.baseUnit);
        if (cfg.haircutBps != 0) {
            usdX18 = Math.mulDiv(usdX18, BPS_DENOMINATOR - cfg.haircutBps, BPS_DENOMINATOR);
        }
    }

    /// @dev Validate collateral config parameters and preserve quote-oracle recovery state when
    ///      changing an existing token's oracleSymbol.
    function _validateAndPreserveRecovery(CollateralConfig storage existing, CollateralConfig calldata cfg) internal {
        require(cfg.baseUnit > 0, "CV: baseUnit zero");
        require(bytes(cfg.oracleSymbol).length > 0, "CV: oracle cannot price");
        // The unit every raw balance is read in: set from the token's decimals at first registration
        // and fixed from then on, so live balances are never reinterpreted.
        uint256 registeredUnit = existing.baseUnit;
        if (registeredUnit == 0) {
            require(cfg.baseUnit == 10 ** uint256(IERC20Metadata(cfg.token).decimals()), "CV: baseUnit != decimals");
        } else {
            require(cfg.baseUnit == registeredUnit, "CV: baseUnit change");
        }
        // A 100% haircut would value every balance at 0 and freeze positions quoted in the token
        require(cfg.haircutBps < BPS_DENOMINATOR, "CV: haircutBps exceeds max");
        require(cfg.liqIncentiveBps <= BPS_DENOMINATOR, "CV: liqIncentiveBps exceeds max");
        address o = oracle;
        if (o != address(0)) {
            bool symChanged = registeredUnit != 0
                && keccak256(bytes(existing.oracleSymbol)) != keccak256(bytes(cfg.oracleSymbol));
            if (registeredUnit == 0 || symChanged) {
                _requirePrice(o, cfg.oracleSymbol);
                if (symChanged) {
                    _preserveRecovery(cfg.token, o, existing.oracleSymbol, o, cfg.oracleSymbol);
                }
            }
        }
    }

    /////////////////////////////////////////////
    //////////External View Functions////////////
    /////////////////////////////////////////////

    /// @notice Get user's internal balance for a token.
    function balanceOf(address user, address token) external view override returns (uint256) {
        return _balanceOf(user, token);
    }

    /// @inheritdoc ICollateralVault
    function lossIndex(address token) external view override returns (uint256) {
        return _index(token);
    }

    /// @inheritdoc ICollateralVault
    function sharesOf(address user, address token) external view override returns (uint256) {
        return _sharesOf(user, token);
    }

    /// @notice Token balance the vault holds (T in the solvency ledger; totalBalances is the liability).
    function totalOf(address token) external view override returns (uint256) {
        return BudgetedTransfer.tokenBalance(token, address(this));
    }

    /// @notice Value a token amount in USD 1e18 using oracleSymbol and baseUnit, applying haircut.
    /// @dev Returns 0 for an unregistered token, a zero amount or a zero oracle price. A disabled
    ///      token takes no new deposits but existing balances keep their value, so positions quoted in
    ///      it can still be managed and wound down. Reverts if the oracle call reverts (e.g. stale
    ///      round or sequencer down); callers must handle that.
    function getTokenValueX18(address token, uint256 amount) external view override returns (uint256 usdX18) {
        CollateralConfig storage cfg = collateralConfigs[token];
        if (cfg.baseUnit == 0 || amount == 0) return 0;

        uint256 pxX18 = Oracle(oracle).getPrice(cfg.oracleSymbol);
        if (pxX18 == 0) return 0;

        usdX18 = _value(cfg, pxX18, amount);
    }

    /// @notice Sum haircut-adjusted USD value across all enabled collaterals for a user.
    /// @dev Skips a token whose oracle price cannot be read (the call reverts or returns 0), so one
    ///      failed feed normally does not make the whole view revert — except if the failed feed
    ///      consumes more than half of the remaining gas (anti-gas-griefing check in `_staticUint`),
    ///      in which case the view reverts. When a token is skipped, the sum is a lower bound: it leaves
    ///      out the balance held in that token. Use getTokenValueX18 for a per-token value that always
    ///      reverts on a failed feed.
    function getAccountCollateralValueX18(address user) external view override returns (uint256 usdX18) {
        address _oracle = oracle;
        uint256 n = registeredTokens.length;
        for (uint256 i = 0; i < n; i++) {
            address t = registeredTokens[i];
            CollateralConfig storage cfg = collateralConfigs[t];
            if (!cfg.enabled) continue;
            uint256 bal = _balanceOf(user, t);
            if (bal == 0) continue;

            (bool ok, uint256 pxX18) = _tryPrice(_oracle, cfg.oracleSymbol, true);
            if (!ok || pxX18 == 0) continue;

            usdX18 += _value(cfg, pxX18, bal);
        }
        return usdX18;
    }

    /// @notice The token's depositPaused flag. Deposits (deposit, depositForMargin) are also refused while
    ///         the token is wipedOut, which this does not report.
    function isDepositPaused(address token) external view override returns (bool) {
        return collateralConfigs[token].depositPaused;
    }

    /// @notice Whether withdrawals are paused for a token.
    function isWithdrawPaused(address token) external view override returns (bool) {
        return collateralConfigs[token].withdrawPaused;
    }

    /// @notice Whether the token is enabled for deposits and counted in getAccountCollateralValueX18.
    function isEnabled(address token) external view override returns (bool) {
        return collateralConfigs[token].enabled;
    }

    /// @notice Read the full configuration for a token.
    function getConfig(address token) external view override returns (CollateralConfig memory) {
        return collateralConfigs[token];
    }

}