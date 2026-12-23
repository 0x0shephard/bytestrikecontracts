// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {ClearingHouseLiquidation} from "../src/ClearingHouseLiquidation.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @dev Two USDC markets: ETH_PERP (A, BaseTest's router) and MARKET_B (B, its own router and fund).
abstract contract Round34Finding1Base is BaseTest {
    bytes32 internal constant MARKET_B = keccak256("ETH-B-PERP");

    MockOracle internal oracleB;
    vAMM internal vammB;
    FeeRouter internal routerB;
    InsuranceFund internal fundB;
    address internal treasuryB;
    uint256 internal arbNonce;

    function _deployB(bool ownRouter, uint256 minSize) internal {
        treasuryB = makeAddr("treasuryB");
        vm.startPrank(admin);
        if (ownRouter) {
            fundB = new InsuranceFund(address(usdc), address(clearingHouse));
            routerB = new FeeRouter(
                address(usdc), address(fundB), treasuryB, address(clearingHouse), FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS
            );
            fundB.setFeeRouter(address(routerB), true);
            fundB.setAuthorized(address(clearingHouse), true);
        } else {
            fundB = insuranceFund;
            routerB = feeRouter;
        }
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
                feeRouter: address(routerB),
                insuranceFund: address(fundB)
            })
        );
        clearingHouse.setRiskParams(
            MARKET_B, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, minSize
        );
        vm.stopPrank();
    }

    function _moveMarkTo(vAMM amm, bytes32 marketId, uint256 target) internal {
        (uint256 x, uint256 y) = amm.getReserves();
        uint256 xTarget = _sqrtBase((x * y / target) * 1e18);
        if (xTarget == x) return;
        address trader = makeAddr(string(abi.encodePacked("arb", ++arbNonce)));
        fundAndDeposit(trader, 10_000_000e18);
        vm.prank(trader);
        clearingHouse.openPosition(
            marketId, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0, block.timestamp
        );
    }

    function _heldA() internal view returns (uint256) {
        return vault.balanceOf(address(feeRouter), address(usdc)) + usdc.balanceOf(address(feeRouter))
            + usdc.balanceOf(address(insuranceFund)) + usdc.balanceOf(treasury);
    }

    function _heldB() internal view returns (uint256) {
        return vault.balanceOf(address(routerB), address(usdc)) + usdc.balanceOf(address(routerB))
            + usdc.balanceOf(address(fundB)) + usdc.balanceOf(treasuryB);
    }
}

