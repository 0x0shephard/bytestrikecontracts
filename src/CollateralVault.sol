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
import {Calculations} from "./Libraries/Calculations.sol";
import {BudgetedTransfer, IBudgetedSender} from "./Libraries/BudgetedTransfer.sol";
import {VaultTransfers} from "./Libraries/VaultTransfers.sol";


/// @title CollateralVault
/// @notice Custodial multi-collateral vault for cross-margin accounts.
/// @dev
/// - Holds ERC20 balances per user for a set of registered collateral tokens.
/// - Admins configure per-token risk params, caps, and per-token pause flags.
/// - Only Clearinghouse can move or debit balances (withdrawFor, withdrawWithin, seize, settlePnL,
///   socializeLoss); fees are pushed out by the permissionless ClearingHouse.sweepFees.
/// - Valuation helpers call an external Oracle by symbol and apply haircuts.
/// - While a default admin transfer is pending the outgoing default admin has no powers at all
///   (AdminHandoverRules); VAULT_ADMIN_ROLE holders keep working, so a token can still be paused.
contract CollateralVault is ICollateralVault, IBudgetedSender, AdminHandoverRules, AccessControlEnumerable {

    using SafeERC20 for IERC20;

    /// @notice Address of the price Oracle used for valuation helpers.
    address public oracle;
    /// @notice Clearinghouse contract allowed to execute outflows.
    address public clearinghouse;
    uint256 public constant BPS_DENOMINATOR = 10_000;
    /// @notice Per-token configuration keyed by token address.
    mapping(address token => CollateralConfig) public collateralConfigs;
    /// @dev Per-user shares of each token held in the vault. A balance is shares * lossIndex / 1e27,
    ///      rounded down (balanceOf); a credit mints shares rounded down and a debit burns them rounded
    ///      up (all of them when the balance left would be 0). Below the full index a holder can still
    ///      hold shares worth less than one unit (after socializeLoss, or a small credit), which read
    ///      as a zero balance and no debit reaches; clearDust removes those of zero balances.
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
    ///      except back to RAY when a new epoch starts.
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
    /// @notice Below this index a socialization starts a new epoch, carrying every balance over, so
    ///         the relative rounding of later socializations and credits stays under 1e-18.
    uint256 public constant MIN_INDEX = 1e18;
    /// @notice Set by a wipe-out of the token's balances, which only a liquidation shortfall reaching
    ///         the vault (socializeLoss) causes: one that finds no balance left, one that removes the
    ///         whole total, or one that leaves the liability (totalBalances) below 1e-4 of a whole
    ///         token while a market quoted in the token has open interest
    ///         (ClearingHouse.hasOpenInterest), which voids what is left. Every deposit path, depositForMargin
    ///         included, is then refused until the admin reopens deposits (setPause), because the
    ///         token's open positions have no collateral and new money would bear their later losses.
    ///         An ordinary debit (a withdrawal, a loss or funding debit, a fee sweep) never wipes the
    ///         ledger out or pauses deposits, however little it leaves: until a shortfall reaches the
    ///         vault, a deposit shares later losses pro rata like any other balance.
    ///         setPause(token, false, ...) clears the flag: reopening while positions are still open
    ///         is the admin's explicit choice (for instance to let an arbitrageur deposit and trade
    ///         the mark back so the book can be liquidated), and a later shortfall that empties the
    ///         ledger again sets it again.
    mapping(address token => bool) public wipedOut;
    /// @notice Additional admin role besides DEFAULT_ADMIN_ROLE.
    bytes32 public constant VAULT_ADMIN_ROLE = keccak256("VAULT_ADMIN_ROLE");

    /// @dev Allow DEFAULT_ADMIN_ROLE or VAULT_ADMIN_ROLE.
    modifier onlyAllowed() {
        require(_isActiveAdmin(msg.sender) || _hasLiveRole(VAULT_ADMIN_ROLE, msg.sender), "CV: not allowed");
        _;  
    }

    /// @dev Restrict to the wired Clearinghouse.
    modifier onlyClearingHouse() {
        require(msg.sender == clearinghouse, "CV: not clearinghouse");
        _;
    }

    /// @notice Delay before a scheduled DEFAULT_ADMIN_ROLE transfer can be accepted.
    uint48 public constant INITIAL_DEFAULT_ADMIN_DELAY = 1 days;

    /// @notice Initializes the admin to the deployer.
    /// @dev DEFAULT_ADMIN_ROLE has a single holder and moves only in two steps
    ///      (beginDefaultAdminTransfer, then acceptDefaultAdminTransfer by the new admin after the
    ///      delay); it cannot be renounced (AdminHandoverRules).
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

    function _holdsOtherRoles(address account) internal view override returns (bool) {
        return hasRole(VAULT_ADMIN_ROLE, account);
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

    function _setRoleAdmin(bytes32 role, bytes32 adminRole) internal override(AccessControl, AccessControlDefaultAdminRules) {
        super._setRoleAdmin(role, adminRole);
    }

    /// @notice Set the global Oracle contract used for valuation.
    /// @dev The oracle must be a contract, and it must return a non-zero price now for the symbol of every
    ///      registered token the vault owes to a holder (a positive liability, totalBalances) or that
    ///      quotes a market with open interest (ClearingHouse.hasOpenInterest): valuing a credited
    ///      balance, or a position quoted in the token, through an oracle that cannot price it
    ///      reverts top-ups, closes, liquidations and withdrawals. Which tokens need a price is read
    ///      from the vault's own ledger and the clearing house, never from the vault's raw token
    ///      balance: tokens sent to the vault outside deposit belong to no holder and are never
    ///      valued, so a plain transfer cannot make a migration revert. Shares worth less than one
    ///      unit on holders whose balance is 0 (left by a socialized loss) keep a liability of
    ///      their own; clearDust removes them, so a retired token needs no price.
    /// @param _oracle Oracle address implementing getPrice(symbol) returning 1e18 price.
    function setOracle(address _oracle) external onlyAllowed override {
        require(_oracle.code.length != 0, "CV: oracle=0");
        address[] memory tokens = registeredTokens;
        for (uint256 i = 0; i < tokens.length; i++) {
            if (_liability(tokens[i]) == 0 && !_openInterest(tokens[i])) continue;
            try Oracle(_oracle).getPrice(collateralConfigs[tokens[i]].oracleSymbol) returns (uint256 pxX18) {
                require(pxX18 > 0, "CV: oracle price 0");
            } catch {
                revert("CV: oracle cannot price");
            }
        }
        oracle = _oracle;
        emit OracleSet(_oracle);
    }

    /// @notice Wire the Clearinghouse that can initiate outflows. Can only be called once.
    /// @dev DEFAULT_ADMIN_ROLE only (frozen during a default admin handover, AdminHandoverRules): the
    ///      slot is write-once on a non-upgradeable vault, so VAULT_ADMIN_ROLE cannot set it. The
    ///      target must be a contract that already names this vault (ClearingHouse.vault): an EOA,
    ///      the ClearingHouse implementation instead of its proxy, another contract, or a proxy
    ///      initialized with another vault would consume the slot and leave the vault unusable.
    /// @param _clearinghouse Clearinghouse proxy address (UUPS — address never changes).
    function setClearinghouse(address _clearinghouse) external onlyRole(DEFAULT_ADMIN_ROLE) override {
        require(clearinghouse == address(0), "CV: CH already set");
        require(_clearinghouse != address(0), "CV: CH=0");
        require(_clearinghouse.code.length != 0, "CV: CH not a contract");
        (bool ok, bytes memory ret) = _clearinghouse.staticcall(abi.encodeWithSignature("vault()"));
        require(ok && ret.length == 32 && abi.decode(ret, (address)) == address(this), "CV: CH vault mismatch");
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
        CollateralConfig memory stored = _storeConfig(cfg);
        emit CollateralRegistered(
            cfg.token,
            stored.baseUnit,
            stored.haircutBps,
            stored.liqIncentiveBps,
            stored.cap,
            stored.accountCap,
            stored.enabled,
            stored.depositPaused,
            stored.withdrawPaused,
            stored.oracleSymbol
        );
    }

    /// @notice Update an existing token's configuration.
    /// @dev The stored pause flags of a registered token are kept (see _storeConfig). Only a token
    ///      already registered (registerCollateral) can be updated: registration, with its
    ///      CollateralRegistered event and its entry in registeredTokens, happens only there.
    /// @param token Collateral token address to update.
    /// @param cfg New configuration values.
    function setCollateralParams(address token, CollateralConfig calldata cfg) external onlyAllowed override {
        require(cfg.token == token, "CV: token mismatch");
        require(collateralConfigs[token].token != address(0), "CV: not registered");
        CollateralConfig memory stored = _storeConfig(cfg);
        emit CollateralParamsUpdated(
            token,
            stored.baseUnit,
            stored.haircutBps,
            stored.liqIncentiveBps,
            stored.cap,
            stored.accountCap,
            stored.enabled,
            stored.depositPaused,
            stored.withdrawPaused,
            stored.oracleSymbol
        );
    }

    /// @dev Validates and stores `cfg`. A token registered for the first time is added to
    ///      registeredTokens and takes the supplied pause flags. An already registered token keeps
    ///      its stored depositPaused and withdrawPaused: only setPause changes them (and a wipe-out
    ///      sets depositPaused), so a parameter update composed before an emergency pause cannot
    ///      lift it. Returns the config as stored.
    function _storeConfig(CollateralConfig calldata cfg) internal returns (CollateralConfig memory stored) {
        _validateConfig(cfg);
        stored = cfg;
        CollateralConfig storage slot = collateralConfigs[cfg.token];
        if (slot.token == address(0)) {
            registeredTokens.push(cfg.token);
        } else {
            stored.depositPaused = slot.depositPaused;
            stored.withdrawPaused = slot.withdrawPaused;
        }
        collateralConfigs[cfg.token] = stored;
    }

    /// @notice Update per-token deposit/withdraw pause flags.
    /// @dev Reopening deposits after a wipe-out (wipedOut) requires the vault to hold at least what
    ///      it owes: every balance and the units the clearing house holds in it for no account
    ///      (funding pots and surplus; ClearingHouse.checkReopen), and reverts "CV: insolvent" otherwise. A book whose uncovered shortfall
    ///      left it insolvent stays closed to new deposits, which would otherwise pay out the old
    ///      book's claims, until the gap is made good.
    function setPause(address token, bool depositsPaused, bool withdrawalsPaused) external onlyAllowed override {
        // A mistyped token would otherwise report a pause while the live token stays open
        require(collateralConfigs[token].token != address(0), "CV: not registered");
        if (!depositsPaused && wipedOut[token]) {
            (bool ok,) = _chView(abi.encodeWithSignature("checkReopen(address)", token));
            require(ok, "CV: insolvent");
            wipedOut[token] = false;
        }
        CollateralConfig storage cfg = collateralConfigs[token];
        cfg.depositPaused = depositsPaused;
        cfg.withdrawPaused = withdrawalsPaused;
        emit PauseUpdated(token, depositsPaused, withdrawalsPaused);
    }

    /// @notice Deposit collateral into the vault for a user.
    /// @dev Uses balance delta to support fee-on-transfer tokens. Caps of 0 mean unlimited. Both caps
    /// are read from the ledger: accountCap against the holder's balance, cap against the token's
    /// total credited liability (totalBalances), never against the vault's raw token balance.
    /// Reverts if token disabled or deposits paused. Caller must have approved tokens.
    /// @param token ERC20 collateral token.
    /// @param amount Amount to transferFrom.
    /// @param onBehalfOf Account whose internal balance increases.
    /// @return received Actual amount credited after transfer fees, if any.
    function deposit(address token, uint256 amount, address onBehalfOf) external onlyClearingHouse override returns (uint256 received) {
        CollateralConfig memory cfg = collateralConfigs[token];
        require(cfg.enabled, "CV: token disabled");
        // After a wipe-out only setPause reopens deposits (setCollateralParams does not clear wipedOut).
        require(!cfg.depositPaused && !wipedOut[token], "CV: deposits paused");
        require(amount > 0, "CV: amount=0");
        require(onBehalfOf != address(0), "CV: zero address");
        
        // Pull tokens and compute the exact received by checking the balance delta.
        uint256 beforeBal = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(onBehalfOf, address(this), amount);
        received = IERC20(token).balanceOf(address(this)) - beforeBal;
        // Enforce caps (0 means unlimited) using the credited amount.
        if (cfg.accountCap != 0) {
            require(_balanceOf(onBehalfOf, token) + received <= cfg.accountCap, "CV: account cap");
        }
        _creditDeposit(onBehalfOf, token, received);
        // The token cap bounds the deposits the vault has credited (its liability, totalBalances),
        // not its raw token balance: tokens sent to the vault outside deposit belong to no holder and
        // must not use up deposit capacity.
        if (cfg.cap != 0) {
            require(_liability(token) <= cfg.cap, "CV: token cap");
        }
        emit Deposit(msg.sender, token, amount, onBehalfOf, received);
        return received;

    }

    /// @notice Deposit collateral that ClearingHouse adds to an open position's margin. CH only.
    /// @dev Refused after a wipe-out until the admin reopens deposits (wipedOut). Otherwise ignores
    /// the deposit pause, the caps and the enabled flag, so a position can be topped up
    /// while they bind, including while its quote token is being retired (disabled for new deposits);
    /// ClearingHouse.depositMargin bounds each top-up by the position's shortfall from its initial margin.
    /// @param token ERC20 collateral token.
    /// @param amount Amount to transferFrom.
    /// @param onBehalfOf Account whose internal balance increases.
    /// @return received Actual amount credited after transfer fees, if any.
    function depositForMargin(address token, uint256 amount, address onBehalfOf) external onlyClearingHouse override returns (uint256 received) {
        require(amount > 0, "CV: amount=0");
        require(onBehalfOf != address(0), "CV: zero address");
        require(!wipedOut[token], "CV: deposits paused");

        uint256 beforeBal = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(onBehalfOf, address(this), amount);
        received = IERC20(token).balanceOf(address(this)) - beforeBal;
        _creditDeposit(onBehalfOf, token, received);
        emit Deposit(msg.sender, token, amount, onBehalfOf, received);
    }

    /// @notice Withdraw collateral on behalf of a user to a destination address. CH only.
    /// @dev Uses balance deltas on both sides. `received` is what the destination actually got (less
    /// than `amount` for a recipient-side transfer fee). If the token takes more than `amount` from
    /// the vault (a sender-side surcharge), the extra is debited from the same user's balance too, so
    /// the vault never holds less than the remaining claims; the withdrawal reverts when the user's
    /// balance cannot cover it (withdraw less, leaving room for the surcharge).
    /// @param user Account whose balance is decreased.
    /// @param token ERC20 token to withdraw.
    /// @param amount Amount to transfer out of the vault.
    /// @param to Destination address receiving the tokens.
    /// @return received Actual amount received by destination (may be less due to transfer fees).
    function withdrawFor(address user, address token, uint256 amount, address to) external onlyClearingHouse override returns (uint256 received) {
        require(!collateralConfigs[token].withdrawPaused, "CV: withdrawals paused");
        require(amount > 0, "CV: amount=0");
        require(user != address(0), "CV: zero address");
        require(to != address(0), "CV: to zero address");
        // The amount is debited before the transfer, so no token callback sees it still credited.
        _syncShares(user, token);
        uint256 burned = _shares[user][token];
        _debit(user, token, amount);
        burned -= _shares[user][token];

        // Balance deltas: what the destination received and what the vault actually lost
        uint256 balanceBefore = IERC20(token).balanceOf(to);
        uint256 vaultBefore = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransfer(to, amount);
        received = IERC20(token).balanceOf(to) - balanceBefore;
        uint256 lost = vaultBefore - IERC20(token).balanceOf(address(this));

        // Sender-side surcharge: the vault lost more than `amount`; the withdrawing account pays it.
        // The amount and the surcharge are debited as one (one share burn rounded up), so a
        // withdrawal of the whole balance less the surcharge is not refused for a second rounding:
        // the amount's burn is put back and the whole loss debited in its place.
        if (lost > amount) {
            _shares[user][token] += burned;
            totalShares[token] += burned;
            require(_balanceOf(user, token) >= lost, "CV: surcharge exceeds balance");
            emit WithdrawSurcharge(user, token, lost - amount);
            _debit(user, token, lost);
        }

        emit Withdraw(msg.sender, user, token, amount, to, received);
    }

    /// @inheritdoc ICollateralVault
    /// @dev withdrawFor sends `amount` and charges a sender-side surcharge to the rest of the user's
    ///      balance, which suits a trader. The protocol's own withdrawals (a fee router's booked fees,
    ///      a market's funding surplus) hold exactly the amount they send, so here the surcharge comes
    ///      out of `budget` itself: less is sent (BudgetedTransfer.sendWithin), possibly nothing, and
    ///      the caller keeps what was not debited booked. Less is sent only on proof that the whole
    ///      does not fit the budget and the vault's balance; any other failure reverts (see
    ///      BudgetedTransfer).
    function withdrawWithin(address user, address token, uint256 budget, address to)
        external
        onlyClearingHouse
        override
        returns (uint256 received, uint256 debited)
    {
        require(!collateralConfigs[token].withdrawPaused, "CV: withdrawals paused");
        require(budget > 0, "CV: amount=0");
        require(to != address(0), "CV: to zero address");
        // `user` 0 sends tokens the vault holds for no account (a market's funding surplus, which the
        // clearing house books): no balance is checked or debited, and the caller keeps the booking
        // (ClearingHouseFunding.sweepFundingSurplus sends only what the vault holds beyond every
        // balance).
        if (user != address(0)) require(_balanceOf(user, token) >= budget, "CV: insufficient balance");

        uint256 balanceBefore = IERC20(token).balanceOf(to);
        // A token without a surcharge goes out whole in one transfer; with one, less is sent so the
        // vault's loss fits `budget`, possibly nothing.
        uint256 sent;
        (sent, debited) = VaultTransfers.sendWithin(IERC20(token), to, budget, budget);
        received = IERC20(token).balanceOf(to) - balanceBefore;
        // The ledger never keeps more than the vault kept.
        if (debited < sent) debited = sent;
        if (user != address(0)) _debit(user, token, debited);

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
    /// Credits are backed by debits from other traders' losses, maintaining vault solvency.
    /// @param user Account whose balance is adjusted.
    /// @param token Collateral token for the settlement.
    /// @param amount Signed PnL in token's native decimals. Positive = profit, negative = loss.
    function settlePnL(address user, address token, int256 amount) external onlyClearingHouse override {
        require(user != address(0), "CV: zero address");
        if (amount > 0) {
            _credit(user, token, uint256(amount));
        } else if (amount < 0) {
            _debit(user, token, uint256(-amount));
        } else {
            // A zero settlement converts the holder's shares into the current loss epoch
            // (ClearingHouse.syncShares), so a stale holder whose balance rounds to nothing stops
            // counting in the stale liability.
            _syncShares(user, token);
        }
        emit PnLSettled(user, token, amount);
    }

    /// @inheritdoc ICollateralVault
    /// @dev The index falls by the ratio (total - removed) / total, rounded down, so every balance
    ///      falls in proportion and the liability (derived from the shares) by at least `removed`.
    ///      Removing the whole total (a wipe-out) starts a new epoch: every existing share is worth
    ///      nothing and the index is reset, so later deposits are not cut by the past loss. A loss that
    ///      finds no balance left (total == 0) removes nothing but is a wipe-out all the same: deposits
    ///      pause, so a new deposit cannot join a book whose open positions have no collateral, and
    ///      shares worth less than one unit in all are voided. A cut that would leave the liability
    ///      below 1e-4 of a whole token (at least 1 unit) while a market quoted in the token still has
    ///      open interest is a wipe-out too: the shortfall shows the book is insolvent, and that dust
    ///      cannot back what is still open. These are the only wipe-outs: an ordinary debit never
    ///      sets wipedOut or pauses deposits. amount == 0 is a no-op.
    function socializeLoss(address token, uint256 amount) external onlyClearingHouse override returns (uint256 removed) {
        if (amount == 0) return 0;
        uint256 total = _liability(token);
        removed = amount < total ? amount : total;
        uint256 left = total - removed;
        uint256 newIndex = left == 0 ? 0 : Calculations.mulDiv(_index(token), left, total);
        if (newIndex != 0) {
            uint256 dust = collateralConfigs[token].baseUnit / 1e4;
            if (dust == 0) dust = 1;
            // The liability the cut leaves (the shares valued at the new index, as _liability reads
            // them after either branch below).
            if (
                Calculations.mulDiv(totalShares[token] + _stale[token].value, newIndex, RAY) < dust
                    && _openInterest(token)
            ) newIndex = 0;
        }
        if (newIndex == 0) {
            // A wipe-out (nothing, less than one unit in 1e18, or dust behind open interest left):
            // every balance goes, and deposits pause, because the token's open positions now have
            // no collateral and a new deposit would bear their later losses. The admin reopens
            // deposits (setPause) once that book is closed. The whole total is removed; what that
            // takes beyond `amount` is owned by no one (ClearingHouse books it as surplus).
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
                st.value = Calculations.mulDiv(cur + st.value, newIndex, RAY);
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
    ///      is at least the sum of balanceOf (each balance rounds down on its own) and above it by
    ///      less than one unit per holder, and only after a socialized loss. A credit raises it
    ///      by at most the amount credited and a debit lowers it by at least the amount debited, so
    ///      the vault's tokens keep covering it. It is 0 when no holder has shares.
    function totalBalances(address token) external view override returns (uint256) {
        return _liability(token);
    }

    function _liability(address token) internal view returns (uint256) {
        uint256 sh = totalShares[token] + _stale[token].value;
        uint256 idx = _index(token);
        return idx == RAY ? sh : Calculations.mulDiv(sh, idx, RAY);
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
            sh = Calculations.mulDiv(sh, epochCarry[token][e], RAY);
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
        if (sh == 0) return 0;
        uint256 idx = _index(token);
        return idx == RAY ? sh : Calculations.mulDiv(sh, idx, RAY);
    }

    /// @dev Whether the clearing house reports an open position on a market quoted in `token`
    ///      (ClearingHouse.hasOpenInterest). Asked only by socializeLoss, once a liquidation shortfall
    ///      would leave the liability below 1e-4 of a whole token: the shortfall shows the book is
    ///      insolvent, and that dust cannot back what is still open, so the ledger is wiped out. A
    ///      clearing house that does not answer (no code, or no such function) counts as no open
    ///      position.
    ///      A call that failed for want of gas reverts instead (_chView), so a caller cannot starve
    ///      the check to skip the wipe-out.
    function _openInterest(address token) internal view returns (bool) {
        (bool ok, bytes memory ret) = _chView(abi.encodeWithSignature("hasOpenInterest(address)", token));
        return ok && ret.length >= 32 && abi.decode(ret, (bool));
    }

    /// @dev Static call of the clearing house. A call that failed for want of gas (less than half the
    ///      gas it was given left after it) reverts instead of returning, so a caller cannot starve a
    ///      check to skip it.
    function _chView(bytes memory data) internal view returns (bool ok, bytes memory ret) {
        uint256 g = gasleft();
        (ok, ret) = clearinghouse.staticcall(data);
        if (!ok) require(gasleft() >= g / 2, "CV: out of gas");
    }

    /// @dev Credits `amount` to the holder: shares minted rounded down, and added to totalShares.
    function _credit(address user, address token, uint256 amount) internal {
        if (amount == 0) return;
        _syncShares(user, token);
        uint256 idx = _index(token);
        uint256 minted = idx == RAY ? amount : Calculations.mulDiv(amount, RAY, idx);
        _shares[user][token] += minted;
        totalShares[token] += minted;
    }

    /// @dev Credits a deposit. A deposit that would leave its holder with shares but a balance of 0
    ///      (one unit at an index below RAY mints a share worth less than a unit) is refused: the
    ///      depositor would lose it, and the share would keep a liability no withdrawal can clear.
    function _creditDeposit(address user, address token, uint256 amount) internal {
        _credit(user, token, amount);
        require(_balanceOf(user, token) != 0, "CV: deposit rounds to 0");
    }

    /// @notice Removes the shares of holders whose balance of `token` is 0.
    /// @dev A socialized loss can leave a holder with shares worth less than one unit (balanceOf 0);
    ///      a holder can clear them only through a debit, which needs a balance. They still count in
    ///      the token's liability (totalBalances), so they would hold cap headroom and keep setOracle
    ///      requiring a price for a token whose every balance is 0. Anyone may remove them: they are
    ///      worth nothing now and an index never rises, so they can never be worth anything without a
    ///      new credit. Holders with a positive balance or no shares are skipped.
    function clearDust(address token, address[] calldata holders) external {
        for (uint256 i = 0; i < holders.length; i++) {
            address user = holders[i];
            if (_shares[user][token] == 0 || _balanceOf(user, token) != 0) continue;
            _syncShares(user, token);
            uint256 sh = _shares[user][token];
            _shares[user][token] = 0;
            totalShares[token] -= sh;
            emit DustCleared(user, token, sh);
        }
    }

    /// @dev Debits `amount` from the holder: shares burned rounded up, and every share when the
    ///      balance left would be 0, so a holder emptied by a debit holds no share; totalShares falls
    ///      by the shares burned. Reverts if the balance is smaller.
    function _debit(address user, address token, uint256 amount) internal {
        if (amount == 0) return;
        require(_balanceOf(user, token) >= amount, "CV: insufficient balance");
        _syncShares(user, token);
        uint256 idx = _index(token);
        uint256 sh = _shares[user][token];
        uint256 rest;
        if (idx == RAY) {
            rest = sh - amount;
        } else {
            uint256 burn = Calculations.mulDivRoundingUp(amount, RAY, idx);
            rest = burn < sh ? sh - burn : 0;
            if (Calculations.mulDiv(rest, idx, RAY) == 0) rest = 0;
        }
        _shares[user][token] = rest;
        totalShares[token] -= sh - rest;
    }

    /// @dev Validate collateral config parameters to prevent division-by-zero
    /// and underflow in valuation helpers.
    function _validateConfig(CollateralConfig calldata cfg) internal view {
        require(cfg.baseUnit > 0, "CV: baseUnit zero");
        // The unit every raw balance is read in: set from the token's decimals at first registration
        // and fixed from then on, so live balances are never reinterpreted.
        uint256 registeredUnit = collateralConfigs[cfg.token].baseUnit;
        if (registeredUnit == 0) {
            require(cfg.baseUnit == 10 ** uint256(IERC20Metadata(cfg.token).decimals()), "CV: baseUnit != decimals");
        } else {
            require(cfg.baseUnit == registeredUnit, "CV: baseUnit change");
        }
        // Every balance is valued through the symbol's price. The symbol must be priced when it is
        // first set or changed; an update that keeps it is not refused while its feed is down, so a
        // token can still be disabled or its caps lowered during an outage.
        require(bytes(cfg.oracleSymbol).length != 0, "CV: no oracle symbol");
        if (
            oracle != address(0)
                && (registeredUnit == 0
                    || keccak256(bytes(cfg.oracleSymbol)) != keccak256(bytes(collateralConfigs[cfg.token].oracleSymbol)))
        ) {
            require(Oracle(oracle).getPrice(cfg.oracleSymbol) != 0, "CV: oracle price 0");
        }
        // A 100% haircut would value every balance at 0 and freeze positions quoted in the token
        require(cfg.haircutBps < BPS_DENOMINATOR, "CV: haircutBps exceeds max");
        require(cfg.liqIncentiveBps <= BPS_DENOMINATOR, "CV: liqIncentiveBps exceeds max");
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
        return IERC20(token).balanceOf(address(this));
    }

    /// @notice Value a token amount in USD 1e18 using oracleSymbol and baseUnit, applying haircut.
    /// @dev Returns 0 for an unregistered token, a zero amount or a zero oracle price. A disabled
    ///      token takes no new deposits but existing balances keep their value, so positions quoted in
    ///      it can still be managed and wound down. Reverts if the oracle call reverts (e.g. stale
    ///      round or sequencer down); callers must handle that.
    function getTokenValueX18(address token, uint256 amount) external view override returns (uint256 usdX18) {
        CollateralConfig memory cfg = collateralConfigs[token];
        if (cfg.baseUnit == 0 || amount == 0) return 0;

        uint256 pxX18 = Oracle(oracle).getPrice(cfg.oracleSymbol);
        if (pxX18 == 0) return 0;

        // Normalize by base unit and apply haircut (mulDiv avoids uint256 overflow)
        usdX18 = Calculations.mulDiv(pxX18, amount, cfg.baseUnit);
        if (cfg.haircutBps != 0) {
            usdX18 = Calculations.mulDiv(usdX18, BPS_DENOMINATOR - cfg.haircutBps, BPS_DENOMINATOR);
        }
    }

    /// @notice Sum haircut-adjusted USD value across all enabled collaterals for a user.
    /// @dev Skips a token whose oracle price cannot be read (the call reverts or returns 0), so one
    ///      failed feed does not make the whole view revert. The sum is then a lower bound: it leaves
    ///      out the balance held in that token. Use getTokenValueX18 for a per-token value that
    ///      reverts on a failed feed.
    function getAccountCollateralValueX18(address user) external view override returns (uint256 usdX18) {
        address[] memory tokens = registeredTokens;
        for (uint256 i = 0; i < tokens.length; i++) {
            CollateralConfig memory cfg = collateralConfigs[tokens[i]];
            if (!cfg.enabled) continue;
            uint256 bal = _balanceOf(user, tokens[i]);
            if (bal == 0) continue;

            // A low-level call, so an unset or codeless oracle, or one returning short data, is skipped
            // as a failed feed instead of reverting the view.
            (bool ok, bytes memory ret) =
                oracle.staticcall(abi.encodeCall(Oracle.getPrice, (cfg.oracleSymbol)));
            if (!ok || ret.length < 32) continue;
            uint256 pxX18 = abi.decode(ret, (uint256));
            if (pxX18 == 0) continue;

            uint256 v = Calculations.mulDiv(pxX18, bal, cfg.baseUnit);
            if (cfg.haircutBps != 0) {
                v = Calculations.mulDiv(v, BPS_DENOMINATOR - cfg.haircutBps, BPS_DENOMINATOR);
            }
            usdX18 += v;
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