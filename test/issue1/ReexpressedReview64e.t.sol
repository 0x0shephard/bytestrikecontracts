// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {vAMM} from "../../src/vAMM.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice With a 1% haircut on the 18-decimal quote token one token unit values at 0. Alice's ETH long is
/// liquidated with a loss larger than her whole balance, leaving her balance at 0 while her longs on markets
/// B and C keep their reserved margin; she then deposits one unit. Once B's index rises, B is healthy on its
/// profit alone with margin above its penalty floor. Drawing surplus margin against a one-unit balance then
/// finds it worth 0 and draws nothing instead of dividing by that value, so a settlement that ends B's
/// penalty episode, and a liquidation of C that leaves one unit in the balance, both go through.
contract ReexpressedReview64eTest is BaseTest {
    bytes32 internal constant MARKET_B = keccak256("B-PERP");
    bytes32 internal constant MARKET_C = keccak256("C-PERP");
    MockOracle internal oracleB;
    vAMM internal vammB;
    MockOracle internal oracleC;
    address internal restorer;

    uint128 internal constant ALICE_SIZE = 30e18;
    uint128 internal constant SIZE_B = 1e18;
    uint128 internal constant SIZE_C = 1e17;
    uint128 internal constant BOB_SIZE = 84e18;
    uint256 internal constant GAP_INDEX = 1_800e18;
    uint256 internal constant B_DROP_INDEX = 1_930e18;
    uint256 internal constant B_RECOVERED_INDEX = 3_000e18;
    uint16 internal constant HAIRCUT_BPS = 100;

    function setUp() public override {
        super.setUp();
        restorer = makeAddr("restorer");

        // markets B and C share the quote token and each has its own index oracle
        (oracleB, vammB) = _addMarket(MARKET_B);
        (oracleC,) = _addMarket(MARKET_C);

        // the quote token carries a 1% haircut
        vm.startPrank(admin);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = HAIRCUT_BPS;
        vault.setCollateralParams(address(usdc), cfg);
        vm.stopPrank();

        fundAndDeposit(restorer, 200_000e18);

        // alice holds a 1 ETH long on B, a 0.1 ETH long on C and a 30 ETH long on ETH_PERP
        fundAndDeposit(alice, 5_610e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(MARKET_B, true, SIZE_B, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_C, true, SIZE_C, 0, block.timestamp);
        clearingHouse.openPosition(ETH_PERP, true, ALICE_SIZE, 0, block.timestamp);
        vm.stopPrank();

        fundAndDeposit(bob, 100_000e18);
    }

    function _addMarket(bytes32 marketId) internal returns (MockOracle oracle, vAMM v) {
        vm.startPrank(admin);
        oracle = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory initData = abi.encodeWithSelector(
            vAMM.initialize.selector,
            address(clearingHouse),
            address(oracle),
            INITIAL_ETH_PRICE,
            INITIAL_BASE_RESERVE,
            LIQUIDITY_INDEX,
            VAMM_FEE_BPS,
            FUNDING_MAX_BPS_PER_HOUR,
            FUNDING_K
        );
        v = vAMM(address(new ERC1967Proxy(address(new vAMM()), initData)));
        v.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: marketId,
                vamm: address(v),
                oracle: address(oracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(
            marketId, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
    }

    // the ETH index gaps down and the ETH long's liquidation takes alice's whole balance; she deposits one unit
    function _wipeToDust() internal {
        // the ETH index gaps down to 1,800 and bob opens an 84 ETH short that brings the mark to it
        setOraclePrice(GAP_INDEX);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, BOB_SIZE, 0, block.timestamp);

        // the ETH long's loss exceeds alice's whole balance, so its liquidation leaves her balance at 0
        liquidateFully(alice, ETH_PERP, restorer);
        assertEq(getPosition(alice).size, 0, "ETH long still open");
        assertEq(getCollateralBalance(alice), 0, "balance left after the loss");

        // alice deposits one token unit, which the vault values at 0 after the haircut
        fundAndDeposit(alice, 1);
        assertEq(vault.getTokenValueX18(address(usdc), 1), 0);
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_C), "C long not liquidatable");
    }

    // B's index rises until the B long is healthy on its profit alone, with margin above its penalty floor
    function _recoverB() internal {
        oracleB.setPrice(B_RECOVERED_INDEX);
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B long still liquidatable");
        uint256 floor = uint256(clearingHouse.getPosition(alice, MARKET_B).size) * B_RECOVERED_INDEX / 1e18
            * LIQUIDATION_PENALTY_BPS / 10_000;
        assertGt(clearingHouse.getPosition(alice, MARKET_B).margin, floor, "B margin at its penalty floor");
    }

    function test_SettleFundingEndsEpisodeWithDustBalance() public {
        // B's index falls and bob's short brings the B mark to it; a partial liquidation of B leaves the
        // protocol's half of its penalty owed and B still liquidatable
        oracleB.setPrice(B_DROP_INDEX);
        (uint256 x, uint256 y) = vammB.getReserves();
        uint256 xTarget = _sqrtBase((x * y / B_DROP_INDEX) * 1e18);
        vm.prank(bob);
        clearingHouse.openPosition(MARKET_B, false, uint128(xTarget - x), 0, block.timestamp);
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B long not liquidatable");
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_B, SIZE_B / 2, 0);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 owed = clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B);
        assertGt(owed, 0, "nothing owed");
        assertGt(clearingHouse.getPosition(alice, MARKET_B).size, 0, "B closed");
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B healthy after one call");

        _wipeToDust();
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), owed, "episode ended");

        // B recovers on profit alone; the settlement ends its episode (the running total resets), and
        // the owed share, which the dust balance cannot pay, stays owed on the open position instead
        // of being dropped: an episode end that leaves the position open never forgives. It is not
        // bad debt either.
        _recoverB();
        uint256 badDebtBefore = clearingHouse.totalBadDebt();
        clearingHouse.settleFunding(MARKET_B, alice);
        assertEq(clearingHouse.getPosition(alice, MARKET_B).liquidationPenaltyCharged, 0, "episode not ended");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), owed, "owed share dropped");
        assertEq(clearingHouse.totalBadDebt(), badDebtBefore, "owed share recorded as bad debt");
        assertEq(getCollateralBalance(alice), 1, "dust balance moved");
    }

    function test_LiquidateWithDustBalanceAndProfitableSibling() public {
        _wipeToDust();
        _recoverB();
        uint256 marginB = clearingHouse.getPosition(alice, MARKET_B).margin;

        // a dry run of the C liquidation gives its realized loss; alice tops her balance up by that loss,
        // so the liquidation leaves exactly one unit in her balance
        uint256 snap = vm.snapshotState();
        fundAndDeposit(alice, 1e18);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_C, SIZE_C, 0);
        vm.roll(vm.getBlockNumber() + 1);
        int256 realized = clearingHouse.getPosition(alice, MARKET_C).realizedPnL;
        vm.revertToState(snap);
        assertLt(realized, 0, "C liquidation realized no loss");
        fundAndDeposit(alice, uint256(-realized));

        // the C long is still liquidatable and a keeper liquidates it; B keeps its margin
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_C), "C long not liquidatable");
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_C, SIZE_C, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(clearingHouse.getPosition(alice, MARKET_C).size, 0, "C long not liquidated");
        assertEq(clearingHouse.getPosition(alice, MARKET_B).margin, marginB, "B margin drawn");
        assertEq(getCollateralBalance(alice), 1, "liquidation did not leave one unit");
    }
}
