// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console} from "forge-std/console.sol";
import {CutoverBase, ICutoverAdminHandover} from "./CutoverBase.sol";

interface IVerifyAccessControl {
    function DEFAULT_ADMIN_ROLE() external view returns (bytes32);
    function hasRole(bytes32 role, address account) external view returns (bool);
}

interface IVerifyMarketRegistry is IVerifyAccessControl {
    function MARKET_ADMIN_ROLE() external view returns (bytes32);
    function PARAM_ADMIN_ROLE() external view returns (bytes32);
    function PAUSE_GUARDIAN_ROLE() external view returns (bytes32);
}

interface IVerifyCollateralVault is IVerifyAccessControl {
    function VAULT_ADMIN_ROLE() external view returns (bytes32);
}

interface IVerifyOwnable {
    function owner() external view returns (address);
}

interface IVerifyFeeRouter is IVerifyOwnable {
    function treasuryAdmin() external view returns (address);
}

interface IVerifyCuOracle {
    function owner() external view returns (address);
    function allowedRoles(address account) external view returns (bool);
    function minTimeInterval() external view returns (uint256);
    function minCommitRevealDelay() external view returns (uint256);
    function maxCommitAge() external view returns (uint256);
    /// @dev CuOracle deployed from the current sources only; call it in a try.
    function publisherCount() external view returns (uint256);
}

interface IVerifyClearingHouse is IVerifyOwnable {
    function whitelistedLiquidators(address liquidator) external view returns (bool);
}

