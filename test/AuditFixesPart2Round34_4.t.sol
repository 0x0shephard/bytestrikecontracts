// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {Vm} from "forge-std/Vm.sol";
import {Round34Finding1Base} from "./AuditFixesPart2Round34_1.t.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @dev Alice holds ETH_PERP (A) beside a profitable same-quote sibling MARKET_B (B). Call 1 partially
///      liquidates A and books owed1; Call 2 closes A in full at a loss that leaves free collateral
///      below owed1 while B still holds surplus margin. The keeper of Call 2 is paid only after owed1:
///      the surplus margin released goes to owed1 first, so the router receives owed1 (or everything
///      the room allows) before the keeper receives anything.
contract Round34Finding4Test is BaseTest {
    bytes32 internal constant MARKET_B = keccak256("ETH-B-PERP");
    uint128 internal constant SIZE_A = 13e18;
    uint128 internal constant SIZE_B = 10e18;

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
            marketId, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0, block.timestamp
        );
    }

    /// @dev Units of liquidation penalty share the fee router received in the recorded logs
    ///      (FeeRouter.LiquidationPenaltyRouted totalAmount): the insurance fund's own payouts in the
    ///      same call do not net against it.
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

    /// @dev Opens A and B (B topped up by `addB`), withdraws the free collateral, moves B's index to
    ///      `pB`, and runs Call 1 (a capped partial liquidation of A that books owed1). Then, over
    ///      every Call 2 index that closes A in full and pays the keeper anything, the router has
    ///      received all of owed1 first. Returns how many such indexes were reached.
    function _sweep(uint256 addB, uint256 pB) internal returns (uint256 paidKeeper) {
        fundAndDeposit(alice, 10_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE_A, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, SIZE_B, 0, block.timestamp);
        if (addB != 0) clearingHouse.addMargin(MARKET_B, addB);
        uint256 excess = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        clearingHouse.withdraw(address(usdc), excess);
        vm.stopPrank();
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
        _moveMarkTo(vammB, MARKET_B, INITIAL_ETH_PRICE);
        oracleB.setPrice(pB);
        _moveMarkTo(vammB, MARKET_B, pB);

        uint256 p = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            p -= 10e18;
            setOraclePrice(p);
        }
        _moveMarkTo(vamm, ETH_PERP, p);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, SIZE_A, 0);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 rem = uint256(clearingHouse.getPosition(alice, ETH_PERP).size);
        uint256 owed1 = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(rem, 0, "A closed in Call 1");
        assertGt(owed1, 0, "no owed share after Call 1");

        for (uint256 p2 = p - 5e18; p2 >= 1_000e18; p2 -= 5e18) {
            uint256 snap = vm.snapshotState();
            setOraclePrice(p2);
            _moveMarkTo(vamm, ETH_PERP, p2);
            uint256 kBefore = vault.balanceOf(liquidator, address(usdc));
            vm.recordLogs();
            vm.prank(liquidator);
            clearingHouse.liquidate(alice, ETH_PERP, uint128(rem), 0);
            vm.roll(vm.getBlockNumber() + 1);
            uint256 toRouter = _penaltyRouted();
            uint256 toKeeper = vault.balanceOf(liquidator, address(usdc)) - kBefore;
            if (clearingHouse.getPosition(alice, ETH_PERP).size == 0) {
                assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "owed kept");
                if (toKeeper > 0) {
                    paidKeeper++;
                    assertGe(toRouter, owed1, "keeper paid before owed1");
                }
            }
            vm.revertToState(snap);
        }
    }

    /// @dev Inverted reproduction (B profitable, no top-up: e.g. Call 2 at index 1545 used to pay the
    ///      keeper 31.8 USDC while the router received 142.8 of owed1 = 149.2 USDC).
    function test_KeeperDoesNotTakeEarlierOwedShare_SiblingProfitable() public {
        assertGt(_sweep(0, 3_000e18), 0, "keeper never paid");
    }

    /// @dev The same with B flat (its loss room nonzero) and with B topped up.
    function test_KeeperDoesNotTakeEarlierOwedShare_SiblingFlat() public {
        assertGt(_sweep(0, INITIAL_ETH_PRICE), 0, "keeper never paid");
    }

    function test_KeeperDoesNotTakeEarlierOwedShare_SiblingToppedUp() public {
        assertGt(_sweep(500e18, 2_200e18), 0, "keeper never paid");
    }

    /// @dev The reviewed scenario (B topped up by 1,500 USDC and profitable): the router receives
    ///      owed1 whenever the keeper is paid (counting the treasury half the router holds).
    function test_KeeperDoesNotTakeEarlierOwedShare_Reviewed() public {
        assertGt(_sweep(1_500e18, 3_000e18), 0, "keeper never paid");
    }
}

