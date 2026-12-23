// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Alice holds a long on ETH and a long on a zero-fee market Z, both on the same quote token. A
/// capped liquidation of the ETH long leaves the protocol's half of its penalty owed. The long then turns
/// healthy but pays funding, and alice's settlement debits a day of it at once. Funding is charged only
/// up to the position's margin plus the free collateral net of the owed share, the rest staying as
/// funding debt. The owed share is left untouched and no bad debt is recorded; the health check applies the
/// same cap, so the long carries funding debt, stays liquidatable and its episode stays open.
contract AuditFixesPart2Review4eTest is BaseTest {
    bytes32 internal constant MARKET_Z = keccak256("Z-PERP");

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

    function test_FundingCannotSpendOwedPenaltyShare() public {
        // one capped liquidation call: the protocol's half stays owed
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(owed, 0, "nothing owed");
        assertGt(_free(), owed, "owed share not in free collateral");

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
        assertEq(clearingHouse.getPosition(alice, MARKET_Z).size, 0, "Z still open");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "ETH episode ended by the Z close");

        // a keeper settles the ETH market hourly, so alice's settlement debits three days of funding at once
        address keeper = makeAddr("funding keeper");
        for (uint256 i = 0; i < 71; ++i) {
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            clearingHouse.settleFunding(ETH_PERP, keeper);
        }

        uint256 badDebtBefore = clearingHouse.totalBadDebt();
        uint256 routerBefore = usdc.balanceOf(address(feeRouter)) + insuranceFund.totalReceived();
        clearingHouse.settleFunding(ETH_PERP, alice);

        // the funding debit left the owed share alone, and the part of the funding it could not pay stays as
        // funding debt: the long is liquidatable, so the episode stays open with its owed share kept
        assertGt(getPosition(alice).fundingDebt, 0, "funding fully paid: the cap never bound");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "episode ended with funding debt");
        assertGe(getCollateralBalance(alice), owed, "owed share spent by funding");
        assertTrue(isLiquidatable(alice), "long with funding debt not liquidatable");
        assertEq(clearingHouse.totalBadDebt(), badDebtBefore, "owed share recorded as bad debt");
        assertEq(
            usdc.balanceOf(address(feeRouter)) + insuranceFund.totalReceived(),
            routerBefore,
            "owed share routed while the episode is open"
        );
    }
}
