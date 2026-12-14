// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "script/MockERC20.sol";
import {MockOracle} from "test/mocks/MockOracle.sol";
import {CollateralVault} from "src/CollateralVault.sol";
import {MarketRegistry} from "src/MarketRegistry.sol";
import {ClearingHouse} from "src/ClearingHouse.sol";
import {ClearingHouseFunding} from "src/ClearingHouseFunding.sol";
import {ClearingHouseLogic} from "src/ClearingHouseLogic.sol";
import {vAMM} from "src/vAMM.sol";
import {FeeRouter} from "src/FeeRouter.sol";
import {InsuranceFund} from "src/InsuranceFund.sol";
import {IMarketRegistry} from "src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "src/Interfaces/ICollateralVault.sol";
import {IClearingHouse} from "src/Interfaces/IClearingHouse.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Finding 5: the penalty pre-draw measures sibling surplus on the whole live balance.
contract AuditFixesPart2Rescan5Test is Test {
    uint256 constant UNIT = 1e6;
    bytes32 constant TARGET = keccak256("target");
    bytes32 constant SIBLING = keccak256("sibling");
    address alice = address(0xA11CE);
    address keeper = address(0xBEEF);

    MockERC20 usdc;
    MockERC20 base;
    MockOracle quoteOracle;
    MockOracle targetOracle;
    MockOracle siblingOracle;
    CollateralVault vault;
    MarketRegistry registry;
    ClearingHouse ch;
    ClearingHouseLogic logic;
    FeeRouter router;
    InsuranceFund fund;
    vAMM targetVamm;
    vAMM siblingVamm;

    function setUp() public {
        usdc = new MockERC20("USD Coin", "USDC", 6);
        base = new MockERC20("Base", "BASE", 18);
        quoteOracle = new MockOracle(1e18, 18);
        quoteOracle.setSymbolPrice("USDC", 1e18);
        targetOracle = new MockOracle(2e18, 18);
        siblingOracle = new MockOracle(2e18, 18);
        vault = new CollateralVault();
        vault.setOracle(address(quoteOracle));
        registry = new MarketRegistry();
        logic = new ClearingHouseLogic();
        ch = ClearingHouse(address(new ERC1967Proxy(
            address(new ClearingHouse(address(logic), address(new ClearingHouseFunding()))),
            abi.encodeCall(ClearingHouse.initialize, (address(vault), address(registry), address(this)))
        )));
        vault.setClearinghouse(address(ch));
        vault.registerCollateral(ICollateralVault.CollateralConfig({
            token: address(usdc), baseUnit: UNIT, haircutBps: 0, liqIncentiveBps: 200,
            cap: 0, accountCap: 0, enabled: true, depositPaused: false, withdrawPaused: false,
            oracleSymbol: "USDC"
        }));
        fund = new InsuranceFund(address(usdc), address(ch));
        router = new FeeRouter(address(usdc), address(fund), address(this), address(ch), 5000, 5000);
        fund.setFeeRouter(address(router), true);
        fund.setAuthorized(address(ch), true);
        registry.setClearingHouse(address(ch));
        targetVamm = _market(TARGET, targetOracle);
        siblingVamm = _market(SIBLING, siblingOracle);
        ch.setWhitelistedLiquidator(keeper, true);
    }

    function _market(bytes32 id, MockOracle indexOracle) internal returns (vAMM m) {
        m = vAMM(address(new ERC1967Proxy(
            address(new vAMM()),
            abi.encodeCall(vAMM.initialize,
                (address(ch), address(indexOracle), 2e18, 10_000_000e18, uint128(1e24),
                    uint16(0), 100, 1e18))
        )));
        m.setRegistry(address(registry));
        registry.addMarket(IMarketRegistry.AddMarketConfig({
            marketId: id, vamm: address(m), oracle: address(indexOracle), baseAsset: address(base),
            quoteToken: address(usdc), baseUnit: 1e18, feeBps: 10,
            feeRouter: address(router), insuranceFund: address(fund)
        }));
        ch.setRiskParams(id, 1000, 500, 200, 10_000e18, 0, 0);
    }

    function _fund(address who, uint256 units) internal {
        usdc.mint(who, units);
        vm.startPrank(who);
        usdc.approve(address(vault), type(uint256).max);
        ch.deposit(address(usdc), units);
        vm.stopPrank();
    }

    function test_PartialLiquidationDrawsSiblingSurplusUnderHaircut() public {
        address shortTrader = address(0xC0FFEE);
        address targetMover = address(0xA0);
        address siblingMover = address(0xB0);
        _fund(alice, 5_000 * UNIT);
        vm.startPrank(alice);
        ch.openPosition(TARGET, true, 500e18, 0, block.timestamp);
        ch.openPosition(SIBLING, true, 9_900e18, 0, block.timestamp);
        vm.stopPrank();

        IClearingHouse.PositionView memory initialTarget = ch.getPosition(alice, TARGET);
        IClearingHouse.PositionView memory initialSibling = ch.getPosition(alice, SIBLING);
        uint256 initialReserved = initialTarget.margin + initialSibling.margin;
        uint256 initialBalance = vault.balanceOf(alice, address(usdc));
        uint256 retain = (initialReserved + 1e17 + 1e12 - 1) / 1e12;
        vm.prank(alice);
        ch.withdraw(address(usdc), initialBalance - retain);
        targetOracle.setPrice(initialTarget.entryPriceX18 * 99 / 100);
        siblingOracle.setPrice(initialSibling.entryPriceX18 * 99 / 100);

        _fund(shortTrader, 100_000 * UNIT);
        vm.startPrank(shortTrader);
        ch.openPosition(TARGET, false, 1e18, 0, block.timestamp);
        ch.openPosition(SIBLING, false, 1e18, 0, block.timestamp);
        vm.stopPrank();
        _fund(targetMover, 1_000_000 * UNIT);
        _fund(siblingMover, 1_000_000 * UNIT);
        vm.prank(targetMover);
        ch.openPosition(TARGET, true, 250_000e18, 0, block.timestamp);
        vm.prank(siblingMover);
        ch.openPosition(SIBLING, true, 147_000e18, 0, block.timestamp);

        uint256 start = block.timestamp;
        for (uint256 hour = 1; hour <= 24; hour++) {
            vm.warp(start + hour * 1 hours);
            ch.settleFunding(TARGET, alice);
        }

        // Counterparty closes restore both marks near Alice's entry without changing her position.
        vm.prank(targetMover);
        ch.addMargin(TARGET, 100_000e18);
        vm.prank(targetMover);
        ch.closePosition(TARGET, 250_000e18, 0, block.timestamp);
        vm.prank(siblingMover);
        ch.addMargin(SIBLING, 100_000e18);
        vm.prank(siblingMover);
        ch.closePosition(SIBLING, 147_000e18, 0, block.timestamp);

        IClearingHouse.PositionView memory target = ch.getPosition(alice, TARGET);
        IClearingHouse.PositionView memory sibling = ch.getPosition(alice, SIBLING);
        uint256 balance = vault.balanceOf(alice, address(usdc));
        uint256 reserved = target.margin + sibling.margin;
        uint256 siblingMM = (9_900 * siblingOracle.getPrice() * 500 + 9_999) / 10_000;
        int256 siblingPnL = (int256(siblingOracle.getPrice()) - int256(sibling.entryPriceX18)) * int256(9_900);
        emit log_named_decimal_uint("natural balance", balance, 6);
        emit log_named_decimal_uint("natural target margin", target.margin, 18);
        emit log_named_decimal_uint("natural sibling margin", sibling.margin, 18);
        emit log_named_decimal_uint("natural reserve", reserved, 18);
        emit log_named_decimal_uint("natural sibling maintenance", siblingMM, 18);
        emit log_named_decimal_int("natural sibling PnL", siblingPnL, 18);
        emit log_named_decimal_uint("natural sibling surplus pre-haircut", uint256(int256(sibling.margin) + siblingPnL - int256(siblingMM)), 18);
        assertGe(balance * 1e12, reserved, "ordinary operations keep par backing");

        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = 100;
        vault.setCollateralParams(address(usdc), cfg);
        uint256 reserveAfterHalf = sibling.margin + target.margin / 2;
        uint256 liveValue = vault.getTokenValueX18(address(usdc), balance);
        uint256 cappedValue = liveValue < reserveAfterHalf ? liveValue : reserveAfterHalf;
        uint256 truncatedValue = vault.getTokenValueX18(address(usdc), reserveAfterHalf / 1e12);
        int256 trueSiblingEquity = int256(sibling.margin * cappedValue / reserveAfterHalf) + siblingPnL;
        int256 falseSiblingEquity = int256(sibling.margin * truncatedValue / reserveAfterHalf) + siblingPnL;
        emit log_named_decimal_int("live sibling equity after release", trueSiblingEquity, 18);
        emit log_named_decimal_int("truncated sibling equity", falseSiblingEquity, 18);
        assertGt(trueSiblingEquity, int256(siblingMM));
        assertLe(falseSiblingEquity, int256(siblingMM));
        assertTrue(ch.isLiquidatable(alice, TARGET));
        // The sibling is backed above maintenance on the live balance, so its surplus pays the
        // penalty and the half liquidation goes through.
        vm.prank(keeper);
        ch.liquidate(alice, TARGET, 250e18, 0);
        assertEq(ch.getPosition(alice, TARGET).size, int256(250e18));
        uint256 siblingAfter = ch.getPosition(alice, SIBLING).margin;
        assertLt(siblingAfter, sibling.margin);
        emit log_named_decimal_uint("after target margin", ch.getPosition(alice, TARGET).margin, 18);
        emit log_named_decimal_uint("after sibling margin", siblingAfter, 18);
    }

}
