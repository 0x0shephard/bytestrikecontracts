// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console} from "forge-std/console.sol";
import {CutoverBase} from "./CutoverBase.sol";

interface IOwnable2StepAccept {
    function owner() external view returns (address);
    function pendingOwner() external view returns (address);
    function acceptOwnership() external;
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
}

interface IAcceptRegistryRoles is IAcceptAccessControl {
    function MARKET_ADMIN_ROLE() external view returns (bytes32);
    function PARAM_ADMIN_ROLE() external view returns (bytes32);
    function PAUSE_GUARDIAN_ROLE() external view returns (bytes32);
}

interface IAcceptVaultRoles is IAcceptAccessControl {
    function VAULT_ADMIN_ROLE() external view returns (bytes32);
}

/// @notice Acceptance phase after MultisigKeyCutover: the multisigs accept what was handed to them and the
///         main multisig revokes the old admin's MarketRegistry / CollateralVault roles itself.
/// @dev Must be executed by the pending owner. For a Safe, submit these calls from the Safe UI/transaction builder.
///      Revoking the old admin is the acceptance step for the AccessControl contracts: only a holder of
///      DEFAULT_ADMIN_ROLE can do it, so the old admin keeps its roles until the multisig proves control.
///      On a registry/vault deployed with AccessControlDefaultAdminRules, the pending default admin
///      transfer is accepted first; run after its delay (INITIAL_DEFAULT_ADMIN_DELAY) has passed.
///
/// Required env:
/// - MAIN_ADMIN_MULTISIG
///
/// Markets are read from MarketRegistry.marketIds and resolved exactly as MultisigKeyCutover does
/// (CutoverBase.cutoverTargets): every market's vAMM, fee router and insurance fund, and the owned
/// contract behind every index oracle.
///
/// Optional env:
/// - MARKET_IDS: if set, must name exactly the registry's markets
/// - OWNERLESS_ORACLES: as in MultisigKeyCutover
/// - ORACLE_ADMIN_MULTISIG defaults to MAIN_ADMIN_MULTISIG
/// - OLD_ADMIN: the admin MultisigKeyCutover handed over from; its registry/vault roles are revoked
///   (required with ACCEPT_MAIN unless it equals MAIN_ADMIN_MULTISIG)
/// - CLEARING_HOUSE, MARKET_REGISTRY, COLLATERAL_VAULT, FEE_ROUTER, INSURANCE_FUND, CU_ORACLE,
///   COLLATERAL_ORACLE (default to Sepolia)
/// - ACCEPT_MAIN (default true): accept ClearingHouse, every fee router, insurance fund and vAMM and the
///   registry/vault default admin as MAIN_ADMIN_MULTISIG, then revoke OLD_ADMIN's registry/vault roles
/// - ACCEPT_ORACLES (default true): accept every CuOracle and index oracle and the collateral Oracle as
///   ORACLE_ADMIN_MULTISIG
///   When the two multisigs differ, run once per signer with the other flag set to false.
///
/// Every accepted contract is checked to be owned by its expected owner before the run ends.
contract AcceptMultisigOwnership is CutoverBase {
    function run() external {
        // OLD_ADMIN has no default here: it must be named explicitly
        Config memory c = loadConfig(address(0));
        if (c.oracleAdmin == address(0)) c.oracleAdmin = c.mainAdmin;
        execute(c);
    }

    /// @notice The whole acceptance from an explicit configuration (run() reads it from the environment).
    function execute(Config memory c) public {
        _requireNonZero(c.mainAdmin, "MAIN_ADMIN_MULTISIG");
        _requireNonZero(c.oracleAdmin, "ORACLE_ADMIN_MULTISIG");

        console.log("Accepting Ownable2Step ownership");
        console.log("main admin:", c.mainAdmin);
        console.log("oracle admin:", c.oracleAdmin);

        Targets memory t = cutoverTargets(c);

        vm.startBroadcast();

        if (c.acceptMain) {
            _acceptIfPending(c.clearingHouse, c.mainAdmin, "ClearingHouse");
            for (uint256 i = 0; i < t.routers.length; i++) _acceptIfPending(t.routers[i], c.mainAdmin, "FeeRouter");
            for (uint256 i = 0; i < t.funds.length; i++) _acceptIfPending(t.funds[i], c.mainAdmin, "InsuranceFund");
            for (uint256 i = 0; i < t.vamms.length; i++) _acceptIfPending(t.vamms[i], c.mainAdmin, "vAMM");
            _acceptDefaultAdmin(c.registry, c.mainAdmin, "MarketRegistry");
            _acceptDefaultAdmin(c.vault, c.mainAdmin, "CollateralVault");
            require(c.oldAdmin != address(0), "OLD_ADMIN not set");
            if (c.oldAdmin != c.mainAdmin) _revokeOldAdmin(c.registry, c.vault, c.oldAdmin);
        }
        if (c.acceptOracles) {
            for (uint256 i = 0; i < t.cuOracles.length; i++) _acceptIfPending(t.cuOracles[i], c.oracleAdmin, "CuOracle");
            for (uint256 i = 0; i < t.oracles.length; i++) _acceptIfPending(t.oracles[i], c.oracleAdmin, "Index oracle");
            _acceptIfPending(c.collateralOracle, c.oracleAdmin, "Collateral Oracle");
        }

        vm.stopBroadcast();
    }

    /// @dev Accepts a pending default admin transfer (AccessControlDefaultAdminRules); on a legacy
    ///      AccessControl deployment the role was granted by the cutover and is only checked.
    function _acceptDefaultAdmin(address target, address expectedAdmin, string memory label) internal {
        IAcceptAccessControl ac = IAcceptAccessControl(target);
        bytes32 role = ac.DEFAULT_ADMIN_ROLE();
        if (ac.hasRole(role, expectedAdmin)) {
            console.log(label, "default admin already held", target);
            return;
        }
        (address pending,) = IAcceptDefaultAdminRules(target).pendingDefaultAdmin();
        require(pending == expectedAdmin, "pending default admin mismatch");
        IAcceptDefaultAdminRules(target).acceptDefaultAdminTransfer();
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

    function _acceptIfPending(address target, address expectedOwner, string memory label) internal {
        IOwnable2StepAccept ownable = IOwnable2StepAccept(target);
        if (ownable.owner() == expectedOwner) {
            console.log(label, "already owned", target);
            return;
        }
        require(ownable.pendingOwner() == expectedOwner, "pending owner mismatch");
        ownable.acceptOwnership();
        require(ownable.owner() == expectedOwner, "accept failed");
        console.log(label, "accepted", target);
    }
}
