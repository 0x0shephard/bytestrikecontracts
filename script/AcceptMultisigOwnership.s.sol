// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console} from "forge-std/console.sol";
import {CutoverBase} from "./CutoverBase.sol";

interface IOwnable2StepAccept {
    function owner() external view returns (address);
    function pendingOwner() external view returns (address);
    function handoverNonce() external view returns (uint96);
    function acceptOwnership() external;
    function acceptOwnership(uint96 expectedNonce) external;
}

interface IAcceptAccessControl {
    function DEFAULT_ADMIN_ROLE() external view returns (bytes32);
    function hasRole(bytes32 role, address account) external view returns (bool);
    function revokeRole(bytes32 role, address account) external;
}

/// @dev AccessControlDefaultAdminRules; legacy AccessControl deployments do not implement it.
interface IAcceptDefaultAdminRules {
    function defaultAdmin() external view returns (address);
    function pendingDefaultAdmin() external view returns (address newAdmin, uint48 schedule);
    function acceptDefaultAdminTransfer() external;
    function acceptDefaultAdminTransfer(uint48 expectedSchedule) external;
}

interface IAcceptRegistryRoles is IAcceptAccessControl {
    function MARKET_ADMIN_ROLE() external view returns (bytes32);
    function PARAM_ADMIN_ROLE() external view returns (bytes32);
    function PAUSE_GUARDIAN_ROLE() external view returns (bytes32);
}

interface IAcceptVaultRoles is IAcceptAccessControl {
    function VAULT_ADMIN_ROLE() external view returns (bytes32);
}

interface IAcceptRouter {
    function treasuryAdmin() external view returns (address);
    function setTreasuryAdmin(address treasuryAdmin) external;
}

interface IAcceptClearingHouse {
    function allowlistManager() external view returns (address);
    function setAllowlistManager(address manager) external;
}

