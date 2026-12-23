// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Vm} from "forge-std/Vm.sol";

/// @dev ClearingHouseLiquidation._collectQuote with owed units to keep (keepUnits > 0) on an
///      underbacked account (the balance worth less than the reserved margin, after a loss or with
///      the quote token below par). Whenever a keeper is paid, the owed units must be free collateral
///      afterwards (above the units still worth the reserved margin), so their own collection
///      (settleFunding on the owing market, or the episode end) can take them.
contract Round35Finding4Test is BaseTest {
    bytes32 internal constant MARKET_B = keccak256("ETH-B-PERP");

    MockOracle internal oracleB;
    vAMM internal vammB;
    uint256 internal arbNonce;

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

    function _penaltyRouted() internal returns (uint256 total) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("LiquidationPenaltyRouted(uint256,uint256,uint256)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(feeRouter) && logs[i].topics[0] == sig) {
                (uint256 amount,,) = abi.decode(logs[i].data, (uint256, uint256, uint256));
                total += amount;
            }
        }
    }

    /// @dev Units of the balance above the fewest units still worth the reserved margin (base unit
    ///      1e18, no haircut, the quote price capped at par).
    function _freeUnits(address account) internal view returns (uint256) {
        uint256 bal = vault.balanceOf(account, address(usdc));
        uint256 reserved = clearingHouse._totalReservedMargin(account);
        uint256 px = oracle.getPrice("USDC");
        if (px > 1e18) px = 1e18;
        uint256 keep = (reserved * 1e18 + px - 1) / px;
        return bal > keep ? bal - keep : 0;
    }

    /// @dev Opens A (sizeA) and B (sizeB), tops B up by `topUpB`, withdraws the excess, partially
    ///      liquidates B to book owedB, then rallies B to 3,000 so it holds surplus margin.
    function _setupOwedB(uint128 sizeA, uint128 sizeB, uint256 topUpB) internal returns (uint256 owedB) {
        fundAndDeposit(alice, 20_000e18);
        uint256 ts = vm.getBlockTimestamp();
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, sizeA, 0, ts);
        clearingHouse.openPosition(MARKET_B, true, sizeB, 0, ts);
        clearingHouse.addMargin(ETH_PERP, 1_000e18);
        if (topUpB != 0) clearingHouse.addMargin(MARKET_B, topUpB);
        uint256 excess = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        clearingHouse.withdraw(address(usdc), excess);
        vm.stopPrank();
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
        _moveMarkTo(vammB, MARKET_B, INITIAL_ETH_PRICE);

        uint256 pB = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, MARKET_B)) {
            pB -= 10e18;
            oracleB.setPrice(pB);
        }
        _moveMarkTo(vammB, MARKET_B, pB);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_B, sizeB / 4, 0);
        vm.roll(vm.getBlockNumber() + 1);
        owedB = clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B);
        assertGt(owedB, 0, "B owes no share");

        oracleB.setPrice(3_000e18);
        _moveMarkTo(vammB, MARKET_B, 3_000e18);
    }

    /// @dev Sweeps A's index from 1,850 down to 600; at every index where A is liquidatable, liquidates
    ///      A in full and, whenever the keeper is paid, asserts owedB is free collateral and (B healthy)
    ///      a public settleFunding on B collects owedB in full. Returns how many indices paid the keeper
    ///      and how many of those started underbacked or needed surplus margin to pay.
    function _sweepA(uint128 sizeA, uint256 owedB, uint256 step) internal returns (uint256 paid, uint256 drawnPaid) {
        for (uint256 pA = 1_850e18; pA >= 600e18; pA -= step) {
            uint256 snap = vm.snapshotState();
            setOraclePrice(pA);
            _moveMarkTo(vamm, ETH_PERP, pA);
            if (clearingHouse.isLiquidatable(alice, ETH_PERP)) {
                uint256 freeBefore = _freeUnits(alice);
                uint256 kBefore = vault.balanceOf(liquidator, address(usdc));
                vm.prank(liquidator);
                try clearingHouse.liquidate(alice, ETH_PERP, sizeA, 0) {
                    uint256 keeperGot = vault.balanceOf(liquidator, address(usdc)) - kBefore;
                    if (keeperGot > 0) {
                        paid++;
                        if (freeBefore < owedB + keeperGot) drawnPaid++;
                        assertGe(_freeUnits(alice), owedB, "keeper paid while owedB not free");
                        if (!clearingHouse.isLiquidatable(alice, MARKET_B)) {
                            vm.recordLogs();
                            clearingHouse.settleFunding(MARKET_B, alice);
                            assertGe(_penaltyRouted(), owedB, "settleFunding did not collect owedB");
                            assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), 0, "owedB left");
                        }
                    }
                } catch {}
            }
            vm.revertToState(snap);
        }
    }

    /// @dev Inverted reproduction of the two-market path: A's keeper is never paid from B's surplus
    ///      margin unless owedB ends up free, and settleFunding on healthy B then collects it.
    function test_UnderbackedSurplusDrawFreesOwedUnits() public {
        uint256 owedB = _setupOwedB(6e18, 40e18, 1_000e18);
        (uint256 paid, uint256 drawnPaid) = _sweepA(6e18, owedB, 10e18);
        emit log_named_uint("indices paying the keeper", paid);
        emit log_named_uint("of which needed surplus margin", drawnPaid);
        assertGt(paid, 0, "keeper never paid");
    }

    /// @dev Inverted reproduction of the curing partial-liquidation path (USDC at 0.35, B slightly
    ///      below entry): whenever Call 2 cures A and pays its keeper, the episode end collects at
    ///      least owed1 for the fee router.
    function test_CuringPartialLiquidationCollectsOwedShareBeforeKeeper() public {
        (uint256 cures,) = _curingSweep(0.35e18, -40e18);
        assertGt(cures, 0, "no curing mark");
    }

    /// @dev The same with B in profit, so surplus margin can free owed1 and still pay the keeper.
    function test_CuringPartialLiquidation_SiblingProfitable() public {
        (uint256 cures, uint256 paid) = _curingSweep(0.35e18, 600e18);
        assertGt(cures, 0, "no curing mark");
        assertGt(paid, 0, "keeper never paid");
    }

    /// @dev The same with USDC at 0.6 and B in profit.
    function test_CuringPartialLiquidation_Quote060SiblingProfitable() public {
        (uint256 cures, uint256 paid) = _curingSweep(0.6e18, 600e18);
        assertGt(cures, 0, "no curing mark");
        assertGt(paid, 0, "keeper never paid");
    }

    function _curingSweep(uint256 quotePx, int256 bOffset) internal returns (uint256 cures, uint256 paid) {
        fundAndDeposit(alice, 20_000e18);
        uint256 ts = vm.getBlockTimestamp();
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, ts);
        clearingHouse.openPosition(MARKET_B, true, 30e18, 0, ts);
        uint256 excess = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        clearingHouse.withdraw(address(usdc), excess);
        vm.stopPrank();
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
        _moveMarkTo(vammB, MARKET_B, INITIAL_ETH_PRICE);

        uint256 pA = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            pA -= 10e18;
            setOraclePrice(pA);
        }
        _moveMarkTo(vamm, ETH_PERP, pA);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 1e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 owed1 = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(owed1, 0, "no owed1 after Call 1");

        uint256 entryA = clearingHouse.getPosition(alice, ETH_PERP).entryPriceX18;
        uint256 entryB = clearingHouse.getPosition(alice, MARKET_B).entryPriceX18;
        oracle.setSymbolPrice("USDC", quotePx);
        uint256 pB = uint256(int256(entryB) + bOffset);
        oracleB.setPrice(pB);
        if (bOffset > 0) _moveMarkTo(vammB, MARKET_B, pB);
        setOraclePrice(entryA - 40e18);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "A not liquidatable before Call 2");

        for (uint256 mark = entryA + 200e18; mark <= entryA + 1_400e18; mark += 25e18) {
            uint256 snap = vm.snapshotState();
            _moveMarkTo(vamm, ETH_PERP, mark);
            uint256 kBefore = vault.balanceOf(liquidator, address(usdc));
            vm.recordLogs();
            vm.prank(liquidator);
            try clearingHouse.liquidate(alice, ETH_PERP, 4e18, 0) {
                uint256 routerGot = _penaltyRouted();
                uint256 keeperGot = vault.balanceOf(liquidator, address(usdc)) - kBefore;
                bool cured = !clearingHouse.isLiquidatable(alice, ETH_PERP);
                bool open = clearingHouse.getPosition(alice, ETH_PERP).size != 0;
                if (open && cured) {
                    cures++;
                    if (keeperGot > 0) {
                        paid++;
                        assertGe(routerGot, owed1, "keeper paid before owed1");
                    }
                }
            } catch {}
            vm.revertToState(snap);
        }
        emit log_named_uint("curing marks", cures);
        emit log_named_uint("curing marks paying the keeper", paid);
    }

    /// @dev Underbacked sweep: quote prices below par times sibling surplus sizes (B's top-up), each
    ///      with A's index swept. Whenever A's keeper is paid, owedB is free collateral afterwards.
    function test_UnderbackedSweep_Quote097() public {
        _underbackedSweep(0.97e18);
    }

    function test_UnderbackedSweep_Quote085() public {
        _underbackedSweep(0.85e18);
    }

    function test_UnderbackedSweep_Quote060() public {
        _underbackedSweep(0.6e18);
    }

    function test_UnderbackedSweep_Quote035() public {
        _underbackedSweep(0.35e18);
    }

    function _underbackedSweep(uint256 quotePx) internal {
        uint256[4] memory topUps = [uint256(0), 300e18, 1_500e18, 4_000e18];
        uint256 paidTotal;
        uint256 drawnTotal;
        for (uint256 t = 0; t < topUps.length; t++) {
            uint256 snap = vm.snapshotState();
            uint256 owedB = _setupOwedB(6e18, 40e18, topUps[t]);
            oracle.setSymbolPrice("USDC", quotePx);
            (uint256 paid, uint256 drawnPaid) = _sweepA(6e18, owedB, 30e18);
            paidTotal += paid;
            drawnTotal += drawnPaid;
            vm.revertToState(snap);
        }
        emit log_named_uint("liquidations paying the keeper", paidTotal);
        emit log_named_uint("of which needed surplus margin", drawnTotal);
    }
}
