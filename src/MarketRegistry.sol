//SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IMarketRegistry} from "./Interfaces/IMarketRegistry.sol";
import {IVAMM} from "./Interfaces/IVAMM.sol";
import {IInsuranceFund} from "./Interfaces/IInsuranceFund.sol";
import {IFeeRouter} from "./Interfaces/IFeeRouter.sol";
import {IClearingHouse} from "./Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "./Interfaces/ICollateralVault.sol";
import {IOracle, IOracleHistory, IIndexSource, IIndexPublishListener, IIndexPublisher} from "./Interfaces/IOracle.sol";
import {Calculations} from "./Libraries/Calculations.sol";
import {AccessControlDefaultAdminRules} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import {AdminHandoverRules} from "./Libraries/AdminHandoverRules.sol";
import {AccessControlEnumerable} from "@openzeppelin/contracts/access/extensions/AccessControlEnumerable.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";


/// @dev The clearing house a vAMM or fee router is bound to (both expose it under this name).
interface IClearinghouseBound {
    function clearinghouse() external view returns (address);
}

interface IRegistryVaultHolder {
    function vault() external view returns (address);
}

/// @dev FeeRouter getters the registry reads when it pairs a router with a fund.
interface IFeeRouterSplits {
    function insuranceFund() external view returns (address);
    function tradeToFundBps() external view returns (uint16);
    function liqToFundBps() external view returns (uint16);
}

/// @dev CuOracle commit cadence.
interface ICuOracleCadence {
    function minTimeInterval() external view returns (uint256);
    function minCommitRevealDelay() external view returns (uint256);
    function handoverPriceBound() external view returns (uint256);
}

