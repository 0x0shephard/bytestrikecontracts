// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Vm} from "forge-std/Vm.sol";

abstract contract Round36Finding4bBase is BaseTest {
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
        vm.roll(block.number + 1);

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
        vm.roll(block.number + 1);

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
    // A held before (as the top-up rebases it when the account is underbacked at par), the value
    // the top-up added and the penalty routed by the call.
    function _topUpA(uint256 start) internal returns (uint256 amount) {
        marginBefore = rebasedMargin(alice, _margin(ETH_PERP), _bal());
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

}

// An underbacked account (quote token at 0.80) with two positions on it, A and B, each owing a
// protocol share. B is healthy without surplus margin. The owner cures A with depositMargin, which
// keeps all of its margin because an open position's share is collected from free collateral only.
// A full close of A beside B then reverts with PenaltyShareNotCovered while the margin it releases
// is needed to back B, and goes through, collecting A's share in full, once the account deposits or
// closes B first. At par the top-up's episode end pays A's share from free collateral at once.
contract Round36Finding4bTest is Round36Finding4bBase {
    bytes4 internal constant NOT_COVERED = bytes4(keccak256("PenaltyShareNotCovered()"));

    function _cureAt(uint256 quotePrice) internal {
        setQuoteMarginValue(quotePrice);
        _bEdge();
        _topUpA(2_000e18);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "A not cured");
        assertEq(_margin(ETH_PERP), marginBefore + addedValue, "top-up lost margin");
    }

    function _closeA() internal returns (uint256 got) {
        uint128 size = uint128(uint256(clearingHouse.getPosition(alice, ETH_PERP).size));
        vm.recordLogs();
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, size, 0, vm.getBlockTimestamp());
        got = _penaltyRouted(vm.getRecordedLogs());
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A not closed");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "A share left owed");
    }

    function test_UnderbackedFullCloseRevertsUntilTheAccountDeposits() public {
        _cureAt(0.8e18);
        assertEq(routed, 0, "underbacked top-up collected a share");
        // #4 BCB-L18 multi-pass _releaseReserved now releases all genuine surplus on B instead of
        // halting on phantom unbacked margin; move A's exit mark down so closing A genuinely leaves
        // insufficient surplus above B's maintenance to cover owedA + owedB until Alice deposits.
        _moveMarkTo(vamm, ETH_PERP, indexA - 120e18);
        uint128 size = uint128(uint256(clearingHouse.getPosition(alice, ETH_PERP).size));
        vm.prank(alice);
        vm.expectRevert(NOT_COVERED);
        clearingHouse.closePosition(ETH_PERP, size, 0, vm.getBlockTimestamp());
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owedA, "share of A changed");

        vm.prank(alice);
        clearingHouse.deposit(address(usdc), 5_000e18);
        uint256 got = _closeA();
        assertGe(got, owedA, "share of A not collected in full");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), owedB, "share of B changed");
    }

    function test_UnderbackedFullCloseGoesThroughAfterClosingTheSibling() public {
        _cureAt(0.8e18);
        assertEq(routed, 0, "underbacked top-up collected a share");
        uint128 sizeB = uint128(uint256(clearingHouse.getPosition(alice, MARKET_B).size));
        vm.recordLogs();
        vm.prank(alice);
        clearingHouse.closePosition(MARKET_B, sizeB, 0, vm.getBlockTimestamp());
        uint256 gotB = _penaltyRouted(vm.getRecordedLogs());
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), 0, "B share left owed");
        assertGe(gotB, owedB, "share of B not collected in full");
        uint256 got = _closeA();
        assertGe(got, owedA, "share of A not collected in full");
    }

    // At par the free collateral pays A's share when the top-up ends the episode, the top-up keeps
    // all of its margin, and the full close then goes through with nothing left to collect.
    function test_FullCloseAtParCollectsTheShare() public {
        _cureAt(1e18);
        assertGe(routed, owedA, "share of A not collected from free collateral");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "A share left owed");
        _closeA();
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), owedB, "share of B changed");
    }
}