/// @dev A liquidation (or a voluntary close) of one market never pays its keeper or its router out of
///      the units a same-quote sibling's owed protocol share needs, also not through the sibling's
///      surplus margin.
contract Round34Finding1SurplusDrawTest is Round34Finding1Base {
    uint128 internal constant SIZE_A = 4e18;
    uint128 internal constant SIZE_B = 18e18;
    uint256 internal owedB;

    function setUp() public override {
        super.setUp();
        _deployB(true, MIN_POSITION_SIZE);

        fundAndDeposit(alice, 10_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE_A, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, SIZE_B, 0, block.timestamp);
        clearingHouse.addMargin(ETH_PERP, 1_000e18);
        clearingHouse.addMargin(MARKET_B, 700e18);
        uint256 excess = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        clearingHouse.withdraw(address(usdc), excess);
        vm.stopPrank();
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
        _moveMarkTo(vammB, MARKET_B, INITIAL_ETH_PRICE);

        // B is partially liquidated twice and owes a protocol share, then rallies into profit
        uint256 pB = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, MARKET_B)) {
            pB -= 10e18;
            oracleB.setPrice(pB);
        }
        _moveMarkTo(vammB, MARKET_B, pB);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_B, 10e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        _moveMarkTo(vammB, MARKET_B, pB);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_B, 6e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        owedB = clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B);
        assertGt(owedB, 0, "B owes no share");
        oracleB.setPrice(3_000e18);
        _moveMarkTo(vammB, MARKET_B, 3_000e18);
    }

    /// @dev Inverted reproduction: over every index at which A's full liquidation pays its keeper,
    ///      the balance left still holds B's owed units, B's router is untouched and B's share stays
    ///      booked. At the indexes where the penalties used to draw B's surplus margin below owedB
    ///      (e.g. index 1590: 302.85 USDC left after the trade, 47.70 to each of A's keeper and router,
    ///      207.45 left against owedB = 228), they are now capped at B's loss room plus owedB; B's
    ///      later close pays owedB in full.
    function test_SiblingOwedShareNotSeizedViaSurplusMargin() public {
        uint256 capped;
        uint256 cappedPrice;
        for (uint256 pA = INITIAL_ETH_PRICE - 50e18; pA >= 800e18; pA -= 10e18) {
            uint256 snap = vm.snapshotState();
            setOraclePrice(pA);
            _moveMarkTo(vamm, ETH_PERP, pA);
            if (clearingHouse.isLiquidatable(alice, ETH_PERP)) {
                uint256 aBefore = _heldA();
                uint256 bBefore = _heldB();
                uint256 kBefore = vault.balanceOf(liquidator, address(usdc));
                vm.prank(liquidator);
                clearingHouse.liquidate(alice, ETH_PERP, SIZE_A, 0);
                vm.roll(vm.getBlockNumber() + 1);
                uint256 bal = vault.balanceOf(alice, address(usdc));
                uint256 keeperGot = vault.balanceOf(liquidator, address(usdc)) - kBefore;
                uint256 heldA = _heldA();
                // The insurance fund may pay A's shortfall out in the same call
                uint256 routerAGot = heldA > aBefore ? heldA - aBefore : 0;
                assertEq(_heldB(), bBefore, "B's router paid by A's liquidation");
                assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), owedB, "owedB changed");
                if (keeperGot + routerAGot != 0) {
                    assertGe(bal, owedB, "A's penalties took B's owed units");
                    // Capped: A's router got less than its half (the keeper's share), as the balance
                    // reached the floor of B's open loss room plus owedB
                    if (routerAGot < keeperGot && clearingHouse.getPosition(alice, ETH_PERP).size == 0) {
                        if (capped++ == 0) cappedPrice = pA;
                    }
                }
            }
            vm.revertToState(snap);
        }
        assertGt(capped, 0, "no capped liquidation reached");

        // At the first capped index: A's penalties stop at owedB, and B's own close then pays owedB
        setOraclePrice(cappedPrice);
        _moveMarkTo(vamm, ETH_PERP, cappedPrice);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, SIZE_A, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertGe(vault.balanceOf(alice, address(usdc)), owedB, "balance below owedB");

        uint256 bBefore = _heldB();
        uint128 sizeB = uint128(uint256(clearingHouse.getPosition(alice, MARKET_B).size));
        vm.prank(alice);
        clearingHouse.closePosition(MARKET_B, sizeB, 0, block.timestamp);
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), 0, "owedB not cleared");
        // B's router receives the share in full (plus B's trade fee on the close)
        assertGe(_heldB() - bBefore, owedB, "B's router shorted");
    }

    /// @dev Sibling variant: a voluntary full close of A that must pay A's own owed share in full
    ///      (B is still open) collects it only above B's owed units, or reverts.
    function test_MustPayCloseKeepsSiblingOwedShare() public {
        // A is partially liquidated and owes its own share
        uint256 pA = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            pA -= 10e18;
            setOraclePrice(pA);
        }
        _moveMarkTo(vamm, ETH_PERP, pA);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 1e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 owedA = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(owedA, 0, "A owes no share");
        assertGt(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A closed");

        // A cures; the sweep over A's close price checks every successful close
        uint256 closes;
        for (uint256 p = pA; p <= pA + 200e18; p += 10e18) {
            uint256 snap = vm.snapshotState();
            setOraclePrice(p);
            _moveMarkTo(vamm, ETH_PERP, p);
            if (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
                uint256 bBefore = _heldB();
                uint128 sizeA = uint128(uint256(clearingHouse.getPosition(alice, ETH_PERP).size));
                vm.prank(alice);
                try clearingHouse.closePosition(ETH_PERP, sizeA, 0, block.timestamp) {
                    closes++;
                    assertGe(vault.balanceOf(alice, address(usdc)), owedB, "A's close took B's owed units");
                    assertEq(_heldB(), bBefore, "B's router paid by A's close");
                    assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), owedB, "owedB changed");
                    assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "owedA kept");
                } catch (bytes memory err) {
                    assertEq(bytes4(err), ClearingHouseLiquidation.PenaltyShareNotCovered.selector, "other revert");
                }
            }
            vm.revertToState(snap);
        }
        assertGt(closes, 0, "no close succeeded");
    }

    /// @dev Trade fees after a socialization (loss index below 1e27) never leave the balance without
    ///      the owed units short of the reserved margin: the fee's free units are taken net of the
    ///      owed units, and its share-burn rounding stays inside them.
    function test_TradeFeeAfterSocializationKeepsOwedUnitsOutOfBacking() public {
        fundAndDeposit(alice, 300e18);
        uint256 total = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), total / 2_000 + 3);
        assertLt(vault.lossIndex(address(usdc)), 1e27, "no socialization");

        for (uint256 i = 0; i < 6; i++) {
            vm.prank(alice);
            try clearingHouse.openPosition(ETH_PERP, i % 2 == 0, uint128(1e17 + i * 7), 0, block.timestamp) {
                uint256 bal = vault.balanceOf(alice, address(usdc));
                // B's episode may end (and collect) at the trade's settlement; what is still owed stays
                uint256 owedNow = clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B)
                    + clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
                assertGe(bal, owedNow, "fee spent owed units");
                assertGe(
                    vault.getTokenValueX18(address(usdc), bal - owedNow),
                    clearingHouse._totalReservedMargin(alice),
                    "owed units back reserved margin after fee"
                );
            } catch {}
        }
    }
}

