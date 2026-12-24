// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {IOracle} from "../src/Interfaces/IOracle.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Audit finding 7, round 38: one unit of account, the quote token. Trade fees, liquidation
///         penalties and margin are all in quote-token units, whatever the quote token's USD price.
contract Round38Finding7Test is BaseTest {
    bytes32 internal constant WETH_QUOTED = keccak256("H100-WETH");
    MockOracle internal wethIndex;

    /// @dev A WETH-quoted market (index in WETH) with a 20 bps fee, WETH at $3,000.
    function _wethMarket() internal {
        vm.startPrank(admin);
        oracle.setSymbolPrice("WETH", 3_000e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(weth),
                baseUnit: 1e18,
                haircutBps: 0,
                liqIncentiveBps: 200,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "WETH"
            })
        );
        wethIndex = new MockOracle(0.001e18, 18);
        wethIndex.setMarketRegistry(address(marketRegistry));
        vAMM wVamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (address(clearingHouse), address(wethIndex), 0.001e18, 100_000e18, LIQUIDITY_INDEX, 0, 100, 1e18)
                    )
                )
            )
        );
        InsuranceFund wFund = new InsuranceFund(address(weth), address(clearingHouse));
        FeeRouter wRouter = new FeeRouter(address(weth), address(wFund), treasury, address(clearingHouse), 5_000, 5_000);
        wFund.setFeeRouter(address(wRouter), true);
        wVamm.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: WETH_QUOTED,
                vamm: address(wVamm),
                oracle: address(wethIndex),
                baseAsset: address(usdc),
                quoteToken: address(weth),
                baseUnit: 1e18,
                feeBps: 20,
                feeRouter: address(wRouter),
                insuranceFund: address(wFund)
            })
        );
        clearingHouse.setRiskParams(WETH_QUOTED, 1_000, 500, 200, 0, 0, 0);
        vm.stopPrank();

        weth.mint(alice, 0.15e18);
        vm.startPrank(alice);
        weth.approve(address(vault), 0.15e18);
        clearingHouse.deposit(address(weth), 0.15e18);
        vm.stopPrank();
    }

    /// The trade fee on a WETH-quoted market is its configured rate in WETH.
    function test_WethQuotedTradeFeeInQuoteUnits() public {
        _wethMarket();
        uint256 balBefore = vault.balanceOf(alice, address(weth));
        vm.prank(alice);
        clearingHouse.openPosition(WETH_QUOTED, true, 1_000e18, 0, vm.getBlockTimestamp());
        uint256 feePaid = balBefore - vault.balanceOf(alice, address(weth));
        // ~1 WETH notional at 20 bps
        assertApproxEqRel(feePaid, 0.002e18, 0.02e18);
    }

    /// The keeper's share of the penalty on a WETH-quoted market is its configured rate in WETH.
    function test_WethQuotedLiquidationPenaltyInQuoteUnits() public {
        _wethMarket();
        vm.prank(alice);
        clearingHouse.openPosition(WETH_QUOTED, true, 1_000e18, 0, vm.getBlockTimestamp());
        wethIndex.setPrice(0.00093e18);
        assertTrue(clearingHouse.isLiquidatable(alice, WETH_QUOTED));
        uint256 liqBefore = vault.balanceOf(liquidator, address(weth));
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, WETH_QUOTED, 1_000e18, 0);
        uint256 keeperPaid = vault.balanceOf(liquidator, address(weth)) - liqBefore;
        // 2% of ~0.93 WETH notional, half to the keeper
        assertApproxEqRel(keeperPaid, 0.0093e18, 0.02e18);
    }

    /// With the index published in the quote token (USDC per unit), a USDC depeg changes nothing: a
    /// position collateralized above maintenance in USDC stays healthy.
    function test_QuoteDepegDoesNotLiquidateSolventPosition() public {
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 550, 500, 250, PENALTY_CAP, 0, 0);
        address carol = makeAddr("carol");
        fundAndDeposit(carol, (INITIAL_ETH_PRICE * 580) / 10_000);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, vm.getBlockTimestamp());
        assertFalse(clearingHouse.isLiquidatable(carol, ETH_PERP));

        oracle.setSymbolPrice("USDC", 0.87e18);
        assertFalse(clearingHouse.isLiquidatable(carol, ETH_PERP));
    }

    /// getAccountValue values the balance as margin is valued, at par less the haircut, so a quote
    /// depeg moves nothing and a haircut lowers it exactly as it lowers the margin's backing.
    /// (Since finding 101 it also counts the position's PnL and no longer subtracts reserved margin.)
    function test_AccountValueAtParLessHaircut() public {
        fundAndDeposit(alice, 1_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, vm.getBlockTimestamp());
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        clearingHouse.withdraw(address(usdc), vault.balanceOf(alice, address(usdc)) - reserved);
        vm.stopPrank();
        int256 pnl = _pnl(alice, ETH_PERP);
        assertEq(clearingHouse.getAccountValue(alice), int256(reserved) + pnl);

        oracle.setSymbolPrice("USDC", 0.87e18);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP));
        assertEq(clearingHouse.getAccountValue(alice), int256(reserved) + pnl, "a depeg moved the account value");

        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = 1_000;
        vm.prank(admin);
        vault.setCollateralParams(address(usdc), cfg);
        assertEq(clearingHouse.getAccountValue(alice), int256(reserved * 9 / 10) + pnl);
    }

    /// Unrealized PnL of the position at the index.
    function _pnl(address account, bytes32 marketId) internal view returns (int256) {
        IClearingHouse.PositionView memory p = clearingHouse.getPosition(account, marketId);
        IMarketRegistry.Market memory m = marketRegistry.getMarket(marketId);
        uint256 px = IOracle(m.oracle).getPrice();
        return (int256(px) - int256(p.entryPriceX18)) * p.size / 1e18;
    }

    /// On a WETH-quoted market the account value is in WETH (the quote token), not in USD.
    function test_AccountValueInQuoteUnits() public {
        _wethMarket();
        assertEq(clearingHouse.getAccountValue(alice), 0.15e18);
        vm.prank(alice);
        clearingHouse.openPosition(WETH_QUOTED, true, 1_000e18, 0, vm.getBlockTimestamp());
        int256 expected = int256(vault.balanceOf(alice, address(weth))) + _pnl(alice, WETH_QUOTED);
        assertEq(clearingHouse.getAccountValue(alice), expected);
    }
}
