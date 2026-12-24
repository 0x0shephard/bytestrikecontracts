//SPDX-License-Identifier:MIT
pragma solidity 0.8.28;

import {IClearingHouse} from "./Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "./Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "./Interfaces/IMarketRegistry.sol";
import {IVAMM} from "./Interfaces/IVAMM.sol";
import {IOracle} from "./Interfaces/IOracle.sol";
import {Calculations} from "./Libraries/Calculations.sol";
import {HandoverOwnableUpgradeable} from "./Libraries/HandoverOwnableUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {IInsuranceFund} from "./Interfaces/IInsuranceFund.sol";
import {IFeeRouter} from "./Interfaces/IFeeRouter.sol";
import {ClearingHouseLiquidation} from "./ClearingHouseLiquidation.sol";
import {IArbSys} from "./ClearingHouseLogicBase.sol";

/// @notice The central contract for managing user positions, margin, and trade settlement for perpetual vAMM markets.
/// @dev It interacts with various components like the CollateralVault, MarketRegistry, and vAMMs.
contract ClearingHouse is Initializable, HandoverOwnableUpgradeable, UUPSUpgradeable, ReentrancyGuardTransient, IClearingHouse {
    using Calculations for uint256;
    using EnumerableSet for EnumerableSet.AddressSet;

    // =========================================================================
    // Storage layout — must match ClearingHouseLogicBase (inherited by every module) exactly.
    // Do NOT reorder or insert variables without updating ClearingHouseLogicBase.
    // Slots 11-12 are used here only; ClearingHouseLogicBase holds placeholders for them. Slots 13-14
    // are typed mappings there too, read by the modules.
    // =========================================================================

    /// @notice Address of the collateral vault contract.
    address public vault;           // slot 0
    /// @notice Address of the market registry contract.
    address public marketRegistry;  // slot 1

    /// @notice Mapping of whitelisted liquidator addresses.
    mapping(address user => bool isWhitelisted) public whitelistedLiquidators; // slot 2
    /// @notice Mapping from user address to their position in a specific market (read with getPosition;
    ///         the struct has too many members for an automatic getter).
    mapping(address user => mapping(bytes32 marketId => PositionView)) internal positions; // slot 3
    /// @notice Mapping of total margin reserved by a user across all their positions.
    mapping(address user => uint256 amount) public _totalReservedMargin; // slot 4
    /// @notice Mapping of risk parameters for each market.
    mapping(bytes32 marketId => MarketRiskParams) public marketRiskParams; // slot 5
    /// @notice Mapping of active market IDs per user for withdrawal checks.
    mapping(address user => bytes32[] marketIds) private _userActiveMarkets; // slot 6
    /// @notice Helper mapping to check if a market is in user's active list.
    mapping(address user => mapping(bytes32 marketId => bool)) private _isMarketActive; // slot 7

    /// @notice Basis points denominator (100% = 10000)
    uint256 public constant BPS_DENOMINATOR = 10_000;
    /// @notice Precision for price and value calculations (1e18)
    uint256 public constant PRECISION = 1e18;

    /// @notice Total uncompensated bad debt accumulated across all liquidations
    uint256 public totalBadDebt; // slot 8

    /// @notice Total long open interest per market (base units, 1e18).
    mapping(bytes32 marketId => uint256) public totalLongOI; // slot 9
    /// @notice Total short open interest per market (base units, 1e18).
    mapping(bytes32 marketId => uint256) public totalShortOI; // slot 10

    /// @notice Address that can add and remove allowlisted traders alongside the owner.
    address public allowlistManager; // slot 11
    /// @notice Whether trader functions are restricted to allowlisted wallets.
    bool public allowlistEnforced; // slot 11 (packed with allowlistManager)
    /// @notice Wallets allowed to call trader functions while the allowlist is enforced.
    mapping(address trader => bool isAllowed) public allowedTraders; // slot 12

    /// @notice Per-market caps on aggregate open interest (gross and net, base units).
    mapping(bytes32 marketId => OpenInterestCaps) public openInterestCaps; // slot 13

    /// @notice Per-market limit on how far below (long) or above (short) the index the pre-trade vAMM
    ///         mark may be for a liquidation to proceed, in bps.
    /// @dev 0 means DEFAULT_LIQUIDATION_PRICE_BAND_BPS. Read through liquidationPriceBandBps().
    mapping(bytes32 marketId => uint256 bandBps) internal _liquidationPriceBandBps; // slot 14

    /// @notice Funding surplus per market, in quote-token units: what payers paid into the vault beyond
    ///         the receiving side's credit, owed to the market's insurance fund. Moved by sweepFundingSurplus.
    /// @dev Mirrored in ClearingHouseLogic, which books it at funding settlement.
    mapping(bytes32 marketId => uint256 amount) public fundingSurplus; // slot 15

    /// @notice Trade fees booked to a fee router's vault balance because pushing them out failed.
    /// @dev Mirrored in ClearingHouseLogic, which routes trade fees.
    mapping(address feeRouter => mapping(address token => uint256 amount)) public pendingTradeFees; // slot 16
    /// @notice Liquidation penalty shares booked to a fee router's vault balance because pushing them out failed.
    mapping(address feeRouter => mapping(address token => uint256 amount)) public pendingLiqPenalties; // slot 17

    /// @notice Per-market holding fee rate and accrual index (see ClearingHouseFunding.setHoldingFeeRate).
    /// @dev Mirrored in ClearingHouseFunding, which accrues and charges it at funding settlement.
    mapping(bytes32 marketId => HoldingFee) public holdingFees; // slot 18
    /// @dev vAMM.liveFundingSeconds at the market's last holding fee accrual before the fee followed
    ///      the index (no longer read; see holdingFeeIndexSecondsAt).
    mapping(bytes32 marketId => uint256) internal holdingFeeLiveSecondsAt; // slot 19

    /// @notice Margin each position received through depositMargin and may not take out again with
    ///         removeMargin (IClearingHouse.MarginLock).
    /// @dev Mirrored in ClearingHouseLogicBase; written by ClearingHouseViews.lockMarginTopUp.
    mapping(address account => mapping(bytes32 marketId => MarginLock)) public marginLocks; // slot 20

    /// @notice Funding pot per market, in quote-token units: funding actually collected from payers
    ///         (net of the surplus share booked to fundingSurplus) plus what the shortfall waterfall
    ///         covered of a liquidated payer's unpaid funding, less what receivers were paid. Tokens
    ///         in the vault that belong to no balance. Receivers are paid only from it.
    /// @dev Mirrored in ClearingHouseLogicBase. Written down by a liquidation shortfall only once every
    ///      vault balance in its quote token is gone, after the pro-rata cut of those balances
    ///      (ClearingHouseViews.coverShortfall, step 4).
    mapping(bytes32 marketId => uint256 units) public fundingPot; // slot 21

    /// @notice Funding credit an account is owed in a market that the pot could not pay yet, in quote
    ///         value (1e18). Not a vault balance, not margin, not withdrawable; paid from the market's
    ///         pot at any later funding settlement of the account in that market, also after the
    ///         position is closed.
    /// @dev Mirrored in ClearingHouseLogicBase.
    mapping(address account => mapping(bytes32 marketId => uint256 valueX18)) public fundingClaims; // slot 22

    /// @notice Running totals of the liquidation shortfall waterfall per quote token
    ///         (IClearingHouse.ShortfallStats).
    /// @dev Mirrored in ClearingHouseLogicBase.
    mapping(address quoteToken => ShortfallStats) public shortfallStats; // slot 23

    /// @dev vAMM.liveIndexSeconds at the market's last holding fee accrual (ClearingHouseFunding).
    ///      Replaces holdingFeeLiveSecondsAt (slot 19, no longer read) as the holding fee's clock.
    mapping(bytes32 marketId => uint256) internal holdingFeeIndexSecondsAt; // slot 24

    /// @dev Deprecated: keeper shares once deferred while a sibling position's loss could not be
    ///      measured. A keeper is now paid at the liquidation or not at all. Never read or written.
    mapping(address account => mapping(address quoteToken => mapping(address keeper => KeeperShare))) internal
        _deprecatedDeferredKeeperShares; // slot 25
    /// @dev Deprecated: the value of the deferred keeper shares, kept when they were booked at a value.
    ///      Never read or written.
    mapping(address account => mapping(address quoteToken => uint256 valueX18)) internal _deprecatedDeferredKeeperTotal; // slot 26
    /// @notice Token units of the protocol's liquidation penalty share each open position still owes:
    ///         collected as far as the loss room allows when each penalty episode ends, from free
    ///         collateral only while the position stays open (the rest stays owed), and settled at
    ///         the latest when the position closes. The only record of an owed penalty share.
    mapping(address account => mapping(bytes32 marketId => uint256 units)) public liquidationPenaltyOwedUnits; // slot 27
    /// @dev Fraction of a token unit of each market's funding surplus share paid but not yet booked to
    ///      fundingSurplus (it is booked in whole units); held in the pot until it adds up to a unit.
    mapping(bytes32 marketId => uint256 valueX18) internal fundingSurplusCarryX18; // slot 28
    /// @dev Deprecated: the keepers holding a deferred share. Never read or written.
    mapping(address account => mapping(address quoteToken => address[] keepers)) internal _deprecatedDeferredKeepers; // slot 29
    /// @dev Deprecated: markets whose closed position once kept an owed protocol share. A closing
    ///      position's share is now collected or forgiven when it closes. Never read or written.
    mapping(address account => mapping(address quoteToken => bytes32[] marketIds)) internal _deprecatedClosedShareMarkets; // slot 30
    /// @notice Units of each quote token's uncovered liquidation shortfalls (ShortfallStats.uncovered)
    ///         not yet taken off realized profits: a winner's realized profit is credited only
    ///         beyond what is left here, so closes cannot mint balances the vault holds no tokens for.
    mapping(address quoteToken => uint256 units) public uncoveredLeft; // slot 31
    /// @dev CollateralVault.lossEpoch of the quote token when the position's owed penalty share units
    ///      were booked: a wipe-out since voids them (liquidationPenaltyOwedUnits).
    mapping(address account => mapping(bytes32 marketId => uint256 epoch)) internal liquidationPenaltyOwedEpoch; // slot 32
    /// @dev Block (_blockNumber) of the market's most recent liquidation: no position may be opened
    ///      or closed on the market in that block (SameBlockPostLiquidationTrade).
    mapping(bytes32 marketId => uint256 blockNumber) internal _lastLiquidationBlock; // slot 33

    /// @notice Band used when a market has none set: 5%.
    uint256 public constant DEFAULT_LIQUIDATION_PRICE_BAND_BPS = 500;
    /// @notice Narrowest liquidation price band a market may have, and so the smallest allowed gap
    ///         mmrBps - liquidationPenaltyBps: 1%. A narrower band blocks the next liquidation of a
    ///         long (short) as soon as one liquidation leaves the mark that far below (above) the index.
    uint256 public constant MIN_LIQUIDATION_BAND_BPS = 100;
    /// @notice Time after the quote oracle's post-restart sequencer grace period, and after the quote
    ///         price becomes readable again following a stale round, during which liquidation stays
    ///         closed, so traders can top up first. Mirrored in ClearingHouseLiquidation, which
    ///         enforces it (_checkLiquidationWindow).
    uint256 public constant LIQUIDATION_REACTION_WINDOW = 30 minutes;

    // =========================================================================
    // Logic contract (immutable — embedded in implementation bytecode, not proxy storage)
    // =========================================================================

    /// @notice Address of ClearingHouseLogic — called via delegatecall for heavy functions.
    address private immutable _logic;
    /// @notice ClearingHouseFunding (constructor argument): funding settlement, the fee pushes and
    ///         sweeps and the rarely used admin setters, by delegatecall.
    address private immutable _funding;
    /// @notice ClearingHouseLiquidation, deployed by the constructor: liquidation, the penalty episode
    ///         end, by delegatecall.
    address private immutable _liquidation;

    // Custom errors
    error AmountZero();
    error BelowMinSize();
    error DeadlineExpired();
    error ExceedsMarginTopUp();
    error ExceedsMaxSize();
    error ExceedsMaxGrossOI();
    error ExceedsMaxNetOI();
    error HasLiquidatablePosition();
    error IMRBelowMMR();
    error IMRBreach();
    error ImmediatelyLiquidatable();
    error InsufficientBalance();
    error InsufficientMargin();
    error InsufficientQuoteBalance();
    error InsufficientQuoteCollateral();
    error InsufficientQuoteForFee();
    error InvalidAdmin();
    error InvalidFeeRoute();
    error InvalidHoldingFeeRate();
    error BackingRatioLowered();
    error InvalidLiquidationPriceBand();
    error InvalidLogic();
    error SurplusNotBooked();
    error InvalidOpenInterestCaps();
    error InvalidRegistry();
    error InvalidSize();
    error InvalidVault();
    error LiquidationPriceOutOfBand(uint256 markPriceX18, uint256 indexPriceX18);
    error LiquidationReactionWindow();
    error MMRZero();
    error RiskParamsOutOfRange();
    error MarginBelowPenalty();
    error MarginTopUpLocked();
    error MarketNotActive();
    error MarketNotFound();
    error OracleProbeOutOfGas();
    error PenaltyShareNotCovered();
    error MinExceedsMax();
    error MustLiquidateMore();
    error NoPosition();
    error NotAdmin();
    error NotAllowlistManager();
    error NotLiquidatable();
    error NotWhitelistedLiquidator();
    error OwnerIsLiquidator();
    error OracleNotSet();
    error OraclePriceZero();
    error PositionLiquidatable();
    error QuoteOracleUnavailable();
    error RenounceOwnershipDisabled();
    error QuoteTokenValuationUnavailable();
    error ReduceExceedsPosition();
    error RemainingBelowMinCloseFull();
    error RemainingBelowMinLiquidateFull();
    error RiskParamsNotSet();
    error SameBlockPostLiquidationTrade();
    error NotInsolventDust();
    error BookInsolvent();
    error SizeZero();
    error TraderNotAllowed();
    error WouldBeLiquidatable();
    error ZeroAddress();

    /// @notice Emitted when booked fees and penalty shares are pushed to their fee router.
    event FeesSwept(address indexed feeRouter, address indexed token, uint256 tradeFees, uint256 liqPenalties);
    /// @notice Emitted by sweepFees for a ledger whose push failed; it stays booked in full.
    event FeeSweepFailed(
        address indexed feeRouter, address indexed token, bool isLiquidationPenalty, uint256 amount, bytes reason
    );
    error NotSelf();

    /// @notice Emitted when a market's funding surplus is moved to its insurance fund.
    event FundingSurplusSwept(bytes32 indexed marketId, address indexed insuranceFund, uint256 amount);

    /// @notice Modifier to restrict access to admin roles.
    /// @dev The owner, only while no ownership transfer is pending or cooling down after being taken
    ///      back (HandoverOwnableUpgradeable): from transferOwnership until acceptOwnership every admin
    ///      setter and upgrades revert, so the outgoing key cannot change what the new owner accepts.
    modifier onlyAdmin() {
        _checkAdmin();
        _;
    }

    function _checkAdmin() internal view {
        if (owner() != msg.sender) revert NotAdmin();
        if (_handoverFrozen()) revert OwnershipHandoverPending();
    }

    /// @notice Modifier to restrict access to whitelisted liquidators.
    modifier onlyWhitelistedLiquidator() {
        if (!(whitelistedLiquidators[msg.sender])) revert NotWhitelistedLiquidator();
        _;
    }

    /// @notice Modifier to restrict access to the allowlist manager or the owner (the owner only while
    ///         its levers are not frozen by a handover).
    ///         The owner never acts as the manager while frozen, even if it is named manager.
    modifier onlyAllowlistManager() {
        if (msg.sender == owner() ? _handoverFrozen() : msg.sender != allowlistManager) {
            revert NotAllowlistManager();
        }
        _;
    }

    /// @dev An ownership transfer cannot start while the owner is the allowlist manager or a whitelisted
    ///      liquidator: neither path is an owner lever, so the outgoing owner would keep using it during
    ///      the handover and, while the cooldown freezes the setters, after it retires
    function _requireHandoverReady() internal view override {
        if (allowlistManager == owner()) revert NotAllowlistManager();
        if (whitelistedLiquidators[owner()]) revert OwnerIsLiquidator();
    }

    /// @notice Modifier to restrict risk-increasing trader functions (openPosition) while the allowlist is enforced.
    /// @dev Exits (closePosition, addMargin, removeMargin, withdraw) stay open so a removed wallet can always de-risk and leave.
    ///      deposit is gated only for wallets without an open position, so a removed holder can top up.
    /// @dev Reads the wallet's entry first so a listed trader pays for one storage read.
    modifier onlyAllowedTrader() {
        if (!allowedTraders[msg.sender] && allowlistEnforced) revert TraderNotAllowed();
        _;
    }

    /// @param logic ClearingHouseLogic (deploys ClearingHouseViews itself).
    /// @param funding ClearingHouseFunding, deployed separately: the three modules together exceed the
    ///        initcode limit of one deployment.
    constructor(address logic, address funding) {
        if (logic.code.length == 0 || funding.code.length == 0) revert InvalidLogic();
        _logic = logic;
        _funding = funding;
        _liquidation = address(new ClearingHouseLiquidation(logic, funding));
        _disableInitializers();
    }

    /// @notice The modules this implementation delegates to (immutables of its code), so an operator can
    ///         compare each address and code hash with an independently built release.
    function modules() external view returns (address logic, address funding, address liquidation) {
        return (_logic, _funding, _liquidation);
    }

    /// @notice Initializer replacing constructor for upgradeable deployment.
    /// @param _vault The address of the CollateralVault contract.
    /// @param _marketRegistry The address of the MarketRegistry contract.
    /// @param admin The address that will receive the default admin role.
    function initialize(address _vault, address _marketRegistry, address admin) external initializer {
        if (!(_vault != address(0))) revert InvalidVault();
        if (!(_marketRegistry != address(0))) revert InvalidRegistry();
        if (!(admin != address(0))) revert InvalidAdmin();

        __Ownable_init(admin);

        vault = _vault;
        marketRegistry = _marketRegistry;
    }

    function _authorizeUpgrade(address newImplementation) internal override onlyAdmin {}

    /// @notice Disabled: renouncing would permanently remove upgrade and risk-parameter authority.
    /// @dev Ownership moves in two steps (transferOwnership, then acceptOwnership by the new owner);
    ///      the pending owner lives in Ownable2StepUpgradeable's namespaced slot and the handover start
    ///      in HandoverOwnableUpgradeable's, so the proxy's sequential storage layout is unchanged.
    function renounceOwnership() public pure override {
        revert RenounceOwnershipDisabled();
    }


    /// @notice Deposits collateral into the vault for the caller.
    /// @param token The address of the ERC20 token to deposit.
    /// @param amount The amount of the token to deposit.
    /// @dev While the allowlist is enforced, an unlisted wallet can deposit only the quote token of a
    ///      market it holds an open position in, so a holder removed from the allowlist can still top
    ///      up its margin but cannot deposit any other token.
    function deposit(address token, uint256 amount) external override nonReentrant {
        if (allowlistEnforced && !allowedTraders[msg.sender]) {
            bytes32[] memory markets = _userActiveMarkets[msg.sender];
            uint256 i;
            while (i < markets.length && IMarketRegistry(marketRegistry).getMarket(markets[i]).quoteToken != token) i++;
            if (i == markets.length) revert TraderNotAllowed();
        }
        if (!(amount > 0)) revert AmountZero();
        // The event carries what the balance grew by: at a loss index below 1e27 the credit's shares
        // can be worth a unit less than the tokens received.
        uint256 before = ICollateralVault(vault).balanceOf(msg.sender, token);
        ICollateralVault(vault).deposit(token, amount, msg.sender);
        emit CollateralDeposited(msg.sender, token, ICollateralVault(vault).balanceOf(msg.sender, token) - before);
    }

    /// @notice Deposits quote tokens and adds them to an open position's margin in one call.
    /// @dev Stays open while the vault's deposits are paused, its caps are full or the token is
    ///      disabled, so a fully allocated trader can defend a position; it is refused only after a
    ///      wipe-out, until the vault reopens deposits (CollateralVault.wipedOut). Bounded: the position's equity after the top-up (margin
    ///      valued at the backing collateral, plus min(unrealized PnL at the index, 0), minus funding
    ///      debt, as removeMargin measures it) may not exceed its initial margin at the index, so a
    ///      top-up only restores what the position needs and a mark pushed up for one block cannot
    ///      enlarge it. While the position's own index cannot be read the top-up stays open, bounded by
    ///      the full notional at the vAMM's last cached index instead. The deposited units pay the position's
    ///      funding debt first, and only what is left of them is added to the margin and bounded, so a
    ///      position carrying funding debt its balance cannot pay can always be cured. The amount stays locked in the position (marginLocks):
    ///      removeMargin does not count it towards the initial margin it must leave, so it is released
    ///      only as the position is reduced or closed, or spent as the position's margin falls
    ///      without a size change (funding, fees, a penalty or a surplus draw spend it first).
    /// @param marketId The market of the position.
    /// @param amount The amount of the market's quote token to deposit, in token units.
    function depositMargin(bytes32 marketId, uint256 amount) external override nonReentrant {
        // Every position on the market's quote token is settled first, so the penalty episode this
        // top-up may close collects its owed share against the backing their funding leaves. The
        // position stays open, so the share is paid from free collateral only and the top-up keeps
        // its margin (ClearingHouseLiquidation._endPenaltyEpisode).
        _settleAccountFunding(msg.sender, marketId, 1);
        if (!(amount > 0)) revert AmountZero();
        if (positions[msg.sender][marketId].size == 0) revert NoPosition();
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        uint256 balance = ICollateralVault(vault).balanceOf(msg.sender, m.quoteToken);
        ICollateralVault(vault).depositForMargin(m.quoteToken, amount, msg.sender);
        // What the balance grew by (net of a transfer fee and the share rounding), for the event
        amount = ICollateralVault(vault).balanceOf(msg.sender, m.quoteToken) - balance;
        // The deposit pays the position's funding debt first, after an underbacked account's margins
        // are scaled to their backing (ClearingHouseLogic.applyMarginDeposit).
        balance = abi.decode(
            _delegate(
                abi.encodeWithSignature("applyMarginDeposit(address,bytes32,uint256)", msg.sender, marketId, balance)
            ),
            (uint256)
        );
        // Adds the value of what the balance grew by to the margin, bounds the top-up by the position's
        // shortfall from its initial margin at the index and locks it against removeMargin
        // (ClearingHouseViews.lockMarginTopUp).
        uint256 valueX18 = abi.decode(
            _delegate(
                abi.encodeWithSignature("lockMarginTopUp(address,bytes32,uint256)", msg.sender, marketId, balance)
            ),
            (uint256)
        );
        _endPenaltyEpisode(msg.sender, marketId, 0);
        emit CollateralDeposited(msg.sender, m.quoteToken, amount);
        emit MarginAdded(msg.sender, marketId, valueX18);
    }

    /// @notice Withdraws collateral from the vault for the caller.
    /// @dev Checks that the withdrawal leaves the margin reserved on the token and the protocol penalty
    ///      shares its positions still owe backed, and that no positions would become liquidatable
    ///      after withdrawal (ClearingHouseViews.hasLiquidatable, mode 3).
    /// @param token The address of the ERC20 token to withdraw.
    /// @param amount The amount of the token to withdraw.
    function withdraw(address token, uint256 amount) external override nonReentrant {
        if (!(amount > 0)) revert AmountZero();

        // Settle funding for all active markets to ensure margin values are current (mode 4 carries
        // the token).
        _settleAccountFunding(msg.sender, bytes32(uint256(uint160(token))), 4);

        if (_reservedMarginForToken(msg.sender, token) > 0) {
            if (ICollateralVault(vault).balanceOf(msg.sender, token) < amount) revert InsufficientBalance();
            // Collateral behind open positions stays while liquidations of them wait (reaction window)
            _delegate(abi.encodeWithSignature("checkReactionWindow(address)", token));
        }

        // withdrawFor returns actual received amount (fee-on-transfer support)
        uint256 received = ICollateralVault(vault).withdrawFor(msg.sender, token, amount, msg.sender);

        // Checked on the balance the vault left, not on balance - amount: the vault debits what it
        // actually lost, which for a token with a sender-side surcharge is more than `amount`. No
        // position backed by the withdrawn token may become liquidatable; positions on other quote
        // tokens are unaffected, so their feeds cannot block the withdrawal.
        if (_hasLiquidatable(msg.sender, token, bytes32(0), 3) != 0) revert WouldBeLiquidatable();

        emit CollateralWithdrawn(msg.sender, token, amount, received);
    }

    /// @notice Adds margin to a specific position from the user's available collateral.
    /// @dev Requires an open position in the market. Allowed while the market is paused, since it
    ///      trades nothing on the vAMM and lets traders defend positions whose index keeps moving; its
    ///      funding settlement still moves the vAMMs' funding clocks (skipFunding, bindQuoteToken,
    ///      pokeFunding), as any settlement does. While
    ///      another position on the same quote token is liquidatable, only a liquidatable position
    ///      can take margin, so free collateral stays available to that liquidation. A position whose
    ///      index cannot be read (the topped-up one or another) counts as not liquidatable for this
    ///      check, so one stale feed does not block top-ups. The protocol penalty shares the account's
    ///      positions still owe cannot be moved, so they stay collectable when their episode ends.
    ///      Funding is settled for every position of the account on the market's quote token first.
    /// @param marketId The ID of the market for the position.
    /// @param amount The amount of margin to add (in quote currency value, 1e18).
    function addMargin(bytes32 marketId, uint256 amount) external override {
        // Every position on the market's quote token is settled first, so the sibling check and the
        // free collateral below are read on the settled margins, debts and balance.
        _settleAccountFunding(msg.sender, marketId, 1);
        if (!(amount > 0)) revert AmountZero();
        if (positions[msg.sender][marketId].size == 0) revert NoPosition();
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        // The topped-up position counts as not liquidatable while its own index cannot be read: it
        // cannot be liquidated until the index is back, so its outage must not block its top-up.
        bool ownLiquidatable;
        try IOracle(m.oracle).getPrice() returns (uint256 indexPrice) {
            ownLiquidatable = indexPrice > 0 && _isLiquidatable(msg.sender, marketId);
        } catch {}
        if (!ownLiquidatable && _hasLiquidatable(msg.sender, m.quoteToken, marketId, 1) == 1) {
            revert HasLiquidatablePosition();
        }
        // Value of the balance without the penalty share units still owed on the token, above the
        // reserved margin (ClearingHouseViews.unowedFreeValue).
        uint256 freeX18 = abi.decode(
            _delegate(
                abi.encodeWithSignature(
                    "unowedFreeValue(address,address,bytes32)", msg.sender, m.quoteToken, marketId
                )
            ),
            (uint256)
        );
        if (amount > freeX18) revert InsufficientQuoteBalance();
        positions[msg.sender][marketId].margin += amount;
        _totalReservedMargin[msg.sender] += amount;
        _endPenaltyEpisode(msg.sender, marketId, 0);
        emit MarginAdded(msg.sender, marketId, amount);
    }

    /// @notice Removes margin from a specific position, making it available for withdrawal or use in other positions.
    /// @dev The margin left plus min(unrealized PnL at the index, 0) must meet the initial margin of the
    ///      whole position at the higher of mark and index, the margin left must stay above maintenance
    ///      (PnL at the index) and cover the liquidation penalty. Unrealized profit never counts, and
    ///      neither does margin the position received through depositMargin (marginLocks).
    /// @param marketId The ID of the market for the position.
    /// @param amount The amount of margin to remove (in quote currency value, 1e18).
    function removeMargin(bytes32 marketId, uint256 amount) external override {
        amount;
        // Every position on the market's quote token is settled first, as in addMargin, so the
        // backing ratio the checks read includes the siblings' settled funding.
        _settleAccountFunding(msg.sender, marketId, 1);
        // The checks and the margin change run in ClearingHouseViews.removeMargin.
        _delegate(msg.data);
    }


    /// @notice Checks if an account's position in a given market is subject to liquidation.
    /// @param account The address of the user.
    /// @param marketId The ID of the market.
    /// @return A boolean indicating if the position is liquidatable.
    function isLiquidatable(address account, bytes32 marketId) external view override returns (bool) {
        return _isLiquidatable(account, marketId);
    }

    /// @dev 1 if a position of the account on `quoteToken`, other than the one in `skip`, is
    ///      liquidatable; else 2 if `mode` skipped one, else 0 (ClearingHouseViews.hasLiquidatable).
    ///      Mode 0 checks every position; mode 1 skips those whose index cannot be read; mode 2 also
    ///      skips liquidatable positions on paused markets.
    function _hasLiquidatable(address account, address quoteToken, bytes32 skip, uint256 mode)
        internal
        returns (uint256)
    {
        return abi.decode(
            _delegate(
                abi.encodeWithSignature(
                    "hasLiquidatable(address,address,bytes32,uint256)", account, quoteToken, skip, mode
                )
            ),
            (uint256)
        );
    }

    /// @dev A position is liquidatable below maintenance margin, and also whenever it carries funding
    ///      debt the vault balance cannot pay, counting funding not yet settled (no grace): a payer
    ///      that cannot pay is always one keeper call from having its debt paid or recognized by the
    ///      shortfall waterfall. Both read the account's funding settlement as
    ///      ClearingHouseViews.settledMargin replays it.
    /// @dev The block number the same-block trade guards compare (ClearingHouseLogicBase._blockNumber):
    ///      the L2 block number on Arbitrum, block.number elsewhere.
    function _blockNumber() internal view returns (uint256) {
        if (block.chainid == 42161 || block.chainid == 421614) return IArbSys(address(100)).arbBlockNumber();
        return block.number;
    }

    function _isLiquidatable(address account, bytes32 marketId) internal view returns (bool) {
        (bool underMargin, bool inDebt) = _liquidatableBy(account, marketId);
        return underMargin || inDebt;
    }

    /// @dev Why the position is liquidatable: its effective margin (net of the funding debt left) is
    ///      below maintenance, and/or settling its funding now would leave it funding debt.
    function _liquidatableBy(address account, bytes32 marketId) internal view returns (bool underMargin, bool inDebt) {
        PositionView storage position = positions[account][marketId];
        if (position.size == 0) return (false, false);
        (uint256 debtLeft, int256 margin) = _settledMargin(account, marketId);
        (int256 effectiveMargin, uint256 maintenanceMargin) =
            _marginAt(position, marketId, margin, _getRiskPrice(_getMarketInfo(marketId)));
        return (effectiveMargin < int256(maintenanceMargin), debtLeft != 0);
    }

    /// @dev The position's backed margin as settling the account's funding now would leave it, net of
    ///      the funding debt left, and that debt (ClearingHouseViews.settledMargin, a delegatecall
    ///      inside a static self-call).
    function _settledMargin(address account, bytes32 marketId) internal view returns (uint256, int256) {
        return abi.decode(
            _logicView(abi.encodeWithSignature("settledMargin(address,bytes32)", account, marketId)), (uint256, int256)
        );
    }

    /// @dev Runs a ClearingHouseLogic view through a static self-call to delegateView.
    function _logicView(bytes memory data) internal view returns (bytes memory) {
        (bool ok, bytes memory ret) = address(this).staticcall(abi.encodeCall(this.delegateView, (data)));
        if (!ok) assembly { revert(add(ret, 32), mload(ret)) }
        return abi.decode(ret, (bytes));
    }

    /// @notice Runs a ClearingHouseLogic view against this contract's storage.
    /// @dev Self-call only: views reach it through a staticcall, so the logic cannot change state.
    function delegateView(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(this)) revert NotSelf();
        return _delegate(data);
    }

    /// @dev Effective margin (margin valued at the backing collateral as settling the account's
    ///      funding now would leave it, net of the funding debt left, plus unrealized PnL at the index)
    ///      and maintenance margin of an open position. Pending funding is counted as the settlement
    ///      pays it, so keepers and UIs see the liquidation status without a prior settleFunding, and a
    ///      depeg of the quote token lowers the margin's value.
    function _marginState(address account, bytes32 marketId)
        internal
        view
        returns (int256 effectiveMargin, uint256 maintenanceMargin)
    {
        (, int256 margin) = _settledMargin(account, marketId);
        PositionView storage position = positions[account][marketId];
        if (position.size == 0) return (margin, 0);
        return _marginAt(position, marketId, margin, _getRiskPrice(_getMarketInfo(marketId)));
    }

    /// @dev Effective margin (`margin` plus unrealized PnL at `riskPrice`) and maintenance margin
    ///      (notional at `riskPrice` times mmrBps, rounded up) of an open position.
    function _marginAt(PositionView storage position, bytes32 marketId, int256 margin, uint256 riskPrice)
        internal
        view
        returns (int256 effectiveMargin, uint256 maintenanceMargin)
    {
        effectiveMargin = margin + _computeUnrealizedPnL(position, riskPrice);
        uint256 positionSize = uint256(position.size > 0 ? position.size : -position.size);
        uint256 notionalValue = Calculations.mulDivRoundingUp(positionSize, riskPrice, 1e18);
        maintenanceMargin =
            Calculations.mulDivRoundingUp(notionalValue, marketRiskParams[marketId].mmrBps, BPS_DENOMINATOR);
    }

    /// @notice Sets the risk parameters for a market.
    /// @dev Runs in ClearingHouseFunding.setRiskParams.
    function setRiskParams(bytes32, uint256, uint256, uint256, uint256, uint256, uint256)
        external
        override
        onlyAdmin
    {
        _delegateTo(_funding, msg.data);
    }

    /// @notice Shared helper to compute unrealized PnL from a provided price.
    function _computeUnrealizedPnL(PositionView storage position, uint256 priceX18) internal view returns (int256) {
        int256 size = position.size;
        uint256 entryPrice = position.entryPriceX18;
        if (priceX18 == 0 || size == 0 || entryPrice == 0) {
            return 0;
        }

        uint256 absSize = uint256(size > 0 ? size : -size);
        if (size > 0) {
            // Long position: PnL = (price - entry) * size
            return (int256(priceX18) - int256(entryPrice)) * int256(absSize) / 1e18;
        } else {
            // Short position: PnL = (entry - price) * size
            return (int256(entryPrice) - int256(priceX18)) * int256(absSize) / 1e18;
        }
    }


    /// @notice Sets the aggregate open-interest caps for a market. 0 disables a cap.
    /// @dev Lowering a cap below current OI never traps positions: closes, pure reductions and
    ///      liquidations are never capped. Above the gross cap, a trade is accepted only if it moves the
    ///      vAMM mark toward the index without crossing it, so a pushed premium can always be traded
    ///      back (see ClearingHouseViews.checkOpenInterestCaps). maxGrossOI caps long OI + short OI and
    ///      maxNetOI caps |long OI - short OI| (base units, 1e18; it limits new one-sided exposure only,
    ///      and requires a non-zero maxGrossOI at least as large). Runs in
    ///      ClearingHouseFunding.setOpenInterestCaps.
    function setOpenInterestCaps(bytes32, uint128, uint128) external onlyAdmin {
        _delegateTo(_funding, msg.data);
    }

    /// @notice True if the position kept its side (or closed) and did not grow.
    function _isPureReduction(int256 sizeBefore, int256 sizeAfter) internal pure returns (bool) {
        if (sizeBefore > 0) return sizeAfter >= 0 && sizeAfter <= sizeBefore;
        if (sizeBefore < 0) return sizeAfter <= 0 && sizeAfter >= sizeBefore;
        return false;
    }

    /// @notice Opens a new position or increases an existing one in a perpetual market, if executed
    ///         no later than `deadline`.
    /// @dev The index the trade's margin and loss are measured at is read at execution, and a fill
    ///      inside amountLimit says nothing about it: a transaction included late (sequencer downtime,
    ///      the delayed inbox) would execute against an index the trader never saw. Every open carries
    ///      a deadline (DeadlineExpired after it); there is no form without one.
    /// @param marketId The ID of the perpetual market.
    /// @param isLong True for a long position, false for a short position.
    /// @param size The amount of base asset to trade.
    /// @param amountLimit For longs (buying base): max quote to spend, trade fee included. For shorts
    ///        (selling base): min quote to receive, net of the trade fee. 0 = no limit.
    /// @param deadline Last timestamp at which the trade may execute.
    function openPosition(bytes32 marketId, bool isLong, uint128 size, uint256 amountLimit, uint256 deadline)
        external
        override
        onlyAllowedTrader
        nonReentrant
    {
        if (block.timestamp > deadline) revert DeadlineExpired();
        // The vAMM has no swap fee, so a trade around a liquidation in the same block (an open that
        // pushes the mark toward the fill bound, then an open or close that unwinds it) would take
        // the liquidated account's value at no risk. After a liquidation no order goes through
        // openPosition or closePosition on the market until the next block.
        if (_lastLiquidationBlock[marketId] == _blockNumber()) revert SameBlockPostLiquidationTrade();
        _openPosition(marketId, isLong, size, amountLimit);
    }

    function _openPosition(bytes32 marketId, bool isLong, uint128 size, uint256 amountLimit) internal {
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        // Every trade needs the quote price live, a pure reduction too: funding settlement books nothing
        // while it is down, so a reduction would erase the pending funding and holding fees on the size
        // it removes. Checked first, before anything values the account (an unknown market fails below).
        if (m.vamm != address(0)) _delegate(abi.encodeWithSignature("checkQuoteLive(address)", m.quoteToken));
        // Settle funding for all active markets and the target market to ensure margin values are current
        _settleAccountFunding(msg.sender, marketId, 0);

        // Block new positions if the user has a liquidatable position on the target market's quote
        // token (the collateral the trade draws on); other quote tokens' feeds cannot block the open.
        if (_hasLiquidatable(msg.sender, m.quoteToken, bytes32(0), 0) != 0) {
            revert HasLiquidatablePosition();
        }

        if (!(IMarketRegistry(marketRegistry).isActive(marketId))) revert MarketNotActive();
        if (!(marketRiskParams[marketId].mmrBps > 0)) revert RiskParamsNotSet();
        if (!(m.vamm != address(0))) revert MarketNotFound();
        if (!(size > 0)) revert SizeZero();

        // Snapshot aggregate OI only when the market has a cap (one storage read otherwise).
        OpenInterestCaps memory oiCaps = openInterestCaps[marketId];
        bool oiCapped = oiCaps.maxGrossOI != 0 || oiCaps.maxNetOI != 0;
        uint256 longOIBefore;
        uint256 shortOIBefore;
        uint256 markBefore;
        int256 sizeBefore = positions[msg.sender][marketId].size;
        if (oiCapped) {
            longOIBefore = totalLongOI[marketId];
            shortOIBefore = totalShortOI[marketId];
            markBefore = IVAMM(m.vamm).getMarkPrice();
        }

        // Fills the trade (a flip as a closing and an opening swap, each leg priced at its own fill).
        (int256 baseDelta, int256 quoteDelta, uint256 closeQuote, uint256 avgPrice) = abi.decode(
            _delegate(
                abi.encodeWithSignature(
                    "fillOpen(address,bytes32,bool,uint128,uint256)", msg.sender, marketId, isLong, size, amountLimit
                )
            ),
            (int256, int256, uint256, uint256)
        );
        _applyTrade(msg.sender, marketId, baseDelta, quoteDelta, false, closeQuote);

        // A trade that only shrinks the trader's position (no flip) is exempt from the OI caps and
        // maxPositionSize, matching closePosition. A flip is checked in full.
        bool pureReduction = _isPureReduction(sizeBefore, positions[msg.sender][marketId].size);
        // Liquidations wait for a reaction window after the quote price recovers; nothing that adds risk
        // may run while they cannot.
        if (!pureReduction) _delegate(abi.encodeWithSignature("checkReactionWindow(address)", m.quoteToken));
        if (oiCapped && !pureReduction) {
            _delegate(
                abi.encodeWithSignature(
                    "checkOpenInterestCaps(bytes32,uint256,uint256,uint256)",
                    marketId,
                    longOIBefore,
                    shortOIBefore,
                    markBefore
                )
            );
        }

        // Check position size limits
        PositionView storage position = positions[msg.sender][marketId];
        uint256 absSize = uint256(position.size > 0 ? position.size : -position.size);

        MarketRiskParams memory rp = marketRiskParams[marketId];

        // Check max position size (0 = unlimited)
        uint256 maxSize = rp.maxPositionSize;
        if (maxSize > 0 && !pureReduction) {
            if (!(absSize <= maxSize)) revert ExceedsMaxSize();
        }

        // Check min position size (0 = no minimum)
        uint256 minSize = rp.minPositionSize;
        if (minSize > 0 && absSize > 0) {
            if (!(absSize >= minSize)) revert BelowMinSize();
        }

        emit PositionOpened(
            msg.sender,
            marketId,
            isLong,
            uint128(uint256(baseDelta >= 0 ? baseDelta : -baseDelta)),
            avgPrice,
            position.margin
        );
    }

    /// @notice Closes or reduces an existing position in a perpetual market.
    /// @dev Reverts while any of the account's positions on the same quote token is liquidatable: the
    ///      close's loss is paid from the balance that liquidation draws on, so a close pushed by a
    ///      second account could otherwise move that collateral out before the keeper acts. The trader
    ///      can cure the liquidatable position with addMargin, after which closes pass again. A
    ///      position whose index cannot be read, or a liquidatable one on a paused market, does not
    ///      block the close, since no keeper can liquidate it either; while one is skipped, the
    ///      close's average fill must stay inside the liquidation price band around the index
    ///      (LiquidationPriceOutOfBand otherwise), so a pushed mark cannot move collateral out.
    ///      A realized loss beyond the position's margin plus the account's free collateral reverts
    ///      (InsufficientQuoteCollateral): only a liquidation can realize a shortfall.
    ///      A full close of a position that owes a protocol penalty share collects it in full while
    ///      the account holds another open position on the quote token (PenaltyShareNotCovered
    ///      otherwise, also during that position's index outage); the account's last such position
    ///      pays what its balance holds and only the rest is forgiven. Partial reductions are never
    ///      held back by the share. On an underbacked account the released margin backs the other
    ///      positions first, so such a full close can revert although the balance holds the share's
    ///      units, until the account deposits or closes the other positions.
    /// @param marketId The ID of the perpetual market.
    /// @param size The amount of base asset to trade for closing the position.
    /// @param amountLimit For closing longs (selling base): min quote to receive, net of the trade fee.
    ///        For closing shorts (buying base): max quote to spend, trade fee included. 0 = no limit.
    /// @param deadline Last timestamp at which the close may execute (DeadlineExpired after it), so a
    ///        close included late does not fill against a mark and index the trader never saw. Every
    ///        close carries one; there is no form without it.
    function closePosition(bytes32 marketId, uint128 size, uint256 amountLimit, uint256 deadline)
        external
        override
        nonReentrant
    {
        if (block.timestamp > deadline) revert DeadlineExpired();
        // No close on the market in a block with a liquidation on it (see openPosition).
        if (_lastLiquidationBlock[marketId] == _blockNumber()) revert SameBlockPostLiquidationTrade();
        _closePosition(marketId, size, amountLimit);
    }

    function _closePosition(bytes32 marketId, uint128 size, uint256 amountLimit) internal {
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        // Funding settlement books nothing while the quote price is down, so a close then would erase
        // the pending funding and holding fees on the size it removes: checked first (an unknown market
        // fails below)
        if (m.vamm != address(0)) _delegate(abi.encodeWithSignature("checkQuoteLive(address)", m.quoteToken));
        _settleAccountFunding(msg.sender, marketId, 1);
        // A position liquidatable only for funding debt it could not pay (its margin still covers
        // maintenance) may still be closed in full: the close pays the debt from the balance in full
        // or reverts (ClearingHouseLogic._settleFundingDebt), so a healthy trader whose collateral
        // cannot be topped up (deposits paused after a wipe-out) is not forced into a liquidation.
        {
            (bool underMargin, bool inDebt) = _liquidatableBy(msg.sender, marketId);
            int256 held = positions[msg.sender][marketId].size;
            if (underMargin || (inDebt && uint256(size) < uint256(held > 0 ? held : -held))) {
                revert PositionLiquidatable();
            }
        }
        // A sibling no keeper can liquidate now (its index unreadable, or its market paused) does not
        // block the close, but the close's fill is then held inside the liquidation price band.
        uint256 siblings = _hasLiquidatable(msg.sender, m.quoteToken, marketId, 2);
        if (siblings == 1) revert HasLiquidatablePosition();
        if (!(IMarketRegistry(marketRegistry).isActive(marketId))) revert MarketNotActive();
        if (!(m.vamm != address(0))) revert MarketNotFound();
        if (!(size > 0)) revert SizeZero();

        PositionView storage position = positions[msg.sender][marketId];
        if (!(position.size != 0)) revert NoPosition();
        uint256 absSize = uint256(position.size > 0 ? position.size : -position.size);
        if (!(uint256(size) <= absSize)) revert ReduceExceedsPosition();

        // Enforce minPositionSize on the requested remainder to prevent dust. A fill the vAMM reserve
        // floor clamps may leave less; the trader closes it in full once there is room. A position
        // that still owes a protocol penalty share may be reduced below it (to 1 base unit), keeping
        // the share: a full close beside another open position must pay it in full and cannot while a
        // sibling's index is down, so the remainder is never trapped at the minimum size.
        {
            uint256 remainingSize = absSize - uint256(size);
            uint256 minSize = marketRiskParams[marketId].minPositionSize;
            if (minSize > 0 && remainingSize > 0 && liquidationPenaltyOwedUnits[msg.sender][marketId] == 0) {
                if (!(remainingSize >= minSize)) revert RemainingBelowMinCloseFull();
            }
        }

        bool closingLong = position.size > 0;
        // If long, sell base to close; if short, buy base to close. Filled like an open, so amountLimit
        // bounds the quote with the trade fee (ClearingHouseViews.fillOpen).
        (int256 baseDelta, int256 quoteDelta,, uint256 avgPrice) = abi.decode(
            _delegate(
                abi.encodeWithSignature(
                    "fillOpen(address,bytes32,bool,uint128,uint256)", msg.sender, marketId, !closingLong, size, amountLimit
                )
            ),
            (int256, int256, uint256, uint256)
        );

        // Store realized PnL before applying trade
        int256 oldRealizedPnL = position.realizedPnL;
        _applyTrade(msg.sender, marketId, baseDelta, quoteDelta, false, 0);
        // A close that skipped a sibling no keeper can liquidate must have filled inside the
        // liquidation price band (ClearingHouseLogic.checkCloseFill).
        if (siblings == 2) {
            _delegate(
                abi.encodeWithSignature(
                    "checkCloseFill(bytes32,bool,int256,int256)", marketId, closingLong, baseDelta, quoteDelta
                )
            );
        }

        emit PositionClosed(
            msg.sender,
            marketId,
            uint128(uint256(baseDelta >= 0 ? baseDelta : -baseDelta)),
            avgPrice,
            position.realizedPnL - oldRealizedPnL
        );
    }

    /// @notice Liquidates a position that is below the maintenance margin requirement.
    /// @dev Can only be called by a whitelisted liquidator. Reverts if the vAMM mark before the close
    ///      is outside the market's band around the index (on the side that hurts the position). The
    ///      fill is capped at the size whose average price stays within mmrBps - liquidationPenaltyBps
    ///      of the index (see ClearingHouseLiquidation._liquidationFill), with amountLimit scaled to the capped size. The
    ///      penalty is charged on the filled size. A partial liquidation must leave the remainder with
    ///      a margin ratio no worse than before, unless the fill was capped. The close trades through
    ///      the vAMM reserve floors (vAMM.liquidationSwap), so a parked reserve cannot block it.
    ///      Closed while the quote price is unreadable (QuoteOracleUnavailable), and for
    ///      LIQUIDATION_REACTION_WINDOW after the quote oracle's sequencer grace period ends and after
    ///      a quote price round that ends a stale period lands, since addMargin and depositMargin
    ///      cannot value collateral while the quote price is unreadable
    ///      (ClearingHouseLogicBase._checkReactionWindow). Opens, increases and flips, removeMargin, and
    ///      withdrawals from an account with positions on the token are closed for the same time.
    ///      Every liquidation uses this one route; nothing depends on earlier liquidations. The
    ///      realized loss, and the funding debt the close settles, are taken from the account's whole
    ///      balance in the quote token; what that cannot pay goes through the shortfall waterfall
    ///      (ClearingHouseViews.coverShortfall: the market's insurance fund into the vault, then the
    ///      token's unswept funding surplus, then a pro-rata cut of every vault balance in the token,
    ///      then, only once every such balance is gone, the token's funding pots). The penalty is
    ///      collected only from what is left after that, and both its shares (the keeper's here, the
    ///      protocol's when the episode ends) only from the balance above what the account's open
    ///      positions on the token still need (ClearingHouseLiquidation._lossRoom): the insurance fund
    ///      never pays a penalty, so a bankrupt account's liquidation pays the keeper and the protocol
    ///      nothing. The keeper is paid in the call or not at all: what the balance above those needs
    ///      cannot pay is forgiven, and nothing is booked for later. While another position's loss on
    ///      the token cannot be measured (its index is down), nothing bounds what it needs, so the
    ///      keeper is paid nothing and a closing position's protocol share is forgiven; a later
    ///      deposit never pays either. `insurancePayout` in
    ///      LiquidationExecuted is what the waterfall drew from the fund in this call.
    ///      Runs in ClearingHouseLiquidation.liquidate.
    /// @param account The address of the user whose position is being liquidated.
    /// @param marketId The ID of the market.
    /// @param size The amount of the position to liquidate.
    function liquidate(address account, bytes32 marketId, uint128 size, uint256 amountLimit) external override nonReentrant onlyWhitelistedLiquidator {
        (account, marketId, size, amountLimit);
        _delegateTo(_liquidation, msg.data);
    }

    /// @notice Effective liquidation price band for a market, in bps.
    /// @dev The set band (or the default when unset), never wider than mmrBps - liquidationPenaltyBps,
    ///      so a liquidation inside the band leaves a position at the maintenance threshold enough
    ///      margin to fund the penalty.
    function liquidationPriceBandBps(bytes32 marketId) public view returns (uint256) {
        uint256 band = _liquidationPriceBandBps[marketId];
        if (band == 0) band = DEFAULT_LIQUIDATION_PRICE_BAND_BPS;
        MarketRiskParams storage rp = marketRiskParams[marketId];
        uint256 maxBand = rp.mmrBps > rp.liquidationPenaltyBps ? rp.mmrBps - rp.liquidationPenaltyBps : 0;
        return band < maxBand ? band : maxBand;
    }

    /// @notice Sets how far the pre-trade mark may be worse than the index for a liquidation.
    ///         0 restores the default (5%, capped at mmrBps - liquidationPenaltyBps).
    /// @dev bandBps must be at least MIN_LIQUIDATION_BAND_BPS, and bandBps + liquidationPenaltyBps
    ///      must not exceed mmrBps, so the market's risk parameters must be set first. Runs in
    ///      ClearingHouseFunding.setLiquidationPriceBand.
    function setLiquidationPriceBand(bytes32, uint256) external onlyAdmin {
        _delegateTo(_funding, msg.data);
    }

    /// @notice Internal function to get market information from the registry.
    function _getMarketInfo(bytes32 marketId) internal view returns (IMarketRegistry.Market memory) {
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        if (!(m.vamm != address(0))) revert MarketNotFound();
        return m;
    }

    /// @notice Returns the risk price for margin checks: the index oracle's price. There is no mark
    ///         price fallback; reverts if the oracle is unset (OracleNotSet) or returns 0 (OraclePriceZero).
    function _getRiskPrice(IMarketRegistry.Market memory m) internal view returns (uint256) {
        if (!(m.oracle != address(0))) revert OracleNotSet();
        uint256 indexPrice = IOracle(m.oracle).getPrice();
        if (!(indexPrice > 0)) revert OraclePriceZero();
        return indexPrice;
    }


    /// @notice Gets the position details for a user in a specific market.
    function getPosition(address account, bytes32 marketId) external view override returns (PositionView memory) {
        return positions[account][marketId];
    }

    /// @notice Gets the notional value of a user's position in a market.
    function getNotional(address account, bytes32 marketId) external view override returns (uint256) {
        return _getNotional(account, marketId);
    }

    function _getNotional(address account, bytes32 marketId) internal view returns (uint256) {
        PositionView storage p = positions[account][marketId];
        if (p.size == 0) return 0;
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        if (m.vamm == address(0)) return 0;
        uint256 markPrice = IVAMM(m.vamm).getMarkPrice();
        uint256 absSize = uint256(p.size > 0 ? p.size : -p.size);
        return absSize.mulDiv(markPrice, 1e18);
    }

    /// @notice Gets the margin ratio for a user's position (1e18 = 100%).
    /// @dev Equity divided by notional, both at the risk (index) price as in isLiquidatable, with the
    ///      notional rounded up as in the maintenance margin. So a ratio below mmrBps * 1e14 means the
    ///      position is below maintenance. isLiquidatable is also true for a position that would carry
    ///      funding debt after settlement, which the ratio does not show.
    function getMarginRatio(address account, bytes32 marketId) external view override returns (uint256) {
        PositionView storage p = positions[account][marketId];
        if (p.size == 0) return type(uint256).max;
        uint256 absSize = uint256(p.size > 0 ? p.size : -p.size);
        uint256 notional = Calculations.mulDivRoundingUp(absSize, _getRiskPrice(_getMarketInfo(marketId)), 1e18);
        if (notional == 0) return type(uint256).max;
        (int256 effectiveMargin,) = _marginState(account, marketId);
        if (effectiveMargin <= 0) return 0;
        return uint256(effectiveMargin).mulDiv(1e18, notional);
    }

    /// @notice Gets the account's equity: its free collateral plus the effective margin of each open
    ///         position, less the penalty share units its positions still owe. Per registered
    ///         collateral token (a disabled one too): the balance at par less the haircut, as margin
    ///         is valued (one whole token per 1e18, whatever the token's USD price; audit finding 7),
    ///         less the margin reserved on it (not below 0: an underbacked account's margins are
    ///         valued at their backing), plus each position's margin as settling its funding now would
    ///         leave it (pending funding and holding fee, net of funding debt) and its unrealized PnL
    ///         at the index, less the owed penalty share units at par.
    /// @dev Each token's terms are in that token's own unit of account; the terms are summed as is, so
    ///      the total is exact for an account on a single quote token. Reverts while the index of an
    ///      open position, or the price of its quote token, cannot be read.
    function getAccountValue(address account) external view override returns (int256 value) {
        ICollateralVault v = ICollateralVault(vault);
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i;; i++) {
            address token;
            try v.registeredTokens(i) returns (address t) {
                token = t;
            } catch {
                break;
            }
            uint256 owed;
            for (uint256 j; j < markets.length; j++) {
                IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(markets[j]);
                if (m.quoteToken != token) continue;
                owed += liquidationPenaltyOwedUnits[account][markets[j]];
                (, int256 margin) = _settledMargin(account, markets[j]);
                value += margin + _computeUnrealizedPnL(positions[account][markets[j]], _getRiskPrice(m));
            }
            ICollateralVault.CollateralConfig memory cfg = v.getConfig(token);
            uint256 balance = _atPar(v.balanceOf(account, token), cfg);
            uint256 reserved = _reservedMarginForToken(account, token);
            value += int256(balance > reserved ? balance - reserved : 0) - int256(_atPar(owed, cfg));
        }
    }

    /// @dev Value of `units` of a token at par (1e18 per whole token) less its haircut.
    function _atPar(uint256 units, ICollateralVault.CollateralConfig memory cfg) internal pure returns (uint256) {
        return Calculations.mulDiv(
            Calculations.mulDiv(1e18, units, cfg.baseUnit), BPS_DENOMINATOR - cfg.haircutBps, BPS_DENOMINATOR
        );
    }

    /// @notice Sets a market's holding fee: a continuing fee per year, in bps, on every open position's
    ///         absolute notional at the index, charged at funding settlement and routed to the fee router.
    /// @dev Makes holding open interest cost something even for a delta-neutral pair, so filling a
    ///      gross OI cap is not free. Accrues the old rate up to now first. Runs in ClearingHouseFunding.
    function setHoldingFeeRate(bytes32 marketId, uint256 rateBpsPerYear) external onlyAdmin {
        _delegateTo(_funding, abi.encodeWithSignature("setHoldingFeeRate(bytes32,uint256)", marketId, rateBpsPerYear));
    }

    /// @notice Settles funding payments for a user in a perpetual market.
    /// @dev Also settles the account's other markets on the same quote token, so a funding debt carried
    ///      in one market is paid by a credit due in another whatever order they are settled in.
    function settleFunding(bytes32 marketId, address account) public override nonReentrant {
        _settleAccountFunding(account, marketId, 2);
    }

    /// @notice Moves a market's booked funding surplus out of the vault to the market's insurance fund.
    /// @dev Callable by anyone: the amount can only go to the insurance fund, and only surplus that
    ///      payers have already paid into the vault is booked. Reverts while withdrawals are paused,
    ///      and, for any caller but the owner, when the transfer loses part of the amount to a token
    ///      fee (ClearingHouseFunding._requireLosslessOrOwner). Runs in ClearingHouseFunding.
    function sweepFundingSurplus(bytes32 marketId) external nonReentrant {
        _delegateTo(_funding, abi.encodeWithSignature("sweepFundingSurplus(bytes32)", marketId));
    }

    // =========================================================================
    // Delegatecall stubs — forward to ClearingHouseLogic
    // =========================================================================

    /// @dev Forwards to ClearingHouseLogic.applyTrade via delegatecall.
    ///      The logic contract shares this contract's storage, msg.sender, and address(this).
    ///      `closeQuote` is the closing swap's quote for a flip filled as two swaps, else 0.
    function _applyTrade(
        address account,
        bytes32 marketId,
        int256 baseDelta,
        int256 quoteDelta,
        bool isLiquidation,
        uint256 closeQuote
    ) internal {
        _delegate(
            abi.encodeWithSignature(
                "applyTrade(address,bytes32,int256,int256,bool,uint256)",
                account,
                marketId,
                baseDelta,
                quoteDelta,
                isLiquidation,
                closeQuote
            )
        );
    }

    /// @dev Forwards to ClearingHouseFunding.settleAccountFunding via delegatecall.
    ///      Settles the account's active markets (only those sharing marketId's quote token when `mode`
    ///      is not 0) and marketId itself (when non-zero), ends penalty episodes as `mode` says, and
    ///      retries markets left in funding debt. Mode 4 (withdraw) is mode 0 with the token in
    ///      `marketId`.
    function _settleAccountFunding(address account, bytes32 marketId, uint256 mode) internal {
        _delegateTo(
            _funding, abi.encodeWithSignature("settleAccountFunding(address,bytes32,uint256)", account, marketId, mode)
        );
    }

    /// @notice Ends a position's liquidation penalty episode if it is no longer liquidatable.
    /// @dev Self-call only (ClearingHouseFunding.settleAccountFunding). Runs in
    ///      ClearingHouseLiquidation.endPenaltyEpisode.
    function endPenaltyEpisode(address, bytes32, uint256) external {
        if (msg.sender != address(this)) revert NotSelf();
        _delegateTo(_liquidation, msg.data);
    }

    /// @dev Ends the position's penalty episode if it is no longer liquidatable, collecting the
    ///      protocol's owed share (ClearingHouseLiquidation._endPenaltyEpisode documents the rules).
    function _endPenaltyEpisode(address account, bytes32 marketId, uint256 kind) internal {
        _delegateTo(
            _liquidation,
            abi.encodeWithSignature("endPenaltyEpisode(address,bytes32,uint256)", account, marketId, kind)
        );
    }

    /// @dev Delegatecalls ClearingHouseLogic with `data`, bubbling up any revert; returns its return data.
    function _delegate(bytes memory data) internal returns (bytes memory ret) {
        return _delegateTo(_logic, data);
    }

    /// @dev Delegatecalls `target` (a module deployed with this contract) with `data`, bubbling up any
    ///      revert; returns its return data.
    function _delegateTo(address target, bytes memory data) internal returns (bytes memory ret) {
        bool ok;
        (ok, ret) = target.delegatecall(data);
        if (!ok) assembly { returndatacopy(0, 0, returndatasize()) revert(0, returndatasize()) }
    }

    // =========================================================================
    // Whitelisted liquidator management
    // =========================================================================

    /// @notice Whitelists an address, allowing it to call liquidation functions.
    function setWhitelistedLiquidator(address liquidator, bool isWhitelisted) external onlyAdmin {
        whitelistedLiquidators[liquidator] = isWhitelisted;
        if (isWhitelisted) _liquidatorRoster().add(liquidator);
        else _liquidatorRoster().remove(liquidator);
        emit LiquidatorWhitelistUpdated(liquidator, isWhitelisted);
    }

    /// @notice Number of whitelisted liquidators (whitelisted through this implementation).
    function whitelistedLiquidatorCount() external view returns (uint256) {
        return _liquidatorRoster().length();
    }

    /// @notice The `index`-th whitelisted liquidator (order changes on removal).
    function whitelistedLiquidatorAt(uint256 index) external view returns (address) {
        return _liquidatorRoster().at(index);
    }

    /// @dev Roster of the whitelisted liquidators, so a key handover can list and remove every one. Kept
    ///      in a namespaced slot: the sequential layout the logic modules mirror does not move.
    bytes32 private constant _LIQUIDATOR_ROSTER_SLOT = keccak256("bytestrike.ClearingHouse.liquidatorRoster");

    function _liquidatorRoster() private pure returns (EnumerableSet.AddressSet storage roster) {
        bytes32 slot = _LIQUIDATOR_ROSTER_SLOT;
        assembly {
            roster.slot := slot
        }
    }

    // =========================================================================
    // Trader allowlist management
    // =========================================================================

    /// @notice Sets the address that can manage the trader allowlist.
    /// @param manager The new manager, or address(0) to leave management with the owner. Not the owner
    ///        itself, which manages the allowlist anyway while its levers are live.
    function setAllowlistManager(address manager) external onlyAdmin {
        if (manager == msg.sender) revert NotAllowlistManager();
        allowlistManager = manager;
        emit AllowlistManagerUpdated(manager);
    }

    /// @notice Turns allowlist enforcement on or off for all trader functions.
    function setAllowlistEnforced(bool enforced) external onlyAdmin {
        allowlistEnforced = enforced;
        emit AllowlistEnforcementUpdated(enforced);
    }

    /// @notice Adds or removes a batch of wallets from the trader allowlist.
    /// @param traders The wallets to update.
    /// @param isAllowed Whether the wallets can call trader functions.
    function setAllowedTraders(address[] calldata traders, bool isAllowed) external onlyAllowlistManager {
        for (uint256 i = 0; i < traders.length; i++) {
            allowedTraders[traders[i]] = isAllowed;
            emit TraderAllowlistUpdated(traders[i], isAllowed);
        }
    }

    // =========================================================================
    // Internal helpers (Quote Collateral)
    // =========================================================================

    function _reservedMarginForToken(address account, address quoteToken) internal view returns (uint256 reserved) {
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i = 0; i < markets.length; i++) {
            IMarketRegistry.Market memory mkt = IMarketRegistry(marketRegistry).getMarket(markets[i]);
            if (mkt.quoteToken == quoteToken) {
                reserved += positions[account][markets[i]].margin;
            }
        }
    }

    /// @notice Units of `quoteToken` the vault holds for the protocol rather than any account: the
    ///         funding pots and funding surplus of the token's markets.
    function protocolHeld(address quoteToken) public view returns (uint256 held) {
        bytes32[] memory ids = IMarketRegistry(marketRegistry).marketIdsForQuote(quoteToken);
        for (uint256 i = 0; i < ids.length; i++) {
            held += fundingPot[ids[i]] + fundingSurplus[ids[i]];
        }
    }

    /// @notice Reverts (BookInsolvent) unless deposits of `quoteToken` may reopen after a wipe-out:
    ///         the vault must hold at least every balance (CollateralVault.totalBalances) and the
    ///         units it holds for the protocol (protocolHeld). Called by CollateralVault.setPause,
    ///         which keeps a wiped-out book whose uncovered shortfall left it insolvent closed to new
    ///         deposits (they would pay out the old book's claims) until the gap is made good.
    function checkReopen(address quoteToken) external view {
        ICollateralVault v = ICollateralVault(vault);
        if (v.totalOf(quoteToken) < v.totalBalances(quoteToken) + protocolHeld(quoteToken)) revert BookInsolvent();
    }

    /// @notice Wipes out the book of `quoteToken` (CollateralVault.socializeLoss of the whole
    ///         liability, which pauses its deposits) when a socialized loss has left less than one
    ///         whole token of balances in all behind open interest. Holders that each round to
    ///         nothing can keep the pooled liability above the vault's dust threshold, so its own
    ///         check never fires while no one can withdraw anything; deposits must not reopen into
    ///         that book. Owner only, and only in that state (NotInsolventDust otherwise): the
    ///         balances in all must be less than one whole token and worth less than 1 USD
    ///         (CollateralVault.getTokenValueX18), so the solvent book of a token worth more than
    ///         1 USD a token cannot be wiped out with up to a whole token behind it.
    function wipeOutQuote(address quoteToken) external onlyAdmin nonReentrant {
        ICollateralVault v = ICollateralVault(vault);
        uint256 total = v.totalBalances(quoteToken);
        if (
            v.wipedOut(quoteToken) || (v.lossIndex(quoteToken) == 1e27 && v.lossEpoch(quoteToken) == 0)
                || total >= v.getConfig(quoteToken).baseUnit || v.getTokenValueX18(quoteToken, total) >= 1e18
                || !hasOpenInterest(quoteToken)
        ) revert NotInsolventDust();
        v.socializeLoss(quoteToken, type(uint256).max);
    }

    /// @notice Converts `account`'s vault shares of `token` into the current loss epoch (anyone may
    ///         call it), so a stale holder whose balance rounds to nothing stops counting in the
    ///         vault's stale liability (CollateralVault.settlePnL of 0).
    function syncShares(address account, address token) external nonReentrant {
        ICollateralVault(vault).settlePnL(account, token, 0);
    }

    /// @notice Whether any market quoted in `quoteToken` (MarketRegistry.marketIdsForQuote, paused
    ///         ones included) has an open position, long or short.
    /// @dev Read by CollateralVault only in socializeLoss, when a liquidation shortfall would leave
    ///      the token's total below 1e-4 of a whole token: open positions with only that dust behind
    ///      them make the token's book a wipe-out (CollateralVault.wipedOut). Ordinary debits never
    ///      read it.
    function hasOpenInterest(address quoteToken) public view returns (bool) {
        bytes32[] memory ids = IMarketRegistry(marketRegistry).marketIdsForQuote(quoteToken);
        for (uint256 i = 0; i < ids.length; i++) {
            if (totalLongOI[ids[i]] != 0 || totalShortOI[ids[i]] != 0) return true;
        }
        return false;
    }

    /// @notice Pushes trade fees and liquidation penalty shares that stayed booked in the vault to
    ///         their fee router, which splits them.
    /// @dev Callable by anyone: the amounts can only go to the router. A ledger whose transfer loses
    ///      part of the amount to a token fee is pushed only in the owner's sweep and otherwise stays
    ///      booked (ClearingHouseFunding._sendFee). Each ledger is pushed on its
    ///      own, so one that fails (kept booked, FeeSweepFailed) cannot hold back the other; reverts,
    ///      keeping both booked, when nothing moved and a push failed (e.g. withdrawals of the token
    ///      paused). With a quote token
    ///      that takes a surcharge from the sender, the part of the booked amount the surcharge did
    ///      not leave room to send stays booked (_sendFee); the event carries what left the vault
    ///      balance.
    ///      Runs in ClearingHouseFunding.sweepFees.
    function sweepFees(address, address) external nonReentrant {
        _delegateTo(_funding, msg.data);
    }

    /// @notice Moves the trade fees and penalty shares pending for one fee router, with the vault
    ///         balance that holds them, to another router, so fees stranded on a route that cannot be
    ///         pushed (e.g. a router bound to another clearing house) can be swept through a valid one.
    /// @dev Owner only. Runs in ClearingHouseFunding.reroutePendingFees.
    function reroutePendingFees(address, address, address) external onlyAdmin nonReentrant {
        _delegateTo(_funding, msg.data);
    }

    /// @notice Withdraws a fee booked on a fee router's vault balance to the router and runs its split.
    /// @dev Self-call only, so a failing withdrawal or split reverts both and the fee stays booked.
    ///      Runs in ClearingHouseFunding.pushFee.
    function pushFee(address, address, uint256, bool) external {
        if (msg.sender != address(this)) revert NotSelf();
        _delegateTo(_funding, msg.data);
    }

}
