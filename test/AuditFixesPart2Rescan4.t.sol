// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {BaseTest} from "test/BaseTest.sol";
import {MockOracle} from "test/mocks/MockOracle.sol";
import {MockERC20} from "script/MockERC20.sol";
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
import {IFeeRouter} from "src/Interfaces/IFeeRouter.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice Finding 4: a top-up settles same-quote siblings before it may close the penalty episode;
///         the liquidation cap is defined for every admitted risk setting and allows for swap rounding.
contract AuditFixesPart2Rescan4Test is BaseTest {
    uint256 constant U = 1e6;
    bytes32 constant B_PERP = keccak256("B-PERP");
    MockOracle oracleB;
    vAMM vammB;
    address restorer;
    address carol;

    function _setUpSixDecimal() internal {
        admin = makeAddr("admin");
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        liquidator = makeAddr("liquidator");
        vm.startPrank(admin);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        oracle = new MockOracle(INITIAL_ETH_PRICE, 18);
        oracle.setSymbol("ETH");
        oracle.setSymbolPrice("USDC", 1e18);
        vault = new CollateralVault();
        vault.setOracle(address(oracle));
        marketRegistry = new MarketRegistry();
        ClearingHouseLogic logic = new ClearingHouseLogic();
        clearingHouse = ClearingHouse(address(new ERC1967Proxy(address(new ClearingHouse(address(logic), address(new ClearingHouseFunding()))), abi.encodeCall(ClearingHouse.initialize, (address(vault), address(marketRegistry), admin)))));
        vAMM vimpl = new vAMM();
        vamm = vAMM(address(new ERC1967Proxy(address(vimpl), abi.encodeCall(vAMM.initialize, (address(clearingHouse), address(oracle), INITIAL_ETH_PRICE, INITIAL_BASE_RESERVE, LIQUIDITY_INDEX, VAMM_FEE_BPS, FUNDING_MAX_BPS_PER_HOUR, FUNDING_K)))));
        insuranceFund = new InsuranceFund(address(usdc), address(clearingHouse));
        feeRouter = new FeeRouter(address(usdc), address(insuranceFund), treasury, address(clearingHouse), FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS);
        insuranceFund.setFeeRouter(address(feeRouter), true);
        insuranceFund.setAuthorized(address(clearingHouse), true);
        vault.setClearinghouse(address(clearingHouse));
        vamm.setRegistry(address(marketRegistry));
        marketRegistry.setClearingHouse(address(clearingHouse));
        vault.registerCollateral(ICollateralVault.CollateralConfig(address(usdc), U, 100, uint16(LIQUIDATION_PENALTY_BPS), type(uint256).max, type(uint256).max, true, false, false, "USDC"));
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), admin);
        marketRegistry.addMarket(IMarketRegistry.AddMarketConfig(ETH_PERP, address(vamm), address(oracle), address(weth), address(usdc), U, TRADE_FEE_BPS, address(feeRouter), address(insuranceFund)));
        clearingHouse.setRiskParams(ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, 1_000e18, 0, 0);
        clearingHouse.setWhitelistedLiquidator(liquidator, true);
        usdc.mint(admin, 100_000 * U);
        usdc.approve(address(insuranceFund), 100_000 * U);
        insuranceFund.donate(100_000 * U);
        vm.stopPrank();
    }

    function setUp() public override {
        _setUpSixDecimal();
        restorer = makeAddr("restorer");
        carol = makeAddr("carol");
        vm.startPrank(admin);
        oracleB = new MockOracle(2_000e18, 18);
        vAMM impl = new vAMM();
        bytes memory init = abi.encodeCall(vAMM.initialize, (address(clearingHouse), address(oracleB), 2_000e18, INITIAL_BASE_RESERVE, LIQUIDITY_INDEX, 0, 100, 1e18));
        vammB = vAMM(address(new ERC1967Proxy(address(impl), init)));
        vammB.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(IMarketRegistry.AddMarketConfig(B_PERP, address(vammB), address(oracleB), address(weth), address(usdc), U, TRADE_FEE_BPS, address(feeRouter), address(insuranceFund)));
        clearingHouse.setRiskParams(B_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 0);
        clearingHouse.setRiskParams(ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, 1_000e18, 0, 0);
        vm.stopPrank();
        fundAndDeposit(restorer, 300_000 * U);
        fundAndDeposit(bob, 200_000 * U);
        fundAndDeposit(carol, 20_000 * U);
        fundAndDeposit(alice, 16_000 * U);
        vm.startPrank(alice);
        clearingHouse.openPosition(B_PERP, false, 10e18, 0, block.timestamp);
        clearingHouse.openPosition(ETH_PERP, true, 50e18, 0, block.timestamp);
        vm.stopPrank();
        vm.prank(carol);
        clearingHouse.openPosition(B_PERP, true, 5e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(B_PERP, false, 40e18, 0, block.timestamp);
        IClearingHouse.PositionView memory b0 = clearingHouse.getPosition(alice, B_PERP);
        uint256 bIndex0 = (b0.margin + b0.entryPriceX18 * 10) * 10_000 / 10_250 / 10;
        oracleB.setPrice(bIndex0);
        uint256 free = freeValue();
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), (free - 147_500_000_000_000_000_000) * 100 / 99 / 1e12);
        setOraclePrice(1_920e18);
        (uint256 x, uint256 y) = getReserves();
        uint256 xTarget = _sqrtBase((x * y / oracle.getPrice()) * 1e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, uint128(xTarget - x), 0, block.timestamp);
    }

    function freeValue() public view returns (uint256) {
        return vault.getTokenValueX18(address(usdc), vault.balanceOf(alice, address(usdc))) - clearingHouse._totalReservedMargin(alice);
    }

    function _routed(Vm.Log[] memory logs) internal view returns (uint256 amount) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(feeRouter) && logs[i].topics[0] == IFeeRouter.LiquidationPenaltyRouted.selector) {
                (uint256 got,,) = abi.decode(logs[i].data, (uint256, uint256, uint256));
                amount += got;
            }
        }
    }

    function test_DepositMarginSettlesSiblingFundingBeforeClosingEpisode() public {
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP));
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 50e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        IClearingHouse.PositionView memory a = clearingHouse.getPosition(alice, ETH_PERP);
        IClearingHouse.PositionView memory b = clearingHouse.getPosition(alice, B_PERP);
        emit log_named_uint("owed", clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP));
        emit log_named_uint("A margin", a.margin);
        emit log_named_uint("B margin", b.margin);
        emit log_named_uint("free", freeValue());
        emit log_named_uint("balance", vault.balanceOf(alice, address(usdc)));
        emit log_named_uint("B entry", b.entryPriceX18);
        emit log_named_uint("B mark", vammB.getMarkPrice());
        emit log_named_int("A size", a.size);
        emit log_named_uint("bad debt", clearingHouse.totalBadDebt());
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP));
        (uint256 x, uint256 y) = getReserves();
        uint256 xTarget = _sqrtBase((x * y / oracle.getPrice()) * 1e18);
        IMarketRegistry.Market memory m = marketRegistry.getMarket(ETH_PERP);
        _setMarketFee(ETH_PERP, m, 0);
        vm.prank(restorer);
        clearingHouse.openPosition(ETH_PERP, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0, block.timestamp);
        _setMarketFee(ETH_PERP, m, m.feeBps);
        uint256 beforePay = vammB.currentCumulativeShortPayPerUnitX18();
        uint256 beforeRecv = vammB.currentCumulativeShortReceivePerUnitX18();
        vm.warp(vm.getBlockTimestamp() + 3 hours);
        clearingHouse.settleFunding(B_PERP, bob);
        uint256 pay = (vammB.currentCumulativeShortPayPerUnitX18() - beforePay) * 10;
        uint256 recv = (vammB.currentCumulativeShortReceivePerUnitX18() - beforeRecv) * 10;
        emit log_named_uint("pending B", pay - recv);
        uint256 pending = pay - recv;
        uint256 indexB = (b.margin + b.entryPriceX18 * 10 - pending) * 10_000 / 10_250 / 10;
        oracleB.setPrice(indexB);
        emit log_named_uint("B index", indexB);
        emit log_named_uint("B margin ratio", clearingHouse.getMarginRatio(alice, B_PERP));
        emit log_named_uint("B liquidatable", clearingHouse.isLiquidatable(alice, B_PERP) ? 1 : 0);
        emit log_named_uint("A margin ratio", clearingHouse.getMarginRatio(alice, ETH_PERP));
        fundUser(alice, 2_000 * U);
        vm.prank(alice);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(alice);
        clearingHouse.depositMargin(ETH_PERP, 1);
        a = clearingHouse.getPosition(alice, ETH_PERP);
        emit log_named_uint("A margin after target settle", a.margin);
        emit log_named_uint("A owed after target settle", clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP));
        oracle.setSymbolPrice("USDC", 999_700_000_000_000_000);
        emit log_named_uint("free after price", vault.getTokenValueX18(address(usdc), vault.balanceOf(alice, address(usdc))) - clearingHouse._totalReservedMargin(alice));
        uint256 absSize = uint256(a.size);
        uint256 mm = (absSize * oracle.getPrice() / 1e18 * MMR_BPS + 9_999) / 10_000;
        int256 pnl = int256(absSize) * (int256(oracle.getPrice()) - int256(a.entryPriceX18)) / 1e18;
        uint256 deficit = uint256(int256(mm) - int256(a.margin) - pnl);
        uint256 topupX18 = (deficit + 1) * 1e18 / 989_703_000_000_000_000 + 2;
        uint256 topup = (topupX18 + 1e12 - 1) / 1e12;
        emit log_named_uint("topup", topup);
        uint256 badBefore = clearingHouse.totalBadDebt();
        // The owed share is held in token units only, and the episode end collects exactly those
        // units, whatever the quote price has done since the booking.
        uint256 penaltyUnits = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        // No settleFunding(B) first: the top-up itself settles the sibling before the episode closes,
        // so the whole owed share is collected against the updated backing.
        vm.recordLogs();
        vm.prank(alice);
        clearingHouse.depositMargin(ETH_PERP, topup);
        assertEq(clearingHouse.totalBadDebt() - badBefore, 0, "penalty written off");
        assertEq(_routed(vm.getRecordedLogs()), penaltyUnits, "owed share not fully routed");
        assertEq(
            clearingHouse.getPosition(alice, B_PERP).lastFundingPayIndex,
            vammB.currentCumulativeShortPayPerUnitX18(),
            "sibling funding not settled"
        );
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0);
    }
    function test_SetRiskParams_RejectsFullAllowance() public {
        vm.startPrank(admin);
        // An mmr at or above 100% + penalty needs an imr above 100%, which is refused
        vm.expectRevert(ClearingHouse.RiskParamsOutOfRange.selector);
        clearingHouse.setRiskParams(ETH_PERP, 10_200, 10_100, 100, PENALTY_CAP, 0, 0);
        vm.expectRevert(ClearingHouse.RiskParamsOutOfRange.selector);
        clearingHouse.setRiskParams(ETH_PERP, 20_300, 20_200, 100, PENALTY_CAP, 0, 0);
        vm.stopPrank();
    }
}

