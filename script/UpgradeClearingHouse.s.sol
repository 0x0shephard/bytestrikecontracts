// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";
import {vAMM} from "../src/vAMM.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";

interface IMarketCount {
    function marketCount() external view returns (uint256);
}

/**
 * @title UpgradeClearingHouse
 * @notice Upgrades a live ClearingHouse proxy, and every listed market's vAMM before it, to the
 *         current source. Every ClearingHouse upgrade script runs this procedure.
 * @dev Order and checks:
 *  1. Refuses the upgrade if any listed market has ever had a holding fee rate or accrual
 *     (ClearingHouse.holdingFees, slot 18, read raw because older implementations have no getter).
 *     The holding fee index changed units: it was a fraction of notional (rate times live seconds,
 *     the price applied at settlement), and it is now quote value per unit of base (rate times the
 *     index integrated over live seconds). A position's stored snapshot in the old units would be
 *     charged against the new index, so an implementation that ever accrued a fee needs a migration
 *     this script does not do. With every market at zero the snapshots are zero in both units.
 *  2. Upgrades every market's vAMM (MARKET_IDS, checked against MarketRegistry.marketCount) to a
 *     new vAMM implementation, so vAMM.liveIndexSeconds, which the ClearingHouse's holding fee reads,
 *     exists before the ClearingHouse reads it. (The ClearingHouse also tolerates a vAMM without it:
 *     it then accrues no holding fee for that market, see ClearingHouseFunding._accrueHoldingFee.)
 *  3. Deploys fresh ClearingHouseLogic and ClearingHouseFunding modules with the implementation (an
 *     implementation only works with modules built from the same source; ClearingHouse deploys
 *     ClearingHouseLiquidation itself) and upgrades the proxy.
 *  4. Checkpoints every market's holding fee clock (settleFunding(marketId, address(0)), which
 *     settles no account), so the new index starts from the vAMM's clock at the upgrade.
 *  If the broadcaster does not own a proxy, nothing is upgraded past that point: the script prints
 *  the calldata for the owner multisig to execute in the same order (vAMMs, then the ClearingHouse,
 *  then the checkpoints).
 *
 *  Sign with --account <keystore-name> --sender <address> (or --ledger).
 *  Env: CLEARING_HOUSE_PROXY (required; no default address), MARKET_IDS (comma-separated bytes32,
 *  every market listed in the registry).
 */
contract UpgradeClearingHouse is Script {
    /// @dev ClearingHouse storage slot of `holdingFees` (script/check-storage-layout.sh keeps it fixed).
    uint256 internal constant HOLDING_FEES_SLOT = 18;

    function run() external virtual {
        address broadcaster = msg.sender;
        address proxyAddr = vm.envAddress("CLEARING_HOUSE_PROXY");
        require(proxyAddr.code.length != 0, "CLEARING_HOUSE_PROXY has no code");
        bytes32[] memory marketIds = vm.envBytes32("MARKET_IDS", ",");
        ClearingHouse proxy = ClearingHouse(proxyAddr);
        address registry = proxy.marketRegistry();
        require(IMarketCount(registry).marketCount() == marketIds.length, "MARKET_IDS must list every market");

        console.log("Proxy:", proxyAddr);
        console.log("Broadcaster:", broadcaster);

        // 1. No market may carry holding fee state in the old units.
        address[] memory vamms = new address[](marketIds.length);
        for (uint256 i = 0; i < marketIds.length; i++) {
            bytes32 base = keccak256(abi.encode(marketIds[i], HOLDING_FEES_SLOT));
            require(
                uint256(vm.load(proxyAddr, base)) == 0 && uint256(vm.load(proxyAddr, bytes32(uint256(base) + 1))) == 0,
                "holding fee accrued in the old units: migrate it before upgrading"
            );
            vamms[i] = IMarketRegistry(registry).getMarket(marketIds[i]).vamm;
            require(vamms[i] != address(0), "MARKET_IDS lists an unknown market");
        }

        vm.startBroadcast();

        // 2. The vAMMs first.
        vAMM vammImpl = new vAMM();
        console.log("New vAMM implementation:", address(vammImpl));
        bool vammsDone = true;
        for (uint256 i = 0; i < vamms.length; i++) {
            if (vAMM(vamms[i]).owner() == broadcaster) {
                vAMM(vamms[i]).upgradeToAndCall(address(vammImpl), "");
                vAMM(vamms[i]).liveIndexSeconds();
                console.log("vAMM upgraded:", vamms[i]);
            } else {
                vammsDone = false;
                console.log("Owner must upgrade vAMM:", vamms[i]);
                console.logBytes(abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (address(vammImpl), "")));
            }
        }

        // 3. Then the ClearingHouse.
        ClearingHouseLogic logic = new ClearingHouseLogic();
        ClearingHouseFunding funding = new ClearingHouseFunding();
        ClearingHouse newImpl = new ClearingHouse(address(logic), address(funding));
        console.log("New logic:", address(logic));
        console.log("New funding module:", address(funding));
        console.log("New implementation:", address(newImpl));
        bool chDone = vammsDone && proxy.owner() == broadcaster;
        if (chDone) {
            proxy.upgradeToAndCall(address(newImpl), "");
            console.log("ClearingHouse upgraded.");
            // 4. Checkpoint each market's holding fee clock.
            for (uint256 i = 0; i < marketIds.length; i++) {
                proxy.settleFunding(marketIds[i], address(0));
            }
            console.log("Holding fee clocks checkpointed.");
        }
        vm.stopBroadcast();

        if (!chDone) {
            console.log("After every vAMM above is upgraded, submit from the ClearingHouse owner:");
            console.log("  to:", proxyAddr);
            console.logBytes(abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (address(newImpl), "")));
            console.log("Then call settleFunding(marketId, address(0)) on the proxy for every market.");
        }
    }
}
