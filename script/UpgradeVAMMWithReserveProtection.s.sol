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
/// @notice Upgrades the vAMM implementation to add minimum reserve protection
contract UpgradeVAMMWithReserveProtection is Script {

    // Existing proxy address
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

        // Reset reserves to rescue from depleted state only when open interest is zero (S-19: changing
        // depth while equal non-zero OI exists transfers PnL between counterparties). Minimum reserves
        // are also applied only when live post-reset reserves satisfy vAMM.MAX_FLOOR_BPS (at most half
        // of each live reserve, audit finding 27).
        console.log("");
        bool floorsSet;
        if (proxy.totalLongOI() == 0 && proxy.totalShortOI() == 0) {
            console.log("Resetting reserves to rescue vAMM...");
            uint256 indexPriceX18 = IOracle(proxy.oracle()).getPrice();
            console.log("  New Price (index):", indexPriceX18);
            console.log("  New Base Reserve:", NEW_BASE_RESERVE / 1e18, "GPU-HRS");
            uint256 newQuoteReserve = (NEW_BASE_RESERVE * indexPriceX18) / 1e18;
            console.log("  New Quote Reserve:", newQuoteReserve / 1e18, "USDC");

            proxy.resetReserves(indexPriceX18, NEW_BASE_RESERVE);
            console.log("Reserves reset successfully!");

            // Reconcile ClearingHouse OI caps for the new reserve depth when listed and controllable.
            _reconcileCapsAfterReset(proxy);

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
        console.log("  Current Mark Price: $", markPrice / 1e16, ".", (markPrice % 1e16) / 1e14);

        vm.stopBroadcast();

        console.log("");
        console.log("=================================");
        console.log("Upgrade Complete!");
        console.log("=================================");
        if (floorsSet) {
            console.log("vAMM is now protected against reserve depletion");
            console.log("Positions can now be closed properly");
        } else {
            console.log("vAMM implementation upgraded (minimum reserve floors deferred; see warning above)");
        }
    }

    function _reconcileCapsAfterReset(vAMM proxy) internal {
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
        uint128 safeNet = SafeOiCaps.safeMaxNetOI(IVAMM(address(proxy)), imrBps, liqPenaltyBps);
        if (ch.activeOwner() == proxy.owner()) {
            bool updated = SafeOiCaps.reconcileSafeOiCaps(ch, marketId, IVAMM(address(proxy)), imrBps, liqPenaltyBps);
            if (updated) console.log("Reconciled ClearingHouse OI caps to post-reset reserve depth.");
        } else {
            console.log("WARNING: ClearingHouse activeOwner != vAMM owner; operator must set safe OI caps:");
            console.log("  Target maxGrossOI:", uint256(safeNet) * 2);
            console.log("  Target maxNetOI:", uint256(safeNet));
        }
    }
}
