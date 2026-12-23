// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ChainGuard} from "./ChainGuard.sol";

/**
 * @title SwitchToNewVault
 * @notice DEPRECATED (legacy testnet maintenance script — incompatible with current protocol ABI; do not run on live deployments).
 *         Switches ClearingHouse to point to new vault
 *
 * Run with:
 * forge script script/SwitchToNewVault.s.sol:SwitchToNewVault --rpc-url sepolia --broadcast -vvv
 */
contract SwitchToNewVault is Script {
    address constant CLEARING_HOUSE_PROXY = 0x0BE85ed0948779a01efFB6b017ae87A4E9EB7FD6;
    address constant NEW_VAULT = 0x86A10164eB8F55EA6765185aFcbF5e073b249Dd2;

    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);

        console.log("Switching ClearingHouse to new vault...");
        console.log("ClearingHouse:", CLEARING_HOUSE_PROXY);
        console.log("New Vault:", NEW_VAULT);

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();

        // NOTE: setVault() was removed from ClearingHouse. This script is no longer functional.
        revert("setVault() removed - vault migration requires a full re-deploy");

        vm.stopBroadcast();

        console.log("Done! ClearingHouse now points to new vault");
        console.log("Frontend should show $0 collateral (clean slate)");
    }
}
