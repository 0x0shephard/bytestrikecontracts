// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Finding 5, round 15. Alice holds a 500-base long on TARGET and a 9,900-base long on SIBLING
/// with one dollar of free collateral. The TARGET index falls 9% and a counterparty takes the mark
/// there, so the long is liquidatable while the sibling keeps a large surplus. A keeper liquidates
/// half of the long. The released slice margin net of the slice loss does not cover the penalty, so
/// ClearingHouseViews.chargeLiquidationPenalty draws the rest from the sibling. The draw is sized by
/// the value the drawn units release (haircut, capped at par), so it covers the gap with a haircut,
/// with the quote token above or below par, and when the balance is worth less than the reserved
/// margin; the margin of the size that stays open is not cut and the partial liquidation goes through
contract AuditFixesPart2Round15_5Test is Test {
    uint256 constant UNIT = 1e6;
    bytes32 constant TARGET = keccak256("target");
    bytes32 constant SIBLING = keccak256("sibling");
    // free collateral value alice keeps above her reserved margin, in 1e18 quote value
    uint256 constant FREE_LEFT = 1e18;
    uint128 constant TARGET_SIZE = 500e18;
    uint128 constant HALF = 250e18;

    address alice = address(0xA11CE);
    address keeper = address(0xBEEF);
    address mover = address(0xA0);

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

    function _sqrt(uint256 a) internal pure returns (uint256 r) {
        if (a == 0) return 0;
        r = a;
        uint256 k = a / 2 + 1;
        while (k < r) {
            r = k;
            k = (a / k + k) / 2;
        }
    }

    function _freeValue() internal view returns (int256) {
        uint256 value = vault.getTokenValueX18(address(usdc), vault.balanceOf(alice, address(usdc)));
        uint256 par = vault.balanceOf(alice, address(usdc)) * 1e12
            * (10_000 - vault.getConfig(address(usdc)).haircutBps) / 10_000;
        if (value > par) value = par;
        return int256(value) - int256(ch._totalReservedMargin(alice));
    }

    /// @dev Value of the protocol's owed units on `marketId`, valued as _freeValue values the balance
    ///      (the owed share is held in token units).
    function _owedValue(bytes32 marketId) internal view returns (uint256 value) {
        uint256 units = ch.liquidationPenaltyOwedUnits(alice, marketId);
        value = vault.getTokenValueX18(address(usdc), units);
        uint256 par = units * 1e12 * (10_000 - vault.getConfig(address(usdc)).haircutBps) / 10_000;
        if (value > par) value = par;
    }

    // Alice's two longs, the collateral haircut, a withdrawal down to FREE_LEFT of free value, then the
    // TARGET index drop with the mark taken to it by a counterparty
    function _build(uint16 haircutBps) internal {
        _fund(alice, 5_000 * UNIT);
        vm.startPrank(alice);
        ch.openPosition(TARGET, true, TARGET_SIZE, 0, block.timestamp);
        ch.openPosition(SIBLING, true, 9_900e18, 0, block.timestamp);
        vm.stopPrank();

        if (haircutBps != 0) {
            ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
            cfg.haircutBps = haircutBps;
            vault.setCollateralParams(address(usdc), cfg);
        }

        // alice keeps just enough tokens for her reserved margin plus FREE_LEFT of value
        uint256 reserved = ch._totalReservedMargin(alice);
        uint256 denom = 1e12 * (10_000 - uint256(haircutBps));
        uint256 keep = ((reserved + FREE_LEFT) * 10_000 + denom - 1) / denom;
        uint256 balance = vault.balanceOf(alice, address(usdc));
        vm.prank(alice);
        ch.withdraw(address(usdc), balance - keep);

        // the TARGET index falls 9% below alice's entry and a counterparty's sale takes the mark there
        targetOracle.setPrice(ch.getPosition(alice, TARGET).entryPriceX18 * 91 / 100);
        _fund(mover, 1_000_000 * UNIT);
        (uint256 x, uint256 y) = targetVamm.getReserves();
        uint256 xTarget = _sqrt((x * y / targetOracle.getPrice()) * 1e18);
        vm.prank(mover);
        ch.openPosition(TARGET, false, uint128(xTarget - x), 0, block.timestamp);

        // fully backed with about FREE_LEFT free, the long liquidatable and the sibling healthy
        int256 free = _freeValue();
        assertGe(free, 0, "balance below the reserved margin");
        assertLe(free, int256(FREE_LEFT + 2e18), "free collateral larger than intended");
        assertApproxEqRel(targetVamm.getMarkPrice(), targetOracle.getPrice(), 0.001e18, "mark not at the index");
        assertTrue(ch.isLiquidatable(alice, TARGET), "target long not liquidatable");
        assertFalse(ch.isLiquidatable(alice, SIBLING), "sibling liquidatable");
    }

    // liquidates half of the target long and checks that the sibling paid for the penalty gap: the
    // size that stays open keeps its whole margin share and the sibling stays healthy
    function _liquidateHalf() internal {
        uint256 targetMargin = ch.getPosition(alice, TARGET).margin;
        uint256 siblingMargin = ch.getPosition(alice, SIBLING).margin;
        assertTrue(ch.isLiquidatable(alice, TARGET), "target long not liquidatable");
        assertFalse(ch.isLiquidatable(alice, SIBLING), "sibling liquidatable");

        vm.prank(keeper);
        ch.liquidate(alice, TARGET, HALF, 0);

        assertEq(ch.getPosition(alice, TARGET).size, int256(uint256(TARGET_SIZE - HALF)), "not half liquidated");
        assertLt(ch.getPosition(alice, SIBLING).margin, siblingMargin, "sibling surplus not drawn");
        assertEq(ch.getPosition(alice, TARGET).margin, targetMargin - targetMargin / 2, "remainder's margin cut");
        assertFalse(ch.isLiquidatable(alice, SIBLING), "sibling left liquidatable");
        assertGe(_freeValue(), 0, "balance below the reserved margin");
    }

    function test_PartialLiquidationDrawsSiblingSurplusAtPar() public {
        _build(0);
        _liquidateHalf();
    }

    function test_PartialLiquidationDrawsSiblingSurplusUnderHaircut() public {
        // the deployment scripts' 1% haircut: a drawn unit releases 1% less value than its price
        _build(100);
        _liquidateHalf();
    }

    function test_PartialLiquidationDrawsSiblingSurplusWithQuoteAbovePar() public {
        _build(0);
        // the quote token prints a little above par: a drawn unit backs margin only at par
        quoteOracle.setSymbolPrice("USDC", 1.001e18);
        _liquidateHalf();
    }

    function test_PartialLiquidationDrawsSiblingSurplusWithQuoteBelowPar() public {
        _build(0);
        // the balance is worth 0.995 per token, less than the reserved margin, and the sibling's
        // surplus also covers that gap (margin is valued at par less the haircut, whatever the quote
        // price, so the value is set as the equivalent haircut)
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = 50;
        vault.setCollateralParams(address(usdc), cfg);
        assertLt(_freeValue(), 0, "balance still covers the reserved margin");
        _liquidateHalf();
    }

    function test_PartialLiquidationDrawsSiblingSurplusWhenHaircutLeavesMarginUnbacked() public {
        _build(0);
        // the haircut is raised after alice withdrew down to her reserved margin
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = 100;
        vault.setCollateralParams(address(usdc), cfg);
        assertLt(_freeValue(), 0, "balance still covers the reserved margin");
        _liquidateHalf();
    }

    function test_SecondPartialLiquidationKeepsTheOwedShareFree() public {
        _build(100);
        // a first call for a fifth of the long leaves the protocol's penalty share owed in free collateral
        vm.prank(keeper);
        ch.liquidate(alice, TARGET, 100e18, 0);
        uint256 owed = _owedValue(TARGET);
        assertGt(owed, 0, "no share owed");
        assertGe(_freeValue(), int256(owed), "owed share not free");
        assertTrue(ch.isLiquidatable(alice, TARGET), "first call cured the long");

        // the second call draws for its own penalty on top of the owed share
        uint256 targetMargin = ch.getPosition(alice, TARGET).margin;
        vm.prank(keeper);
        ch.liquidate(alice, TARGET, 200e18, 0);
        assertEq(ch.getPosition(alice, TARGET).size, int256(uint256(200e18)), "second call not filled");
        assertEq(ch.getPosition(alice, TARGET).margin, targetMargin - targetMargin / 2, "remainder's margin cut");
        assertGe(_freeValue(), int256(_owedValue(TARGET)), "owed shares not free");
    }

    // Auditor follow-up: at 0.98 per token (set as a 2% haircut, margin being valued at par less the
    // haircut) the balance is worth less than the reserved margin, so a draw
    // sized to the penalty alone would first fill that gap and leave the penalty on the remainder.
    // The gap is part of the amount requested, so every partial size goes through.
    function test_PartialSizesGoThroughWhenQuoteBelowParLeavesMarginUnbacked() public {
        _build(0);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = 200;
        vault.setCollateralParams(address(usdc), cfg);
        int256 gap = -_freeValue();
        assertGt(gap, 30e18, "balance still covers the reserved margin");
        assertTrue(ch.isLiquidatable(alice, TARGET), "target long not liquidatable");
        assertFalse(ch.isLiquidatable(alice, SIBLING), "sibling liquidatable");

        uint256 targetMargin = ch.getPosition(alice, TARGET).margin;
        uint256 siblingMargin = ch.getPosition(alice, SIBLING).margin;
        uint256 snap = vm.snapshotState();
        for (uint256 pct = 5; pct <= 75; pct += 5) {
            uint128 size = uint128(uint256(TARGET_SIZE) * pct / 100);
            vm.prank(keeper);
            ch.liquidate(alice, TARGET, size, 0);
            assertEq(ch.getPosition(alice, TARGET).size, int256(uint256(TARGET_SIZE - size)), "size not liquidated");
            assertEq(
                ch.getPosition(alice, TARGET).margin,
                targetMargin - targetMargin * size / TARGET_SIZE,
                "remainder's margin cut"
            );
            // the sibling paid for the gap and for the penalty, and no more than both
            uint256 drawn = siblingMargin - ch.getPosition(alice, SIBLING).margin;
            assertGt(drawn, uint256(gap), "gap not drawn from the sibling");
            assertFalse(ch.isLiquidatable(alice, SIBLING), "sibling left liquidatable");
            assertGe(_freeValue(), 0, "balance below the reserved margin");
            vm.revertToState(snap);
        }
    }

    // At par the draw is the penalty less the free collateral, and nothing on top of it
    function test_DrawAtParIsNoMoreThanThePenaltyGap() public {
        _build(0);
        uint256 siblingMargin = ch.getPosition(alice, SIBLING).margin;
        uint256 targetMargin = ch.getPosition(alice, TARGET).margin;
        uint256 free = uint256(_freeValue());
        uint256 notional = uint256(HALF) * targetVamm.getMarkPrice() / 1e18;
        vm.prank(keeper);
        ch.liquidate(alice, TARGET, HALF, 0);
        uint256 drawn = siblingMargin - ch.getPosition(alice, SIBLING).margin;
        assertEq(ch.getPosition(alice, TARGET).margin, targetMargin - targetMargin / 2, "remainder's margin cut");
        // the penalty is at most 2.5% of the liquidated notional here; the draw stays under it
        assertGt(drawn, 0, "nothing drawn");
        assertLt(drawn + free, notional * 250 / 10_000 + 2e18, "drew more than the penalty gap");
        // and the free collateral is used up to the owed share, not left beside the draw
        assertLe(
            uint256(_freeValue()), _owedValue(TARGET) + 1e18, "draw left free collateral"
        );
    }
}
