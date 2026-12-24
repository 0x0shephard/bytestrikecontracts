// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console} from "forge-std/console.sol";
import {
    CutoverBase,
    ICutoverAdminHandover,
    ICutoverIndexPublisher,
    ICutoverLiquidators,
    ICutoverPendingOwner
} from "./CutoverBase.sol";

interface IAccessControlled {
    function DEFAULT_ADMIN_ROLE() external view returns (bytes32);
    function grantRole(bytes32 role, address account) external;
    function revokeRole(bytes32 role, address account) external;
    function hasRole(bytes32 role, address account) external view returns (bool);
}

/// @dev AccessControlDefaultAdminRules (MarketRegistry / CollateralVault deployed from the current
///      sources). Legacy deployments use plain AccessControl and do not implement it.
interface IDefaultAdminRules {
    function defaultAdmin() external view returns (address);
    function pendingDefaultAdmin() external view returns (address newAdmin, uint48 schedule);
    function beginDefaultAdminTransfer(address newAdmin) external;
}

interface IMarketRegistryRoles is IAccessControlled {
    function MARKET_ADMIN_ROLE() external view returns (bytes32);
    function PARAM_ADMIN_ROLE() external view returns (bytes32);
    function PAUSE_GUARDIAN_ROLE() external view returns (bytes32);
}

interface ICollateralVaultRoles is IAccessControlled {
    function VAULT_ADMIN_ROLE() external view returns (bytes32);
}

interface IOwnableDirect {
    function owner() external view returns (address);
    function transferOwnership(address newOwner) external;
}

interface IFeeRouterAdmin is IOwnableDirect {
    function treasuryAdmin() external view returns (address);
    function setTreasuryAdmin(address newTreasuryAdmin) external;
}

interface ICuOracleAdmin {
    function owner() external view returns (address);
    function allowedRoles(address account) external view returns (bool);
    function grantRole(address account) external;
    function revokeRole(address account) external;
    function transferOwnership(address newOwner) external;
    function anchorPublisher() external view returns (address);
    function pendingAnchorPublisher() external view returns (address);
    function setAnchorPublisher(address nominee) external;
    function confirmAnchorPublisher(address expected) external;
    function HANDOVER_ANCHOR_STEP_INTERVAL() external view returns (uint256);
    function minCommitRevealDelay() external view returns (uint256);
}

interface IRegistryMaxAge {
    function minActiveMaxAge(address oracle) external view returns (uint256);
}

/// @dev CuOracle deployed from the current sources; earlier deployments do not implement it.
interface ICuOraclePublisherCount {
    function publisherCount() external view returns (uint256);
}

interface IClearingHouseAdmin is IOwnableDirect {
    function whitelistedLiquidators(address liquidator) external view returns (bool);
    function setWhitelistedLiquidator(address liquidator, bool allowed) external;
    function allowlistManager() external view returns (address);
    function setAllowlistManager(address manager) external;
}

