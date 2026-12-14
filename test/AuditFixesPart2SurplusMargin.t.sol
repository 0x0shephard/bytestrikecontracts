// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {vAMM} from "../src/vAMM.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Finding 12: a liquidation collects the penalty from margin parked on the account's other
/// healthy positions above their maintenance and penalty floor before the insurance fund pays.
contract AuditFixesPart2SurplusMarginTest is BaseTest {
    bytes32 internal constant MARKET_B = keccak256("B-PERP");
    vAMM internal vammB;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        vAMM impl = new vAMM();
        bytes memory initData = abi.encodeWithSelector(
            vAMM.initialize.selector,
            address(clearingHouse),
            address(oracle),
            INITIAL_ETH_PRICE,
            INITIAL_BASE_RESERVE,
            LIQUIDITY_INDEX,
            VAMM_FEE_BPS,
            FUNDING_MAX_BPS_PER_HOUR,
            FUNDING_K
        );
        vammB = vAMM(address(new ERC1967Proxy(address(impl), initData)));
        vammB.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: MARKET_B,
                vamm: address(vammB),
                oracle: address(oracle),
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

    function _trackedInsurance() internal view returns (uint256) {
        return insuranceFund.totalReceived() - insuranceFund.totalPaid();
    }

    function _freeCollateral(address user) internal view returns (uint256) {
        return getCollateralBalance(user) - clearingHouse._totalReservedMargin(user);
    }

    /// @dev Alice: a long in ETH_PERP at the initial margin and a healthy short in B. With
    /// `parkSpare` her spare collateral is moved into B's margin, otherwise it is withdrawn. Bob then
    /// pushes ETH_PERP's mark down and the index follows, so the long is liquidated at a loss.
    function _setUp(uint128 sizeB, bool parkSpare) internal {
        fundAndDeposit(alice, 10_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, false, sizeB, 0, block.timestamp);
        if (parkSpare) clearingHouse.addMargin(MARKET_B, _freeCollateral(alice));
        else clearingHouse.withdraw(address(usdc), _freeCollateral(alice));
        vm.stopPrank();
        assertEq(_freeCollateral(alice), 0, "free collateral left");

        fundAndDeposit(bob, 100_000e18);
        vm.prank(bob);
        // Pushed deep enough that the long's liquidation loss, which its larger opening margin
        // (initial margin plus its own loss at the index) absorbs, still leaves it short of the penalty.
        clearingHouse.openPosition(ETH_PERP, false, 30e18, 0, block.timestamp);
        setOraclePrice(INDEX);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "A not liquidatable");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B liquidatable");
    }

    // Index after the drop. The long's open reserved its own loss at the index on top of the
    // initial margin, so the index falls below the 1,950 that liquidated a long holding only the
    // initial margin.
    uint256 internal constant INDEX = 1_900e18;
    // 1.5% of 10 ETH at the index, half to the liquidator and half to the fee router
    uint256 internal constant PENALTY = 10 * INDEX * LIQUIDATION_PENALTY_BPS / 10_000;

    function test_Finding12_penaltyDrawnFromSurplusMarginOnOtherPosition() public {
        _setUp(10e18, true);
        uint256 marginB = clearingHouse.getPosition(alice, MARKET_B).margin;
        uint256 badDebtBefore = clearingHouse.totalBadDebt();

        liquidateFully(alice, ETH_PERP, bob);

        // The account pays the whole penalty: the liquidator is paid in the vault, not by the fund.
        // (each liquidation call rounds its incentive up by at most 1 wei)
        assertApproxEqAbs(vault.balanceOf(liquidator, address(usdc)), PENALTY / 2, 2, "incentive not collected");
        assertEq(usdc.balanceOf(liquidator), 0, "insurance paid the liquidator");
        assertEq(clearingHouse.totalBadDebt(), badDebtBefore, "protocol share written off");

        // B gave up surplus margin and stays healthy.
        uint256 marginBAfter = clearingHouse.getPosition(alice, MARKET_B).margin;
        assertLt(marginBAfter, marginB, "B margin untouched");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B left liquidatable");
        assertGe(getCollateralBalance(alice), clearingHouse._totalReservedMargin(alice), "reserved margin unbacked");
    }

    function test_Finding12_drawStopsAtPenaltyFloor() public {
        _setUp(1e18, false);
        uint256 marginB = clearingHouse.getPosition(alice, MARKET_B).margin;
        // B's own penalty floor: 1.5% of 1 ETH at the index.
        uint256 floorB = INDEX * LIQUIDATION_PENALTY_BPS / 10_000;
        assertLt(marginB - floorB, PENALTY, "test setup: B surplus covers the whole penalty");

        liquidateFully(alice, ETH_PERP, bob);

        assertEq(clearingHouse.getPosition(alice, MARKET_B).margin, floorB, "B drawn below its penalty floor");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B left liquidatable");
    }

    function test_Finding12_unreadableOracleSkipsMarket() public {
        _setUp(10e18, true);
        uint256 marginB = clearingHouse.getPosition(alice, MARKET_B).margin;
        // B's index reverts only inside the surplus draw (A and B share the mock oracle, so mock B's
        // registry entry to point at a reverting oracle).
        address badOracle = makeAddr("badOracle");
        vm.etch(badOracle, hex"60006000fd"); // revert(0, 0)
        IMarketRegistry.Market memory mb = marketRegistry.getMarket(MARKET_B);
        mb.oracle = badOracle;
        vm.mockCall(
            address(marketRegistry), abi.encodeCall(IMarketRegistry.getMarket, (MARKET_B)), abi.encode(mb)
        );

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        assertEq(clearingHouse.getPosition(alice, MARKET_B).margin, marginB, "unreadable market drawn");
    }

    /// @dev Finding 5 (follow-up): a partial liquidation whose slice loss leaves too little released
    /// margin to pay the penalty used to cut the remaining position's margin before surplus margin on
    /// the account's other positions was drawn, so the remainder's ratio worsened and the call
    /// reverted with MustLiquidateMore although B held ample surplus.
    function test_Finding5_partialLiquidationDrawsSurplusBeforeCuttingRemainder() public {
        fundAndDeposit(alice, 10_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, false, 10e18, 0, block.timestamp);
        clearingHouse.addMargin(MARKET_B, _freeCollateral(alice));
        vm.stopPrank();
        assertEq(_freeCollateral(alice), 0, "free collateral left");

        // bob's short brings ETH_PERP's mark to 1,920 and the index follows (low enough that the
        // released slice margin, which includes the open's own loss at the index, falls short of
        // the penalty)
        uint256 target = 1_920e18;
        fundAndDeposit(bob, 500_000e18);
        (uint256 x, uint256 y) = getReserves();
        uint256 xTarget = _sqrtBase((x * y / target) * 1e18);
        openWithMargin(bob, ETH_PERP, false, uint128(xTarget - x), 0, 300_000e18);
        setOraclePrice(target);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "A not liquidatable");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B liquidatable");

        uint256 marginA = clearingHouse.getPosition(alice, ETH_PERP).margin;
        uint256 marginB = clearingHouse.getPosition(alice, MARKET_B).margin;
        uint256 badDebtBefore = clearingHouse.totalBadDebt();

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 5e18, 0);

        // the requested half was filled, the remainder kept its proportional margin, and B's surplus
        // paid the part of the penalty the released slice margin could not
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 5e18, "fill capped or clamped");
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).margin, marginA - marginA / 2, "remainder margin cut");
        assertLt(clearingHouse.getPosition(alice, MARKET_B).margin, marginB, "B margin untouched");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B left liquidatable");
        assertEq(clearingHouse.totalBadDebt(), badDebtBefore, "penalty written off");
        assertGe(getCollateralBalance(alice), clearingHouse._totalReservedMargin(alice), "reserved margin unbacked");
    }
}
