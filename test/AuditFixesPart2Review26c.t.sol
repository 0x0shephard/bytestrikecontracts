// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Regression for finding 26 (mitigation review): alice holds an ETH long that pays funding and the
/// holding fee, and a healthy long on Z, both backed by USDC that the vault values with a 50% haircut. A
/// settlement charges the funding, then the holding fee as a separate debit, then retries what is left: each
/// payment is taken at par but lowers the haircut value of her balance by only half of it, so each later charge
/// still finds collateral. The health check replays the same three debits in the same order, so it does not read
/// the ETH long as carrying funding debt that settling would not leave: the long is not liquidatable before
/// settlement, and alice can add margin to her healthy Z long.
contract AuditFixesPart2Review26cTest is BaseTest {
    bytes32 internal constant MARKET_Z = keccak256("Z-PERP");

    // vault haircut on the quote token (CollateralVault only requires it below 100%)
    uint16 internal constant HAIRCUT_BPS = 5_000;
    // value of one token as margin in bps of par: the USDC price (1e18, capped at par) times (1 - haircut)
    uint256 internal constant K_BPS = 5_000;
    // 10% of notional per year, the rate the client's holding fee tests use
    uint256 internal constant HOLDING_FEE_BPS = 1_000;
    uint128 internal constant ALICE_SIZE = 10e18;
    uint128 internal constant ALICE_Z_SIZE = 1e18;
    uint256 internal constant INDEX = 2_450e18;

    MockOracle internal oracleZ;
    address internal carol;
    address internal keeper;

    function setUp() public override {
        super.setUp();
        carol = makeAddr("carol");
        keeper = makeAddr("funding keeper");

        vm.startPrank(admin);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = HAIRCUT_BPS;
        vault.setCollateralParams(address(usdc), cfg);
        clearingHouse.setHoldingFeeRate(ETH_PERP, HOLDING_FEE_BPS);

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
        assertEq(
            vault.getTokenValueX18(address(usdc), 1e18), K_BPS * 1e14, "one token is not worth K_BPS of par"
        );

        fundAndDeposit(bob, 2_000_000e18);
        fundAndDeposit(carol, 100_000e18);

        // alice opens a 10 ETH long and a 1 unit long on Z (Z has no short side, so it accrues no funding)
        fundAndDeposit(alice, 20_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, ALICE_SIZE, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_Z, true, ALICE_Z_SIZE, 0, block.timestamp);
        vm.stopPrank();

        // she withdraws her free collateral: the balance left is worth her reserved margin
        uint256 keep = Calculations.mulDivRoundingUp(_reserved(), 10_000, K_BPS);
        uint256 excess = getCollateralBalance(alice) - keep;
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), excess);
        assertGe(_value(), _reserved(), "balance below the reserve");

        // bob buys ETH and carol sells a little: the index rises above alice's entry and the mark stays
        // above the index, so longs pay funding
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 100e18, 0, block.timestamp);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);
        setOraclePrice(INDEX);
        clearingHouse.settleFunding(ETH_PERP, keeper);
        assertGt(vamm.getMarkPrice(), INDEX, "longs do not pay funding");
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "ETH long liquidatable");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_Z), "Z long liquidatable");
    }

    // a keeper with no position settles the ETH market every hour for `n` hours
    function _keepSettling(uint256 n) internal {
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i = 0; i < n; ++i) {
            t += 1 hours;
            vm.warp(t);
            clearingHouse.settleFunding(ETH_PERP, keeper);
        }
    }

    function _reserved() internal view returns (uint256) {
        return getPosition(alice).margin + clearingHouse.getPosition(alice, MARKET_Z).margin;
    }

    function _owed() internal view returns (uint256) {
        return clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP)
            + clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_Z);
    }

    // alice's balance valued as margin (ClearingHouseLogicBase._quoteValueX18: haircut value capped at par)
    function _value() internal view returns (uint256) {
        uint256 bal = getCollateralBalance(alice);
        uint256 v = vault.getTokenValueX18(address(usdc), bal);
        uint256 par = Calculations.mulDiv(bal, 10_000 - HAIRCUT_BPS, 10_000);
        return v < par ? v : par;
    }

    // most the first funding debit of a settlement can take once the balance covers the reserve and the
    // owed shares: the ETH margin plus the free value above both (ClearingHouseLogic._chargeFunding)
    function _capAboveReserve() internal view returns (uint256) {
        uint256 v = _value();
        uint256 floorValue = _reserved() + _owed();
        return getPosition(alice).margin + (v > floorValue ? v - floorValue : 0);
    }

    // the ETH long's pending funding debit and holding fee, as ClearingHouseLogicBase._pendingFunding
    // computes them, read in a block in which the keeper has just brought the market's indices up to date
    function _pendingDebits() internal view returns (uint256 fundingX18, uint256 feeX18) {
        IClearingHouse.PositionView memory p = getPosition(alice);
        uint256 absSize = uint256(p.size);
        uint256 payDelta = vamm.currentCumulativeLongPayPerUnitX18() - p.lastFundingPayIndex;
        uint256 receiveDelta = vamm.currentCumulativeLongReceivePerUnitX18() - p.lastFundingReceiveIndex;
        assertGt(payDelta, receiveDelta, "long does not pay funding");
        fundingX18 = Calculations.mulDivRoundingUp(payDelta - receiveDelta, absSize, 1e18);
        (, uint256 cumulativeX18,) = clearingHouse.holdingFees(ETH_PERP);
        // the holding fee index is already the fee per unit of base in quote value
        feeX18 = Calculations.mulDivRoundingUp(absSize, cumulativeX18 - p.lastHoldingFeeIndexX18, 1e18);
    }

    function test_HoldingFeeSplitDoesNotFlagHealthyPosition() public {
        // the hourly debit, then enough hours for it to pass what the replay can pay
        _keepSettling(1);
        (uint256 f1, uint256 h1) = _pendingDebits();
        uint256 hoursNeeded = _capAboveReserve() * (20_000 - K_BPS) * 105 / (100 * 10_000) / (f1 + h1) + 1;
        assertLt(hoursNeeded, 1_000, "funding too slow");
        _keepSettling(hoursNeeded);

        (uint256 fundingX18, uint256 feeX18) = _pendingDebits();
        uint256 debit = fundingX18 + feeX18;
        assertEq(getPosition(alice).fundingDebt, 0, "debt already carried");

        // alice deposits so that the first debit's cap c0 sits just below debit / (2 - k): two passes of
        // the combined debit pay c0 + (1 - k) * c0, while funding, holding fee and retry pay more
        uint256 smaller = fundingX18 < feeX18 ? fundingX18 : feeX18;
        uint256 delta = smaller * (10_000 - K_BPS) * (10_000 - K_BPS) / (2 * (20_000 - K_BPS) * 10_000);
        uint256 target = debit * 10_000 / (20_000 - K_BPS) - delta;
        assertGe(target, _capAboveReserve(), "debit too small for the scenario");
        uint256 neededValue = target - getPosition(alice).margin + _reserved() + _owed();
        uint256 valueNow = _value();
        assertGt(neededValue, valueNow, "already above the target");
        fundAndDeposit(alice, Calculations.mulDivRoundingUp(neededValue - valueNow, 10_000, K_BPS));
        uint256 c0 = _capAboveReserve();

        emit log_named_decimal_uint("funding debit", fundingX18, 18);
        emit log_named_decimal_uint("holding fee", feeX18, 18);
        emit log_named_decimal_uint("combined debit", debit, 18);
        emit log_named_decimal_uint("first debit cap c0", c0, 18);
        emit log_named_decimal_uint("two-pass replay pays at most", c0 * (20_000 - K_BPS) / 10_000, 18);

        // with ample collateral the same position is healthy: its equity covers maintenance
        uint256 snap = vm.snapshotState();
        fundAndDeposit(alice, 1_000_000e18);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "ETH long below maintenance");
        vm.revertToState(snap);

        // the health check replays the settlement and reads neither long as liquidatable
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "ETH long flagged before settlement");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_Z), "Z long liquidatable");

        // so alice can add margin to her healthy Z long, here half of the free value she holds before
        // settlement (c0 less the ETH margin, as nothing is owed)
        assertGt(c0, getPosition(alice).margin, "no free value before settlement");
        uint256 topUp = (c0 - getPosition(alice).margin) / 2;
        emit log_named_decimal_uint("top-up", topUp, 18);
        uint256 zMargin = clearingHouse.getPosition(alice, MARKET_Z).margin;
        uint256 snapTopUp = vm.snapshotState();
        vm.prank(alice);
        clearingHouse.addMargin(MARKET_Z, topUp);
        assertEq(clearingHouse.getPosition(alice, MARKET_Z).margin, zMargin + topUp, "top-up not added");
        assertEq(getPosition(alice).fundingDebt, 0, "ETH long carries funding debt after the top-up");
        vm.revertToState(snapTopUp);

        // and a keeper cannot liquidate the healthy long
        uint128 size = uint128(uint256(getPosition(alice).size));
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.NotLiquidatable.selector);
        clearingHouse.liquidate(alice, ETH_PERP, size, 0);

        // anyone settling the account's funding pays the whole debit and leaves no funding debt
        uint256 balBefore = getCollateralBalance(alice);
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(getPosition(alice).fundingDebt, 0, "settling left funding debt");
        assertEq(balBefore - getCollateralBalance(alice), debit, "debit not paid in full");
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "ETH long liquidatable after settling");
        emit log_named_decimal_uint("free value after settling", _value() - _reserved(), 18);
    }
}
