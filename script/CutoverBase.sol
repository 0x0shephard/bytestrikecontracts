// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";

interface ICutoverRegistryList {
    function marketCount() external view returns (uint256);
    function marketIds(uint256 index) external view returns (bytes32);
}

interface ICutoverOwnable {
    function owner() external view returns (address);
}

interface ICutoverPendingOwner {
    function pendingOwner() external view returns (address);
}

interface ICutoverVammOracle {
    function oracle() external view returns (address);
}

/// @dev MultiAssetOracleAdapter names its MultiAssetOracle as `oracle()`
interface ICutoverMultiAssetAdapter {
    function oracle() external view returns (address);
}

/// @dev CuOracleAdapter names its CuOracle as `cuOracle()`
interface ICutoverCuOracleAdapter {
    function cuOracle() external view returns (address);
}

/// @dev Answered only by a CuOracle: it keeps a publisher roster besides its owner
interface ICutoverCuOracleProbe {
    function allowedRoles(address account) external view returns (bool);
}

interface ICutoverFundGrants {
    function isAuthorized(address caller) external view returns (bool);
    function authorizedCount() external view returns (uint256);
    function authorizedAt(uint256 index) external view returns (address);
    function setAuthorized(address caller, bool allowed) external;
}

interface ICutoverLiquidators {
    function whitelistedLiquidators(address liquidator) external view returns (bool);
    function whitelistedLiquidatorCount() external view returns (uint256);
    function whitelistedLiquidatorAt(uint256 index) external view returns (address);
    function setWhitelistedLiquidator(address liquidator, bool allowed) external;
    function allowlistManager() external view returns (address);
    function allowlistEnforced() external view returns (bool);
    function setAllowlistManager(address manager) external;
}

interface ICutoverRouterTreasury {
    function treasuryAdmin() external view returns (address);
    function setTreasuryAdmin(address treasuryAdmin) external;
}

interface ICutoverPublishers {
    function allowedRoles(address account) external view returns (bool);
    function revokeRole(address account) external;
    function publisherCount() external view returns (uint256);
}

interface ICutoverRoles {
    function hasRole(bytes32 role, address account) external view returns (bool);
    function revokeRole(bytes32 role, address account) external;
    function getRoleMemberCount(bytes32 role) external view returns (uint256);
    function getRoleMember(bytes32 role, uint256 index) external view returns (address);
}

interface ICutoverClearingHouseBindings {
    function vault() external view returns (address);
    function marketRegistry() external view returns (address);
}

interface ICutoverVaultBindings {
    function clearinghouse() external view returns (address);
    function oracle() external view returns (address);
}

interface ICutoverRouterBindings {
    function insuranceFund() external view returns (address);
    function clearinghouse() external view returns (address);
}

interface ICutoverFundBindings {
    function clearinghouse() external view returns (address);
}

/// @dev HandoverOwnable (FeeRouter, CuOracle, MultiAssetOracle, UpdatableETHOracle): the owner's levers
///      freeze while a transfer is pending; the transfer can be cancelled at once, and levers then stay
///      frozen for a week (HANDOVER_CANCEL_DELAY) from the cancellation
interface ICutoverHandover {
    function handoverStartedAt() external view returns (uint256);
    function handoverCooldownUntil() external view returns (uint256);
    function HANDOVER_CANCEL_DELAY() external view returns (uint256);
    function handoverNonce() external view returns (uint96);
}

/// @dev AdminHandoverRules (MarketRegistry, CollateralVault)
interface ICutoverAdminHandover {
    function pendingDefaultAdmin() external view returns (address newAdmin, uint48 schedule);
    function defaultAdminDelay() external view returns (uint48);
    function pendingDefaultAdminDelay() external view returns (uint48 newDelay, uint48 schedule);
    function adminHandoverCooldownUntil() external view returns (uint256);
}

/// @dev The index oracle extension the registry requires: the publisher it binds the market to
interface ICutoverIndexSource {
    function indexSource() external view returns (address publisher, bytes32 assetId);
}

/// @dev The vAMMs the registry pokes when `publisher` publishes `assetId`
interface ICutoverIndexListeners {
    function indexListeners(address publisher, bytes32 assetId) external view returns (address[] memory);
}

/// @dev ClearingHouse implementation modules (immutables of its code)
interface ICutoverClearingHouseModules {
    function modules() external view returns (address logic, address funding, address liquidation);
}

interface ICutoverLogicModules {
    function viewsModule() external view returns (address);
}

/// @dev The settings the retiring key could otherwise have moved during the window
interface ICutoverRouterSplits {
    function tradeToFundBps() external view returns (uint16);
    function liqToFundBps() external view returns (uint16);
}

interface ICutoverCuOracleParams {
    function maxPriceMoveBps() external view returns (uint256);
    function minTimeInterval() external view returns (uint256);
    function minCommitRevealDelay() external view returns (uint256);
    function maxCommitAge() external view returns (uint256);
    function maxHandoverDriftBps() external view returns (uint256);
}

/// @dev MultiAssetOracle / UpdatableETHOracle: a publisher whose rights survive a handover
interface ICutoverIndexPublisher {
    function publisher() external view returns (address);
    function setPublisher(address publisher) external;
}

/// @dev A market's index oracle (or adapter)
interface ICutoverIndexPrice {
    function getPrice() external view returns (uint256);
}

interface ICutoverOracleRegistry {
    function marketRegistry() external view returns (address);
}

interface ICutoverVammBindings {
    function registry() external view returns (address);
    function clearinghouse() external view returns (address);
}

// ------------------------------------------------------------------------------------------
// Settings recorded in the cutover snapshot (CutoverBase.stateSnapshot)
// ------------------------------------------------------------------------------------------

interface ISnapClearingHouse {
    function vault() external view returns (address);
    function marketRegistry() external view returns (address);
    function allowlistManager() external view returns (address);
    function allowlistEnforced() external view returns (bool);
    function whitelistedLiquidatorCount() external view returns (uint256);
    function whitelistedLiquidatorAt(uint256 index) external view returns (address);
    function marketRiskParams(bytes32 marketId)
        external
        view
        returns (uint256, uint256, uint256, uint256, uint256, uint256);
    function openInterestCaps(bytes32 marketId) external view returns (uint128, uint128);
    function holdingFees(bytes32 marketId) external view returns (uint256 rateBpsPerYear, uint256, uint256);
    function liquidationPriceBandBps(bytes32 marketId) external view returns (uint256);
}

interface ISnapVamm {
    function clearinghouse() external view returns (address);
    function registry() external view returns (address);
    function oracle() external view returns (address);
    function quoteToken() external view returns (address);
    function feeBps() external view returns (uint16);
    function frMaxBpsPerHour() external view returns (uint256);
    function kFundingX18() external view returns (uint256);
    function minReserveBase() external view returns (uint256);
    function minReserveQuote() external view returns (uint256);
    function getLiquidity() external view returns (uint128);
    function lastResetTimestamp() external view returns (uint64);
}

interface ISnapRouter {
    function clearinghouse() external view returns (address);
    function insuranceFund() external view returns (address);
    function treasuryAdmin() external view returns (address);
    function tradeToFundBps() external view returns (uint16);
    function liqToFundBps() external view returns (uint16);
}

interface ISnapFund {
    function clearinghouse() external view returns (address);
    function quoteToken() external view returns (address);
    function isRouter(address router) external view returns (bool);
    function authorizedCount() external view returns (uint256);
    function authorizedAt(uint256 index) external view returns (address);
}

interface ISnapCuOracle {
    function maxPriceMoveBps() external view returns (uint256);
    function minTimeInterval() external view returns (uint256);
    function minCommitRevealDelay() external view returns (uint256);
    function maxCommitAge() external view returns (uint256);
    function publisherCount() external view returns (uint256);
    function allowedRoles(address account) external view returns (bool);
    function supportedAssets(bytes32 assetId) external view returns (bool);
    function anchorPublisher() external view returns (address);
    function pendingAnchorPublisher() external view returns (address);
    function maxHandoverDriftBps() external view returns (uint256);
}

interface ISnapAssetOracle {
    function registeredAssets(bytes32 assetId) external view returns (bool);
}

interface ISnapVault {
    function oracle() external view returns (address);
    function clearinghouse() external view returns (address);
    function registeredTokens(uint256 index) external view returns (address);
    function getConfig(address token) external view returns (ISnapVault.CollateralConfig memory);

    struct CollateralConfig {
        address token;
        uint256 baseUnit;
        uint16 haircutBps;
        uint16 liqIncentiveBps;
        uint256 cap;
        uint256 accountCap;
        bool enabled;
        bool depositPaused;
        bool withdrawPaused;
        string oracleSymbol;
    }
}

interface ISnapCollateralOracle {
    function priceFeeds(string calldata symbol) external view returns (address);
    function baseUnits(string calldata symbol) external view returns (uint256);
    function priceStalePeriods(string calldata symbol) external view returns (uint256);
    function sequencerUptimeFeed() external view returns (address);
}

