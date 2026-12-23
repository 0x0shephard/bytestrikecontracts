// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {vAMM} from "../../src/vAMM.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Regression for the protocol liquidation penalty share taken beside a bankrupt sibling:
///         ClearingHouse::_routeLiqPenalty caps the protocol's share at the balance above
///         _openLossUnits, as liquidate caps the keeper's, so ending a penalty episode on a
///         non-bankrupt position never takes collateral a bankrupt same-quote sibling needs. The
///         order of the liquidations no longer moves anything to the treasury at the expense of the
///         insurance fund or of socialized depositors.
contract ProtocolPenaltyRespectsOpenLossesTest is BaseTest {
    bytes32 internal constant MARKET_B = keccak256("BTC-PERP");

    uint128 internal constant SIZE_A = 8e18;
    uint128 internal constant SIZE_B = 20e18;
    uint256 internal constant ALICE_DEPOSIT = 4_000e18;
    uint256 internal constant DROP_A = 1_940e18;
    uint256 internal constant GAP_B = 1_200e18;

    address internal carol;
    address internal restorer;
    MockOracle internal oracleB;
    vAMM internal vammB;

    function setUp() public override {
        super.setUp();
        carol = makeAddr("carol");
        restorer = makeAddr("restorer");

        vm.startPrank(admin);
        oracleB = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory initB = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(oracleB),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        vammB = vAMM(address(new ERC1967Proxy(address(new vAMM()), initB)));
        vammB.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: MARKET_B,
                vamm: address(vammB),
                oracle: address(oracleB),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(
            MARKET_B,
            IMR_BPS,
            MMR_BPS,
            LIQUIDATION_PENALTY_BPS,
            PENALTY_CAP,
            MAX_POSITION_SIZE,
            MIN_POSITION_SIZE
        );
        vm.stopPrank();
    }

    function _moveMark(bytes32 marketId, vAMM amm, uint256 target) internal {
        (uint256 x, uint256 y) = amm.getReserves();
        uint256 xTarget = _sqrtBase((x * y / target) * 1e18);
        if (xTarget == x) return;
        vm.prank(bob);
        clearingHouse.openPosition(marketId, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0, block.timestamp);
    }

    function _preparePositions() internal {
        fundAndDeposit(carol, 100_000e18);
        fundAndDeposit(bob, 100_000e18);
        fundAndDeposit(restorer, 100_000e18);
        fundAndDeposit(alice, ALICE_DEPOSIT);

        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE_A, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, SIZE_B, 0, block.timestamp);
        vm.stopPrank();

        // Market A drops 3% (liquidatable, non-bankrupt); market B gaps 40% (deeply bankrupt)
        setOraclePrice(DROP_A);
        _moveMark(ETH_PERP, vamm, DROP_A);
        oracleB.setPrice(GAP_B);
        _moveMark(MARKET_B, vammB, GAP_B);

        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "A not liquidatable");
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B not liquidatable");
    }

    function test_ProtocolPenaltyBesideBankruptSiblingLeavesInsuranceWhole() public {
        _preparePositions();

        uint256 snap = vm.snapshotState();

        // Branch 1: keeper liquidates A first, then bankrupt sibling B
        uint256 keeperBefore = getCollateralBalance(liquidator) + usdc.balanceOf(liquidator);
        uint256 routerBefore = usdc.balanceOf(address(feeRouter));
        uint256 fundBefore = insuranceFund.totalReceived() - insuranceFund.totalPaid();

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, SIZE_A, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A not closed in one call");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "owed share not cleared");

        // Both penalty shares are capped by _openLossUnits: neither the keeper nor the protocol is
        // paid out of collateral B's open losses need
        assertEq(getCollateralBalance(liquidator) + usdc.balanceOf(liquidator), keeperBefore, "keeper paid");
        uint256 treasuryGainAThenB = usdc.balanceOf(address(feeRouter)) - routerBefore;
        assertEq(treasuryGainAThenB, 0, "protocol penalty taken from bankrupt sibling's collateral");

        liquidateFully(alice, MARKET_B, restorer);
        assertEq(clearingHouse.getPosition(alice, MARKET_B).size, 0, "B not closed");
        uint256 fundAfterAThenB = insuranceFund.totalReceived() - insuranceFund.totalPaid();
        (uint256 fromInsAThenB,,,,) = clearingHouse.shortfallStats(address(usdc));

        // Branch 2: same starting state, keeper liquidates B first, then A
        vm.revertToState(snap);
        liquidateFully(alice, MARKET_B, restorer);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, SIZE_A, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A not closed in B-first branch");
        assertEq(clearingHouse.getPosition(alice, MARKET_B).size, 0, "B not closed in B-first branch");

        uint256 treasuryGainBThenA = usdc.balanceOf(address(feeRouter)) - routerBefore;
        uint256 fundAfterBThenA = insuranceFund.totalReceived() - insuranceFund.totalPaid();
        (uint256 fromInsBThenA,,,,) = clearingHouse.shortfallStats(address(usdc));

        // The order of the liquidations no longer moves a penalty from the insurance fund to the treasury
        assertEq(treasuryGainBThenA, 0, "B-first branch routed penalty");
        assertEq(treasuryGainAThenB, treasuryGainBThenA, "treasury gain depends on the order");
        assertEq(fromInsAThenB, fromInsBThenA, "insurance draw depends on the order");
        assertEq(fundAfterAThenB, fundAfterBThenA, "fund balance depends on the order");
        assertLe(fundAfterAThenB, fundBefore, "fund gained");
    }

    function test_ProtocolPenaltyBesideBankruptSiblingIsNotSocialized() public {
        // Rebind both markets to an empty InsuranceFund and a FeeRouter with the 30/70 planned liquidation split
        vm.startPrank(admin);
        InsuranceFund emptyFund = new InsuranceFund(address(usdc), address(clearingHouse));
        FeeRouter plannedRouter = new FeeRouter(address(usdc), address(emptyFund), treasury, address(clearingHouse), 5000, 3000);
        emptyFund.setFeeRouter(address(plannedRouter), true);
        emptyFund.setAuthorized(address(clearingHouse), true);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(plannedRouter), address(emptyFund));
        marketRegistry.setMarketParams(MARKET_B, TRADE_FEE_BPS, address(plannedRouter), address(emptyFund));
        vm.stopPrank();

        _preparePositions();

        uint256 snap = vm.snapshotState();

        // Branch 1: keeper liquidates A first, then bankrupt sibling B
        uint256 keeperBefore = getCollateralBalance(liquidator) + usdc.balanceOf(liquidator);
        uint256 routerBefore = usdc.balanceOf(address(plannedRouter));

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, SIZE_A, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A not closed in one call");
        assertEq(getCollateralBalance(liquidator) + usdc.balanceOf(liquidator), keeperBefore, "keeper paid");

        // No protocol penalty share reaches the treasury out of the bankrupt account
        uint256 treasuryGainAThenB = usdc.balanceOf(address(plannedRouter)) - routerBefore;
        assertEq(treasuryGainAThenB, 0, "treasury collected protocol penalty from bankrupt sibling's collateral");

        liquidateFully(alice, MARKET_B, restorer);
        (,, uint256 socializedAThenB,,) = clearingHouse.shortfallStats(address(usdc));
        uint256 carolAfterAThenB = getCollateralBalance(carol);

        // Branch 2: same starting state, keeper liquidates B first, then A
        vm.revertToState(snap);
        liquidateFully(alice, MARKET_B, restorer);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, SIZE_A, 0);
        vm.roll(vm.getBlockNumber() + 1);
        (,, uint256 socializedBThenA,,) = clearingHouse.shortfallStats(address(usdc));
        uint256 carolAfterBThenA = getCollateralBalance(carol);

        // Innocent depositors bear the same socialized loss whichever position is liquidated first
        assertEq(usdc.balanceOf(address(plannedRouter)) - routerBefore, 0, "B-first branch routed penalty");
        assertEq(socializedAThenB, socializedBThenA, "socialized loss depends on the order");
        assertEq(carolAfterAThenB, carolAfterBThenA, "Carol's balance depends on the order");
    }

    /// @dev Another path that ends a penalty episode: a funding settlement anyone can call. A partial
    ///      liquidation of A leaves the protocol's share owed; A then recovers while B stays bankrupt,
    ///      and settleFunding ends A's episode. The cap pays nothing of it from B's collateral, and A,
    ///      still open, keeps the share owed: an episode end that leaves the position open never
    ///      forgives, so the moment a caller picks cannot drop it.
    function test_ProtocolPenaltyAtSettlementEpisodeEndBesideBankruptSiblingIsKeptOwed() public {
        _preparePositions();

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, SIZE_A / 4, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "A no longer liquidatable");
        assertGt(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "nothing owed");

        // A recovers; B is still bankrupt
        setOraclePrice(INITIAL_ETH_PRICE);
        _moveMark(ETH_PERP, vamm, INITIAL_ETH_PRICE);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "A still liquidatable");
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B no longer liquidatable");

        uint256 routerBefore = usdc.balanceOf(address(feeRouter));
        uint256 aliceBefore = getCollateralBalance(alice);
        uint256 owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        vm.prank(carol);
        clearingHouse.settleFunding(ETH_PERP, alice);

        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "owed share forgiven");
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).liquidationPenaltyCharged, 0, "episode not ended");
        assertEq(usdc.balanceOf(address(feeRouter)), routerBefore, "protocol penalty taken from bankrupt sibling's collateral");
        assertEq(getCollateralBalance(alice), aliceBefore, "balance debited");

        // A second settlement takes nothing from B's collateral either
        vm.prank(carol);
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(usdc.balanceOf(address(feeRouter)), routerBefore, "share charged against B's need");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "owed share forgiven");
    }

    /// @dev Control: with a healthy sibling the protocol's share is still collected in full when
    ///      the episode ends.
    function test_ProtocolPenaltyCollectedWithoutBankruptSibling() public {
        fundAndDeposit(bob, 100_000e18);
        fundAndDeposit(alice, ALICE_DEPOSIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE_A, 0, block.timestamp);
        setOraclePrice(DROP_A);
        _moveMark(ETH_PERP, vamm, DROP_A);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "A not liquidatable");

        uint256 routerBefore = usdc.balanceOf(address(feeRouter));
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, SIZE_A, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A not closed");
        assertGt(usdc.balanceOf(address(feeRouter)) - routerBefore, 50e18, "protocol penalty not collected");
    }
}
