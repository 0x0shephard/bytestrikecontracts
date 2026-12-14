// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Regression for finding 61 (mitigation review): alice holds three USDC longs, opened in the
/// order S, ETH and C. The S and ETH longs are in profit and pay funding past their margins, and her free
/// collateral covers both pending debits. Then the S index feed goes stale, and funding settlement skips S
/// while its index is down. The health check leaves S out of its replay as the settlement does, so the
/// ETH long does not read liquidatable while settling it would pay its whole debit, and a top-up of the
/// healthy C long goes through.
contract AuditFixesPart2Review61bTest is BaseTest {
    // what a CuOracleAdapter past its maxAge reverts with, as in the client's index outage tests
    bytes4 internal constant PRICE_STALE = bytes4(keccak256("CuOracleAdapter_PriceStale()"));
    bytes32 internal constant MARKET_S = keccak256("S-PERP");
    bytes32 internal constant MARKET_C = keccak256("C-PERP");
    // both indices end between alice's entry and the mark: her longs are in profit and pay funding
    uint256 internal constant INDEX = 2_300e18;

    MockOracle internal oracleS;
    MockOracle internal oracleC;
    vAMM internal vammS;
    address internal carol;
    address internal keeper;

    function setUp() public override {
        super.setUp();
        carol = makeAddr("carol");
        keeper = makeAddr("funding keeper");
        (oracleS, vammS) = _addMarket(MARKET_S);
        (oracleC,) = _addMarket(MARKET_C);

        // alice opens S first, then the ETH target, then C, and keeps no free collateral
        fundAndDeposit(alice, 1_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(MARKET_S, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_C, true, 1e18, 0, block.timestamp);
        vm.stopPrank();
        uint256 free = _free();
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), free);
        assertEq(_free(), 0, "free collateral left");

        // the S and ETH indices rise above alice's entries, bob pushes both marks above the indices and
        // carol takes a small short on each, so longs pay funding there; C has no short and accrues none
        oracleS.setPrice(INDEX);
        setOraclePrice(INDEX);
        fundAndDeposit(bob, 100_000e18);
        fundAndDeposit(carol, 10_000e18);
        vm.startPrank(bob);
        clearingHouse.openPosition(MARKET_S, true, 100e18, 0, block.timestamp);
        clearingHouse.openPosition(ETH_PERP, true, 100e18, 0, block.timestamp);
        vm.stopPrank();
        vm.startPrank(carol);
        clearingHouse.openPosition(MARKET_S, false, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);
        vm.stopPrank();
        _poke();
        assertGt(vammS.getMarkPrice(), INDEX, "S longs do not pay funding");
        assertGt(vamm.getMarkPrice(), INDEX, "ETH longs do not pay funding");
    }

    function _addMarket(bytes32 marketId) internal returns (MockOracle o, vAMM v) {
        vm.startPrank(admin);
        o = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(o),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        v = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        v.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: marketId,
                vamm: address(v),
                oracle: address(o),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(
            marketId, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
    }

    // a keeper with no position settles the S and ETH markets, which only moves their funding clocks
    function _poke() internal {
        clearingHouse.settleFunding(MARKET_S, keeper);
        clearingHouse.settleFunding(ETH_PERP, keeper);
    }

    function _warpAndPoke() internal {
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _poke();
    }

    function _margin(bytes32 marketId) internal view returns (uint256) {
        return clearingHouse.getPosition(alice, marketId).margin;
    }

    // value of alice's balance above her reserved margin (USDC at par, no haircut, nothing owed)
    function _free() internal view returns (uint256) {
        return getCollateralBalance(alice) - clearingHouse._totalReservedMargin(alice);
    }

    // a long's pending funding debit, as ClearingHouseLogicBase._pendingFunding computes it (no
    // holding fee is set), read in a block in which the keeper has just poked the market
    function _debit(bytes32 marketId, vAMM v) internal view returns (uint256) {
        IClearingHouse.PositionView memory p = clearingHouse.getPosition(alice, marketId);
        uint256 payDelta = v.currentCumulativeLongPayPerUnitX18() - p.lastFundingPayIndex;
        uint256 receiveDelta = v.currentCumulativeLongReceivePerUnitX18() - p.lastFundingReceiveIndex;
        if (payDelta <= receiveDelta) return p.fundingDebt;
        return Calculations.mulDivRoundingUp(payDelta - receiveDelta, uint256(p.size), 1e18) + p.fundingDebt;
    }

    function test_StaleIndexSiblingDoesNotFlagHealthyPosition() public {
        uint256 mS = _margin(MARKET_S);
        uint256 mT = _margin(ETH_PERP);

        // funding accrues until the S debit is half again its margin
        for (uint256 h; _debit(MARKET_S, vammS) < mS * 3 / 2; ++h) {
            assertLt(h, 200, "funding too slow");
            _warpAndPoke();
        }
        uint256 x = _debit(MARKET_S, vammS) - mS;
        uint256 dT0 = _debit(ETH_PERP, vamm);
        assertGt(dT0, mT, "ETH debit within its margin");
        uint256 y0 = dT0 - mT;

        // alice deposits enough free collateral for both debits, with a cushion of a quarter of the
        // S debit beyond its margin
        fundAndDeposit(alice, x + y0 + x / 4);
        uint256 free = _free();
        assertEq(free, x + y0 + x / 4, "free collateral");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_S), "S liquidatable before the outage");
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "ETH liquidatable before the outage");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_C), "C liquidatable before the outage");

        // the S index feed goes stale; the quote-token price stays readable
        vm.mockCallRevert(address(oracleS), abi.encodeWithSignature("getPrice()"), abi.encodeWithSelector(PRICE_STALE));
        uint256 dS = _debit(MARKET_S, vammS);

        // the ETH long keeps paying funding while S's debit is frozen, past the point where spending the
        // free collateral on S's debit first would leave the ETH debit unpaid; it never reads liquidatable
        for (uint256 h; _debit(ETH_PERP, vamm) <= mT + free - x; ++h) {
            assertLt(h, 48, "ETH debit too slow");
            _warpAndPoke();
            assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "ETH long flagged during the S outage");
        }
        assertEq(_debit(MARKET_S, vammS), dS, "S debit moved during the outage");
        uint256 dT = _debit(ETH_PERP, vamm);

        // settlement skips S, so the ETH debit fits in its margin plus the free collateral
        assertLe(dT, mT + free, "free collateral does not cover the ETH debit");
        assertGt(dT, mT + free - x, "ETH debit fits after S's debit");
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "ETH long liquidatable");

        // a top-up of the healthy C long goes through before anyone settles the ETH long
        // (the top-up itself settles her positions on the quote token, so the debit is measured from here)
        uint256 topUp = 1e18;
        uint256 mC = _margin(MARKET_C);
        uint256 balBefore = getCollateralBalance(alice);
        vm.prank(alice);
        clearingHouse.addMargin(MARKET_C, topUp);
        assertEq(_margin(MARKET_C), mC + topUp, "top-up not added");

        // a keeper's liquidation is refused, as the view said
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.NotLiquidatable.selector);
        clearingHouse.liquidate(alice, ETH_PERP, 1e18, 0);

        // settling now skips S and pays the whole ETH debit, leaving no funding debt, as the view replayed
        IClearingHouse.PositionView memory sBefore = clearingHouse.getPosition(alice, MARKET_S);
        vm.prank(keeper);
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(balBefore - getCollateralBalance(alice), dT, "ETH debit not paid in full");
        assertEq(getPosition(alice).fundingDebt, 0, "ETH long carries funding debt");
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "ETH long liquidatable after settling");
        IClearingHouse.PositionView memory sAfter = clearingHouse.getPosition(alice, MARKET_S);
        assertEq(sAfter.lastFundingPayIndex, sBefore.lastFundingPayIndex, "S settled during its outage");
        assertEq(sAfter.margin, sBefore.margin, "S margin charged during its outage");
        assertEq(sAfter.fundingDebt, 0, "S carries funding debt");
        assertEq(_debit(MARKET_S, vammS), dS, "S debit no longer pending");
    }
}
