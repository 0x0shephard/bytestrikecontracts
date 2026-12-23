// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {Vm} from "forge-std/Vm.sol";
import {IFeeRouter} from "../src/Interfaces/IFeeRouter.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

// Finding 1, round 32.
// (1) A same-quote sibling whose index cannot be read needs the whole balance: no keeper share is
//     paid from collateral its loss may need, and an open position keeps its owed protocol share.
// (2) The keeper's cap reserves the open remainder's loss at the liquidation fill bound, so a
//     liquidation split by the fill cap never sends part of the keeper's share to the waterfall.
// (3) A socialized cut of a fee router's vault balance is charged pro rata to the trade-fee and
//     penalty ledgers present when it happened, never to a fee booked after it.
// (4) Liquidation gas measured cold (vm.cool) after elapsed funding.

contract Round32Finding1Base is BaseTest {
    bytes32 internal constant MARKET_B = keccak256("ETH-B-PERP");
    MockOracle internal oracleB;
    vAMM internal vammB;
    address internal arb;

    function setUp() public virtual override {
        super.setUp();
        arb = makeAddr("arb");
        fundAndDeposit(arb, 10_000_000e18);
    }

    function _addMarketB() internal {
        vm.startPrank(admin);
        oracleB = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init = abi.encodeCall(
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
        vammB = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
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
            MARKET_B, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
    }

    function _moveMarkTo(vAMM amm, bytes32 marketId, uint256 target) internal {
        (uint256 x, uint256 y) = amm.getReserves();
        uint256 xTarget = _sqrtBase((x * y / target) * 1e18);
        if (xTarget == x) return;
        vm.prank(arb);
        clearingHouse.openPosition(marketId, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0, block.timestamp);
    }

    function _shortfallTotal() internal view returns (uint256) {
        (uint256 a, uint256 b, uint256 c, uint256 d, uint256 e) = clearingHouse.shortfallStats(address(usdc));
        return a + b + c + d + e;
    }

    function _routerHeld() internal view returns (uint256) {
        return vault.balanceOf(address(feeRouter), address(usdc)) + usdc.balanceOf(address(feeRouter))
            + usdc.balanceOf(address(insuranceFund)) + usdc.balanceOf(treasury);
    }
}

contract Round32Finding1SiblingOutageTest is Round32Finding1Base {
    bytes4 internal constant PRICE_STALE = bytes4(keccak256("CuOracleAdapter_PriceStale()"));

    function setUp() public override {
        super.setUp();
        _addMarketB();
    }

    /// @dev Alice holds a long on ETH_PERP (A) and a deeply underwater long on MARKET_B (B), and A
    ///      becomes liquidatable.
    function _setup() internal {
        _setup(true);
    }

    function _setup(bool siblingDown) internal {
        fundAndDeposit(alice, 10_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 20e18, 0, block.timestamp);
        vm.stopPrank();
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
        _moveMarkTo(vammB, MARKET_B, INITIAL_ETH_PRICE);

        // B's index falls far enough that its loss needs most of the balance
        if (siblingDown) {
            oracleB.setPrice(1_700e18);
            _moveMarkTo(vammB, MARKET_B, 1_700e18);
        }
        // A's index falls until A is liquidatable
        uint256 p = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            p -= 10e18;
            setOraclePrice(p);
        }
        _moveMarkTo(vamm, ETH_PERP, p);
    }

    function test_UnreadableSiblingIndexPaysNoKeeperShare() public {
        _setup();
        uint256 keeperBefore = vault.balanceOf(liquidator, address(usdc));
        uint256 protocolBefore = _routerHeld();

        // B's index goes stale; A can still be liquidated
        vm.mockCallRevert(address(oracleB), abi.encodeWithSignature("getPrice()"), abi.encodeWithSelector(PRICE_STALE));
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A not closed");

        // B's loss cannot be measured, so neither share is paid out of the balance it may need
        assertEq(vault.balanceOf(liquidator, address(usdc)), keeperBefore, "keeper paid during sibling outage");
        assertEq(_routerHeld(), protocolBefore, "protocol share paid during sibling outage");
    }

    function test_ReadableHealthySiblingStillPaysKeeper() public {
        _setup(false);
        uint256 keeperBefore = vault.balanceOf(liquidator, address(usdc));
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertGt(vault.balanceOf(liquidator, address(usdc)), keeperBefore, "keeper unpaid");
    }

    /// @dev A partial liquidation of A while B is unreadable keeps A's owed protocol share instead of
    ///      forgiving it; it is collected once B's index is back.
    function test_UnreadableSiblingKeepsOwedShareOfOpenPosition() public {
        _setup();
        vm.mockCallRevert(address(oracleB), abi.encodeWithSignature("getPrice()"), abi.encodeWithSelector(PRICE_STALE));
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 5e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(owed, 0, "no owed share");
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "A cured by the liquidation");

        // a top-up cures A, which ends its episode while B's index is still unreadable
        uint256 protocolBefore = _routerHeld();
        fundAndDeposit(alice, 5_000e18);
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, 5_000e18);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "A still liquidatable");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "owed share dropped");
        assertEq(_routerHeld(), protocolBefore, "owed share collected during sibling outage");

        // once B's index is back the share is collected
        vm.clearMockedCalls();
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "owed share not collected");
        assertGt(_routerHeld(), protocolBefore, "owed share not routed");
    }

    function _staleB() internal {
        vm.mockCallRevert(address(oracleB), abi.encodeWithSignature("getPrice()"), abi.encodeWithSelector(PRICE_STALE));
    }

    /// @dev A partly liquidated A cured by a top-up during B's outage, still owing its share.
    function _curedAOwingShare() internal returns (uint256 owed) {
        _setup();
        _staleB();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 5e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(owed, 0, "no owed share");
        fundAndDeposit(alice, 5_000e18);
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, 5_000e18);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "A still liquidatable");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "owed share dropped");
    }

    /// @dev The full close of a healthy position still owing a share, beside a sibling whose index is
    ///      unreadable, reverts (PenaltyShareNotCovered): nothing can be collected past the sibling's
    ///      unmeasurable loss, and a close beside an open sibling never forgives. Nothing is routed,
    ///      kept elsewhere or moved onto the sibling; once the sibling's index is back the close pays
    ///      the share in full to A's own router.
    function test_FullCloseDuringSiblingOutageRevertsAndPaysAfter() public {
        uint256 owed = _curedAOwingShare();
        uint256 owedB = clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B);

        // arbitrage brings A's mark back to its index (the arbitrageur also holds a B position, so
        // its trade runs while B's feed answers), then B's feed goes stale again
        vm.clearMockedCalls();
        _moveMarkTo(vamm, ETH_PERP, oracle.getPrice());
        _staleB();
        uint128 size = uint128(uint256(clearingHouse.getPosition(alice, ETH_PERP).size));
        uint256 protocolBefore = _routerHeld();
        vm.prank(alice);
        vm.expectRevert(bytes4(keccak256("PenaltyShareNotCovered()")));
        clearingHouse.closePosition(ETH_PERP, size, 0, block.timestamp);
        assertEq(_routerHeld(), protocolBefore, "share collected during the outage");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "share dropped");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), owedB, "share moved to B");

        // B's index is back (and B healthy again): the close pays the share in full
        vm.clearMockedCalls();
        oracleB.setPrice(INITIAL_ETH_PRICE);
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, size, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A not closed");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "share kept with A");
        assertGe(_routerHeld() - protocolBefore, owed, "share not paid in full");
    }

    /// @dev A position still owing its protocol share cannot be closed while the quote price is
    ///      unreadable: the close values the balance at the quote price, so it reverts, and a share is
    ///      never forgiven for want of a quote price.
    function test_FullCloseRevertsOnlyForQuoteOutage() public {
        _curedAOwingShare();
        vm.clearMockedCalls();
        // the quote price is unreadable for the whole close
        vm.mockCallRevert(address(oracle), abi.encodeWithSignature("getPrice(string)", "USDC"), "");
        uint128 size = uint128(uint256(clearingHouse.getPosition(alice, ETH_PERP).size));
        vm.prank(alice);
        vm.expectRevert();
        clearingHouse.closePosition(ETH_PERP, size, 0, block.timestamp);
    }
}

