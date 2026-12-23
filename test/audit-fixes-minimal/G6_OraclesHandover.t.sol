// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {BaseTest} from "../BaseTest.sol";
import {CutoverFixture} from "../utils/CutoverFixture.sol";
import {CutoverBase} from "../../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../../script/MultisigKeyCutover.s.sol";
import {AcceptMultisigOwnership} from "../../script/AcceptMultisigOwnership.s.sol";
import {VerifyProtocolKeyState} from "../../script/VerifyProtocolKeyState.s.sol";
import {Oracle, Oracle_IncompatibleFeed, ChainlinkOracle_ZeroPrice} from "../../src/Oracle/Oracle.sol";
import {CuOracle} from "../../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../../src/Oracle/CuOracleAdapter.sol";
import {UpdatableETHOracle} from "../../src/Oracle/UpdatableETHOracle.sol";
import {MultiAssetOracle} from "../../src/Oracle/MultiAssetOracle.sol";
import {CollateralVault} from "../../src/CollateralVault.sol";
import {MarketRegistry} from "../../src/MarketRegistry.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {HandoverOwnable} from "../../src/Libraries/HandoverOwnable.sol";
import {AdminHandoverRules} from "../../src/Libraries/AdminHandoverRules.sol";

contract G6PhaseFeed {
    struct R {
        int256 answer;
        uint256 updatedAt;
    }

    mapping(uint80 => R) internal rounds;
    uint16 public currentPhase = 1;
    uint64 public currentAggRound;
    uint80 public latestId;
    uint8 public immutable dec;
    int192 public constant minAnswer = 1e6;
    int192 public constant maxAnswer = 1e10;

    constructor(uint8 dec_) {
        dec = dec_;
    }

    function push(int256 answer) external {
        currentAggRound += 1;
        latestId = (uint80(currentPhase) << 64) | uint80(currentAggRound);
        rounds[latestId] = R(answer, block.timestamp);
    }

    function upgradePhaseAndPush(int256 answer) external {
        currentPhase += 1;
        currentAggRound = 1;
        latestId = (uint80(currentPhase) << 64) | uint80(1);
        rounds[latestId] = R(answer, block.timestamp);
    }

    function decimals() external view returns (uint8) {
        return dec;
    }

    function aggregator() external view returns (address) {
        return address(this);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        R memory r = rounds[latestId];
        return (latestId, r.answer, r.updatedAt, r.updatedAt, latestId);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        R memory r = rounds[id];
        return (id, r.answer, r.updatedAt, r.updatedAt, id);
    }
}

