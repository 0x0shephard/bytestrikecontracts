// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";

/**
 * @title UpgradeClearingHouseRiskControls
 * @notice Deploys a ClearingHouse implementation with the trader allowlist and the
 *         per-market open-interest caps, and upgrades the proxy if the broadcaster owns it.
 * @dev Deploys a fresh ClearingHouseLogic and ClearingHouseFunding with the implementation: an
 *      implementation only works with the modules built from the same source (ClearingHouse deploys
 *      ClearingHouseLiquidation itself), so a previously deployed logic cannot be reused.
 *      Both features start switched off: the allowlist is not enforced and every market has no OI cap.
 *      If the proxy owner is a multisig, the script only deploys the implementation and prints the
 *      upgrade calldata for the multisig to execute.
 *
 *      Sign with --account <keystore-name> --sender <address> (or --ledger).
 *      Env: CLEARING_HOUSE_PROXY (required; there is no default address).
 */
contract UpgradeClearingHouseRiskControls is Script {
    function run() external {
        address broadcaster = msg.sender;
        address proxyAddr = vm.envAddress("CLEARING_HOUSE_PROXY");
        require(proxyAddr.code.length != 0, "CLEARING_HOUSE_PROXY has no code");

        ClearingHouse proxy = ClearingHouse(proxyAddr);
        address owner = proxy.owner();

        console.log("Proxy:", proxyAddr);
        console.log("Proxy owner:", owner);
        console.log("Broadcaster:", broadcaster);

        vm.startBroadcast();
        ClearingHouseLogic logic = new ClearingHouseLogic();
        ClearingHouseFunding funding = new ClearingHouseFunding();
        ClearingHouse newImpl = new ClearingHouse(address(logic), address(funding));
        bool canUpgrade = broadcaster == owner;
        if (canUpgrade) proxy.upgradeToAndCall(address(newImpl), "");
        vm.stopBroadcast();

        console.log("New logic:", address(logic));
        console.log("New funding module:", address(funding));
        console.log("New implementation:", address(newImpl));
        if (canUpgrade) {
            console.log("Proxy upgraded.");
            console.log("allowlistEnforced:", proxy.allowlistEnforced());
        } else {
            console.log("Broadcaster is not the owner. Submit this call from the owner multisig:");
            console.log("  to:", proxyAddr);
            console.logBytes(abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (address(newImpl), "")));
        }
        console.log("Next: set caps per market with setOpenInterestCaps(marketId, maxGrossOI, maxNetOI).");
    }
}
