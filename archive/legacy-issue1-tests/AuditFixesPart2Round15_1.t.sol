// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../src/Oracle/CuOracleAdapter.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {BaseTest} from "./BaseTest.sol";

// Planned parameters: six-decimal USDC with a 1% haircut, 10% initial and 5% maintenance margin and a 2%
// liquidation penalty. Market A is a synthetic 2,000 market whose CuOracle owner reveals the index, market
// B uses the documented H100 index, reserve and 20 bps fee with a publisher. Both share one insurance fund
abstract contract Round15DebtorCloseBase is Test {
    MockERC20 internal usdc;
    CuOracle internal cuA;
    CuOracle internal cuB;
    CollateralVault internal vault;
    MarketRegistry internal marketRegistry;
    ClearingHouse internal clearingHouse;
    vAMM internal vammA;
    vAMM internal vammB;
    FeeRouter internal feeRouter;
    InsuranceFund internal insuranceFund;

    address internal admin;
    address internal treasury;
    address internal publisher;
    address internal alice;
    address internal bob;
    address internal charlie;
    address internal liquidator;

    bytes32 internal constant MARKET_A = keccak256("ETH-PERP");
    bytes32 internal constant MARKET_B = keccak256("H100-PERP");
    bytes32 internal constant ASSET_B = keccak256("H100");
    uint256 internal constant PRICE_A = 2_000e18;
    uint256 internal constant GAPPED_A = 1_000e18;
    uint256 internal constant PRICE_B = 422e16;
    uint256 internal constant RAISED_B = 43466e14;
    uint128 internal constant SIZE_A = 1e18;
    uint128 internal constant SIZE_B = 800e18;
    uint128 internal constant SIZE_C = 3_000e18;
    uint256 internal constant IMR_BPS = 1000;
    uint256 internal constant MMR_BPS = 500;
    uint256 internal constant PENALTY_BPS = 200;
    uint256 internal constant PENALTY_CAP = 10_000e18;
    uint128 internal constant LIQUIDITY_INDEX = 1e24;

    function setUp() public virtual {
        admin = makeAddr("admin");
        treasury = makeAddr("treasury");
        publisher = makeAddr("publisher");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        charlie = makeAddr("charlie");
        liquidator = makeAddr("liquidator");

        vm.startPrank(admin);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        MockOracle quoteOracle = new MockOracle(1e18, 18);
        quoteOracle.setSymbolPrice("USDC", 1e18);
        vault = new CollateralVault();
        vault.setOracle(address(quoteOracle));
        marketRegistry = new MarketRegistry();
        ClearingHouse impl = new ClearingHouse(address(new ClearingHouseLogic()));
        bytes memory chInit =
            abi.encodeWithSelector(ClearingHouse.initialize.selector, address(vault), address(marketRegistry), admin);
        clearingHouse = ClearingHouse(address(new ERC1967Proxy(address(impl), chInit)));
        insuranceFund = new InsuranceFund(address(usdc), address(clearingHouse));
        feeRouter = new FeeRouter(address(usdc), address(insuranceFund), treasury, address(clearingHouse), 5000, 3000);
        insuranceFund.setFeeRouter(address(feeRouter), true);
        insuranceFund.setAuthorized(address(clearingHouse), true);
        vault.setClearinghouse(address(clearingHouse));
        marketRegistry.setClearingHouse(address(clearingHouse));
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc),
                baseUnit: 1e6,
                haircutBps: 100,
                liqIncentiveBps: 500,
                cap: 10_000_000e6,
                accountCap: 1_000_000e6,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC"
            })
        );
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), admin);
        clearingHouse.setWhitelistedLiquidator(liquidator, true);

        // market A, 1,000 base reserve and a 10 bps fee
        cuA = new CuOracle(admin, 1);
        cuA.registerAsset(MARKET_A);
        _commitReveal(cuA, MARKET_A, PRICE_A, bytes32(uint256(1)));
        CuOracleAdapter oracleA = new CuOracleAdapter(address(cuA), MARKET_A, 0);
        vammA = _newVamm(address(oracleA), PRICE_A, 1_000e18);
        _list(MARKET_A, vammA, address(oracleA), 10);

        // market B, 10,000 base reserve and a 20 bps fee
        cuB = new CuOracle(admin, 1);
        cuB.registerAsset(ASSET_B);
        cuB.grantRole(publisher);
        _commitReveal(cuB, ASSET_B, PRICE_B, bytes32(uint256(1)));
        CuOracleAdapter oracleB = new CuOracleAdapter(address(cuB), ASSET_B, 12 hours);
        cuB.setMarketRegistry(address(marketRegistry));
        vammB = _newVamm(address(oracleB), PRICE_B, 10_000e18);
        _list(MARKET_B, vammB, address(oracleB), 20);

        // the insurance fund is seeded with 100,000 USDC
        usdc.mint(admin, 100_000e6);
        usdc.approve(address(insuranceFund), 100_000e6);
        insuranceFund.donate(100_000e6);
        vm.stopPrank();

        // alice holds 600 USDC, bob trades marks to the index, charlie is an independently funded B short
        _fundAndDeposit(alice, 600e6);
        _fundAndDeposit(bob, 900_000e6);
        _fundAndDeposit(charlie, 200_000e6);
        vm.prank(charlie);
        clearingHouse.openPosition(MARKET_B, false, SIZE_C, 0, block.timestamp);
        vm.startPrank(alice);
        clearingHouse.openPosition(MARKET_A, true, SIZE_A, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, SIZE_B, 0, block.timestamp);
        vm.stopPrank();

        // B's publisher reveals a permitted 3% rise and bob trades B's mark to it
        vm.startPrank(publisher);
        _commitReveal(cuB, ASSET_B, RAISED_B, bytes32(uint256(2)));
        vm.stopPrank();
        _moveMark(MARKET_B, RAISED_B);
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_A), "A already liquidatable");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B liquidatable");
    }

    function _commitReveal(CuOracle cu, bytes32 asset, uint256 price, bytes32 nonce) internal {
        cu.commitPrice(asset, keccak256(abi.encodePacked(price, nonce)));
        vm.warp(vm.getBlockTimestamp() + 1);
        cu.updatePrices(asset, price, nonce);
    }

    function _newVamm(address indexOracle, uint256 price, uint256 baseReserve) internal returns (vAMM amm) {
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (address(clearingHouse), indexOracle, price, baseReserve, LIQUIDITY_INDEX, uint16(0), uint256(100), uint256(1e18))
        );
        amm = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        amm.setRegistry(address(marketRegistry));
    }

    function _list(bytes32 marketId, vAMM amm, address indexOracle, uint16 feeBps) internal {
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: marketId,
                vamm: address(amm),
                oracle: indexOracle,
                baseAsset: address(new MockERC20("Base", "BASE", 18)),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: feeBps,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(marketId, IMR_BPS, MMR_BPS, PENALTY_BPS, PENALTY_CAP, 0, 0);
    }

    function _fundAndDeposit(address user, uint256 amount) internal {
        usdc.mint(user, amount);
        vm.startPrank(user);
        usdc.approve(address(vault), amount);
        clearingHouse.deposit(address(usdc), amount);
        vm.stopPrank();
    }

    function _balance(address user) internal view returns (uint256) {
        return vault.balanceOf(user, address(usdc));
    }

    // the CuOracle owner publishes an observed gap of market A's index in one reveal
    function _gapIndexA() internal {
        vm.startPrank(admin);
        _commitReveal(cuA, MARKET_A, GAPPED_A, bytes32(GAPPED_A));
        vm.stopPrank();
    }

    // bob trades a market's mark to `target`, as an arbitrageur following the index would
    function _moveMark(bytes32 marketId, uint256 target) internal {
        vAMM amm = marketId == MARKET_A ? vammA : vammB;
        (uint256 x, uint256 y) = amm.getReserves();
        uint256 xTarget = _sqrt((x * y / target) * 1e18);
        if (xTarget == x) return;
        vm.prank(bob);
        clearingHouse.openPosition(marketId, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0, block.timestamp);
    }

    // the keeper liquidates alice's A long, bob trading A's mark back to the index between capped calls
    function _liquidateA() internal {
        for (uint256 calls; calls < 100; ++calls) {
            int256 size = clearingHouse.getPosition(alice, MARKET_A).size;
            if (size == 0 || (calls > 0 && !clearingHouse.isLiquidatable(alice, MARKET_A))) return;
            vm.prank(liquidator);
            clearingHouse.liquidate(alice, MARKET_A, uint128(uint256(size)), 0);
            if (clearingHouse.getPosition(alice, MARKET_A).size == 0) return;
            _moveMark(MARKET_A, GAPPED_A);
        }
        revert("A not closed");
    }

    function _sqrt(uint256 a) internal pure returns (uint256 r) {
        if (a == 0) return 0;
        r = a;
        uint256 k = a / 2 + 1;
        while (k < r) {
            r = k;
            k = (a / k + k) / 2;
        }
    }
}