/// @notice Moves ByteStrike admin authority away from a single deployer EOA.
/// @dev Run with the current privileged wallet. Nothing is handed over in one step: every Ownable2Step
///      contract (ClearingHouse included) is left pending to its new owner, and the MarketRegistry and
///      CollateralVault operational roles are granted to the multisigs and revoked from the old admin in
///      the same run, before the delayed default admin transfer starts. The old admin keeps only
///      DEFAULT_ADMIN_ROLE, which cannot be used while its transfer is pending (AdminHandoverRules), so
///      no role changes hands through a window. The multisig then runs AcceptMultisigOwnership, which
///      accepts the pending ownerships and, once its delay has passed, the default admin transfer, and
///      proves it holds DEFAULT_ADMIN_ROLE by sweeping the roles again (audit finding 29). If the
///      multisig addresses were wrong, the old admin can cancel the default admin transfer at once,
///      but its powers stay frozen for a week (HANDOVER_CANCEL_DELAY) from the cancellation unless
///      only that single cancelled address was cancelled in the cooldown and later accepts (cancelling
///      two different addresses sets `ADMIN_HANDOVER_CANCELLED_MIXED` so no acceptance clears early).
///
/// Sign with the current privileged wallet via `--account <keystore-name> --sender <address>`
/// (or `--ledger`); no private key is read from the environment.
///
/// Required env:
/// - MAIN_ADMIN_MULTISIG
/// - ORACLE_ADMIN_MULTISIG
/// - ORACLE_PUBLISHER
/// - ORACLE_ANCHOR_PUBLISHER: every CuOracle's anchor publisher, named on its own rather than taken from the
///   transfer target. Required, and it must differ from ORACLE_ADMIN_MULTISIG (a CuOracle cannot start a
///   transfer while its owner is the anchor publisher), from ORACLE_PUBLISHER and from every retiring key. It must have ACCEPTED the
///   role before this run: run `--sig "nominate()"` with the retiring key first (requires
///   ORACLE_ADMIN_MULTISIG; skips any CuOracle already owned by ORACLE_ADMIN_MULTISIG, with an
///   ownership transfer already pending to ORACLE_ADMIN_MULTISIG or any other address, or in a
///   handover cooldown; clears any stale competing pendingAnchorPublisher and confirms an inherited
///   anchor when anchorPublisher already matches; otherwise nominates it), have it call
///   CuOracle.acceptAnchorPublisher() on each nominated CuOracle, then run the cutover. A
///   CuOracle whose accepted anchor publisher is not this address stops the run before anything is sent,
///   so a mistyped address can never hold the role (it cannot accept) and no transfer starts.
/// - TREASURY_MULTISIG
/// - PAUSE_GUARDIAN_MULTISIG
/// - NEW_LIQUIDATOR: the only liquidator left whitelisted
/// - CLEARING_HOUSE, MARKET_REGISTRY, COLLATERAL_VAULT, FEE_ROUTER, INSURANCE_FUND, CU_ORACLE (zero when no
///   market reads a CuOracle), COLLATERAL_ORACLE: no address has a default, so a value left out stops the
///   run instead of falling back to another chain's address. The set must agree with itself and with the
///   registry's markets (CutoverBase.requireConsistent) before anything is sent.
///
/// - EXPECT_CH_IMPL, EXPECT_VAMM_IMPL, EXPECT_CH_LOGIC, EXPECT_CH_FUNDING, EXPECT_CH_LIQUIDATION,
///   EXPECT_CH_VIEWS and, for each, <NAME>_CODEHASH: the audited build, obtained independently of the
///   deployed state (see README, "Key cutover"). These pins verify ONLY the ClearingHouse UUPS
///   implementation, every listed market's vAMM UUPS implementation, and the four ClearingHouse
///   delegatecall modules (logic, funding, liquidation, views) by address and runtime code hash, here,
///   on acceptance and in the verifier (a missing pin stops the run). Non-proxy contracts
///   (MarketRegistry, CollateralVault, FeeRouter, InsuranceFund, CuOracle, adapters/oracles, collateral
///   Oracle) and proxy shells themselves are NOT covered by these pins and must be verified separately.
///
/// No incoming key (the multisigs, ORACLE_PUBLISHER, NEW_LIQUIDATOR, ALLOWLIST_MANAGER) may equal
/// OLD_ADMIN, OLD_ORACLE_PUBLISHER, an OLD_ORACLE_PUBLISHERS address, OLD_LIQUIDATOR or an
/// OLD_LIQUIDATORS address (CutoverBase.requireFreshKeys).
///
/// Every market is read from MarketRegistry.marketIds, and for each market the run hands over its vAMM,
/// its fee router and its insurance fund (to MAIN_ADMIN_MULTISIG; every router's treasuryAdmin is set to
/// TREASURY_MULTISIG) and every owned contract that controls its index (to ORACLE_ADMIN_MULTISIG):
/// for the registry's oracle and the vAMM's funding oracle, every contract in the adapter chain that
/// has an owner (a CuOracleAdapter / MultiAssetOracleAdapter is followed to the oracle it reads, past
/// any owned wrapper), and the publisher MarketRegistry binds the market to (the index's indexSource(),
/// which the registry must list the vAMM under) with its own chain (CutoverBase.indexControllers).
/// Every CuOracle found that way gets the same publisher handover as CU_ORACLE, and every other one
/// with a publisher() gets ORACLE_PUBLISHER. An index whose publisher cannot be resolved stops the run,
/// as does a contract with neither an owner nor a known underlying oracle, or a publisher without an
/// owner, unless it is listed in OWNERLESS_ORACLES.
///
/// Optional env:
/// - EXTRA_FEE_ROUTERS: comma-separated retired/standby FeeRouter addresses bound to CLEARING_HOUSE
///   (recommended whenever routers were rotated; empty list logs a warning)
/// - EXTRA_INSURANCE_FUNDS: comma-separated retired/standby InsuranceFund addresses bound to CLEARING_HOUSE
///   (recommended whenever insurance funds were rotated; empty list logs a warning)
/// - MARKET_IDS: if set, must name exactly the registry's markets (a cross-check of a runbook list)
/// - OWNERLESS_ORACLES: comma-separated index oracles that have no owner and read no other oracle
/// - RISK_PARAM_MULTISIG defaults to MAIN_ADMIN_MULTISIG
/// - OLD_ADMIN defaults to broadcaster
/// - OLD_ORACLE_PUBLISHER defaults to OLD_ADMIN
/// - OLD_ORACLE_PUBLISHERS: comma-separated roster of EVERY other CuOracle publisher that must retire.
///   CuOracle.allowedRoles is not enumerable on-chain, so build the roster from the oracle's
///   RoleGranted / RoleRevoked events (every address granted and not since revoked) or from the
///   deployment records, and list every key except ORACLE_PUBLISHER. Each roster address is revoked
///   before ownership is handed over, and the run reverts unless all of them are unauthorized
///   afterwards. A CuOracle that reports publisherCount must end with ORACLE_PUBLISHER as its only
///   publisher, so a key missing from the roster fails the run there.
/// - OLD_LIQUIDATOR, OLD_LIQUIDATORS (comma-separated): every liquidator the retiring key whitelisted
///   except NEW_LIQUIDATOR (`requireFreshKeys` refuses `OLD_LIQUIDATORS` containing `NEW_LIQUIDATOR`
///   regardless of whether `NEW_LIQUIDATOR` is already whitelisted), built from the ClearingHouse's
///   LiquidatorWhitelistUpdated events. The ClearingHouse roster
///   (whitelistedLiquidatorCount/At) only lists liquidators whitelisted after the upgrade that added it,
///   so a proxy upgraded in place can hold earlier ones it does not list: these addresses, and OLD_ADMIN,
///   are removed and checked by mapping (whitelistedLiquidators), here, on acceptance and in the verifier.
/// - ALLOWLIST_MANAGER: the ClearingHouse allowlist manager afterwards (default zero: the owner alone)
///
/// Besides the old admin's own holdings, the run revokes what that key granted to other addresses, read
/// from the contracts' enumerations: payout authorizations on every insurance fund (the ClearingHouse
/// keeps its own), whitelisted liquidators (NEW_LIQUIDATOR stays), the allowlist manager, and holders of
/// the MarketRegistry / CollateralVault roles (the multisigs stay). It also requires every vAMM to name
/// MARKET_REGISTRY and CLEARING_HOUSE. Every sweep, the old admin's own registry/vault roles included,
/// runs before the transfer that freezes the contract it touches, so the end-state check requires each
/// role to be held by its multisig alone. AcceptMultisigOwnership repeats the sweep (except
/// `allowlistManager`, which acceptance only verifies against `ALLOWLIST_MANAGER` and never
/// overwrites) and VerifyProtocolKeyState fails on any grantee left.
/// - TRANSFER_COLLATERAL_ORACLE defaults to true (Oracle.sol is Ownable2Step); set false only for a legacy
///   deployment whose collateral Oracle cannot transfer ownership
///
/// The handover window (after this run, before the multisigs accept): every handed-over Ownable contract
/// (ClearingHouse and every vAMM included, upgrades included, the collateral Oracle, funds, routers and
/// oracles) freezes its owner levers while its transfer is pending (HandoverOwnable /
/// HandoverOwnableUpgradeable), and the registry and vault freeze their default admin powers while the
/// default admin transfer is pending (AdminHandoverRules). The retiring key cannot redirect a pending
/// transfer directly to another address (it must cancel first); it can cancel a transfer at once (for a
/// mistyped address), after which levers stay frozen for 7 days (HANDOVER_CANCEL_DELAY) from the
/// cancellation, unless the address that finally accepts is the sole one whose transfer was taken
/// back during that cooldown (a cancel and a restart to the same multisig leaves the multisig
/// nothing frozen once it accepts — unless transfers to two different addresses were cancelled
/// during the same cooldown, which sets `HANDOVER_CANCELLED_MIXED` /
/// `ADMIN_HANDOVER_CANCELLED_MIXED` and keeps setters frozen until cooldown expiry even when
/// restarting to one of them; the acceptance and the verifier require every accepted contract to
/// have no transfer pending and no cooldown left). Prices keep flowing: CuOracle publishers and the ORACLE_PUBLISHER this run
/// names on every MultiAssetOracle / UpdatableETHOracle are not owner levers, and the run first requires
/// every market's index to be readable. Each CuOracle's accepted anchor publisher keeps moving the
/// publishers' band, but bounded: it commits in its own slot (no precedence over the publisher, which
/// cannot block it either), each reveal moves the anchor by at most maxPriceMoveBps, within half of it of
/// the latest non-superseded publisher price while that publisher satisfies `_boundsAnchorStep`
/// (active `allowedRoles`, non-anchor, non-suspended) and published within the 1-hour
/// `HANDOVER_PUBLISHER_PRICE_TTL`, at most once per HANDOVER_ANCHOR_STEP_INTERVAL (10 minutes), and at most
/// maxHandoverDriftBps (default 50%) from the anchor at the window's start. With the default 190 bps (1.9%) band a
/// 40% fall takes 27 steps (the index reaches it 4 h 20 min after the first; positions underwater only
/// at the real price become liquidatable that much later) and a 40% rise 18 steps (2 h 50 min). Against
/// an honest publisher that keeps landing non-superseded publications of the real price (revealing
/// promptly so reveals are not continuously superseded), the anchor publisher cannot hold the index more
/// than about one band from that price; with no publisher landing non-superseded reveals within the TTL
/// (or one it suspended, below) it cannot move the anchor beyond the drift cap, and
/// a real move beyond that cap within one window is followed only up to it. If ORACLE_PUBLISHER (the only
/// publisher, not revocable in the window) turns hostile or gets stuck re-revealing an old price, which
/// through the half-band rule would hold the anchor near that price for the whole window, the anchor
/// publisher calls CuOracle.suspendPublisher(ORACLE_PUBLISHER): until the window ends that publisher's price
/// no longer bounds the anchor publisher and it cannot publish while the anchor publisher has revealed in the
/// current window (whether published or superseded) with a commit timestamp less than CuOracle.handoverPriceBound()
/// ago (min(1 hour, half the smallest adapter maxAge); the anchor publisher cannot reveal a commitment older than
/// that in the window), so the anchor publisher follows the move in the same steps (one full band per 10 minutes
/// whatever minTimeInterval is: its slot ignores it in the window, and a suspended publisher's price never bounds
/// it, even when the publisher re-enters between steps). Publishers cannot be revoked during a handover;
/// `CuOracle` enforces per-publisher commit/reveal clocks (`_lastCommitByPublisher` / `_lastRevealByPublisher`)
/// and a bounded-adapter eviction-hold cap on the shared publisher slot (which limits one abandoned commit,
/// though two publishers taking turns can each start a new hold), rather than a single shared `minTimeInterval`
/// clock.
/// Preflight (`_requireCuOracleMaxAge`) enforces three bounds on every CuOracle with a bounded
/// adapter (`minAge = minActiveMaxAge(cuOracle) != 0`, `step = HANDOVER_ANCHOR_STEP_INTERVAL`,
/// `delay = minCommitRevealDelay`, and the intentionally stricter conservative upper-bound hold
/// `hold = min(2 * delay + 60, min(minAge / 2, 3600) - delay)`, omitting CuOracle's runtime
/// `(maxCommitAge + 1) / 2` cap so margins remain safe even if `maxCommitAge` is raised later):
/// (1) `minAge >= 2 * (step + delay)` as the minimum floor for consecutive anchor steps without
/// extra refreshes (R5-L-7; note that at exact equality `publisherSuspended` uses strict `<`, so the
/// lockout expires right at the next step timestamp, and any late reveal shortens remaining lockout
/// since lockout runs from commit time), (2) `minAge >= 2 * (step + hold)` to buffer reveals delayed
/// up to `hold` (longer reveal delays still require an earlier refresh before commit + bound), and
/// (3) `2 * max(minTimeInterval, delay) + hold + delay <= minAge` (when `minTimeInterval()` is present)
/// for the eviction-hold cadence margin. An anchor publisher reveal at exactly the current anchor (a refresh) is not a step: it
/// is exempt from the 10-minute interval and does not restart it, so if ORACLE_PUBLISHER falls silent the
/// anchor publisher keeps every market fresh by refreshing at least once per maxAge - minCommitRevealDelay
/// of the shortest adapter (suspending the publisher first if its last price is over half a band away).
/// Suspension grants nothing: a hostile anchor publisher gets no more than with a silent publisher (the
/// drift cap). The window lasts until the acceptance plus any cooldown, and an owner in a cooldown can
/// extend it by starting and cancelling another transfer (same drift base, same suspensions). The CuOracle refuses the
/// owner as a publisher, so the retiring key keeps no price right. Emergencies stay covered: PAUSE_GUARDIAN_MULTISIG can pause
/// markets and MAIN_ADMIN_MULTISIG (vault admin, market admin) can pause collateral and unpause markets
/// throughout, and the multisigs can accept at any time (the registry/vault default admin after its
/// current admin delay — initially 1 day, though the outgoing admin can raise it up to 30 days beforehand;
/// the cutover/verification scripts reject a pending delay change and verify delay invariance rather than
/// requiring specifically 1 day), which ends the freeze.
/// The run records a snapshot of the enumerated configuration in CutoverBase.stateSnapshot (proxy
/// implementations and code hashes, ClearingHouse modules and market risk settings, vAMM parameters,
/// registry market configs, router splits, fund grants, oracle publishers and parameters, vault
/// collateral configs, collateral feeds and stale periods), while pause flags, the allowlisted trader
/// set, unenumerated settings, and ordinary operational state are excluded, and writes it to
/// CUTOVER_SNAPSHOT (default deployments/cutover-snapshot-<chainid>.json). AcceptMultisigOwnership and
/// VerifyProtocolKeyState compare the recorded configuration and abort acceptance before broadcast /
/// fail on any mismatch. The snapshot only proves the recorded configuration did not change after the
/// cutover. S-18: the EXPECT_* build pins ONLY cover the ClearingHouse UUPS
/// implementation, every listed market's vAMM UUPS implementation, and the four ClearingHouse
/// delegatecall modules (logic, funding, liquidation, views); they do NOT cover ERC1967Proxy shells or
/// non-proxy contracts (MarketRegistry, CollateralVault, FeeRouter, InsuranceFund, CuOracle, index
/// adapters/oracles, collateral Oracle), which operators must verify separately by deployment codehash.
/// S-16: recordHandoverPins() checks each pending recipient but accepts any live nonce/schedule on-chain
/// (it does not detect a transfer that was cancelled and restarted before pins were recorded). Note that
/// HandoverStarted does not emit the nonce itself, so operators must independently verify the recorded
/// handover nonces and default-admin schedules against historical on-chain state (`handoverNonce()` /
/// `pendingDefaultAdmin()`) or transaction execution data alongside the mined cutover receipts before
/// signing AcceptMultisigOwnership.
///
/// The run ends with end-state checks and reverts unless every handed-over contract (each market's
/// vAMM, router, fund and index oracle owner included) is owned by, or pending to, its new owner and
/// the multisigs hold (or, for a default admin with transfer rules, are pending to receive) the
/// registry/vault admin roles. VerifyProtocolKeyState checks the final state
/// after AcceptMultisigOwnership.
contract MultisigKeyCutover is CutoverBase {
    function run() external {
        execute(loadConfig(msg.sender));
    }

    /// @notice First step, before run(): requires ORACLE_ADMIN_MULTISIG and nominates
    ///         ORACLE_ANCHOR_PUBLISHER as anchor publisher on each eligible CuOracle the cutover hands
    ///         over (skipping any CuOracle already owned by ORACLE_ADMIN_MULTISIG, with an ownership
    ///         transfer already pending to ORACLE_ADMIN_MULTISIG or any other address, or in a
    ///         handover cooldown, and clearing any stale competing pendingAnchorPublisher / confirming
    ///         an inherited anchor if anchorPublisher already matches). The nominee then calls
    ///         acceptAnchorPublisher() on each newly nominated CuOracle; the cutover refuses to start
    ///         until every CuOracle has the accepted anchor publisher.
    function nominate() external {
        executeNominate(loadConfig(msg.sender));
    }

    /// @notice nominate() from an explicit configuration: requires `c.oracleAdmin != address(0)`, skips
    ///         CuOracles already owned by `c.oracleAdmin`, with an ownership transfer already pending
    ///         to `c.oracleAdmin` or any other address, or in cooldown, clears stale competing
    ///         `pendingAnchorPublisher` (and confirms inherited anchor) when `anchorPublisher == anchor`,
    ///         and otherwise nominates `anchor`.
    function executeNominate(Config memory c) public {
        _requireNonZero(c.oracleAdmin, "ORACLE_ADMIN_MULTISIG");
        address anchor = anchorPublisherOf(c);
        requireFreshKeys(c);
        Targets memory t = cutoverTargets(c);
        requireConsistent(c, t);
        // Fail fast before broadcasting if any target CuOracle grants ordinary publisher rights to the anchor.
        for (uint256 i = 0; i < t.cuOracles.length; i++) {
            if (_ownedOrPending(t.cuOracles[i], c.oracleAdmin)) continue;
            if (ICutoverPendingOwner(t.cuOracles[i]).pendingOwner() != address(0)) continue;
            if (_inHandoverCooldown(t.cuOracles[i])) continue;
            require(
                !ICuOracleAdmin(t.cuOracles[i]).allowedRoles(anchor),
                "CuOracle: anchor publisher must not hold ordinary publisher role"
            );
        }
        vm.startBroadcast();
        for (uint256 i = 0; i < t.cuOracles.length; i++) {
            if (_ownedOrPending(t.cuOracles[i], c.oracleAdmin)) continue;
            address curPending = ICutoverPendingOwner(t.cuOracles[i]).pendingOwner();
            if (curPending != address(0)) {
                console.log("CuOracle has pending ownership transfer (skipped in nominate):", t.cuOracles[i], curPending);
                continue;
            }
            if (_inHandoverCooldown(t.cuOracles[i])) {
                console.log("CuOracle in handover cooldown (skipped in nominate):", t.cuOracles[i]);
                continue;
            }
            ICuOracleAdmin oracle = ICuOracleAdmin(t.cuOracles[i]);
            if (oracle.anchorPublisher() == anchor) {
                if (oracle.pendingAnchorPublisher() != address(0)) {
                    oracle.setAnchorPublisher(address(0));
                    console.log("CuOracle stale pending anchor publisher cleared:", t.cuOracles[i]);
                }
                if (_isAnchorInherited(t.cuOracles[i])) {
                    oracle.confirmAnchorPublisher(anchor);
                    console.log("CuOracle inherited anchor publisher confirmed:", t.cuOracles[i], anchor);
                }
            } else if (oracle.pendingAnchorPublisher() != anchor) {
                oracle.setAnchorPublisher(anchor);
                console.log("CuOracle anchor publisher nominated:", t.cuOracles[i], anchor);
            }
        }
        vm.stopBroadcast();
        console.log("Next: the nominee calls acceptAnchorPublisher() on every nominated CuOracle, then run the cutover.");
    }

    function _inHandoverCooldown(address target) internal view returns (bool) {
        (bool ok, bytes memory ret) = target.staticcall(abi.encodeWithSignature("handoverCooldownUntil()"));
        return ok && ret.length == 32 && abi.decode(ret, (uint256)) > block.timestamp;
    }

    function _isAnchorInherited(address target) internal view returns (bool) {
        (bool ok, bytes memory ret) = target.staticcall(abi.encodeWithSignature("anchorInherited()"));
        return ok && ret.length == 32 && abi.decode(ret, (bool));
    }

    /// @notice The whole cutover from an explicit configuration (run() reads it from the environment).
    /// @return snap The state recorded once every handover has started (also written to
    ///         c.snapshotPath when set), which AcceptMultisigOwnership and VerifyProtocolKeyState require
    ///         to be unchanged
    function execute(Config memory c) public returns (Snapshot memory snap) {
        _requireNonZero(c.mainAdmin, "MAIN_ADMIN_MULTISIG");
        _requireNonZero(c.oracleAdmin, "ORACLE_ADMIN_MULTISIG");
        _requireNonZero(c.oraclePublisher, "ORACLE_PUBLISHER");
        _requireNonZero(c.treasury, "TREASURY_MULTISIG");
        _requireNonZero(c.pauseGuardian, "PAUSE_GUARDIAN_MULTISIG");
        _requireNonZero(c.riskParamAdmin, "RISK_PARAM_MULTISIG");
        _requireNonZero(c.newLiquidator, "NEW_LIQUIDATOR");
        // No incoming key may be a retiring one
        requireFreshKeys(c);

        console.log("Multisig key cutover");
        console.log("old admin:", c.oldAdmin);
        console.log("main admin multisig:", c.mainAdmin);
        console.log("risk param multisig:", c.riskParamAdmin);
        console.log("pause guardian multisig:", c.pauseGuardian);
        console.log("oracle admin multisig:", c.oracleAdmin);
        console.log("oracle publisher:", c.oraclePublisher);
        console.log("oracle anchor publisher:", c.anchorPublisher);
        console.log("treasury multisig:", c.treasury);

        Targets memory t = cutoverTargets(c);
        requireConsistent(c, t);
        // I-6: validate OLD_ADMIN against live ClearingHouse owner at cutover initiation
        address chOwner = IOwnableDirect(c.clearingHouse).owner();
        if (chOwner != c.mainAdmin) {
            require(c.oldAdmin == chOwner, "ClearingHouse: OLD_ADMIN != current owner");
        }
        if (ICutoverLiquidators(c.clearingHouse).allowlistEnforced()) {
            require(c.allowlistManager != address(0), "ALLOWLIST_MANAGER required while allowlistEnforced");
        }
        _requireNoPendingAdminDelay(c.registry, "MarketRegistry");
        _requireNoPendingAdminDelay(c.vault, "CollateralVault");
        console.log("MarketRegistry defaultAdminDelay:", ICutoverAdminHandover(c.registry).defaultAdminDelay());
        console.log("CollateralVault defaultAdminDelay:", ICutoverAdminHandover(c.vault).defaultAdminDelay());
        // ORACLE_ANCHOR_PUBLISHER set and apart from the new owner and the publisher, and the publisher apart
        // from the new owner, before anything is sent (as AcceptMultisigOwnership and VerifyProtocolKeyState)
        if (t.cuOracles.length != 0) anchorPublisherOf(c);
        _requireMultisigCode(c, true, true, true, true, true);
        // Every CuOracle's anchor publisher must already have accepted the role (nominate(), then
        // acceptAnchorPublisher by the nominee): a CuOracle refuses to start a transfer without an
        // accepted one, and checking here stops a mistyped address before anything is sent.
        // Also reject conflicting pending owners (while preserving already-owned or correctly-pending
        // reruns), ensure the anchor does not hold ordinary publisher rights, and enforce R5-L-7 /
        // L-2 Row 4 / I-6 maxAge margins.
        for (uint256 i = 0; i < t.cuOracles.length; i++) {
            address expectedAnchor = anchorPublisherOf(c);
            address curPending = ICutoverPendingOwner(t.cuOracles[i]).pendingOwner();
            require(
                curPending == address(0) || curPending == c.oracleAdmin,
                "CuOracle: conflicting pending owner"
            );
            require(
                !ICuOracleAdmin(t.cuOracles[i]).allowedRoles(expectedAnchor),
                "CuOracle: anchor publisher must not hold ordinary publisher role"
            );
            _requireAnchorPublisher(t.cuOracles[i], expectedAnchor);
            if (!_ownedOrPending(t.cuOracles[i], c.oracleAdmin) && !_inHandoverCooldown(t.cuOracles[i])) {
                _requireAnchorConfirmed(t.cuOracles[i]);
            }
            _requireCuOracleMaxAge(t.cuOracles[i], c.registry);
        }
        _requireExpectedImplementations(c, t);
        // No market may enter the handover with a stale index: publish first
        _requireIndexesReadable(c, t);
        address[] memory retiring = retiringPublishers(c);

        vm.startBroadcast();

        _cutoverMarketRegistry(c.registry, c.mainAdmin, c.riskParamAdmin, c.pauseGuardian);
        _cutoverCollateralVault(c.vault, c.mainAdmin);
        // R6-I-11 / I-6: ensure NEW_LIQUIDATOR is listed in both mapping and enumerable roster BEFORE
        // _revokeForeignGrants sweeps old liquidators (and skip writes if already in place for cooldown reruns).
        if (
            !_ownedOrPending(c.clearingHouse, c.mainAdmin) && c.newLiquidator != address(0)
                && !_liquidatorListed(c.clearingHouse, c.newLiquidator)
        ) {
            IClearingHouseAdmin(c.clearingHouse).setWhitelistedLiquidator(c.newLiquidator, true);
            console.log("ClearingHouse new liquidator whitelisted:", c.newLiquidator);
        }
        // Every change to a given contract comes before the transfer that freezes that contract. Note
        // that `_cutoverClearingHouse` starts the ClearingHouse transfer before updating routers,
        // insurance funds, vAMMs, and oracles below, so after an interrupted run, a started
        // ClearingHouse transfer does NOT mean all subsequent router/oracle changes completed.
        _revokeForeignGrants(c, t);
        _cutoverClearingHouse(c.clearingHouse, c.mainAdmin, c.oldLiquidator, c.newLiquidator);
        for (uint256 i = 0; i < t.routers.length; i++) _cutoverFeeRouter(t.routers[i], c.mainAdmin, c.treasury);
        for (uint256 i = 0; i < t.funds.length; i++) _cutoverInsuranceFund(t.funds[i], c.mainAdmin);
        for (uint256 i = 0; i < t.vamms.length; i++) _transferDirectOwner("vAMM pending owner", t.vamms[i], c.mainAdmin);
        for (uint256 i = 0; i < t.cuOracles.length; i++) {
            _cutoverCuOracle(t.cuOracles[i], c.oracleAdmin, c.oraclePublisher, retiring);
        }
        for (uint256 i = 0; i < t.oracles.length; i++) {
            if (!_ownedOrPending(t.oracles[i], c.oracleAdmin)) {
                _handOverIndexPublisher(t.oracles[i], c.oraclePublisher);
                _transferDirectOwner("Index oracle pending owner", t.oracles[i], c.oracleAdmin);
            }
        }
        if (c.transferCollateralOracle) {
            _transferDirectOwner("Collateral Oracle", c.collateralOracle, c.oracleAdmin);
        } else {
            console.log("WARNING: Collateral Oracle transfer skipped (TRANSFER_COLLATERAL_ORACLE=false).");
        }
        // Last: the registry and vault default admin transfers. Once started, the default admin can no
        // longer grant or revoke anything (AdminHandoverRules), so every role change above comes first.
        _handOverDefaultAdmin(c.registry, c.mainAdmin, "MarketRegistry");
        _handOverDefaultAdmin(c.vault, c.mainAdmin, "CollateralVault");

        vm.stopBroadcast();

        // End-state checks: fail the run if anything is still controlled by the old admin.
        _requireRolesHandedOff(c.registry, c.vault, c.mainAdmin);
        _requireHandedOff(c.clearingHouse, c.mainAdmin, "ClearingHouse not handed off");
        _requireFrozenHandover(c.clearingHouse, c.mainAdmin, "ClearingHouse");
        for (uint256 i = 0; i < t.routers.length; i++) {
            _requireHandedOff(t.routers[i], c.mainAdmin, "FeeRouter not handed off");
            _requireFrozenHandover(t.routers[i], c.mainAdmin, "FeeRouter");
            require(IFeeRouterAdmin(t.routers[i]).treasuryAdmin() == c.treasury, "FeeRouter treasuryAdmin not handed off");
        }
        for (uint256 i = 0; i < t.funds.length; i++) {
            _requireHandedOff(t.funds[i], c.mainAdmin, "InsuranceFund not handed off");
            _requireFrozenHandover(t.funds[i], c.mainAdmin, "InsuranceFund");
        }
        for (uint256 i = 0; i < t.vamms.length; i++) {
            _requireHandedOff(t.vamms[i], c.mainAdmin, "vAMM not handed off");
            _requireFrozenHandover(t.vamms[i], c.mainAdmin, "vAMM");
            _requireVammBindings(t.vamms[i], c.registry, c.clearingHouse);
        }
        _requireNoForeignGrants(c, t);
        for (uint256 i = 0; i < t.cuOracles.length; i++) {
            _requireHandedOff(t.cuOracles[i], c.oracleAdmin, "CuOracle not handed off");
            _requireFrozenHandover(t.cuOracles[i], c.oracleAdmin, "CuOracle");
            _requirePublishersRetired(t.cuOracles[i], c.oraclePublisher, retiring);
            _requireAnchorPublisher(t.cuOracles[i], anchorPublisherOf(c));
        }
        for (uint256 i = 0; i < t.oracles.length; i++) {
            _requireHandedOff(t.oracles[i], c.oracleAdmin, "Index oracle not handed off");
            _requireFrozenHandover(t.oracles[i], c.oracleAdmin, "Index oracle");
        }
        _requireIndexPublishers(t, c.oraclePublisher);
        if (c.transferCollateralOracle) {
            _requireHandedOff(c.collateralOracle, c.oracleAdmin, "Collateral Oracle not handed off");
            _requireFrozenHandover(c.collateralOracle, c.oracleAdmin, "Collateral Oracle");
        }

        _checkParams(c, t);

        // Record the configuration enumerated by CutoverBase.stateSnapshot (implementations, modules,
        // feeds, market/vault/router/fund configs; pause flags, the allowlisted trader set, unenumerated
        // settings, and ordinary operational state are excluded); any mismatch in recorded configuration
        // aborts AcceptMultisigOwnership before broadcast and fails VerifyProtocolKeyState. Record
        // handover pins separately via recordHandoverPins() AFTER broadcast mines so default-admin
        // schedules reflect the mined block timestamp rather than local simulation.
        snap = stateSnapshot(c, t);
        if (bytes(c.snapshotPath).length != 0) writeSnapshot(snap, c.snapshotPath);

        console.log("Cutover submission complete. The old admin holds no registry/vault role but a frozen default admin.");
        console.log("Every owner lever (upgrades included) is frozen until accepted; transfers cannot be redirected.");
        console.log("Keep the snapshot file: AcceptMultisigOwnership and VerifyProtocolKeyState require it unchanged.");
        console.log("After broadcast mines, run `MultisigKeyCutover --sig \"recordHandoverPins()\"` to pin nonces/schedules.");
        console.log("Next: main multisig runs AcceptMultisigOwnership (OLD_ADMIN set) to accept ClearingHouse,");
        console.log("vAMMs, fee routers, insurance funds and the registry/vault default admin.");
        console.log("CuOracles, index oracles and the Collateral Oracle must be accepted by the oracle admin multisig.");
    }

    /// @notice Read-only post-broadcast step: records live mined handover nonces and default-admin
    ///         schedules to CUTOVER_HANDOVER_PINS (used by AcceptMultisigOwnership to pin acceptance).
    /// @dev S-16: This helper verifies that each pending handover names the expected recipient
    ///      (`pendingOwner` / `pendingAdmin`) with a nonzero nonce/schedule, NOT that no cancel/restart
    ///      changed the nonce or schedule before recording. Because `HandoverStarted` does not emit the
    ///      nonce, operators MUST cross-check the written nonces and schedules against historical
    ///      on-chain state (`handoverNonce()` / `pendingDefaultAdmin()`) or transaction execution data
    ///      alongside mined cutover receipts before signing AcceptMultisigOwnership.
    function recordHandoverPins() external returns (HandoverPin[] memory pins) {
        return recordHandoverPins(loadConfig(msg.sender));
    }

    function recordHandoverPins(Config memory c) public returns (HandoverPin[] memory pins) {
        _requireNonZero(c.mainAdmin, "MAIN_ADMIN_MULTISIG");
        address oracleAdmin = c.oracleAdmin == address(0) ? c.mainAdmin : c.oracleAdmin;
        Targets memory t = cutoverTargets(c);
        requireConsistent(c, t);
        pins = collectHandoverPins(c, t);
        uint256 mainOwnableEnd = 1 + t.routers.length + t.funds.length + t.vamms.length;
        uint256 n;
        for (uint256 i = 0; i < pins.length; i++) {
            address target = pins[i].target;
            if (pins[i].isAdmin) {
                if (pins[i].pendingAdmin == address(0) && IDefaultAdminRules(target).defaultAdmin() == c.mainAdmin) {
                    continue;
                }
                require(pins[i].pendingAdmin == c.mainAdmin && pins[i].schedule != 0, "admin handover not pending");
            } else {
                address expectedOwner = i < mainOwnableEnd ? c.mainAdmin : oracleAdmin;
                address owner_ = IOwnableDirect(target).owner();
                address pending = ICutoverPendingOwner(target).pendingOwner();
                if (pending == address(0) && owner_ == expectedOwner) {
                    continue;
                }
                require(pins[i].nonce != 0, "ownable handover nonce zero");
                require(pending == expectedOwner, "ownable handover not pending");
            }
            pins[n++] = pins[i];
        }
        require(n != 0, "no pending handovers");
        assembly {
            mstore(pins, n)
        }
        if (bytes(c.handoverPinsPath).length != 0) {
            writeHandoverPins(pins, c.handoverPinsPath);
        }
    }

    /// @dev Revokes what the old key granted to other addresses, read from each contract's enumeration:
    ///      payout authorizations on every fund (the ClearingHouse keeps its own), every whitelisted
    ///      liquidator but NEW_LIQUIDATOR, an allowlist manager other than ALLOWLIST_MANAGER, and every
    ///      registry/vault role holder other than the multisigs, the old admin included.
    ///      S-14: skips contracts already handed over to their target multisig so a partial broadcast
    ///      can resume cleanly; end-state checks still enforce every invariant afterwards.
    function _revokeForeignGrants(Config memory c, Targets memory t) internal {
        for (uint256 i = 0; i < t.funds.length; i++) {
            if (!_ownedOrPending(t.funds[i], c.mainAdmin)) _revokeFundGrantees(t.funds[i], c.clearingHouse);
        }
        if (!_ownedOrPending(c.clearingHouse, c.mainAdmin)) {
            _revokeLiquidators(c.clearingHouse, c.newLiquidator);
            _revokeRetiredLiquidators(c.clearingHouse, retiredLiquidators(c));
            if (IClearingHouseAdmin(c.clearingHouse).allowlistManager() != c.allowlistManager) {
                IClearingHouseAdmin(c.clearingHouse).setAllowlistManager(c.allowlistManager);
            }
        }
        // The old admin's own registry/vault roles go too, in the same run that grants them to the
        // multisigs: once the default admin transfer starts nobody can revoke them until acceptance
        IMarketRegistryRoles r = IMarketRegistryRoles(c.registry);
        if (!_holdsOrPendingDefaultAdmin(r, c.mainAdmin)) {
            _revokeRoleExtras(c.registry, r.MARKET_ADMIN_ROLE(), c.mainAdmin, c.mainAdmin);
            _revokeRoleExtras(c.registry, r.PARAM_ADMIN_ROLE(), c.riskParamAdmin, c.riskParamAdmin);
            _revokeRoleExtras(c.registry, r.PAUSE_GUARDIAN_ROLE(), c.pauseGuardian, c.pauseGuardian);
        }
        ICollateralVaultRoles v = ICollateralVaultRoles(c.vault);
        if (!_holdsOrPendingDefaultAdmin(v, c.mainAdmin)) {
            _revokeRoleExtras(c.vault, v.VAULT_ADMIN_ROLE(), c.mainAdmin, c.mainAdmin);
        }
    }

    function _requireNoForeignGrants(Config memory c, Targets memory t) internal view {
        for (uint256 i = 0; i < t.funds.length; i++) {
            bool isLive = t.funds[i] == c.insuranceFund || _isLiveMarketFund(c.registry, t.marketIds, t.funds[i]);
            _requireFundGrantees(t.funds[i], c.clearingHouse, isLive);
        }
        _requireClearingHouseGrants(c.clearingHouse, c.newLiquidator, c.allowlistManager);
        _requireLiquidatorsRetired(c.clearingHouse, retiredLiquidators(c));
        IMarketRegistryRoles r = IMarketRegistryRoles(c.registry);
        _requireSoleHolder(c.registry, r.MARKET_ADMIN_ROLE(), c.mainAdmin, "MarketRegistry: market admin set differs");
        _requireSoleHolder(c.registry, r.PARAM_ADMIN_ROLE(), c.riskParamAdmin, "MarketRegistry: param admin set differs");
        _requireSoleHolder(c.registry, r.PAUSE_GUARDIAN_ROLE(), c.pauseGuardian, "MarketRegistry: pause guardian set differs");
        _requireSoleHolder(
            c.vault, ICollateralVaultRoles(c.vault).VAULT_ADMIN_ROLE(), c.mainAdmin, "CollateralVault: vault admin set differs"
        );
    }

    function _cutoverMarketRegistry(
        address registry,
        address mainAdmin,
        address riskParamAdmin,
        address pauseGuardian
    ) internal {
        IMarketRegistryRoles r = IMarketRegistryRoles(registry);
        if (_holdsOrPendingDefaultAdmin(r, mainAdmin)) return;
        bytes32 marketAdmin = r.MARKET_ADMIN_ROLE();
        bytes32 paramAdmin = r.PARAM_ADMIN_ROLE();
        bytes32 pauseRole = r.PAUSE_GUARDIAN_ROLE();

        _grantRoleIfMissing(r, marketAdmin, mainAdmin, "MarketRegistry MARKET_ADMIN_ROLE");
        _grantRoleIfMissing(r, paramAdmin, riskParamAdmin, "MarketRegistry PARAM_ADMIN_ROLE");
        _grantRoleIfMissing(r, pauseRole, pauseGuardian, "MarketRegistry PAUSE_GUARDIAN_ROLE");

        // The old admin's own roles are revoked in _revokeForeignGrants, before the default admin
        // transfer starts. It keeps only DEFAULT_ADMIN_ROLE, frozen until the multisig accepts.
    }

    function _cutoverCollateralVault(address vault, address mainAdmin) internal {
        ICollateralVaultRoles v = ICollateralVaultRoles(vault);
        if (_holdsOrPendingDefaultAdmin(v, mainAdmin)) return;
        bytes32 vaultAdmin = v.VAULT_ADMIN_ROLE();

        _grantRoleIfMissing(v, vaultAdmin, mainAdmin, "CollateralVault VAULT_ADMIN_ROLE");

        // The old admin's VAULT_ADMIN_ROLE is revoked in _revokeForeignGrants, as above.
    }

    /// @dev Starts the delayed two-step default admin transfer (AccessControlDefaultAdminRules). The
    ///      registry/vault must freeze the outgoing default admin while it is pending (AdminHandoverRules):
    ///      a deployment without that freeze would leave the retiring key every admin power until the
    ///      multisig accepts, so it stops the run.
    function _handOverDefaultAdmin(address target, address mainAdmin, string memory label) internal {
        _requireAdminFreeze(target, label);
        if (IDefaultAdminRules(target).defaultAdmin() == mainAdmin) return;
        (address pending,) = IDefaultAdminRules(target).pendingDefaultAdmin();
        if (pending != mainAdmin) {
            IDefaultAdminRules(target).beginDefaultAdminTransfer(mainAdmin);
            console.log("default admin transfer started", label, mainAdmin);
        }
    }

    function _requireAnchorConfirmed(address cuOracle) internal view {
        (bool ok, bytes memory ret) = cuOracle.staticcall(abi.encodeWithSignature("anchorInherited()"));
        if (ok && ret.length == 32) {
            require(!abi.decode(ret, (bool)), "CuOracle: confirm inherited anchorPublisher before handover");
        }
    }

    /// @dev True iff `who` is both whitelisted in the mapping and present in the enumerable liquidator roster.
    function _liquidatorListed(address clearingHouse, address who) internal view returns (bool) {
        ICutoverLiquidators ch = ICutoverLiquidators(clearingHouse);
        if (!ch.whitelistedLiquidators(who)) return false;
        for (uint256 i = ch.whitelistedLiquidatorCount(); i > 0; i--) {
            if (ch.whitelistedLiquidatorAt(i - 1) == who) return true;
        }
        return false;
    }

    function _cutoverClearingHouse(
        address clearingHouse,
        address mainAdmin,
        address oldLiquidator,
        address newLiquidator
    ) internal {
        if (_ownedOrPending(clearingHouse, mainAdmin)) return;
        if (newLiquidator != address(0) && !_liquidatorListed(clearingHouse, newLiquidator)) {
            IClearingHouseAdmin(clearingHouse).setWhitelistedLiquidator(newLiquidator, true);
            console.log("ClearingHouse new liquidator whitelisted:", newLiquidator);
        }
        if (oldLiquidator != address(0) && IClearingHouseAdmin(clearingHouse).whitelistedLiquidators(oldLiquidator)) {
            IClearingHouseAdmin(clearingHouse).setWhitelistedLiquidator(oldLiquidator, false);
            console.log("ClearingHouse old liquidator removed:", oldLiquidator);
        }
        _transferDirectOwner("ClearingHouse", clearingHouse, mainAdmin);
    }

    function _cutoverFeeRouter(address feeRouter, address mainAdmin, address treasury) internal {
        if (_ownedOrPending(feeRouter, mainAdmin)) return;
        IFeeRouterAdmin router = IFeeRouterAdmin(feeRouter);
        if (router.treasuryAdmin() != treasury) {
            router.setTreasuryAdmin(treasury);
            console.log("FeeRouter treasuryAdmin set:", treasury);
        }
        _transferDirectOwner("FeeRouter pending owner", feeRouter, mainAdmin);
    }

    /// @dev A MultiAssetOracle / UpdatableETHOracle publishes through ORACLE_PUBLISHER from now on: its
    ///      rights are not owner levers, so prices keep flowing during the handover. The retiring key
    ///      keeps no publishing right on it once its transfer is accepted (an owner may publish only
    ///      while its levers are live, and ORACLE_PUBLISHER is never a retiring key)
    function _handOverIndexPublisher(address oracle, address oraclePublisher) internal {
        try ICutoverIndexPublisher(oracle).publisher() returns (address current) {
            if (current != oraclePublisher) {
                ICutoverIndexPublisher(oracle).setPublisher(oraclePublisher);
                console.log("Index oracle publisher set:", oracle, oraclePublisher);
            }
        } catch {}
    }

    function _cutoverInsuranceFund(address insuranceFund, address mainAdmin) internal {
        _transferDirectOwner("InsuranceFund pending owner", insuranceFund, mainAdmin);
    }

    /// @dev The roster of CuOracle publishers to retire, read from the environment (see retiringPublishers).
    function _retiringPublishers(address oldOraclePublisher) internal view returns (address[] memory) {
        Config memory c;
        c.oldOraclePublisher = oldOraclePublisher;
        c.oldOraclePublishers = vm.envOr("OLD_ORACLE_PUBLISHERS", ",", new address[](0));
        return retiringPublishers(c);
    }

    /// @dev Grants the new publisher, revokes every roster address, then starts the ownership
    ///      transfer. Every revocation happens before the handoff, while the old owner can still do it.
    function _cutoverCuOracle(
        address cuOracle,
        address oracleAdmin,
        address oraclePublisher,
        address[] memory retiringPublishers
    ) internal {
        if (_ownedOrPending(cuOracle, oracleAdmin)) return;
        ICuOracleAdmin oracle = ICuOracleAdmin(cuOracle);
        if (!oracle.allowedRoles(oraclePublisher)) {
            oracle.grantRole(oraclePublisher);
            console.log("CuOracle publisher granted:", oraclePublisher);
        }
        for (uint256 i = 0; i < retiringPublishers.length; i++) {
            address retiring = retiringPublishers[i];
            if (retiring == address(0) || retiring == oraclePublisher) continue;
            if (oracle.allowedRoles(retiring)) {
                oracle.revokeRole(retiring);
                console.log("CuOracle old publisher revoked:", retiring);
            }
        }
        if (oracle.owner() != oracleAdmin) {
            oracle.transferOwnership(oracleAdmin);
            console.log("CuOracle owner transfer started:", oracleAdmin);
        }
    }

    /// @dev Post-cutover check: the new publisher is authorized and no roster address still is. On a
    ///      CuOracle that counts its publishers the new publisher must be the only one left, which
    ///      also catches a retired key that was left off the roster.
    function _requirePublishersRetired(
        address cuOracle,
        address oraclePublisher,
        address[] memory retiringPublishers
    ) internal view {
        ICuOracleAdmin oracle = ICuOracleAdmin(cuOracle);
        require(oracle.allowedRoles(oraclePublisher), "CuOracle: new publisher not authorized");
        for (uint256 i = 0; i < retiringPublishers.length; i++) {
            address retiring = retiringPublishers[i];
            if (retiring == address(0) || retiring == oraclePublisher) continue;
            require(!oracle.allowedRoles(retiring), "CuOracle: retired publisher still authorized");
        }
        try ICuOraclePublisherCount(cuOracle).publisherCount() returns (uint256 count) {
            require(count == 1, "CuOracle: publisher missing from OLD_ORACLE_PUBLISHERS");
        } catch {
            console.log("NOTE: this CuOracle does not count publishers; the roster must be complete.");
        }
    }

    function _requireHandedOff(address target, address newOwner, string memory err) internal view {
        require(_ownedOrPending(target, newOwner), err);
    }

    function _requireRolesHandedOff(address registry, address vault, address mainAdmin) internal view {
        IMarketRegistryRoles r = IMarketRegistryRoles(registry);
        require(_holdsOrPendingDefaultAdmin(r, mainAdmin), "MarketRegistry admin not handed off");
        require(r.hasRole(r.MARKET_ADMIN_ROLE(), mainAdmin), "MarketRegistry market admin not handed off");
        ICollateralVaultRoles v = ICollateralVaultRoles(vault);
        require(_holdsOrPendingDefaultAdmin(v, mainAdmin), "CollateralVault admin not handed off");
        require(v.hasRole(v.VAULT_ADMIN_ROLE(), mainAdmin), "CollateralVault vault admin not handed off");
    }

    function _holdsOrPendingDefaultAdmin(IAccessControlled target, address account) internal view returns (bool) {
        if (target.hasRole(target.DEFAULT_ADMIN_ROLE(), account)) return true;
        try IDefaultAdminRules(address(target)).pendingDefaultAdmin() returns (address pending, uint48) {
            return pending == account;
        } catch {
            return false;
        }
    }

    function _grantRoleIfMissing(IAccessControlled target, bytes32 role, address account, string memory label) internal {
        if (!target.hasRole(role, account)) {
            target.grantRole(role, account);
            console.log("granted", label, account);
        }
    }

    function _transferDirectOwner(string memory label, address target, address newOwner) internal {
        if (_ownedOrPending(target, newOwner)) return;
        IOwnableDirect ownable = IOwnableDirect(target);
        if (ownable.owner() != newOwner) {
            ownable.transferOwnership(newOwner);
            console.log(label, target, newOwner);
        }
    }

    /// @dev Enforces handover lockout and eviction-hold cadence margins on bounded CuOracle adapters.
    ///      Intentionally uses the stricter conservative upper-bound hold
    ///      `min(2 * delay + 60, bound - delay)` (omitting CuOracle's runtime `(maxCommitAge + 1) / 2`
    ///      cap) so preflight margins remain safe even if `maxCommitAge` is raised later.
    function _requireCuOracleMaxAge(address cuOracle, address registry) internal view {
        (bool ok, bytes memory ret) =
            registry.staticcall(abi.encodeCall(IRegistryMaxAge.minActiveMaxAge, (cuOracle)));
        require(ok && ret.length == 32, "MarketRegistry missing minActiveMaxAge");
        uint256 minAge = abi.decode(ret, (uint256));
        if (minAge == 0) return;
        uint256 step = ICuOracleAdmin(cuOracle).HANDOVER_ANCHOR_STEP_INTERVAL();
        uint256 delay = ICuOracleAdmin(cuOracle).minCommitRevealDelay();
        require(minAge >= 2 * (step + delay), "CuOracle adapter maxAge too short for handover lockout");
        uint256 bound = minAge / 2 < 3600 ? minAge / 2 : 3600;
        uint256 maxHold = bound > delay ? bound - delay : 0;
        uint256 hold = 2 * delay + 60 < maxHold ? 2 * delay + 60 : maxHold;
        require(minAge >= 2 * (step + hold), "CuOracle adapter maxAge lacks late-reveal handover margin");
        (bool okI, bytes memory retI) = cuOracle.staticcall(abi.encodeWithSignature("minTimeInterval()"));
        if (okI && retI.length == 32) {
            uint256 interval = abi.decode(retI, (uint256));
            uint256 cadenceStep = interval > delay ? interval : delay;
            require(2 * cadenceStep + hold + delay <= minAge, "CuOracle cadence lacks eviction-hold margin");
        }
    }

}