contract Round32Finding1CappedSplitTest is Round32Finding1Base {
    uint128 internal constant SIZE = 20e18;

    function _open() internal returns (uint256 p) {
        fundAndDeposit(alice, 3_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, block.timestamp);
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
        p = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            p -= 5e18;
            setOraclePrice(p);
        }
    }

    function _setIndex(uint256 p) internal {
        setOraclePrice(p);
        _moveMarkTo(vamm, ETH_PERP, p);
    }

    /// @dev The open remainder's loss at the liquidation fill bound (index * (1 - d) for a long).
    function _remainderBoundLoss(uint256 p) internal view returns (uint256) {
        IClearingHouse.PositionView memory pos = clearingHouse.getPosition(alice, ETH_PERP);
        uint256 bound = p * (10_000 - (MMR_BPS - LIQUIDATION_PENALTY_BPS)) / 10_000;
        if (bound >= pos.entryPriceX18) return 0;
        return (pos.entryPriceX18 - bound) * uint256(pos.size) / 1e18;
    }

    /// @dev Dry runs the first (capped) call at index `p`: true when the balance it leaves before the
    ///      keeper is paid lies between the remainder's loss at the index plus the full keeper share
    ///      and its loss at the fill bound plus that share, the window where a keeper capped only by
    ///      the loss at the index is paid from collateral the remainder's later fill needs.
    function _inWindow(uint256 p) internal returns (bool ok, uint256 fullKeeper) {
        uint256 snap = vm.snapshotState();
        _setIndex(p);
        uint256 keeper0 = vault.balanceOf(liquidator, address(usdc));
        vm.prank(liquidator);
        try clearingHouse.liquidate(alice, ETH_PERP, SIZE, 0) {
            int256 left = clearingHouse.getPosition(alice, ETH_PERP).size;
            if (left > 0) {
                uint256 b1 = vault.balanceOf(alice, address(usdc)) + vault.balanceOf(liquidator, address(usdc)) - keeper0;
                uint256 entry = clearingHouse.getPosition(alice, ETH_PERP).entryPriceX18;
                uint256 needIndex = entry > p ? (entry - p) * uint256(left) / 1e18 : 0;
                uint256 needBound = _remainderBoundLoss(p);
                uint256 penalty = ((uint256(SIZE) - uint256(left)) * p / 1e18) * LIQUIDATION_PENALTY_BPS / 10_000;
                fullKeeper = penalty - penalty / 2;
                ok = b1 >= needIndex + fullKeeper + 1e18 && b1 + 1e18 < needBound + fullKeeper;
            }
        } catch {}
        vm.revertToState(snap);
    }

    function test_CappedSplitNeverSendsKeeperShareToWaterfall() public {
        uint256 p = _open();
        bool ok;
        uint256 fullKeeper;
        for (uint256 i; i < 200 && !ok; i++) {
            (ok, fullKeeper) = _inWindow(p);
            if (!ok) p -= 1e18;
        }
        assertTrue(ok, "no index in the window");
        _setIndex(p);

        uint256 shortfallBefore = _shortfallTotal();
        uint256 keeper0 = vault.balanceOf(liquidator, address(usdc));
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 keeperPaid = vault.balanceOf(liquidator, address(usdc)) - keeper0;
        assertGt(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "fill not capped");
        // the balance left covers the remainder's loss at the fill bound
        assertGe(vault.balanceOf(alice, address(usdc)), _remainderBoundLoss(p), "keeper paid from remainder's loss");
        assertLt(keeperPaid, fullKeeper, "keeper share not capped");

        // arbitrage restores the mark, and the remainder is liquidated at up to the bound
        _moveMarkTo(vamm, ETH_PERP, p);
        uint128 rest = uint128(uint256(clearingHouse.getPosition(alice, ETH_PERP).size));
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, rest, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "remainder not closed");
        assertEq(_shortfallTotal(), shortfallBefore, "waterfall paid part of the keeper's share");
    }
}

