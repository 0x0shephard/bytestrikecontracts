// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {vAMM} from "../../src/vAMM.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {Calculations} from "../../src/Libraries/Calculations.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";

// Credits below the RAY share index (a funding credit from the pot, a depositMargin top-up) reserve
// only the value of what the balance actually grew by, so an account whose balance exactly backed its
// reserved margin still backs it, and settledMargin replays the credit exactly.
contract SubRayCreditBackingFuzzTest is BaseTest {
    bytes32 internal constant MARKET_A = keccak256("Q6-A");
    bytes32 internal constant MARKET_B = keccak256("Q6-B");
    MockERC20 internal q;
    MockOracle internal oracleA;
    MockOracle internal oracleB;
    address internal whale;

    function setUp() public override {
        super.setUp();
        whale = makeAddr("whale");
        vm.startPrank(admin);
        q = new MockERC20("Q6", "Q6", 6);
        oracle.setSymbolPrice("Q6", 1e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(q),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: type(uint128).max,
                accountCap: type(uint128).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "Q6"
            })
        );
        InsuranceFund fund = new InsuranceFund(address(q), address(clearingHouse));
        FeeRouter router = new FeeRouter(address(q), address(fund), treasury, address(clearingHouse), 5000, 3000);
        fund.setFeeRouter(address(router), true);
        fund.setAuthorized(address(clearingHouse), true);
        oracleA = _market(MARKET_A, address(router), address(fund));
        oracleB = _market(MARKET_B, address(router), address(fund));
        vm.stopPrank();
    }

    function _market(bytes32 id, address router, address fund) internal returns (MockOracle o) {
        o = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (address(clearingHouse), address(o), INITIAL_ETH_PRICE, INITIAL_BASE_RESERVE, LIQUIDITY_INDEX,
             VAMM_FEE_BPS, FUNDING_MAX_BPS_PER_HOUR, FUNDING_K)
        );
        vAMM v = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        v.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(IMarketRegistry.AddMarketConfig({
            marketId: id, vamm: address(v), oracle: address(o), baseAsset: address(weth), quoteToken: address(q),
            baseUnit: 1e18, feeBps: TRADE_FEE_BPS, feeRouter: router, insuranceFund: fund}));
        clearingHouse.setRiskParams(id, 1000, 500, 200, PENALTY_CAP, 0, 0);
    }

    function _dep(address who, uint256 amt) internal {
        q.mint(who, amt);
        vm.startPrank(who);
        q.approve(address(vault), amt);
        clearingHouse.deposit(address(q), amt);
        vm.stopPrank();
    }

    function _sm(bytes32 mid) internal returns (uint256 d, int256 m) {
        vm.prank(address(clearingHouse));
        bytes memory ret = clearingHouse.delegateView(abi.encodeWithSignature("settledMargin(address,bytes32)", alice, mid));
        (d, m) = abi.decode(ret, (uint256, int256));
    }

    function _value() internal view returns (uint256) {
        return vault.getTokenValueX18(address(q), vault.balanceOf(alice, address(q)));
    }

    /// Lowers the share index below RAY, opens alice long on A and B, and leaves her balance worth
    /// exactly her reserved margin (the rest moved into `sink`'s margin).
    function _setup(uint256 lossSalt, uint256 dust, bytes32 sink) internal {
        _dep(makeAddr("dave"), 1_000e6 + 7);
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(q), bound(lossSalt, 1, 999e6));
        assertLt(vault.lossIndex(address(q)), 1e27, "index not below RAY");
        _dep(whale, 100_000e6);
        _dep(alice, 1_000e6);
        for (uint256 i; i < dust % 4; ++i) _dep(alice, 2);
        vm.prank(whale);
        clearingHouse.openPosition(MARKET_A, false, 10e18, 0, block.timestamp);
        vm.startPrank(alice);
        clearingHouse.openPosition(MARKET_A, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 1e18, 0, block.timestamp);
        uint256 res = clearingHouse._totalReservedMargin(alice);
        clearingHouse.addMargin(sink, _value() - res);
        vm.stopPrank();
        assertEq(clearingHouse._totalReservedMargin(alice), _value(), "not exactly backed");
    }

    /// A funding credit paid from A's pot keeps the account exactly backed, and the view taken before
    /// the settlement matches the state after it.
    function testFuzz_SubRayFundingCreditKeepsBacking(uint256 lossSalt, uint256 dust, uint256 secs) public {
        _setup(lossSalt, dust, MARKET_A);
        // Index above mark: shorts (whale) pay longs (alice) on A; B is held at its mark.
        oracleA.setPrice(2_200e18);
        clearingHouse.settleFunding(MARKET_A, whale);
        clearingHouse.settleFunding(MARKET_B, alice);
        vm.warp(vm.getBlockTimestamp() + bound(secs, 1, 2 hours));
        clearingHouse.settleFunding(MARKET_A, whale);

        (uint256 dA, int256 mA) = _sm(MARKET_A);
        (uint256 dB, int256 mB) = _sm(MARKET_B);
        bool liqB = clearingHouse.isLiquidatable(alice, MARKET_B);
        clearingHouse.settleFunding(MARKET_A, alice);

        assertLe(clearingHouse._totalReservedMargin(alice), _value(), "credit reserved more than the balance gained");
        (uint256 dA2, int256 mA2) = _sm(MARKET_A);
        (uint256 dB2, int256 mB2) = _sm(MARKET_B);
        assertEq(dA2, dA, "debt A");
        assertEq(mA2, mA, "margin A");
        assertEq(dB2, dB, "debt B");
        assertEq(mB2, mB, "margin B");
        assertEq(clearingHouse.isLiquidatable(alice, MARKET_B), liqB, "liq B");
    }

    /// A depositMargin top-up keeps the account exactly backed whatever the share rounding. The free
    /// collateral sits in B, and A's index falls so A has room below its initial margin.
    function testFuzz_SubRayDepositMarginKeepsBacking(uint256 lossSalt, uint256 dust, uint256 amount) public {
        _setup(lossSalt, dust, MARKET_B);
        oracleA.setPrice(1_900e18);
        amount = bound(amount, 2, 10e6);
        q.mint(alice, amount);
        uint256 bal = vault.balanceOf(alice, address(q));
        uint256 marginA = clearingHouse.getPosition(alice, MARKET_A).margin;
        vm.startPrank(alice);
        q.approve(address(vault), amount);
        clearingHouse.depositMargin(MARKET_A, amount);
        {
            uint256 grown = vault.balanceOf(alice, address(q)) - bal;
            assertEq(
                clearingHouse.getPosition(alice, MARKET_A).margin - marginA,
                vault.getTokenValueX18(address(q), grown),
                "margin added != value of the balance growth"
            );
            assertLe(clearingHouse._totalReservedMargin(alice), _value(), "top-up reserved more than the balance gained");
        }
        vm.stopPrank();
    }
}

