// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";
import {ChainGuard} from "./ChainGuard.sol";
import {IndexWiring} from "./IndexWiring.sol";

interface ICuOracle {
    function updatePrices(bytes32 assetId, uint256 price, bytes32 nonce) external;
    function commitPrice(bytes32 assetId, bytes32 commitHash, uint256 deadline) external;
    function latestPrices(bytes32 assetId) external view returns (uint256 price, uint256 lastUpdatedAt);
    function registerAsset(bytes32 assetId) external;
    function supportedAssets(bytes32 assetId) external view returns (bool);
}

interface IVAMM {
    function oracle() external view returns (address);
}

interface IMarketRegistryOracle {
    function setOracle(bytes32 marketId, address newOracle) external;
}

/// @notice DEPRECATED (legacy one-off Sepolia testnet script — hardcoded historical Sepolia addresses; do not run on live deployments).
contract FixIndexPrice is Script {
    address constant CU_ORACLE = 0x7d1cc77Cb9C0a30a9aBB3d052A5542aB5E254c9c;
    address constant VAMM = 0x3f9b634b9f09e7F8e84348122c86d3C2324841b5;
    address constant MARKET_REGISTRY = 0x937F40013B088832919992E0Bd0D0F48520dC964;
    bytes32 constant MARKET_ID = keccak256("ETH-PERP-V2");

    bytes32 constant ETH_ASSET_ID = keccak256("ETH");
    uint256 constant ETH_PRICE = 3_790_000_000_000_000_000; // $3.79

    function run() external pure {
        revert("FixIndexPrice: run --sig \"commit()\", wait >= minCommitRevealDelay on-chain, then --sig \"reveal()\"");
    }

    function commit() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        address deployer = msg.sender;
        bytes32 nonce = vm.envBytes32("ETH_PRICE_NONCE");
        require(nonce != bytes32(0), "ETH_PRICE_NONCE=0");

        console.log("=========================================");
        console.log("  FIX INDEX PRICE (PHASE 1: COMMIT)");
        console.log("=========================================");
        console.log("Deployer:", deployer);
        console.log("ETH Price: $3.79");

        vm.startBroadcast();

        if (!ICuOracle(CU_ORACLE).supportedAssets(ETH_ASSET_ID)) {
            ICuOracle(CU_ORACLE).registerAsset(ETH_ASSET_ID);
            console.log("  ETH registered!");
        }

        bytes32 commitHash = keccak256(abi.encodePacked(ETH_PRICE, nonce));
        ICuOracle(CU_ORACLE).commitPrice(ETH_ASSET_ID, commitHash, block.timestamp + 15 minutes);
        console.log("  Committed! Wait >= minCommitRevealDelay on-chain, then run --sig \"reveal()\".");

        vm.stopBroadcast();
    }

    function reveal() external {
        ChainGuard.requireChain(ChainGuard.SEPOLIA);
        bytes32 nonce = vm.envBytes32("ETH_PRICE_NONCE");
        require(nonce != bytes32(0), "ETH_PRICE_NONCE=0");

        vm.startBroadcast();

        // Step 1: Reveal price
        ICuOracle(CU_ORACLE).updatePrices(ETH_ASSET_ID, ETH_PRICE, nonce);
        console.log("  Price revealed!");

        // Step 2: Deploy CuOracleAdapter for ETH
        CuOracleAdapter adapter = new CuOracleAdapter(
            CU_ORACLE,
            ETH_ASSET_ID,
            12 hours
        );
        console.log("  Adapter deployed:", address(adapter));

        // Step 3: Verify adapter price
        uint256 price = adapter.getPrice();
        console.log("  Adapter price:", price);

        // Step 4: Move the market's oracle (risk and vAMM funding) to the adapter
        IndexWiring.requireListable(address(adapter), MARKET_REGISTRY);
        IMarketRegistryOracle(MARKET_REGISTRY).setOracle(MARKET_ID, address(adapter));
        console.log("  Oracle updated!");

        vm.stopBroadcast();

        // Verification
        address vammOracle = IVAMM(VAMM).oracle();
        (uint256 cuPrice,) = ICuOracle(CU_ORACLE).latestPrices(ETH_ASSET_ID);
        require(vammOracle == address(adapter), "vAMM oracle mismatch");
        require(cuPrice == ETH_PRICE, "CuOracle price mismatch");

        console.log("  CuOracle ETH Price:", cuPrice);
        console.log("  Adapter Address:", address(adapter));
        console.log("  vAMM Oracle:", vammOracle);
    }
}
