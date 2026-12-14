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

/// @notice Regression for finding 59 (mitigation review): alice holds an ETH long in profit that pays
/// funding, a healthy long on a second USDC market Z, and free collateral, all at par (no haircut, no owed
/// penalty shares, no holding fee). Once the ETH long's pending funding debit passes its margin, a
/// settlement pays it from the margin and then from the free collateral, floors the margin at zero and
/// leaves no funding debt, so the long is healthy on its profit alone. The health check reads the equity
/// that settlement leaves, so the long does not read liquidatable before anyone settles it, and a top-up
/// of the healthy Z long goes through.
contract AuditFixesPart2Review59dTest is BaseTest {
    bytes32 internal constant MARKET_Z = keccak256("Z-PERP");

    uint128 internal constant ALICE_SIZE = 10e18;
    uint128 internal constant ALICE_Z_SIZE = 1e18;
    // above alice's entry, so her long is in profit, and below the mark, so longs pay funding
    uint256 internal constant INDEX = 2_150e18;

    MockOracle internal oracleZ;
    address internal carol;
    address internal keeper;

    function setUp() public override {
        super.setUp();
        carol = makeAddr("carol");
        keeper = makeAddr("funding keeper");

        // a second USDC market with no short side, so it accrues no funding
        vm.startPrank(admin);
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
            MARKET_Z, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();

        fundAndDeposit(bob, 2_000_000e18);
        fundAndDeposit(carol, 100_000e18);

        // alice opens a 10 ETH long and a 1 unit long on Z and keeps the rest of her deposit free
        fundAndDeposit(alice, 20_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, ALICE_SIZE, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_Z, true, ALICE_Z_SIZE, 0, block.timestamp);
        vm.stopPrank();

        // bob buys ETH and carol sells a little, so the mark sits above the index and longs pay funding
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 100e18, 0, block.timestamp);
        _topUpMargin(bob, ETH_PERP, 100_000e18);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);
        setOraclePrice(INDEX);
        clearingHouse.settleFunding(ETH_PERP, keeper);

        (uint256 feeRate,,) = clearingHouse.holdingFees(ETH_PERP);
        assertEq(feeRate, 0, "holding fee set");
        assertGt(vamm.getMarkPrice(), INDEX, "longs do not pay funding");
        assertGt(INDEX, getPosition(alice).entryPriceX18, "ETH long not in profit");
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "ETH long liquidatable at the start");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_Z), "Z long liquidatable at the start");
    }

    function _reserved() internal view returns (uint256) {
        return getPosition(alice).margin + clearingHouse.getPosition(alice, MARKET_Z).margin;
    }

    // the ETH long's pending funding debit, as ClearingHouseLogicBase._pendingFunding computes it
    function _pendingDebit() internal view returns (uint256) {
        IClearingHouse.PositionView memory p = getPosition(alice);
        uint256 payDelta = vamm.currentCumulativeLongPayPerUnitX18() - p.lastFundingPayIndex;
        uint256 receiveDelta = vamm.currentCumulativeLongReceivePerUnitX18() - p.lastFundingReceiveIndex;
        if (payDelta <= receiveDelta) return 0;
        return Calculations.mulDivRoundingUp(payDelta - receiveDelta, uint256(p.size), 1e18);
    }

    function test_PendingDebitBeyondMarginReadsSettledEquity() public {
        // a keeper with no position settles the ETH market every hour until the long's pending debit is
        // above its margin and the margin plus PnL net of the whole debit is below maintenance
        uint256 t = vm.getBlockTimestamp();
        uint256 hoursRun;
        while (true) {
            IClearingHouse.PositionView memory q = getPosition(alice);
            int256 pnlNow = (int256(INDEX) - int256(q.entryPriceX18)) * int256(uint256(q.size)) / 1e18;
            uint256 mmNow = Calculations.mulDivRoundingUp(
                Calculations.mulDivRoundingUp(uint256(q.size), INDEX, 1e18), MMR_BPS, 10_000
            );
            if (int256(q.margin) + pnlNow - int256(_pendingDebit()) < int256(mmNow)) break;
            assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "ETH long liquidatable while healthy");
            hoursRun++;
            assertLt(hoursRun, 200, "funding too slow");
            t += 1 hours;
            vm.warp(t);
            clearingHouse.settleFunding(ETH_PERP, keeper);
        }

        IClearingHouse.PositionView memory p = getPosition(alice);
        uint256 debit = _pendingDebit();
        uint256 ethMargin = p.margin;
        uint256 balance = getCollateralBalance(alice);
        uint256 free = balance - _reserved();
        int256 pnl = (int256(INDEX) - int256(p.entryPriceX18)) * int256(uint256(p.size)) / 1e18;
        uint256 mm = Calculations.mulDivRoundingUp(
            Calculations.mulDivRoundingUp(uint256(p.size), INDEX, 1e18), MMR_BPS, 10_000
        );

        // margin + PnL net of the whole pending debit is below maintenance, but the debit is above the
        // margin, a settlement can pay all of it from margin plus free collateral, and the profit alone
        // covers maintenance
        assertEq(p.fundingDebt, 0, "debt already carried");
        assertLt(int256(ethMargin) + pnl - int256(debit), int256(mm), "margin net of the debit not below maintenance");
        assertGt(debit, ethMargin, "debit within the margin");
        assertLe(debit, ethMargin + free, "settlement cannot pay the whole debit");
        assertGe(pnl, int256(mm), "profit alone below maintenance");

        // the health check reads the equity the settlement leaves: the long is healthy
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "ETH long liquidatable before settling");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_Z), "Z long liquidatable");
        assertGe(clearingHouse.getMarginRatio(alice, ETH_PERP), MMR_BPS * 1e14, "margin ratio below maintenance");

        // alice tops up her healthy Z long without anyone settling the ETH market first; the top-up
        // itself settles her positions on the quote token, so the debit is measured from here
        balance = getCollateralBalance(alice);
        uint256 zMargin = clearingHouse.getPosition(alice, MARKET_Z).margin;
        uint256 topUp = (ethMargin + free - debit) / 2;
        assertGt(topUp, 0, "no collateral left free after settlement");
        vm.prank(alice);
        clearingHouse.addMargin(MARKET_Z, topUp);
        assertEq(clearingHouse.getPosition(alice, MARKET_Z).margin, zMargin + topUp, "top-up not added");

        // a keeper's liquidation is refused, as the view said
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.NotLiquidatable.selector);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);

        // settling pays the whole debit, floors the ETH margin at zero and leaves no funding debt
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(balance - getCollateralBalance(alice), debit, "debit not paid in full");
        assertEq(getPosition(alice).margin, 0, "ETH margin not floored at zero");
        assertEq(getPosition(alice).fundingDebt, 0, "settlement left funding debt");
        assertEq(clearingHouse.getPosition(alice, MARKET_Z).margin, zMargin + topUp, "Z margin changed");
        assertGe(getCollateralBalance(alice), _reserved(), "balance below the reserved margin");
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "ETH long liquidatable after settling");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_Z), "Z long liquidatable after settling");
    }
}