/// @notice Regression tests for Group G6 (#18, #25 Oracle limb, #30 all 8 bullets, #45 Oracle/CH limbs,
///         M-3, L-8 #4/#5/#6, L-11, I-3 #4/#6, I-5 #3).
contract G6OraclesHandoverTest is BaseTest {
    bytes32 internal constant ASSET = keccak256("G6_GPU");

    // -------------------------------------------------------------------------
    // #25 SW-53 + I-5 #3: Chainlink phase upgrade holds reaction window until recordPriceResume
    // -------------------------------------------------------------------------
    function test_SW53_OraclePhaseUpgradePreservesReactionWindow() public {
        vm.warp(1_000_000);
        Oracle o = new Oracle();
        G6PhaseFeed feed = new G6PhaseFeed(8);
        feed.push(1e8);
        o.setPriceFeed("USDC", address(feed));
        o.setPriceStalePeriodForToken("USDC", 10 minutes);
        assertEq(o.feedPhase("USDC"), 1);

        // Goes stale on phase 1, then recovers via upgrade to phase 2
        uint256 ackTs = vm.getBlockTimestamp() + 20 minutes;
        vm.warp(ackTs);
        feed.upgradePhaseAndPush(1e8);
        assertEq(o.getPrice("USDC"), 1e18);
        // Unacknowledged phase upgrade returns block.timestamp so reaction window stays closed
        assertEq(o.priceResumedAt("USDC", 30 minutes), ackTs);

        // Anyone calls recordPriceResume -> pins recovery once and updates feedPhase
        o.recordPriceResume("USDC");
        assertEq(o.feedPhase("USDC"), 2);
        assertEq(o.priceRestoredAt("USDC"), ackTs);

        // Repeat call cannot extend window
        vm.warp(ackTs + 5 minutes);
        o.recordPriceResume("USDC");
        assertEq(o.priceRestoredAt("USDC"), ackTs);
        assertEq(o.priceResumedAt("USDC", 30 minutes), ackTs);

        // After 30 minutes window expires cleanly
        vm.warp(ackTs + 30 minutes);
        assertEq(o.priceResumedAt("USDC", 30 minutes), 0);
    }

    function test_I5_3_ScanResumeReturnsZeroWhenLatestRoundIsStale() public {
        vm.warp(1_000_000);
        Oracle o = new Oracle();
        G6PhaseFeed feed = new G6PhaseFeed(8);
        feed.push(1e8);
        o.setPriceFeed("USDC", address(feed));
        o.setPriceStalePeriodForToken("USDC", 10 minutes);

        // Create a recovery gap, then let latest round go stale (>10m) while still inside 30m window
        vm.warp(block.timestamp + 15 minutes);
        feed.push(1e8);
        vm.warp(block.timestamp + 11 minutes);
        assertEq(o.priceResumedAt("USDC", 30 minutes), 0, "stale latest round must not report resume");
    }

    // -------------------------------------------------------------------------
    // #45 Oracle retired-epoch endRoundId + L-8 #4 & #6
    // -------------------------------------------------------------------------
    function test_Issue45_RetiredEpochEndRoundIdSurvives300LaterRounds() public {
        vm.warp(1_000_000);
        Oracle o = new Oracle();
        G6PhaseFeed f1 = new G6PhaseFeed(8);
        G6PhaseFeed f2 = new G6PhaseFeed(8);
        f1.push(1e8);
        o.setPriceFeed("USDC", address(f1));
        o.setPriceStalePeriodForToken("USDC", 1 hours);
        uint256 tStart = vm.getBlockTimestamp();

        vm.warp(tStart + 30 minutes);
        f1.push(1e8);
        f2.push(1e8);
        o.setPriceFeed("USDC", address(f2)); // closes f1 epoch and records endRoundId

        // f1 prints 300 later rounds after retirement
        for (uint256 i = 0; i < 300; i++) {
            vm.warp(vm.getBlockTimestamp() + 10);
            f1.push(1e8);
        }
        uint256 live = o.priceLiveSeconds("USDC", tStart, tStart + 30 minutes, 1 hours);
        assertEq(live, 30 minutes, "retired epoch live time unaffected by 300 post-retirement rounds");
    }

    function test_L8_4_and_6_OracleRejectsOver18DecimalsAndMulDivUnderlyingPrice() public {
        vm.warp(1_000_000);
        Oracle o = new Oracle();
        G6PhaseFeed bad = new G6PhaseFeed(19);
        bad.push(1e19);
        vm.expectRevert(Oracle_IncompatibleFeed.selector);
        o.setPriceFeed("BAD", address(bad));

        G6PhaseFeed good = new G6PhaseFeed(8);
        good.push(1e8);
        o.setPriceFeed("USDC", address(good));
        o.setPriceStalePeriodForToken("USDC", 1 hours);
        o.setBaseUnit("USDC", 1e6);
        assertEq(o.getUnderlyingPrice("USDC"), 1e30);

        // Non-power-of-10 or >1e18 baseUnit is rejected at setter time (DR-L032)
        vm.expectRevert(Oracle_IncompatibleFeed.selector);
        o.setBaseUnit("USDC", type(uint256).max);
        vm.expectRevert(Oracle_IncompatibleFeed.selector);
        o.setBaseUnit("USDC", 123);
        vm.expectRevert(Oracle_IncompatibleFeed.selector);
        o.setBaseUnit("USDC", 0);
    }

    // -------------------------------------------------------------------------
    // #45 BCB-L31: Position size mutation blocked during quote oracle outage
    // -------------------------------------------------------------------------
    function test_BCB_L31_ZeroBalancePositionCannotCloseDuringQuoteOutage() public {
        fundAndDeposit(alice, 10_000 * USDC_UNIT);
        openLongPosition(alice, 1e18, 0);
        // Set market fee to 0 and simulate quote oracle failure on USDC
        vm.startPrank(admin);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(ETH_PERP, 0, address(feeRouter), address(insuranceFund));
        vm.stopPrank();
        vm.warp(block.timestamp + 2 hours);
        // Make quote oracle revert on USDC
        vm.mockCallRevert(
            address(oracle),
            abi.encodeWithSignature("getPrice(string)", "USDC"),
            abi.encodeWithSignature("PriceIsStale()")
        );
        vm.prank(alice);
        vm.expectRevert();
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
    }

    // -------------------------------------------------------------------------
    // #30 SW-49, SW-50, SW-51, SW-52, BCB-M28
    // -------------------------------------------------------------------------
    function test_SW49_SW50_AdminHandoverBlocksRenounceAndOperationalRoles() public {
        CollateralVault v = new CollateralVault();
        MarketRegistry r = new MarketRegistry();

        // SW-49: beginDefaultAdminTransfer(address(0)) rejected
        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        v.beginDefaultAdminTransfer(address(0));
        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        r.beginDefaultAdminTransfer(address(0));

        // SW-50: holding operational role blocks starting handover; L-25: another emergency holder must exist
        v.grantRole(v.VAULT_ADMIN_ROLE(), address(this));
        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        v.beginDefaultAdminTransfer(alice);
        v.revokeRole(v.VAULT_ADMIN_ROLE(), address(this));
        v.grantRole(v.VAULT_ADMIN_ROLE(), alice);
        v.beginDefaultAdminTransfer(alice);

        r.grantRole(r.PAUSE_GUARDIAN_ROLE(), address(this));
        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        r.beginDefaultAdminTransfer(alice);
        r.revokeRole(r.PAUSE_GUARDIAN_ROLE(), address(this));
        r.grantRole(r.PAUSE_GUARDIAN_ROLE(), alice);
        r.grantRole(r.MARKET_ADMIN_ROLE(), alice);
        r.beginDefaultAdminTransfer(alice);

        // BCB-M28: day-7 cancel imposes cancel-anchored 7-day cooldown & no direct redirect
        vm.warp(block.timestamp + 8 days);
        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        r.beginDefaultAdminTransfer(bob);
        uint256 cancelAt = block.timestamp;
        r.cancelDefaultAdminTransfer();
        assertEq(r.adminHandoverCooldownUntil(), cancelAt + 7 days);
    }

    function test_SW51_SW52_BCBM28_FeeRouterClearingHouseAndNoncePinning() public {
        // SW-51: FeeRouter refuses transferOwnership while treasuryAdmin == owner()
        vm.startPrank(admin);
        feeRouter.setTreasuryAdmin(admin);
        vm.expectRevert(bytes("FR: owner is treasury admin"));
        feeRouter.transferOwnership(alice);
        feeRouter.setTreasuryAdmin(treasury);
        feeRouter.transferOwnership(alice);
        uint96 nonce1 = feeRouter.handoverNonce();
        assertEq(nonce1, 1);

        // BCB-M28: redirect refused even after 7 days; cancel resets cooldown to now + 7d
        vm.warp(block.timestamp + 8 days);
        vm.expectRevert(HandoverOwnable.HandoverNotCancellable.selector);
        feeRouter.transferOwnership(bob);
        uint256 cancelTs = block.timestamp;
        feeRouter.transferOwnership(address(0));
        assertEq(feeRouter.handoverCooldownUntil(), cancelTs + 7 days);
        // Restart to alice increments handoverNonce -> old pinned acceptOwnership(1) reverts HandoverChanged()
        feeRouter.transferOwnership(alice);
        assertEq(feeRouter.handoverNonce(), 2);
        vm.stopPrank();

        vm.prank(alice);
        vm.expectRevert(HandoverOwnable.HandoverChanged.selector);
        feeRouter.acceptOwnership(nonce1);
        vm.prank(alice);
        feeRouter.acceptOwnership(2);
        assertEq(feeRouter.owner(), alice);

        // SW-52: ClearingHouse refuses setAllowlistManager(owner())
        vm.prank(admin);
        vm.expectRevert(ClearingHouse.InvalidAdmin.selector);
        clearingHouse.setAllowlistManager(admin);
    }

    // -------------------------------------------------------------------------
    // #18, #30 SW-56 & BCB-L08, L-8 #5, I-3 #4 & #6: CuOracle
    // -------------------------------------------------------------------------
    function test_CuOracle_SW56_BCBL08_L8_I3_and_Default200Bps() public {
        vm.warp(1_000_000);
        // I-3 #4: constructor bounds minTimeInterval <= MAX_COMMIT_AGE
        vm.expectRevert(CuOracle.InvalidInterval.selector);
        new CuOracle(admin, 31 days);

        address pubOld = makeAddr("pubOld");
        address pubNew = makeAddr("pubNew");
        address anchor = makeAddr("anchor");

        vm.startPrank(admin);
        CuOracle cu = new CuOracle(admin, 1);
        assertEq(cu.maxPriceMoveBps(), 190, "L-4 default 190 bps");
        // I-3 #6: zero commit-reveal delay rejected
        vm.expectRevert(CuOracle.InvalidInterval.selector);
        cu.updateCommitRevealDelay(0);
        vm.expectRevert(CuOracle.InvalidInterval.selector);
        cu.updateMinTimeInterval(31 days);

        cu.registerAsset(ASSET);
        cu.grantRole(pubOld);
        cu.grantRole(pubNew);
        cu.setAnchorPublisher(anchor);
        vm.stopPrank();
        vm.prank(anchor);
        cu.acceptAnchorPublisher();

        // Seed at $100, pubOld reveals $100, admin re-centres to $120 (clears _lastPublisherPrices!)
        _cuReveal(cu, admin, 100e18, 1);
        _cuReveal(cu, pubOld, 100e18, 2);
        _cuReveal(cu, admin, 120e18, 3);
        // Revoke pubOld and start handover -> anchorPublisher NOT deadlocked by old pubOld price!
        vm.startPrank(admin);
        cu.revokeRole(pubOld);
        cu.transferOwnership(alice);
        vm.stopPrank();

        // BCB-L08: anchor refreshes at $120 cleanly
        _cuReveal(cu, anchor, 120e18, 4);
        assertEq(cu.getLatestPrice(ASSET).price, 120e18);

        // Cross-slot isolation during handover (CL-55): pubNew commits $119 at t0, anchor refreshes
        // $120 at t1 > t0; pubNew's stale reveal clears its slot without reverting, while leaving
        // latestPrices, history, and anchor timestamp completely untouched.
        vm.warp(block.timestamp + 2);
        bytes32 pubNonce = bytes32(uint256(5));
        vm.prank(pubNew);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(uint256(119e18), pubNonce)), block.timestamp);

        vm.warp(block.timestamp + 100);
        _cuReveal(cu, anchor, 120e18, 6);
        uint256 anchorTs = cu.getLatestPrice(ASSET).lastUpdatedAt;
        uint256 countBefore = cu.priceUpdateCount(ASSET);

        vm.prank(pubNew);
        cu.updatePrices(ASSET, 119e18, pubNonce);
        assertEq(cu.getLatestPrice(ASSET).price, 120e18, "stale cross-slot reveal must not overwrite price");
        assertEq(cu.getLatestPrice(ASSET).lastUpdatedAt, anchorTs, "lastUpdatedAt must stay untouched");
        assertEq(cu.priceUpdateCount(ASSET), countBefore, "stale reveal must not append history");

        // Cancel & restart within the same continuous handoverWindow must NOT expire an in-window commit
        vm.warp(block.timestamp + 2);
        bytes32 contNonce = bytes32(uint256(55));
        vm.prank(pubNew);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(uint256(120e18), contNonce)), block.timestamp);
        vm.warp(block.timestamp + 2);
        vm.startPrank(admin);
        cu.transferOwnership(address(0));
        cu.transferOwnership(alice);
        vm.stopPrank();
        vm.warp(block.timestamp + 10);
        _cuReveal(cu, anchor, 120e18, 56);
        vm.prank(pubNew);
        cu.updatePrices(ASSET, 120e18, contNonce);

        // Stale cross-slot publisher commit older than handoverPriceBound() MUST revert CommitExpired
        vm.warp(block.timestamp + 2);
        bytes32 agedNonce = bytes32(uint256(57));
        vm.prank(pubNew);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(uint256(120e18), agedNonce)), block.timestamp);
        vm.warp(block.timestamp + cu.handoverPriceBound() + 1);
        _cuReveal(cu, anchor, 120e18, 58);
        vm.prank(pubNew);
        vm.expectRevert(CuOracle.CommitExpired.selector);
        cu.updatePrices(ASSET, 120e18, agedNonce);

        // SW-56: Pre-handover / post-handover stale commit older than lastUpdatedAt reverts CommitExpired
        vm.warp(block.timestamp + 2);
        bytes32 staleNonce = bytes32(uint256(7));
        vm.prank(pubNew);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(uint256(120e18), staleNonce)), block.timestamp);
        vm.warp(block.timestamp + 10);
        // Anchor advances lastUpdatedAt via its separate slot, then handover completes (!inWindow)
        _cuReveal(cu, anchor, 120e18, 8);
        vm.prank(alice);
        cu.acceptOwnership();
        vm.prank(pubNew);
        vm.expectRevert(CuOracle.CommitExpired.selector);
        cu.updatePrices(ASSET, 120e18, staleNonce);
    }

    function _cuReveal(CuOracle cu, address who, uint256 px, uint256 n) internal {
        bytes32 nonce = bytes32(n);
        vm.warp(block.timestamp + 2);
        vm.prank(who);
        cu.commitPrice(ASSET, keccak256(abi.encodePacked(px, nonce)), block.timestamp);
        vm.warp(block.timestamp + 2);
        vm.prank(who);
        cu.updatePrices(ASSET, px, nonce);
    }

    // -------------------------------------------------------------------------
    // M-3 & L-11: UpdatableETHOracle staleness & deadline; MultiAssetOracle deadline
    // -------------------------------------------------------------------------
    function test_M3_and_L11_PushOracleStalenessAndDeadline() public {
        vm.warp(1_000_000);
        UpdatableETHOracle eth = new UpdatableETHOracle(2_000e18);
        assertEq(eth.maxAge(), 1 hours);
        assertEq(eth.getPrice(), 2_000e18);
        assertEq(eth.getPrice("ETH"), 2_000e18);
        (,, uint256 until0) = eth.priceUpdateAt(0);
        assertEq(until0, block.timestamp + 1 hours);

        // L-11: expired deadline reverts
        vm.expectRevert(UpdatableETHOracle.DeadlineExpired.selector);
        eth.updatePrice(2_100e18, block.timestamp - 1);

        // M-3: after maxAge elapses, BOTH getPrice() overloads revert PriceStale
        vm.warp(block.timestamp + 1 hours + 1);
        vm.expectRevert(UpdatableETHOracle.PriceStale.selector);
        eth.getPrice();
        vm.expectRevert(UpdatableETHOracle.PriceStale.selector);
        eth.getPrice("ETH");

        // Fresh publish restores readability
        eth.updatePrice(1_900e18, block.timestamp);
        assertEq(eth.getPrice(), 1_900e18);

        // MultiAssetOracle deadline on updatePrice & batchUpdatePrices
        MultiAssetOracle mao = new MultiAssetOracle();
        mao.registerAsset(ASSET, 5e18);
        vm.expectRevert(MultiAssetOracle.DeadlineExpired.selector);
        mao.updatePrice(ASSET, 6e18, block.timestamp - 1);
        bytes32[] memory ids = new bytes32[](1);
        uint256[] memory pxs = new uint256[](1);
        ids[0] = ASSET;
        pxs[0] = 6e18;
        vm.expectRevert(MultiAssetOracle.DeadlineExpired.selector);
        mao.batchUpdatePrices(ids, pxs, block.timestamp - 1);
        mao.batchUpdatePrices(ids, pxs, block.timestamp);
        assertEq(mao.getPrice(ASSET), 6e18);
    }
}

