// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice A capped liquidation leaves the protocol's half of its penalty owed on alice's ETH long. The long
/// turns healthy but pays funding, and her settlement charges it against free collateral net of the owed
/// share, carrying the rest as funding debt. The health check replays the same debit with the owed share
/// kept out of free collateral, so the position reads as liquidatable and its episode stays open: the
/// running penalty total and the owed share are kept, and the next liquidation charges only what is left
/// of the episode's penaltyCap.
contract AuditFixesPart2Review4fTest is BaseTest {
    bytes32 internal constant MARKET_Z = keccak256("Z-PERP");

    // the README's example penaltyCap, "Maximum penalty in USD per liquidatable episode"
    uint256 internal constant CAP = 1_000e18;
    uint128 internal constant ALICE_SIZE = 50e18;
    uint128 internal constant ALICE_Z_SIZE = 10e18;
    uint256 internal constant INDEX = 1_920e18;
    // free collateral alice keeps next to her positions before the ETH index falls
    uint256 internal constant SPARE = 300e18;

    MockOracle internal oracleZ;

    function setUp() public override {
        super.setUp();

        vm.startPrank(admin);
        clearingHouse.setRiskParams(
            ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        oracleZ = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(oracleZ),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        vAMM vammZ = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        vammZ.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: MARKET_Z,
                vamm: address(vammZ),
                oracle: address(oracleZ),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(
            MARKET_Z, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();

        fundAndDeposit(bob, 2_000_000e18);

        // alice opens a 50 ETH long and a 10 unit long on Z, and keeps SPARE of free collateral
        fundAndDeposit(alice, 20_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, ALICE_SIZE, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_Z, true, ALICE_Z_SIZE, 0, block.timestamp);
        vm.stopPrank();
        uint256 excess = _free() - SPARE;
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), excess);
        assertEq(_free(), SPARE, "spare");

        // the ETH index falls and bob's short brings the ETH mark to it
        setOraclePrice(INDEX);
        (uint256 x, uint256 y) = getReserves();
        uint256 xTarget = _sqrtBase((x * y / INDEX) * 1e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, uint128(xTarget - x), 0, block.timestamp);
        assertTrue(isLiquidatable(alice), "ETH long not liquidatable");
    }

    // value of alice's vault balance above her reserved margin (USDC at par, no haircut)
    function _free() internal view returns (uint256) {
        uint256 bal = getCollateralBalance(alice);
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        return bal > reserved ? bal - reserved : 0;
    }

    // penalty and insurance payout summed over the LiquidationExecuted events in `logs`
    function _liquidationTotals(Vm.Log[] memory logs) internal view returns (uint256 penalty, uint256 insurance) {
        for (uint256 i = 0; i < logs.length; i++) {
            Vm.Log memory l = logs[i];
            if (l.emitter != address(clearingHouse) || l.topics.length == 0) continue;
            if (l.topics[0] != IClearingHouse.LiquidationExecuted.selector) continue;
            (,, uint256 p,,, uint256 ins) = abi.decode(l.data, (uint128, uint256, uint256, uint256, uint256, uint256));
            penalty += p;
            insurance += ins;
        }
    }

    function test_FundingDebtKeepsPenaltyEpisodeOpen() public {
        // one capped liquidation call: the protocol's half stays owed and the long stays liquidatable
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 firstCharged = getPosition(alice).liquidationPenaltyCharged;
        uint256 owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(firstCharged, 0, "nothing charged");
        assertGt(owed, 0, "nothing owed");
        assertNotEq(getPosition(alice).size, 0, "closed");

        // bob buys ETH and carol sells less: the mark and index both rise above alice's entry, keeping her
        // long healthy, but the mark stays above the index so the long pays funding
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 200e18, 0, block.timestamp);
        address carol = makeAddr("carol");
        fundAndDeposit(carol, 100_000e18);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 20e18, 0, block.timestamp);
        setOraclePrice(2_500e18);
        assertGt(vamm.getMarkPrice(), 2_500e18, "long does not pay funding");
        assertFalse(isLiquidatable(alice), "ETH long liquidatable");

        // alice closes Z; the ETH episode stays open
        vm.prank(alice);
        clearingHouse.closePosition(MARKET_Z, ALICE_Z_SIZE, 0, block.timestamp);
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "ETH episode ended by the Z close");

        // a keeper settles the ETH market hourly, so alice's settlement debits three days of funding at once
        address keeper = makeAddr("funding keeper");
        for (uint256 i = 0; i < 71; ++i) {
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            clearingHouse.settleFunding(ETH_PERP, keeper);
        }
        // the health check keeps the owed share out of the collateral that can pay this funding
        assertTrue(isLiquidatable(alice), "funding debt not seen by the health check");

        uint256 badDebtBefore = clearingHouse.totalBadDebt();
        uint256 routedBefore = usdc.balanceOf(address(feeRouter)) + insuranceFund.totalReceived();
        clearingHouse.settleFunding(ETH_PERP, alice);

        // the settlement leaves funding debt, so the episode stays open: the running total and the owed
        // share are kept, nothing is routed and no bad debt is recorded
        IClearingHouse.PositionView memory p = getPosition(alice);
        assertGt(p.fundingDebt, 0, "no funding debt");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "episode ended with funding debt");
        assertEq(p.liquidationPenaltyCharged, firstCharged, "running total reset");
        assertEq(clearingHouse.totalBadDebt(), badDebtBefore, "bad debt recorded");
        assertEq(usdc.balanceOf(address(feeRouter)) + insuranceFund.totalReceived(), routedBefore, "owed share routed");
        assertTrue(isLiquidatable(alice), "long not liquidatable with funding debt");

        // the next liquidation continues the same episode: its penalty is bounded by what is left of the cap
        vm.recordLogs();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, uint128(uint256(p.size)), 0);
        vm.roll(vm.getBlockNumber() + 1);
        (uint256 secondPenalty,) = _liquidationTotals(vm.getRecordedLogs());
        assertLe(secondPenalty, CAP - firstCharged, "second call beyond the episode's cap");
        assertLe(firstCharged + secondPenalty, CAP, "total beyond penaltyCap");
        assertEq(clearingHouse.totalBadDebt(), badDebtBefore, "bad debt recorded by the liquidation");
    }
}
