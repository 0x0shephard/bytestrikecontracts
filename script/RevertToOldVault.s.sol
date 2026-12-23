// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ChainGuard} from "./ChainGuard.sol";

/**
 * @title RevertToOldVault
 * @notice DEPRECATED (legacy testnet maintenance script — incompatible with current protocol ABI; do not run on live deployments).
 *         Reverts ClearingHouse to point back to old vault
 *
 * Run with:
 * forge script script/RevertToOldVault.s.sol:RevertToOldVault --rpc-url sepolia --broadcast -vvv
 */
contract RevertToOldVault is Script {
    address constant CLEARING_HOUSE_PROXY = 0x0BE85ed0948779a01efFB6b017ae87A4E9EB7FD6;
    address constant OLD_VAULT = 0xfe2c9c2A1f0c700d88C78dCBc2E7bD1a8BB30DF0;

    function run() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);

        console.log("Reverting ClearingHouse to old vault...");
        console.log("ClearingHouse:", CLEARING_HOUSE_PROXY);
        console.log("Old Vault:", OLD_VAULT);

        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        vm.startBroadcast();

        // NOTE: setVault() was removed from ClearingHouse. This script is no longer functional.
        revert("setVault() removed - vault migration requires a full re-deploy");

        vm.stopBroadcast();

        console.log("Done! ClearingHouse now points to old vault");
    }
}