/// @title MarketRegistry
/// @notice Registers, updates, and pauses perpetual markets (vAMM + Oracle + params) keyed by marketId.
/// @dev Uses AccessControlDefaultAdminRules for role-separated permissions with a two-step, delayed
///      default admin transfer. While that transfer is pending or cooling down, all
///      `DEFAULT_ADMIN_ROLE`-gated powers are frozen (AdminHandoverRules), though the outgoing default
///      admin can still cancel a pending transfer or restart a nomination; the market, parameter and
///      pause guardian roles keep working, so markets can still be paused in an emergency. Events are
///      inherited from the interface.
contract MarketRegistry is IMarketRegistry, IIndexPublishListener, AdminHandoverRules, AccessControlEnumerable {
    /// @notice Maximum allowed deviation between a vAMM's initial mark price and its live index at listing (5%).
    uint256 public constant MAX_INITIAL_MARK_DEVIATION_BPS = 500;
    // marketId => Market data
    mapping(bytes32 MarketId => Market) public markets;
    /// @notice Whether a vAMM already backs a registered market (a vAMM serves exactly one market).
    mapping(address vamm => bool) public vammInUse;
    /// @notice Every registered market id, in registration order (markets are never removed).
    bytes32[] public marketIds;
    /// @notice The ClearingHouse proxy that trades this registry's markets. Set once (setClearingHouse);
    ///         every market's vAMM must be bound to it.
    address public override clearingHouse;
    /// @notice Registered markets per insurance fund. The fund reads it and keeps the ClearingHouse
    ///         authorized for payouts while it is non-zero (InsuranceFund.setAuthorized).
    mapping(address fund => uint256) public override fundMarketCount;
    /// @notice Registered markets per (insurance fund, fee router) pair. The fund reads it and keeps
    ///         the router authorized while the pair routes a fund share (InsuranceFund.setFeeRouter).
    mapping(address fund => mapping(address router => uint256)) public override fundRouterMarketCount;
    /// @notice Registered markets per fee router. The router reads it and refuses to change its
    ///         insurance fund while it is non-zero (FeeRouter.setInsuranceFund).
    mapping(address router => uint256) public override routerMarketCount;
    /// @notice Registered market ids per quote token, in registration order (a market's quote token
    ///         never changes). The clearing house's shortfall waterfall walks only these.
    mapping(address quoteToken => bytes32[]) private _quoteMarketIds;
    /// @dev The vAMMs of the registered markets whose index oracle reads each (publisher, asset)
    ///      (IIndexSource); onIndexPublish pokes them. At most MAX_INDEX_LISTENERS per pair.
    mapping(address publisher => mapping(bytes32 assetId => address[])) private _indexListeners;
    /// @dev Registered markets reading any asset of each publisher.
    mapping(address publisher => uint256) private _publisherMarketCount;
    /// @dev The (publisher, asset) each registered vAMM is listed under, and, when its index oracle is a
    ///      CuOracleAdapter with a staleness bound, the CuOracle and maxAge validated at listing.
    mapping(address vamm => IndexBinding) private _indexBindings;

    struct IndexBinding {
        address publisher;
        bytes32 assetId;
        address cuOracle;
        uint256 maxAge;
    }

    /// @notice Most markets that may read one (publisher, asset): bounds what one publish costs.
    uint256 public constant MAX_INDEX_LISTENERS = 8;
    /// @notice Gas each vAMM poke on a publish is given. A poke that fails (reverts or runs out of it) is
    ///         skipped; the vAMM then walks the missed update at its next accrual.
    uint256 public constant INDEX_POKE_GAS = 500_000;

    /// @notice A vAMM's poke on a publish failed; it accrues the missed stretch at its next accrual.
    event IndexPokeFailed(address indexed publisher, bytes32 indexed assetId, address indexed vamm);

    /// @notice Max trade fee in basis points that governance allows (3.00%).
    uint16 public constant MAX_FEE_BPS = 300; // 3.00% cap

    /// @notice Role allowed to add/unpause markets and change a market's index oracle (`setOracle`);
    ///         remains active during a `DEFAULT_ADMIN_ROLE` handover.
    bytes32 public constant MARKET_ADMIN_ROLE = keccak256("MARKET_ADMIN_ROLE");
    /// @notice Role allowed to update fee params; remains active during a `DEFAULT_ADMIN_ROLE` handover.
    bytes32 public constant PARAM_ADMIN_ROLE = keccak256("PARAM_ADMIN_ROLE");
    /// @notice Role allowed to pause markets quickly.
    bytes32 public constant PAUSE_GUARDIAN_ROLE = keccak256("PAUSE_GUARDIAN_ROLE");


    /// @dev Helper modifier: either MARKET_ADMIN or DEFAULT_ADMIN.
    modifier onlyAllowed() {
        require(
            hasRole(MARKET_ADMIN_ROLE, msg.sender) || _isActiveAdmin(msg.sender),
            "Not market admin"
        );
        _;
    }


    /// @notice Delay before a scheduled DEFAULT_ADMIN_ROLE transfer can be accepted.
    uint48 public constant INITIAL_DEFAULT_ADMIN_DELAY = 1 days;

    /// @notice Constructor grants DEFAULT_ADMIN to the deployer to bootstrap role assignments.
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
        return hasRole(MARKET_ADMIN_ROLE, account) || hasRole(PARAM_ADMIN_ROLE, account)
            || hasRole(PAUSE_GUARDIAN_ROLE, account);
    }

    function _hasEmergencyRoleHolder() internal view override returns (bool) {
        return getRoleMemberCount(PAUSE_GUARDIAN_ROLE) != 0 && getRoleMemberCount(MARKET_ADMIN_ROLE) != 0;
    }

    function _setRoleAdmin(bytes32 role, bytes32 adminRole) internal override(AccessControl, AccessControlDefaultAdminRules) {
        super._setRoleAdmin(role, adminRole);
    }


    /// @notice Names the ClearingHouse proxy that trades this registry's markets. Set once: the proxy
    ///         is upgraded in place, so the registry's markets never move to another ClearingHouse.
    /// @dev The ClearingHouse must already read this registry. addMarket reverts until this is set.
    function setClearingHouse(address clearingHouse_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(clearingHouse == address(0), "CH already set");
        require(clearingHouse_ != address(0), "CH addr(0)");
        require(IClearingHouse(clearingHouse_).marketRegistry() == address(this), "CH registry mismatch");
        address v = IRegistryVaultHolder(clearingHouse_).vault();
        require(v != address(0) && IClearinghouseBound(v).clearinghouse() == clearingHouse_, "Vault CH mismatch");
        clearingHouse = clearingHouse_;
        emit ClearingHouseSet(clearingHouse_);
    }

    /// @notice Register a new perpetual market with its vAMM, oracle, fee router, insurance fund and metadata.
    /// @dev The vAMM must already name this registry (vAMM.setRegistry), and its funding oracle is set to
    ///      `config.oracle` if it differs, so risk and funding read the same index from the start.
    ///      The vAMM must be bound to this registry's ClearingHouse: a vAMM takes trades only from the
    ///      ClearingHouse it was initialized with and cannot be rebound, so a market registered with
    ///      another one could never trade and its ID could not be reused.
    ///      The index oracle must be one funding can price exactly (_checkIndexOracle); the vAMM is
    ///      listed to be poked before each of its publishes (onIndexPublish).
    /// @param config Packed market configuration including routing and metadata.
    function addMarket(AddMarketConfig calldata config) external override onlyAllowed {
        // Uniqueness and basic sanity checks
        Market storage market = markets[config.marketId];
        _validateConfig(config, market);
        IndexBinding memory binding = _checkIndexOracle(config.oracle);
        IVAMM vamm = IVAMM(config.vamm);
        require(vamm.registry() == address(this), "vAMM registry mismatch");
        require(clearingHouse != address(0), "CH not set");
        require(vamm.clearinghouse() == clearingHouse, "vAMM CH mismatch");
        // L-3: probe funding-epoch views required by ClearingHouse._rollFundingEpoch plus IVAMM OI compatibility checks
        vamm.cumulativeLongPayPerUnitX18();
        vamm.cumulativeShortPayPerUnitX18();
        vamm.cumulativeLongReceivePerUnitX18();
        vamm.cumulativeShortReceivePerUnitX18();
        vamm.cumulativeLongSurplusPerUnitX18();
        vamm.cumulativeShortSurplusPerUnitX18();
        vamm.totalLongOI();
        vamm.totalShortOI();
        require(
            ICollateralVault(IRegistryVaultHolder(clearingHouse).vault()).getConfig(config.quoteToken).baseUnit > 0,
            "Quote not registered"
        );
        {
            uint256 indexPrice = IOracle(config.oracle).getPrice();
            require(indexPrice > 0, "Oracle price 0");
            uint256 markPrice = vamm.getMarkPrice();
            uint256 diff = markPrice > indexPrice ? markPrice - indexPrice : indexPrice - markPrice;
            require(
                diff <= Calculations.mulDiv(indexPrice, MAX_INITIAL_MARK_DEVIATION_BPS, 10_000),
                "Mark off index"
            );
        }
        _storeMarket(config, market);
        marketIds.push(config.marketId);
        _quoteMarketIds[config.quoteToken].push(config.marketId);
        _bindRouting(address(0), address(0), config.feeRouter, config.insuranceFund);
        if (vamm.oracle() != config.oracle) vamm.setOracle(config.oracle);
        _bindIndex(config.vamm, binding);
        emit MarketAdded(config.marketId, config.vamm);
    }

    function _validateConfig(AddMarketConfig calldata config, Market storage market)
        private
        view
    {
        require(config.marketId != bytes32(0), "Zero marketId");
        require(market.vamm == address(0), "Market Exists");
        require(config.vamm != address(0), "vAMM addr(0)");
        require(!vammInUse[config.vamm], "vAMM in use");
        require(config.oracle != address(0), "Oracle addr(0)");
        require(config.baseAsset != address(0), "Base addr(0)");
        require(config.quoteToken != address(0), "Quote addr(0)");
        require(config.baseAsset != config.quoteToken, "Base=Quote");
        require(config.baseUnit > 0, "Base unit 0");
        require(config.feeRouter != address(0), "FeeRouter addr(0)");
        require(config.insuranceFund != address(0), "IF addr(0)");
        require(IInsuranceFund(config.insuranceFund).quoteToken() == config.quoteToken, "IF quote mismatch");
        require(IFeeRouter(config.feeRouter).quoteToken() == config.quoteToken, "FeeRouter quote mismatch");
        // The router only takes hooks from its own clearing house, which must be the one trading the market
        require(
            IClearinghouseBound(config.feeRouter).clearinghouse() == IClearinghouseBound(config.vamm).clearinghouse(),
            "FeeRouter CH mismatch"
        );
        require(config.feeBps <= MAX_FEE_BPS, "Fee too high");
    }

    /// @dev Checks that the market's fund can actually be used by the pair being set, then moves the
    ///      market's dependency record from the old pair (none on addMarket) to the new one:
    ///      - the fund names this registry's ClearingHouse and authorizes it for payouts, so uncovered
    ///        losses can be drawn from its reserves (keeper incentives come solely from liquidated collateral);
    ///      - the router's own fund is the market's fund, so the fees a market pays build the same
    ///        reserve its losses are drawn from;
    ///      - while the router sends a share of fees to the fund, the fund accepts pushes from it.
    ///      The fund reads the records in its revocation setters, so neither permission can be
    ///      withdrawn while a market still depends on it.
    function _bindRouting(address oldFeeRouter, address oldInsuranceFund, address feeRouter, address insuranceFund)
        private
    {
        IInsuranceFund fund = IInsuranceFund(insuranceFund);
        require(fund.clearinghouse() == clearingHouse, "IF: CH record mismatch");
        require(fund.isAuthorized(clearingHouse), "IF: CH not authorized");
        require(IFeeRouterSplits(feeRouter).insuranceFund() == insuranceFund, "FeeRouter fund mismatch");
        if (IFeeRouterSplits(feeRouter).tradeToFundBps() > 0 || IFeeRouterSplits(feeRouter).liqToFundBps() > 0) {
            require(fund.isRouter(feeRouter), "IF: router not authorized");
        }

        if (oldInsuranceFund != address(0)) {
            fundMarketCount[oldInsuranceFund]--;
            fundRouterMarketCount[oldInsuranceFund][oldFeeRouter]--;
            routerMarketCount[oldFeeRouter]--;
        }
        fundMarketCount[insuranceFund]++;
        fundRouterMarketCount[insuranceFund][feeRouter]++;
        routerMarketCount[feeRouter]++;
    }

    /// @dev Refuses an index oracle funding cannot price exactly, and returns the (publisher, asset) it
    ///      reads. The oracle must list its price history (IOracleHistory) and name its publisher
    ///      (IIndexSource), and that publisher must name this registry (marketRegistry()): it then
    ///      calls onIndexPublish before every publish, so each vAMM accrues up to that moment at the
    ///      price being replaced, and it refuses to remove an asset a market reads, or to change its
    ///      registry while one does (isOracleAssetRead).
    ///      A CuOracleAdapter's freshness clock starts at the commit. CuOracle enforces per-publisher,
    ///      per-generation `minTimeInterval` commit spacing (and price-moving reveal spacing, with
    ///      same-price refreshes exempt) on the shared publisher slot—alongside a separate handover
    ///      anchor slot exempt from `minTimeInterval`—so for a single publisher refreshing
    ///      sequentially, its next commit can only be made once its current one is revealed
    ///      (`minCommitRevealDelay` after it) and `minTimeInterval` has passed, and is revealed
    ///      `minCommitRevealDelay` after that. An adapter with a staleness bound is therefore only
    ///      accepted when the uncontended single-publisher floor
    ///      max(minTimeInterval, minCommitRevealDelay) + minCommitRevealDelay <= maxAge; its CuOracle's
    ///      cadence setters keep that floor afterwards (minActiveMaxAge). Note that this on-chain floor
    ///      is not the worst case across handover lockouts, bounded-adapter eviction holds, or
    ///      multi-publisher dynamics and does not alone guarantee a timely refresh (operators must also
    ///      budget additional margin, e.g. via `SafeOiCaps.requireSafeOracleCadence`). Listing it also caps the
    ///      CuOracle's handoverPriceBound() at maxAge / 2, and an anchor publisher reveal in a handover
    ///      window must land within that bound of its commit, so 2 * minCommitRevealDelay must stay
    ///      below the bound as it will be once listed (the CuOracle's setters keep it there afterwards):
    ///      that reveal window is then longer than the delay.
    function _checkIndexOracle(address oracle) private view returns (IndexBinding memory binding) {
        (bool ok, bytes memory ret) = oracle.staticcall(abi.encodeCall(IIndexSource.indexSource, ()));
        require(ok && ret.length == 64, "Index oracle unsupported");
        (binding.publisher, binding.assetId) = abi.decode(ret, (address, bytes32));
        require(binding.publisher != address(0), "Index oracle unsupported");
        (ok, ret) = oracle.staticcall(abi.encodeCall(IOracleHistory.priceUpdateCount, ()));
        require(ok && ret.length == 32, "Index oracle unsupported");
        uint256 count = abi.decode(ret, (uint256));
        require(count != 0, "Index oracle unsupported");
        (ok, ret) = oracle.staticcall(abi.encodeCall(IOracleHistory.priceUpdateAt, (count - 1)));
        require(ok && ret.length == 96, "Index oracle unsupported");
        (ok, ret) = binding.publisher.staticcall(abi.encodeCall(IIndexPublisher.marketRegistry, ()));
        require(ok && ret.length == 32 && abi.decode(ret, (address)) == address(this), "Oracle registry mismatch");

        (address cuOracle, uint256 maxAge) = _cuOracleAdapter(oracle);
        if (maxAge == 0) return binding;
        // Recorded as validated: minActiveMaxAge reads these, never the adapter again
        (binding.cuOracle, binding.maxAge) = (cuOracle, maxAge);
        ICuOracleCadence cu = ICuOracleCadence(cuOracle);
        uint256 interval = cu.minTimeInterval();
        uint256 delay = cu.minCommitRevealDelay();
        require((interval > delay ? interval : delay) + delay <= maxAge, "Oracle cadence exceeds maxAge");
        uint256 bound = cu.handoverPriceBound();
        if (maxAge / 2 < bound) bound = maxAge / 2;
        require(2 * delay < bound, "Oracle reveal window too short");
    }

    /// @dev Lists `vamm` under the (publisher, asset) its index oracle reads, after removing it from
    ///      the one it was listed under (none on addMarket).
    function _bindIndex(address vamm, IndexBinding memory binding) private {
        IndexBinding memory old = _indexBindings[vamm];
        if (old.publisher != address(0)) {
            address[] storage list = _indexListeners[old.publisher][old.assetId];
            uint256 n = list.length;
            for (uint256 i = 0; i < n; i++) {
                if (list[i] == vamm) {
                    list[i] = list[n - 1];
                    list.pop();
                    break;
                }
            }
            _publisherMarketCount[old.publisher]--;
        }
        address[] storage listeners = _indexListeners[binding.publisher][binding.assetId];
        require(listeners.length < MAX_INDEX_LISTENERS, "Too many markets on index");
        listeners.push(vamm);
        _publisherMarketCount[binding.publisher]++;
        _indexBindings[vamm] = binding;
    }

    /// @inheritdoc IIndexPublishListener
    /// @dev Pokes every vAMM listed under (msg.sender, `assetId`) with INDEX_POKE_GAS each, so each
    ///      accrues funding up to now at the current index before the publisher makes the new one
    ///      visible (a vAMM whose quote-oracle read budget is exhausted defers accrual and emits
    ///      `FundingPublishDeferred` so the next settlement catches up within its time/update caps).
    ///      Any caller is only answered for its own publishes, and a caller that is not a
    ///      publisher of a listed market has no vAMM to poke. A failing poke (a revert, or a vAMM
    ///      using more than its gas) is skipped, its return data is never copied, and the list is
    ///      bounded, so no vAMM can block a publish or make it run out of gas. The publisher must
    ///      forward enough gas for every poke: a publish cannot skip them through its gas limit.
    function onIndexPublish(bytes32 assetId) external override {
        address[] storage list = _indexListeners[msg.sender][assetId];
        uint256 n = list.length;
        bytes4 selector = IVAMM.onIndexPublish.selector;
        uint256 pokeGas = INDEX_POKE_GAS;
        for (uint256 i = 0; i < n; i++) {
            address vamm = list[i];
            // The call forwards at most 63/64 of what is left after its own cost
            require(gasleft() >= pokeGas + pokeGas / 63 + 10_000, "Index poke gas");
            bool ok;
            assembly ("memory-safe") {
                let ptr := mload(0x40)
                mstore(ptr, selector)
                ok := call(pokeGas, vamm, 0, ptr, 4, 0, 0)
            }
            if (!ok) emit IndexPokeFailed(msg.sender, assetId, vamm);
        }
    }

    /// @notice The vAMMs poked when `publisher` publishes `assetId`.
    function indexListeners(address publisher, bytes32 assetId) external view returns (address[] memory) {
        return _indexListeners[publisher][assetId];
    }

    /// @inheritdoc IMarketRegistry
    function isOracleAssetRead(address source, bytes32 assetId) external view override returns (bool) {
        if (assetId == bytes32(0)) return _publisherMarketCount[source] != 0;
        return _indexListeners[source][assetId].length != 0;
    }

    /// @dev The CuOracle and maxAge of `oracle` when it is a CuOracleAdapter, else (0, 0).
    function _cuOracleAdapter(address oracle) private view returns (address cuOracle, uint256 maxAge) {
        (bool ok, bytes memory ret) = oracle.staticcall(abi.encodeWithSignature("cuOracle()"));
        if (!ok || ret.length != 32) return (address(0), 0);
        cuOracle = abi.decode(ret, (address));
        (ok, ret) = oracle.staticcall(abi.encodeWithSignature("maxAge()"));
        if (!ok || ret.length != 32) return (address(0), 0);
        maxAge = abi.decode(ret, (uint256));
    }

    /// @inheritdoc IMarketRegistry
    /// @dev Reads the CuOracle and maxAge recorded when each market's adapter was validated
    ///      (_checkIndexOracle), so an adapter that later reports another maxAge or CuOracle cannot move
    ///      the result past what the cadence and reveal-window checks were made against.
    function minActiveMaxAge(address cuOracle) external view override returns (uint256 smallest) {
        uint256 n = marketIds.length;
        for (uint256 i = 0; i < n; i++) {
            IndexBinding storage b = _indexBindings[markets[marketIds[i]].vamm];
            uint256 maxAge = b.maxAge;
            if (b.cuOracle == cuOracle && maxAge != 0 && (smallest == 0 || maxAge < smallest)) smallest = maxAge;
        }
    }

    /// @notice Number of registered markets.
    function marketCount() external view returns (uint256) {
        return marketIds.length;
    }

    /// @inheritdoc IMarketRegistry
    function marketIdsForQuote(address quoteToken) external view override returns (bytes32[] memory) {
        return _quoteMarketIds[quoteToken];
    }

    function _storeMarket(
        AddMarketConfig calldata config,
        Market storage market
    ) private {
        market.vamm = config.vamm;
        vammInUse[config.vamm] = true;
        market.feeBps = config.feeBps;
        market.paused = false;          // markets start unpaused
        market.oracle = config.oracle;
        market.feeRouter = config.feeRouter;
        market.insuranceFund = config.insuranceFund;
        market.baseAsset = config.baseAsset;
        market.quoteToken = config.quoteToken;
        market.baseUnit = config.baseUnit;
    }

    /// @notice Update fee params and routing for an existing market.
    /// @dev The router and the fund move together: the router's fund must be `insuranceFund`. To rotate
    ///      a live market's fee destination, deploy a new fund and a new router that names it, wire
    ///      them (fund.setAuthorized / fund.setFeeRouter), then switch the pair here in one call. Keep
    ///      the old router authorized in the old fund until ClearingHouse.sweepFees has drained the
    ///      fees still booked for it.
    function setMarketParams(
        bytes32 marketId,
        uint16 feeBps,
        address feeRouter,
        address insuranceFund
    ) external override {
        Market storage market = markets[marketId];
        require(market.vamm != address(0), "No such market");
        address oldFeeRouter = market.feeRouter;
        address oldInsuranceFund = market.insuranceFund;
        if (feeRouter != oldFeeRouter || insuranceFund != oldInsuranceFund) {
            _checkRole(DEFAULT_ADMIN_ROLE);
        } else {
            _checkRole(PARAM_ADMIN_ROLE);
        }
        require(feeBps <= MAX_FEE_BPS, "Fee too high");
        require(feeRouter != address(0), "FeeRouter addr(0)");
        require(insuranceFund != address(0), "IF addr(0)");
        // The fund pays out in its own token, so it must hold the market's quote token
        require(IInsuranceFund(insuranceFund).quoteToken() == market.quoteToken, "IF quote mismatch");
        // The router splits and withdraws only its own token, so it must route the market's quote token
        require(IFeeRouter(feeRouter).quoteToken() == market.quoteToken, "FeeRouter quote mismatch");
        // The router only takes hooks from its own clearing house, which must be the one trading the
        // market: fees pushed to any other router fail and stay pending in the vault
        require(
            IClearinghouseBound(feeRouter).clearinghouse() == IClearinghouseBound(market.vamm).clearinghouse(),
            "FeeRouter CH mismatch"
        );

        market.feeBps = feeBps;
        market.feeRouter = feeRouter;
        market.insuranceFund = insuranceFund;
        _bindRouting(oldFeeRouter, oldInsuranceFund, feeRouter, insuranceFund);
        emit MarketParamsUpdated(marketId, feeBps, feeRouter, insuranceFund);
    }

    /// @notice Update the oracle address for an existing market.
    /// @dev Only callable by MARKET_ADMIN or DEFAULT_ADMIN. Use when migrating to upgraded oracle.
    /// Moves both the risk oracle and the vAMM's funding oracle (funding accrued so far is flushed at
    /// the old index). Reverts unless the new oracle already reports a non-zero price.
    /// WARNING: The new oracle price takes effect immediately for all risk calculations
    /// (margin checks, liquidation eligibility). Positions healthy under the old oracle
    /// may become instantly liquidatable if the new oracle returns a different price.
    /// The new oracle must be one funding can price exactly, and a CuOracleAdapter with a staleness
    /// bound must leave room for the CuOracle's commit cadence (see _checkIndexOracle).
    /// Consider pausing the market before switching oracles to give users time to adjust.
    /// Note: setOracle does not compare the new oracle's price against the current mark price or the
    /// old index price, so an adapter for the wrong asset or decimal scale is not caught on-chain;
    /// operators must pause the market and verify asset/scale/price parity before calling.
    /// @param marketId The ID of the market to update.
    /// @param newOracle The new oracle contract address.
    function setOracle(bytes32 marketId, address newOracle) external onlyAllowed {
        Market storage market = markets[marketId];
        require(market.vamm != address(0), "No such market");
        require(newOracle != address(0), "Oracle addr(0)");
        IndexBinding memory binding = _checkIndexOracle(newOracle);

        address oldOracle = market.oracle;
        market.oracle = newOracle;
        IVAMM(market.vamm).setOracle(newOracle);
        _bindIndex(market.vamm, binding);
        emit OracleUpdated(marketId, oldOracle, newOracle);
    }

    /// @notice Pause or unpause a market and its vAMM swaps.
    /// @dev Pausing requires PAUSE_GUARDIAN or DEFAULT_ADMIN. Unpausing requires MARKET_ADMIN or DEFAULT_ADMIN.
    /// Also freezes/unfreezes funding on the vAMM: flushes on pause, resets timestamp on unpause.
    function pauseMarket(bytes32 marketId, bool paused) external override {
        Market storage market = markets[marketId];
        require(market.vamm != address(0), "No such market");
        if (paused) {
            require(
                hasRole(PAUSE_GUARDIAN_ROLE, msg.sender) || _isActiveAdmin(msg.sender),
                "No pause role"
            );
        } else {
            require(
                hasRole(MARKET_ADMIN_ROLE, msg.sender) || _isActiveAdmin(msg.sender),
                "No unpause role"
            );
        }
        market.paused = paused;
        IVAMM(market.vamm).pauseSwaps(paused);
        emit MarketPaused(marketId, paused);
    }


    /// @notice Return the stored Market struct for a given marketId.
    function getMarket(bytes32 marketId) external view override returns (Market memory) {
        return markets[marketId];
    }

    /// @notice Convenience getter for paused status
    function isPaused(bytes32 marketId) external view returns (bool) {
        return markets[marketId].paused;
    }

    /// @notice Whether a market is generally active for trading (excludes paused).
    function isActive(bytes32 marketId) external view override returns (bool) {
        Market memory market = markets[marketId];
        if (market.vamm == address(0) || market.oracle == address(0)) {
            return false;
        }
        return !market.paused;
    }

    // ===== Helpers (not in interface) =====
    /// @notice Returns true if a marketId has been registered.
    function exists(bytes32 marketId) external view returns (bool) {
        return markets[marketId].vamm != address(0);
    }
}
