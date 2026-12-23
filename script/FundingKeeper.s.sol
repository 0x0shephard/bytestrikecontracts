// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";

interface IFundingKeeperOracle {
    function recordSequencerResume() external;
    function recordPriceResume(string calldata symbol) external;
}

/**
 * @title FundingKeeper
 * @notice Accrues funding on every listed market through ClearingHouse.settleFunding and
 *         acknowledges quote-oracle Chainlink phase upgrades / sequencer phase upgrades beforehand.
 * @dev vAMM accrues at most MAX_FUNDING_ELAPSED (1 hour) per update and moves its funding clock to
 *      now, so funding for any gap past the first hour without an update is never charged. The cap is
 *      kept on purpose: it bounds what the first settlement after an unobserved oracle outage can
 *      charge. This keeper must therefore run at least every KEEPER_INTERVAL (30 minutes) so no
 *      market's gap reaches the cap. settleFunding(marketId, address(0)) only advances the market's
 *      funding indices; during a normal outage it accrues up to the moment the feed went down and
 *      skips the rest, except that during an outage with an unacknowledged Chainlink phase upgrade
 *      (when `recordPriceResume` has not yet run), keeper runs DO advance the clock and lose live
 *      time once the old phase goes stale (unless `recordPriceResume` runs promptly once readable,
 *      which `settleAll()` performs automatically below).
 *      Before settling markets, settleAll() inspects the CollateralVault's Oracle via read-only
 *      `staticcall` probes and broadcasts `recordSequencerResume()` or `recordPriceResume(quoteSymbol)`
 *      ONLY when an unacknowledged Chainlink phase mismatch is detected and the feed is readable
 *      (R5-L-9). On normal runs with no phase change—or on mock/legacy oracles that do not implement
 *      those view getters—no extra broadcast transactions are recorded, so `forge script --broadcast`
 *      never fails simulation on a reverting probe.
 *      It settles no account: funding moves only through each market's per-market funding pot when
 *      accounts are settled (via permissionless settleFunding(marketId, account), trading/margin
 *      actions, or liquidation). Unpaid funding is carried as `fundingDebt` on the payer and is never
 *      advanced by the insurance fund at settlement; the insurance fund only covers bankrupt
 *      liquidation shortfalls through the shortfall waterfall when an unhealthy payer is liquidated
 *      (such payers are found through isLiquidatable by liquidation keepers; see README, "Funding").
 *
 *      Run (e.g. from cron every 30 minutes):
 *        CLEARING_HOUSE=<proxy> MARKET_IDS=<id1>,<id2>,... \
 *        forge script script/FundingKeeper.s.sol --rpc-url $RPC_URL --account <keeper> --broadcast
 *      MARKET_IDS must list every market registered in the MarketRegistry.
 */
