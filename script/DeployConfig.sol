// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import "forge-std/Script.sol";

/// @title DeployConfig
/// @notice Configuration helper for ByteStrike protocol deployment
/// @dev Stores network-specific addresses and parameters
contract DeployConfig is Script {

    uint256 internal constant SEPOLIA_CHAIN_ID = 11155111;
    uint256 internal constant ARBITRUM_ONE_CHAIN_ID = 42161;

    // Chainlink feeds of one chain, with the stale period the Oracle uses for each price feed
    struct ChainlinkFeeds {
        address ethUsd;
        address usdcUsd;
        address btcUsd;
        /// @dev L2 sequencer uptime feed. Zero only on an L1 (no sequencer); requireSequencerFeed
        ///      refuses zero on an L2 chain
        address sequencerUptimeFeed;
        uint256 ethStalePeriod;
        uint256 usdcStalePeriod;
        uint256 btcStalePeriod;
    }

    // Deployment configuration
    struct Config {
        ChainlinkFeeds priceFeeds;
        /// @dev Canonical native USDC address for this chain (zero on testnets without a canonical USDC)
        address usdc;
        /// @dev Unused legacy field (defaulted locally in DeployBytestrike, never read afterwards)
        address deployer;
        address treasuryAdmin;
        address pauseGuardian;
        address marketAdmin;
        address paramAdmin;
        uint256 initialEthPrice;  // 1e18 format
        uint256 initialBtcPrice;  // 1e18 format
    }

    /// @notice The configuration of the chain being deployed to. Reverts on a chain without one, so a
    ///         deployment never runs with another chain's feeds or without its sequencer feed.
    function getConfigForChain(uint256 chainId) public view returns (Config memory config) {
        if (chainId == SEPOLIA_CHAIN_ID) config = getSepoliaConfig();
        else if (chainId == ARBITRUM_ONE_CHAIN_ID) config = getArbitrumOneConfig();
        else revert("DeployConfig: no configuration for this chain");
        requireSequencerFeed(chainId, config.priceFeeds.sequencerUptimeFeed);
    }

    /// @notice Whether `chainId` is a rollup with a sequencer (Arbitrum, Optimism, Base, Scroll,
    ///         Linea, zkSync and their testnets).
    function isL2(uint256 chainId) public pure returns (bool) {
        return chainId == 42161 || chainId == 42170 || chainId == 421614 || chainId == 10 || chainId == 11155420
            || chainId == 8453 || chainId == 84532 || chainId == 534352 || chainId == 534351 || chainId == 59144
            || chainId == 59141 || chainId == 324 || chainId == 300;
    }

    /// @notice Refuses an L2 deployment without a sequencer uptime feed: without it the Oracle has no
    ///         sequencer gate, no post-restart grace period and no liquidation reaction window after it.
    function requireSequencerFeed(uint256 chainId, address feed) public pure {
        require(!isL2(chainId) || feed != address(0), "DeployConfig: L2 chain needs a sequencer uptime feed");
    }

    /// @notice Arbitrum One. Stale periods have no default here: set ETH_STALE_PERIOD, USDC_STALE_PERIOD
    ///         and BTC_STALE_PERIOD from each feed's current heartbeat (docs.chain.link) plus an operational
    ///         margin before deploying (e.g., 600s for Arbitrum One USDC/USD, whose 255s heartbeat routinely
    ///         sees 270-330s consecutive round gaps).
    function getArbitrumOneConfig() public view returns (Config memory) {
        return Config({
            priceFeeds: ChainlinkFeeds({
                ethUsd: 0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612, // ETH/USD
                usdcUsd: 0x50834F3163758fcC1Df9973b6e91f0F0F0434aD3, // USDC/USD
                btcUsd: 0x6ce185860a4963106506C203335A2910413708e9, // BTC/USD
                sequencerUptimeFeed: 0xFdB631F5EE196F0ed6FAa767959853A9F217697D, // L2 sequencer uptime
                ethStalePeriod: vm.envUint("ETH_STALE_PERIOD"),
                usdcStalePeriod: vm.envUint("USDC_STALE_PERIOD"),
                btcStalePeriod: vm.envUint("BTC_STALE_PERIOD")
            }),
            usdc: 0xaf88d065e77c8cC2239327C5EDb3A432268e5831, // Native Arbitrum One USDC
            deployer: address(0), // Legacy field, defaulted locally in DeployBytestrike and unused afterwards.
            treasuryAdmin: address(0),
            pauseGuardian: address(0),
            marketAdmin: address(0),
            paramAdmin: address(0),
            initialEthPrice: 3000e18,
            initialBtcPrice: 60000e18
        });
    }

    // Sepolia configuration
    function getSepoliaConfig() public pure returns (Config memory) {
        return Config({
            priceFeeds: ChainlinkFeeds({
                // Sepolia Chainlink price feeds
                ethUsd: 0x694AA1769357215DE4FAC081bf1f309aDC325306,  // ETH/USD
                usdcUsd: 0xA2F78ab2355fe2f984D808B5CeE7FD0A93D5270E, // USDC/USD
                btcUsd: 0x1b44F3514812d835EB1BDB0acB33d3fA3351Ee43,  // BTC/USD
                sequencerUptimeFeed: address(0), // No sequencer on Sepolia (L1)
                // Sepolia Chainlink feeds use 24h heartbeats; 25h (90_000s) avoids false staleness
                ethStalePeriod: 90_000,
                usdcStalePeriod: 90_000,
                btcStalePeriod: 90_000
            }),
            usdc: address(0), // No canonical USDC on Sepolia
            deployer: address(0), // Legacy field, defaulted locally in DeployBytestrike and unused afterwards.
            treasuryAdmin: address(0), // Defaulted to deployer in DeployBytestrike
            pauseGuardian: address(0), // Defaulted to deployer in DeployBytestrike
            marketAdmin: address(0), // Defaulted to deployer in DeployBytestrike
            paramAdmin: address(0), // Defaulted to deployer in DeployBytestrike
            initialEthPrice: 3000e18,  // $3000 per ETH
            initialBtcPrice: 60000e18  // $60000 per BTC
        });
    }

    // Testnet mock token addresses (you may need to deploy these)
    struct TestTokens {
        address usdc;
        address weth;
        address wbtc;
    }

    function getSepoliaTestTokens() public pure returns (TestTokens memory) {
        return TestTokens({
            // These are placeholder addresses
            // You'll need to either:
            // 1. Deploy mock ERC20 tokens for testing
            // 2. Use existing Sepolia testnet tokens
            usdc: address(0), // Deploy MockUSDC or use existing
            weth: address(0), // Deploy MockWETH or use existing
            wbtc: address(0)  // Deploy MockWBTC or use existing
        });
    }

    // Trading parameters
    struct TradingParams {
        uint16 feeBps;              // Trade fee in basis points
        uint256 frMaxBpsPerHour;    // Funding rate clamp per hour
        uint256 kFundingX18;        // Funding scaling factor
        uint16 tradeToFundBps;      // % of trade fees to insurance
        uint16 liqToFundBps;        // % of liq penalties to insurance
    }

    function getDefaultTradingParams() public pure returns (TradingParams memory) {
        return TradingParams({
            feeBps: 20,                    // 0.2% market trade fee (vAMM swap fee is 0)
            frMaxBpsPerHour: 100,          // 1% max funding rate per hour
            kFundingX18: 1e18,             // 1.0 funding scaling
            tradeToFundBps: 5000,          // 50% of trade fees to insurance
            liqToFundBps: 3000             // 30% of liq penalties to insurance
        });
    }

    // vAMM initialization parameters
    struct VAMMParams {
        uint256 initialPriceX18;
        uint256 initialBaseReserve;
        uint128 liquidity;
    }

    function getDefaultVAMMParams() public pure returns (VAMMParams memory) {
        return VAMMParams({
            initialPriceX18: 3000e18,      // $3000 per ETH
            initialBaseReserve: 1000e18,   // 1000 ETH virtual reserve
            liquidity: 1e6                 // Initial liquidity denominator
        });
    }

    // Collateral configuration
    struct CollateralParams {
        uint256 baseUnit;
        uint16 haircutBps;
        uint16 liqIncentiveBps;
        uint256 cap;
        uint256 accountCap;
        bool enabled;
        bool depositPaused;
        bool withdrawPaused;
        string oracleSymbol;
    }

    function getUSDCCollateralParams() public pure returns (CollateralParams memory) {
        return CollateralParams({
            baseUnit: 1e6,           // 6 decimals
            haircutBps: 100,         // 1% haircut (100 bps, not 0%)
            liqIncentiveBps: 500,    // 5% (stored & range-checked only; unused/never paid by liquidation paths)
            cap: 10_000_000e6,       // 10M USDC cap
            accountCap: 1_000_000e6, // 1M USDC per account
            enabled: true,
            depositPaused: false,
            withdrawPaused: false,
            oracleSymbol: "USDC"
        });
    }

    function getWETHCollateralParams() public pure returns (CollateralParams memory) {
        return CollateralParams({
            baseUnit: 1e18,          // 18 decimals
            haircutBps: 500,         // 5% haircut (more risky than stablecoin)
            liqIncentiveBps: 1000,   // 10% (stored & range-checked only; unused/never paid by liquidation paths)
            cap: 5_000e18,           // 5000 ETH cap
            accountCap: 500e18,      // 500 ETH per account
            enabled: true,
            depositPaused: false,
            withdrawPaused: false,
            oracleSymbol: "ETH"
        });
    }

    function getWBTCCollateralParams() public pure returns (CollateralParams memory) {
        return CollateralParams({
            baseUnit: 1e8,           // 8 decimals
            haircutBps: 500,         // 5% haircut
            liqIncentiveBps: 1000,   // 10% (stored & range-checked only; unused/never paid by liquidation paths)
            cap: 100e8,              // 100 BTC cap
            accountCap: 10e8,        // 10 BTC per account
            enabled: true,
            depositPaused: false,
            withdrawPaused: false,
            oracleSymbol: "BTC"
        });
    }
}