/// @notice Prints the post-cutover key/role state for evidence and reverts unless the cutover is complete.
/// @dev Required env: OLD_ADMIN, MAIN_ADMIN_MULTISIG, ORACLE_ADMIN_MULTISIG, CLEARING_HOUSE, MARKET_REGISTRY,
///      COLLATERAL_VAULT, FEE_ROUTER, INSURANCE_FUND, CU_ORACLE (zero when no market reads a CuOracle),
///      COLLATERAL_ORACLE. No address has a default, and the set must agree with itself and with the
///      registry's markets (CutoverBase.requireConsistent). Pass EXTRA_FEE_ROUTERS and
///      EXTRA_INSURANCE_FUNDS (comma-separated) for any retired/standby routers or funds bound to
///      CLEARING_HOUSE that are no longer referenced by an active market. Markets are read from
///      MarketRegistry.marketIds and resolved as in MultisigKeyCutover (CutoverBase.cutoverTargets;
///      MARKET_IDS and OWNERLESS_ORACLES are optional as there). Asserts ClearingHouse and every
///      market's vAMM, fee router and insurance fund are owned by MAIN_ADMIN_MULTISIG, every CuOracle,
///      every owned contract controlling an index (adapter chain and bound publisher) and the collateral
///      Oracle by ORACLE_ADMIN_MULTISIG, every CuOracle's accepted anchor publisher is
///      ORACLE_ANCHOR_PUBLISHER (required, distinct from ORACLE_ADMIN_MULTISIG) with no nomination pending,
///      and that MAIN_ADMIN_MULTISIG (not OLD_ADMIN) holds the MarketRegistry and CollateralVault admin
///      roles. Also requires PAUSE_GUARDIAN_MULTISIG, NEW_LIQUIDATOR, TREASURY_MULTISIG and (when a
///      market reads a CuOracle) ORACLE_PUBLISHER, and asserts that nobody else holds a registry/vault
///      role, every fee router's treasuryAdmin is TREASURY_MULTISIG, only the ClearingHouse may request
///      payouts from each insurance fund, NEW_LIQUIDATOR is the only whitelisted liquidator in the roster
///      and OLD_ADMIN, OLD_LIQUIDATOR and every OLD_LIQUIDATORS address are not whitelisted by mapping
///      (the roster of a proxy upgraded in place misses earlier liquidators), ORACLE_PUBLISHER is every
///      CuOracle's only publisher, the allowlist manager is ALLOWLIST_MANAGER (default zero) and every
///      vAMM names this registry and ClearingHouse. Prints every router's splits and every CuOracle's
///      parameters, and with EXPECT_PARAMS=true requires the EXPECT_* values (see AcceptMultisigOwnership).
///      Every MultiAssetOracle / UpdatableETHOracle must publish through ORACLE_PUBLISHER. Requires the
///      snapshot MultisigKeyCutover wrote (CUTOVER_SNAPSHOT) and fails on any recorded setting that
///      differs from it (run it right after the acceptance). Requires the pinned build (EXPECT_CH_IMPL,
///      EXPECT_VAMM_IMPL, EXPECT_CH_LOGIC, EXPECT_CH_FUNDING, EXPECT_CH_LIQUIDATION, EXPECT_CH_VIEWS and
///      each one's _CODEHASH) by address and code hash, every incoming key to differ from every retiring
///      one, and every handed-over contract and the registry/vault default admin to have no transfer
///      pending and no cooldown left from a cancelled one.
contract VerifyProtocolKeyState is CutoverBase {
    function run() external view {
        // OLD_ADMIN has no default: it must name the key actually being retired
        Config memory c = loadConfig(address(0));
        c.snapshot = readSnapshot(c.snapshotPath);
        execute(c);
    }

    /// @notice The whole verification from an explicit configuration (run() reads it from the environment).
    function execute(Config memory c) public view {
        _requireNonZero(c.mainAdmin, "MAIN_ADMIN_MULTISIG");
        _requireNonZero(c.oracleAdmin, "ORACLE_ADMIN_MULTISIG");
        _requireNonZero(c.oldAdmin, "OLD_ADMIN");
        requireFreshKeys(c);

        Targets memory t = cutoverTargets(c);
        requireConsistent(c, t);
        // ORACLE_ANCHOR_PUBLISHER set and apart from the new owner and the publisher
        if (t.cuOracles.length != 0) anchorPublisherOf(c);
        _requireMultisigCode(c, true, true, true, true, true);
        // The audited build, before anything else is reported
        _requireExpectedImplementations(c, t);

        console.log("Protocol key state evidence");
        console.log("old admin:", c.oldAdmin);
        console.log("main admin multisig:", c.mainAdmin);
        console.log("risk param multisig:", c.riskParamAdmin);
        console.log("pause guardian multisig:", c.pauseGuardian);
        console.log("oracle admin multisig:", c.oracleAdmin);
        console.log("oracle publisher:", c.oraclePublisher);
        console.log("treasury multisig:", c.treasury);
        console.log("");

        _printOwners(c.clearingHouse, c.feeRouter, c.insuranceFund, c.collateralOracle);
        _printRegistry(c.registry, c.oldAdmin, c.mainAdmin, c.riskParamAdmin, c.pauseGuardian);
        _printVault(c.vault, c.oldAdmin, c.mainAdmin);
        // Every CuOracle the markets read (CU_ORACLE may be zero when no market reads one)
        for (uint256 i = 0; i < t.cuOracles.length; i++) _printCuOracle(t.cuOracles[i], c.oraclePublisher, c.oldAdmin);
        _printLiquidator(c.clearingHouse, c.newLiquidator);
        _printVammOwners(t, c.mainAdmin, c.oldAdmin);

        _requireOwnership(t, c.clearingHouse, c.collateralOracle, c.transferCollateralOracle, c.mainAdmin, c.oracleAdmin);
        _requireRoles(c.registry, c.vault, c.oldAdmin, c.mainAdmin);
        _requireNoForeignGrants(c, t);
        address[] memory retiring = retiringPublishers(c);
        if (t.cuOracles.length != 0) _requireNonZero(c.oraclePublisher, "ORACLE_PUBLISHER");
        for (uint256 i = 0; i < t.cuOracles.length; i++) {
            _requirePublishersRetired(t.cuOracles[i], c.oraclePublisher, c.oldAdmin, retiring);
            _requireAnchorPublisher(t.cuOracles[i], anchorPublisherOf(c));
            (bool okInh, bytes memory retInh) = t.cuOracles[i].staticcall(abi.encodeWithSignature("anchorInherited()"));
            if (okInh && retInh.length == 32) {
                require(!abi.decode(retInh, (bool)), "CuOracle: inherited anchor publisher not confirmed");
            }
        }
        if (t.oracles.length != 0) _requireNonZero(c.oraclePublisher, "ORACLE_PUBLISHER");
        _requireIndexPublishers(t, c.oraclePublisher);
        _checkParams(c, t);
        requireSnapshotUnchanged(c, t);
        // No transfer pending and no cooldown left from a cancelled one: the multisigs' levers are live
        _requireMainLeversLive(c, t);
        _requireOracleLeversLive(c, t);
        console.log("Cutover end state verified.");
    }

    /// @dev Nothing the retiring key could have granted or redirected remains among the enumerated
    ///      protocol roles and bindings: every registry/vault role has exactly its multisig as holder,
    ///      every router pays its treasury share to TREASURY_MULTISIG, only the ClearingHouse may
    ///      request payouts from each insurance fund, NEW_LIQUIDATOR is the only whitelisted liquidator
    ///      (roster, and the retired ones by mapping), the allowlist manager is ALLOWLIST_MANAGER, and
    ///      every vAMM names this registry and ClearingHouse. Note: traders allowlisted by the old key
    ///      and other routers accepted by a known insurance fund are NOT checked here (nor in the
    ///      cutover snapshot) and must be audited separately if applicable.
    function _requireNoForeignGrants(Config memory c, Targets memory t) internal view {
        _requireNonZero(c.newLiquidator, "NEW_LIQUIDATOR");
        _requireNonZero(c.pauseGuardian, "PAUSE_GUARDIAN_MULTISIG");
        _requireNonZero(c.treasury, "TREASURY_MULTISIG");
        _requireRouterTreasuries(t, c.treasury);
        for (uint256 i = 0; i < t.funds.length; i++) {
            bool isLive = t.funds[i] == c.insuranceFund || _isLiveMarketFund(c.registry, t.marketIds, t.funds[i]);
            _requireFundGrantees(t.funds[i], c.clearingHouse, isLive);
        }
        for (uint256 i = 0; i < t.vamms.length; i++) _requireVammBindings(t.vamms[i], c.registry, c.clearingHouse);
        _requireClearingHouseGrants(c.clearingHouse, c.newLiquidator, c.allowlistManager);
        _requireLiquidatorsRetired(c.clearingHouse, retiredLiquidators(c));
        IVerifyMarketRegistry r = IVerifyMarketRegistry(c.registry);
        _requireSoleHolder(c.registry, r.DEFAULT_ADMIN_ROLE(), c.mainAdmin, "MarketRegistry: extra default admin");
        _requireSoleHolder(c.registry, r.MARKET_ADMIN_ROLE(), c.mainAdmin, "MarketRegistry: market admin set differs");
        _requireSoleHolder(c.registry, r.PARAM_ADMIN_ROLE(), c.riskParamAdmin, "MarketRegistry: param admin set differs");
        _requireSoleHolder(c.registry, r.PAUSE_GUARDIAN_ROLE(), c.pauseGuardian, "MarketRegistry: pause guardian set differs");
        IVerifyCollateralVault v = IVerifyCollateralVault(c.vault);
        _requireSoleHolder(c.vault, v.DEFAULT_ADMIN_ROLE(), c.mainAdmin, "CollateralVault: extra default admin");
        _requireSoleHolder(c.vault, v.VAULT_ADMIN_ROLE(), c.mainAdmin, "CollateralVault: vault admin set differs");
    }

    /// @dev Every handed-over contract is owned (not only pending) by its multisig.
    function _requireOwnership(
        Targets memory t,
        address clearingHouse,
        address collateralOracle,
        bool transferCollateralOracle,
        address mainAdmin,
        address oracleAdmin
    ) internal view {
        require(IVerifyOwnable(clearingHouse).owner() == mainAdmin, "ClearingHouse owner != main admin");
        for (uint256 i = 0; i < t.routers.length; i++) {
            require(IVerifyOwnable(t.routers[i]).owner() == mainAdmin, "FeeRouter owner != main admin");
        }
        for (uint256 i = 0; i < t.funds.length; i++) {
            require(IVerifyOwnable(t.funds[i]).owner() == mainAdmin, "InsuranceFund owner != main admin");
        }
        for (uint256 i = 0; i < t.cuOracles.length; i++) {
            require(IVerifyCuOracle(t.cuOracles[i]).owner() == oracleAdmin, "CuOracle owner != oracle admin");
        }
        for (uint256 i = 0; i < t.oracles.length; i++) {
            require(IVerifyOwnable(t.oracles[i]).owner() == oracleAdmin, "Index oracle owner != oracle admin");
        }
        if (transferCollateralOracle) {
            require(IVerifyOwnable(collateralOracle).owner() == oracleAdmin, "Collateral Oracle owner != oracle admin");
        } else {
            console.log("Collateral Oracle: transfer skipped, owner not checked");
        }
    }

    /// @dev No retired CuOracle publisher may still be authorized: OLD_ADMIN, OLD_ORACLE_PUBLISHER and
    ///      every address in OLD_ORACLE_PUBLISHERS (the same roster MultisigKeyCutover revoked; build it
    ///      from the oracle's RoleGranted / RoleRevoked events, since allowedRoles is not enumerable).
    ///      When ORACLE_PUBLISHER is given, a CuOracle that counts its publishers must have only it.
    function _requirePublishersRetired(
        address cuOracle,
        address oraclePublisher,
        address oldAdmin,
        address[] memory retiring
    ) internal view {
        IVerifyCuOracle oracle = IVerifyCuOracle(cuOracle);
        // ORACLE_PUBLISHER is never a retiring key (requireFreshKeys), so nothing is skipped here
        for (uint256 i = 0; i < retiring.length; i++) {
            require(!oracle.allowedRoles(retiring[i]), "CuOracle: retired publisher still authorized");
        }
        require(!oracle.allowedRoles(oldAdmin), "CuOracle: old admin still a publisher");
        if (oraclePublisher != address(0)) {
            require(oracle.allowedRoles(oraclePublisher), "CuOracle: new publisher not authorized");
            try oracle.publisherCount() returns (uint256 count) {
                require(count == 1, "CuOracle: unexpected extra publisher");
            } catch {}
        }
    }

    function _requireRoles(address registry, address vault, address oldAdmin, address mainAdmin) internal view {
        IVerifyMarketRegistry r = IVerifyMarketRegistry(registry);
        require(r.hasRole(r.DEFAULT_ADMIN_ROLE(), mainAdmin), "MarketRegistry: main admin missing");
        IVerifyCollateralVault v = IVerifyCollateralVault(vault);
        require(v.hasRole(v.DEFAULT_ADMIN_ROLE(), mainAdmin), "CollateralVault: main admin missing");
        if (oldAdmin != mainAdmin) {
            require(!r.hasRole(r.DEFAULT_ADMIN_ROLE(), oldAdmin), "MarketRegistry: old admin remains");
            require(!r.hasRole(r.MARKET_ADMIN_ROLE(), oldAdmin), "MarketRegistry: old market admin remains");
            require(!r.hasRole(r.PARAM_ADMIN_ROLE(), oldAdmin), "MarketRegistry: old param admin remains");
            require(!r.hasRole(r.PAUSE_GUARDIAN_ROLE(), oldAdmin), "MarketRegistry: old pause guardian remains");
            require(!v.hasRole(v.DEFAULT_ADMIN_ROLE(), oldAdmin), "CollateralVault: old admin remains");
            require(!v.hasRole(v.VAULT_ADMIN_ROLE(), oldAdmin), "CollateralVault: old vault admin remains");
        }
    }

    function _printOwners(
        address clearingHouse,
        address feeRouter,
        address insuranceFund,
        address collateralOracle
    ) internal view {
        console.log("Owners");
        console.log("ClearingHouse:", IVerifyOwnable(clearingHouse).owner());
        console.log("FeeRouter:", IVerifyOwnable(feeRouter).owner());
        console.log("InsuranceFund:", IVerifyOwnable(insuranceFund).owner());
        try IVerifyOwnable(collateralOracle).owner() returns (address owner) {
            console.log("Collateral Oracle:", owner);
        } catch {
            console.log("Collateral Oracle: owner read failed");
        }
        console.log("FeeRouter treasuryAdmin:", IVerifyFeeRouter(feeRouter).treasuryAdmin());
        console.log("");
    }

    function _printRegistry(
        address registry,
        address oldAdmin,
        address mainAdmin,
        address riskParamAdmin,
        address pauseGuardian
    ) internal view {
        IVerifyMarketRegistry r = IVerifyMarketRegistry(registry);
        console.log("MarketRegistry roles");
        console.log("defaultAdminDelay:", ICutoverAdminHandover(registry).defaultAdminDelay());
        _printRole("old DEFAULT_ADMIN", r.hasRole(r.DEFAULT_ADMIN_ROLE(), oldAdmin));
        _printRole("main DEFAULT_ADMIN", r.hasRole(r.DEFAULT_ADMIN_ROLE(), mainAdmin));
        _printRole("main MARKET_ADMIN", r.hasRole(r.MARKET_ADMIN_ROLE(), mainAdmin));
        _printRole("risk PARAM_ADMIN", r.hasRole(r.PARAM_ADMIN_ROLE(), riskParamAdmin));
        _printRole("guardian PAUSE_GUARDIAN", r.hasRole(r.PAUSE_GUARDIAN_ROLE(), pauseGuardian));
        console.log("");
    }

    function _printVault(address vault, address oldAdmin, address mainAdmin) internal view {
        IVerifyCollateralVault v = IVerifyCollateralVault(vault);
        console.log("CollateralVault roles");
        console.log("defaultAdminDelay:", ICutoverAdminHandover(vault).defaultAdminDelay());
        _printRole("old DEFAULT_ADMIN", v.hasRole(v.DEFAULT_ADMIN_ROLE(), oldAdmin));
        _printRole("main DEFAULT_ADMIN", v.hasRole(v.DEFAULT_ADMIN_ROLE(), mainAdmin));
        _printRole("main VAULT_ADMIN", v.hasRole(v.VAULT_ADMIN_ROLE(), mainAdmin));
        console.log("");
    }

    function _printCuOracle(address cuOracle, address oraclePublisher, address oldAdmin) internal view {
        IVerifyCuOracle oracle = IVerifyCuOracle(cuOracle);
        console.log("CuOracle", cuOracle);
        console.log("owner:", oracle.owner());
        _printRole("new publisher allowed", oracle.allowedRoles(oraclePublisher));
        _printRole("old admin publisher allowed", oracle.allowedRoles(oldAdmin));
        console.log("minTimeInterval:", oracle.minTimeInterval());
        console.log("minCommitRevealDelay:", oracle.minCommitRevealDelay());
        console.log("maxCommitAge:", oracle.maxCommitAge());
        console.log("");
    }

    function _printLiquidator(address clearingHouse, address liquidator) internal view {
        if (liquidator == address(0)) return;
        console.log("Liquidator");
        _printRole("new liquidator whitelisted", IVerifyClearingHouse(clearingHouse).whitelistedLiquidators(liquidator));
        console.log("");
    }

    function _printVammOwners(Targets memory t, address mainAdmin, address oldAdmin) internal view {
        console.log("vAMM owner summary");
        uint256 mainCount;
        uint256 oldCount;
        for (uint256 i = 0; i < t.vamms.length; i++) {
            address owner = IVerifyOwnable(t.vamms[i]).owner();
            if (owner == mainAdmin) mainCount++;
            if (owner == oldAdmin) oldCount++;
        }
        console.log("vAMMs owned by main multisig:", mainCount);
        console.log("vAMMs still owned by old admin:", oldCount);
        require(mainCount == t.vamms.length, "vAMM not owned by main admin");
    }

    function _printRole(string memory label, bool value) internal pure {
        console.log(label, value);
    }
}