/// @notice Shared configuration and discovery for MultisigKeyCutover, AcceptMultisigOwnership and
///         VerifyProtocolKeyState.
/// @dev Everything a market depends on is read from the registry itself, never from a hand-written
///      list: the market ids come from MarketRegistry.marketIds (so a market cannot be left out),
///      and for each market its vAMM, its fee router, its insurance fund and the owned contracts
///      controlling its index (for the registry's oracle and the vAMM's funding oracle: every owned
///      contract in the adapter chain, and the publisher the registry binds the market to, see
///      indexControllers). The env FEE_ROUTER, INSURANCE_FUND, CU_ORACLE, and any optional retired or
///      standby EXTRA_FEE_ROUTERS and EXTRA_INSURANCE_FUNDS are added to the same sets, so the three
///      scripts hand over, accept and check one identical set.
///      Each script reads the environment once into a Config (loadConfig) and runs from it
///      (execute), so tests can run the scripts' whole logic from an explicit Config.
abstract contract CutoverBase is Script {
    /// @notice Everything the three scripts read from the environment.
    struct Config {
        // Keys
        address oldAdmin;
        address mainAdmin;
        address oracleAdmin;
        /// @dev Every CuOracle's anchor publisher (ORACLE_ANCHOR_PUBLISHER, required, see anchorPublisherOf).
        ///      Named on its own, not taken from the transfer target, and it must have accepted the role
        ///      before the cutover starts any transfer.
        address anchorPublisher;
        address riskParamAdmin;
        address pauseGuardian;
        address treasury;
        address oraclePublisher;
        address oldOraclePublisher;
        address[] oldOraclePublishers;
        address oldLiquidator;
        /// @dev Every other liquidator the retiring key ever whitelisted (from the ClearingHouse's
        ///      LiquidatorWhitelistUpdated events). The ClearingHouse roster only lists liquidators whitelisted
        ///      after the upgrade that added it, so these are checked one by one by mapping.
        address[] oldLiquidators;
        /// @dev The only liquidator left whitelisted; every other one is removed
        address newLiquidator;
        /// @dev The ClearingHouse allowlist manager after the cutover (zero: the owner alone)
        address allowlistManager;
        // Contracts
        address clearingHouse;
        address vault;
        address registry;
        address feeRouter;
        address insuranceFund;
        /// @dev Optional retired/standby FeeRouter addresses bound to CLEARING_HOUSE (EXTRA_FEE_ROUTERS)
        address[] extraFeeRouters;
        /// @dev Optional retired/standby InsuranceFund addresses bound to CLEARING_HOUSE (EXTRA_INSURANCE_FUNDS)
        address[] extraInsuranceFunds;
        address cuOracle;
        address collateralOracle;
        // Options
        bool transferCollateralOracle;
        bool acceptMain;
        bool acceptOracles;
        bytes32[] listedMarketIds;
        address[] ownerlessOracles;
        /// @dev The router and CuOracle settings the multisigs expect to accept (EXPECT_PARAMS)
        ExpectedParams expected;
        /// @dev Where MultisigKeyCutover writes, and the later scripts read, the snapshot
        ///      (CUTOVER_SNAPSHOT, default deployments/cutover-snapshot-<chainid>.json)
        string snapshotPath;
        /// @dev The state MultisigKeyCutover recorded when it started the handovers. Required by
        ///      AcceptMultisigOwnership and VerifyProtocolKeyState, which fail on any difference.
        Snapshot snapshot;
        /// @dev Path for separate handover-instance pins (nonces & admin schedules), written by
        ///      MultisigKeyCutover.recordHandoverPins and required by AcceptMultisigOwnership.run().
        string handoverPinsPath;
        HandoverPin[] handoverPins;
        /// @dev The audited build every proxy and ClearingHouse module must run, by address and code
        ///      hash (EXPECT_CH_IMPL, EXPECT_VAMM_IMPL, EXPECT_CH_LOGIC, EXPECT_CH_FUNDING,
        ///      EXPECT_CH_LIQUIDATION, EXPECT_CH_VIEWS and each one's _CODEHASH). Required by all three
        ///      scripts: the snapshot alone would take whatever runs at the cutover as the reference.
        ImplementationPins pins;
    }

    /// @notice The independently verified build: each address and the keccak256 of its runtime code.
    struct ImplementationPins {
        address chImpl;
        bytes32 chImplCodehash;
        /// @dev Every vAMM implementation the markets may run (EXPECT_VAMM_IMPL, comma-separated) and its
        ///      code hash at the same position (EXPECT_VAMM_IMPL_CODEHASH)
        address[] vammImpls;
        bytes32[] vammImplCodehashes;
        address logic;
        bytes32 logicCodehash;
        address funding;
        bytes32 fundingCodehash;
        address liquidation;
        bytes32 liquidationCodehash;
        address views;
        bytes32 viewsCodehash;
    }

    /// @notice A recorded value per setting: `values[i]` is the hash of what `labels[i]` names.
    struct Snapshot {
        string[] labels;
        bytes32[] values;
    }

    /// @notice Per-target handover-instance pin recorded separately from the immutable config snapshot.
    ///         For HandoverOwnable targets, `isAdmin == false` and `nonce` pins `handoverNonce()`.
    ///         For AdminHandoverRules targets, `isAdmin == true` and `(pendingAdmin, schedule)` pin
    ///         `pendingDefaultAdmin()`.
    struct HandoverPin {
        address target;
        bool isAdmin;
        uint96 nonce;
        address pendingAdmin;
        uint48 schedule;
    }

    /// @notice Router splits and CuOracle parameters to require on acceptance and verification. With
    ///         EXPECT_PARAMS=true every value is read from the environment and required on `FEE_ROUTER`,
    ///         every live market's router (retired routers in `EXTRA_FEE_ROUTERS` are printed only), and
    ///         every CuOracle; otherwise all values are only printed for the signers to compare.
    struct ExpectedParams {
        bool set;
        uint256 tradeToFundBps;
        uint256 liqToFundBps;
        uint256 maxPriceMoveBps;
        uint256 minTimeInterval;
        uint256 minCommitRevealDelay;
        uint256 maxCommitAge;
        /// @dev EXPECT_CU_MAX_HANDOVER_DRIFT_BPS (optional; 0: only printed)
        uint256 maxHandoverDriftBps;
    }

    /// @notice Every contract the cutover hands over, besides the registry, the vault, the
    ///         ClearingHouse and the collateral Oracle.
    struct Targets {
        bytes32[] marketIds;
        address[] vamms;
        address[] routers;
        address[] funds;
        /// @dev Owned contracts controlling an index, other than CuOracles: every owned contract in each
        ///      index's adapter chain and the publisher the registry binds the market to
        ///      (MultiAssetOracle, UpdatableETHOracle, an owned wrapper, ...)
        address[] oracles;
        /// @dev CuOracles: owned, and with a publisher roster
        address[] cuOracles;
    }

    /// @dev Maximum total contracts in an index oracle chain (adapters plus the terminal underlying
    ///      oracle), so at most 3 adapters (4 contracts total) are accepted before the chain is refused.
    uint256 internal constant MAX_ORACLE_DEPTH = 4;

    /// @notice Reads every variable the scripts use. Each script then checks the ones it requires.
    /// @param broadcaster Default for OLD_ADMIN (MultisigKeyCutover: the key running it). The acceptance
    ///        and verification scripts pass zero, so OLD_ADMIN must be named for them.
    function loadConfig(address broadcaster) public view returns (Config memory c) {
        c.oldAdmin = vm.envOr("OLD_ADMIN", broadcaster);
        c.mainAdmin = vm.envOr("MAIN_ADMIN_MULTISIG", address(0));
        c.oracleAdmin = vm.envOr("ORACLE_ADMIN_MULTISIG", address(0));
        c.anchorPublisher = vm.envOr("ORACLE_ANCHOR_PUBLISHER", address(0));
        c.riskParamAdmin = vm.envOr("RISK_PARAM_MULTISIG", c.mainAdmin);
        c.pauseGuardian = vm.envOr("PAUSE_GUARDIAN_MULTISIG", address(0));
        c.treasury = vm.envOr("TREASURY_MULTISIG", address(0));
        c.oraclePublisher = vm.envOr("ORACLE_PUBLISHER", address(0));
        c.oldOraclePublisher = vm.envOr("OLD_ORACLE_PUBLISHER", c.oldAdmin);
        c.oldOraclePublishers = vm.envOr("OLD_ORACLE_PUBLISHERS", ",", new address[](0));
        c.oldLiquidator = vm.envOr("OLD_LIQUIDATOR", address(0));
        c.oldLiquidators = vm.envOr("OLD_LIQUIDATORS", ",", new address[](0));
        c.newLiquidator = vm.envOr("NEW_LIQUIDATOR", address(0));
        c.allowlistManager = vm.envOr("ALLOWLIST_MANAGER", address(0));

        // No contract address has a default: a value left out of the environment stops the run instead
        // of falling back to an address on another chain. CU_ORACLE may be set to the zero address
        // when no market reads a CuOracle.
        c.clearingHouse = vm.envAddress("CLEARING_HOUSE");
        c.vault = vm.envAddress("COLLATERAL_VAULT");
        c.registry = vm.envAddress("MARKET_REGISTRY");
        c.feeRouter = vm.envAddress("FEE_ROUTER");
        c.insuranceFund = vm.envAddress("INSURANCE_FUND");
        c.extraFeeRouters = vm.envOr("EXTRA_FEE_ROUTERS", ",", new address[](0));
        c.extraInsuranceFunds = vm.envOr("EXTRA_INSURANCE_FUNDS", ",", new address[](0));
        c.cuOracle = vm.envAddress("CU_ORACLE");
        c.collateralOracle = vm.envAddress("COLLATERAL_ORACLE");

        c.transferCollateralOracle = vm.envOr("TRANSFER_COLLATERAL_ORACLE", true);
        c.acceptMain = vm.envOr("ACCEPT_MAIN", true);
        c.acceptOracles = vm.envOr("ACCEPT_ORACLES", true);
        c.listedMarketIds = vm.envOr("MARKET_IDS", ",", new bytes32[](0));
        c.ownerlessOracles = vm.envOr("OWNERLESS_ORACLES", ",", new address[](0));
        c.expected.set = vm.envOr("EXPECT_PARAMS", false);
        if (c.expected.set) {
            c.expected.tradeToFundBps = vm.envUint("EXPECT_TRADE_TO_FUND_BPS");
            c.expected.liqToFundBps = vm.envUint("EXPECT_LIQ_TO_FUND_BPS");
            c.expected.maxPriceMoveBps = vm.envUint("EXPECT_CU_MAX_PRICE_MOVE_BPS");
            c.expected.minTimeInterval = vm.envUint("EXPECT_CU_MIN_TIME_INTERVAL");
            c.expected.minCommitRevealDelay = vm.envUint("EXPECT_CU_MIN_COMMIT_REVEAL_DELAY");
            c.expected.maxCommitAge = vm.envUint("EXPECT_CU_MAX_COMMIT_AGE");
            c.expected.maxHandoverDriftBps = vm.envOr("EXPECT_CU_MAX_HANDOVER_DRIFT_BPS", uint256(0));
        }
        c.snapshotPath = vm.envOr(
            "CUTOVER_SNAPSHOT", string.concat("deployments/cutover-snapshot-", vm.toString(block.chainid), ".json")
        );
        c.handoverPinsPath = vm.envOr(
            "CUTOVER_HANDOVER_PINS", string.concat("deployments/cutover-pins-", vm.toString(block.chainid), ".json")
        );
        // Read as optional so a missing pin is reported by name (_requireExpectedImplementations)
        ImplementationPins memory p = c.pins;
        p.chImpl = vm.envOr("EXPECT_CH_IMPL", address(0));
        p.chImplCodehash = vm.envOr("EXPECT_CH_IMPL_CODEHASH", bytes32(0));
        p.vammImpls = vm.envOr("EXPECT_VAMM_IMPL", ",", new address[](0));
        p.vammImplCodehashes = vm.envOr("EXPECT_VAMM_IMPL_CODEHASH", ",", new bytes32[](0));
        p.logic = vm.envOr("EXPECT_CH_LOGIC", address(0));
        p.logicCodehash = vm.envOr("EXPECT_CH_LOGIC_CODEHASH", bytes32(0));
        p.funding = vm.envOr("EXPECT_CH_FUNDING", address(0));
        p.fundingCodehash = vm.envOr("EXPECT_CH_FUNDING_CODEHASH", bytes32(0));
        p.liquidation = vm.envOr("EXPECT_CH_LIQUIDATION", address(0));
        p.liquidationCodehash = vm.envOr("EXPECT_CH_LIQUIDATION_CODEHASH", bytes32(0));
        p.views = vm.envOr("EXPECT_CH_VIEWS", address(0));
        p.viewsCodehash = vm.envOr("EXPECT_CH_VIEWS_CODEHASH", bytes32(0));
    }

    /// @notice Every registered market id, read from the registry. When MARKET_IDS is set it must
    ///         name exactly the registry's markets, so a stale runbook list fails instead of being trusted.
    function registryMarketIds(address registry, bytes32[] memory listed) public view returns (bytes32[] memory ids) {
        uint256 n = ICutoverRegistryList(registry).marketCount();
        require(n != 0, "registry has no markets");
        ids = new bytes32[](n);
        for (uint256 i = 0; i < n; i++) {
            ids[i] = ICutoverRegistryList(registry).marketIds(i);
        }
        if (listed.length != 0) {
            require(listed.length == n, "MARKET_IDS does not match the registry's markets");
            for (uint256 i = 0; i < listed.length; i++) {
                require(IMarketRegistry(registry).getMarket(listed[i]).vamm != address(0), "MARKET_IDS: unknown market");
                for (uint256 j = 0; j < i; j++) {
                    require(listed[j] != listed[i], "MARKET_IDS: duplicate id");
                }
            }
        }
    }

    /// @notice Resolves every contract the registry's markets depend on, plus the env FEE_ROUTER,
    ///         INSURANCE_FUND, CU_ORACLE, and any optional EXTRA_FEE_ROUTERS / EXTRA_INSURANCE_FUNDS.
    function cutoverTargets(Config memory c) public view returns (Targets memory t) {
        t.marketIds = registryMarketIds(c.registry, c.listedMarketIds);
        uint256 n = t.marketIds.length;

        t.vamms = new address[](n);
        t.routers = new address[](n + 1 + c.extraFeeRouters.length);
        t.funds = new address[](n + 1 + c.extraInsuranceFunds.length);
        // Two indexes per market (registry and vAMM), each with at most 2 * MAX_ORACLE_DEPTH owned contracts
        t.oracles = new address[](4 * MAX_ORACLE_DEPTH * n);
        t.cuOracles = new address[](4 * MAX_ORACLE_DEPTH * n + 1);
        uint256 routers = _addUnique(t.routers, 0, c.feeRouter);
        uint256 funds = _addUnique(t.funds, 0, c.insuranceFund);
        for (uint256 i = 0; i < c.extraFeeRouters.length; i++) {
            require(c.extraFeeRouters[i] != address(0), "EXTRA_FEE_ROUTERS: zero address");
            routers = _addUnique(t.routers, routers, c.extraFeeRouters[i]);
        }
        for (uint256 i = 0; i < c.extraInsuranceFunds.length; i++) {
            require(c.extraInsuranceFunds[i] != address(0), "EXTRA_INSURANCE_FUNDS: zero address");
            funds = _addUnique(t.funds, funds, c.extraInsuranceFunds[i]);
        }
        uint256 oracles;
        uint256 cuOracles = _addUnique(t.cuOracles, 0, c.cuOracle);

        for (uint256 i = 0; i < n; i++) {
            IMarketRegistry.Market memory m = IMarketRegistry(c.registry).getMarket(t.marketIds[i]);
            require(m.vamm != address(0), "registry market has no vAMM");
            t.vamms[i] = m.vamm;
            routers = _addUnique(t.routers, routers, m.feeRouter);
            funds = _addUnique(t.funds, funds, m.insuranceFund);

            address[2] memory indexOracles = [m.oracle, ICutoverVammOracle(m.vamm).oracle()];
            for (uint256 k = 0; k < 2; k++) {
                (address[] memory owned,) = indexControllers(c.registry, m.vamm, indexOracles[k], c.ownerlessOracles);
                for (uint256 j = 0; j < owned.length; j++) {
                    if (isCuOracle(owned[j])) cuOracles = _addUnique(t.cuOracles, cuOracles, owned[j]);
                    else oracles = _addUnique(t.oracles, oracles, owned[j]);
                }
            }
        }
        _truncate(t.routers, routers);
        _truncate(t.funds, funds);
        _truncate(t.oracles, oracles);
        _truncate(t.cuOracles, cuOracles);
    }

    /// @notice Every owned contract that controls a market index, and the publisher the registry binds
    ///         the market to.
    /// @dev The index's adapter chain is walked from `index`: every contract in it that answers owner()
    ///      is collected, and a CuOracleAdapter (`cuOracle()`) or MultiAssetOracleAdapter (`oracle()`) is
    ///      followed to the oracle it reads, whether or not it has an owner, so an owned standard adapter
    ///      does not hide what is behind it (note: a custom wrapper with an owner can still hide an
    ///      underlying contract if it exposes its source under a non-standard getter). Independently, the
    ///      publisher is read from the index's
    ///      `indexSource()` (what MarketRegistry binds funding pokes to), the registry must list `vamm`
    ///      under that (publisher, asset), and the publisher's own chain is walked the same way. An
    ///      index whose publisher cannot be resolved, or is not the one the registry binds, stops the
    ///      run. A contract in a chain with neither an owner nor a known underlying oracle, and a
    ///      publisher without an owner, stop the run unless listed in OWNERLESS_ORACLES: the operator
    ///      then states that nobody can change its price.
    /// @return owned Every owned contract found (the publisher included when it has an owner)
    /// @return publisher The publisher the registry binds the market to
    function indexControllers(address registry, address vamm, address index, address[] memory ownerless)
        public
        view
        returns (address[] memory owned, address publisher)
    {
        owned = new address[](2 * MAX_ORACLE_DEPTH);
        uint256 n = _walkIndexChain(index, ownerless, owned, 0);

        bytes32 assetId;
        (bool ok, bytes memory ret) = index.staticcall(abi.encodeCall(ICutoverIndexSource.indexSource, ()));
        require(ok && ret.length == 64, "index publisher cannot be resolved: index has no indexSource()");
        (publisher, assetId) = abi.decode(ret, (address, bytes32));
        require(publisher != address(0) && publisher.code.length != 0, "index publisher cannot be resolved");
        require(_listsVamm(registry, publisher, assetId, vamm), "registry does not bind the market to its index's publisher");

        n = _walkIndexChain(publisher, ownerless, owned, n);
        if (!_hasOwner(publisher) && !_contains(ownerless, publisher)) {
            revert("index publisher has no owner: list it in OWNERLESS_ORACLES");
        }
        _truncate(owned, n);
    }

    /// @notice Whether `oracle` is a CuOracle (it keeps a publisher roster besides its owner)
    function isCuOracle(address oracle) public view returns (bool) {
        try ICutoverCuOracleProbe(oracle).allowedRoles(address(0)) returns (bool) {
            return true;
        } catch {
            return false;
        }
    }

    /// @dev Adds every owned contract on the adapter chain starting at `start` to `owned`
    function _walkIndexChain(address start, address[] memory ownerless, address[] memory owned, uint256 n)
        private
        view
        returns (uint256)
    {
        address current = start;
        for (uint256 depth = 0; depth < MAX_ORACLE_DEPTH; depth++) {
            require(current.code.length != 0, "index oracle has no code");
            bool hasOwner = _hasOwner(current);
            if (hasOwner) n = _addUnique(owned, n, current);
            address next;
            try ICutoverCuOracleAdapter(current).cuOracle() returns (address u) {
                next = u;
            } catch {
                try ICutoverMultiAssetAdapter(current).oracle() returns (address u) {
                    next = u;
                } catch {}
            }
            if (next == address(0)) {
                if (!hasOwner && !_contains(ownerless, current)) {
                    revert("index oracle has no owner and no known underlying oracle: list it in OWNERLESS_ORACLES");
                }
                return n;
            }
            current = next;
        }
        revert("index oracle adapter chain too deep");
    }

    function _hasOwner(address target) private view returns (bool) {
        try ICutoverOwnable(target).owner() returns (address) {
            return true;
        } catch {
            return false;
        }
    }

    function _contains(address[] memory list, address a) private pure returns (bool) {
        for (uint256 i = 0; i < list.length; i++) {
            if (list[i] == a) return true;
        }
        return false;
    }

    /// @dev The registry pokes `vamm` when `publisher` publishes `assetId`
    function _listsVamm(address registry, address publisher, bytes32 assetId, address vamm) private view returns (bool) {
        try ICutoverIndexListeners(registry).indexListeners(publisher, assetId) returns (address[] memory list) {
            return _contains(list, vamm);
        } catch {
            return false;
        }
    }

    /// @notice The CuOracle publishers to retire: OLD_ORACLE_PUBLISHERS plus OLD_ORACLE_PUBLISHER
    ///         (default OLD_ADMIN).
    function retiringPublishers(Config memory c) public pure returns (address[] memory roster) {
        roster = new address[](c.oldOraclePublishers.length + 1);
        for (uint256 i = 0; i < c.oldOraclePublishers.length; i++) {
            require(c.oldOraclePublishers[i] != address(0), "OLD_ORACLE_PUBLISHERS: zero address");
            roster[i] = c.oldOraclePublishers[i];
        }
        roster[c.oldOraclePublishers.length] = c.oldOraclePublisher;
    }

    /// @notice Refuses an incoming key that is also a retiring one.
    /// @dev Every key the cutover hands authority to (MAIN_ADMIN_MULTISIG, ORACLE_ADMIN_MULTISIG,
    ///      ORACLE_ANCHOR_PUBLISHER, RISK_PARAM_MULTISIG, PAUSE_GUARDIAN_MULTISIG, TREASURY_MULTISIG, ORACLE_PUBLISHER,
    ///      NEW_LIQUIDATOR, ALLOWLIST_MANAGER) must differ from OLD_ADMIN, OLD_ORACLE_PUBLISHER, every
    ///      OLD_ORACLE_PUBLISHERS address, OLD_LIQUIDATOR and every OLD_LIQUIDATORS address. Otherwise
    ///      the retiring key would keep publishing, liquidating or administering after a cutover every
    ///      check reports as complete. Unset (zero) keys are left to each script's own requirements.
    ///      ORACLE_PUBLISHER must also differ from ORACLE_ADMIN_MULTISIG: an index oracle whose owner is its
    ///      publisher cannot start a transfer (PublisherIsOwner).
    function requireFreshKeys(Config memory c) public pure {
        address[] memory retired = new address[](c.oldOraclePublishers.length + c.oldLiquidators.length + 3);
        retired[0] = c.oldAdmin;
        retired[1] = c.oldOraclePublisher;
        retired[2] = c.oldLiquidator;
        for (uint256 i = 0; i < c.oldOraclePublishers.length; i++) retired[3 + i] = c.oldOraclePublishers[i];
        for (uint256 i = 0; i < c.oldLiquidators.length; i++) {
            retired[3 + c.oldOraclePublishers.length + i] = c.oldLiquidators[i];
        }
        _requireNotRetired(c.mainAdmin, retired, "MAIN_ADMIN_MULTISIG");
        _requireNotRetired(c.oracleAdmin, retired, "ORACLE_ADMIN_MULTISIG");
        _requireNotRetired(c.anchorPublisher, retired, "ORACLE_ANCHOR_PUBLISHER");
        _requireNotRetired(c.riskParamAdmin, retired, "RISK_PARAM_MULTISIG");
        _requireNotRetired(c.pauseGuardian, retired, "PAUSE_GUARDIAN_MULTISIG");
        _requireNotRetired(c.treasury, retired, "TREASURY_MULTISIG");
        _requireNotRetired(c.oraclePublisher, retired, "ORACLE_PUBLISHER");
        _requireNotRetired(c.newLiquidator, retired, "NEW_LIQUIDATOR");
        _requireNotRetired(c.allowlistManager, retired, "ALLOWLIST_MANAGER");
        // An index oracle (MultiAssetOracle, UpdatableETHOracle) whose owner is also its publisher refuses
        // to start a transfer (PublisherIsOwner), so the oracle admin multisig must not be named its
        // publisher, CuOracles or not (anchorPublisherOf repeats this for the CuOracle roles).
        require(
            c.oraclePublisher == address(0) || c.oraclePublisher != c.oracleAdmin,
            "ORACLE_PUBLISHER is ORACLE_ADMIN_MULTISIG"
        );
        require(
            c.allowlistManager == address(0) || c.allowlistManager != c.mainAdmin,
            "ALLOWLIST_MANAGER is MAIN_ADMIN_MULTISIG"
        );
        // S-15: ClearingHouse rejects nominating a whitelisted liquidator as owner, and FeeRouter
        // refuses handover while treasuryAdmin == owner()
        require(
            c.newLiquidator == address(0) || c.newLiquidator != c.mainAdmin,
            "NEW_LIQUIDATOR is MAIN_ADMIN_MULTISIG"
        );
        require(
            c.treasury == address(0) || c.treasury != c.mainAdmin,
            "TREASURY_MULTISIG is MAIN_ADMIN_MULTISIG"
        );
    }

    function _requireNotRetired(address key, address[] memory retired, string memory name) private pure {
        if (key == address(0)) return;
        for (uint256 i = 0; i < retired.length; i++) {
            require(
                key != retired[i],
                string.concat(name, " is a retiring key (OLD_ADMIN, OLD_ORACLE_PUBLISHER(S) or OLD_LIQUIDATOR(S))")
            );
        }
    }

    /// @notice Refuses a contract set that does not agree with itself, before any script acts on it.
    /// @dev Every address must hold code; the registry, ClearingHouse and vault must name each other;
    ///      the vault must price through COLLATERAL_ORACLE; every market's router and fund must belong
    ///      together and to this ClearingHouse, and its vAMM to this registry and ClearingHouse; every
    ///      CuOracle or MultiAssetOracle found behind an index that names a registry must name this
    ///      registry (an oracle naming no registry, `marketRegistry() == address(0)`, or not exposing
    ///      `marketRegistry()` also passes `_requireOracleNamesRegistry`); FEE_ROUTER,
    ///      INSURANCE_FUND and CU_ORACLE (unless zero) must be a router, a fund and a CuOracle of those
    ///      markets; and any EXTRA_FEE_ROUTERS / EXTRA_INSURANCE_FUNDS must hold code and name this
    ///      ClearingHouse (empty lists log a warning so retired/standby routers or funds are not missed).
    ///      An address set that a decoy deployed at a stale default could satisfy would have
    ///      to fake all of these links, and an address left out of the environment never gets here.
    function requireConsistent(Config memory c, Targets memory t) public view {
        _requireCode(c.clearingHouse, "CLEARING_HOUSE");
        _requireCode(c.vault, "COLLATERAL_VAULT");
        _requireCode(c.registry, "MARKET_REGISTRY");
        _requireCode(c.feeRouter, "FEE_ROUTER");
        _requireCode(c.insuranceFund, "INSURANCE_FUND");
        _requireCode(c.collateralOracle, "COLLATERAL_ORACLE");
        if (c.cuOracle != address(0)) _requireCode(c.cuOracle, "CU_ORACLE");

        require(IMarketRegistry(c.registry).clearingHouse() == c.clearingHouse, "registry.clearingHouse != CLEARING_HOUSE");
        ICutoverClearingHouseBindings ch = ICutoverClearingHouseBindings(c.clearingHouse);
        require(ch.marketRegistry() == c.registry, "clearingHouse.marketRegistry != MARKET_REGISTRY");
        require(ch.vault() == c.vault, "clearingHouse.vault != COLLATERAL_VAULT");
        require(ICutoverVaultBindings(c.vault).clearinghouse() == c.clearingHouse, "vault.clearinghouse != CLEARING_HOUSE");
        require(ICutoverVaultBindings(c.vault).oracle() == c.collateralOracle, "vault.oracle != COLLATERAL_ORACLE");

        bool routerFound;
        bool fundFound;
        for (uint256 i = 0; i < t.marketIds.length; i++) {
            IMarketRegistry.Market memory m = IMarketRegistry(c.registry).getMarket(t.marketIds[i]);
            require(ICutoverRouterBindings(m.feeRouter).insuranceFund() == m.insuranceFund, "market router/fund mismatch");
            require(ICutoverRouterBindings(m.feeRouter).clearinghouse() == c.clearingHouse, "market router clearinghouse mismatch");
            require(ICutoverFundBindings(m.insuranceFund).clearinghouse() == c.clearingHouse, "market fund clearinghouse mismatch");
            _requireVammBindings(m.vamm, c.registry, c.clearingHouse);
            _requireVammQuoteToken(m.vamm, m.quoteToken);
            if (m.feeRouter == c.feeRouter) routerFound = true;
            if (m.insuranceFund == c.insuranceFund) fundFound = true;
        }
        require(routerFound, "FEE_ROUTER is not a market router");
        require(fundFound, "INSURANCE_FUND is not a market fund");
        // S-1: validate optional retired/standby routers and insurance funds belong to this ClearingHouse
        if (c.extraFeeRouters.length == 0) {
            console.log(
                "WARNING: EXTRA_FEE_ROUTERS is empty; any retired/standby FeeRouter not listed on a market will not be cut over or verified."
            );
        }
        if (c.extraInsuranceFunds.length == 0) {
            console.log(
                "WARNING: EXTRA_INSURANCE_FUNDS is empty; any retired/standby InsuranceFund not listed on a market will not be cut over or verified."
            );
        }
        if (c.oldLiquidators.length == 0) {
            if (c.oldLiquidator == address(0)) {
                console.log(
                    "WARNING: OLD_LIQUIDATOR and OLD_LIQUIDATORS are empty; pre-upgrade liquidators not in roster will not be checked."
                );
            } else {
                console.log(
                    "WARNING: OLD_LIQUIDATORS is empty; any other pre-upgrade liquidators not in roster will not be checked."
                );
            }
        }
        for (uint256 i = 0; i < c.extraFeeRouters.length; i++) {
            _requireCode(c.extraFeeRouters[i], "EXTRA_FEE_ROUTERS");
            require(
                ICutoverRouterBindings(c.extraFeeRouters[i]).clearinghouse() == c.clearingHouse,
                "extra feeRouter clearinghouse mismatch"
            );
        }
        for (uint256 i = 0; i < c.extraInsuranceFunds.length; i++) {
            _requireCode(c.extraInsuranceFunds[i], "EXTRA_INSURANCE_FUNDS");
            require(
                ICutoverFundBindings(c.extraInsuranceFunds[i]).clearinghouse() == c.clearingHouse,
                "extra insuranceFund clearinghouse mismatch"
            );
        }

        bool cuFound = c.cuOracle == address(0);
        for (uint256 i = 0; i < t.cuOracles.length; i++) {
            _requireOracleNamesRegistry(t.cuOracles[i], c.registry);
            if (t.cuOracles[i] == c.cuOracle && _readByAMarket(c, t, c.cuOracle)) cuFound = true;
        }
        require(cuFound, "CU_ORACLE is not read by any market");
        for (uint256 i = 0; i < t.oracles.length; i++) _requireOracleNamesRegistry(t.oracles[i], c.registry);
    }

    /// @dev Whether some market's index is controlled by `owned`
    function _readByAMarket(Config memory c, Targets memory t, address owned) private view returns (bool) {
        for (uint256 i = 0; i < t.marketIds.length; i++) {
            IMarketRegistry.Market memory m = IMarketRegistry(c.registry).getMarket(t.marketIds[i]);
            (address[] memory a,) = indexControllers(c.registry, m.vamm, m.oracle, c.ownerlessOracles);
            (address[] memory b,) = indexControllers(c.registry, m.vamm, ICutoverVammOracle(m.vamm).oracle(), c.ownerlessOracles);
            if (_contains(a, owned) || _contains(b, owned)) return true;
        }
        return false;
    }

    /// @dev A CuOracle / MultiAssetOracle that names a registry must name this one (an oracle naming no
    ///      registry (`named == address(0)`) or not exposing `marketRegistry()` also passes).
    function _requireOracleNamesRegistry(address oracle, address registry) private view {
        try ICutoverOracleRegistry(oracle).marketRegistry() returns (address named) {
            require(named == address(0) || named == registry, "index oracle names another registry");
        } catch {}
    }

    function _requireCode(address target, string memory name) private view {
        require(target != address(0), string.concat(name, " not set"));
        require(target.code.length != 0, string.concat(name, " has no code"));
    }

    /// @dev Verifies that each selected non-zero multisig address holds deployed contract code so an
    ///      empty EOA or mistyped address on the wrong chain cannot silently receive multisig admin
    ///      authority. Note that `code.length > 0` still passes for an EIP-7702 delegated EOA or a
    ///      non-Safe contract (`I-9`); operators must verify Safe owners and threshold out-of-band.
    function _requireMultisigCode(
        Config memory c,
        bool checkMain,
        bool checkOracle,
        bool checkRisk,
        bool checkPause,
        bool checkTreasury
    ) internal view {
        if (checkMain && c.mainAdmin != address(0)) _requireCode(c.mainAdmin, "MAIN_ADMIN_MULTISIG");
        if (checkOracle && c.oracleAdmin != address(0)) _requireCode(c.oracleAdmin, "ORACLE_ADMIN_MULTISIG");
        if (checkRisk && c.riskParamAdmin != address(0)) _requireCode(c.riskParamAdmin, "RISK_PARAM_MULTISIG");
        if (checkPause && c.pauseGuardian != address(0)) _requireCode(c.pauseGuardian, "PAUSE_GUARDIAN_MULTISIG");
        if (checkTreasury && c.treasury != address(0)) _requireCode(c.treasury, "TREASURY_MULTISIG");
    }

    // ------------------------------------------------------------------------------------------
    // What the retiring key granted to other addresses. Each set is read from the contract's own
    // enumeration, so a grantee nobody told the scripts about is still found. The sweeps are sent by
    // the current owner / role admin: MultisigKeyCutover sweeps before the handover (at which point
    // the old key's owner / default-admin authority freezes immediately via HandoverOwnable /
    // AdminHandoverRules — it does NOT keep that authority until acceptance), and
    // AcceptMultisigOwnership sweeps again as defense-in-depth once the multisig accepts (proving
    // active control). VerifyProtocolKeyState fails on any grantee left.
    // ------------------------------------------------------------------------------------------

    /// @dev Revokes every payout authorization on `fund` except the ClearingHouse's. Walks the set from
    ///      the end because a removal moves the last entry into the freed index.
    function _revokeFundGrantees(address fund, address clearingHouse) internal {
        ICutoverFundGrants f = ICutoverFundGrants(fund);
        for (uint256 i = _fundGranteeCount(f); i > 0; i--) {
            address grantee = f.authorizedAt(i - 1);
            if (grantee != clearingHouse) f.setAuthorized(grantee, false);
        }
    }

    /// @dev Only the ClearingHouse may request payouts from `fund` (retired extra funds may have 0 grantees)
    function _requireFundGrantees(address fund, address clearingHouse) internal view {
        _requireFundGrantees(fund, clearingHouse, true);
    }

    function _requireFundGrantees(address fund, address clearingHouse, bool isLive) internal view {
        ICutoverFundGrants f = ICutoverFundGrants(fund);
        uint256 count = _fundGranteeCount(f);
        if (isLive) {
            require(count == 1 && f.isAuthorized(clearingHouse), "InsuranceFund: unexpected payout grantee");
        } else {
            require(
                count == 0 || (count == 1 && f.isAuthorized(clearingHouse)),
                "InsuranceFund: unexpected payout grantee"
            );
        }
    }

    function _isLiveMarketFund(address registry, bytes32[] memory marketIds, address fund) internal view returns (bool) {
        for (uint256 i = 0; i < marketIds.length; i++) {
            if (IMarketRegistry(registry).getMarket(marketIds[i]).insuranceFund == fund) return true;
        }
        return false;
    }

    function _isLiveMarketRouter(address registry, bytes32[] memory marketIds, address router)
        internal
        view
        returns (bool)
    {
        for (uint256 i = 0; i < marketIds.length; i++) {
            if (IMarketRegistry(registry).getMarket(marketIds[i]).feeRouter == router) return true;
        }
        return false;
    }

    /// @dev Removes every whitelisted liquidator except `keep`
    function _revokeLiquidators(address clearingHouse, address keep) internal {
        ICutoverLiquidators ch = ICutoverLiquidators(clearingHouse);
        for (uint256 i = ch.whitelistedLiquidatorCount(); i > 0; i--) {
            address liquidator = ch.whitelistedLiquidatorAt(i - 1);
            if (liquidator != keep) ch.setWhitelistedLiquidator(liquidator, false);
        }
    }

    /// @dev `keep` is the only whitelisted liquidator and the allowlist manager is the expected one
    function _requireClearingHouseGrants(address clearingHouse, address keep, address allowlistManager)
        internal
        view
    {
        ICutoverLiquidators ch = ICutoverLiquidators(clearingHouse);
        require(
            ch.whitelistedLiquidatorCount() == 1 && ch.whitelistedLiquidators(keep),
            "ClearingHouse: unexpected whitelisted liquidator"
        );
        require(ch.allowlistManager() == allowlistManager, "ClearingHouse: unexpected allowlist manager");
        if (ch.allowlistEnforced()) {
            require(allowlistManager != address(0), "ALLOWLIST_MANAGER required while allowlistEnforced");
        }
    }

    /// @dev Revokes every holder of `role` other than `keepA` and `keepB`
    function _revokeRoleExtras(address target, bytes32 role, address keepA, address keepB) internal {
        ICutoverRoles ac = ICutoverRoles(target);
        for (uint256 i = _roleMemberCount(ac, role); i > 0; i--) {
            address holder = ac.getRoleMember(role, i - 1);
            if (holder != keepA && holder != keepB) ac.revokeRole(role, holder);
        }
    }

    /// @dev No holder of `role` other than `keepA` or `keepB`
    function _requireNoExtraHolder(address target, bytes32 role, address keepA, address keepB) internal view {
        ICutoverRoles ac = ICutoverRoles(target);
        uint256 count = _roleMemberCount(ac, role);
        for (uint256 i = 0; i < count; i++) {
            address holder = ac.getRoleMember(role, i);
            require(holder == keepA || holder == keepB, "unexpected registry/vault role holder");
        }
    }

    /// @dev `holder` is the only holder of `role`
    function _requireSoleHolder(address target, bytes32 role, address holder, string memory err) internal view {
        ICutoverRoles ac = ICutoverRoles(target);
        require(_roleMemberCount(ac, role) == 1 && ac.hasRole(role, holder), err);
    }

    /// @dev The vAMM takes registry calls (pause, oracle moves) only from the registry it names, and
    ///      trades only from its ClearingHouse: both must be the ones being handed over.
    function _requireVammBindings(address vamm, address registry, address clearingHouse) internal view {
        require(ICutoverVammBindings(vamm).registry() == registry, "vAMM registry is not MARKET_REGISTRY");
        require(ICutoverVammBindings(vamm).clearinghouse() == clearingHouse, "vAMM clearinghouse is not CLEARING_HOUSE");
    }

    /// @dev The vAMM's quote token is bound once, by the first funding settlement of its market, to the
    ///      registry market's quote token (vAMM.bindQuoteToken). Unbound (zero) is allowed: any address
    ///      can bind it at any time through ClearingHouse.settleFunding or a trade. Once bound it must be
    ///      the market's quote token, which is the value the snapshot records for it either way.
    function _requireVammQuoteToken(address vamm, address marketQuoteToken) internal view {
        address bound = ISnapVamm(vamm).quoteToken();
        require(
            bound == address(0) || bound == marketQuoteToken,
            string.concat("vAMM quote token is not the registry market's quote token: ", vm.toString(vamm))
        );
    }

    /// @notice Liquidators that must not stay whitelisted, checked by mapping: OLD_LIQUIDATORS,
    ///         OLD_LIQUIDATOR and OLD_ADMIN (NEW_LIQUIDATOR excluded). A ClearingHouse proxy upgraded in
    ///         place does not list liquidators whitelisted before the upgrade in its roster, so the
    ///         roster check alone cannot see them.
    function retiredLiquidators(Config memory c) public pure returns (address[] memory list) {
        list = new address[](c.oldLiquidators.length + 2);
        uint256 n;
        for (uint256 i = 0; i < c.oldLiquidators.length; i++) {
            require(c.oldLiquidators[i] != address(0), "OLD_LIQUIDATORS: zero address");
            if (c.oldLiquidators[i] != c.newLiquidator) n = _addUnique(list, n, c.oldLiquidators[i]);
        }
        if (c.oldLiquidator != c.newLiquidator) n = _addUnique(list, n, c.oldLiquidator);
        if (c.oldAdmin != c.newLiquidator) n = _addUnique(list, n, c.oldAdmin);
        _truncate(list, n);
    }

    /// @dev Removes every retired liquidator still whitelisted, by mapping (see retiredLiquidators)
    function _revokeRetiredLiquidators(address clearingHouse, address[] memory retired) internal {
        ICutoverLiquidators ch = ICutoverLiquidators(clearingHouse);
        for (uint256 i = 0; i < retired.length; i++) {
            if (ch.whitelistedLiquidators(retired[i])) ch.setWhitelistedLiquidator(retired[i], false);
        }
    }

    /// @dev No retired liquidator is whitelisted, by mapping
    function _requireLiquidatorsRetired(address clearingHouse, address[] memory retired) internal view {
        ICutoverLiquidators ch = ICutoverLiquidators(clearingHouse);
        for (uint256 i = 0; i < retired.length; i++) {
            require(!ch.whitelistedLiquidators(retired[i]), "ClearingHouse: retired liquidator still whitelisted");
        }
    }

    /// @dev Every router sends its treasury share to `treasury`
    function _requireRouterTreasuries(Targets memory t, address treasury) internal view {
        for (uint256 i = 0; i < t.routers.length; i++) {
            require(
                ICutoverRouterTreasury(t.routers[i]).treasuryAdmin() == treasury, "FeeRouter treasuryAdmin != TREASURY_MULTISIG"
            );
        }
    }

    /// @dev Revokes every retiring publisher still authorized on `cuOracle`
    function _revokePublishers(address cuOracle, address keep, address[] memory retiring) internal {
        ICutoverPublishers o = ICutoverPublishers(cuOracle);
        for (uint256 i = 0; i < retiring.length; i++) {
            address r = retiring[i];
            if (r != address(0) && r != keep && o.allowedRoles(r)) o.revokeRole(r);
        }
    }

    /// @dev `publisher` is authorized on `cuOracle`, no retiring publisher is, and, on a CuOracle that
    ///      counts its publishers, `publisher` is the only one (which also catches a key missing from
    ///      the roster)
    function _requirePublishers(address cuOracle, address publisher, address[] memory retiring) internal view {
        ICutoverPublishers o = ICutoverPublishers(cuOracle);
        require(o.allowedRoles(publisher), "CuOracle: new publisher not authorized");
        for (uint256 i = 0; i < retiring.length; i++) {
            address r = retiring[i];
            if (r == address(0)) continue;
            require(!o.allowedRoles(r), "CuOracle: retired publisher still authorized");
        }
        try o.publisherCount() returns (uint256 count) {
            require(count == 1, "CuOracle: unexpected extra publisher");
        } catch {
            console.log("NOTE: this CuOracle does not count publishers; the roster must be complete.");
        }
    }

    /// @notice The anchor publisher every CuOracle must have accepted: ORACLE_ANCHOR_PUBLISHER, which must be
    ///         set and differ from ORACLE_ADMIN_MULTISIG and ORACLE_PUBLISHER (requireFreshKeys keeps it
    ///         apart from the retiring keys); ORACLE_PUBLISHER must differ from ORACLE_ADMIN_MULTISIG too.
    ///         A CuOracle refuses to start an ownership transfer while its owner is the anchor publisher or
    ///         a publisher, or while the anchor publisher is its only publisher, so any of these would leave
    ///         ORACLE_ADMIN_MULTISIG unable to hand the oracle on after the cutover. The CuOracle itself
    ///         refuses only an owner that holds the publisher role (transferOwnership and
    ///         acceptOwnership); an anchor publisher without that role can become owner, and its own
    ///         transfer then reverts until another anchor publisher has accepted, so the script keeps
    ///         the three keys apart.
    function anchorPublisherOf(Config memory c) public pure returns (address a) {
        a = c.anchorPublisher;
        require(a != address(0), "ORACLE_ANCHOR_PUBLISHER not set");
        require(a != c.oracleAdmin, "ORACLE_ANCHOR_PUBLISHER is ORACLE_ADMIN_MULTISIG");
        require(a != c.oraclePublisher, "ORACLE_ANCHOR_PUBLISHER is ORACLE_PUBLISHER");
        require(c.oraclePublisher != c.oracleAdmin, "ORACLE_PUBLISHER is ORACLE_ADMIN_MULTISIG");
    }

    /// @dev The CuOracle's accepted anchor publisher is the configured one (anchorPublisherOf), with no
    ///      other nomination pending. Its acceptance (CuOracle.acceptAnchorPublisher) proves the address
    ///      can sign, so a mistyped one stops the cutover before any transfer starts. Through the
    ///      handover window it commits in a slot of its own (no precedence over the publisher) and can
    ///      move the anchor only in steps of maxPriceMoveBps, one per HANDOVER_ANCHOR_STEP_INTERVAL,
    ///      within half a band of the publisher's latest price and within maxHandoverDriftBps (recorded
    ///      in the snapshot) of the anchor at the window's start. The index keeps following a realistic
    ///      move, some intervals late, while the owner's price rights are frozen; the CuOracle refuses
    ///      the owner as a publisher, so the retiring key holds no price right.
    function _requireAnchorPublisher(address cuOracle, address anchorPublisher) internal view {
        require(
            ISnapCuOracle(cuOracle).anchorPublisher() == anchorPublisher,
            "CuOracle: ORACLE_ANCHOR_PUBLISHER has not accepted the anchor publisher role"
        );
        require(
            ISnapCuOracle(cuOracle).pendingAnchorPublisher() == address(0), "CuOracle: anchor publisher nomination pending"
        );
    }

    function _roleMemberCount(ICutoverRoles ac, bytes32 role) private view returns (uint256) {
        try ac.getRoleMemberCount(role) returns (uint256 count) {
            return count;
        } catch {
            revert("role holders are not enumerable: redeploy, or list them from RoleGranted logs");
        }
    }

    function _fundGranteeCount(ICutoverFundGrants f) private view returns (uint256) {
        try f.authorizedCount() returns (uint256 count) {
            return count;
        } catch {
            revert("InsuranceFund payout grantees are not enumerable: redeploy the fund");
        }
    }

    /// @dev While `target` is pending to `newOwner`, the retiring key's owner levers are frozen
    ///      (HandoverOwnable); it can cancel the transfer at once, which keeps levers frozen for
    ///      HANDOVER_CANCEL_DELAY (7 days) from the cancellation, so what `newOwner` accepts is what
    ///      the cutover handed over. Refuses a contract without that freeze: the retiring key could
    ///      change it during the window.
    function _requireFrozenHandover(address target, address newOwner, string memory label) internal view {
        if (ICutoverOwnable(target).owner() == newOwner) return;
        try ICutoverHandover(target).handoverStartedAt() returns (uint256 startedAt) {
            require(startedAt != 0, string.concat(label, ": no handover pending"));
        } catch {
            revert(string.concat(label, ": owner levers do not freeze during the handover; redeploy it"));
        }
    }

    /// @dev The registry/vault freezes its default admin while a default admin transfer is pending
    ///      (AdminHandoverRules); refuses one without that freeze
    function _requireAdminFreeze(address target, string memory label) internal view {
        try ICutoverHandover(target).HANDOVER_CANCEL_DELAY() returns (uint256) {}
        catch {
            revert(string.concat(label, ": default admin does not freeze during the handover; redeploy it"));
        }
    }

    /// @dev After acceptance: `target` has no transfer pending and no cooldown left from a cancelled one,
    ///      so its new owner's levers are live now
    function _requireLeversLive(address target, string memory label) internal view {
        try ICutoverPendingOwner(target).pendingOwner() returns (address p) {
            require(p == address(0), string.concat(label, ": an ownership transfer is still pending"));
        } catch {
            revert(string.concat(label, ": no pendingOwner()"));
        }
        try ICutoverHandover(target).handoverCooldownUntil() returns (uint256 until) {
            require(
                until <= block.timestamp,
                string.concat(label, ": owner levers frozen by a cancelled transfer until ", vm.toString(until))
            );
        } catch {
            revert(string.concat(label, ": owner levers do not freeze during the handover; redeploy it"));
        }
    }

    /// @dev After acceptance: no default admin transfer pending on `target` and no cooldown left from a
    ///      cancelled one
    function _requireAdminLive(address target, string memory label) internal view {
        (address pending, uint48 schedule) = ICutoverAdminHandover(target).pendingDefaultAdmin();
        require(pending == address(0) && schedule == 0, string.concat(label, ": a default admin transfer is still pending"));
        (, uint48 delaySchedule) = ICutoverAdminHandover(target).pendingDefaultAdminDelay();
        require(delaySchedule == 0, string.concat(label, ": a default admin delay change is still pending"));
        uint256 until = ICutoverAdminHandover(target).adminHandoverCooldownUntil();
        require(
            until <= block.timestamp,
            string.concat(label, ": default admin frozen by a cancelled transfer until ", vm.toString(until))
        );
    }

    /// @dev S-17: require no pending default-admin delay change before handover/acceptance broadcast.
    function _requireNoPendingAdminDelay(address target, string memory label) internal view {
        (, uint48 delaySchedule) = ICutoverAdminHandover(target).pendingDefaultAdminDelay();
        require(delaySchedule == 0, string.concat(label, ": pending default admin delay change"));
    }

    /// @dev Every Ownable contract handed to `mainAdmin` (ClearingHouse, vAMMs, routers, funds) and the
    ///      registry/vault default admin are live: nothing pending, nothing cooling down
    function _requireMainLeversLive(Config memory c, Targets memory t) internal view {
        _requireLeversLive(c.clearingHouse, "ClearingHouse");
        for (uint256 i = 0; i < t.vamms.length; i++) _requireLeversLive(t.vamms[i], "vAMM");
        for (uint256 i = 0; i < t.routers.length; i++) _requireLeversLive(t.routers[i], "FeeRouter");
        for (uint256 i = 0; i < t.funds.length; i++) _requireLeversLive(t.funds[i], "InsuranceFund");
        _requireAdminLive(c.registry, "MarketRegistry");
        _requireAdminLive(c.vault, "CollateralVault");
    }

    /// @dev Every oracle handed to the oracle multisig is live: nothing pending, nothing cooling down
    function _requireOracleLeversLive(Config memory c, Targets memory t) internal view {
        for (uint256 i = 0; i < t.cuOracles.length; i++) _requireLeversLive(t.cuOracles[i], "CuOracle");
        for (uint256 i = 0; i < t.oracles.length; i++) _requireLeversLive(t.oracles[i], "Index oracle");
        if (c.transferCollateralOracle) _requireLeversLive(c.collateralOracle, "Collateral Oracle");
    }

    /// @dev Prints every router's splits and every CuOracle's parameters, and with EXPECT_PARAMS requires
    ///      `FEE_ROUTER` and live-market routers (not retired `EXTRA_FEE_ROUTERS`) plus every CuOracle
    ///      to equal the expected values
    function _checkParams(Config memory c, Targets memory t) internal view {
        ExpectedParams memory e = c.expected;
        for (uint256 i = 0; i < t.routers.length; i++) {
            ICutoverRouterSplits r = ICutoverRouterSplits(t.routers[i]);
            console.log("FeeRouter", t.routers[i]);
            console.log("  tradeToFundBps / liqToFundBps:", r.tradeToFundBps(), r.liqToFundBps());
            if (e.set && (t.routers[i] == c.feeRouter || _isLiveMarketRouter(c.registry, t.marketIds, t.routers[i]))) {
                require(
                    r.tradeToFundBps() == e.tradeToFundBps && r.liqToFundBps() == e.liqToFundBps,
                    "FeeRouter splits differ from EXPECT_*_TO_FUND_BPS"
                );
            }
        }
        for (uint256 i = 0; i < t.cuOracles.length; i++) {
            ICutoverCuOracleParams o = ICutoverCuOracleParams(t.cuOracles[i]);
            console.log("CuOracle", t.cuOracles[i]);
            console.log("  maxPriceMoveBps / minTimeInterval:", o.maxPriceMoveBps(), o.minTimeInterval());
            console.log("  minCommitRevealDelay / maxCommitAge:", o.minCommitRevealDelay(), o.maxCommitAge());
            console.log("  maxHandoverDriftBps:", o.maxHandoverDriftBps());
            if (e.set) {
                require(o.maxPriceMoveBps() == e.maxPriceMoveBps, "CuOracle maxPriceMoveBps differs");
                require(o.minTimeInterval() == e.minTimeInterval, "CuOracle minTimeInterval differs");
                require(o.minCommitRevealDelay() == e.minCommitRevealDelay, "CuOracle minCommitRevealDelay differs");
                require(o.maxCommitAge() == e.maxCommitAge, "CuOracle maxCommitAge differs");
                if (e.maxHandoverDriftBps != 0) {
                    require(o.maxHandoverDriftBps() == e.maxHandoverDriftBps, "CuOracle maxHandoverDriftBps differs");
                }
            }
        }
    }

    // ------------------------------------------------------------------------------------------
    // State snapshot. MultisigKeyCutover records a fixed enumerated list of critical owner/admin
    // settings on the handed-over contracts when it starts the handovers (not every setting on every
    // contract; stateSnapshot lists what is recorded and what is left out); AcceptMultisigOwnership
    // (before it accepts
    // anything) and VerifyProtocolKeyState recompute it and fail on any difference, naming the
    // setting. The contracts already refuse every owner/admin call from the retiring key while a
    // handover is pending; the snapshot verifies on the deployed state that the fixed set of tracked
    // settings in `stateSnapshot` did not change (it does not automatically cover arbitrary unmodeled
    // levers outside that tracked set).
    // Pause flags (market pause, vault deposit/withdraw pause) are not recorded: they stay usable by
    // the pause guardian and vault admin multisigs during the window for emergencies.
    // Only configuration is recorded, never state that ordinary or permissionless activity moves during
    // the window: no reserves, open interest, funding indices or clocks, cached or published prices and
    // their timestamps, holding fee accumulators, balances, fund reserves or router pending ledgers.
    // A value set lazily by ordinary activity is recorded as its effective value (the vAMM quote token
    // is the registry market's until the first settlement binds it to that same token).
    // ------------------------------------------------------------------------------------------

    /// @dev ERC-1967 implementation slot
    bytes32 internal constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @notice The implementation behind an ERC-1967 proxy
    function implementationOf(address proxy) public view returns (address) {
        return address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT))));
    }

    /// @notice The owner/admin-settable configuration of the handed-over contracts, one entry per
    ///         setting. Sets a contract cannot enumerate are recorded over the addresses and assets
    ///         the scripts know (see below); what lies outside them is not recorded.
    /// @dev Proxies: the ERC-1967 implementation and its code hash (the ClearingHouse's logic, funding,
    ///      liquidation and views modules are immutables of its implementation, so the code hash pins
    ///      them). ClearingHouse: vault, registry, allowlist manager and enforcement, liquidator
    ///      roster, and per market the risk parameters, open interest caps, holding fee rate and
    ///      liquidation price band. vAMMs: bindings, fee and funding parameters, minimum reserves,
    ///      liquidity and the time of the last owner reserve reset (resetReserves; the reserves
    ///      themselves move with every trade). Registry: ClearingHouse, default admin delay,
    ///      `PARAM_ADMIN_ROLE` / parameter admins, and every market's config (pause excluded). Routers:
    ///      bindings, treasury admin and splits. Funds: bindings, payout grantees, and which of the
    ///      routers and of the accounts the scripts name (knownAccounts) may push fees. CuOracles:
    ///      parameters, registry, publisher count, whether ORACLE_PUBLISHER is a publisher (the cutover
    ///      leaves it the only one, so with a count of one this pins the publisher set), the anchor
    ///      publisher and any pending nomination, and whether each asset a market's index or funding
    ///      oracle reads is supported. Index oracles: registry, publisher, `maxAge`s (when exposed), and
    ///      the registration of the same assets. Vault: default admin delay, oracle, ClearingHouse and
    ///      every collateral config (pause flags excluded). Collateral Oracle: the
    ///      `transferCollateralOracle` flag (and target when enabled), the feed, base unit and stale
    ///      period of every collateral symbol, and the sequencer uptime feed.
    ///      Not recorded: non-enumerated / other role holders (e.g., `PAUSE_GUARDIAN_ROLE` and other
    ///      non-snapshotted roles), the allowlisted trader set (not enumerable; ALLOWLIST_MANAGER keeps
    ///      managing it in the window, the owner's path is frozen), a router outside those named that a
    ///      fund accepts, assets no market reads, and every value ordinary activity moves.
    function stateSnapshot(Config memory c, Targets memory t) public view returns (Snapshot memory s) {
        address[] memory tokens = _vaultTokens(c.vault);
        uint256 cap = 22 + 8 * t.marketIds.length + t.routers.length + t.funds.length + t.cuOracles.length
            + t.oracles.length + 2 * tokens.length;
        s.labels = new string[](cap);
        s.values = new bytes32[](cap);
        uint256 n = _putClearingHouse(s, 0, c.clearingHouse);
        for (uint256 i = 0; i < t.marketIds.length; i++) {
            n = _putMarket(s, n, ISnapClearingHouse(c.clearingHouse), c.registry, t.marketIds[i], t.vamms[i]);
        }
        n = _put(s, n, "MarketRegistry clearingHouse", bytes32(uint256(uint160(IMarketRegistry(c.registry).clearingHouse()))));
        n = _put(
            s,
            n,
            "MarketRegistry admin delay & param admin",
            keccak256(
                abi.encode(
                    ICutoverAdminHandover(c.registry).defaultAdminDelay(),
                    _roleHoldersHash(c.registry, keccak256("PARAM_ADMIN_ROLE"))
                )
            )
        );
        n = _put(
            s,
            n,
            "CollateralVault admin delay",
            bytes32(uint256(ICutoverAdminHandover(c.vault).defaultAdminDelay()))
        );
        address[] memory accounts = knownAccounts(c);
        n = _putRoutersAndFunds(s, n, t, accounts);
        n = _putOracles(s, n, t, c.oraclePublisher, marketAssets(c.registry, t));
        n = _put(
            s,
            n,
            "Collateral Oracle transfer expected",
            bytes32(uint256(c.transferCollateralOracle ? 1 : 0))
        );
        if (c.transferCollateralOracle) {
            n = _put(s, n, "Collateral Oracle transfer target", bytes32(uint256(uint160(c.collateralOracle))));
        }
        n = _putCollateral(s, n, c.vault, c.collateralOracle, tokens);
        string[] memory labels = s.labels;
        bytes32[] memory values = s.values;
        assembly {
            mstore(labels, n)
            mstore(values, n)
        }
    }

    function _putClearingHouse(Snapshot memory s, uint256 n, address clearingHouse) private view returns (uint256) {
        ISnapClearingHouse ch = ISnapClearingHouse(clearingHouse);
        address chImpl = implementationOf(clearingHouse);
        n = _put(s, n, "ClearingHouse implementation", bytes32(uint256(uint160(chImpl))));
        n = _put(s, n, "ClearingHouse implementation code (and modules)", chImpl.codehash);
        n = _put(
            s,
            n,
            "ClearingHouse vault/registry/allowlist",
            keccak256(abi.encode(ch.vault(), ch.marketRegistry(), ch.allowlistManager(), ch.allowlistEnforced()))
        );
        return _put(s, n, "ClearingHouse liquidator roster", _liquidatorRosterHash(ch));
    }

    function _putRoutersAndFunds(Snapshot memory s, uint256 n, Targets memory t, address[] memory accounts)
        private
        view
        returns (uint256)
    {
        for (uint256 i = 0; i < t.routers.length; i++) {
            ISnapRouter r = ISnapRouter(t.routers[i]);
            n = _put(
                s,
                n,
                string.concat("FeeRouter ", vm.toString(t.routers[i])),
                keccak256(abi.encode(r.clearinghouse(), r.insuranceFund(), r.treasuryAdmin(), r.tradeToFundBps(), r.liqToFundBps()))
            );
        }
        for (uint256 i = 0; i < t.funds.length; i++) {
            n = _put(s, n, string.concat("InsuranceFund ", vm.toString(t.funds[i])), _fundHash(t.funds[i], t.routers, accounts));
        }
        return n;
    }

    function _putOracles(
        Snapshot memory s,
        uint256 n,
        Targets memory t,
        address publisher,
        bytes32[] memory assets
    ) private view returns (uint256) {
        for (uint256 i = 0; i < t.cuOracles.length; i++) {
            n = _put(
                s, n, string.concat("CuOracle ", vm.toString(t.cuOracles[i])), _cuOracleHash(t.cuOracles[i], publisher, assets)
            );
        }
        for (uint256 i = 0; i < t.oracles.length; i++) {
            n = _put(
                s,
                n,
                string.concat("Index oracle ", vm.toString(t.oracles[i])),
                keccak256(
                    abi.encode(
                        _registryOf(t.oracles[i]),
                        indexPublisherOf(t.oracles[i]),
                        _registeredFlags(t.oracles[i], assets),
                        _maxAgeOf(t.oracles[i])
                    )
                )
            );
        }
        return n;
    }

    function _maxAgeOf(address target) private view returns (uint256) {
        (bool ok, bytes memory ret) = target.staticcall(abi.encodeWithSignature("maxAge()"));
        return ok && ret.length >= 32 ? abi.decode(ret, (uint256)) : 0;
    }

    function _cuOracleHash(address cuOracle, address publisher, bytes32[] memory assets)
        private
        view
        returns (bytes32)
    {
        ISnapCuOracle o = ISnapCuOracle(cuOracle);
        bytes memory supported = new bytes(assets.length);
        for (uint256 i = 0; i < assets.length; i++) {
            if (o.supportedAssets(assets[i])) supported[i] = 0x01;
        }
        return keccak256(
            abi.encode(
                o.maxPriceMoveBps(),
                o.minTimeInterval(),
                o.minCommitRevealDelay(),
                o.maxCommitAge(),
                _registryOf(cuOracle),
                _publisherCount(cuOracle),
                o.allowedRoles(publisher),
                supported,
                o.anchorPublisher(),
                o.pendingAnchorPublisher(),
                o.maxHandoverDriftBps()
            )
        );
    }

    /// @dev Whether `oracle` registers each asset (MultiAssetOracle.registeredAssets); 0x02 for every
    ///      asset of an oracle without that getter.
    function _registeredFlags(address oracle, bytes32[] memory assets) private view returns (bytes memory flags) {
        flags = new bytes(assets.length);
        for (uint256 i = 0; i < assets.length; i++) {
            try ISnapAssetOracle(oracle).registeredAssets(assets[i]) returns (bool registered) {
                if (registered) flags[i] = 0x01;
            } catch {
                flags[i] = 0x02;
            }
        }
    }

    /// @notice Every account the scripts name: the retiring and incoming keys, the retired publishers
    ///         and liquidators, and the core contracts. The snapshot records which of them each fund
    ///         accepts as a fee router.
    function knownAccounts(Config memory c) public pure returns (address[] memory list) {
        list = new address[](15 + c.oldOraclePublishers.length + c.oldLiquidators.length);
        list[0] = c.oldAdmin;
        list[1] = c.mainAdmin;
        list[2] = c.oracleAdmin;
        list[3] = c.riskParamAdmin;
        list[4] = c.pauseGuardian;
        list[5] = c.treasury;
        list[6] = c.oraclePublisher;
        list[7] = c.oldOraclePublisher;
        list[8] = c.oldLiquidator;
        list[9] = c.newLiquidator;
        list[10] = c.allowlistManager;
        list[11] = c.clearingHouse;
        list[12] = c.vault;
        list[13] = c.registry;
        list[14] = c.anchorPublisher;
        uint256 k = 15;
        for (uint256 i = 0; i < c.oldOraclePublishers.length; i++) list[k++] = c.oldOraclePublishers[i];
        for (uint256 i = 0; i < c.oldLiquidators.length; i++) list[k++] = c.oldLiquidators[i];
    }

    /// @notice The asset every market's index oracle and its vAMM's funding oracle read (indexSource),
    ///         in market order (an asset may repeat).
    function marketAssets(address registry, Targets memory t) public view returns (bytes32[] memory assets) {
        assets = new bytes32[](2 * t.marketIds.length);
        for (uint256 i = 0; i < t.marketIds.length; i++) {
            (, assets[2 * i]) = ICutoverIndexSource(IMarketRegistry(registry).getMarket(t.marketIds[i]).oracle).indexSource();
            (, assets[2 * i + 1]) = ICutoverIndexSource(ISnapVamm(t.vamms[i]).oracle()).indexSource();
        }
    }

    function _putCollateral(Snapshot memory s, uint256 n, address vault, address collateralOracle, address[] memory tokens)
        private
        view
        returns (uint256)
    {
        ISnapVault v = ISnapVault(vault);
        n = _put(s, n, "CollateralVault oracle/clearinghouse", keccak256(abi.encode(v.oracle(), v.clearinghouse())));
        ISnapCollateralOracle co = ISnapCollateralOracle(collateralOracle);
        n = _put(s, n, "Collateral Oracle sequencer uptime feed", bytes32(uint256(uint160(co.sequencerUptimeFeed()))));
        for (uint256 i = 0; i < tokens.length; i++) {
            ISnapVault.CollateralConfig memory cfg = v.getConfig(tokens[i]);
            n = _put(
                s,
                n,
                string.concat("CollateralVault collateral ", vm.toString(tokens[i])),
                keccak256(
                    abi.encode(
                        cfg.token, cfg.baseUnit, cfg.haircutBps, cfg.liqIncentiveBps, cfg.cap, cfg.accountCap, cfg.enabled, cfg.oracleSymbol
                    )
                )
            );
            n = _put(
                s,
                n,
                string.concat("Collateral Oracle feed ", cfg.oracleSymbol),
                keccak256(
                    abi.encode(
                        co.priceFeeds(cfg.oracleSymbol), co.baseUnits(cfg.oracleSymbol), co.priceStalePeriods(cfg.oracleSymbol)
                    )
                )
            );
        }
        return n;
    }

    /// @notice Requires every proxy and ClearingHouse module to be the pinned build, and the state to
    ///         equal the snapshot MultisigKeyCutover recorded. Reverts naming the first setting that
    ///         differs.
    function requireSnapshotUnchanged(Config memory c, Targets memory t) public view {
        _requireExpectedImplementations(c, t);
        require(
            c.snapshot.labels.length != 0,
            "cutover snapshot missing: pass the file MultisigKeyCutover wrote (CUTOVER_SNAPSHOT)"
        );
        Snapshot memory current = stateSnapshot(c, t);
        require(
            current.labels.length == c.snapshot.labels.length && c.snapshot.values.length == c.snapshot.labels.length,
            "cutover snapshot: the recorded contract or market set changed"
        );
        for (uint256 i = 0; i < current.labels.length; i++) {
            require(
                keccak256(bytes(current.labels[i])) == keccak256(bytes(c.snapshot.labels[i])),
                string.concat("cutover snapshot: setting set differs at ", c.snapshot.labels[i])
            );
            require(
                current.values[i] == c.snapshot.values[i],
                string.concat("cutover snapshot: changed since the cutover: ", current.labels[i])
            );
        }
        console.log("Cutover snapshot matches:", current.labels.length, "settings");
    }

    /// @notice The ClearingHouse proxy's implementation modules: logic, funding, liquidation and views
    function clearingHouseModules(address clearingHouse)
        public
        view
        returns (address logic, address funding, address liquidation, address views)
    {
        try ICutoverClearingHouseModules(clearingHouse).modules() returns (address l, address f, address q) {
            (logic, funding, liquidation) = (l, f, q);
        } catch {
            revert("ClearingHouse implementation does not report its modules: upgrade to the audited build first");
        }
        views = ICutoverLogicModules(logic).viewsModule();
    }

    /// @dev The ClearingHouse proxy, every vAMM proxy and every ClearingHouse module run the pinned
    ///      build: same address and same runtime code hash. Every pin is required, so a contract swapped
    ///      in before the cutover cannot become the snapshot's reference.
    function _requireExpectedImplementations(Config memory c, Targets memory t) internal view {
        ImplementationPins memory p = c.pins;
        _requirePin(implementationOf(c.clearingHouse), p.chImpl, p.chImplCodehash, "EXPECT_CH_IMPL", "ClearingHouse implementation");
        (address logic, address funding, address liquidation, address views) = clearingHouseModules(c.clearingHouse);
        _requirePin(logic, p.logic, p.logicCodehash, "EXPECT_CH_LOGIC", "ClearingHouse logic module");
        _requirePin(funding, p.funding, p.fundingCodehash, "EXPECT_CH_FUNDING", "ClearingHouse funding module");
        _requirePin(liquidation, p.liquidation, p.liquidationCodehash, "EXPECT_CH_LIQUIDATION", "ClearingHouse liquidation module");
        _requirePin(views, p.views, p.viewsCodehash, "EXPECT_CH_VIEWS", "ClearingHouse views module");
        require(
            p.vammImpls.length != 0 && p.vammImpls.length == p.vammImplCodehashes.length,
            "EXPECT_VAMM_IMPL and EXPECT_VAMM_IMPL_CODEHASH must list the audited vAMM implementations pairwise"
        );
        for (uint256 i = 0; i < t.vamms.length; i++) {
            address impl = implementationOf(t.vamms[i]);
            uint256 k;
            while (k < p.vammImpls.length && p.vammImpls[k] != impl) k++;
            require(k < p.vammImpls.length, string.concat("vAMM implementation != EXPECT_VAMM_IMPL: ", vm.toString(t.vamms[i])));
            _requirePin(impl, p.vammImpls[k], p.vammImplCodehashes[k], "EXPECT_VAMM_IMPL", "vAMM implementation");
        }
    }

    function _requirePin(address actual, address expected, bytes32 codehash, string memory env, string memory what)
        private
        view
    {
        require(
            expected != address(0) && codehash != bytes32(0),
            string.concat(env, " and ", env, "_CODEHASH must be set to the audited build")
        );
        require(actual == expected, string.concat(what, " != ", env));
        require(actual.codehash == codehash, string.concat(what, " code hash != ", env, "_CODEHASH"));
    }

    /// @notice Writes a snapshot to `path` as JSON (chainId, labels, values).
    function writeSnapshot(Snapshot memory s, string memory path) public {
        string memory obj = "cutoverSnapshot";
        vm.serializeUint(obj, "chainId", block.chainid);
        vm.serializeString(obj, "labels", s.labels);
        string memory json = vm.serializeBytes32(obj, "values", s.values);
        vm.writeJson(json, path);
        console.log("Cutover snapshot written:", path);
    }

    /// @notice Reads a snapshot written by writeSnapshot; it must have been taken on this chain.
    function readSnapshot(string memory path) public view returns (Snapshot memory s) {
        require(vm.exists(path), string.concat("cutover snapshot not found: ", path));
        string memory json = vm.readFile(path);
        require(vm.parseJsonUint(json, ".chainId") == block.chainid, "cutover snapshot is for another chain");
        s.labels = vm.parseJsonStringArray(json, ".labels");
        s.values = vm.parseJsonBytes32Array(json, ".values");
    }

    /// @notice Collects handover-instance pins (handoverNonce for Ownable targets; pending/schedule
    ///         for AdminHandoverRules targets) separately from the immutable stateSnapshot.
    function collectHandoverPins(Config memory c, Targets memory t) public view returns (HandoverPin[] memory pins) {
        uint256 cap = 4 + t.routers.length + t.funds.length + t.vamms.length + t.cuOracles.length + t.oracles.length;
        pins = new HandoverPin[](cap);
        uint256 n;
        pins[n++] = _ownablePin(c.clearingHouse);
        for (uint256 i = 0; i < t.routers.length; i++) pins[n++] = _ownablePin(t.routers[i]);
        for (uint256 i = 0; i < t.funds.length; i++) pins[n++] = _ownablePin(t.funds[i]);
        for (uint256 i = 0; i < t.vamms.length; i++) pins[n++] = _ownablePin(t.vamms[i]);
        for (uint256 i = 0; i < t.cuOracles.length; i++) pins[n++] = _ownablePin(t.cuOracles[i]);
        for (uint256 i = 0; i < t.oracles.length; i++) pins[n++] = _ownablePin(t.oracles[i]);
        if (c.transferCollateralOracle) pins[n++] = _ownablePin(c.collateralOracle);
        pins[n++] = _adminPin(c.registry);
        pins[n++] = _adminPin(c.vault);
        assembly {
            mstore(pins, n)
        }
    }

    function _ownablePin(address target) private view returns (HandoverPin memory p) {
        p.target = target;
        if (ICutoverPendingOwner(target).pendingOwner() == address(0)) return p;
        p.nonce = ICutoverHandover(target).handoverNonce();
    }

    function _adminPin(address target) private view returns (HandoverPin memory p) {
        p.target = target;
        p.isAdmin = true;
        (p.pendingAdmin, p.schedule) = ICutoverAdminHandover(target).pendingDefaultAdmin();
    }

    /// @notice Writes handover-instance pins to `path` as JSON (separate from stateSnapshot).
    function writeHandoverPins(HandoverPin[] memory pins, string memory path) public {
        uint256 n = pins.length;
        address[] memory targets = new address[](n);
        bool[] memory isAdmins = new bool[](n);
        uint256[] memory nonces = new uint256[](n);
        address[] memory pendingAdmins = new address[](n);
        uint256[] memory schedules = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            targets[i] = pins[i].target;
            isAdmins[i] = pins[i].isAdmin;
            nonces[i] = pins[i].nonce;
            pendingAdmins[i] = pins[i].pendingAdmin;
            schedules[i] = pins[i].schedule;
        }
        string memory obj = "handoverPins";
        vm.serializeUint(obj, "chainId", block.chainid);
        vm.serializeAddress(obj, "targets", targets);
        vm.serializeBool(obj, "isAdmin", isAdmins);
        vm.serializeUint(obj, "nonces", nonces);
        vm.serializeAddress(obj, "pendingAdmins", pendingAdmins);
        string memory json = vm.serializeUint(obj, "schedules", schedules);
        vm.writeJson(json, path);
        console.log("Handover pins written:", path);
    }

    /// @notice Reads handover-instance pins written by writeHandoverPins.
    function readHandoverPins(string memory path) public view returns (HandoverPin[] memory pins) {
        require(vm.exists(path), string.concat("handover pins not found: ", path));
        string memory json = vm.readFile(path);
        require(vm.parseJsonUint(json, ".chainId") == block.chainid, "handover pins are for another chain");
        address[] memory targets = vm.parseJsonAddressArray(json, ".targets");
        bool[] memory isAdmins = vm.parseJsonBoolArray(json, ".isAdmin");
        uint256[] memory nonces = vm.parseJsonUintArray(json, ".nonces");
        address[] memory pendingAdmins = vm.parseJsonAddressArray(json, ".pendingAdmins");
        uint256[] memory schedules = vm.parseJsonUintArray(json, ".schedules");
        uint256 n = targets.length;
        require(n != 0, "handover pins empty");
        require(
            isAdmins.length == n && nonces.length == n && pendingAdmins.length == n && schedules.length == n,
            "handover pins malformed"
        );
        pins = new HandoverPin[](n);
        for (uint256 i = 0; i < n; i++) {
            require(nonces[i] <= type(uint96).max && schedules[i] <= type(uint48).max, "handover pin overflow");
            pins[i] = HandoverPin({
                target: targets[i],
                isAdmin: isAdmins[i],
                nonce: uint96(nonces[i]),
                pendingAdmin: pendingAdmins[i],
                schedule: uint48(schedules[i])
            });
        }
    }

    /// @dev A market's entries: its ClearingHouse and registry settings, its vAMM's implementation and
    ///      config, and the publisher its index names
    function _putMarket(Snapshot memory s, uint256 n, ISnapClearingHouse ch, address registry, bytes32 id, address vamm)
        private
        view
        returns (uint256)
    {
        string memory mid = vm.toString(id);
        n = _put(s, n, string.concat("ClearingHouse market ", mid), _chMarketHash(ch, id));
        n = _put(s, n, string.concat("MarketRegistry market ", mid), _registryMarketHash(registry, id));
        address vImpl = implementationOf(vamm);
        string memory va = vm.toString(vamm);
        n = _put(s, n, string.concat("vAMM ", va, " implementation"), bytes32(uint256(uint160(vImpl))));
        n = _put(s, n, string.concat("vAMM ", va, " implementation code"), vImpl.codehash);
        n = _put(
            s, n, string.concat("vAMM ", va, " config"), _vammHash(vamm, IMarketRegistry(registry).getMarket(id).quoteToken)
        );
        return _put(s, n, string.concat("Index source ", mid), _indexSourceHash(registry, id, vamm));
    }

    function _put(Snapshot memory s, uint256 n, string memory label, bytes32 value) private pure returns (uint256) {
        s.labels[n] = label;
        s.values[n] = value;
        return n + 1;
    }

    function _liquidatorRosterHash(ISnapClearingHouse ch) private view returns (bytes32) {
        uint256 count = ch.whitelistedLiquidatorCount();
        address[] memory list = new address[](count);
        for (uint256 i = 0; i < count; i++) list[i] = ch.whitelistedLiquidatorAt(i);
        return keccak256(abi.encode(list));
    }

    function _roleHoldersHash(address target, bytes32 role) private view returns (bytes32) {
        ICutoverRoles ac = ICutoverRoles(target);
        uint256 count = _roleMemberCount(ac, role);
        address[] memory list = new address[](count);
        for (uint256 i = 0; i < count; i++) list[i] = ac.getRoleMember(role, i);
        return keccak256(abi.encode(list));
    }

    function _chMarketHash(ISnapClearingHouse ch, bytes32 id) private view returns (bytes32) {
        (uint256 imr, uint256 mmr, uint256 pen, uint256 penCap, uint256 maxSize, uint256 minSize) = ch.marketRiskParams(id);
        (uint128 gross, uint128 net) = ch.openInterestCaps(id);
        (uint256 holdingRate,,) = ch.holdingFees(id);
        return keccak256(
            abi.encode(imr, mmr, pen, penCap, maxSize, minSize, gross, net, holdingRate, ch.liquidationPriceBandBps(id))
        );
    }

    function _registryMarketHash(address registry, bytes32 id) private view returns (bytes32) {
        IMarketRegistry.Market memory m = IMarketRegistry(registry).getMarket(id);
        return keccak256(
            abi.encode(m.vamm, m.feeBps, m.oracle, m.feeRouter, m.insuranceFund, m.baseAsset, m.quoteToken, m.baseUnit)
        );
    }

    /// @dev The publisher and asset the market's index and its vAMM's funding oracle name
    function _indexSourceHash(address registry, bytes32 id, address vamm) private view returns (bytes32) {
        address a = IMarketRegistry(registry).getMarket(id).oracle;
        address b = ISnapVamm(vamm).oracle();
        (address pa, bytes32 aa) = ICutoverIndexSource(a).indexSource();
        (address pb, bytes32 ab) = ICutoverIndexSource(b).indexSource();
        return keccak256(abi.encode(pa, aa, pb, ab));
    }

    /// @dev Configuration only. The quote token is the effective one: the registry market's while the
    ///      vAMM has none bound, since the first ordinary funding settlement binds it to exactly that
    ///      (requireConsistent refuses any other binding). Reserves, open interest, funding indices,
    ///      funding clocks and the cached index move with ordinary trading and are not recorded.
    function _vammHash(address vamm, address marketQuoteToken) private view returns (bytes32) {
        ISnapVamm v = ISnapVamm(vamm);
        address quote = v.quoteToken();
        if (quote == address(0)) quote = marketQuoteToken;
        return keccak256(
            abi.encode(
                v.clearinghouse(),
                v.registry(),
                v.oracle(),
                quote,
                v.feeBps(),
                v.frMaxBpsPerHour(),
                v.kFundingX18(),
                v.minReserveBase(),
                v.minReserveQuote(),
                v.getLiquidity(),
                v.lastResetTimestamp()
            )
        );
    }

    function _fundHash(address fund, address[] memory routers, address[] memory accounts)
        private
        view
        returns (bytes32)
    {
        ISnapFund f = ISnapFund(fund);
        uint256 count = f.authorizedCount();
        address[] memory grantees = new address[](count);
        for (uint256 i = 0; i < count; i++) grantees[i] = f.authorizedAt(i);
        bool[] memory pushers = new bool[](routers.length);
        for (uint256 i = 0; i < routers.length; i++) pushers[i] = f.isRouter(routers[i]);
        bool[] memory accountPushers = new bool[](accounts.length);
        for (uint256 i = 0; i < accounts.length; i++) accountPushers[i] = f.isRouter(accounts[i]);
        return keccak256(
            abi.encode(f.clearinghouse(), f.quoteToken(), grantees, pushers, _sortedSubset(accounts, accountPushers))
        );
    }

    /// @dev The distinct accounts whose flag is set, in ascending order, so the value does not depend
    ///      on how many of the known accounts a script names or in which order.
    function _sortedSubset(address[] memory accounts, bool[] memory flags) private pure returns (address[] memory out) {
        out = new address[](accounts.length);
        uint256 n;
        for (uint256 i = 0; i < accounts.length; i++) {
            if (!flags[i]) continue;
            address a = accounts[i];
            uint256 j = 0;
            while (j < n && out[j] < a) j++;
            if (j < n && out[j] == a) continue;
            for (uint256 k = n; k > j; k--) out[k] = out[k - 1];
            out[j] = a;
            n++;
        }
        _truncate(out, n);
    }

    /// @dev The vault's registered collateral tokens (registeredTokens has no length getter)
    function _vaultTokens(address vault) private view returns (address[] memory list) {
        list = new address[](64);
        uint256 n;
        for (; n < 64; n++) {
            try ISnapVault(vault).registeredTokens(n) returns (address token) {
                list[n] = token;
            } catch {
                break;
            }
        }
        require(n < 64, "too many collateral tokens to snapshot");
        _truncate(list, n);
    }

    function _registryOf(address oracle) private view returns (address) {
        try ICutoverOracleRegistry(oracle).marketRegistry() returns (address r) {
            return r;
        } catch {
            return address(0);
        }
    }

    function _publisherCount(address cuOracle) private view returns (uint256) {
        try ISnapCuOracle(cuOracle).publisherCount() returns (uint256 count) {
            return count;
        } catch {
            return type(uint256).max;
        }
    }

    /// @notice The publisher of an index oracle (MultiAssetOracle / UpdatableETHOracle), zero when it
    ///         has none
    function indexPublisherOf(address oracle) public view returns (address) {
        try ICutoverIndexPublisher(oracle).publisher() returns (address p) {
            return p;
        } catch {
            return address(0);
        }
    }

    /// @dev Every index oracle with a publisher publishes through ORACLE_PUBLISHER: its prices keep
    ///      flowing while the owner levers are frozen, and the retiring key cannot publish
    function _requireIndexPublishers(Targets memory t, address publisher) internal view {
        for (uint256 i = 0; i < t.oracles.length; i++) {
            try ICutoverIndexPublisher(t.oracles[i]).publisher() returns (address p) {
                require(p == publisher, "Index oracle: publisher is not ORACLE_PUBLISHER");
            } catch {}
        }
    }

    /// @dev Every market's index (the registry's oracle and the vAMM's funding oracle) is readable
    ///      now, so no market goes into the handover with a stale price
    function _requireIndexesReadable(Config memory c, Targets memory t) internal view {
        for (uint256 i = 0; i < t.marketIds.length; i++) {
            IMarketRegistry.Market memory m = IMarketRegistry(c.registry).getMarket(t.marketIds[i]);
            address[2] memory indexes = [m.oracle, ICutoverVammOracle(m.vamm).oracle()];
            for (uint256 k = 0; k < 2; k++) {
                try ICutoverIndexPrice(indexes[k]).getPrice() returns (uint256 price) {
                    require(price != 0, "market index reads zero: publish a fresh price first");
                } catch {
                    revert("market index not readable: publish a fresh price first");
                }
            }
        }
    }

    /// @dev Owned by `newOwner`, or pending to it
    function _ownedOrPending(address target, address newOwner) internal view returns (bool) {
        if (ICutoverOwnable(target).owner() == newOwner) return true;
        try ICutoverPendingOwner(target).pendingOwner() returns (address p) {
            return p == newOwner;
        } catch {
            return false;
        }
    }

    function _requireNonZero(address value, string memory name) internal pure {
        require(value != address(0), string.concat(name, " not set"));
    }

    function _addUnique(address[] memory list, uint256 n, address a) internal pure returns (uint256) {
        if (a == address(0)) return n;
        for (uint256 i = 0; i < n; i++) {
            if (list[i] == a) return n;
        }
        list[n] = a;
        return n + 1;
    }

    function _truncate(address[] memory list, uint256 n) internal pure {
        assembly {
            mstore(list, n)
        }
    }
}
