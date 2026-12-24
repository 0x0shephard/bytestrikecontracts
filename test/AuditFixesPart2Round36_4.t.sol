// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Vm} from "forge-std/Vm.sol";

/// @dev ClearingHouseLiquidation._endPenaltyEpisode for a position that stays open collects its
///      owed protocol share from free collateral only (net of the other owed shares). No margin is
///      released for it, neither from the position itself nor from its siblings, so a curing
///      top-up (depositMargin, addMargin) keeps all its margin, and what free collateral cannot pay
///      stays owed. Closing positions (a full close or a closing liquidation) are collected as before.
///      Alice holds a long on A and a long on B on the same quote token, each owing a protocol share
///      from a partial liquidation, with no free collateral; the quote price is set per test.
contract Round36Finding4Test is BaseTest {
    bytes32 internal constant MARKET_B = keccak256("ETH-B-PERP");
    uint128 internal constant SIZE_A = 10e18;
    uint128 internal constant SIZE_B = 40e18;

    MockOracle internal oracleB;
    vAMM internal vammB;
    uint256 internal arbNonce;

    uint256 internal indexA;
    uint256 internal owedA;
    uint256 internal owedB;

    // Per top-up measurements.
    uint256 internal marginBefore;
    uint256 internal addedValue;
    uint256 internal routed;

    function setUp() public override {
        super.setUp();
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
        _bookBothShares();
        fundUser(alice, 50_000e18);
        vm.prank(alice);
        usdc.approve(address(vault), type(uint256).max);
    }

    function _moveMarkTo(vAMM amm, bytes32 marketId, uint256 target) internal {
        (uint256 x, uint256 y) = amm.getReserves();
        uint256 xTarget = _sqrtBase((x * y / target) * 1e18);
        if (xTarget == x) return;
        address trader = makeAddr(string(abi.encodePacked("arb", ++arbNonce)));
        fundAndDeposit(trader, 10_000_000e18);
        vm.prank(trader);
        clearingHouse.openPosition(
            marketId, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0, vm.getBlockTimestamp()
        );
    }

    function _penaltyRouted(Vm.Log[] memory logs) internal view returns (uint256 total) {
        bytes32 sig = keccak256("LiquidationPenaltyRouted(uint256,uint256,uint256)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(feeRouter) && logs[i].topics[0] == sig) {
                (uint256 amount,,) = abi.decode(logs[i].data, (uint256, uint256, uint256));
                total += amount;
            }
        }
    }

    function _marginAdded(Vm.Log[] memory logs) internal view returns (uint256 total) {
        bytes32 sig = keccak256("MarginAdded(address,bytes32,uint256)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(clearingHouse) && logs[i].topics[0] == sig) {
                total += abi.decode(logs[i].data, (uint256));
            }
        }
    }

    function _margin(bytes32 marketId) internal view returns (uint256) {
        return clearingHouse.getPosition(alice, marketId).margin;
    }

    // The margin as the balance backs it (margin * value / reserved while underbacked). A top-up on
    // an underbacked account first scales every margin to this backing (audit finding 24).
    function _backed(bytes32 marketId) internal view returns (uint256) {
        uint256 m = _margin(marketId);
        uint256 bal = _bal();
        uint256 v = vault.getTokenValueX18(address(usdc), bal);
        if (v > bal) v = bal;
        uint256 r = clearingHouse._totalReservedMargin(alice);
        return v < r ? m * v / r : m;
    }

    function _bal() internal view returns (uint256) {
        return vault.balanceOf(alice, address(usdc));
    }

    // Opens A and B, adds 10,000 to B, withdraws the rest, and partially liquidates both, so each
    // position stays open and owes a protocol share. B then rallies to 3,000 (large surplus).
    function _bookBothShares() internal {
        fundAndDeposit(alice, 30_000e18);
        uint256 ts = vm.getBlockTimestamp();
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE_A, 0, ts);
        clearingHouse.openPosition(MARKET_B, true, SIZE_B, 0, ts);
        clearingHouse.addMargin(MARKET_B, 10_000e18);
        uint256 excess = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        clearingHouse.withdraw(address(usdc), excess);
        vm.stopPrank();
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
        _moveMarkTo(vammB, MARKET_B, INITIAL_ETH_PRICE);

        uint256 p = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, MARKET_B)) {
            p -= 10e18;
            oracleB.setPrice(p);
        }
        _moveMarkTo(vammB, MARKET_B, p);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_B, SIZE_B / 4, 0);
        vm.roll(vm.getBlockNumber() + 1);

        oracleB.setPrice(3_000e18);
        _moveMarkTo(vammB, MARKET_B, 3_000e18);

        p = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            p -= 10e18;
            setOraclePrice(p);
        }
        indexA = p;
        _moveMarkTo(vamm, ETH_PERP, p);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, SIZE_A / 10, 0);
        vm.roll(vm.getBlockNumber() + 1);

        owedA = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        owedB = clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B);
        assertGt(owedA, 0, "A owes no share");
        assertGt(owedB, 0, "B owes no share");
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "A cured by the partial liquidation");
    }

    // B's index at the edge of health (no surplus beyond maintenance) at the current quote price.
    function _bEdge() internal returns (uint256 healthy) {
        healthy = 3_000e18;
        uint256 low = 500e18;
        while (healthy - low > 1e15) {
            uint256 mid = (healthy + low) / 2;
            oracleB.setPrice(mid);
            if (clearingHouse.isLiquidatable(alice, MARKET_B)) low = mid;
            else healthy = mid;
        }
        oracleB.setPrice(healthy);
    }

    // The largest margin top-up A admits, in steps of 10, starting at `start`. Records the margin
    // A held before, the value the top-up added and the penalty routed by the call.
    function _topUpA(uint256 start) internal returns (uint256 amount) {
        marginBefore = _backed(ETH_PERP);
        amount = start;
        vm.recordLogs();
        while (true) {
            vm.prank(alice);
            try clearingHouse.depositMargin(ETH_PERP, amount) {
                break;
            } catch {
                amount -= 10e18;
            }
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        routed = _penaltyRouted(logs);
        addedValue = _marginAdded(logs);
    }

    // The inverted PoC: with B holding a large surplus, the curing top-up keeps all its margin, the
    // owed shares stay owed (no free collateral pays them), and A stays healthy through a 1% fall.
    function test_CuringTopUpKeepsMargin_SiblingSurplus() public {
        oracle.setSymbolPrice("USDC", 0.95e18);
        uint256 marginB = _backed(MARKET_B);
        _topUpA(2_000e18);
        assertGt(addedValue, 0, "nothing added");
        assertEq(_margin(ETH_PERP), marginBefore + addedValue, "top-up margin released");
        assertEq(_margin(MARKET_B), marginB, "sibling margin changed");
        assertEq(routed, 0, "collected without free collateral");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owedA, "share of A lost");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), owedB, "share of B changed");
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "top-up did not cure A");

        setOraclePrice(indexA * 99 / 100);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "A liquidatable after a 1% fall");
    }

    // The inverted PoC with B at the edge of health: nothing is collected and nothing is released.
    function test_CuringTopUpKeepsMargin_SiblingAtEdge() public {
        oracle.setSymbolPrice("USDC", 0.95e18);
        _bEdge();
        uint256 marginB = _backed(MARKET_B);
        _topUpA(2_000e18);
        assertEq(_margin(ETH_PERP), marginBefore + addedValue, "top-up margin released");
        assertEq(_margin(MARKET_B), marginB, "sibling margin changed");
        assertEq(routed, 0, "a share was collected");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owedA, "share of A changed");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), owedB, "share of B changed");
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "top-up did not cure A");

        setOraclePrice(indexA * 99 / 100);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "A liquidatable after a 1% fall");
    }

    // With free collateral, the curing top-up collects A's share from it, never more than the free
    // collateral above B's owed units, and still releases no margin.
    function test_CuringTopUpCollectsFromFreeCollateralOnly() public {
        oracle.setSymbolPrice("USDC", 0.95e18);
        vm.prank(alice);
        clearingHouse.deposit(address(usdc), 1_000e18);
        uint256 marginB = _margin(MARKET_B);
        uint256 balBefore = _bal();
        uint256 amount = _topUpA(2_000e18);
        uint256 owedAfter = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        uint256 collected = owedA - owedAfter;
        assertGt(collected, 0, "nothing collected from free collateral");
        assertLe(collected, 1_000e18, "collected beyond the free deposit");
        assertEq(balBefore + amount - _bal(), collected, "units lost or created");
        assertEq(routed, collected, "routed differs from the units cleared");
        assertEq(_margin(ETH_PERP), marginBefore + addedValue, "top-up margin released");
        assertEq(_margin(MARKET_B), marginB, "sibling margin changed");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), owedB, "share of B changed");
    }

    // addMargin from free collateral cures A: its margin grows by exactly the amount, and A's share
    // is paid only from the free collateral left after it.
    function test_CuringAddMarginKeepsMargin() public {
        oracle.setSymbolPrice("USDC", 1e18);
        vm.prank(alice);
        clearingHouse.deposit(address(usdc), 2_000e18);
        uint256 marginB = _margin(MARKET_B);
        uint256 before = _margin(ETH_PERP);
        uint256 balBefore = _bal();
        uint256 amount = 600e18;
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, amount);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "addMargin did not cure A");
        assertEq(_margin(ETH_PERP), before + amount, "added margin released");
        assertEq(_margin(MARKET_B), marginB, "sibling margin changed");
        uint256 owedAfter = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertEq(balBefore - _bal(), owedA - owedAfter, "units lost or created");
        assertEq(owedAfter, 0, "free collateral did not pay the share");
    }

    // An owner's withdrawal (settlement mode 0) ends the episodes of healthy A and B: the shares are
    // paid from free collateral only and no margin moves.
    function test_WithdrawEndsEpisodeFromFreeCollateralOnly() public {
        oracle.setSymbolPrice("USDC", 0.95e18);
        _topUpA(2_000e18);
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owedA, "share of A changed");
        vm.prank(alice);
        clearingHouse.deposit(address(usdc), 1_000e18);
        uint256 marginA = _margin(ETH_PERP);
        uint256 marginB = _margin(MARKET_B);
        uint256 balBefore = _bal();
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), 1);
        // Both healthy positions end their episodes; each share is paid from free collateral.
        uint256 owedAfter = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP)
            + clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B);
        assertLt(owedAfter, owedA + owedB, "free collateral paid nothing");
        assertEq(balBefore - 1 - _bal(), owedA + owedB - owedAfter, "units lost or created");
        assertEq(_margin(ETH_PERP), marginA, "A margin moved");
        assertEq(_margin(MARKET_B), marginB, "B margin moved");
    }

    // A share the top-up left owed is still collected in full when a liquidation closes A.
    function test_ClosingLiquidationStillCollectsShare() public {
        oracle.setSymbolPrice("USDC", 0.95e18);
        _topUpA(2_000e18);
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owedA, "share of A changed");
        oracle.setSymbolPrice("USDC", 1e18);
        uint256 p = indexA;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            p -= 10e18;
            setOraclePrice(p);
        }
        _moveMarkTo(vamm, ETH_PERP, p);
        uint128 size = uint128(uint256(getPosition(alice).size));
        vm.recordLogs();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, size, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(getPosition(alice).size, 0, "A not closed");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "share left on a closed position");
        assertGe(_penaltyRouted(vm.getRecordedLogs()), owedA, "booked share not collected by the close");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), owedB, "share of B changed");
    }

    // A share the top-up left owed is collected in full when the owner closes A beside open B.
    function test_FullCloseStillCollectsShare() public {
        oracle.setSymbolPrice("USDC", 0.95e18);
        _topUpA(2_000e18);
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owedA, "share of A changed");
        oracle.setSymbolPrice("USDC", 1e18);
        uint128 size = uint128(uint256(getPosition(alice).size));
        vm.recordLogs();
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, size, 0, vm.getBlockTimestamp());
        assertEq(getPosition(alice).size, 0, "A not closed");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "share left on a closed position");
        assertGe(_penaltyRouted(vm.getRecordedLogs()), owedA, "share not collected by the close");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), owedB, "share of B changed");
    }

    // Sweep: quote price 0.6 to 1.0, B with no surplus, some surplus or a large surplus, top-ups of
    // several sizes, with and without free collateral. A margin top-up never lowers A's margin below
    // its margin plus the value added, never moves B's margin, and owed units are conserved: what
    // leaves the balance (beyond the top-up) is exactly what A's share was reduced by, and is never
    // more than the free collateral above B's owed units.
    function test_Sweep_SiblingNoSurplus() public {
        _sweep(0);
    }

    function test_Sweep_SiblingSomeSurplus() public {
        _sweep(1);
    }

    function test_Sweep_SiblingLargeSurplus() public {
        _sweep(2);
    }

    function _sweep(uint256 bState) internal {
        uint256[6] memory prices = [uint256(0.6e18), 0.7e18, 0.8e18, 0.9e18, 0.95e18, 1e18];
        uint256[4] memory sizes = [uint256(50e18), 200e18, 600e18, 2_000e18];
        uint256[3] memory extras = [uint256(0), 40e18, 1_500e18];
        uint256 snap = vm.snapshotState();
        uint256 cured;
        uint256 collectedCases;
        for (uint256 i = 0; i < prices.length; i++) {
            for (uint256 j = 0; j < sizes.length; j++) {
                for (uint256 k = 0; k < extras.length; k++) {
                    vm.revertToState(snap);
                    oracle.setSymbolPrice("USDC", prices[i]);
                    if (bState == 0) {
                        _bEdge();
                    } else if (bState == 1) {
                        uint256 edge = _bEdge();
                        oracleB.setPrice((edge + 3_000e18) / 2);
                    }
                    if (extras[k] != 0) {
                        vm.prank(alice);
                        clearingHouse.deposit(address(usdc), extras[k]);
                    }
                    (bool ok, bool cure, uint256 collected) = _checkTopUp(sizes[j], prices[i]);
                    if (ok && cure) cured++;
                    if (collected != 0) collectedCases++;
                }
            }
        }
        assertGt(cured, 10, "too few curing top-ups");
        assertGt(collectedCases, 0, "free collateral never paid a share");
    }

    function _checkTopUp(uint256 amount, uint256 price) internal returns (bool ok, bool cure, uint256 collected) {
        uint256 mA = _backed(ETH_PERP);
        uint256 mB = _backed(MARKET_B);
        uint256 bal = _bal();
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        // Free collateral above B's owed units before the top-up (at most what may be collected).
        uint256 keep = reserved == 0 ? 0 : (reserved * 1e18 + price - 1) / (price < 1e18 ? price : 1e18);
        uint256 freeAboveB = bal > keep + owedB ? bal - keep - owedB : 0;
        vm.recordLogs();
        vm.prank(alice);
        try clearingHouse.depositMargin(ETH_PERP, amount) {
            ok = true;
        } catch {
            return (false, false, 0);
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 added = _marginAdded(logs);
        uint256 owedAfter = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertLe(owedAfter, owedA, "share of A grew");
        collected = owedA - owedAfter;
        cure = !clearingHouse.isLiquidatable(alice, ETH_PERP);
        assertGe(_margin(ETH_PERP), mA + added, "top-up reduced A's margin");
        assertEq(_margin(ETH_PERP), mA + added, "A margin changed beyond the top-up");
        assertEq(_margin(MARKET_B), mB, "B margin moved");
        assertEq(bal + amount - _bal(), collected, "owed units lost or created");
        assertEq(_penaltyRouted(logs), collected, "routed differs from the units cleared");
        assertLe(collected, freeAboveB + 2, "collected beyond free collateral");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), owedB, "share of B changed");
        if (!cure) assertEq(collected, 0, "a liquidatable A paid its share");
    }
}
