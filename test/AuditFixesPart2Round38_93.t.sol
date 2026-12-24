// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {vAMM} from "../src/vAMM.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Audit finding 93, round 38: a long too small to be paid any quote at a mark at or below
///         1e18 can still be sold by a close, a flip or a liquidation.
contract Round38Finding93Test is BaseTest {
    bytes32 internal constant CHEAP = keccak256("CHEAP-PERP");
    vAMM internal cheapVamm;
    MockOracle internal cheapIndex;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        cheapIndex = new MockOracle(0.5e18, 18);
        cheapIndex.setMarketRegistry(address(marketRegistry));
        cheapVamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (address(clearingHouse), address(cheapIndex), 0.5e18, 1_000e18, LIQUIDITY_INDEX, 0, 100, 1e18)
                    )
                )
            )
        );
        cheapVamm.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: CHEAP,
                vamm: address(cheapVamm),
                oracle: address(cheapIndex),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(CHEAP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 0);
        vm.stopPrank();
        fundAndDeposit(alice, 1_000e18);
    }

    /// The floored sale still refuses a zero output (a short open); the sale through the floors,
    /// which a liquidation uses, fills a dust long for no quote instead of reverting.
    function test_LiquidationSwapSellsDustForNoQuote() public {
        vm.startPrank(address(clearingHouse));
        vm.expectRevert(bytes("no out"));
        cheapVamm.sellBase(2, 0);
        (int256 baseDelta, int256 quoteDelta,) = cheapVamm.liquidationSwap(false, 2, 0);
        vm.stopPrank();
        assertEq(baseDelta, -2);
        assertEq(quoteDelta, 0);
    }

    /// A 2-wei long (paid no quote at $0.50) closes in full.
    function test_DustLongCloses() public {
        vm.startPrank(alice);
        clearingHouse.openPosition(CHEAP, true, 2, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, CHEAP).size, 2);
        clearingHouse.closePosition(CHEAP, 2, 0, block.timestamp);
        vm.stopPrank();
        assertEq(clearingHouse.getPosition(alice, CHEAP).size, 0);
    }

    /// A flip from a dust long closes it at no quote and enters the short at the price of its own swap.
    function test_DustLongFlips() public {
        vm.startPrank(alice);
        clearingHouse.openPosition(CHEAP, true, 2, 0, block.timestamp);
        clearingHouse.openPosition(CHEAP, false, 10e18 + 2, 0, block.timestamp);
        vm.stopPrank();
        assertEq(clearingHouse.getPosition(alice, CHEAP).size, -10e18);
        uint256 entry = clearingHouse.getPosition(alice, CHEAP).entryPriceX18;
        // The short's entry is its own swap's average (about 0.49505), not diluted by the closing leg.
        assertApproxEqRel(entry, 0.49505e18, 0.0001e18);
    }

    /// A close of a few wei of a long whose equity is below its initial margin (here only from its own
    /// open's price impact at the index) is not held to the initial margin check by the fixed
    /// rounding charge on its realized PnL, which exceeds the slice's margin of 0 wei.
    function test_TinyPartialCloseBelowInitialMarginPasses() public {
        vm.startPrank(alice);
        clearingHouse.openPosition(CHEAP, true, 10e18, 0, block.timestamp);
        vm.roll(block.number + 1);
        clearingHouse.closePosition(CHEAP, 3, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, CHEAP).size, 10e18 - 3);
        clearingHouse.closePosition(CHEAP, 1e18, 0, block.timestamp);
        vm.stopPrank();
        assertEq(clearingHouse.getPosition(alice, CHEAP).size, 9e18 - 3);
    }
}
