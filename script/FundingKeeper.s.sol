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

interface IFundingKeeperClearingHouse {
    function settleFunding(bytes32 marketId, address account) external;
    function sweepFees(address router, address token) external;
    function pendingTradeFees(address router, address token) external view returns (uint256);
    function pendingLiqPenalties(address router, address token) external view returns (uint256);
}

/**
 * @title FundingKeeper
 * @notice Accrues funding on every listed market through ClearingHouse.settleFunding, acknowledges
 *         quote-oracle Chainlink phase upgrades / sequencer phase upgrades beforehand, and provides
 *         a separate fee-sweeping workflow (`sweep()` / `sweepFeesAll()`).
 * @dev vAMM accrues at most MAX_FUNDING_ELAPSED (1 hour) of live time per update—retaining the most
 *      recent live hour and omitting any older excess seconds—and moves its funding clock to now, so
 *      funding for live time older than the retained hour without an update is never charged. The cap
 *      is kept on purpose: it bounds what the first settlement after an unobserved oracle outage can
 *      charge. This keeper must therefore run at least every KEEPER_INTERVAL (30 minutes) so no
 *      market's gap reaches the cap. settleFunding(marketId, address(0)) only advances the market's
 *      funding indices; during a normal outage it accrues up to the moment the feed went down (within
 *      the retained hour) and skips the rest, except that during an outage with an unacknowledged
 *      Chainlink phase upgrade (when `recordPriceResume` has not yet run), keeper runs DO advance the
 *      clock and lose live time once the old phase goes stale (unless `recordPriceResume` runs
 *      promptly once readable, which both `run()` and `settleAll()` perform automatically below).
 *      `run()` performs pre-broadcast snapshot trials via `planSettle` (probing the CollateralVault's
 *      Oracle via read-only `staticcall`s and trialing `recordSequencerResume()`,
 *      `recordPriceResume(quoteSymbol)`, and each market's `settleFunding` inside `vm.snapshotState`
 *      before reverting state) and then broadcasts only the succeeding resume and settlement calls
 *      directly—it does not call `settleAll()`. `settleAll()` is a direct helper (e.g., for tests or
 *      non-broadcast callers) that executes detected `recordSequencerResume()` /
 *      `recordPriceResume(quoteSymbol)` calls directly and isolates per-market `settleFunding`
 *      failures via low-level `.call`. On normal runs with no phase change—or on mock/legacy oracles
 *      that do not implement those view getters—no extra broadcast transactions are recorded, so
 *      `forge script --broadcast` never fails simulation on a reverting probe (R5-L-9).
 *      It settles no account: funding moves only through each market's per-market funding pot when
 *      accounts are settled (via permissionless settleFunding(marketId, account), trading/margin
 *      actions, or liquidation). Unpaid funding is carried as `fundingDebt` on the payer and is never
 *      advanced by the insurance fund at settlement; the insurance fund only covers bankrupt
 *      liquidation shortfalls through the shortfall waterfall when an unhealthy payer is liquidated
 *      (such payers are found through isLiquidatable by liquidation keepers; see README, "Funding").
 *      Fee sweeping (L-3): `sweep()` (`--sig "sweep()"`) is a separate entry point to run after
 *      `run()` and before bankrupt liquidations; it deduplicates `(feeRouter, quoteToken)` pairs
 *      across `MARKET_IDS` and optional comma-separated `EXTRA_FEE_ROUTERS` (for retired/off-list
 *      routers) via `planSweep` pre-broadcast trials, broadcasts `sweepFees` only for succeeding
 *      pairs (warning on skipped unreadable markets or reverting pairs for owner escalation), and
 *      logs warnings on any partial sweep that still leaves `pendingTradeFees` or
 *      `pendingLiqPenalties` booked. `sweepFeesAll()` provides the equivalent direct helper
 *      (trialing as `address(this)` before executing).
 *      Health check (`check()`): `--sig "check()"` runs `planSettle` without broadcasting and
 *      reverts if any market is skipped, allowing alerting/monitoring to fail loudly while `run()`
 *      continues settling healthy markets (and reverts pre-broadcast only when all markets are
 *      skipped and no oracle resumes are planned).
 *
 *      Run funding settlement (e.g. from cron every 30 minutes):
 *        CLEARING_HOUSE=<proxy> MARKET_IDS=<id1>,<id2>,... \
 *        forge script script/FundingKeeper.s.sol --rpc-url $RPC_URL --account <keeper> --broadcast
 *      Run non-broadcasting health check (fails loudly on any skipped market):
 *        CLEARING_HOUSE=<proxy> MARKET_IDS=<id1>,<id2>,... \
 *        forge script script/FundingKeeper.s.sol --sig "check()" --rpc-url $RPC_URL
 *      Run fee sweeps (after funding settlement, before bankrupt liquidations):
 *        CLEARING_HOUSE=<proxy> MARKET_IDS=<id1>,<id2>,... [EXTRA_FEE_ROUTERS=<r1>,<r2>] \
 *        forge script script/FundingKeeper.s.sol --sig "sweep()" --rpc-url $RPC_URL --account <keeper> --broadcast
 *      MARKET_IDS must list every market registered in the MarketRegistry.
 */