/// @dev A healthy position at minPositionSize that owes a protocol share can be reduced to 1 base
///      unit (keeping the share) while a same-quote sibling's index is down, so it is never trapped;
///      the full close still pays the share in full once the sibling is readable.
contract Round34Finding1MinSizeTest is Round34Finding1Base {
    uint128 internal constant MIN_SIZE = 1e18;
    uint256 internal owed;

    function setUp() public override {
        super.setUp();
        vm.prank(admin);
        clearingHouse.setRiskParams(
            ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_SIZE
        );
        _deployB(false, MIN_SIZE);

        fundAndDeposit(alice, 10_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 1e18, 0, block.timestamp);
        uint256 excess = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        clearingHouse.withdraw(address(usdc), excess);
        vm.stopPrank();
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);

        uint256 p = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            p -= 10e18;
            setOraclePrice(p);
        }
        _moveMarkTo(vamm, ETH_PERP, p);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 1e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, int256(uint256(MIN_SIZE)), "remaining != min");
        owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(owed, 0, "no owed share");
    }

    /// @dev Inverted reproduction: during B's outage the full close still reverts (the share is
    ///      never forgiven), but the position is reduced to 1 base unit with the share kept; once B's
    ///      index is back the stub closes and the router receives the share in full.
    function test_MinSizePositionReducibleDuringSiblingOutage() public {
        oracleB.setPrice(0);
        fundAndDeposit(alice, 100_000e18);
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, 1_000e18);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "A not healthy");

        vm.prank(alice);
        vm.expectRevert(ClearingHouseLiquidation.PenaltyShareNotCovered.selector);
        clearingHouse.closePosition(ETH_PERP, MIN_SIZE, 0, block.timestamp);

        // Reduction below minPositionSize, to 1 base unit, keeping the owed share
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, MIN_SIZE - 1, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 1, "not reduced to 1 unit");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "share not kept");

        // Still no forgiveness during the outage
        vm.prank(alice);
        vm.expectRevert(ClearingHouseLiquidation.PenaltyShareNotCovered.selector);
        clearingHouse.closePosition(ETH_PERP, 1, 0, block.timestamp);

        // B's index is back: the stub closes and pays the share in full
        oracleB.setPrice(INITIAL_ETH_PRICE);
        uint256 before = _heldA();
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 1, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "stub open");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "share kept");
        assertGe(_heldA() - before, owed, "share not paid in full");
    }

    /// @dev A position that owes no share keeps the minimum-size rule on closePosition.
    function test_MinSizeStillEnforcedWithoutOwedShare() public {
        fundAndDeposit(bob, 10_000e18);
        vm.startPrank(bob);
        clearingHouse.openPosition(MARKET_B, true, 2 * MIN_SIZE, 0, block.timestamp);
        vm.expectRevert(abi.encodeWithSignature("RemainingBelowMinCloseFull()"));
        clearingHouse.closePosition(MARKET_B, MIN_SIZE + 1, 0, block.timestamp);
        vm.stopPrank();
    }
}