/// @notice Finding 1, round 15, first point: while an account owes liquidation debt on a quote token
///         it can only reduce its positions on that token, and only by a trade that repays the debt
///         in full, so a second account cannot push the mark and realize the profit that repays the
///         debt.
contract AuditFixesPart2Round15DebtorCloseTest is Round15DebtorCloseBase {
    uint256 internal constant DAVE_DEPOSIT = 20_000e6;
    address internal dave;

    // base dave sells first so that alice's sale of SIZE_B fills about 4% above what she paid for it
    function _saleToBreakEven() internal view returns (uint256) {
        (uint256 x, uint256 y) = vammB.getReserves();
        uint256 paid = uint256(SIZE_B) * clearingHouse.getPosition(alice, MARKET_B).entryPriceX18 / 1e18;
        uint256 target = paid + paid / 25;
        // selling SIZE_B from base reserve r pays x * y * SIZE_B / (r * (r + SIZE_B)), so r solves
        // r * (r + SIZE_B) = x * y / target * SIZE_B
        uint256 c = x * y / target * SIZE_B;
        uint256 r = (_sqrt(uint256(SIZE_B) * SIZE_B + 4 * c) - SIZE_B) / 2;
        return r - x;
    }

    // A's index gaps and the keeper liquidates A: the fund advances A's uncovered loss, owed by alice.
    // dave, a second account with its own collateral, then sells B to push its mark down.
    function _liquidateAThenPushB() internal returns (uint256 owedInsurance, uint256 owedPenalty, uint128 daveSize) {
        dave = makeAddr("dave");
        _fundAndDeposit(dave, DAVE_DEPOSIT);
        _gapIndexA();
        _moveMark(MARKET_A, GAPPED_A);
        _liquidateA();
        assertEq(clearingHouse.getPosition(alice, MARKET_A).size, 0, "A remains");
        (owedInsurance, owedPenalty,) = clearingHouse.liquidationDebts(alice, address(usdc));
        assertGt(owedInsurance, 0, "no advance owed");
        daveSize = uint128(_saleToBreakEven());
        vm.prank(dave);
        clearingHouse.openPosition(MARKET_B, false, daveSize, 0, block.timestamp);
    }

    function test_PlainCloseRepaysTheDebt() public {
        _gapIndexA();
        _moveMark(MARKET_A, GAPPED_A);
        _liquidateA();
        (uint256 owedInsurance, uint256 owedPenalty,) = clearingHouse.liquidationDebts(alice, address(usdc));
        assertGt(owedInsurance + owedPenalty, 0, "nothing owed");
        vm.prank(alice);
        clearingHouse.closePosition(MARKET_B, SIZE_B, 0, block.timestamp);
        (uint256 leftInsurance, uint256 leftPenalty,) = clearingHouse.liquidationDebts(alice, address(usdc));
        assertEq(leftInsurance + leftPenalty, 0, "debt left after a plain close");
    }

    function test_SandwichedCloseRevertsWhileDebtIsOwed() public {
        (uint256 owedInsurance, uint256 owedPenalty,) = _liquidateAThenPushB();

        // dave's sale took the mark far below the index, so that alice's close would fill near her
        // entry: it is refused, and B's gain cannot be left for dave's buy-back
        vm.prank(alice);
        vm.expectPartialRevert(ClearingHouse.LiquidationDebtOutstanding.selector);
        clearingHouse.closePosition(MARKET_B, SIZE_B, 0, block.timestamp);
        // a partial close is refused as well: at that fill what it realizes does not back the margin
        // of the half that stays open, which is checked before the debt
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.InsufficientQuoteCollateral.selector);
        clearingHouse.closePosition(MARKET_B, SIZE_B / 2, 0, block.timestamp);

        // and so is the same reduction made through openPosition
        vm.prank(alice);
        vm.expectPartialRevert(ClearingHouse.LiquidationDebtOutstanding.selector);
        clearingHouse.openPosition(MARKET_B, false, SIZE_B, 0, block.timestamp);
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.InsufficientQuoteCollateral.selector);
        clearingHouse.openPosition(MARKET_B, false, SIZE_B / 2, 0, block.timestamp);

        (uint256 leftInsurance, uint256 leftPenalty,) = clearingHouse.liquidationDebts(alice, address(usdc));
        assertEq(leftInsurance, owedInsurance, "advance changed");
        assertEq(leftPenalty, owedPenalty, "penalty share changed");
        assertEq(clearingHouse.getPosition(alice, MARKET_B).size, int256(uint256(SIZE_B)), "B reduced");
    }

    function test_DebtorCannotFlipOrAddWhileDebtIsOwed() public {
        _gapIndexA();
        _moveMark(MARKET_A, GAPPED_A);
        _liquidateA();

        // a flip keeps the old position's margin and its realized profit for the new position, so the
        // profit would never reach the free balance the debt is collected from
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.LiquidationDebtOutstanding.selector);
        clearingHouse.openPosition(MARKET_B, false, SIZE_B + 1e18, 0, block.timestamp);
        // an increase, and a new position in the market it was liquidated in
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.LiquidationDebtOutstanding.selector);
        clearingHouse.openPosition(MARKET_B, true, 1e18, 0, block.timestamp);
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.LiquidationDebtOutstanding.selector);
        clearingHouse.openPosition(MARKET_A, true, 1e16, 0, block.timestamp);

        // a reduction at the market's own price goes through and its profit pays towards the debt
        (uint256 owedInsurance,,) = clearingHouse.liquidationDebts(alice, address(usdc));
        vm.prank(alice);
        clearingHouse.openPosition(MARKET_B, false, SIZE_B / 2, 0, block.timestamp);
        (uint256 leftInsurance,,) = clearingHouse.liquidationDebts(alice, address(usdc));
        assertLt(leftInsurance, owedInsurance, "reduction repaid nothing");
    }

    function test_PairKeepsNoMoreThanAPlainCloseOnceTheMarkIsBack() public {
        // a plain close: what alice keeps after repaying
        uint256 snap = vm.snapshotState();
        _gapIndexA();
        _moveMark(MARKET_A, GAPPED_A);
        _liquidateA();
        vm.prank(alice);
        clearingHouse.closePosition(MARKET_B, SIZE_B, 0, block.timestamp);
        uint256 repayingFinal = _balance(alice);
        vm.revertToState(snap);

        // the sandwich: alice cannot close into dave's pushed mark, so dave buys back with nothing
        // gained and alice closes at the market's price, repaying as in the plain close
        (,, uint128 daveSize) = _liquidateAThenPushB();
        vm.prank(alice);
        vm.expectPartialRevert(ClearingHouse.LiquidationDebtOutstanding.selector);
        clearingHouse.closePosition(MARKET_B, SIZE_B, 0, block.timestamp);
        vm.prank(dave);
        clearingHouse.closePosition(MARKET_B, daveSize, 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.closePosition(MARKET_B, SIZE_B, 0, block.timestamp);

        (uint256 leftInsurance, uint256 leftPenalty,) = clearingHouse.liquidationDebts(alice, address(usdc));
        assertEq(leftInsurance + leftPenalty, 0, "debt left");
        assertLt(_balance(dave), DAVE_DEPOSIT, "dave gained");
        assertLe(_balance(alice) + _balance(dave), repayingFinal + DAVE_DEPOSIT, "the pair kept more than a plain close");
    }

    function test_BandLiftsOnceTheDebtIsPaid() public {
        (uint256 owedInsurance, uint256 owedPenalty,) = _liquidateAThenPushB();

        // alice pays what she owes from a fresh deposit: B's margin is backed first, the rest is
        // collected by anyone
        _fundAndDeposit(alice, owedInsurance + owedPenalty + 1_000e6);
        clearingHouse.recoupLiquidationDebt(alice, address(usdc));
        (uint256 leftInsurance, uint256 leftPenalty,) = clearingHouse.liquidationDebts(alice, address(usdc));
        assertEq(leftInsurance + leftPenalty, 0, "debt left");

        // with nothing owed her close is her own business again
        vm.prank(alice);
        clearingHouse.closePosition(MARKET_B, SIZE_B, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, MARKET_B).size, 0, "B remains");
    }
}