contract Round32Finding1FeeSweepTest is BaseTest {
    function _pauseWithdrawals(bool paused) internal {
        vm.prank(admin);
        vault.setPause(address(usdc), false, paused);
    }

    function _parkTradeFeeAndPenalty() internal {
        fundAndDeposit(alice, 10_000e18);
        fundAndDeposit(bob, 100_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        _pauseWithdrawals(true);
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
        setOraclePrice(1_900e18);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        _pauseWithdrawals(false);
    }

    function _cutOnePercent() internal {
        uint256 total = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), total / 100);
    }

    function test_SweepAppliesCutProRata() public {
        vm.prank(admin);
        feeRouter.setSplits(2000, 10000);
        _parkTradeFeeAndPenalty();
        uint256 t = clearingHouse.pendingTradeFees(address(feeRouter), address(usdc));
        uint256 p = clearingHouse.pendingLiqPenalties(address(feeRouter), address(usdc));
        assertGt(t, 0);
        assertGt(p, 0);

        _cutOnePercent();
        uint256 live = vault.balanceOf(address(feeRouter), address(usdc));
        assertLt(live, t + p);
        assertGt(live, t);

        uint256 before = insuranceFund.totalReceived();
        // the router carries the fund's sub-unit share of earlier trade fees (issue 96)
        uint256 carried = feeRouter.tradeFundRemainder();
        clearingHouse.sweepFees(address(feeRouter), address(usdc));
        uint256 fundGot = insuranceFund.totalReceived() - before;

        uint256 tLive = live * t / (t + p);
        uint256 proRataFund = (tLive * 2000 + carried) / 10000 + (live - tLive);
        assertEq(fundGot, proRataFund, "cut was not applied pro rata");
        assertEq(vault.balanceOf(address(feeRouter), address(usdc)), 0);
        assertEq(clearingHouse.pendingTradeFees(address(feeRouter), address(usdc)), 0);
        assertEq(clearingHouse.pendingLiqPenalties(address(feeRouter), address(usdc)), 0);
    }

    function test_RerouteAppliesCutProRata() public {
        _parkTradeFeeAndPenalty();
        uint256 t = clearingHouse.pendingTradeFees(address(feeRouter), address(usdc));
        uint256 p = clearingHouse.pendingLiqPenalties(address(feeRouter), address(usdc));
        _cutOnePercent();
        uint256 live = vault.balanceOf(address(feeRouter), address(usdc));
        assertLt(live, t + p);

        address newRouter = _newRouter();
        vm.prank(admin);
        clearingHouse.reroutePendingFees(address(feeRouter), newRouter, address(usdc));
        uint256 tLive = live * t / (t + p);
        assertEq(clearingHouse.pendingTradeFees(newRouter, address(usdc)), tLive);
        assertEq(clearingHouse.pendingLiqPenalties(newRouter, address(usdc)), live - tLive);
        // the vault's share rounding after the cut can leave the moved balance one unit short
        assertApproxEqAbs(vault.balanceOf(newRouter, address(usdc)), live, 1);
    }

    function _newRouter() internal returns (address r) {
        vm.startPrank(admin);
        r = address(new FeeRouter(address(usdc), address(insuranceFund), treasury, address(clearingHouse), 5000, 5000));
        insuranceFund.setFeeRouter(r, true);
        vm.stopPrank();
    }
}

