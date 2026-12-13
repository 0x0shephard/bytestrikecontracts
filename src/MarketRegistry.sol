//SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IMarketRegistry} from "./Interfaces/IMarketRegistry.sol";
import {IVAMM} from "./Interfaces/IVAMM.sol";
import {IInsuranceFund} from "./Interfaces/IInsuranceFund.sol";
import {IFeeRouter} from "./Interfaces/IFeeRouter.sol";
import {IClearingHouse} from "./Interfaces/IClearingHouse.sol";
import {AccessControlDefaultAdminRules} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import {AccessControlEnumerable} from "@openzeppelin/contracts/access/extensions/AccessControlEnumerable.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";


/// @dev The clearing house a vAMM or fee router is bound to (both expose it under this name).
interface IClearinghouseBound {
    function clearinghouse() external view returns (address);
}

/// @dev FeeRouter getters the registry reads when it pairs a router with a fund.
interface IFeeRouterSplits {
    function insuranceFund() external view returns (address);
    function tradeToFundBps() external view returns (uint16);
    function liqToFundBps() external view returns (uint16);
}

/// @dev CuOracle commit cadence, and the registry it reads its freshness limit from.
interface ICuOracleCadence {
    function marketRegistry() external view returns (address);
    function minTimeInterval() external view returns (uint256);
    function minCommitRevealDelay() external view returns (uint256);
}