/// @notice Finding 4: a capped liquidation's executed quote meets the fill bound after the vAMM's
///         rounding, and a long's scaled minimum rounds up.
contract AuditFixesPart2Rescan4CapTest is Test {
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

    function _setUpLiquidatableLong() internal returns (uint256 floorPx) {
        address mover = address(0xB0B);
        _fund(alice, 200_000 * UNIT);
        _fund(mover, 2_000_000 * UNIT);
        vm.prank(alice);
        ch.openPosition(TARGET, true, 400_000e18, 0, block.timestamp);
        // A counterparty takes the mark back below Alice's entry; the index then falls 7%.
        vm.prank(mover);
        ch.openPosition(TARGET, false, 797_000e18, 0, block.timestamp);
        targetOracle.setPrice(1.86e18);
        assertTrue(ch.isLiquidatable(alice, TARGET));
        // Fill bound: index * (1 - (mmr - penalty)), rounded up.
        uint256 index = targetOracle.getPrice();
        floorPx = (index * (10_000 - 300) + 9_999) / 10_000;
    }

    function test_CappedLongLiquidation_ExecutedQuoteMeetsBound() public {
        uint256 floorPx = _setUpLiquidatableLong();
        (uint256 x0, uint256 y0) = targetVamm.getReserves();
        vm.prank(keeper);
        ch.liquidate(alice, TARGET, 400_000e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        (uint256 x1, uint256 y1) = targetVamm.getReserves();
        uint256 dx = x1 - x0;
        uint256 quoteOut = y0 - y1;
        assertLt(dx, 400_000e18, "fill was not capped");
        assertGt(dx, 0);
        // Strict minimum for the filled size at the bound price, rounded up.
        assertGe(quoteOut, (floorPx * dx + 1e18 - 1) / 1e18, "executed quote below the bound");
        assertGe(quoteOut * 1e18 / dx, floorPx, "average fill below the bound");
    }

    function test_CappedLongLiquidation_ScaledMinimumRoundsUp() public {
        _setUpLiquidatableLong();
        uint256 snap = vm.snapshotState();
        (uint256 x0, uint256 y0) = targetVamm.getReserves();
        vm.prank(keeper);
        ch.liquidate(alice, TARGET, 400_000e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        (uint256 x1, uint256 y1) = targetVamm.getReserves();
        uint256 cap = x1 - x0;
        uint256 quoteOut = y0 - y1;
        vm.revertToState(snap);

        // A minimum for the requested size whose exact share for the capped fill is a fraction of a
        // wei above the executed quote: scaled down it would pass, scaled up it must not.
        uint256 requested = 400_000e18;
        uint256 exact = quoteOut * requested / cap;
        vm.prank(keeper);
        vm.expectRevert(bytes("slippage"));
        ch.liquidate(alice, TARGET, uint128(requested), exact + 1);
        vm.roll(vm.getBlockNumber() + 1);

        // A minimum whose share is at most the executed quote still passes.
        vm.prank(keeper);
        ch.liquidate(alice, TARGET, uint128(requested), exact);
        vm.roll(vm.getBlockNumber() + 1);
    }
}