/// @dev Liquidation gas with same-quote siblings: the per-sibling reads (market, index, risk
///      parameters, owed shares) are made once per liquidation, so a position with four siblings
///      and owed shares on the quote token liquidates within the same bound as a lone position.
contract Round32Finding1SiblingGasTest is Round32Finding1Base {
    uint256 internal constant SIBLINGS = 4;
    MockOracle[SIBLINGS] internal sibOracle;
    bytes32[SIBLINGS] internal sibId;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        for (uint256 i; i < SIBLINGS; i++) {
            sibId[i] = keccak256(abi.encode("SIB", i));
            sibOracle[i] = new MockOracle(INITIAL_ETH_PRICE, 18);
            bytes memory init = abi.encodeCall(
                vAMM.initialize,
                (
                    address(clearingHouse),
                    address(sibOracle[i]),
                    INITIAL_ETH_PRICE,
                    INITIAL_BASE_RESERVE,
                    LIQUIDITY_INDEX,
                    VAMM_FEE_BPS,
                    FUNDING_MAX_BPS_PER_HOUR,
                    FUNDING_K
                )
            );
            vAMM amm = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
            amm.setRegistry(address(marketRegistry));
            marketRegistry.addMarket(
                IMarketRegistry.AddMarketConfig({
                    marketId: sibId[i],
                    vamm: address(amm),
                    oracle: address(sibOracle[i]),
                    baseAsset: address(weth),
                    quoteToken: address(usdc),
                    baseUnit: 1e18,
                    feeBps: TRADE_FEE_BPS,
                    feeRouter: address(feeRouter),
                    insuranceFund: address(insuranceFund)
                })
            );
            clearingHouse.setRiskParams(
                sibId[i], IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
            );
        }
        vm.stopPrank();
    }

    function _dropUntilLiquidatable(MockOracle o, bytes32 marketId) internal returns (uint256 p) {
        p = o.getPrice();
        while (!clearingHouse.isLiquidatable(alice, marketId)) {
            p -= 5e18;
            o.setPrice(p);
        }
    }

    /// @dev Lowers the index until a liquidation of 3e18 leaves the position liquidatable and owing
    ///      a protocol share, and does that liquidation.
    function _partlyLiquidate(MockOracle o, bytes32 marketId) internal returns (uint256 p) {
        p = _dropUntilLiquidatable(o, marketId);
        for (uint256 i; i < 100; i++) {
            uint256 snap = vm.snapshotState();
            vm.prank(liquidator);
            try clearingHouse.liquidate(alice, marketId, 3e18, 0) {
                vm.roll(vm.getBlockNumber() + 1);
                if (
                    clearingHouse.isLiquidatable(alice, marketId)
                        && clearingHouse.liquidationPenaltyOwedUnits(alice, marketId) != 0
                ) return p;
            } catch {}
            vm.revertToState(snap);
            p -= 2e18;
            o.setPrice(p);
        }
        revert("no partial liquidation leaves a share owed");
    }

    /// @dev Alice holds A (ETH_PERP) and four same-quote siblings. Sibling 0 was partly liquidated
    ///      and is still liquidatable, so it owes a protocol share; so does A. Returns the gas of the
    ///      call that closes A.
    function _liquidateWithSiblings() internal returns (uint256 gasUsed) {
        fundAndDeposit(alice, 100_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        for (uint256 i; i < SIBLINGS; i++) {
            clearingHouse.openPosition(sibId[i], true, 10e18, 0, block.timestamp);
        }
        vm.stopPrank();

        _partlyLiquidate(sibOracle[0], sibId[0]);
        uint256 p = _partlyLiquidate(oracle, ETH_PERP);
        _moveMarkTo(vamm, ETH_PERP, p);
        assertGt(clearingHouse.liquidationPenaltyOwedUnits(alice, sibId[0]), 0, "sibling owes no share");
        assertGt(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "A owes no share");

        uint128 rest = uint128(uint256(clearingHouse.getPosition(alice, ETH_PERP).size));
        vm.prank(liquidator);
        uint256 g = gasleft();
        clearingHouse.liquidate(alice, ETH_PERP, rest, 0);
        vm.roll(vm.getBlockNumber() + 1);
        gasUsed = g - gasleft();
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A not closed");
    }

    function test_LiquidationGasWithFourSiblings() public {
        uint256 gasUsed = _liquidateWithSiblings();
        emit log_named_uint("liquidation gas with four siblings", gasUsed);
        assertLt(gasUsed, 500_000, "liquidation gas with siblings");
    }
}

