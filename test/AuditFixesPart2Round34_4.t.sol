// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {Vm} from "forge-std/Vm.sol";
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
