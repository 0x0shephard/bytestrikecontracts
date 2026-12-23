// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {ChainGuard} from "./ChainGuard.sol";

/// @title SeedCuOracle
/// @notice Two-phase commit/reveal seeding of an initial price for the CU-PERP market oracle.
///
/// Oracle resolution order:
///   1. `CU_ORACLE=0x...` (explicit address override — use this to target an existing BattleChain
///      testnet CuOracle directly if the checked-in deployment JSON differs)
///   2. `DEPLOYMENT_FILE` (default `./deployments/battlechain-testnet-deployment.json`, `.cuOracle`)
///   3. `DEFAULT_ORACLE` fallback (when `DEPLOYMENT_FILE=""`)
///
/// Phase 1 (commit):
///   CU_SEED_NONCE=0x... [CU_ORACLE=0x...] [DEPLOYMENT_FILE=...] forge script script/SeedCuOracle.s.sol \
///     --sig "commit()" --rpc-url battlechain_testnet --broadcast --legacy
///
/// Wait >= minCommitRevealDelay on-chain, then Phase 2 (reveal):
///   CU_SEED_NONCE=0x... [CU_ORACLE=0x...] [DEPLOYMENT_FILE=...] forge script script/SeedCuOracle.s.sol \
///     --sig "reveal()" --rpc-url battlechain_testnet --broadcast --legacy
contract SeedCuOracle is Script {
    CuOracle constant DEFAULT_ORACLE = CuOracle(0x2E3f3D9aC763C3c7D8F5A9D6A94dD745D76D9e8f);

    bytes32 constant CU_ASSET_ID =
        0x2cb39337dc2f90e1578ad7f3ba41430cb4ae796ca5b7d7d2aaced43f80bf42e4;

    /// Initial price: $3.00 per compute unit (1e18 format)
    uint256 constant INITIAL_PRICE = 3e18;

    function _resolveOracle() internal view returns (CuOracle) {
        address overrideAddr = vm.envOr("CU_ORACLE", address(0));
        if (overrideAddr != address(0)) {
            require(overrideAddr.code.length != 0, "CU_ORACLE has no code");
            return CuOracle(overrideAddr);
        }
        string memory depFile =
            vm.envOr("DEPLOYMENT_FILE", string("./deployments/battlechain-testnet-deployment.json"));
        if (bytes(depFile).length != 0) {
            address fromFile = vm.parseJsonAddress(vm.readFile(depFile), ".cuOracle");
            require(fromFile.code.length != 0, "deployment .cuOracle has no code");
            return CuOracle(fromFile);
        }
        return DEFAULT_ORACLE;
    }

    function run() external pure {
        revert("SeedCuOracle: run --sig \"commit()\", wait >= minCommitRevealDelay on-chain, then --sig \"reveal()\"");
    }

    function commit() external {
        ChainGuard.requireChain(ChainGuard.BATTLECHAIN_TESTNET);
        CuOracle oracle = _resolveOracle();
        bytes32 nonce = vm.envBytes32("CU_SEED_NONCE");
        require(nonce != bytes32(0), "CU_SEED_NONCE=0");

        bytes32 commitment = keccak256(abi.encodePacked(INITIAL_PRICE, nonce));

        console.log("CuOracle:  ", address(oracle));
        console.log("Asset ID:   ");
        console.logBytes32(CU_ASSET_ID);
        console.log("Price:     ", INITIAL_PRICE, "(3.00 USD in 1e18)");
        console.log("Commitment: ");
        console.logBytes32(commitment);

        vm.startBroadcast();
        oracle.commitPrice(CU_ASSET_ID, commitment, block.timestamp + 15 minutes);
        vm.stopBroadcast();
        console.log("Commit tx sent. Wait >= minCommitRevealDelay on-chain, then run --sig \"reveal()\".");
    }

    function reveal() external {
        ChainGuard.requireChain(ChainGuard.BATTLECHAIN_TESTNET);
        CuOracle oracle = _resolveOracle();
        bytes32 nonce = vm.envBytes32("CU_SEED_NONCE");
        require(nonce != bytes32(0), "CU_SEED_NONCE=0");

        vm.startBroadcast();
        oracle.updatePrices(CU_ASSET_ID, INITIAL_PRICE, nonce);
        vm.stopBroadcast();

        console.log("CuOracle seeded successfully: $3.00 per compute unit");
    }
}