/// @dev A socialized cut of a fee router's vault balance is charged only to the pending ledgers
///      present when it happened: a fee booked after the cut (a trade fee whose push failed, or a
///      holding fee, which is always booked) takes no part of it, so the router's different splits
///      move no value between the insurance fund and the treasury.
contract Round32Finding1SweepOrderingTest is BaseTest {
    function _pauseWithdrawals(bool paused) internal {
        vm.prank(admin);
        vault.setPause(address(usdc), false, paused);
    }

    /// @dev Parks a penalty share on the router, then cuts every vault balance by 10%. Returns the
    ///      value each ledger present at the cut is worth after it.
    function _parkPenaltyAndCut() internal returns (uint256 pTrue, uint256 t0True) {
        vm.prank(admin);
        feeRouter.setSplits(2000, 10000);
        fundAndDeposit(alice, 10_000e18);
        fundAndDeposit(bob, 1_000_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);

        _pauseWithdrawals(true);
        setOraclePrice(1_900e18);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 p = clearingHouse.pendingLiqPenalties(address(feeRouter), address(usdc));
        uint256 t0 = clearingHouse.pendingTradeFees(address(feeRouter), address(usdc));
        assertGt(p, 0, "no parked penalty");
        assertEq(vault.balanceOf(address(feeRouter), address(usdc)), p + t0, "router balance != ledgers");

        uint256 total = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), total / 10);
        uint256 liveAfterCut = vault.balanceOf(address(feeRouter), address(usdc));
        pTrue = p * liveAfterCut / (p + t0);
        t0True = liveAfterCut - pTrue;
    }

    /// @dev Books a large trade fee after the cut (its push fails while withdrawals are paused).
    function _lateTradeFee() internal returns (uint256 t1) {
        uint256 tBefore = clearingHouse.pendingTradeFees(address(feeRouter), address(usdc));
        uint256 liveBefore = vault.balanceOf(address(feeRouter), address(usdc));
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 100e18, 0, block.timestamp);
        uint256 live = vault.balanceOf(address(feeRouter), address(usdc));
        t1 = live - liveBefore;
        assertGt(t1, clearingHouse.pendingLiqPenalties(address(feeRouter), address(usdc)), "late trade fee too small");
        assertGe(clearingHouse.pendingTradeFees(address(feeRouter), address(usdc)), t1, "late fee not booked");
        tBefore;
    }

    function test_CutChargedOnlyToLedgersPresentAtTheCut() public {
        (uint256 pTrue, uint256 t0True) = _parkPenaltyAndCut();
        uint256 t1 = _lateTradeFee();
        // the booking charged the cut to the ledgers present at it
        assertApproxEqAbs(clearingHouse.pendingLiqPenalties(address(feeRouter), address(usdc)), pTrue, 2);
        assertApproxEqAbs(clearingHouse.pendingTradeFees(address(feeRouter), address(usdc)), t0True + t1, 2);
        _pauseWithdrawals(false);

        uint256 before = insuranceFund.totalReceived();
        clearingHouse.sweepFees(address(feeRouter), address(usdc));
        uint256 fundGot = insuranceFund.totalReceived() - before;
        // the penalty ledger is worth pTrue (all to the fund), the trade ledger t0True + t1 (20%)
        assertApproxEqAbs(fundGot, (t0True + t1) * 2000 / 10000 + pTrue, 2, "cut moved value between fund and treasury");
        assertEq(clearingHouse.pendingTradeFees(address(feeRouter), address(usdc)), 0);
        assertEq(clearingHouse.pendingLiqPenalties(address(feeRouter), address(usdc)), 0);
    }

    function test_RerouteChargesCutOnlyToLedgersPresentAtTheCut() public {
        (uint256 pTrue, uint256 t0True) = _parkPenaltyAndCut();
        uint256 t1 = _lateTradeFee();
        _pauseWithdrawals(false);
        vm.startPrank(admin);
        address r =
            address(new FeeRouter(address(usdc), address(insuranceFund), treasury, address(clearingHouse), 5000, 5000));
        insuranceFund.setFeeRouter(r, true);
        clearingHouse.reroutePendingFees(address(feeRouter), r, address(usdc));
        vm.stopPrank();
        assertApproxEqAbs(clearingHouse.pendingLiqPenalties(r, address(usdc)), pTrue, 2, "penalty ledger");
        assertApproxEqAbs(clearingHouse.pendingTradeFees(r, address(usdc)), t0True + t1, 2, "trade ledger");
    }

    /// @dev A holding fee is always booked on the trade ledger, without a push: one booked after the
    ///      cut is not charged any of it either.
    function test_HoldingFeeBookedAfterCutTakesNoPartOfIt() public {
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 10_000);
        fundAndDeposit(carolAddr(), 100_000e18);
        vm.prank(carolAddr());
        clearingHouse.openPosition(ETH_PERP, true, 20e18, 0, block.timestamp);
        (uint256 pTrue, uint256 t0True) = _parkPenaltyAndCut();

        uint256 liveBefore = vault.balanceOf(address(feeRouter), address(usdc));
        skip(30 minutes);
        clearingHouse.settleFunding(ETH_PERP, carolAddr());
        uint256 h = vault.balanceOf(address(feeRouter), address(usdc)) - liveBefore;
        assertGt(h, 0, "no holding fee booked");
        assertApproxEqAbs(clearingHouse.pendingLiqPenalties(address(feeRouter), address(usdc)), pTrue, 2);
        assertApproxEqAbs(clearingHouse.pendingTradeFees(address(feeRouter), address(usdc)), t0True + h, 2);

        _pauseWithdrawals(false);
        uint256 before = insuranceFund.totalReceived();
        clearingHouse.sweepFees(address(feeRouter), address(usdc));
        assertApproxEqAbs(insuranceFund.totalReceived() - before, (t0True + h) * 2000 / 10000 + pTrue, 2);
    }

    function carolAddr() internal pure returns (address) {
        return address(0xCA401);
    }
}