/// @title MarketRegistry
/// @notice Registers, updates, and pauses perpetual markets (vAMM + Oracle + params) keyed by marketId.
/// @dev Uses AccessControlDefaultAdminRules for role-separated permissions with a two-step, delayed
///      default admin transfer. Events are inherited from the interface.
contract MarketRegistry is IMarketRegistry, AccessControlDefaultAdminRules, AccessControlEnumerable {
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

    /// @notice Max trade fee in basis points that governance allows (3.00%).
    uint16 public constant MAX_FEE_BPS = 300; // 3.00% cap

    /// @notice Role allowed to add/unpause markets.
    bytes32 public constant MARKET_ADMIN_ROLE = keccak256("MARKET_ADMIN_ROLE");
    /// @notice Role allowed to update fee params.
    bytes32 public constant PARAM_ADMIN_ROLE = keccak256("PARAM_ADMIN_ROLE");
    /// @notice Role allowed to pause markets quickly.
    bytes32 public constant PAUSE_GUARDIAN_ROLE = keccak256("PAUSE_GUARDIAN_ROLE");


    /// @dev Helper modifier: either MARKET_ADMIN or DEFAULT_ADMIN.
    modifier onlyAllowed() {
        require(
            hasRole(MARKET_ADMIN_ROLE, msg.sender) || hasRole(DEFAULT_ADMIN_ROLE, msg.sender),
            "Not market admin"
        );
        _;
    }


    /// @notice Delay before a scheduled DEFAULT_ADMIN_ROLE transfer can be accepted.
    uint48 public constant INITIAL_DEFAULT_ADMIN_DELAY = 1 days;

    /// @notice Constructor grants DEFAULT_ADMIN to the deployer to bootstrap role assignments.
    /// @dev DEFAULT_ADMIN_ROLE has a single holder and moves only in two steps
    ///      (beginDefaultAdminTransfer, then acceptDefaultAdminTransfer by the new admin after the
    ///      delay); renouncing it goes through the same delayed two steps.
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
        override(AccessControl, AccessControlDefaultAdminRules, IAccessControl)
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
        clearingHouse = clearingHouse_;
        emit ClearingHouseSet(clearingHouse_);
    }

    /// @notice Register a new perpetual market with its vAMM, oracle, fee router, insurance fund and metadata.
    /// @dev The vAMM must already name this registry (vAMM.setRegistry), and its funding oracle is set to
    ///      `config.oracle` if it differs, so risk and funding read the same index from the start.
    ///      The vAMM must be bound to this registry's ClearingHouse: a vAMM takes trades only from the
    ///      ClearingHouse it was initialized with and cannot be rebound, so a market registered with
    ///      another one could never trade and its ID could not be reused.
    /// @param config Packed market configuration including routing and metadata.
    function addMarket(AddMarketConfig calldata config) external override onlyAllowed {
        // Uniqueness and basic sanity checks
        Market storage market = markets[config.marketId];
        _validateConfig(config, market);
        _checkOracleCadence(config.oracle);
        _storeMarket(config, market);
        marketIds.push(config.marketId);
        _quoteMarketIds[config.quoteToken].push(config.marketId);
        IVAMM vamm = IVAMM(config.vamm);
        require(vamm.registry() == address(this), "vAMM registry mismatch");
        require(clearingHouse != address(0), "CH not set");
        require(vamm.clearinghouse() == clearingHouse, "vAMM CH mismatch");
        _bindRouting(address(0), address(0), config.feeRouter, config.insuranceFund);
        if (vamm.oracle() != config.oracle) vamm.setOracle(config.oracle);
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
    ///        losses and keeper incentives can be drawn from its reserves;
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

    /// @dev A CuOracleAdapter's freshness clock starts at the commit. A CuOracle holds one pending
    ///      commitment per asset, so the next commit can only be made once the current one is
    ///      revealed (minCommitRevealDelay after it) and minTimeInterval has passed, and is revealed
    ///      minCommitRevealDelay after that. An adapter with a staleness bound is therefore only
    ///      accepted when max(minTimeInterval, minCommitRevealDelay) + minCommitRevealDelay <= maxAge,
    ///      so the earliest next reveal can land before the current price goes stale, and when its
    ///      CuOracle reads this registry, so the oracle's cadence setters keep that bound afterwards
    ///      (minActiveMaxAge). Oracles that are not CuOracleAdapters, and adapters with maxAge 0, are
    ///      not bounded.
    function _checkOracleCadence(address oracle) private view {
        (address cuOracle, uint256 maxAge) = _cuOracleAdapter(oracle);
        if (maxAge == 0) {
            _requireSourceNamesThis(oracle);
            return;
        }
        ICuOracleCadence cu = ICuOracleCadence(cuOracle);
        require(cu.marketRegistry() == address(this), "CuOracle registry mismatch");
        uint256 interval = cu.minTimeInterval();
        uint256 delay = cu.minCommitRevealDelay();
        require((interval > delay ? interval : delay) + delay <= maxAge, "Oracle cadence exceeds maxAge");
    }

    /// @dev An adapter that reads a CuOracle or MultiAssetOracle is only listed when that oracle names
    ///      this registry, whatever the adapter's staleness bound: the oracle refuses to remove an asset
    ///      a market reads (and to swap its registry while one does) only on the answer of the registry
    ///      it names (isOracleAssetRead). A source that does not expose marketRegistry() is not one of
    ///      those oracles and is not checked.
    function _requireSourceNamesThis(address oracle) private view {
        (address source,) = _adapterAsset(oracle);
        if (source == address(0)) return;
        (bool ok, bytes memory ret) = source.staticcall(abi.encodeWithSignature("marketRegistry()"));
        if (!ok || ret.length != 32) return;
        require(abi.decode(ret, (address)) == address(this), "Oracle registry mismatch");
    }

    /// @inheritdoc IMarketRegistry
    function isOracleAssetRead(address source, bytes32 assetId) external view override returns (bool) {
        uint256 n = marketIds.length;
        for (uint256 i = 0; i < n; i++) {
            (address src, bytes32 id) = _adapterAsset(markets[marketIds[i]].oracle);
            if (src != address(0) && src == source && (assetId == bytes32(0) || id == assetId)) return true;
        }
        return false;
    }

    /// @dev The oracle contract and asset an adapter reads (CuOracleAdapter.cuOracle or
    ///      MultiAssetOracleAdapter.oracle, and assetId), else (0, 0).
    function _adapterAsset(address oracle) private view returns (address source, bytes32 id) {
        (bool ok, bytes memory ret) = oracle.staticcall(abi.encodeWithSignature("cuOracle()"));
        if (!ok || ret.length != 32) {
            (ok, ret) = oracle.staticcall(abi.encodeWithSignature("oracle()"));
            if (!ok || ret.length != 32) return (address(0), bytes32(0));
        }
        source = abi.decode(ret, (address));
        (ok, ret) = oracle.staticcall(abi.encodeWithSignature("assetId()"));
        if (!ok || ret.length != 32) return (address(0), bytes32(0));
        id = abi.decode(ret, (bytes32));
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
    function minActiveMaxAge(address cuOracle) external view override returns (uint256 smallest) {
        uint256 n = marketIds.length;
        for (uint256 i = 0; i < n; i++) {
            (address cu, uint256 maxAge) = _cuOracleAdapter(markets[marketIds[i]].oracle);
            if (cu == cuOracle && maxAge != 0 && (smallest == 0 || maxAge < smallest)) smallest = maxAge;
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
    ) external override onlyRole(PARAM_ADMIN_ROLE) {
        Market storage market = markets[marketId];
        require(market.vamm != address(0), "No such market");
        address oldFeeRouter = market.feeRouter;
        address oldInsuranceFund = market.insuranceFund;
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
    /// A CuOracleAdapter with a staleness bound must leave room for the CuOracle's commit cadence
    /// (see _checkOracleCadence).
    /// Consider pausing the market before switching oracles to give users time to adjust.
    /// @param marketId The ID of the market to update.
    /// @param newOracle The new oracle contract address.
    function setOracle(bytes32 marketId, address newOracle) external onlyAllowed {
        Market storage market = markets[marketId];
        require(market.vamm != address(0), "No such market");
        require(newOracle != address(0), "Oracle addr(0)");
        _checkOracleCadence(newOracle);
        
        address oldOracle = market.oracle;
        market.oracle = newOracle;
        IVAMM(market.vamm).setOracle(newOracle);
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
                hasRole(PAUSE_GUARDIAN_ROLE, msg.sender) || hasRole(DEFAULT_ADMIN_ROLE, msg.sender),
                "No pause role"
            );
        } else {
            require(
                hasRole(MARKET_ADMIN_ROLE, msg.sender) || hasRole(DEFAULT_ADMIN_ROLE, msg.sender),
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
