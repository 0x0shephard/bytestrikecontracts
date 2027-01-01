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

    /// @notice Cumulative statistic of socialized plus uncovered liquidation shortfalls across all
    ///         liquidations (includes losses covered from prior wipe-out haircut credit and does not
    ///         decrease when `coverWipeoutHole` pays).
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
    /// @dev Mirrored in ClearingHouseLogicBase; booked at funding and holding-fee settlement by
    ///      ClearingHouseLogicBase (_bookPot) and ClearingHouseFunding (_chargeHoldingFee), and on
    ///      zero-OI excess reclaim by ClearingHouse.
    mapping(bytes32 marketId => uint256 amount) public fundingSurplus; // slot 15

    /// @notice Trade fees (when pushing them out failed) and accrued holding fees booked to a fee
    ///         router's vault balance, awaiting `sweepFees`.
    /// @dev Mirrored in ClearingHouseLogicBase (written by ClearingHouseLogic for trade fees and
    ///      ClearingHouseFunding for holding fees and fee sweeps).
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
    /// @dev Mirrored in ClearingHouseLogicBase; written by ClearingHouseLiquidation.lockMarginTopUp.
    mapping(address account => mapping(bytes32 marketId => MarginLock)) public marginLocks; // slot 20

    /// @notice Funding pot per market, in quote-token units: funding actually collected from payers
    ///         (net of the surplus share booked to fundingSurplus) plus what the shortfall waterfall
    ///         covered of a liquidated payer's unpaid funding, less what receivers were paid. Tokens
    ///         in the vault that belong to no balance. Receivers are paid only from it.
    /// @dev Mirrored in ClearingHouseLogicBase. Written down by a liquidation shortfall only once every
    ///      vault balance in its quote token is gone, after the pro-rata cut of those balances
    ///      (ClearingHouseViews.coverShortfall, step 4).
    mapping(bytes32 marketId => uint256 units) public fundingPot; // slot 21

    /// @dev Raw funding claims storage (slot 22); read externally through the epoch-scoped
    ///      `fundingClaims(account, marketId)` getter. Mirrored in ClearingHouseLogicBase.
    mapping(address account => mapping(bytes32 marketId => uint256 valueX18)) internal _fundingClaimsRaw; // slot 22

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
    /// @dev Raw stored units of protocol liquidation penalty owed; read externally through the
    ///      wipe-out-epoch-scoped liquidationPenaltyOwedUnits(account, marketId) getter.
    mapping(address account => mapping(bytes32 marketId => uint256 units)) internal _owedPenaltyRaw; // slot 27
    /// @dev Unbooked funding surplus carry (1e18 quote value) held in the pot when sub-unit fractions
    ///      or protected/rounding-credit reserves defer conversion to whole units of fundingSurplus.
    mapping(bytes32 marketId => uint256 valueX18) internal fundingSurplusCarryX18; // slot 28
    /// @dev Deprecated: the keepers holding a deferred share. Never read or written.
    mapping(address account => mapping(address quoteToken => address[] keepers)) internal _deprecatedDeferredKeepers; // slot 29
    /// @dev Deprecated: markets whose closed position once kept an owed protocol share. A closing
    ///      position's share is now collected or forgiven when it closes. Never read or written.
    mapping(address account => mapping(address quoteToken => bytes32[] marketIds)) internal _deprecatedClosedShareMarkets; // slot 30
    /// @dev Packed per-market block liquidation accumulator:
    ///      `(blockTag << 192) | flags | shortVolX18 << 64 | longVolX18`, where
    ///      `blockTag = _currentBlock() + 1` (for block-0 safety) and `longVolX18` / `shortVolX18` are
    ///      the cumulative normalized volume of the block's long / short liquidations
    ///      (ClearingHouseLiquidation: `filled / min(preX, lowest base reserve a swap of the block
    ///      started from)`, scaled by `20 / feeBps` below 20 bps, 1e18 on a zero-fee or wiped-out
    ///      market; each capped at 1e18). Bit 190 / 191 marks a long / short liquidation that a
    ///      same-block swap in its direction (a trade or another liquidation) preceded. Once the two
    ///      volumes sum to `>= 1e15`, opens and closes on `marketId` revert for the rest of the block;
    ///      a liquidation reverts once the opposite side is marked and its own volume is `>= 1e15`.
    mapping(bytes32 marketId => uint256 blockNumberPlusOne) internal _lastLiquidationBlock; // slot 31
    /// @dev Wipe-out epoch and signed wipe-out hole (`int128`, token units: `> 0` unfunded hole,
    ///      `< 0` over-haircut credit) per quote token.
    mapping(address quoteToken => WipeoutState) internal _wipeoutState; // slot 32
    /// @dev Wipe-out epoch at which an account's owed liquidation penalty units were booked.
    mapping(address account => mapping(bytes32 marketId => uint128 epoch)) internal _penaltyOwedEpoch; // slot 33
    /// @dev Consumed un-owed margin weight (`marginSpent`) while owed penalties exist.
    mapping(address account => mapping(bytes32 marketId => UnowedSpend)) internal _unowedSpend; // slot 34
    /// @dev Per-market funding epoch, rounding-credit reserve, and protected socialized pot state.
    mapping(bytes32 marketId => FundingState) internal _fundingState; // slot 35

    /// @notice Band used when a market has none set: 5%.
    uint256 public constant DEFAULT_LIQUIDATION_PRICE_BAND_BPS = 500;
    /// @notice Narrowest liquidation price band a market may have, and so the smallest allowed gap
    ///         mmrBps - liquidationPenaltyBps: 1%. A narrower band blocks the next liquidation of a
    ///         long (short) as soon as one liquidation leaves the mark that far below (above) the index.
    uint256 public constant MIN_LIQUIDATION_BAND_BPS = 100;
    /// @notice Time after the quote oracle's post-restart sequencer grace period, and after the quote
    ///         price becomes readable again following a stale round, during which liquidation stays
    ///         closed, so traders can top up first. Mirrored in ClearingHouseLiquidation.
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
    error SweepBurnsRevenue();
    error InvalidOpenInterestCaps();
    error InvalidRegistry();
    error InvalidRiskParams();
    error InvalidSize();
    error InvalidVault();
    error LiquidationPriceOutOfBand(uint256 markPriceX18, uint256 indexPriceX18);
    error LiquidationReactionWindow();
    error MMRZero();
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
    error SizeZero();
    error TraderNotAllowed();
    error TooManyActiveMarkets();
    error WipeoutHoleUnfunded();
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

    /// @notice Modifier to restrict access to whitelisted liquidators (blocks frozen outgoing owner).
    modifier onlyWhitelistedLiquidator() {
        if (!whitelistedLiquidators[msg.sender] || (msg.sender == owner() && _handoverFrozen())) {
            revert NotWhitelistedLiquidator();
        }
        _;
    }

    /// @notice Modifier to restrict access to the allowlist manager or the owner (the owner only while
    ///         its levers are not frozen by a handover).
    modifier onlyAllowlistManager() {
        if (msg.sender != allowlistManager && (msg.sender != owner() || _handoverFrozen())) {
            revert NotAllowlistManager();
        }
        _;
    }

    /// @notice Modifier to restrict risk-increasing trader functions (openPosition) while the allowlist is enforced.
    /// @dev Exits (closePosition, addMargin, removeMargin, withdraw) stay open so a removed wallet can always de-risk and leave.
    ///      deposit is allowed for an unlisted wallet only for a token that quotes at least one of its active positions
    ///      (`_hasActiveMarketOnQuote`), so a removed holder can top up its positions' quote token(s) but is refused for
    ///      any token none of its active positions use.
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
        (bool okL, bytes memory retL) = logic.staticcall(abi.encodeWithSignature("viewsModule()"));
        if (!okL || retL.length != 32 || abi.decode(retL, (address)).code.length == 0) revert InvalidLogic();
        (bool okF, bytes memory retF) = funding.staticcall(abi.encodeWithSignature("fundingModuleV4()"));
        if (!okF || retF.length != 32 || abi.decode(retF, (uint256)) != 1) revert InvalidLogic();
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
    /// @param admin The address set as the contract `owner` (`HandoverOwnableUpgradeable` /
    ///              `Ownable2StepUpgradeable`; there is no role-based admin on ClearingHouse).
    function initialize(address _vault, address _marketRegistry, address admin) external initializer {
        if (_vault == address(0) || _vault.code.length == 0) revert InvalidVault();
        if (_marketRegistry == address(0) || _marketRegistry.code.length == 0) revert InvalidRegistry();
        (bool okR, bytes memory retR) = _marketRegistry.staticcall(abi.encodeWithSignature("clearingHouse()"));
        if (!okR || retR.length != 32) revert InvalidRegistry();
        address regCH = abi.decode(retR, (address));
        if (regCH != address(0) && regCH != address(this)) revert InvalidRegistry();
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
    /// @dev While the allowlist is enforced, an unlisted wallet can deposit a token only if it has an
    ///      active position in a market quoted in that token (`_hasActiveMarketOnQuote`), so a holder
    ///      removed from the allowlist can top up its positions' quote token(s) but is refused for any
    ///      token none of its active positions use.
    function deposit(address token, uint256 amount) external override nonReentrant {
        if (allowlistEnforced && !allowedTraders[msg.sender] && !_hasActiveMarketOnQuote(msg.sender, token)) {
            revert TraderNotAllowed();
        }
        if (!(amount > 0)) revert AmountZero();
        uint256 received = ICollateralVault(vault).deposit(token, amount, msg.sender);
        emit CollateralDeposited(msg.sender, token, received);
    }

    function _hasActiveMarketOnQuote(address account, address token) internal view returns (bool) {
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i = 0; i < markets.length; i++) {
            if (IMarketRegistry(marketRegistry).getMarket(markets[i]).quoteToken == token) return true;
        }
        return false;
    }

    /// @notice Wipe-out-epoch-scoped protocol liquidation penalty share owed by `account` on `marketId`.
    function liquidationPenaltyOwedUnits(address account, bytes32 marketId) external view returns (uint256) {
        uint256 u = _owedPenaltyRaw[account][marketId];
        if (u == 0) return 0;
        address q = IMarketRegistry(marketRegistry).getMarket(marketId).quoteToken;
        return _penaltyOwedEpoch[account][marketId] == _wipeoutState[q].epoch ? u : 0;
    }

    /// @notice Deposits quote tokens and adds them to an open position's margin in one call.
    /// @dev Stays open while ordinary vault deposit pauses, caps, or enabled flag apply, so a fully allocated
    ///      trader can still defend a position (reverts while `wipedOut[token]` is set until reopened).
    ///      When the market's index oracle is readable, carried funding debt is paid first from the
    ///      newly deposited tokens (`payTopUpDebt`); during an index outage, carried debt stays stored
    ///      and the deposit goes straight to margin (during any quote-oracle outage, including
    ///      combined with an index outage, reverts `QuoteOracleUnavailable`). Any remaining growth is
    ///      added to margin and bounded so equity after the top-up (margin valued at
    ///      the backing collateral, plus min(unrealized PnL at the index, 0), minus funding debt, as
    ///      removeMargin measures it) does not exceed initial margin at the index (or 100% notional at
    ///      the vAMM's cached index during an index outage), except when the top-up solely cured
    ///      carried funding debt (with at most 1 unit sub-RAY rounding slack). The amount stays locked
    ///      in the position (marginLocks): removeMargin does not count it towards the initial margin it
    ///      must leave, so it is released only as the position is reduced or closed, or spent as the
    ///      position's margin falls without a size change (funding, fees, a penalty or a surplus draw
    ///      spend it first).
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
        uint256 received = ICollateralVault(vault).depositForMargin(m.quoteToken, amount, msg.sender);
        // Adds the value of what the balance grew by to the margin, bounds the top-up by the position's
        // shortfall from its initial margin at the index and locks it against removeMargin
        // (ClearingHouseLiquidation.lockMarginTopUp).
        uint256 valueX18 = abi.decode(
            _delegateTo(
                _liquidation,
                abi.encodeWithSignature("lockMarginTopUp(address,bytes32,uint256)", msg.sender, marketId, balance)
            ),
            (uint256)
        );
        _settleAccountFunding(msg.sender, marketId, 1);
        emit CollateralDeposited(msg.sender, m.quoteToken, received);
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
            // An account with positions on the token waits out the liquidation reaction window, as
            // removeMargin does, so it cannot pull collateral while liquidations are held.
            _delegateTo(_liquidation, abi.encodeWithSignature("checkLiquidationWindow(address)", token));
            if (ICollateralVault(vault).balanceOf(msg.sender, token) < amount) revert InsufficientBalance();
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
    function addMargin(bytes32 marketId, uint256 amount) external override nonReentrant {
        // Every position on the market's quote token is settled first, so the sibling check and the
        // free collateral below are read on the settled margins, debts and balance.
        _settleAccountFunding(msg.sender, marketId, 1);
        if (!(amount > 0)) revert AmountZero();
        if (positions[msg.sender][marketId].size == 0) revert NoPosition();
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        // The topped-up position counts as not liquidatable while its own index cannot be read: it
        // cannot be liquidated until the index is back, so its outage must not block its top-up.
        address oracle = m.oracle;
        uint256 indexPrice;
        if (oracle != address(0)) {
            assembly ("memory-safe") {
                mstore(0x00, 0x98d5fdca00000000000000000000000000000000000000000000000000000000)
                let ok := staticcall(gas(), oracle, 0x00, 0x04, 0x00, 0x20)
                if and(ok, iszero(lt(returndatasize(), 0x20))) { indexPrice := mload(0x00) }
            }
        }
        bool ownLiquidatable = indexPrice > 0 && _isLiquidatable(msg.sender, marketId);
        if (!ownLiquidatable && _hasLiquidatable(msg.sender, m.quoteToken, marketId, 1) == 1) {
            revert HasLiquidatablePosition();
        }
        // Value of the balance without the penalty share units still owed on the token, above the
        // reserved margin (ClearingHouseLiquidation.unowedFreeValue).
        uint256 freeX18 = abi.decode(
            _delegateTo(
                _liquidation,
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
    ///      whole position at max(mark, index) for longs and max(mark, index, entryPriceX18) for shorts;
    ///      the margin left must stay above maintenance (PnL at the index) and cover the liquidation
    ///      penalty, and `fundingDebt` must be zero after settlement. Unrealized profit never counts,
    ///      and neither does margin locked through `depositMargin` (`marginLocks`, whose nominal lock
    ///      is not immediately cut on socialization and can hold back later fresh collateral added via
    ///      ordinary `deposit()`, though a `depositMargin` by an underbacked account—pre-deposit
    ///      balance valued at par after haircut below reserved margin—permanently scales down existing
    ///      margins and `marginLocks` across all of that account's positions in the quote token before
    ///      adding the new margin). Also settles same-quote funding in mode 1, ending `marketId`'s
    ///      penalty episode if healthy and collecting any owed penalty share from free collateral.
    /// @param marketId The ID of the market for the position.
    /// @param amount The amount of margin to remove (in quote currency value, 1e18).
    function removeMargin(bytes32 marketId, uint256 amount) external override nonReentrant {
        amount;
        _settleAccountFunding(msg.sender, marketId, 1);
        _delegateTo(
            _liquidation,
            abi.encodeWithSignature(
                "checkLiquidationWindow(address)", IMarketRegistry(marketRegistry).getMarket(marketId).quoteToken
            )
        );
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

    /// @dev Bitmask from `ClearingHouseViews.hasLiquidatable` across the account's positions on
    ///      `quoteToken` other than `skip`: bit 0 (`1`) = liquidatable sibling; bit 1 (`2`) =
    ///      `checkCloseFill` band check required (skipped position or nonzero-balance debt-only
    ///      sibling); bit 2 (`4`) = `mustClose` full-close required (mode 4 debt-only sibling).
    ///      Modes: 0 checks every position; 1 skips unreadable-index positions; 2 also skips paused
    ///      liquidatable positions; 3 (for `withdraw`: checks owed penalty units + reserved-margin
    ///      backing, then runs mode 0); 4 adds wipe-out debt-only full-close allowance (`0`, `1`, `2`,
    ///      `4`, or `6`).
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
    function _isLiquidatable(address account, bytes32 marketId) internal view returns (bool) {
        PositionView storage position = positions[account][marketId];
        if (position.size == 0) return false;
        (uint256 debtLeft, int256 margin) = _settledMargin(account, marketId);
        (int256 effectiveMargin, uint256 maintenanceMargin) =
            _marginAt(position, marketId, margin, _getRiskPrice(_getMarketInfo(marketId)));
        return effectiveMargin < int256(maintenanceMargin) || debtLeft != 0;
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

    function _liqView(bytes memory data) internal view returns (bytes memory) {
        (bool ok, bytes memory ret) = address(this).staticcall(abi.encodeCall(this.delegateLiqView, (data)));
        if (!ok) assembly { revert(add(ret, 32), mload(ret)) }
        return abi.decode(ret, (bytes));
    }

    function delegateLiqView(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(this)) revert NotSelf();
        return _delegateTo(_liquidation, data);
    }

    /// @dev Effective margin (margin valued at the backing collateral as settling the account's
    ///      funding now would leave it, net of the funding debt left, plus unrealized PnL at the index)
    ///      and maintenance margin of an open position. Pending funding is counted as the settlement
    ///      pays it, so keepers and UIs see the liquidation status without a prior settleFunding. Margin
    ///      is valued at par less the collateral haircut, so a quote depeg does not lower it (#7).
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
        if (size == 0 || priceX18 == 0) return 0;
        return Calculations.pnlX18(position.entryPriceX18, priceX18, uint256(size > 0 ? size : -size), size > 0);
    }


    /// @notice Sets the aggregate open-interest caps for a market. 0 disables a cap.
    /// @dev Lowering a cap below current OI never traps positions: closes, pure reductions and
    ///      liquidations are never capped. When `maxGrossOI != 0`, let `side` be the post-trade OI of
    ///      the actually growing side when `maxNetOI != 0` (`longOIAfter` if `longOIAfter > longOIBefore`,
    ///      else `shortOIAfter` if `shortOIAfter > shortOIBefore`, else `0`), or `0` when
    ///      `maxNetOI == 0`. The toward-index check applies whenever `gross > maxGrossOI` OR
    ///      `(side > maxNetOI && 2 * side > maxGrossOI)` (capping non-toward opens on any growing side
    ///      at `T = max(floor(maxGrossOI / 2), maxNetOI)` when `maxNetOI != 0`; when `maxNetOI == 0`,
    ///      `side == 0`, so only `gross > maxGrossOI` triggers the check): in that branch, a trade is
    ///      accepted only if it moves the vAMM mark strictly toward the index without crossing it AND
    ///      satisfies the growing-side bound `2 * side <= maxGrossOI + maxNetOI` (checking `side`
    ///      directly against `B = floor((maxGrossOI + maxNetOI) / 2)`, preserving toward-index
    ///      arbitrage up to `B`).
    ///      For net OI, a trade may increase or flip net OI whenever `netAfter <= maxNetOI`; only when
    ///      `netAfter > maxNetOI` must net OI not rise and stay on the same side (see
    ///      ClearingHouseViews.checkOpenInterestCaps). `maxGrossOI` caps long OI + short OI and
    ///      `maxNetOI` caps |long OI - short OI| (base units, 1e18; it limits new one-sided exposure only,
    ///      and requires a non-zero maxGrossOI at least as large). Runs in
    ///      ClearingHouseFunding.setOpenInterestCaps.
    function setOpenInterestCaps(bytes32, uint128, uint128) external onlyAdmin {
        _delegateTo(_funding, msg.data);
    }

    /// @dev Current block number, using Arbitrum's ArbSys(0x64).arbBlockNumber() L2 block number on
    ///      Arbitrum One (42161), Arbitrum Nova (42170), and Arbitrum Sepolia (421614), falling back
    ///      to block.number elsewhere (on any other Arbitrum-based chain whose chain ID is not listed
    ///      here, `block.number` is used and the same-block lock lasts one parent-chain block).
    function _currentBlock() internal view returns (uint256) {
        if (block.chainid == 42161 || block.chainid == 421614 || block.chainid == 42170) {
            (bool ok, bytes memory ret) = address(0x64).staticcall(abi.encodeWithSignature("arbBlockNumber()"));
            if (ok && ret.length >= 32) return abi.decode(ret, (uint256));
        }
        return block.number;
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
    ///      During a quote-token wipe-out (`wipedOut`), a pure reduction executed via `openPosition`
    ///      pulls any realized loss exceeding the vault debit cap directly from the trader's wallet
    ///      (ClearingHouseLogic._payFromWallet, requiring ERC-20 allowance to ClearingHouse); pulling
    ///      unpaid funding debt from the wallet requires a full `closePosition` (`openPosition`
    ///      reverts `HasLiquidatablePosition()` if any position on the quote token still carries
    ///      unpaid funding debt).
    /// @param marketId The ID of the perpetual market.
    /// @param isLong True for a long position, false for a short position.
    /// @param size The amount of base asset to trade.
    /// @param amountLimit For longs (buying base): max quote to spend, trade fee included. For shorts
    ///        (selling base): min quote to receive, net of the trade fee. During a wipe-out, also
    ///        covers any realized `ProfitHaircut` (including on flips). 0 = no limit.
    /// @param deadline Last timestamp at which the trade may execute.
    function openPosition(bytes32 marketId, bool isLong, uint128 size, uint256 amountLimit, uint256 deadline)
        external
        override
        onlyAllowedTrader
        nonReentrant
    {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (_tradeLocked(marketId)) revert SameBlockPostLiquidationTrade();
        _openPosition(marketId, isLong, size, amountLimit);
    }

    function _openPosition(bytes32 marketId, bool isLong, uint128 size, uint256 amountLimit) internal {
        // Settle funding for all active markets and the target market to ensure margin values are current
        _settleAccountFunding(msg.sender, marketId, 0);

        // Block new positions if the user has a liquidatable position on the target market's quote
        // token (the collateral the trade draws on); other quote tokens' feeds cannot block the open.
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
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
        uint256 effFee = _applyTrade(msg.sender, marketId, baseDelta, quoteDelta, false, closeQuote);

        // A trade that only shrinks the trader's position (no flip) is exempt from the OI caps and
        // maxPositionSize, matching closePosition. A flip is checked in full.
        bool pureReduction = _isPureReduction(sizeBefore, positions[msg.sender][marketId].size);
        if (!pureReduction) {
            _delegateTo(_liquidation, abi.encodeWithSignature("checkLiquidationWindow(address)", m.quoteToken));
        }
        if (amountLimit != 0 && ICollateralVault(vault).wipedOut(m.quoteToken)) {
            _checkDeferredSlippage(isLong, baseDelta, quoteDelta, effFee, amountLimit, size);
        }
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

        MarketRiskParams storage rp = marketRiskParams[marketId];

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
    ///      close's average fill is bounded on the adverse side of the liquidation price band around
    ///      the index (with a 1-unit quote adjustment; favorable fills past the opposite bound pass,
    ///      `LiquidationPriceOutOfBand` otherwise), so a pushed mark or trade price impact can move
    ///      collateral out by at most the width of the band.
    ///      A voluntary full close of a position liquidatable solely due to `fundingDebt` (while
    ///      effective equity still meets maintenance margin, `eff >= mm`) is allowed at any time (not
    ///      only during wipe-out), forcing a full fill (`mustClose = true`) so realized profit, margin,
    ///      and free balance settle the debt in full. Skipping a same-quote sibling that is liquidatable
    ///      solely due to `fundingDebt` (`sibMode = 4`) remains gated on an active quote-token wipe-out
    ///      (`wipedOut`) and full close (subject to the adverse band check while vault balance > 0).
    ///      Normally, a realized loss beyond the position's margin plus the account's free collateral
    ///      reverts (InsufficientQuoteCollateral): only a liquidation can realize a shortfall. During
    ///      a wipe-out, however, if a pure reduction (via `closePosition` OR a pure reduction through
    ///      `openPosition`, partial or full) has a realized loss—or a full `closePosition` (not
    ///      `openPosition`) has unpaid funding debt—that exceeds the vault debit cap (the position's
    ///      backed margin plus free collateral, at most the vault balance, even if vault balance still
    ///      backs other positions), the remainder is pulled directly from the trader's wallet
    ///      (ClearingHouseLogic._payFromWallet, requiring ERC-20 allowance to ClearingHouse).
    ///      A full close of a position that owes a protocol penalty share collects it in full (or up
    ///      to 1 raw unit less when `_vaultIndex < 1e27` due to share-index rounding) while the
    ///      account holds another open position on the quote token (PenaltyShareNotCovered otherwise,
    ///      also during that position's index outage); the account's last such position pays what its
    ///      balance holds and only the rest is forgiven. Partial reductions do not trigger the
    ///      closing-position penalty collection (though their preceding funding settlement may still
    ///      collect from free collateral), and owed penalty units are reserved ahead of realized
    ///      losses and fees: outside an active quote-token wipe-out, when `balance <= owed`, a
    ///      reduction or close that realizes a loss or incurs a trade fee not covered by realized
    ///      profit — or a full close whose unpaid `fundingDebt` is not covered by realized profit
    ///      (partial reductions while carrying unpaid `fundingDebt` fail the preceding liquidation and
    ///      health checks in `_openPosition` / `_closePosition`) — reverts
    ///      `InsufficientQuoteCollateral` or `InsufficientQuoteForFee` until the trader deposits
    ///      enough quote units to cover `owed - balance`, any realized loss/trade fee, and (on a full
    ///      close) the quote-unit equivalent of unpaid `fundingDebt` net of rounding credit (plus any
    ///      sub-RAY share-index rounding slack or extra collateral needed under a shared
    ///      multi-position debit cap, via `deposit` while deposits are open), or closes with realized
    ///      profit in quote units covering `owed - balance`, the trade fee, and the quote-unit
    ///      equivalent of unpaid `fundingDebt` net of rounding credit. On an underbacked account
    ///      the released margin backs the other positions first, so such a full close can revert
    ///      although the balance holds the share's units, until the account deposits or closes the
    ///      other positions.
    /// @param marketId The ID of the perpetual market.
    /// @param size The amount of base asset to trade for closing the position.
    /// @param amountLimit For closing longs (selling base): min quote to receive, net of the trade fee.
    ///        For closing shorts (buying base): max quote to spend, trade fee included. During a
    ///        wipe-out, also covers any realized `ProfitHaircut`. 0 = no limit.
    /// @param deadline Last timestamp at which the close may execute (DeadlineExpired after it), so a
    ///        close included late does not fill against a mark and index the trader never saw. Every
    ///        close carries one; there is no form without it.
    function closePosition(bytes32 marketId, uint128 size, uint256 amountLimit, uint256 deadline)
        external
        override
        nonReentrant
    {
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (_tradeLocked(marketId)) revert SameBlockPostLiquidationTrade();
        _closePosition(marketId, size, amountLimit);
    }

    function _closePosition(bytes32 marketId, uint128 size, uint256 amountLimit) internal {
        _settleAccountFunding(msg.sender, marketId, 1);
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        bool wiped = ICollateralVault(vault).wipedOut(m.quoteToken);
        bool mustClose;
        // L-2: allow voluntary full close whenever a position is liquidatable solely due to fundingDebt
        // (`eff >= mm`), not only during wipe-out; partial/clamped fills and underwater (`eff < mm`)
        // positions still revert `PositionLiquidatable`.
        if (_isLiquidatable(msg.sender, marketId)) {
            PositionView storage pos = positions[msg.sender][marketId];
            (, int256 margin) = _settledMargin(msg.sender, marketId);
            (int256 eff, uint256 mm) = _marginAt(pos, marketId, margin, _getRiskPrice(m));
            if (
                pos.size == 0
                    || uint256(size) != uint256(pos.size > 0 ? pos.size : -pos.size) || eff < int256(mm)
            ) revert PositionLiquidatable();
            mustClose = true;
        }
        PositionView storage position = positions[msg.sender][marketId];
        uint256 absSize = uint256(position.size > 0 ? position.size : -position.size);
        // A sibling no keeper can liquidate now (its index unreadable, or its market paused) does not
        // block the close, but the close's fill is then bounded on the adverse side of the liquidation
        // price band (can move out up to the width of the band, with 1-unit quote adjustment; favorable
        // fills past the opposite bound pass). Skipping a sibling liquidatable solely due to fundingDebt
        // (`sibMode = 4`) remains gated on an active wipe-out (`wiped`) and a full close.
        uint256 sibMode = wiped && absSize != 0 && uint256(size) == absSize ? 4 : 2;
        uint256 siblings = _hasLiquidatable(msg.sender, m.quoteToken, marketId, sibMode);
        if ((siblings & 1) != 0) revert HasLiquidatablePosition();
        if ((siblings & 4) != 0) mustClose = true;
        if (!(IMarketRegistry(marketRegistry).isActive(marketId))) revert MarketNotActive();
        if (!(m.vamm != address(0))) revert MarketNotFound();
        if (!(size > 0)) revert SizeZero();

        if (!(position.size != 0)) revert NoPosition();
        if (!(uint256(size) <= absSize)) revert ReduceExceedsPosition();

        // Enforce minPositionSize on the requested remainder to prevent dust. A fill the vAMM reserve
        // floor clamps may leave less; the trader closes it in full once there is room. A position
        // that still owes a protocol penalty share may be reduced below it (to 1 base unit), keeping
        // the share: a full close beside another open position must pay it in full (or up to 1 raw
        // unit less when `_vaultIndex < 1e27`) and cannot while a sibling's index is down, so the
        // remainder is never trapped at the minimum size.
        {
            uint256 remainingSize = absSize - uint256(size);
            uint256 minSize = marketRiskParams[marketId].minPositionSize;
            bool hasOwed = _owedPenaltyRaw[msg.sender][marketId] != 0
                && _penaltyOwedEpoch[msg.sender][marketId] == _wipeoutState[m.quoteToken].epoch;
            if (minSize > 0 && remainingSize > 0 && !hasOwed) {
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
        uint256 effFee = _applyTrade(msg.sender, marketId, baseDelta, quoteDelta, false, 0);
        if (mustClose && position.size != 0) revert PositionLiquidatable();
        if (amountLimit != 0 && wiped) {
            _checkDeferredSlippage(!closingLong, baseDelta, quoteDelta, effFee, amountLimit, size);
        }
        // A close that skipped a sibling no keeper can liquidate must not breach the adverse side of
        // the liquidation price band (ClearingHouseViews.checkCloseFill).
        if ((siblings & 2) != 0) {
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
    ///      Closed for LIQUIDATION_REACTION_WINDOW after the quote oracle's sequencer grace period
    ///      ends, after a quote price round that ends a stale period lands, and after an oracle
    ///      recovery or symbol migration recorded in `CollateralVault.quoteOracleRestoredAt`, since
    ///      addMargin and depositMargin cannot value collateral while the quote price is unreadable
    ///      (ClearingHouseLiquidation._checkLiquidationWindow).
    ///      Same-tx and same-block guards decouple liquidation protection from ordinary trades: a
    ///      tx-scoped EIP-1153 lock (`ClearingHouse.txLiq`) blocks opposite-side liquidations and
    ///      opens/closes in the same transaction (`SameBlockPostLiquidationTrade`), while a
    ///      block-scoped normalized volume accumulator (`_lastLiquidationBlock`) locks opens and closes
    ///      for the rest of the block once cumulative normalized liquidation volume reaches `1e15`:
    ///      `0.1%` of the smaller of the pre-trade base reserve and the lowest one any swap of the
    ///      block started from at a fee of 20 bps or more, half the fee's share below, and any fill on
    ///      a zero-fee or wiped-out market. Volume is kept per side: a liquidation reverts in the block
    ///      once the opposite side's own volume reaches `1e15` and a same-block swap (a trade or another
    ///      liquidation) in that side's direction preceded one of its liquidations (the fee-free
    ///      back-run of a sandwich); same-side liquidations and partial slices are never blocked. Uncapped partial liquidations also enforce minimum size rules
    ///      (reverting `RemainingBelowMinLiquidateFull` if `< minPositionSize`, `<= 1` base unit, or
    ///      `< 0.01%` of pre-trade size, and `MustLiquidateMore` if already underwater with zero vault
    ///      balance). The realized loss, and the funding debt the close settles, are taken from the
    ///      account's whole balance in the quote token; on funding debt, any unpaid protocol surplus
    ///      share (`fundingDebtSurplus`) is dropped first, and what remains unpaid goes through the
    ///      shortfall waterfall (ClearingHouseViews.coverShortfall: (1) the market's insurance fund
    ///      into the vault, (2) the token's unswept funding surplus across its markets, (2b) on
    ///      `toPot` shortfalls, cancelled whole-unit `fundingSurplusCarryX18[marketId]`, (2.5) any
    ///      prior wipe-out haircut credit when `_wipeoutState[q].hole < 0` via `HaircutCreditUsed`,
    ///      capped by pre-draw unowned vault `_excess` on `toPot`, (3) a pro-rata cut of every vault
    ///      balance in the token, and (4) only once every such balance is gone, the token's funding
    ///      pots, excluding `marketId`'s own pot on `toPot`). The penalty is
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
    function liquidate(address account, bytes32 marketId, uint128 size, uint256 amountLimit)
        external
        override
        nonReentrant
        onlyWhitelistedLiquidator
    {
        (size, amountLimit);
        int256 szBefore = positions[account][marketId].size;
        uint256 blockTag = _currentBlock() + 1;
        uint256 tag = (blockTag << 1) | (szBefore > 0 ? 1 : 0);
        bytes32 txKey = bytes32(uint256(keccak256("ClearingHouse.txLiq")) ^ uint256(marketId));
        uint256 prior;
        assembly ("memory-safe") {
            prior := tload(txKey)
        }
        if (szBefore != 0 && prior == (tag ^ 1)) revert SameBlockPostLiquidationTrade();
        uint256 r = abi.decode(_delegateTo(_liquidation, msg.data), (uint256));
        assembly ("memory-safe") {
            tstore(txKey, tag)
        }
        // Below the block tag: bit 190 (closing a long) or 191 (closing a short) marks a liquidation
        // that a same-block swap in its direction preceded; bits 0-63 hold the long liquidations'
        // normalized volume and bits 64-127 the shorts'. Once one side's own volume reaches the lock
        // threshold after such a front-run, the other side cannot be liquidated in the block, so it
        // cannot be the fee-free back-run of a sandwich; a side's dust never blocks the other (#105).
        uint256 w = _lastLiquidationBlock[marketId];
        if ((w >> 192) != blockTag) w = 0;
        uint256 own = szBefore > 0 ? 0 : 64;
        if (uint64(w >> (64 - own)) >= 1e15 && (w >> (191 - own / 64)) & 1 != 0) {
            revert SameBlockPostLiquidationTrade();
        }
        uint256 vol = uint64(w >> own) + uint128(r);
        if (vol > 1e18) vol = 1e18;
        _lastLiquidationBlock[marketId] = (blockTag << 192) | ((r >> 255) << (190 + own / 64))
            | (uint192(w) & ~(uint256(type(uint64).max) << own)) | (vol << own);
    }

    function _tradeLocked(bytes32 marketId) internal view returns (bool) {
        bytes32 txKey = bytes32(uint256(keccak256("ClearingHouse.txLiq")) ^ uint256(marketId));
        uint256 prior;
        assembly ("memory-safe") {
            prior := tload(txKey)
        }
        uint256 blockTag = _currentBlock() + 1;
        uint256 w = _lastLiquidationBlock[marketId];
        return (prior >> 1) == blockTag || ((w >> 192) == blockTag && uint64(w) + uint64(w >> 64) >= 1e15);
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


    /// @notice Funding credit an account is owed in a market (epoch-scoped; 0 if stale).
    function fundingClaims(address account, bytes32 marketId) external view returns (uint256 valueX18) {
        FundingState storage fs = _fundingState[marketId];
        if (fs.accountEpoch[account] != fs.epoch) return 0;
        return _fundingClaimsRaw[account][marketId];
    }

    /// @notice Gets the position details for a user in a specific market (epoch-folded on rollover).
    function getPosition(address account, bytes32 marketId) external view override returns (PositionView memory p) {
        p = positions[account][marketId];
        FundingState storage fs = _fundingState[marketId];
        if (fs.accountEpoch[account] == fs.epoch) return p;
        (
            p.fundingDebt,
            p.fundingDebtSurplus,
            p.fundingRoundCreditX18,
            p.lastFundingPayIndex,
            p.lastFundingReceiveIndex,
            p.lastFundingSurplusIndex
        ) = abi.decode(
            _logicView(abi.encodeWithSignature("effectiveFunding(address,bytes32)", account, marketId)),
            (uint256, uint256, uint256, uint256, uint256, uint256)
        );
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

    /// @notice Gets the total value of a user's account.
    function getAccountValue(address account) external view override returns (int256) {
        return abi.decode(_liqView(abi.encodeWithSignature("accountValue(address)", account)), (int256));
    }


    /// @notice Sets a market's holding fee: a continuing fee per year, in bps, on every open position's
    ///         absolute notional at the index, charged at funding settlement and routed to the fee router
    ///         when paid at settlement.
    /// @dev Makes holding open interest cost something even for a delta-neutral pair, so filling a
    ///      gross OI cap is not free. Unpaid holding fee becomes `fundingDebt` (with `fundingDebtSurplus`);
    ///      when later settled, it can be booked as `fundingSurplus` (subject to `_bookPot` limits) to
    ///      cover shortfalls or flow to the insurance fund, with no share going to the fee router.
    ///      Accrues the old rate up to now first. Runs in ClearingHouseFunding.
    function setHoldingFeeRate(bytes32 marketId, uint256 rateBpsPerYear) external onlyAdmin {
        _delegateTo(_funding, abi.encodeWithSignature("setHoldingFeeRate(bytes32,uint256)", marketId, rateBpsPerYear));
    }

    /// @notice Settles funding payments for a user in a perpetual market.
    /// @dev Also settles the account's other markets on the same quote token and retries markets left
    ///      carrying funding debt using remaining free collateral. A funding credit due in another
    ///      market is reserved as that market's margin (not automatically used to pay a funding debt in
    ///      this market; see `ClearingHouseFunding.settleAccountFunding`).
    function settleFunding(bytes32 marketId, address account) public override nonReentrant {
        _settleAccountFunding(account, marketId, 2);
    }

    /// @notice Moves a market's booked funding surplus out of the vault to the market's insurance fund.
    /// @dev Callable by anyone on lossless quote tokens (reverts `SweepBurnsRevenue()` for non-activeOwner
    ///      callers whenever transit burn occurs, i.e., `debited > received`; during an ownership handover
    ///      `activeOwner()` is zero, so nobody can sweep burning/surcharge tokens until the handover ends).
    ///      The amount can only go to the insurance fund; it holds surplus payers already paid into the
    ///      vault (and holding fees when no fee router is set, as well as settled unpaid holding-fee debt
    ///      booked as funding surplus subject to `_bookPot` limits — with no share going to the fee
    ///      router) as well as ownerless recognized custody
    ///      excess booked at a zero-OI reopen (`pokeQuoteMarkets`) or via `reclaimVaultExcess`. When a booked surplus exists but recognized custody does not exceed total
    ///      vault balances plus funding pots, or while the quote token is wiped out (`wipedOut`), it
    ///      succeeds as a no-op (moves nothing, emitting `FundingSurplusSwept(..., 0)`), whether
    ///      withdrawals are paused or not; it reverts with `"CV: withdrawals paused"` only when it
    ///      actually attempts a vault transfer while withdrawals are paused. Runs in ClearingHouseFunding.
    function sweepFundingSurplus(bytes32 marketId) external nonReentrant {
        _delegateTo(_funding, abi.encodeWithSignature("sweepFundingSurplus(bytes32)", marketId));
    }

    // =========================================================================
    // Delegatecall stubs — forward to ClearingHouseLogic
    // =========================================================================

    function _checkDeferredSlippage(
        bool buy,
        int256 baseDelta,
        int256 quoteDelta,
        uint256 effFee,
        uint256 amountLimit,
        uint128 size
    ) internal pure {
        uint256 filled = uint256(baseDelta >= 0 ? baseDelta : -baseDelta);
        uint256 totalQuote = uint256(quoteDelta >= 0 ? quoteDelta : -quoteDelta);
        require(
            buy
                ? totalQuote + effFee <= Calculations.mulDiv(amountLimit, filled, size)
                : totalQuote >= effFee && totalQuote - effFee >= Calculations.mulDivRoundingUp(amountLimit, filled, size),
            "slippage"
        );
    }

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
    ) internal returns (uint256 tradeFee) {
        return abi.decode(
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
            ),
            (uint256)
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
        if (isWhitelisted && liquidator == owner()) revert InvalidAdmin();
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
    /// @param manager The new manager, or address(0) to leave management with the owner.
    function setAllowlistManager(address manager) external onlyAdmin {
        if (manager == owner()) revert InvalidAdmin();
        allowlistManager = manager;
        emit AllowlistManagerUpdated(manager);
    }

    function transferOwnership(address newOwner) public override {
        _checkOwner();
        if (newOwner != address(0) && newOwner != owner()) {
            if (whitelistedLiquidators[newOwner] || newOwner == allowlistManager) revert InvalidAdmin();
        }
        super.transferOwnership(newOwner);
    }

    function _requireHandoverReady() internal view override {
        if (allowlistManager == owner() || whitelistedLiquidators[owner()]) revert InvalidAdmin();
    }

    /// @notice Turns allowlist enforcement on or off for risk-increasing trader entries (`openPosition`
    ///         and non-exempt `deposit`; exits and margin management stay open).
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

    /// @notice Whether any market quoted in `quoteToken` (MarketRegistry.marketIdsForQuote, paused
    ///         ones included) has an open position, long or short.
    /// @dev Read by CollateralVault only in socializeLoss, when a liquidation shortfall would leave
    ///      the token's total below max(baseUnit / 1e4, min(baseUnit, 1e6)) raw units: open positions
    ///      with only that dust behind them make the token's book a wipe-out (CollateralVault.wipedOut). Ordinary debits never
    ///      read it.
    function hasOpenInterest(address quoteToken) public view returns (bool) {
        bytes32[] memory ids = IMarketRegistry(marketRegistry).marketIdsForQuote(quoteToken);
        for (uint256 i = 0; i < ids.length; i++) {
            if (totalLongOI[ids[i]] != 0 || totalShortOI[ids[i]] != 0) return true;
        }
        return false;
    }

    function _probeGas(uint256 g) internal view {
        if (gasleft() < g / 2) revert OracleProbeOutOfGas();
    }

    function _recognizedCustodyCH(address quoteToken) internal view returns (uint256) {
        ICollateralVault cv = ICollateralVault(vault);
        uint256 t = cv.totalOf(quoteToken);
        uint256 a = cv.accounted(quoteToken);
        return t < a ? t : a;
    }

    /// @notice Checkpoints funding on active markets with open interest for `quoteToken` when the vault
    ///         reopens from a wipe-out. Blocks reopening if recognized custody cannot cover all senior +
    ///         junior claims (balances + pots + surplus) or if open interest and an unfunded wipe-out
    ///         hole coexist; rolls empty pots into a fresh epoch and books idle zero-OI excess.
    /// @dev Markets with zero open interest (`totalLongOI == 0 && totalShortOI == 0`) do not have their
    ///      funding clock updated on reopen; their next funding update can count up to one hour
    ///      (`vAMM.MAX_FUNDING_ELAPSED`) of the wipe-out window, though no position pays for it.
    function pokeQuoteMarkets(address quoteToken) external {
        if (msg.sender != vault) revert InvalidVault();
        bytes32[] memory ids = IMarketRegistry(marketRegistry).marketIdsForQuote(quoteToken);
        uint256 claims = ICollateralVault(vault).totalBalances(quoteToken);
        bool anyOI;
        for (uint256 i = 0; i < ids.length; i++) {
            bytes32 id = ids[i];
            if (fundingPot[id] == 0) {
                _delegate(abi.encodeWithSignature("rollFundingEpoch(bytes32)", id));
            }
            claims += fundingPot[id] + fundingSurplus[id];
            if (totalLongOI[id] == 0 && totalShortOI[id] == 0) continue;
            anyOI = true;
            if (_wipeoutState[quoteToken].hole > 0) revert WipeoutHoleUnfunded();
            address vamm = IMarketRegistry(marketRegistry).getMarket(id).vamm;
            if (vamm == address(0)) continue;
            uint256 g = gasleft();
            try IVAMM(vamm).pokeFunding() {} catch {
                _probeGas(g);
            }
        }
        uint256 held = _recognizedCustodyCH(quoteToken);
        if (held < claims) revert WipeoutHoleUnfunded();
        if (!anyOI) {
            if (_wipeoutState[quoteToken].hole != 0) _wipeoutState[quoteToken].hole = 0;
            if (held > claims && ids.length != 0) {
                fundingSurplus[ids[0]] += held - claims;
            }
        }
    }

    /// @notice Books unowned recognized custody excess above all liabilities, pots, and surplus into
    ///         fundingSurplus once all open interest on `quoteToken` has closed after an early reopen.
    function reclaimVaultExcess(address quoteToken) external onlyAdmin nonReentrant returns (uint256 excess) {
        ICollateralVault cv = ICollateralVault(vault);
        if (cv.wipedOut(quoteToken) || hasOpenInterest(quoteToken)) revert WipeoutHoleUnfunded();
        if (_wipeoutState[quoteToken].hole != 0) _wipeoutState[quoteToken].hole = 0;
        bytes32[] memory ids = IMarketRegistry(marketRegistry).marketIdsForQuote(quoteToken);
        if (ids.length == 0) return 0;
        uint256 claims = cv.totalBalances(quoteToken);
        for (uint256 i = 0; i < ids.length; i++) {
            claims += fundingPot[ids[i]] + fundingSurplus[ids[i]];
        }
        uint256 held = _recognizedCustodyCH(quoteToken);
        if (held <= claims) return 0;
        excess = held - claims;
        fundingSurplus[ids[0]] += excess;
    }

    /// @notice Unfunded wipe-out hole remaining for `quoteToken`, in token units.
    function wipeoutHole(address quoteToken) external view returns (uint256) {
        int256 h = _wipeoutState[quoteToken].hole;
        return h > 0 ? uint256(h) : 0;
    }

    /// @notice Transfers up to `amount` of `quoteToken` from the caller into the vault while `wipedOut`
    ///         is active to cover both any recognized vault custody deficit and, while open interest
    ///         remains, any positive unfunded wipe-out `hole` (leaving a negative `hole` credit untouched)
    ///         so deposits can be reopened.
    function coverWipeoutHole(address, uint256) external nonReentrant returns (uint256 applied) {
        return abi.decode(_delegateTo(_liquidation, msg.data), (uint256));
    }

    /// @notice Pushes trade fees and liquidation penalty shares that stayed booked in the vault to
    ///         their fee router, which splits them.
    /// @dev Callable by anyone when no tokens are burned in transit; if transit burn occurs
    ///      (`vaultLoss > received`, e.g., on sender-surcharge / fee-burning quote tokens), only
    ///      `activeOwner()` may sweep (others revert `SweepBurnsRevenue()`). During an ownership
    ///      handover `activeOwner()` is zero, so nobody can sweep fees on such tokens until the
    ///      handover ends. Normally each ledger is pushed on its own, so one that fails (kept booked,
    ///      FeeSweepFailed) cannot hold back the other—except in the post-socialization `(1, 1)` dust
    ///      escape in `ClearingHouseFunding.sweepFees`, which withdraws both units together and
    ///      invokes both router callbacks directly so either callback reverting reverts both; also
    ///      reverts, keeping both booked, when nothing moved and a push failed (e.g. withdrawals of
    ///      the token paused). With a quote token that
    ///      takes a surcharge from the sender, the part of the booked amount the surcharge did not
    ///      leave room to send stays booked (_sendFee); the event carries what left the vault balance.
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

    /// @notice Active owner address, or address(0) while ownership handover is pending/cooling down.
    function activeOwner() external view returns (address) {
        return _handoverFrozen() ? address(0) : owner();
    }

    /// @notice Withdraws a fee booked on a fee router's vault balance to the router and runs its split.
    /// @dev Self-call only, so a failing withdrawal or split reverts both and the fee stays booked.
    ///      Runs in ClearingHouseFunding.pushFee.
    function pushFee(address, address, uint256, bool) external returns (uint256 burned) {
        if (msg.sender != address(this)) revert NotSelf();
        return abi.decode(_delegateTo(_funding, msg.data), (uint256));
    }

    /// @notice Eager fee push during trade/liquidation execution: aborts (`SweepBurnsRevenue`) and
    ///         leaves the fee booked on any single-hop transit burn (`burned != 0`). Self-call only.
    function pushFeeEager(address, address, uint256, bool) external returns (uint256 burned) {
        if (msg.sender != address(this)) revert NotSelf();
        return abi.decode(_delegateTo(_funding, msg.data), (uint256));
    }

}
