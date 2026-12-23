// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";
import {CutoverFixture, IOwnable2StepT} from "./utils/CutoverFixture.sol";
import {CutoverBase} from "../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";
import {AcceptMultisigOwnership} from "../script/AcceptMultisigOwnership.s.sol";
import {VerifyProtocolKeyState} from "../script/VerifyProtocolKeyState.s.sol";
import {MockERC20} from "../script/MockERC20.sol";

/// @notice Finding 30 (round 33): the cutover snapshot records configuration only. Ordinary and
///         permissionless activity between the cutover and the acceptance (first funding settlements
///         that bind a vAMM's quote token, trades, price publishes, a liquidation, fee sweeps, insurance
///         donations, time passing) leaves the acceptance and the verifier passing, while a real
///         configuration change is still caught by name and a vAMM bound to a quote token other than
///         its market's is refused by all three scripts.
contract AuditFixesPart2Round33_30Test is CutoverFixture {
    using stdStorage for StdStorage;

    MultisigKeyCutover internal cutover;
    VerifyProtocolKeyState internal verifier;

    bytes32 internal constant NONCE = bytes32(uint256(7));

    /// @dev Liquidations _ordinaryActivity ran
    uint256 internal liquidations;

    /// @dev Rounds of _ordinaryActivity run (fresh traders each round)
    uint256 internal rounds;

    function setUp() public override {
        super.setUp();
        cutover = new MultisigKeyCutover();
        verifier = new VerifyProtocolKeyState();
        // the vault prices USDC through the Oracle the cutover hands over, so deposits and trades work
        vm.startPrank(admin);
        collateralOracle.setPriceFeed("USDC", address(new MockFeed33()));
        collateralOracle.setBaseUnit("USDC", 1e18);
        collateralOracle.setPriceStalePeriodForToken("USDC", 1 days);
        clearingHouse.setRiskParams(
            H100_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
        _handAllToDeployer();
    }

    /// @dev The review's scenario inverted: the first permissionless settlement after the cutover binds
    ///      the fresh market's quote token, and the acceptance's snapshot check and the verifier pass.
    function test_Finding30_firstSettlementAfterTheCutoverKeepsTheSnapshot() public {
        assertEq(vamm2.quoteToken(), address(0), "fresh market's vAMM quote token is unbound");
        _keep(cutover.execute(_config()));

        address anyone = makeAddr("anyone");
        vm.prank(anyone);
        clearingHouse.settleFunding(H100_PERP, anyone);
        assertEq(vamm2.quoteToken(), address(usdc), "ordinary settlement bound the quote token");

        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        CutoverBase.Config memory c = _config();
        accept.requireSnapshotUnchanged(c, accept.cutoverTargets(c));

        _multisigsAcceptByHand();
        verifier.execute(_config());
    }

    /// @dev Trades, settlements on every market, publishes on every index oracle, a liquidation, fee
    ///      sweeps and insurance donations between the cutover and the acceptance, and again before the
    ///      verifier: the snapshot still matches.
    function test_Finding30_ordinaryActivityInTheWindowKeepsTheSnapshot() public {
        _keep(cutover.execute(_config()));
        _ordinaryActivity();

        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        CutoverBase.Config memory c = _config();
        accept.requireConsistent(c, accept.cutoverTargets(c));
        accept.requireSnapshotUnchanged(c, accept.cutoverTargets(c));

        _multisigsAcceptByHand();
        _ordinaryActivity();
        assertEq(liquidations, 2, "a liquidation ran in each round of activity");
        verifier.execute(_config());
    }

    /// @dev The full acceptance script runs after ordinary activity in the window. The scripts broadcast
    ///      from one test sender, so (as in the round 32 acceptance test) the roles are reversed: after
    ///      the first handover the multisigs hand everything to the test sender, which the acceptance
    ///      script then accepts against the snapshot the cutover recorded with every new market's quote
    ///      token still unbound.
    function test_Finding30_acceptanceScriptPassesAfterActivity() public {
        assertEq(vamm2.quoteToken(), address(0));
        assertEq(vamm4.quoteToken(), address(0));
        _keep(cutover.execute(_config()));
        CutoverBase.Config memory c = _config();
        c.oldAdmin = mainMs;
        c.mainAdmin = deployer;
        c.oracleAdmin = deployer;
        c.oldOraclePublisher = mainMs;
        c.riskParamAdmin = deployer;
        _multisigsAcceptByHand();

        address[] memory main = _mainOwnables();
        address[] memory oracles = _oracleOwnables();
        vm.startPrank(mainMs);
        for (uint256 i = 0; i < main.length; i++) IOwnable2StepT(main[i]).transferOwnership(deployer);
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), deployer);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), deployer);
        marketRegistry.revokeRole(marketRegistry.MARKET_ADMIN_ROLE(), mainMs);
        marketRegistry.revokeRole(marketRegistry.PARAM_ADMIN_ROLE(), mainMs);
        vault.grantRole(vault.VAULT_ADMIN_ROLE(), deployer);
        vault.revokeRole(vault.VAULT_ADMIN_ROLE(), mainMs);
        marketRegistry.beginDefaultAdminTransfer(deployer);
        vault.beginDefaultAdminTransfer(deployer);
        vm.stopPrank();
        _oracleMsHandsOraclesTo(deployer);
        c.snapshot = cutover.stateSnapshot(c, cutover.cutoverTargets(c));

        _ordinaryActivity();
        assertEq(vamm2.quoteToken(), address(usdc), "bound in the window");
        assertEq(vamm4.quoteToken(), address(usdc), "bound in the window");
        _warpPastAdminDelay();
        _ordinaryActivity();

        new AcceptMultisigOwnership().execute(c);
        for (uint256 i = 0; i < main.length; i++) assertEq(IOwnable2StepT(main[i]).owner(), deployer);
        for (uint256 i = 0; i < oracles.length; i++) assertEq(IOwnable2StepT(oracles[i]).owner(), deployer);
    }

    /// @dev A real configuration change in the window, or after the acceptance, still fails by name.
    function test_Finding30_configChangeIsStillCaught() public {
        _keep(cutover.execute(_config()));
        _ordinaryActivity();

        // the incoming param admin changes a market's fee in the window
        uint256 id = vm.snapshotState();
        vm.prank(mainMs);
        marketRegistry.setMarketParams(H100_PERP, TRADE_FEE_BPS + 1, address(feeRouter2), address(insuranceFund2));
        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        CutoverBase.Config memory c = _config();
        vm.expectRevert(
            bytes(string.concat("cutover snapshot: changed since the cutover: MarketRegistry market ", vm.toString(H100_PERP)))
        );
        accept.execute(c);
        vm.revertToState(id);

        _multisigsAcceptByHand();
        verifier.execute(_config());
        vm.prank(mainMs);
        vamm2.setParams(0, FUNDING_MAX_BPS_PER_HOUR - 1, FUNDING_K);
        vm.expectRevert(
            bytes(string.concat("cutover snapshot: changed since the cutover: vAMM ", vm.toString(address(vamm2)), " config"))
        );
        verifier.execute(_config());
    }

    /// @dev A vAMM bound to a quote token other than its registry market's is refused by the cutover,
    ///      the acceptance and the verifier.
    function test_Finding30_foreignQuoteBindingRefusedByAllThreeScripts() public {
        address foreign = address(new MockERC20("Other", "OTH", 18));
        string memory reason =
            string.concat("vAMM quote token is not the registry market's quote token: ", vm.toString(address(vamm2)));

        uint256 id = vm.snapshotState();
        stdstore.target(address(vamm2)).sig("quoteToken()").checked_write(foreign);
        CutoverBase.Config memory c = _config();
        vm.expectRevert(bytes(reason));
        cutover.execute(c);
        vm.revertToState(id);

        _keep(cutover.execute(_config()));
        stdstore.target(address(vamm2)).sig("quoteToken()").checked_write(foreign);
        c = _config();
        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        vm.expectRevert(bytes(reason));
        accept.execute(c);

        _multisigsAcceptByHand();
        c = _config();
        vm.expectRevert(bytes(reason));
        verifier.execute(c);
    }

    // ------------------------------------------------------------------------------------------

    /// @dev Ordinary protocol activity anyone (or the incoming publisher) can cause
    function _ordinaryActivity() internal {
        address anyone = makeAddr("anyone");
        rounds++;
        address carol = makeAddr(string.concat("carol", vm.toString(rounds)));
        address dave = makeAddr(string.concat("dave", vm.toString(rounds)));
        address[] memory vamms = _allVamms();

        // publishes on every published index oracle
        _publishAll();

        // first and later funding settlements on every market (binds unbound quote tokens)
        for (uint256 i = 0; i < vamms.length; i++) {
            vm.prank(anyone);
            clearingHouse.settleFunding(marketRegistry.marketIds(i), anyone);
        }

        // trades on two markets
        fundAndDeposit(carol, 100_000 * USDC_UNIT);
        fundAndDeposit(dave, 100_000 * USDC_UNIT);
        vm.startPrank(carol);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, type(uint256).max, block.timestamp);
        clearingHouse.openPosition(H100_PERP, false, 100e18, 0, block.timestamp);
        vm.stopPrank();
        vm.prank(dave);
        clearingHouse.openPosition(ETH_PERP, false, 2e18, 0, block.timestamp);

        // a risky position, liquidated by the incoming liquidator after the index falls
        address eve = makeAddr(string.concat("eve", vm.toString(rounds)));
        fundAndDeposit(eve, 100_000 * USDC_UNIT);
        vm.prank(eve);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, type(uint256).max, block.timestamp);
        uint256 price = oracle.getPrice();
        uint256 free = _freeCollateral(eve);
        vm.prank(eve);
        clearingHouse.withdraw(address(usdc), free);
        oracle.setPrice((price * 95) / 100);
        if (clearingHouse.isLiquidatable(eve, ETH_PERP)) {
            int256 s = clearingHouse.getPosition(eve, ETH_PERP).size;
            liquidations++;
            vm.prank(keeper);
            clearingHouse.liquidate(eve, ETH_PERP, uint128(uint256(s)) / 4, 0);
            vm.roll(block.number + 1);
        }
        oracle.setPrice(price);

        // time passes, funding accrues and is settled again; a close
        vm.warp(block.timestamp + 20 minutes);
        _publishAll();
        for (uint256 i = 0; i < vamms.length; i++) {
            vm.prank(anyone);
            clearingHouse.settleFunding(marketRegistry.marketIds(i), carol);
        }
        vm.prank(dave);
        clearingHouse.closePosition(ETH_PERP, 1e18, type(uint256).max, block.timestamp);

        // fee sweeps and insurance donations
        clearingHouse.sweepFees(address(feeRouter), address(usdc));
        clearingHouse.sweepFees(address(feeRouter2), address(usdc));
        usdc.mint(anyone, 2_000 * USDC_UNIT);
        vm.startPrank(anyone);
        usdc.approve(address(insuranceFund), type(uint256).max);
        usdc.approve(address(insuranceFund2), type(uint256).max);
        insuranceFund.donate(1_000 * USDC_UNIT);
        insuranceFund2.donate(1_000 * USDC_UNIT);
        vm.stopPrank();
    }

    function _freeCollateral(address user) internal view returns (uint256) {
        uint256 reserved = clearingHouse._totalReservedMargin(user);
        uint256 balance = vault.balanceOf(user, address(usdc));
        return balance > reserved ? balance - reserved : 0;
    }

    /// @dev The incoming publisher (after the cutover) or the retiring one (before) republishes every
    ///      published index at its current price
    function _publishAll() internal {
        address pub = multiOracle.publisher();
        uint256 h100 = multiOracle.getPrice(H100_ASSET);
        vm.prank(pub);
        multiOracle.updatePrice(H100_ASSET, h100, block.timestamp);
        pub = updatableOracle.publisher();
        uint256 eth = updatableOracle.getPrice();
        vm.prank(pub);
        updatableOracle.updatePrice(eth, block.timestamp);
        _publishCu(address(cuOracle), B200_ASSET, 5e18);
        _publishCu(address(cuOracle2), A100_ASSET, 3e18);
    }

    function _publishCu(address o, bytes32 asset, uint256 price) internal {
        address pub = ICuOraclePublish(o).allowedRoles(publisher) ? publisher : deployer;
        if (block.timestamp < ICuOraclePublish(o).lastCommitTimestamp(asset) + ICuOraclePublish(o).minTimeInterval()) {
            return;
        }
        uint256 delay = ICuOraclePublish(o).minCommitRevealDelay();
        vm.prank(pub);
        ICuOraclePublish(o).commitPrice(asset, keccak256(abi.encodePacked(price, NONCE)), block.timestamp);
        vm.warp(block.timestamp + delay);
        vm.prank(pub);
        ICuOraclePublish(o).updatePrices(asset, price, NONCE);
    }
}

contract MockFeed33 {
    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, 1e8, block.timestamp, block.timestamp, 1);
    }
}

interface ICuOraclePublish {
    function allowedRoles(address account) external view returns (bool);
    function lastCommitTimestamp(bytes32 assetId) external view returns (uint256);
    function minTimeInterval() external view returns (uint256);
    function minCommitRevealDelay() external view returns (uint256);
    function commitPrice(bytes32 assetId, bytes32 commit, uint256 deadline) external;
    function updatePrices(bytes32 assetId, uint256 price, bytes32 nonce) external;
}
