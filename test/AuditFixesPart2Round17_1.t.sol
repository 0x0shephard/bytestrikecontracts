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

// The auditor's fixture. Planned parameters: six-decimal USDC with a 1% haircut, 10% initial and 5% maintenance margin and a 2%
// liquidation penalty. Market A is a synthetic 2,000 market whose CuOracle owner reveals the index, market
// B uses the documented H100 index, reserve and 20 bps fee with a publisher. Both share one insurance fund
abstract contract Round17DebtorCloseBase is Test {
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
    uint256 internal constant LOWERED_B = 40934e14;
    uint128 internal constant SIZE_A = 1e18;
    uint128 internal constant SIZE_B = 800e18;
    uint128 internal constant SIZE_C = 1_500e18;
    uint256 internal constant IMR_BPS = 1000;
    uint256 internal constant MMR_BPS = 500;
    uint256 internal constant PENALTY_BPS = 200;
    uint256 internal constant PENALTY_CAP = 10_000e18;
    uint128 internal constant LIQUIDITY_INDEX = 1e24;

    /// @dev Alice's B position: a long that gains from a 3% rise of the index, or a short that gains
    ///      from a 3% fall
    function _aliceLong() internal pure virtual returns (bool) {
        return true;
    }

    function _aliceDeposit() internal pure virtual returns (uint256) {
        return 600e6;
    }

    /// @dev B's index after its 3% move in alice's favour
    function _indexB() internal pure returns (uint256) {
        return _aliceLong() ? RAISED_B : LOWERED_B;
    }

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

        // alice holds 600 USDC, bob trades marks to the index, charlie is an independently funded B trader
        // on the other side
        _fundAndDeposit(alice, _aliceDeposit());
        _fundAndDeposit(bob, 900_000e6);
        _fundAndDeposit(charlie, 200_000e6);
        vm.prank(charlie);
        clearingHouse.openPosition(MARKET_B, !_aliceLong(), SIZE_C, 0);
        vm.startPrank(alice);
        clearingHouse.openPosition(MARKET_A, true, SIZE_A, 0);
        clearingHouse.openPosition(MARKET_B, _aliceLong(), SIZE_B, 0);
        vm.stopPrank();

        // B's publisher reveals a permitted 3% move in alice's favour and bob trades B's mark to it
        vm.startPrank(publisher);
        _commitReveal(cuB, ASSET_B, _indexB(), bytes32(uint256(2)));
        vm.stopPrank();
        _moveMark(MARKET_B, _indexB());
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
        _tradeMarkTo(bob, marketId, target);
    }

    function _tradeMarkTo(address trader, bytes32 marketId, uint256 target) internal {
        vAMM amm = marketId == MARKET_A ? vammA : vammB;
        (uint256 x, uint256 y) = amm.getReserves();
        uint256 xTarget = _sqrt((x * y / target) * 1e18);
        if (xTarget == x) return;
        vm.prank(trader);
        clearingHouse.openPosition(marketId, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0);
    }

    // alice's A long is liquidated after a gap of A's index, leaving her in debt next to her B position
    function _createDebt() internal returns (uint256 debt) {
        _gapIndexA();
        _moveMark(MARKET_A, GAPPED_A);
        _liquidateA();
        debt = _debt();
        assertGt(debt, 0, "no debt");
    }

    function _debt() internal view returns (uint256) {
        (uint256 insurance, uint256 penalty,) = clearingHouse.liquidationDebts(alice, address(usdc));
        return insurance + penalty;
    }

    function _sizeB() internal view returns (uint256) {
        int256 size = clearingHouse.getPosition(alice, MARKET_B).size;
        return uint256(size >= 0 ? size : -size);
    }

    function _aliceCloses(uint256 size) internal {
        vm.prank(alice);
        clearingHouse.closePosition(MARKET_B, uint128(size), 0);
    }

    // The liquidation took alice's whole balance, so the margin of her B position has nothing behind
    // it and a partial close is refused until what stays open is backed again (an older rule, which
    // a debtor meets like anyone else). She deposits that backing; it is not collected for the debt
    // while it only covers reserved margin.
    function _backMargin() internal {
        uint256 margin = clearingHouse.getPosition(alice, MARKET_B).margin;
        _fundAndDeposit(alice, margin * 10_000 / 9_900 / 1e12 + 1);
        clearingHouse.recoupLiquidationDebt(alice, address(usdc));
    }

    function _expectMarkMoved() internal {
        vm.expectPartialRevert(bytes4(keccak256("MarkMovedAgainstDebtor(uint256,uint256)")));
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



/// @notice Finding 1, rounds 17 and 18: while an account owes liquidation debt, a close or a reduction
///         that leaves debt unpaid must start from a mark that was not moved against the account (for
///         a long: at or above the index and the vAMM's recent high), so a second account cannot move
///         the mark first and carry the value the debt is repaid from away. Round 17 bounded the
///         average fill by the liquidation price band; round 18 replaced that with the starting mark
///         (test/AuditFixesPart2Round18_1.t.sol), and these tests follow it.
contract AuditFixesPart2Round17_1Test is Round17DebtorCloseBase {
    uint128 internal constant DAVE_SIZE = 146e18;
    uint256 internal constant BAND_BPS = 300;
    address internal dave;

    function setUp() public override {
        super.setUp();
        dave = makeAddr("dave inside band");
        _fundAndDeposit(dave, 20_000e6);
    }

    function _floor() internal pure returns (uint256) {
        return RAISED_B * (10_000 - BAND_BPS) / 10_000;
    }

    // a normal close: the whole long at once repays the debt in full, so its own price impact,
    // which is the account's own cost, is not bounded
    function test_PlainCloseRepaysTheDebtInFull() public {
        _createDebt();
        _aliceCloses(SIZE_B);
        assertEq(_debt(), 0, "plain close leaves debt");
        assertEq(_sizeB(), 0);
    }

    // the round 17 sandwich: a second account moves the mark to just inside the liquidation price
    // band, and the debtor's close from there would leave debt unpaid
    function test_CloseAfterAMarkMoveInsideTheBandReverts() public {
        uint256 initialDebt = _createDebt();
        vm.prank(dave);
        clearingHouse.openPosition(MARKET_B, false, DAVE_SIZE, 0);
        uint256 mark = vammB.getMarkPrice();
        assertGe(mark, _floor(), "mark outside the band");
        assertLt(mark, _floor() * 1002 / 1000, "mark not at the band's edge");

        _expectMarkMoved();
        _aliceCloses(SIZE_B);
        // nor through openPosition
        vm.prank(alice);
        _expectMarkMoved();
        clearingHouse.openPosition(MARKET_B, false, SIZE_B, 0);
        assertEq(_debt(), initialDebt, "debt changed");
        assertEq(_sizeB(), SIZE_B, "long changed");

        // once the mark is back at the index the same close repays everything
        vm.prank(dave);
        clearingHouse.closePosition(MARKET_B, DAVE_SIZE, 0);
        _moveMark(MARKET_B, RAISED_B);
        _aliceCloses(SIZE_B);
        assertEq(_debt(), 0, "close at the index left debt");
    }

    // a second account holding the mark under the index gets nothing: at the band's edge, or a
    // tenth of a percent under the index, no step that leaves debt goes through, and with the mark
    // back at the index it does
    function test_NoStepGoesThroughFromAMarkHeldUnderTheIndex() public {
        _createDebt();
        _backMargin();
        uint256 debt = _debt();
        assertGt(debt, 0, "backing repaid the debt");
        uint256 step = SIZE_B / 80;

        _tradeMarkTo(dave, MARKET_B, _floor() * 10_015 / 10_000);
        _expectMarkMoved();
        _aliceCloses(step);
        _tradeMarkTo(dave, MARKET_B, RAISED_B * 9_990 / 10_000);
        _expectMarkMoved();
        _aliceCloses(step);
        vm.prank(alice);
        _expectMarkMoved();
        clearingHouse.openPosition(MARKET_B, false, uint128(step), 0);
        assertEq(_debt(), debt, "debt changed");

        _tradeMarkTo(dave, MARKET_B, RAISED_B);
        _aliceCloses(step);
        assertLt(_debt(), debt, "step repaid nothing");
        assertGt(_debt(), 0, "step repaid everything, nothing was checked");
    }

    // an honest debtor makes progress in steps: after a step the mark stands where the step left
    // it, under the index, so the next one waits until the market has traded it back, and the steps
    // repay the debt
    function test_PartialClosesRepayTheDebtStepByStep() public {
        _createDebt();
        _backMargin();
        uint256 debt = _debt();
        uint256 step = SIZE_B / 8;

        // an eighth of the long fills about 1% under the index
        _aliceCloses(step);
        assertEq(_sizeB(), SIZE_B - step);
        assertLt(_debt(), debt, "step repaid nothing");
        assertGt(_debt(), 0, "one step repaid everything");
        debt = _debt();

        // the mark now sits where that step left it: the next one waits for it to come back
        _expectMarkMoved();
        _aliceCloses(step);
        while (_sizeB() != 0) {
            _moveMark(MARKET_B, RAISED_B);
            _aliceCloses(step);
            assertLe(_debt(), debt, "debt grew");
            debt = _debt();
        }
        assertEq(debt, 0, "steps left debt");
    }

    // a mark the market has traded above the index is no obstacle: the debtor's long closes from
    // it though debt is left
    function test_CloseFromAMarkAboveTheIndexGoesThrough() public {
        _createDebt();
        _backMargin();
        _moveMark(MARKET_B, RAISED_B * 115 / 100);
        _aliceCloses(SIZE_B / 8);
        assertGt(_debt(), 0, "debt repaid, nothing was checked");
        assertEq(_sizeB(), SIZE_B * 7 / 8);
    }

    // the check lifts with the debt: once it is paid the account trades as any other
    function test_NoCheckOnceTheDebtIsPaid() public {
        uint256 debt = _createDebt();
        _backMargin();
        _fundAndDeposit(alice, debt);
        clearingHouse.recoupLiquidationDebt(alice, address(usdc));
        assertEq(_debt(), 0);
        vm.prank(dave);
        clearingHouse.openPosition(MARKET_B, false, DAVE_SIZE, 0);
        _aliceCloses(SIZE_B / 2);
        assertEq(_sizeB(), SIZE_B / 2);
    }
}

/// @notice The same with the debtor short: its profitable short is closed by buying, so the mark it
///         starts from may not be above the index or the vAMM's recent low.
contract AuditFixesPart2Round17_1ShortTest is Round17DebtorCloseBase {
    uint128 internal constant DAVE_SIZE = 146e18;
    address internal dave;

    function _aliceLong() internal pure override returns (bool) {
        return false;
    }

    // the short is opened above the index, after the other side's buying, and needs more margin
    function _aliceDeposit() internal pure override returns (uint256) {
        return 720e6;
    }

    function setUp() public override {
        super.setUp();
        dave = makeAddr("dave inside band");
        _fundAndDeposit(dave, 20_000e6);
    }

    function test_PlainCloseOfAShortRepaysTheDebtInFull() public {
        _createDebt();
        _aliceCloses(SIZE_B);
        assertEq(_debt(), 0, "plain close leaves debt");
    }

    // the short's close buys: a step that leaves debt is refused once a second account has bought
    // the mark up, however little, and goes through with the mark back at the index
    function test_StepOfAShortNeedsAnUnmovedMark() public {
        _createDebt();
        _backMargin();
        uint256 debt = _debt();
        assertGt(debt, 0, "backing repaid the debt");
        uint256 step = SIZE_B / 80;

        _tradeMarkTo(dave, MARKET_B, LOWERED_B * 10_010 / 10_000);
        _expectMarkMoved();
        _aliceCloses(step);
        vm.prank(alice);
        _expectMarkMoved();
        clearingHouse.openPosition(MARKET_B, true, uint128(step), 0);
        _expectMarkMoved();
        _aliceCloses(step * 10);

        _tradeMarkTo(dave, MARKET_B, LOWERED_B);
        _aliceCloses(step);
        assertGt(_debt(), 0, "step repaid everything, nothing was checked");
        assertLt(_debt(), debt, "step repaid nothing");
    }

    function test_PartialClosesOfAShortRepayTheDebtStepByStep() public {
        _createDebt();
        _backMargin();
        uint256 debt = _debt();
        assertGt(debt, 0, "backing repaid the debt");
        uint256 step = SIZE_B / 8;
        while (_sizeB() != 0) {
            _moveMark(MARKET_B, LOWERED_B);
            _aliceCloses(step);
            assertLe(_debt(), debt, "debt grew");
            debt = _debt();
        }
        assertEq(debt, 0, "steps left debt");
    }

    // a mark the market has traded below the index is no obstacle to a debtor's short
    function test_CloseOfAShortFromAMarkBelowTheIndexGoesThrough() public {
        _createDebt();
        _backMargin();
        _moveMark(MARKET_B, LOWERED_B * 85 / 100);
        _aliceCloses(SIZE_B / 80);
        assertGt(_debt(), 0, "debt repaid, nothing was checked");
    }
}