contract FundingKeeper is Script {
    /// @notice Longest interval between two keeper runs, half of vAMM.MAX_FUNDING_ELAPSED.
    uint256 public constant KEEPER_INTERVAL = 30 minutes;

    uint256 internal constant SEQUENCER_GRACE_PERIOD = 3600;

    struct SettlePlan {
        address oracleAddr;
        bool doSequencerResume;
        string[] priceResumeSymbols;
        bytes32[] marketsToSettle;
        uint256 skippedMarkets;
    }

    struct SweepPair {
        address router;
        address token;
    }

    struct SweepPlan {
        SweepPair[] pairsToSweep;
        uint256 skippedReverting;
        uint256 skippedMarkets;
    }

    function run() external {
        address clearingHouse = vm.envAddress("CLEARING_HOUSE");
        bytes32[] memory marketIds = vm.envBytes32("MARKET_IDS", ",");
        require(marketIds.length != 0, "MARKET_IDS empty");

        // Pre-broadcast trial: isolates reverting markets/resumes BEFORE vm.startBroadcast()
        // so one failing market never aborts Foundry --broadcast simulation for healthy markets.
        SettlePlan memory plan = planSettle(clearingHouse, marketIds, msg.sender);
        requireActionablePlan(marketIds.length, plan);

        vm.startBroadcast();
        if (plan.doSequencerResume) {
            IFundingKeeperOracle(plan.oracleAddr).recordSequencerResume();
        }
        for (uint256 i = 0; i < plan.priceResumeSymbols.length; i++) {
            IFundingKeeperOracle(plan.oracleAddr).recordPriceResume(plan.priceResumeSymbols[i]);
        }
        for (uint256 i = 0; i < plan.marketsToSettle.length; i++) {
            IFundingKeeperClearingHouse(clearingHouse).settleFunding(plan.marketsToSettle[i], address(0));
        }
        vm.stopBroadcast();

        console.log("Funding settled on markets:", plan.marketsToSettle.length);
        if (plan.skippedMarkets != 0) {
            console.log("WARNING: skipped failing/unknown markets:", plan.skippedMarkets);
        }
    }

    /// @notice Pre-broadcast gate for `run()`: reverts when markets were supplied yet every market
    ///         was skipped and no oracle resumes are planned.
    function requireActionablePlan(uint256 marketCount, SettlePlan memory plan) public pure {
        require(
            !(
                marketCount != 0 && plan.marketsToSettle.length == 0 && !plan.doSequencerResume
                    && plan.priceResumeSymbols.length == 0
            ),
            "FundingKeeper: all markets skipped and no oracle resumes planned"
        );
    }

    /// @notice Non-broadcasting health check (`--sig "check()"`): runs `planSettle` and reverts if
    ///         any market was skipped so monitoring alerts loudly while `run()` keeps settling healthy
    ///         markets.
    function check() external {
        address clearingHouse = vm.envAddress("CLEARING_HOUSE");
        bytes32[] memory marketIds = vm.envBytes32("MARKET_IDS", ",");
        checkMarkets(clearingHouse, marketIds);
    }

    /// @notice Parameterized non-broadcasting health check: runs `planSettle` and reverts if any
    ///         market was skipped (unknown or reverting).
    function checkMarkets(address clearingHouse, bytes32[] memory marketIds)
        public
        returns (SettlePlan memory plan)
    {
        require(marketIds.length != 0, "MARKET_IDS empty");
        plan = planSettle(clearingHouse, marketIds, msg.sender);
        require(plan.skippedMarkets == 0, "FundingKeeper: skipped markets detected");
    }

    /// @notice Separate entry point for sweeping pending fees (including holding fees) to each
    ///         market's FeeRouter -> InsuranceFund / treasury without risking funding settlement.
    ///         Run after `run()` and before bankrupt liquidations (L-3).
    function sweep() external {
        address clearingHouse = vm.envAddress("CLEARING_HOUSE");
        bytes32[] memory marketIds = vm.envOr("MARKET_IDS", ",", new bytes32[](0));
        address[] memory extraRouters = vm.envOr("EXTRA_FEE_ROUTERS", ",", new address[](0));
        require(marketIds.length != 0 || extraRouters.length != 0, "MARKET_IDS empty");

        SweepPlan memory plan = planSweep(clearingHouse, marketIds, msg.sender, extraRouters);

        vm.startBroadcast();
        for (uint256 i = 0; i < plan.pairsToSweep.length; i++) {
            IFundingKeeperClearingHouse(clearingHouse).sweepFees(
                plan.pairsToSweep[i].router, plan.pairsToSweep[i].token
            );
        }
        vm.stopBroadcast();

        uint256 partialCount;
        for (uint256 i = 0; i < plan.pairsToSweep.length; i++) {
            (uint256 remTrade, uint256 remLiq) =
                _staticPendingFees(clearingHouse, plan.pairsToSweep[i].router, plan.pairsToSweep[i].token);
            if (remTrade != 0 || remLiq != 0) {
                partialCount++;
                console.log("WARNING: partial sweep left pending fees (owner escalation may be needed):");
                console.log("  router:", plan.pairsToSweep[i].router);
                console.log("  token: ", plan.pairsToSweep[i].token);
                console.log("  pendingTradeFees:", remTrade);
                console.log("  pendingLiqPenalties:", remLiq);
            }
        }
        console.log("Fee router pairs swept:", plan.pairsToSweep.length);
        if (plan.skippedMarkets != 0) {
            console.log("WARNING: skipped unreadable/unknown markets during sweep:", plan.skippedMarkets);
        }
        if (plan.skippedReverting != 0) {
            console.log("WARNING: skipped reverting fee sweeps (escalate to owner):", plan.skippedReverting);
        }
        if (partialCount != 0) {
            console.log("WARNING: partial fee sweeps with remaining balance:", partialCount);
        }
    }

    /// @notice Pre-broadcast trial used by `run()`, `check()`, and `checkMarkets()`. Applies verified
    ///         resume calls inside an outer snapshot before trialing each `settleFunding` in a nested
    ///         snapshot so each trial sees the exact post-resume state that broadcast will execute.
    function planSettle(address clearingHouse, bytes32[] memory marketIds, address broadcaster)
        public
        returns (SettlePlan memory plan)
    {
        require(clearingHouse.code.length != 0, "FundingKeeper: clearingHouse has no code");
        address vaultAddr = _staticAddress(clearingHouse, abi.encodeWithSignature("vault()"));
        address registryAddr = _staticAddress(clearingHouse, abi.encodeWithSignature("marketRegistry()"));
        address oracleAddr =
            vaultAddr != address(0) ? _staticAddress(vaultAddr, abi.encodeWithSignature("oracle()")) : address(0);
        plan.oracleAddr = oracleAddr;

        uint256 outerSnap = vm.snapshotState();
        (plan.doSequencerResume, plan.priceResumeSymbols) =
            _trialResumes(vaultAddr, registryAddr, oracleAddr, marketIds, broadcaster);
        (plan.marketsToSettle, plan.skippedMarkets) =
            _trialSettles(clearingHouse, registryAddr, marketIds, broadcaster);
        vm.revertToState(outerSnap);
    }

    function _trialResumes(
        address vaultAddr,
        address registryAddr,
        address oracleAddr,
        bytes32[] memory marketIds,
        address broadcaster
    ) internal returns (bool doSeq, string[] memory syms) {
        if (oracleAddr == address(0)) return (false, new string[](0));
        if (_needsSequencerResume(oracleAddr)) {
            uint256 sSnap = vm.snapshotState();
            vm.prank(broadcaster);
            (bool okSeq, bytes memory retSeq) =
                oracleAddr.call(abi.encodeCall(IFundingKeeperOracle.recordSequencerResume, ()));
            if (okSeq) {
                doSeq = true;
            } else {
                vm.revertToState(sSnap);
                console.log("WARNING: recordSequencerResume trial reverted:");
                console.logBytes(retSeq);
            }
        }
        if (registryAddr == address(0)) return (doSeq, new string[](0));

        string[] memory symBuf = new string[](marketIds.length);
        uint256 symCount;
        address[] memory seenQuotes = new address[](marketIds.length);
        uint256 seenCount;
        for (uint256 i = 0; i < marketIds.length; i++) {
            (bool okMkt, address vammAddr,, address quoteToken) = _staticMarketInfo(registryAddr, marketIds[i]);
            if (!okMkt || vammAddr == address(0) || quoteToken == address(0) || _seen(seenQuotes, seenCount, quoteToken))
            {
                continue;
            }
            seenQuotes[seenCount++] = quoteToken;
            (bool okSym, string memory symbol) = _staticOracleSymbol(vaultAddr, quoteToken);
            if (!okSym || bytes(symbol).length == 0 || !_needsPriceResume(oracleAddr, symbol)) continue;
            uint256 pSnap = vm.snapshotState();
            vm.prank(broadcaster);
            (bool okPr, bytes memory retPr) =
                oracleAddr.call(abi.encodeCall(IFundingKeeperOracle.recordPriceResume, (symbol)));
            if (okPr) {
                symBuf[symCount++] = symbol;
            } else {
                vm.revertToState(pSnap);
                console.log("WARNING: recordPriceResume trial reverted for:", symbol);
                console.logBytes(retPr);
            }
        }
        syms = new string[](symCount);
        for (uint256 i = 0; i < symCount; i++) syms[i] = symBuf[i];
    }

    function _trialSettles(
        address clearingHouse,
        address registryAddr,
        bytes32[] memory marketIds,
        address broadcaster
    ) internal returns (bytes32[] memory okMarkets, uint256 skipped) {
        bytes32[] memory mktBuf = new bytes32[](marketIds.length);
        uint256 mktCount;
        bytes32[] memory seenMarkets = new bytes32[](marketIds.length);
        uint256 seenCount;
        for (uint256 i = 0; i < marketIds.length; i++) {
            bytes32 marketId = marketIds[i];
            if (_seenBytes32(seenMarkets, seenCount, marketId)) continue;
            seenMarkets[seenCount++] = marketId;
            if (registryAddr != address(0)) {
                (bool okMkt, address vammAddr,,) = _staticMarketInfo(registryAddr, marketId);
                if (okMkt && vammAddr == address(0)) {
                    skipped++;
                    console.log("WARNING: unknown market skipped:", vm.toString(marketId));
                    continue;
                }
            }
            uint256 mSnap = vm.snapshotState();
            vm.prank(broadcaster);
            (bool okSettle, bytes memory retSettle) = clearingHouse.call(
                abi.encodeCall(IFundingKeeperClearingHouse.settleFunding, (marketId, address(0)))
            );
            vm.revertToState(mSnap);
            if (okSettle) {
                mktBuf[mktCount++] = marketId;
            } else {
                skipped++;
                console.log("WARNING: settleFunding trial reverted for market:", vm.toString(marketId));
                console.logBytes(retSettle);
            }
        }
        okMarkets = new bytes32[](mktCount);
        for (uint256 i = 0; i < mktCount; i++) okMarkets[i] = mktBuf[i];
    }

    /// @notice Pre-broadcast trial for `sweep()` / `sweepFeesAll()`. Deduplicates `(feeRouter, quoteToken)`
    ///         pairs across `marketIds`, checks `pendingTradeFees` and `pendingLiqPenalties` independently,
    ///         trials `sweepFees` as `broadcaster` inside a snapshot, and returns only succeeding pairs.
    function planSweep(address clearingHouse, bytes32[] memory marketIds, address broadcaster)
        public
        returns (SweepPlan memory plan)
    {
        return planSweep(clearingHouse, marketIds, broadcaster, new address[](0));
    }

    /// @notice Pre-broadcast trial for `sweep()` / `sweepFeesAll()` supporting additional retired or
    ///         off-list `extraRouters` (whose quote token is probed via `FeeRouter.quoteToken()`).
    function planSweep(
        address clearingHouse,
        bytes32[] memory marketIds,
        address broadcaster,
        address[] memory extraRouters
    ) public returns (SweepPlan memory plan) {
        require(clearingHouse.code.length != 0, "FundingKeeper: clearingHouse has no code");
        address registryAddr = _staticAddress(clearingHouse, abi.encodeWithSignature("marketRegistry()"));
        (SweepPair[] memory uniquePairs, uint256 uniqueCount, uint256 skippedMarkets) =
            _collectSweepPairs(registryAddr, marketIds, extraRouters);
        plan.skippedMarkets = skippedMarkets;

        SweepPair[] memory okBuf = new SweepPair[](uniqueCount);
        uint256 okCount;
        for (uint256 i = 0; i < uniqueCount; i++) {
            (uint256 tf, uint256 lp) =
                _staticPendingFees(clearingHouse, uniquePairs[i].router, uniquePairs[i].token);
            if (tf == 0 && lp == 0) continue;

            uint256 snap = vm.snapshotState();
            vm.prank(broadcaster);
            (bool okSweep, bytes memory retSweep) = clearingHouse.call(
                abi.encodeCall(IFundingKeeperClearingHouse.sweepFees, (uniquePairs[i].router, uniquePairs[i].token))
            );
            vm.revertToState(snap);
            if (okSweep) {
                okBuf[okCount++] = uniquePairs[i];
            } else {
                plan.skippedReverting++;
                console.log("WARNING: sweepFees trial reverted (escalate to activeOwner for surcharge/paused token):");
                console.log("  router:", uniquePairs[i].router);
                console.log("  token: ", uniquePairs[i].token);
                console.logBytes(retSweep);
            }
        }

        plan.pairsToSweep = new SweepPair[](okCount);
        for (uint256 i = 0; i < okCount; i++) plan.pairsToSweep[i] = okBuf[i];
    }

    function _collectSweepPairs(
        address registryAddr,
        bytes32[] memory marketIds,
        address[] memory extraRouters
    ) internal view returns (SweepPair[] memory uniquePairs, uint256 uniqueCount, uint256 skippedMarkets) {
        uniquePairs = new SweepPair[](marketIds.length + extraRouters.length);
        bytes32[] memory seenMarkets = new bytes32[](marketIds.length);
        uint256 seenMarketCount;
        for (uint256 i = 0; i < marketIds.length; i++) {
            bytes32 marketId = marketIds[i];
            if (_seenBytes32(seenMarkets, seenMarketCount, marketId)) continue;
            seenMarkets[seenMarketCount++] = marketId;
            if (registryAddr == address(0)) {
                skippedMarkets++;
                console.log("WARNING: marketRegistry unreadable; skipping market during sweep:", vm.toString(marketId));
                continue;
            }
            (bool okMkt, address vammAddr, address feeRouter, address quoteToken) =
                _staticMarketInfo(registryAddr, marketId);
            if (!okMkt || vammAddr == address(0) || feeRouter == address(0) || quoteToken == address(0)) {
                skippedMarkets++;
                console.log("WARNING: unreadable/unknown market skipped during sweep:", vm.toString(marketId));
                continue;
            }
            uniqueCount = _addUniqueSweepPair(uniquePairs, uniqueCount, feeRouter, quoteToken);
        }

        for (uint256 i = 0; i < extraRouters.length; i++) {
            address router = extraRouters[i];
            if (router == address(0)) {
                console.log("WARNING: zero extra FeeRouter skipped during sweep");
                continue;
            }
            address quoteToken = _staticAddress(router, abi.encodeWithSignature("quoteToken()"));
            if (quoteToken == address(0)) {
                console.log("WARNING: unreadable extra FeeRouter (quoteToken() failed/zero) skipped:", router);
                continue;
            }
            uniqueCount = _addUniqueSweepPair(uniquePairs, uniqueCount, router, quoteToken);
        }
    }

    function _addUniqueSweepPair(
        SweepPair[] memory uniquePairs,
        uint256 uniqueCount,
        address router,
        address token
    ) internal pure returns (uint256) {
        for (uint256 j = 0; j < uniqueCount; j++) {
            if (uniquePairs[j].router == router && uniquePairs[j].token == token) {
                return uniqueCount;
            }
        }
        uniquePairs[uniqueCount] = SweepPair(router, token);
        return uniqueCount + 1;
    }

    /// @notice Direct helper to sweep all non-reverting pending `(feeRouter, quoteToken)` pairs for
    ///         `marketIds` (trials as `address(this)` before executing), returning counts of swept,
    ///         skipped-reverting, and partial-sweep pairs.
    function sweepFeesAll(address clearingHouse, bytes32[] memory marketIds)
        public
        returns (uint256 sweptCount, uint256 skippedRevertingCount, uint256 partialCount)
    {
        return sweepFeesAll(clearingHouse, marketIds, new address[](0));
    }

    /// @notice Direct helper to sweep all non-reverting pending `(feeRouter, quoteToken)` pairs for
    ///         `marketIds` plus any retired/off-list `extraRouters` (trials as `address(this)` before
    ///         executing), returning counts of swept, skipped-reverting, and partial-sweep pairs.
    function sweepFeesAll(address clearingHouse, bytes32[] memory marketIds, address[] memory extraRouters)
        public
        returns (uint256 sweptCount, uint256 skippedRevertingCount, uint256 partialCount)
    {
        // Trial as `address(this)` to match the direct execution caller below (caller-sensitive sweeps).
        SweepPlan memory plan = planSweep(clearingHouse, marketIds, address(this), extraRouters);
        skippedRevertingCount = plan.skippedReverting;
        for (uint256 i = 0; i < plan.pairsToSweep.length; i++) {
            IFundingKeeperClearingHouse(clearingHouse).sweepFees(
                plan.pairsToSweep[i].router, plan.pairsToSweep[i].token
            );
            sweptCount++;
            (uint256 remTrade, uint256 remLiq) =
                _staticPendingFees(clearingHouse, plan.pairsToSweep[i].router, plan.pairsToSweep[i].token);
            if (remTrade != 0 || remLiq != 0) {
                partialCount++;
                console.log("WARNING: partial sweep left pending fees:", plan.pairsToSweep[i].router, plan.pairsToSweep[i].token);
            }
        }
    }

    /// @notice Acknowledges any quote-oracle or sequencer phase upgrade directly (preserving exact
    ///         call count and event ordering for direct callers) and settles funding on each market,
    ///         isolating per-market failures without halting subsequent markets.
    function settleAll(address clearingHouse, bytes32[] memory marketIds) public {
        require(clearingHouse.code.length != 0, "FundingKeeper: clearingHouse has no code");
        address vaultAddr = _staticAddress(clearingHouse, abi.encodeWithSignature("vault()"));
        address registryAddr = _staticAddress(clearingHouse, abi.encodeWithSignature("marketRegistry()"));
        address oracleAddr =
            vaultAddr != address(0) ? _staticAddress(vaultAddr, abi.encodeWithSignature("oracle()")) : address(0);

        if (oracleAddr != address(0) && _needsSequencerResume(oracleAddr)) {
            IFundingKeeperOracle(oracleAddr).recordSequencerResume();
        }

        // Track checked quote tokens and deduplicated market IDs in memory
        address[] memory seenQuotes = new address[](marketIds.length);
        uint256 seenQuoteCount;
        bytes32[] memory seenMarkets = new bytes32[](marketIds.length);
        uint256 seenMarketCount;
        for (uint256 i = 0; i < marketIds.length; i++) {
            bytes32 marketId = marketIds[i];
            if (_seenBytes32(seenMarkets, seenMarketCount, marketId)) continue;
            seenMarkets[seenMarketCount++] = marketId;
            if (registryAddr != address(0)) {
                (bool okMkt, address vammAddr,, address quoteToken) = _staticMarketInfo(registryAddr, marketId);
                if (okMkt && vammAddr == address(0)) {
                    console.log("WARNING: unknown market skipped:", vm.toString(marketId));
                    continue;
                }
                if (
                    oracleAddr != address(0) && quoteToken != address(0)
                        && !_seen(seenQuotes, seenQuoteCount, quoteToken)
                ) {
                    seenQuotes[seenQuoteCount++] = quoteToken;
                    (bool okSym, string memory symbol) = _staticOracleSymbol(vaultAddr, quoteToken);
                    if (okSym && bytes(symbol).length != 0 && _needsPriceResume(oracleAddr, symbol)) {
                        IFundingKeeperOracle(oracleAddr).recordPriceResume(symbol);
                    }
                }
            }
            (bool okSettle, bytes memory retSettle) = clearingHouse.call(
                abi.encodeCall(IFundingKeeperClearingHouse.settleFunding, (marketId, address(0)))
            );
            if (!okSettle) {
                console.log("WARNING: settleFunding reverted for market:", vm.toString(marketId));
                console.logBytes(retSettle);
            }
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

    function _staticMarketInfo(address registryAddr, bytes32 marketId)
        internal
        view
        returns (bool ok, address vammAddr, address feeRouter, address quoteToken)
    {
        if (registryAddr.code.length == 0) return (false, address(0), address(0), address(0));
        bytes memory ret;
        (ok, ret) = registryAddr.staticcall(abi.encodeWithSelector(IMarketRegistry.getMarket.selector, marketId));
        // IMarketRegistry.Market has 9 static ABI words (288 bytes):
        // [0:vamm, 1:feeBps, 2:paused, 3:oracle, 4:feeRouter, 5:insuranceFund, 6:baseAsset, 7:quoteToken, 8:baseUnit]
        if (!ok || ret.length != 32 * 9) return (false, address(0), address(0), address(0));
        uint256 w0;
        uint256 w4;
        uint256 w7;
        assembly {
            w0 := mload(add(ret, 32))
            w4 := mload(add(ret, 160))
            w7 := mload(add(ret, 256))
        }
        if (w0 >> 160 != 0 || w4 >> 160 != 0 || w7 >> 160 != 0) {
            return (false, address(0), address(0), address(0));
        }
        return (true, address(uint160(w0)), address(uint160(w4)), address(uint160(w7)));
    }

    function _staticPendingFees(address clearingHouse, address router, address token)
        internal
        view
        returns (uint256 tradeFees, uint256 liqPenalties)
    {
        if (clearingHouse.code.length == 0) return (0, 0);
        (bool okT, bytes memory retT) = clearingHouse.staticcall(
            abi.encodeCall(IFundingKeeperClearingHouse.pendingTradeFees, (router, token))
        );
        if (okT && retT.length == 32) tradeFees = abi.decode(retT, (uint256));
        (bool okL, bytes memory retL) = clearingHouse.staticcall(
            abi.encodeCall(IFundingKeeperClearingHouse.pendingLiqPenalties, (router, token))
        );
        if (okL && retL.length == 32) liqPenalties = abi.decode(retL, (uint256));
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

    function _seenBytes32(bytes32[] memory seen, uint256 len, bytes32 id) internal pure returns (bool) {
        for (uint256 i = 0; i < len; i++) {
            if (seen[i] == id) return true;
        }
        return false;
    }
}