/// @notice SW-64 + BCB-M28 cutover script test with TRANSFER_COLLATERAL_ORACLE=false & handover pins.
contract G6CutoverScriptTest is CutoverFixture {
    function test_SW64_TransferCollateralOracleFalseAndHandoverPins() public {
        _handAllToDeployer();
        MultisigKeyCutover cutover = new MultisigKeyCutover();
        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        VerifyProtocolKeyState verifier = new VerifyProtocolKeyState();

        CutoverBase.Config memory c = _config();
        c.transferCollateralOracle = false;

        CutoverBase.Snapshot memory snap = cutover.execute(c);
        c.snapshot = snap;
        // Post-broadcast read-only pin recording (captures mined nonces and schedules)
        c.handoverPins = cutover.recordHandoverPins(c);
        assertGt(c.handoverPins.length, 0, "collected handover pins");

        // Acceptance with TRANSFER_COLLATERAL_ORACLE=false succeeds for main and oracles
        _warpPastAdminDelay();
        vm.prank(publisher);
        updatableOracle.updatePrice(INITIAL_ETH_PRICE, vm.getBlockTimestamp());

        // Nonce 1 was consumed by _handAllToDeployer(); current cutover is nonce 2
        uint96 expected = clearingHouse.handoverNonce();
        assertEq(expected, 2);
        vm.prank(mainMs);
        vm.expectRevert(HandoverOwnable.HandoverChanged.selector);
        clearingHouse.acceptOwnership(expected - 1);

        // On-chain schedule-pinned acceptDefaultAdminTransfer rejects mismatched schedule
        (, uint48 regSchedule) = marketRegistry.pendingDefaultAdmin();
        (, uint48 vaultSchedule) = vault.pendingDefaultAdmin();
        vm.prank(mainMs);
        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        vault.acceptDefaultAdminTransfer(vaultSchedule - 1);

        vm.startPrank(mainMs);
        address[] memory main = _mainOwnables();
        for (uint256 i = 0; i < main.length; i++) {
            HandoverOwnable(main[i]).acceptOwnership(expected);
        }
        marketRegistry.acceptDefaultAdminTransfer(regSchedule);
        vault.acceptDefaultAdminTransfer(vaultSchedule);
        vm.stopPrank();

        vm.startPrank(oracleMs);
        address[] memory oracles = _oracleOwnables();
        for (uint256 i = 0; i < oracles.length; i++) {
            if (oracles[i] == address(collateralOracle)) continue;
            HandoverOwnable(oracles[i]).acceptOwnership(expected);
        }
        cuOracle.confirmAnchorPublisher(anchorMs);
        cuOracle2.confirmAnchorPublisher(anchorMs);
        // Collateral oracle was NOT transferred (stays owned by deployer!)
        vm.stopPrank();

        assertEq(collateralOracle.owner(), deployer, "collateral oracle stayed with deployer");
        // VerifyProtocolKeyState succeeds with transferCollateralOracle=false
        verifier.execute(c);
        // Also exercise AcceptMultisigOwnership with transferCollateralOracle=false (already owned -> no-op)
        c.acceptMain = false;
        c.acceptOracles = true;
        accept.execute(c);
    }
}
