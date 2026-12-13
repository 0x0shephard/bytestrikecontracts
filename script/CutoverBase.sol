// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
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

interface ICutoverRoles {
    function hasRole(bytes32 role, address account) external view returns (bool);
    function revokeRole(bytes32 role, address account) external;
    function getRoleMemberCount(bytes32 role) external view returns (uint256);
    function getRoleMember(bytes32 role, uint256 index) external view returns (address);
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
    address internal constant DEFAULT_CLEARING_HOUSE = 0xDf4DDD4019097B335dD507f916984A1A53E40a0d;
    address internal constant DEFAULT_VAULT = 0x44345dFCD97973329A88aaE8c1432ea90525Ed13;
    address internal constant DEFAULT_REGISTRY = 0x236b75D39203506ee3180Ef2E1c7460a188C43c6;
    address internal constant DEFAULT_FEE_ROUTER = 0xBCEA366b30eb1dcAC6968AECcc215E8797553a5e;
    address internal constant DEFAULT_INSURANCE_FUND = 0x132Ba3d3073FDa7440fb0594210C47eC19087eaD;
    address internal constant DEFAULT_CU_ORACLE = 0x97f557594bA32e51c0eA215B1886111F24E957af;
    address internal constant DEFAULT_COLLATERAL_ORACLE = 0x27F4970bd037c09440823755657c5fcF107532ae;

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
    /// @param broadcaster Default for OLD_ADMIN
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
        c.newLiquidator = vm.envOr("NEW_LIQUIDATOR", address(0));
        c.allowlistManager = vm.envOr("ALLOWLIST_MANAGER", address(0));

        c.clearingHouse = vm.envOr("CLEARING_HOUSE", DEFAULT_CLEARING_HOUSE);
        c.vault = vm.envOr("COLLATERAL_VAULT", DEFAULT_VAULT);
        c.registry = vm.envOr("MARKET_REGISTRY", DEFAULT_REGISTRY);
        c.feeRouter = vm.envOr("FEE_ROUTER", DEFAULT_FEE_ROUTER);
        c.insuranceFund = vm.envOr("INSURANCE_FUND", DEFAULT_INSURANCE_FUND);
        c.cuOracle = vm.envOr("CU_ORACLE", DEFAULT_CU_ORACLE);
        c.collateralOracle = vm.envOr("COLLATERAL_ORACLE", DEFAULT_COLLATERAL_ORACLE);

        c.transferCollateralOracle = vm.envOr("TRANSFER_COLLATERAL_ORACLE", true);
        c.acceptMain = vm.envOr("ACCEPT_MAIN", true);
        c.acceptOracles = vm.envOr("ACCEPT_ORACLES", true);
        c.listedMarketIds = vm.envOr("MARKET_IDS", ",", new bytes32[](0));
        c.ownerlessOracles = vm.envOr("OWNERLESS_ORACLES", ",", new address[](0));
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