/// @notice Acceptance phase after MultisigKeyCutover: the multisigs accept what was handed to them and the
///         main multisig revokes the old admin's MarketRegistry / CollateralVault roles itself.
/// @dev Must be executed by the pending owner. For a Safe, submit these calls from the Safe UI/transaction builder.
///      MultisigKeyCutover already revokes the old admin's operational roles before starting the default
///      admin transfer; this script accepts the pending default admin transfer (once the contract's
///      current default admin delay — initially INITIAL_DEFAULT_ADMIN_DELAY, configurable up to 30
///      days — has passed) on AccessControlDefaultAdminRules contracts and then sweeps/revokes any
///      remaining old-admin or foreign roles to prove DEFAULT_ADMIN_ROLE control.
///
/// Required env:
/// - MAIN_ADMIN_MULTISIG
/// - OLD_ADMIN: the admin MultisigKeyCutover handed over from; its registry/vault roles are revoked
/// - CLEARING_HOUSE, MARKET_REGISTRY, COLLATERAL_VAULT, FEE_ROUTER, INSURANCE_FUND, CU_ORACLE (zero when
///   no market reads a CuOracle), COLLATERAL_ORACLE: no address has a default, so a value left out stops
///   the run instead of falling back to another chain's address, and the set must agree with itself and
///   with the registry's markets (CutoverBase.requireConsistent)
///
/// Markets are read from MarketRegistry.marketIds and resolved exactly as MultisigKeyCutover does
/// (CutoverBase.cutoverTargets): every market's vAMM, fee router and insurance fund, and every owned
/// contract controlling an index (each owned contract in the adapter chain and the publisher the
/// registry binds the market to).
///
/// Optional env:
/// - MARKET_IDS: if set, must name exactly the registry's markets
/// - OWNERLESS_ORACLES: as in MultisigKeyCutover
/// - EXTRA_FEE_ROUTERS: comma-separated retired/standby FeeRouter addresses bound to CLEARING_HOUSE
/// - EXTRA_INSURANCE_FUNDS: comma-separated retired/standby InsuranceFund addresses bound to CLEARING_HOUSE
/// - EXPECT_PARAMS (default false): when true, `FEE_ROUTER` and every live market's router must equal
///   EXPECT_TRADE_TO_FUND_BPS / EXPECT_LIQ_TO_FUND_BPS (retired routers in `EXTRA_FEE_ROUTERS` are
///   printed but not checked against expected splits) and every CuOracle's parameters must equal
///   EXPECT_CU_MAX_PRICE_MOVE_BPS,
///   EXPECT_CU_MIN_TIME_INTERVAL, EXPECT_CU_MIN_COMMIT_REVEAL_DELAY and EXPECT_CU_MAX_COMMIT_AGE (and, when
///   set, EXPECT_CU_MAX_HANDOVER_DRIFT_BPS); either way
///   they are printed before anything is accepted. Every router, CuOracle and index oracle pending to a
///   multisig must freeze its owner levers during the handover (HandoverOwnable): the retiring key cannot
///   change its splits, parameters, publishers or prices while pending, and although it can cancel the
///   transfer at once, its levers then stay frozen for a week (HANDOVER_CANCEL_DELAY) from the
///   cancellation, so the values printed are the values accepted. A contract without that freeze stops the run.
/// - ORACLE_ADMIN_MULTISIG defaults to MAIN_ADMIN_MULTISIG
/// - ORACLE_ANCHOR_PUBLISHER (required, distinct from ORACLE_ADMIN_MULTISIG and ORACLE_PUBLISHER): every
///   CuOracle's accepted anchor publisher
/// - ACCEPT_MAIN (default true): verify before broadcast that every router's treasuryAdmin is
///   TREASURY_MULTISIG, ClearingHouse.allowlistManager() equals ALLOWLIST_MANAGER, and the registry
///   grants PARAM_ADMIN_ROLE / PAUSE_GUARDIAN_ROLE to RISK_PARAM_MULTISIG / PAUSE_GUARDIAN_MULTISIG;
///   accept ClearingHouse, every fee router, insurance fund and vAMM and the registry/vault default
///   admin as MAIN_ADMIN_MULTISIG, revoke OLD_ADMIN's registry/vault roles, and run post-acceptance
///   defense-in-depth checks/cleanup (`requireSnapshotUnchanged` already aborts acceptance before
///   broadcast on snapshot-covered changes): revoke any unexpected payout authorizations on every
///   insurance fund (the ClearingHouse keeps its own), whitelisted liquidators other than NEW_LIQUIDATOR
///   (from the roster, and OLD_ADMIN, OLD_LIQUIDATOR and OLD_LIQUIDATORS by mapping), and registry/vault
///   role holders other than the multisigs, and confirm allowlistManager still equals ALLOWLIST_MANAGER;
///   the run reverts if any mismatch or extra grant remains. Needs TREASURY_MULTISIG, NEW_LIQUIDATOR and
///   PAUSE_GUARDIAN_MULTISIG (RISK_PARAM_MULTISIG defaults to MAIN_ADMIN_MULTISIG), and when the cutover
///   includes a CuOracle, ACCEPT_MAIN=true also requires ORACLE_PUBLISHER (otherwise snapshot
///   verification reports a CuOracle mismatch).
/// - ACCEPT_ORACLES (default true): accept every CuOracle and index oracle and the collateral Oracle as
///   ORACLE_ADMIN_MULTISIG; on every CuOracle, repeat retiring-publisher revocation and checks as defense
///   in depth (`requireSnapshotUnchanged` aborts before broadcast on snapshot-covered changes) and
///   require ORACLE_PUBLISHER to be the only publisher (exclusivity is enforced when `publisherCount()`
///   succeeds).
///   When the two multisigs differ, run once per signer with the other flag set to false.
///
/// - CUTOVER_SNAPSHOT (default deployments/cutover-snapshot-<chainid>.json): the snapshot MultisigKeyCutover
///   wrote. Required: before accepting anything, every setting in the fixed enumerated critical-settings
///   snapshot (proxy implementations and code hashes, ClearingHouse modules and market settings, vAMM
///   parameters, registry market configs, router splits, fund grants, oracle publishers and parameters,
///   vault collateral configs, collateral feeds; not every contract setting) must be unchanged, or the
///   run stops naming the setting.
/// - EXPECT_CH_IMPL, EXPECT_VAMM_IMPL, EXPECT_CH_LOGIC, EXPECT_CH_FUNDING, EXPECT_CH_LIQUIDATION,
///   EXPECT_CH_VIEWS and each one's _CODEHASH (required, as in MultisigKeyCutover): the audited build,
///   checked by address and runtime code hash before anything is accepted.
///
/// Every incoming key must differ from every retiring one (CutoverBase.requireFreshKeys). After
/// accepting, the run requires every accepted contract, and the registry/vault default admin, to have
/// no transfer pending and no cooldown left from a cancelled transfer, so the multisigs' levers are
/// live.
///
/// Every accepted contract is checked to be owned by its expected owner before the run ends.
contract AcceptMultisigOwnership is CutoverBase {
    function run() external {
        // OLD_ADMIN has no default here: it must be named explicitly
        Config memory c = loadConfig(address(0));
        if (c.oracleAdmin == address(0)) c.oracleAdmin = c.mainAdmin;
        c.snapshot = readSnapshot(c.snapshotPath);
        require(bytes(c.handoverPinsPath).length != 0, "CUTOVER_HANDOVER_PINS required");
        c.handoverPins = readHandoverPins(c.handoverPinsPath);
        execute(c);
    }

    /// @notice The whole acceptance from an explicit configuration (run() reads it from the environment).
    function execute(Config memory c) public {
        _requireNonZero(c.mainAdmin, "MAIN_ADMIN_MULTISIG");
        _requireNonZero(c.oracleAdmin, "ORACLE_ADMIN_MULTISIG");

        console.log("Accepting Ownable2Step ownership");
        console.log("main admin:", c.mainAdmin);
        console.log("oracle admin:", c.oracleAdmin);

        _requireNonZero(c.oldAdmin, "OLD_ADMIN");
        requireFreshKeys(c);
        Targets memory t = cutoverTargets(c);
        requireConsistent(c, t);
        // ORACLE_ANCHOR_PUBLISHER set and apart from the new owner and the publisher, before anything is sent
        if (t.cuOracles.length != 0) anchorPublisherOf(c);

        // The retiring key cannot have changed a router or an oracle since the cutover started their
        // transfers (their owner levers freeze while a transfer is pending; a transfer can be cancelled
        // at once, which keeps levers frozen for a week from cancellation): require that freeze, and
        // the settings the signers expect
        if (c.acceptMain) {
            _requireAdminFreeze(c.registry, "MarketRegistry");
            _requireAdminFreeze(c.vault, "CollateralVault");
            _requireFrozenHandover(c.clearingHouse, c.mainAdmin, "ClearingHouse");
            for (uint256 i = 0; i < t.routers.length; i++) _requireFrozenHandover(t.routers[i], c.mainAdmin, "FeeRouter");
            for (uint256 i = 0; i < t.funds.length; i++) _requireFrozenHandover(t.funds[i], c.mainAdmin, "InsuranceFund");
            for (uint256 i = 0; i < t.vamms.length; i++) _requireFrozenHandover(t.vamms[i], c.mainAdmin, "vAMM");
        }
        if (c.acceptOracles) {
            for (uint256 i = 0; i < t.cuOracles.length; i++) {
                _requireFrozenHandover(t.cuOracles[i], c.oracleAdmin, "CuOracle");
            }
            for (uint256 i = 0; i < t.oracles.length; i++) _requireFrozenHandover(t.oracles[i], c.oracleAdmin, "Index oracle");
            if (c.transferCollateralOracle) {
                _requireFrozenHandover(c.collateralOracle, c.oracleAdmin, "Collateral Oracle");
            }
        }
        _checkParams(c, t);
        // Compare the configuration enumerated by CutoverBase.stateSnapshot (implementations, modules,
        // feeds, market/vault/router/fund configs; pause flags, the allowlisted trader set, unenumerated
        // settings, and ordinary operational state are excluded); any mismatch in recorded configuration
        // aborts acceptance before broadcast.
        requireSnapshotUnchanged(c, t);
        if (c.acceptMain) {
            // I-6: validate OLD_ADMIN against pre-acceptance ClearingHouse owner (after _requireFrozenHandover).
            // Not compared in the oracle-only acceptance path (`!c.acceptMain`) or after ClearingHouse
            // has already been accepted (`chOwner == c.mainAdmin`).
            address chOwner = IOwnable2StepAccept(c.clearingHouse).owner();
            if (chOwner != c.mainAdmin) {
                require(c.oldAdmin == chOwner, "ClearingHouse: OLD_ADMIN != current owner");
            }
            // S-17: verify no pending default admin delay change before broadcasting acceptance
            _requireNoPendingAdminDelay(c.registry, "MarketRegistry");
            _requireNoPendingAdminDelay(c.vault, "CollateralVault");
            // S-5 / I-4 / I-1: verify PARAM_ADMIN_ROLE, PAUSE_GUARDIAN_ROLE, FeeRouter treasuryAdmin,
            // and ClearingHouse allowlistManager BEFORE broadcasting acceptance so a mistyped env var
            // aborts instead of revoking or silently overwriting live settings.
            _requireNonZero(c.pauseGuardian, "PAUSE_GUARDIAN_MULTISIG");
            _requireNonZero(c.treasury, "TREASURY_MULTISIG");
            IAcceptRegistryRoles regPre = IAcceptRegistryRoles(c.registry);
            require(
                regPre.hasRole(regPre.PARAM_ADMIN_ROLE(), c.riskParamAdmin),
                "MarketRegistry: RISK_PARAM_MULTISIG missing PARAM_ADMIN_ROLE"
            );
            require(
                regPre.hasRole(regPre.PAUSE_GUARDIAN_ROLE(), c.pauseGuardian),
                "MarketRegistry: PAUSE_GUARDIAN_MULTISIG missing PAUSE_GUARDIAN_ROLE"
            );
            _requireRouterTreasuries(t, c.treasury);
            require(
                IAcceptClearingHouse(c.clearingHouse).allowlistManager() == c.allowlistManager,
                "ClearingHouse: ALLOWLIST_MANAGER mismatch"
            );
        }
        _requireMultisigCode(c, c.acceptMain, c.acceptOracles, c.acceptMain, c.acceptMain, c.acceptMain);

        vm.startBroadcast();

        if (c.acceptMain) {
            _acceptIfPending(c, c.clearingHouse, c.mainAdmin, "ClearingHouse");
            _requireNonZero(c.treasury, "TREASURY_MULTISIG");
            for (uint256 i = 0; i < t.routers.length; i++) {
                _acceptIfPending(c, t.routers[i], c.mainAdmin, "FeeRouter");
            }
            _requireRouterTreasuries(t, c.treasury);
            for (uint256 i = 0; i < t.funds.length; i++) _acceptIfPending(c, t.funds[i], c.mainAdmin, "InsuranceFund");
            for (uint256 i = 0; i < t.vamms.length; i++) _acceptIfPending(c, t.vamms[i], c.mainAdmin, "vAMM");
            _acceptDefaultAdmin(c, c.registry, c.mainAdmin, "MarketRegistry");
            _acceptDefaultAdmin(c, c.vault, c.mainAdmin, "CollateralVault");
            if (c.oldAdmin != c.mainAdmin) _revokeOldAdmin(c.registry, c.vault, c.oldAdmin);
            _revokeForeignGrants(c, t);
        }
        if (c.acceptOracles) {
            if (t.cuOracles.length != 0) _requireNonZero(c.oraclePublisher, "ORACLE_PUBLISHER");
            address[] memory retiring = retiringPublishers(c);
            for (uint256 i = 0; i < t.cuOracles.length; i++) {
                _acceptIfPending(c, t.cuOracles[i], c.oracleAdmin, "CuOracle");
                // Defense-in-depth publisher cleanup/check (requireSnapshotUnchanged aborts before broadcast on snapshot-covered changes)
                _revokePublishers(t.cuOracles[i], c.oraclePublisher, retiring);
                _requirePublishers(t.cuOracles[i], c.oraclePublisher, retiring);
                address expectedAnchor = anchorPublisherOf(c);
                _requireAnchorPublisher(t.cuOracles[i], expectedAnchor);
                _confirmInheritedAnchorIfLive(t.cuOracles[i], expectedAnchor);
            }
            for (uint256 i = 0; i < t.oracles.length; i++) {
                _acceptIfPending(c, t.oracles[i], c.oracleAdmin, "Index oracle");
            }
            if (t.oracles.length != 0) _requireNonZero(c.oraclePublisher, "ORACLE_PUBLISHER");
            _requireIndexPublishers(t, c.oraclePublisher);
            if (c.transferCollateralOracle) {
                _acceptIfPending(c, c.collateralOracle, c.oracleAdmin, "Collateral Oracle");
            }
        }

        vm.stopBroadcast();

        // Nothing accepted may be left pending or frozen: a transfer taken back and restarted, or a
        // cancelled default admin transfer, could otherwise leave the multisig's levers frozen for days
        if (c.acceptMain) _requireMainLeversLive(c, t);
        if (c.acceptOracles) _requireOracleLeversLive(c, t);
        console.log("Every accepted contract: no transfer pending, no cooldown left.");
    }

    /// @dev What the old key granted to other addresses, revoked again now that the multisig owns the
    ///      funds and the ClearingHouse and administers the roles: payout authorizations on every fund,
    ///      liquidators other than NEW_LIQUIDATOR, and role holders other than the multisigs; also
    ///      confirms allowlistManager matches ALLOWLIST_MANAGER (verified pre-broadcast, never
    ///      overwritten on acceptance). The run reverts if any remain, or if a fund was not handed over.
    function _revokeForeignGrants(Config memory c, Targets memory t) internal {
        _requireNonZero(c.newLiquidator, "NEW_LIQUIDATOR");
        _requireNonZero(c.pauseGuardian, "PAUSE_GUARDIAN_MULTISIG");
        for (uint256 i = 0; i < t.funds.length; i++) {
            require(IOwnable2StepAccept(t.funds[i]).owner() == c.mainAdmin, "InsuranceFund not owned by main admin");
            _revokeFundGrantees(t.funds[i], c.clearingHouse);
            bool isLive = t.funds[i] == c.insuranceFund || _isLiveMarketFund(c.registry, t.marketIds, t.funds[i]);
            _requireFundGrantees(t.funds[i], c.clearingHouse, isLive);
        }
        _revokeLiquidators(c.clearingHouse, c.newLiquidator);
        address[] memory retiredKeepers = retiredLiquidators(c);
        _revokeRetiredLiquidators(c.clearingHouse, retiredKeepers);
        _requireLiquidatorsRetired(c.clearingHouse, retiredKeepers);
        _requireClearingHouseGrants(c.clearingHouse, c.newLiquidator, c.allowlistManager);

        IAcceptRegistryRoles r = IAcceptRegistryRoles(c.registry);
        IAcceptVaultRoles v = IAcceptVaultRoles(c.vault);
        require(r.hasRole(r.PARAM_ADMIN_ROLE(), c.riskParamAdmin), "MarketRegistry: RISK_PARAM_MULTISIG missing PARAM_ADMIN_ROLE");
        _revokeRoleExtras(c.registry, r.MARKET_ADMIN_ROLE(), c.mainAdmin, c.mainAdmin);
        _revokeRoleExtras(c.registry, r.PARAM_ADMIN_ROLE(), c.riskParamAdmin, c.riskParamAdmin);
        _revokeRoleExtras(c.registry, r.PAUSE_GUARDIAN_ROLE(), c.pauseGuardian, c.pauseGuardian);
        _revokeRoleExtras(c.vault, v.VAULT_ADMIN_ROLE(), c.mainAdmin, c.mainAdmin);
        _requireSoleHolder(c.registry, r.DEFAULT_ADMIN_ROLE(), c.mainAdmin, "MarketRegistry: unexpected default admin");
        _requireSoleHolder(c.vault, v.DEFAULT_ADMIN_ROLE(), c.mainAdmin, "CollateralVault: unexpected default admin");
    }

    /// @dev Accepts a pending default admin transfer (AccessControlDefaultAdminRules /
    ///      AdminHandoverRules). MultisigKeyCutover and AcceptMultisigOwnership refuse legacy
    ///      AccessControl contracts (`_requireAdminFreeze`) rather than granting default admin on them;
    ///      if `expectedAdmin` already holds DEFAULT_ADMIN_ROLE (e.g. on a rerun after acceptance), this
    ///      is a no-op.
    function _acceptDefaultAdmin(Config memory c, address target, address expectedAdmin, string memory label) internal {
        IAcceptAccessControl ac = IAcceptAccessControl(target);
        bytes32 role = ac.DEFAULT_ADMIN_ROLE();
        if (ac.hasRole(role, expectedAdmin)) {
            console.log(label, "default admin already held", target);
            return;
        }
        (address pending, uint48 schedule) = IAcceptDefaultAdminRules(target).pendingDefaultAdmin();
        require(pending == expectedAdmin, "pending default admin mismatch");
        (bool hasPin, HandoverPin memory pin) = _findPin(c.handoverPins, target);
        if (c.handoverPins.length != 0) {
            require(
                hasPin && pin.isAdmin && pin.pendingAdmin == pending && pin.schedule == schedule,
                string.concat(label, ": handover pin mismatch")
            );
        }
        IAcceptDefaultAdminRules(target).acceptDefaultAdminTransfer(hasPin ? pin.schedule : schedule);
        require(ac.hasRole(role, expectedAdmin), "default admin accept failed");
        console.log(label, "default admin accepted", target);
    }

    /// @dev Revokes the old admin's registry and vault roles. Sent by the main multisig, so it only
    ///      succeeds once the multisig holds DEFAULT_ADMIN_ROLE. With AccessControlDefaultAdminRules the
    ///      old admin already lost DEFAULT_ADMIN_ROLE on acceptance.
    function _revokeOldAdmin(address registry, address vault, address oldAdmin) internal {
        IAcceptRegistryRoles r = IAcceptRegistryRoles(registry);
        _revokeIfHeld(r, r.PAUSE_GUARDIAN_ROLE(), oldAdmin, "MarketRegistry PAUSE_GUARDIAN_ROLE");
        _revokeIfHeld(r, r.PARAM_ADMIN_ROLE(), oldAdmin, "MarketRegistry PARAM_ADMIN_ROLE");
        _revokeIfHeld(r, r.MARKET_ADMIN_ROLE(), oldAdmin, "MarketRegistry MARKET_ADMIN_ROLE");
        _revokeIfHeld(r, r.DEFAULT_ADMIN_ROLE(), oldAdmin, "MarketRegistry DEFAULT_ADMIN_ROLE");
        IAcceptVaultRoles v = IAcceptVaultRoles(vault);
        _revokeIfHeld(v, v.VAULT_ADMIN_ROLE(), oldAdmin, "CollateralVault VAULT_ADMIN_ROLE");
        _revokeIfHeld(v, v.DEFAULT_ADMIN_ROLE(), oldAdmin, "CollateralVault DEFAULT_ADMIN_ROLE");
    }

    function _revokeIfHeld(IAcceptAccessControl target, bytes32 role, address account, string memory label) internal {
        if (target.hasRole(role, account)) {
            target.revokeRole(role, account);
            console.log("revoked old admin", label, account);
        }
    }

    function _acceptIfPending(Config memory c, address target, address expectedOwner, string memory label) internal {
        IOwnable2StepAccept ownable = IOwnable2StepAccept(target);
        if (ownable.owner() == expectedOwner) {
            console.log(label, "already owned", target);
            return;
        }
        require(ownable.pendingOwner() == expectedOwner, "pending owner mismatch");
        (bool hasPin, HandoverPin memory pin) = _findPin(c.handoverPins, target);
        if (c.handoverPins.length != 0) {
            require(hasPin && !pin.isAdmin, string.concat(label, ": handover pin mismatch"));
        }
        uint96 expectedNonce = hasPin ? pin.nonce : ownable.handoverNonce();
        ownable.acceptOwnership(expectedNonce);
        require(ownable.owner() == expectedOwner, "accept failed");
        console.log(label, "accepted", target);
    }

    function _findPin(HandoverPin[] memory pins, address target) internal pure returns (bool, HandoverPin memory) {
        for (uint256 i = 0; i < pins.length; i++) {
            if (pins[i].target == target) return (true, pins[i]);
        }
        HandoverPin memory empty;
        return (false, empty);
    }

    /// @dev L-3: On CuOracles that track `anchorInherited`, confirm the verified `expectedAnchor` once
    ///      the oracle admin's levers are live (no pending transfer and cooldown elapsed). Legacy
    ///      CuOracles without `anchorInherited()` are skipped cleanly.
    function _confirmInheritedAnchorIfLive(address cuOracle, address expectedAnchor) internal {
        (bool okInh, bytes memory retInh) = cuOracle.staticcall(abi.encodeWithSignature("anchorInherited()"));
        if (!okInh || retInh.length != 32 || !abi.decode(retInh, (bool))) return;
        if (IOwnable2StepAccept(cuOracle).pendingOwner() != address(0)) return;
        (bool okCd, bytes memory retCd) = cuOracle.staticcall(abi.encodeWithSignature("handoverCooldownUntil()"));
        if (okCd && retCd.length == 32 && block.timestamp < abi.decode(retCd, (uint256))) return;
        (bool okConfirm, bytes memory retConfirm) =
            cuOracle.call(abi.encodeWithSignature("confirmAnchorPublisher(address)", expectedAnchor));
        if (!okConfirm) {
            assembly {
                revert(add(retConfirm, 32), mload(retConfirm))
            }
        }
        console.log("CuOracle inherited anchorPublisher confirmed:", cuOracle, expectedAnchor);
    }
}
