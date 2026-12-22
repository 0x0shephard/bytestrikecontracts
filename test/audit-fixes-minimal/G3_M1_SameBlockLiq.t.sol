// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {vAMM} from "../../src/vAMM.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

contract AtomicLiquidatorHarness {
    ClearingHouse public immutable ch;

    constructor(ClearingHouse _ch) {
        ch = _ch;
    }

    function executeAtomicRoundTripLiquidation(
        bytes32 marketId,
        address account,
        uint128 shortSize,
        uint128 liqSize
    ) external {
        ch.openPosition(marketId, false, shortSize, 0, block.timestamp);
        ch.liquidate(account, marketId, liqSize, 0);
        ch.closePosition(marketId, shortSize, 0, block.timestamp);
    }
}

/// @notice Regression tests for M-1 (#105): per-market same-block post-liquidation trade guard.
contract G3_M1_SameBlockLiqTest is BaseTest {
    AtomicLiquidatorHarness internal atomicLiquidator;
    bytes32 internal constant MARKET_B = keccak256("GPU-B-PERP");
    MockOracle internal oracleB;
    vAMM internal vammB;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 800, 500, 200, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE);
        atomicLiquidator = new AtomicLiquidatorHarness(clearingHouse);
        clearingHouse.setWhitelistedLiquidator(address(atomicLiquidator), true);

        oracleB = new MockOracle(INITIAL_ETH_PRICE, 18);
        vammB = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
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
                    )
                )
            )
        );
        vammB.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: MARKET_B,
                vamm: address(vammB),
                oracle: address(oracleB),
                baseAsset: makeAddr("baseB"),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(MARKET_B, 800, 500, 200, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE);
        vm.stopPrank();
    }

    function _setupLiquidatableAlice() internal {
        fundAndDeposit(alice, 3_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 15e18, 0, block.timestamp);

        fundAndDeposit(bob, 50_000 * USDC_UNIT);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 35e18, 0, block.timestamp);

        fundAndDeposit(address(atomicLiquidator), 20_000 * USDC_UNIT);
        vm.prank(admin);
        oracle.setPrice(1_923e18);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP));
    }

    // 1. Atomic open -> liquidate -> close sandwich reverts SameBlockPostLiquidationTrade
    function test_M1_AtomicSandwichReverts() public {
        _setupLiquidatableAlice();
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        atomicLiquidator.executeAtomicRoundTripLiquidation(ETH_PERP, alice, 8e18, 15e18);
    }

    // 2. Same-block openPosition/closePosition revert; next-block succeeds; different market succeeds
    function test_M1_SameBlockBlockedNextBlockAndOtherMarketAllowed() public {
        _setupLiquidatableAlice();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 15e18, 0);

        // Same market in same block: both openPosition and closePosition revert
        vm.startPrank(bob);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);

        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);

        // Different market in same block: succeeds!
        clearingHouse.openPosition(MARKET_B, true, 1e18, 0, block.timestamp);
        vm.stopPrank();

        // Next block on same market: both openPosition and closePosition succeed!
        vm.roll(block.number + 1);
        vm.startPrank(bob);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.stopPrank();
    }

    // 3. Multiple same-block liquidations on the same market remain allowed
    function test_M1_MultipleSameBlockLiquidationsAllowed() public {
        _setupLiquidatableAlice();
        vm.startPrank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 5e18, 0);
        clearingHouse.liquidate(alice, ETH_PERP, 5e18, 0);
        vm.stopPrank();
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 5e18);
    }

    // 4. Arbitrum One (42161) and Sepolia (421614) use ArbSys(0x64).arbBlockNumber()
    function test_M1_ArbitrumL2BlockNumberUsed() public {
        vm.chainId(42161);
        vm.mockCall(address(0x64), abi.encodeWithSignature("arbBlockNumber()"), abi.encode(uint256(500)));
        _setupLiquidatableAlice();

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 15e18, 0);

        // Even if L1 block.number rolls, same L2 arbBlockNumber (500) still reverts!
        vm.roll(block.number + 10);
        vm.prank(bob);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);

        // Next L2 block (501) unlocks trading immediately even if L1 block.number does not change
        vm.mockCall(address(0x64), abi.encodeWithSignature("arbBlockNumber()"), abi.encode(uint256(501)));
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
    }

    // 5. Block 0 safety: +1 sentinel ensures block 0 works identically to any other block
    function test_M1_BlockZeroSentinelSafe() public {
        vm.roll(0);
        _setupLiquidatableAlice(); // trading at block 0 before any liquidation succeeds!

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 15e18, 0);

        // Same block (0) after liquidation reverts
        vm.prank(bob);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);

        // Block 1 succeeds
        vm.roll(1);
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
    }
}