contract FundingKeeper is Script {
    /// @notice Longest interval between two keeper runs, half of vAMM.MAX_FUNDING_ELAPSED.
    uint256 public constant KEEPER_INTERVAL = 30 minutes;

    uint256 internal constant SEQUENCER_GRACE_PERIOD = 3600;

    function run() external {
        address clearingHouse = vm.envAddress("CLEARING_HOUSE");
        bytes32[] memory marketIds = vm.envBytes32("MARKET_IDS", ",");
        require(marketIds.length != 0, "MARKET_IDS empty");

        vm.startBroadcast();
        settleAll(clearingHouse, marketIds);
        vm.stopBroadcast();

        console.log("Funding settled on markets:", marketIds.length);
    }

    /// @notice Acknowledges any quote-oracle or sequencer phase upgrade (only when view probes detect
    ///         an unacknowledged phase mismatch on a readable feed) and settles funding on each market.
    function settleAll(address clearingHouse, bytes32[] memory marketIds) public {
        address vaultAddr = _staticAddress(clearingHouse, abi.encodeWithSignature("vault()"));
        address registryAddr = _staticAddress(clearingHouse, abi.encodeWithSignature("marketRegistry()"));
        address oracleAddr =
            vaultAddr != address(0) ? _staticAddress(vaultAddr, abi.encodeWithSignature("oracle()")) : address(0);

        if (oracleAddr != address(0) && _needsSequencerResume(oracleAddr)) {
            IFundingKeeperOracle(oracleAddr).recordSequencerResume();
        }

        // Track checked quote tokens in memory to avoid redundant probes / recordPriceResume calls
        address[] memory seenQuotes = new address[](marketIds.length);
        uint256 seenCount;
        for (uint256 i = 0; i < marketIds.length; i++) {
            if (oracleAddr != address(0) && registryAddr != address(0)) {
                address quoteToken = _staticMarketQuoteToken(registryAddr, marketIds[i]);
                if (quoteToken != address(0) && !_seen(seenQuotes, seenCount, quoteToken)) {
                    seenQuotes[seenCount++] = quoteToken;
                    (bool okSym, string memory symbol) = _staticOracleSymbol(vaultAddr, quoteToken);
                    if (okSym && bytes(symbol).length != 0 && _needsPriceResume(oracleAddr, symbol)) {
                        IFundingKeeperOracle(oracleAddr).recordPriceResume(symbol);
                    }
                }
            }
            IClearingHouse(clearingHouse).settleFunding(marketIds[i], address(0));
        }
    }

    function _needsSequencerResume(address oracleAddr) internal view returns (bool) {
        address seqFeed = _staticAddress(oracleAddr, abi.encodeWithSignature("sequencerUptimeFeed()"));
        if (seqFeed == address(0)) return false;
        (bool okKnown, uint16 knownPhase) = _staticUint16(oracleAddr, abi.encodeWithSignature("sequencerFeedPhase()"));
        if (!okKnown) return false;
        (bool okRd, uint80 roundId, int256 answer, uint256 startedAt) = _staticLatestRoundData(seqFeed);
        if (
            !okRd || answer != 0 || startedAt == 0 || startedAt > block.timestamp
                || block.timestamp - startedAt <= SEQUENCER_GRACE_PERIOD
        ) {
            return false;
        }
        return uint16(roundId >> 64) != knownPhase;
    }

    function _needsPriceResume(address oracleAddr, string memory symbol) internal view returns (bool) {
        address pFeed = _staticAddress(oracleAddr, abi.encodeWithSignature("priceFeeds(string)", symbol));
        if (pFeed == address(0)) return false;
        (bool okKnown, uint16 knownPhase) =
            _staticUint16(oracleAddr, abi.encodeWithSignature("feedPhase(string)", symbol));
        if (!okKnown) return false;
        (bool okRd, uint80 roundId,,) = _staticLatestRoundData(pFeed);
        if (!okRd || uint16(roundId >> 64) == knownPhase) return false;
        // Only broadcast when getPrice(symbol) currently succeeds (recordPriceResume skips feedPhase update otherwise)
        return _staticPriceReadable(oracleAddr, symbol);
    }

    function _staticAddress(address target, bytes memory callData) internal view returns (address) {
        if (target.code.length == 0) return address(0);
        (bool ok, bytes memory ret) = target.staticcall(callData);
        if (!ok || ret.length != 32) return address(0);
        uint256 word = abi.decode(ret, (uint256));
        if (word >> 160 != 0) return address(0);
        return address(uint160(word));
    }

    function _staticUint16(address target, bytes memory callData) internal view returns (bool, uint16) {
        if (target.code.length == 0) return (false, 0);
        (bool ok, bytes memory ret) = target.staticcall(callData);
        if (!ok || ret.length != 32) return (false, 0);
        uint256 word = abi.decode(ret, (uint256));
        if (word > type(uint16).max) return (false, 0);
        return (true, uint16(word));
    }

    function _staticLatestRoundData(address feed)
        internal
        view
        returns (bool ok, uint80 roundId, int256 answer, uint256 startedAt)
    {
        if (feed.code.length == 0) return (false, 0, 0, 0);
        bytes memory ret;
        (ok, ret) = feed.staticcall(abi.encodeWithSignature("latestRoundData()"));
        if (!ok || ret.length != 160) return (false, 0, 0, 0);
        uint256 rWord;
        uint256 aInWord;
        (rWord, answer, startedAt,, aInWord) = abi.decode(ret, (uint256, int256, uint256, uint256, uint256));
        if (rWord > type(uint80).max || aInWord > type(uint80).max) return (false, 0, 0, 0);
        return (true, uint80(rWord), answer, startedAt);
    }

    function _staticPriceReadable(address oracleAddr, string memory symbol) internal view returns (bool) {
        if (oracleAddr.code.length == 0) return false;
        (bool ok, bytes memory ret) = oracleAddr.staticcall(abi.encodeWithSignature("getPrice(string)", symbol));
        if (!ok || ret.length != 32) return false;
        return abi.decode(ret, (uint256)) > 0;
    }

    function _staticMarketQuoteToken(address registryAddr, bytes32 marketId) internal view returns (address) {
        if (registryAddr.code.length == 0) return address(0);
        (bool ok, bytes memory ret) =
            registryAddr.staticcall(abi.encodeWithSelector(IMarketRegistry.getMarket.selector, marketId));
        // IMarketRegistry.Market has 9 static ABI words (288 bytes); word 7 is `quoteToken`:
        // [0:vamm, 1:feeBps, 2:paused, 3:oracle, 4:feeRouter, 5:insuranceFund, 6:baseAsset, 7:quoteToken, 8:baseUnit]
        if (!ok || ret.length != 32 * 9) return address(0);
        uint256 word;
        assembly {
            word := mload(add(ret, 256))
        }
        if (word >> 160 != 0) return address(0);
        return address(uint160(word));
    }

    function _staticOracleSymbol(address vaultAddr, address quoteToken) internal view returns (bool, string memory) {
        if (vaultAddr.code.length == 0) return (false, "");
        (bool ok, bytes memory ret) =
            vaultAddr.staticcall(abi.encodeWithSelector(ICollateralVault.getConfig.selector, quoteToken));
        // Canonical ABI layout for CollateralConfig (10 fields, 9 static + dynamic string oracleSymbol):
        // [0..31]: tuple offset (32); [32..351]: 10 head words (field 9 offset == 320); [352..383]: symLen; [384..]: padded bytes
        if (!ok || ret.length < 384) return (false, "");
        uint256 tupleOff;
        uint256 symRelOff;
        uint256 symLen;
        assembly {
            tupleOff := mload(add(ret, 32))
            symRelOff := mload(add(ret, 352))
            symLen := mload(add(ret, 384))
        }
        if (tupleOff != 32 || symRelOff != 320) return (false, "");
        uint256 tail = ret.length - 384;
        if (symLen > tail) return (false, "");
        uint256 paddedLen = ((symLen + 31) / 32) * 32;
        if (paddedLen > tail) return (false, "");
        string memory sym = new string(symLen);
        for (uint256 i = 0; i < symLen; i++) {
            bytes(sym)[i] = ret[384 + i];
        }
        return (true, sym);
    }

    function _seen(address[] memory seen, uint256 len, address token) internal pure returns (bool) {
        for (uint256 i = 0; i < len; i++) {
            if (seen[i] == token) return true;
        }
        return false;
    }
}