import {ClearingHouseLogic} from "../../src/ClearingHouseLogic.sol";
import {ClearingHouseViews} from "../../src/ClearingHouseViews.sol";

/// @dev Test-only harness exposing internal _drawSurplusMargin (removed from production ClearingHouseViews).
contract DrawSurplusViewsHarness is ClearingHouseViews {
    function drawSurplusMargin(address account, address quoteToken, uint256 need, uint256 balanceLeft, bytes32 skipMarket)
        external
        returns (uint256)
    {
        return _drawSurplusMargin(account, quoteToken, need, balanceLeft, skipMarket);
    }
}

// A surplus draw (ClearingHouseLogicBase._drawSurplusMargin, run as _collectQuote runs it, followed by
// the seize of the units drawn) never leaves a position that was healthy before it liquidatable, with
// the quote token priced below par (the account underbacked) or at par.
contract SurplusDrawKeepsDonorsHealthyFuzzTest is BaseTest {
    bytes32 internal constant MARKET_B = keccak256("D-B");
    bytes32 internal constant MARKET_C = keccak256("D-C");
    MockOracle internal oracleB;
    MockOracle internal oracleC;

    function setUp() public override {
        super.setUp();
        (address logic,,) = clearingHouse.modules();
        address viewsAddr = ClearingHouseLogic(logic).viewsModule();
        vm.etch(viewsAddr, address(new DrawSurplusViewsHarness()).code);
        vm.startPrank(admin);
        oracleB = _market(MARKET_B);
        oracleC = _market(MARKET_C);
        vm.stopPrank();
    }

    function _market(bytes32 id) internal returns (MockOracle o) {
        o = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (address(clearingHouse), address(o), INITIAL_ETH_PRICE, INITIAL_BASE_RESERVE, LIQUIDITY_INDEX,
             VAMM_FEE_BPS, FUNDING_MAX_BPS_PER_HOUR, FUNDING_K)
        );
        vAMM v = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        v.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(IMarketRegistry.AddMarketConfig({
            marketId: id, vamm: address(v), oracle: address(o), baseAsset: address(weth), quoteToken: address(usdc),
            baseUnit: 1e18, feeBps: TRADE_FEE_BPS, feeRouter: address(feeRouter), insuranceFund: address(insuranceFund)}));
        clearingHouse.setRiskParams(id, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE);
    }

    function testFuzz_SurplusDrawKeepsDonorsHealthy(
        uint256 quotePx,
        uint256 pxA,
        uint256 pxB,
        uint256 pxC,
        uint256 need,
        uint256 sizeC
    ) public {
        fundAndDeposit(alice, 2_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_C, true, uint128(bound(sizeC, 1e18, 5e18)), 0, block.timestamp);
        uint256 free0 = getCollateralBalance(alice) - clearingHouse._totalReservedMargin(alice);
        clearingHouse.withdraw(address(usdc), free0);
        vm.stopPrank();

        oracle.setSymbolPrice("USDC", bound(quotePx, 0.5e18, 1e18));
        setOraclePrice(bound(pxA, 1_900e18, 3_000e18));
        oracleB.setPrice(bound(pxB, 1_900e18, 3_000e18));
        oracleC.setPrice(bound(pxC, 1_900e18, 9_000e18));

        bytes32[3] memory ids = [ETH_PERP, MARKET_B, MARKET_C];
        bool[3] memory healthy;
        for (uint256 i; i < 3; ++i) healthy[i] = !clearingHouse.isLiquidatable(alice, ids[i]);

        uint256 balance = getCollateralBalance(alice);
        need = bound(need, 1, balance);
        vm.prank(address(clearingHouse));
        bytes memory ret = clearingHouse.delegateView(
            abi.encodeWithSignature(
                "drawSurplusMargin(address,address,uint256,uint256,bytes32)", alice, address(usdc), need, balance, bytes32(0)
            )
        );
        uint256 drawn = abi.decode(ret, (uint256));
        assertLe(drawn, need, "drew more than asked");
        if (drawn != 0) {
            vm.prank(address(clearingHouse));
            vault.seize(alice, treasury, address(usdc), drawn);
        }
        for (uint256 i; i < 3; ++i) {
            if (healthy[i]) assertFalse(clearingHouse.isLiquidatable(alice, ids[i]), "healthy donor left liquidatable");
        }
    }
}