/// @notice Finding 1, round 15, second point: liquidation debt is kept per market, and each unit
///         recovered goes to the insurance fund and fee router of the market it is owed for.
contract AuditFixesPart2Round15DebtPerMarketTest is BaseTest {
    bytes32 internal constant MARKET_C = keccak256("ETH-PERP-C");
    uint128 internal constant SIZE = 10e18;
    uint256 internal constant GAP_PRICE = 1_600e18;

    vAMM internal vammC;
    InsuranceFund internal fundC;
    FeeRouter internal routerC;
    address internal dave;
    address internal restorer;

    function setUp() public override {
        super.setUp();

        // a second market on the same quote token and index, with its own insurance fund and fee router
        vm.startPrank(admin);
        fundC = new InsuranceFund(address(usdc), address(clearingHouse));
        routerC = new FeeRouter(
            address(usdc), address(fundC), treasury, address(clearingHouse), FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS
        );
        fundC.setFeeRouter(address(routerC), true);
        bytes memory init = abi.encodeWithSelector(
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
        vammC = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        vammC.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: MARKET_C,
                vamm: address(vammC),
                oracle: address(oracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(routerC),
                insuranceFund: address(fundC)
            })
        );
        clearingHouse.setRiskParams(
            MARKET_C, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        usdc.mint(admin, 100_000e18);
        usdc.approve(address(fundC), 100_000e18);
        fundC.donate(100_000e18);
        vm.stopPrank();

        // dave holds a 10 base long in each market on little more than their initial margin
        dave = makeAddr("dave");
        restorer = makeAddr("restorer");
        fundAndDeposit(bob, 100_000e18);
        fundAndDeposit(restorer, 200_000e18);
        fundAndDeposit(dave, 2_600e18);
        vm.startPrank(dave);
        clearingHouse.openPosition(ETH_PERP, true, SIZE, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_C, true, SIZE, 0, block.timestamp);
        vm.stopPrank();
    }

    // bob trades a market's mark to `target`, as an arbitrageur following the index would
    function _moveMark(vAMM amm, bytes32 marketId, uint256 target) internal {
        (uint256 x, uint256 y) = amm.getReserves();
        uint256 xTarget = _sqrtBase((x * y / target) * 1e18);
        if (xTarget == x) return;
        vm.prank(bob);
        clearingHouse.openPosition(marketId, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0, block.timestamp);
    }

    // what dave owes for a market's liquidation: the advance to its fund, the penalty share to its router
    function _owedFor(bytes32 marketId) internal view returns (uint256 advance, uint256 penalty) {
        bool isA = marketId == ETH_PERP;
        (advance,) = clearingHouse.liquidationDebtsOwedTo(dave, isA ? address(insuranceFund) : address(fundC));
        (, penalty) = clearingHouse.liquidationDebtsOwedTo(dave, isA ? address(feeRouter) : address(routerC));
    }

    function _tracked(InsuranceFund fund) internal view returns (uint256) {
        return fund.totalReceived() - fund.totalPaid();
    }

    // the shared index gaps 20%, both marks follow it, and dave is liquidated in market A, then in C
    function _liquidateBoth() internal returns (uint256 advanceA, uint256 advanceC) {
        setOraclePrice(GAP_PRICE);
        _moveMark(vamm, ETH_PERP, GAP_PRICE);
        _moveMark(vammC, MARKET_C, GAP_PRICE);
        uint256 paidA0 = insuranceFund.totalPaid();
        liquidateFully(dave, ETH_PERP, restorer);
        advanceA = insuranceFund.totalPaid() - paidA0;
        uint256 paidC0 = fundC.totalPaid();
        liquidateFully(dave, MARKET_C, restorer);
        advanceC = fundC.totalPaid() - paidC0;
        assertEq(insuranceFund.totalPaid() - paidA0, advanceA, "A's fund paid for C");
        assertGt(advanceA, 0, "A's fund advanced nothing");
        assertGt(advanceC, 0, "C's fund advanced nothing");
    }

    function test_DebtIsRecordedPerMarket() public {
        (uint256 advanceA, uint256 advanceC) = _liquidateBoth();
        (uint256 owed, uint256 owedPenalty, bytes32 lastMarket) = clearingHouse.liquidationDebts(dave, address(usdc));
        (uint256 owedA, uint256 penaltyA) = _owedFor(ETH_PERP);
        (uint256 owedC, uint256 penaltyC) = _owedFor(MARKET_C);
        assertEq(owedA, advanceA, "A's advance");
        assertEq(owedC, advanceC, "C's advance");
        assertEq(owed, advanceA + advanceC, "total advance");
        assertEq(owedPenalty, penaltyA + penaltyC, "total penalty share");
        assertEq(lastMarket, MARKET_C);
        // the recipients are listed oldest first: A's fund and router, then C's
        address r0 = clearingHouse.liquidationDebtRecipients(dave, address(usdc), 0);
        address r1 = clearingHouse.liquidationDebtRecipients(dave, address(usdc), 1);
        address r2 = clearingHouse.liquidationDebtRecipients(dave, address(usdc), 2);
        address r3 = clearingHouse.liquidationDebtRecipients(dave, address(usdc), 3);
        assertTrue(r0 == address(insuranceFund) || r0 == address(feeRouter), "first recipient");
        assertTrue(r1 == address(insuranceFund) || r1 == address(feeRouter), "second recipient");
        assertTrue(r2 == address(fundC) || r2 == address(routerC), "third recipient");
        assertTrue(r3 == address(fundC) || r3 == address(routerC), "fourth recipient");
        assertTrue(r0 != r1 && r2 != r3, "recipient listed twice");
    }

    function test_AdvanceIsRepaidToItsOwnMarketsFund() public {
        uint256 trackedA0 = _tracked(insuranceFund);
        uint256 trackedC0 = _tracked(fundC);
        (uint256 advanceA, uint256 advanceC) = _liquidateBoth();
        (, uint256 penaltyA) = _owedFor(ETH_PERP);
        (, uint256 penaltyC) = _owedFor(MARKET_C);

        // dave later deposits enough to repay everything, which is collected before his withdrawal
        uint256 surplusA0 = clearingHouse.recoveredAdvances(address(insuranceFund), address(usdc));
        uint256 surplusC0 = clearingHouse.recoveredAdvances(address(fundC), address(usdc));
        uint256 pendingA0 = clearingHouse.pendingLiqPenalties(address(feeRouter), address(usdc));
        uint256 pendingC0 = clearingHouse.pendingLiqPenalties(address(routerC), address(usdc));
        uint256 badDebt0 = clearingHouse.totalBadDebt();
        fundAndDeposit(dave, advanceA + advanceC + penaltyA + penaltyC + 100e18);
        vm.prank(dave);
        clearingHouse.withdraw(address(usdc), 100e18);
        (uint256 leftInsurance, uint256 leftPenalty,) = clearingHouse.liquidationDebts(dave, address(usdc));
        assertEq(leftInsurance + leftPenalty, 0, "debt left");
        (leftInsurance, leftPenalty) = _owedFor(ETH_PERP);
        assertEq(leftInsurance + leftPenalty, 0, "A's debt left");
        (leftInsurance, leftPenalty) = _owedFor(MARKET_C);
        assertEq(leftInsurance + leftPenalty, 0, "C's debt left");
        vm.expectRevert();
        clearingHouse.liquidationDebtRecipients(dave, address(usdc), 0);

        // each market's advance is booked for its own fund and each penalty share for its own router
        assertEq(clearingHouse.recoveredAdvances(address(insuranceFund), address(usdc)) - surplusA0, advanceA, "A's booking");
        assertEq(clearingHouse.recoveredAdvances(address(fundC), address(usdc)) - surplusC0, advanceC, "C's booking");
        assertEq(clearingHouse.pendingLiqPenalties(address(feeRouter), address(usdc)) - pendingA0, penaltyA, "A's router");
        assertEq(clearingHouse.pendingLiqPenalties(address(routerC), address(usdc)) - pendingC0, penaltyC, "C's router");
        assertEq(badDebt0 - clearingHouse.totalBadDebt(), penaltyA + penaltyC, "recovered shares still bad debt");

        // after both sweeps each fund holds at least what it held before it advanced anything
        clearingHouse.sweepRecoveredAdvances(address(insuranceFund), address(usdc));
        clearingHouse.sweepRecoveredAdvances(address(fundC), address(usdc));
        assertGe(_tracked(insuranceFund), trackedA0, "A's fund not repaid");
        assertGe(_tracked(fundC), trackedC0, "C's fund not repaid");
    }

    function test_PartialRepaymentPaysAdvancesFirstOldestMarketFirst() public {
        (uint256 advanceA, uint256 advanceC) = _liquidateBoth();
        (, uint256 penaltyA) = _owedFor(ETH_PERP);
        (, uint256 penaltyC) = _owedFor(MARKET_C);
        uint256 surplusA0 = clearingHouse.recoveredAdvances(address(insuranceFund), address(usdc));
        uint256 surplusC0 = clearingHouse.recoveredAdvances(address(fundC), address(usdc));

        // a deposit that covers A's advance and half of C's
        fundAndDeposit(dave, advanceA + advanceC / 2);
        clearingHouse.recoupLiquidationDebt(dave, address(usdc));
        assertEq(getCollateralBalance(dave), 0, "balance left");
        assertEq(clearingHouse.recoveredAdvances(address(insuranceFund), address(usdc)) - surplusA0, advanceA, "A's advance not repaid first");
        assertEq(clearingHouse.recoveredAdvances(address(fundC), address(usdc)) - surplusC0, advanceC / 2, "C's booking");
        (uint256 leftA, uint256 leftPenaltyA) = _owedFor(ETH_PERP);
        (uint256 leftC, uint256 leftPenaltyC) = _owedFor(MARKET_C);
        assertEq(leftA, 0);
        assertEq(leftC, advanceC - advanceC / 2);
        assertEq(leftPenaltyA, penaltyA, "penalty share paid before the advances");
        assertEq(leftPenaltyC, penaltyC, "penalty share paid before the advances");
        (uint256 owed, uint256 owedPenalty,) = clearingHouse.liquidationDebts(dave, address(usdc));
        assertEq(owed, leftC, "total advance");
        assertEq(owedPenalty, penaltyA + penaltyC, "total penalty share");

        // the rest of C's advance, then both penalty shares, each to its own router
        uint256 pendingA0 = clearingHouse.pendingLiqPenalties(address(feeRouter), address(usdc));
        uint256 pendingC0 = clearingHouse.pendingLiqPenalties(address(routerC), address(usdc));
        fundAndDeposit(dave, leftC + penaltyA + penaltyC);
        clearingHouse.recoupLiquidationDebt(dave, address(usdc));
        assertEq(clearingHouse.recoveredAdvances(address(insuranceFund), address(usdc)) - surplusA0, advanceA, "A booked C's advance");
        assertEq(clearingHouse.recoveredAdvances(address(fundC), address(usdc)) - surplusC0, advanceC, "C's advance");
        assertEq(clearingHouse.pendingLiqPenalties(address(feeRouter), address(usdc)) - pendingA0, penaltyA, "A's router");
        assertEq(clearingHouse.pendingLiqPenalties(address(routerC), address(usdc)) - pendingC0, penaltyC, "C's router");
        (owed, owedPenalty,) = clearingHouse.liquidationDebts(dave, address(usdc));
        assertEq(owed + owedPenalty, 0, "debt left");
        vm.expectRevert();
        clearingHouse.liquidationDebtRecipients(dave, address(usdc), 0);
    }
}
