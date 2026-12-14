// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Chain checks for deployment scripts that are only meant for test networks.
/// @dev A script that deploys mock tokens or a mock price oracle, or an Oracle without a sequencer
///      uptime feed, must not run on a production chain: there it would leave the protocol priced by a
///      contract anyone can set, or an L2 Oracle with no sequencer gate.
library ChainGuard {
    uint256 internal constant SEPOLIA = 11155111;
    uint256 internal constant ARBITRUM_SEPOLIA = 421614;
    uint256 internal constant BATTLECHAIN_TESTNET = 627;
    uint256 internal constant LOCAL = 31337;

    /// @dev Reverts unless the script runs on `expected`
    function requireChain(uint256 expected) internal view {
        require(block.chainid == expected, "ChainGuard: wrong chain for this script");
    }

    /// @dev Reverts unless the script runs on a known test network or a local node
    function requireTestnet() internal view {
        require(
            block.chainid == SEPOLIA || block.chainid == ARBITRUM_SEPOLIA || block.chainid == BATTLECHAIN_TESTNET
                || block.chainid == LOCAL,
            "ChainGuard: test networks only"
        );
    }
}
