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
///      freeze while a transfer is pending, and the transfer cannot be cancelled for a week
interface ICutoverHandover {
    function handoverStartedAt() external view returns (uint256);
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
}

interface ICutoverOracleRegistry {
    function marketRegistry() external view returns (address);
}

interface ICutoverVammBindings {
    function registry() external view returns (address);
    function clearinghouse() external view returns (address);
}

/// @notice Shared configuration and discovery for MultisigKeyCutover, AcceptMultisigOwnership and
///         VerifyProtocolKeyState.
/// @dev Everything a market depends on is read from the registry itself, never from a hand-written
///      list: the market ids come from MarketRegistry.marketIds (so a market cannot be left out),
///      and for each market its vAMM, its fee router, its insurance fund and the owned contracts
///      behind its index oracle (the registry's oracle and the vAMM's funding oracle, resolving
///      CuOracleAdapter and MultiAssetOracleAdapter to the oracle they read). The env FEE_ROUTER,
///      INSURANCE_FUND and CU_ORACLE are added to the same sets, so the three scripts hand over,
///      accept and check one identical set.
///      Each script reads the environment once into a Config (loadConfig) and runs from it
///      (execute), so tests can run the scripts' whole logic from an explicit Config.
abstract contract CutoverBase is Script {
    /// @notice Everything the three scripts read from the environment.
    struct Config {
        // Keys
        address oldAdmin;
        address mainAdmin;
        address oracleAdmin;
        address riskParamAdmin;
        address pauseGuardian;
        address treasury;
        address oraclePublisher;
        address oldOraclePublisher;
        address[] oldOraclePublishers;
        address oldLiquidator;
        /// @dev Every other liquidator the retiring key ever whitelisted (from the ClearingHouse's
        ///      LiquidatorWhitelisted events). The ClearingHouse roster only lists liquidators whitelisted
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
    }

    /// @notice Router splits and CuOracle parameters to require on acceptance and verification. With
    ///         EXPECT_PARAMS=true every value is read from the environment and required on every router
    ///         and CuOracle; otherwise they are only printed for the signers to compare.
    struct ExpectedParams {
        bool set;
        uint256 tradeToFundBps;
        uint256 liqToFundBps;
        uint256 maxPriceMoveBps;
        uint256 minTimeInterval;
        uint256 minCommitRevealDelay;
        uint256 maxCommitAge;
    }

    /// @notice Every contract the cutover hands over, besides the registry, the vault, the
    ///         ClearingHouse and the collateral Oracle.
    struct Targets {
        bytes32[] marketIds;
        address[] vamms;
        address[] routers;
        address[] funds;
        /// @dev Owned index oracles other than CuOracles (MultiAssetOracle, UpdatableETHOracle, ...)
        address[] oracles;
        /// @dev CuOracles: owned, and with a publisher roster
        address[] cuOracles;
    }

    /// @dev How many adapters an index oracle may be wrapped in before the chain is refused
    uint256 internal constant MAX_ORACLE_DEPTH = 4;

    /// @notice Reads every variable the scripts use. Each script then checks the ones it requires.
    /// @param broadcaster Default for OLD_ADMIN (MultisigKeyCutover: the key running it). The acceptance
    ///        and verification scripts pass zero, so OLD_ADMIN must be named for them.
    function loadConfig(address broadcaster) public view returns (Config memory c) {
        c.oldAdmin = vm.envOr("OLD_ADMIN", broadcaster);
        c.mainAdmin = vm.envOr("MAIN_ADMIN_MULTISIG", address(0));
        c.oracleAdmin = vm.envOr("ORACLE_ADMIN_MULTISIG", address(0));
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
        }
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
    ///         INSURANCE_FUND and CU_ORACLE.
    function cutoverTargets(Config memory c) public view returns (Targets memory t) {
        t.marketIds = registryMarketIds(c.registry, c.listedMarketIds);
        uint256 n = t.marketIds.length;

        t.vamms = new address[](n);
        t.routers = new address[](n + 1);
        t.funds = new address[](n + 1);
        // Two index oracles per market (registry and vAMM), each resolving to at most one owned contract
        t.oracles = new address[](2 * n);
        t.cuOracles = new address[](2 * n + 1);
        uint256 routers = _addUnique(t.routers, 0, c.feeRouter);
        uint256 funds = _addUnique(t.funds, 0, c.insuranceFund);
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
                (address owned, bool isCu) = resolveOwnedOracle(indexOracles[k], c.ownerlessOracles);
                if (owned == address(0)) continue;
                if (isCu) cuOracles = _addUnique(t.cuOracles, cuOracles, owned);
                else oracles = _addUnique(t.oracles, oracles, owned);
            }
        }
        _truncate(t.routers, routers);
        _truncate(t.funds, funds);
        _truncate(t.oracles, oracles);
        _truncate(t.cuOracles, cuOracles);
    }

    /// @notice The owned contract that controls an index oracle's price.
    /// @dev An oracle that answers owner() is the owned contract itself. A CuOracleAdapter or
    ///      MultiAssetOracleAdapter has no owner and reads another oracle, which is resolved in turn. An
    ///      oracle that has neither an owner nor a known underlying oracle fails the run unless it is
    ///      listed in OWNERLESS_ORACLES: the operator then states that nobody can change its price, and
    ///      `owned` is zero.
    /// @return owned The owned oracle, or zero for a listed ownerless oracle
    /// @return isCu Whether `owned` is a CuOracle (it also has a publisher roster to retire)
    function resolveOwnedOracle(address oracle, address[] memory ownerless)
        public
        view
        returns (address owned, bool isCu)
    {
        address current = oracle;
        for (uint256 depth = 0; depth < MAX_ORACLE_DEPTH; depth++) {
            require(current.code.length != 0, "index oracle has no code");
            try ICutoverOwnable(current).owner() returns (address) {
                try ICutoverCuOracleProbe(current).allowedRoles(address(0)) returns (bool) {
                    isCu = true;
                } catch {}
                return (current, isCu);
            } catch {}
            address next;
            try ICutoverCuOracleAdapter(current).cuOracle() returns (address u) {
                next = u;
            } catch {
                try ICutoverMultiAssetAdapter(current).oracle() returns (address u) {
                    next = u;
                } catch {}
            }
            if (next == address(0)) {
                for (uint256 i = 0; i < ownerless.length; i++) {
                    if (ownerless[i] == current) return (address(0), false);
                }
                revert("index oracle has no owner and no known underlying oracle: list it in OWNERLESS_ORACLES");
            }
            current = next;
        }
        revert("index oracle adapter chain too deep");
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

    /// @notice Refuses a contract set that does not agree with itself, before any script acts on it.
    /// @dev Every address must hold code; the registry, ClearingHouse and vault must name each other;
    ///      the vault must price through COLLATERAL_ORACLE; every market's router and fund must belong
    ///      together and to this ClearingHouse, and its vAMM to this registry and ClearingHouse; every
    ///      CuOracle or MultiAssetOracle found behind an index must name this registry; and FEE_ROUTER,
    ///      INSURANCE_FUND and CU_ORACLE (unless zero) must be a router, a fund and a CuOracle of those
    ///      markets. An address set that a decoy deployed at a stale default could satisfy would have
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
            if (m.feeRouter == c.feeRouter) routerFound = true;
            if (m.insuranceFund == c.insuranceFund) fundFound = true;
        }
        require(routerFound, "FEE_ROUTER is not a market router");
        require(fundFound, "INSURANCE_FUND is not a market fund");

        bool cuFound = c.cuOracle == address(0);
        for (uint256 i = 0; i < t.cuOracles.length; i++) {
            _requireOracleNamesRegistry(t.cuOracles[i], c.registry);
            if (t.cuOracles[i] == c.cuOracle && _readByAMarket(c, t, c.cuOracle)) cuFound = true;
        }
        require(cuFound, "CU_ORACLE is not read by any market");
        for (uint256 i = 0; i < t.oracles.length; i++) _requireOracleNamesRegistry(t.oracles[i], c.registry);
    }

    /// @dev Whether some market's index resolves to `owned`
    function _readByAMarket(Config memory c, Targets memory t, address owned) private view returns (bool) {
        for (uint256 i = 0; i < t.marketIds.length; i++) {
            IMarketRegistry.Market memory m = IMarketRegistry(c.registry).getMarket(t.marketIds[i]);
            (address a,) = resolveOwnedOracle(m.oracle, c.ownerlessOracles);
            (address b,) = resolveOwnedOracle(ICutoverVammOracle(m.vamm).oracle(), c.ownerlessOracles);
            if (a == owned || b == owned) return true;
        }
        return false;
    }

    /// @dev A CuOracle / MultiAssetOracle that names a registry must name this one (an oracle that does
    ///      not expose marketRegistry() is not checked)
    function _requireOracleNamesRegistry(address oracle, address registry) private view {
        try ICutoverOracleRegistry(oracle).marketRegistry() returns (address named) {
            require(named == address(0) || named == registry, "index oracle names another registry");
        } catch {}
    }

    function _requireCode(address target, string memory name) private view {
        require(target != address(0), string.concat(name, " not set"));
        require(target.code.length != 0, string.concat(name, " has no code"));
    }

    // ------------------------------------------------------------------------------------------
    // What the retiring key granted to other addresses. Each set is read from the contract's own
    // enumeration, so a grantee nobody told the scripts about is still found. The sweeps are sent by
    // the current owner / role admin: MultisigKeyCutover sweeps before the handover, and
    // AcceptMultisigOwnership sweeps again once the multisig holds the authority, since the old key
    // keeps it until then. VerifyProtocolKeyState fails on any grantee left.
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

    /// @dev Only the ClearingHouse may request payouts from `fund`
    function _requireFundGrantees(address fund, address clearingHouse) internal view {
        ICutoverFundGrants f = ICutoverFundGrants(fund);
        require(
            _fundGranteeCount(f) == 1 && f.isAuthorized(clearingHouse), "InsuranceFund: unexpected payout grantee"
        );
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
            if (r == address(0) || r == publisher) continue;
            require(!o.allowedRoles(r), "CuOracle: retired publisher still authorized");
        }
        try o.publisherCount() returns (uint256 count) {
            require(count == 1, "CuOracle: unexpected extra publisher");
        } catch {
            console.log("NOTE: this CuOracle does not count publishers; the roster must be complete.");
        }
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

    /// @dev While `target` is pending to `newOwner`, the retiring key can neither change it nor cancel
    ///      the transfer (HandoverOwnable), so what `newOwner` accepts is what the cutover handed over.
    ///      Refuses a contract without that freeze: the retiring key could change it during the window.
    function _requireFrozenHandover(address target, address newOwner, string memory label) internal view {
        if (ICutoverOwnable(target).owner() == newOwner) return;
        try ICutoverHandover(target).handoverStartedAt() returns (uint256 startedAt) {
            require(startedAt != 0, string.concat(label, ": no handover pending"));
        } catch {
            revert(string.concat(label, ": owner levers do not freeze during the handover; redeploy it"));
        }
    }

    /// @dev Prints every router's splits and every CuOracle's parameters, and with EXPECT_PARAMS requires
    ///      them to equal the expected values
    function _checkParams(Config memory c, Targets memory t) internal view {
        ExpectedParams memory e = c.expected;
        for (uint256 i = 0; i < t.routers.length; i++) {
            ICutoverRouterSplits r = ICutoverRouterSplits(t.routers[i]);
            console.log("FeeRouter", t.routers[i]);
            console.log("  tradeToFundBps / liqToFundBps:", r.tradeToFundBps(), r.liqToFundBps());
            if (e.set) {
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
            if (e.set) {
                require(o.maxPriceMoveBps() == e.maxPriceMoveBps, "CuOracle maxPriceMoveBps differs");
                require(o.minTimeInterval() == e.minTimeInterval, "CuOracle minTimeInterval differs");
                require(o.minCommitRevealDelay() == e.minCommitRevealDelay, "CuOracle minCommitRevealDelay differs");
                require(o.maxCommitAge() == e.maxCommitAge, "CuOracle maxCommitAge differs");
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