/// @dev A keeper (or another market's router) paid from surplus margin while a sibling's owed units are
///      not all free collateral: the surplus drawn goes to those units first, so after the payment
///      they are free collateral (balance above the reserved margin) and the sibling's own episode
///      end or close can collect them, instead of backing another position's margin.
contract Round34Finding4DeficitDrawTest is Round34Finding1Base {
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

    function test_OwedUnitsFreedBeforeKeeperPaidFromSurplus() public {
        uint256 paid;
        for (uint256 pA = INITIAL_ETH_PRICE - 50e18; pA >= 800e18; pA -= 10e18) {
            uint256 snap = vm.snapshotState();
            setOraclePrice(pA);
            _moveMarkTo(vamm, ETH_PERP, pA);
            if (clearingHouse.isLiquidatable(alice, ETH_PERP)) {
                uint256 kBefore = vault.balanceOf(liquidator, address(usdc));
                vm.prank(liquidator);
                clearingHouse.liquidate(alice, ETH_PERP, SIZE_A, 0);
                vm.roll(vm.getBlockNumber() + 1);
                if (vault.balanceOf(liquidator, address(usdc)) > kBefore) {
                    paid++;
                    // USDC at par, no haircut: free collateral is balance less reserved margin
                    uint256 bal = vault.balanceOf(alice, address(usdc));
                    uint256 reserved = clearingHouse._totalReservedMargin(alice);
                    assertGe(bal, reserved + owedB, "owed units back margin after keeper paid");
                }
            }
            vm.revertToState(snap);
        }
        assertGt(paid, 0, "keeper never paid");
    }
}

/// @dev Gas of a closing liquidation of a position that already owes a share, beside four profitable
///      same-quote siblings, with no free collateral (every payment walks the siblings' surplus
///      margin), measured cold (vm.cool) as a keeper pays it on chain.
contract Round34Finding4ClosingGasTest is Round34Finding1Base {
    uint256 internal constant SIBLINGS = 4;
    uint256 internal constant COLD_BOUND = 1_500_000;
    MockOracle[SIBLINGS] internal sibOracle;
    vAMM[SIBLINGS] internal sibAmm;
    bytes32[SIBLINGS] internal sibId;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        for (uint256 i; i < SIBLINGS; i++) {
            sibId[i] = keccak256(abi.encode("R34SIB", i));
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
            sibAmm[i] = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
            sibAmm[i].setRegistry(address(marketRegistry));
            marketRegistry.addMarket(
                IMarketRegistry.AddMarketConfig({
                    marketId: sibId[i],
                    vamm: address(sibAmm[i]),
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
            vm.cool(address(sibAmm[i]));
            vm.cool(address(sibOracle[i]));
        }
    }

    /// @dev Books an owed share on alice's ETH_PERP with a capped partial liquidation; returns the
    ///      index reached and the remaining size.
    function _bookOwed() internal returns (uint256 p, uint128 rest) {
        fundAndDeposit(alice, 100_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        for (uint256 i; i < SIBLINGS; i++) {
            clearingHouse.openPosition(sibId[i], true, 1e18, 0, block.timestamp);
        }
        uint256 excess = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        clearingHouse.withdraw(address(usdc), excess);
        vm.stopPrank();
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
        for (uint256 i; i < SIBLINGS; i++) {
            _moveMarkTo(sibAmm[i], sibId[i], INITIAL_ETH_PRICE);
            sibOracle[i].setPrice(2_030e18);
            _moveMarkTo(sibAmm[i], sibId[i], 2_030e18);
        }
        p = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            p -= 5e18;
            setOraclePrice(p);
        }
        bool booked;
        for (uint256 i; i < 80 && !booked; i++) {
            _moveMarkTo(vamm, ETH_PERP, p);
            uint256 snap = vm.snapshotState();
            vm.prank(liquidator);
            try clearingHouse.liquidate(alice, ETH_PERP, 3e18, 0) {
                vm.roll(vm.getBlockNumber() + 1);
                if (
                    clearingHouse.isLiquidatable(alice, ETH_PERP)
                        && clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP) != 0
                ) booked = true;
            } catch {}
            if (!booked) {
                vm.revertToState(snap);
                p -= 2e18;
                setOraclePrice(p);
            }
        }
        assertTrue(booked, "no owed share");
        rest = uint128(uint256(clearingHouse.getPosition(alice, ETH_PERP).size));
    }

    /// @dev Worst warm gas over the closing indexes, and the cold gas at that index.
    function test_ClosingLiquidationOwingShareGas() public {
        (uint256 p, uint128 rest) = _bookOwed();
        uint256 maxGas;
        uint256 worst;
        for (uint256 p2 = p; p2 + 300e18 > p && p2 > 1000e18; p2 -= 3e18) {
            uint256 snap = vm.snapshotState();
            setOraclePrice(p2);
            _moveMarkTo(vamm, ETH_PERP, p2);
            vm.prank(liquidator);
            uint256 g = gasleft();
            try clearingHouse.liquidate(alice, ETH_PERP, rest, 0) {
                uint256 used = g - gasleft();
                if (clearingHouse.getPosition(alice, ETH_PERP).size == 0 && used > maxGas) {
                    maxGas = used;
                    worst = p2;
                }
            } catch {}
            vm.revertToState(snap);
        }
        assertGt(worst, 0, "no closing index");
        emit log_named_uint("max warm closing liquidation gas", maxGas);

        setOraclePrice(worst);
        _moveMarkTo(vamm, ETH_PERP, worst);
        _coolAll();
        vm.prank(liquidator);
        uint256 g0 = gasleft();
        clearingHouse.liquidate(alice, ETH_PERP, rest, 0);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 cold = g0 - gasleft();
        emit log_named_uint("cold closing liquidation gas", cold);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "not closed");
        assertLt(cold, COLD_BOUND, "cold closing liquidation gas");
    }
}