/// @dev Liquidation gas as a keeper pays it on chain: every account and storage slot cold
///      (vm.cool), after 30 minutes of funding, so the liquidation's own settlement moves the funding
///      clock of every same-quote market. Most of it is that settlement (each sibling's vAMM funding
///      poke and position update), which a liquidation needs to value the shared balance.
contract Round32Finding1ColdGasTest is Round32Finding1Base {
    uint256 internal constant SIBLINGS = 4;
    /// @dev Bounds this revision meets with margin; they guard against regressions, not a target.
    uint256 internal constant COLD_FOUR_SIBLINGS_BOUND = 1_500_000;
    uint256 internal constant COLD_LONE_BOUND = 650_000;
    MockOracle[SIBLINGS] internal sibOracle;
    bytes32[SIBLINGS] internal sibId;
    address[SIBLINGS] internal sibVamm;

    function setUp() public virtual override {
        super.setUp();
        vm.startPrank(admin);
        for (uint256 i; i < SIBLINGS; i++) {
            sibId[i] = keccak256(abi.encode("SIB", i));
            sibOracle[i] = new MockOracle(INITIAL_ETH_PRICE, 18);
            bytes memory init = abi.encodeCall(
                vAMM.initialize,
                (
                    address(clearingHouse),
                    address(sibOracle[i]),
                    INITIAL_ETH_PRICE,
                    INITIAL_BASE_RESERVE,
                    LIQUIDITY_INDEX,
                    VAMM_FEE_BPS,
                    FUNDING_MAX_BPS_PER_HOUR,
                    FUNDING_K
                )
            );
            vAMM amm = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
            amm.setRegistry(address(marketRegistry));
            sibVamm[i] = address(amm);
            marketRegistry.addMarket(
                IMarketRegistry.AddMarketConfig({
                    marketId: sibId[i],
                    vamm: address(amm),
                    oracle: address(sibOracle[i]),
                    baseAsset: address(weth),
                    quoteToken: address(usdc),
                    baseUnit: 1e18,
                    feeBps: TRADE_FEE_BPS,
                    feeRouter: address(feeRouter),
                    insuranceFund: address(insuranceFund)
                })
            );
            clearingHouse.setRiskParams(
                sibId[i], IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
            );
        }
        vm.stopPrank();
    }

    function _coolAll() internal {
        vm.cool(address(clearingHouse));
        vm.cool(address(vault));
        vm.cool(address(marketRegistry));
        vm.cool(address(vamm));
        vm.cool(address(oracle));
        vm.cool(address(feeRouter));
        vm.cool(address(insuranceFund));
        vm.cool(address(usdc));
        for (uint256 i; i < SIBLINGS; i++) {
            vm.cool(sibVamm[i]);
            vm.cool(address(sibOracle[i]));
        }
    }

    /// @dev Liquidates alice's ETH_PERP long beside `nSib` same-quote siblings; returns its gas.
    function _run(bool cold, uint256 nSib, bool fundingTime) internal returns (uint256 used) {
        fundAndDeposit(alice, 100_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        for (uint256 i; i < nSib; i++) {
            clearingHouse.openPosition(sibId[i], true, 10e18, 0, block.timestamp);
        }
        vm.stopPrank();
        uint256 p = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            p -= 5e18;
            setOraclePrice(p);
        }
        _moveMarkTo(vamm, ETH_PERP, p);
        if (fundingTime) skip(30 minutes);
        if (cold) _coolAll();

        vm.prank(liquidator);
        uint256 g = gasleft();
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        used = g - gasleft();
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "not liquidated");
    }

    function test_ColdLiquidationGasWithFourSiblings() public {
        uint256 used = _run(true, SIBLINGS, true);
        emit log_named_uint("cold liquidation gas, four siblings, 30 min of funding", used);
        assertLt(used, COLD_FOUR_SIBLINGS_BOUND, "cold liquidation gas with four siblings");
    }

    function test_ColdLiquidationGasLonePosition() public {
        uint256 used = _run(true, 0, true);
        emit log_named_uint("cold liquidation gas, lone position, 30 min of funding", used);
        assertLt(used, COLD_LONE_BOUND, "cold liquidation gas, lone position");
    }

    /// @dev For comparison only: the same liquidation with every slot already warm.
    function test_WarmLiquidationGasWithFourSiblings() public {
        uint256 warmSameBlock = _run(false, SIBLINGS, false);
        emit log_named_uint("warm liquidation gas, four siblings, same block", warmSameBlock);
    }

    function test_WarmLiquidationGasWithFourSiblingsAfterFunding() public {
        uint256 used = _run(false, SIBLINGS, true);
        emit log_named_uint("warm liquidation gas, four siblings, 30 min of funding", used);
    }

    function test_ColdLiquidationGasWithFourSiblingsSameBlock() public {
        uint256 used = _run(true, SIBLINGS, false);
        emit log_named_uint("cold liquidation gas, four siblings, same block", used);
    }
}
