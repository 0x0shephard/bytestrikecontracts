// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {vAMM} from "../src/vAMM.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {IOracle} from "../src/Interfaces/IOracle.sol";
import {IVAMM} from "../src/Interfaces/IVAMM.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ChainGuard} from "./ChainGuard.sol";
import {IndexWiring} from "./IndexWiring.sol";
import {SafeOiCaps} from "./SafeOiCaps.sol";

/// @title Upgrade vAMM with Reserve Protection
/// @notice Upgrades a configured Sepolia vAMM proxy implementation to add minimum reserve protection.
/// @dev Targets the single configured `VAMM_PROXY` address below (a legacy Sepolia proxy not listed in
///      current `deployments/*`). Reserve reset, post-reset OI cap reconciliation/logging, and minimum
///      reserve floors run only when open interest is zero and the listed market is paused; with
///      non-zero OI or an unpaused market, those steps are skipped with a warning.
contract UpgradeVAMMWithReserveProtection is Script {

    // Configured legacy Sepolia proxy address (not listed in current deployments/*)
    address constant VAMM_PROXY = 0x3f9b634b9f09e7F8e84348122c86d3C2324841b5;

    // Minimum reserves to prevent depletion (1% of the 1B-base target reset)
    uint256 constant MIN_RESERVE_BASE = 10_000_000e18;  // 10M GPU-HRS minimum
    uint256 constant MIN_RESERVE_QUOTE = 37_900_000e18; // 37.9M USDC minimum (at $3.79 price)

    // New reserves to reset to (10x larger than before). The target price is the index read from the
    // vAMM's own oracle when the script runs; resetReserves bounds it by the index again at execution.
    uint256 constant NEW_BASE_RESERVE = 1_000_000_000e18; // 1 billion GPU-HRS

    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);

        console.log("=================================");
        console.log("Upgrading vAMM with Reserve Protection");
        console.log("=================================");
        console.log("Proxy Address:", VAMM_PROXY);
        console.log("");

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        // The upgraded vAMM prices funding from its index's price history and a registry that pokes it
        // on every publish; a market still on a getPrice-only index would accrue nothing.
        IndexWiring.requireWired(VAMM_PROXY, vAMM(VAMM_PROXY).registry());
        vm.startBroadcast();

        // Deploy new implementation
        console.log("Deploying new vAMM implementation...");
        vAMM newImpl = new vAMM();
        console.log("New Implementation:", address(newImpl));

        // Upgrade the proxy
        console.log("");
        console.log("Upgrading proxy to new implementation...");
        vAMM proxy = vAMM(VAMM_PROXY);
        proxy.upgradeToAndCall(address(newImpl), abi.encodeCall(vAMM.requireIndexHistory, ()));
        console.log("Proxy upgraded successfully!");

        // S-20: enforce vAMM zero-fee invariant after upgrade
        if (proxy.feeBps() != 0) {
            proxy.setParams(0, proxy.frMaxBpsPerHour(), proxy.kFundingX18());
            console.log("Cleared legacy nonzero vAMM feeBps to 0");
        }

        // Reset reserves to rescue from depleted state only when open interest is zero AND the listed
        // market is paused (S-19 / I-3). Minimum reserves are also applied only when live post-reset
        // reserves satisfy vAMM.MAX_FLOOR_BPS (at most half of each live reserve, audit finding 27).
        console.log("");
        bool floorsSet;
        bool markClamped;
        (bool listed, bytes32 listedMarketId, bool pausedOk) = _checkPausedIfListed(proxy);
        if (proxy.totalLongOI() == 0 && proxy.totalShortOI() == 0 && pausedOk) {
            (uint128 oldDefaultGross, uint128 oldDefaultNet) = _captureDefaultCaps(proxy, listed, listedMarketId);
            console.log("Resetting reserves to rescue vAMM...");
            uint256 indexPriceX18 = IOracle(proxy.oracle()).getPrice();
            console.log("  New Price (index):", indexPriceX18);
            console.log("  New Base Reserve:", NEW_BASE_RESERVE / 1e18, "GPU-HRS");
            uint256 newQuoteReserve = (NEW_BASE_RESERVE * indexPriceX18) / 1e18;
            console.log("  New Quote Reserve:", newQuoteReserve / 1e18, "USDC");

            proxy.resetReserves(indexPriceX18, NEW_BASE_RESERVE);
            console.log("Reserves reset successfully!");

            // Check 1 bps completion tolerance against index (vAMM clamps each resetReserves to <= 10% step).
            uint256 postMark = proxy.getMarkPrice();
            uint256 diff = postMark > indexPriceX18 ? postMark - indexPriceX18 : indexPriceX18 - postMark;
            if (diff * 10_000 > indexPriceX18) {
                markClamped = true;
                console.log("WARNING: Post-reset mark is still >1 bps from index (clamped by 10% step limit); keep market paused and re-run after 1h cooldown.");
            }

            // Reconcile ClearingHouse OI caps (and log the update or operator warning) for the new
            // reserve depth when listed and controllable; runs only inside this zero-OI + paused branch
            // (skipped with a warning below when OI is non-zero or the listed market is not paused).
            _reconcileCapsAfterReset(proxy, oldDefaultGross, oldDefaultNet);

            (uint256 baseNow, uint256 quoteNow) = proxy.getReserves();
            uint256 maxBaseFloor = (baseNow * proxy.MAX_FLOOR_BPS()) / 10_000;
            uint256 maxQuoteFloor = (quoteNow * proxy.MAX_FLOOR_BPS()) / 10_000;
            if (MIN_RESERVE_BASE <= maxBaseFloor && MIN_RESERVE_QUOTE <= maxQuoteFloor) {
                console.log("");
                console.log("Setting minimum reserves...");
                console.log("  Min Base Reserve:", MIN_RESERVE_BASE / 1e18, "GPU-HRS");
                console.log("  Min Quote Reserve:", MIN_RESERVE_QUOTE / 1e18, "USDC");
                proxy.setMinReserves(MIN_RESERVE_BASE, MIN_RESERVE_QUOTE);
                floorsSet = true;
                console.log("Minimum reserves set!");
            } else {
                console.log("WARNING: Post-reset reserves cannot support target floors under MAX_FLOOR_BPS; deferring setMinReserves.");
            }
        } else if (!pausedOk) {
            console.log("WARNING: Listed market is NOT paused; skipping resetReserves and setMinReserves (pause market first, then re-run).");
        } else {
            console.log("WARNING: Open interest is non-zero; skipping resetReserves and setMinReserves (close OI first, then re-run).");
        }

        // Verify the upgrade
        console.log("");
        console.log("Verifying upgrade...");
        (uint256 baseReserve, uint256 quoteReserve) = proxy.getReserves();
        console.log("  Current Base Reserve:", baseReserve / 1e18);
        console.log("  Current Quote Reserve:", quoteReserve / 1e18);

        uint256 markPrice = proxy.getMarkPrice();
        console.log(string.concat("  Current Mark Price: $", formatUsd2(markPrice)));

        vm.stopBroadcast();

        console.log("");
        console.log("=================================");
        if (markClamped) {
            console.log("Upgrade Partially Complete (additional reset step required after 1h cooldown; keep market paused)!");
        } else {
            console.log("Upgrade Complete!");
        }
        console.log("=================================");
        if (floorsSet && !markClamped) {
            console.log("vAMM is now protected against reserve depletion");
            console.log("Positions can now be closed properly");
        } else {
            console.log("vAMM implementation upgraded (reserve reset/floors incomplete; see warning above)");
        }
    }

    function _checkPausedIfListed(vAMM proxy) internal view returns (bool listed, bytes32 marketId, bool pausedOk) {
        address regAddr = proxy.registry();
        if (regAddr == address(0)) return (false, bytes32(0), true);
        MarketRegistry reg = MarketRegistry(regAddr);
        uint256 count = reg.marketCount();
        for (uint256 i = 0; i < count; i++) {
            bytes32 id = reg.marketIds(i);
            if (reg.getMarket(id).vamm == address(proxy)) {
                return (true, id, reg.isPaused(id));
            }
        }
        return (false, bytes32(0), true);
    }

    function _captureDefaultCaps(vAMM proxy, bool listed, bytes32 marketId)
        internal
        view
        returns (uint128 oldDefaultGross, uint128 oldDefaultNet)
    {
        if (!listed) return (0, 0);
        address chAddr = proxy.clearinghouse();
        if (chAddr == address(0)) return (0, 0);
        (uint256 imrBps,, uint256 liqPenaltyBps,,,) = ClearingHouse(payable(chAddr)).marketRiskParams(marketId);
        if (!(imrBps > liqPenaltyBps && imrBps <= 10_000)) return (0, 0);
        (uint256 reserveBase,) = proxy.getReserves();
        uint256 lOI = proxy.totalLongOI();
        uint256 sOI = proxy.totalShortOI();
        if (reserveBase > type(uint256).max - lOI || reserveBase + lOI <= sOI) return (0, 0);
        uint256 x0 = reserveBase + lOI - sOI;
        uint128 m = SafeOiCaps.computeSafeMaxOneSideOI(x0, imrBps, liqPenaltyBps);
        uint256 net = (2 * uint256(m)) / 3;
        if (net == 0 || net > type(uint128).max / 2) return (0, 0);
        oldDefaultNet = uint128(net);
        oldDefaultGross = oldDefaultNet * 2;
    }

    /// @notice Formats an 18-decimal WAD USD price as `<integer>.<2-digit cents>` (truncating sub-cent dust).
    function formatUsd2(uint256 priceX18) public pure returns (string memory) {
        uint256 dollars = priceX18 / 1e18;
        uint256 cents = (priceX18 % 1e18) / 1e16;
        return string.concat(vm.toString(dollars), cents < 10 ? ".0" : ".", vm.toString(cents));
    }

    /// @dev 1-argument wrapper preserved for R9UpgradeVammHarness compatibility (treats existing caps as non-default).
    function _reconcileCapsAfterReset(vAMM proxy) internal {
        _reconcileCapsAfterReset(proxy, 0, 0);
    }

    function _reconcileCapsAfterReset(vAMM proxy, uint128 oldDefaultGross, uint128 oldDefaultNet) internal {
        address regAddr = proxy.registry();
        address chAddr = proxy.clearinghouse();
        if (regAddr == address(0) || chAddr == address(0)) {
            console.log("WARNING: vAMM registry/clearinghouse unset; skipping OI cap reconciliation.");
            return;
        }
        MarketRegistry reg = MarketRegistry(regAddr);
        uint256 count = reg.marketCount();
        bytes32 marketId;
        bool found;
        for (uint256 i = 0; i < count; i++) {
            bytes32 id = reg.marketIds(i);
            if (reg.getMarket(id).vamm == address(proxy)) {
                marketId = id;
                found = true;
                break;
            }
        }
        if (!found) {
            console.log("WARNING: vAMM not listed in MarketRegistry; skipping OI cap reconciliation.");
            return;
        }
        ClearingHouse ch = ClearingHouse(payable(chAddr));
        (uint256 imrBps, , uint256 liqPenaltyBps, , , ) = ch.marketRiskParams(marketId);
        if (!(imrBps > liqPenaltyBps && imrBps <= 10_000)) {
            console.log("WARNING: ClearingHouse marketRiskParams invalid/unset; skipping OI cap reconciliation.");
            return;
        }
        (uint128 curGross, uint128 curNet) = ch.openInterestCaps(marketId);
        uint128 safeNet = SafeOiCaps.safeMaxNetOI(IVAMM(address(proxy)), imrBps, liqPenaltyBps);
        uint128 safeGross = safeNet * 2;
        if (ch.activeOwner() == proxy.owner()) {
            if (
                (curGross == 0 && curNet == 0)
                    || (
                        oldDefaultNet != 0 && curNet == oldDefaultNet
                            && uint256(curGross) >= uint256(oldDefaultGross)
                            && uint256(curGross) <= uint256(oldDefaultGross) + 2
                    )
            ) {
                SafeOiCaps.configureSafeOiCaps(ch, marketId, IVAMM(address(proxy)), imrBps, liqPenaltyBps);
                console.log("Configured post-reset default ClearingHouse OI caps.");
            } else {
                bool updated = SafeOiCaps.reconcileSafeOiCaps(ch, marketId, IVAMM(address(proxy)), imrBps, liqPenaltyBps);
                if (updated) {
                    console.log("Reconciled ClearingHouse OI caps to post-reset reserve depth.");
                } else {
                    console.log("Existing ClearingHouse OI caps already satisfy post-reset reserve depth; left unchanged.");
                }
            }
        } else {
            console.log("WARNING: ClearingHouse activeOwner != vAMM owner; operator must review/set safe OI caps (do not loosen stricter custom caps unintentionally):");
            console.log("  Live maxGrossOI:  ", uint256(curGross));
            console.log("  Live maxNetOI:    ", uint256(curNet));
            console.log("  Target maxGrossOI:", uint256(safeGross));
            console.log("  Target maxNetOI:  ", uint256(safeNet));
        }
    }
}
