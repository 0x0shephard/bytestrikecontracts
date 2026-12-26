// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {BaseTest} from "./BaseTest.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Audit finding 93: a vAMM proxy initialized with a nonzero swap fee before the fee was fixed
///         at 0 prices its swaps as a fee-free vAMM does, so the size bounds that assume no fee hold.
contract FinalPortsLegacyFeeTest is BaseTest {
    uint256 internal constant FEE_SLOT = 5;

    /// @dev Writes `fee` into the stored feeBps, as a proxy initialized before the rule would hold it.
    function _setLegacyFee(uint16 fee) internal {
        bytes32 word = vm.load(address(vamm), bytes32(FEE_SLOT));
        word = (word & ~bytes32(uint256(0xffff))) | bytes32(uint256(fee));
        vm.store(address(vamm), bytes32(FEE_SLOT), word);
        assertEq(vamm.feeBps(), fee, "feeBps slot");
    }

    function _swap(bool buy, uint128 size) internal returns (int256 baseDelta, int256 quoteDelta) {
        vm.prank(address(clearingHouse));
        (baseDelta, quoteDelta,) = buy ? vamm.buyBase(size, 0) : vamm.sellBase(size, 0);
    }

    function _check(bool buy, uint128 size) internal {
        uint256 snap = vm.snapshotState();
        (int256 refBase, int256 refQuote) = _swap(buy, size);
        vm.revertToState(snap);
        _setLegacyFee(30);
        (int256 base_, int256 quote_) = _swap(buy, size);
        assertEq(base_, refBase, "base");
        assertEq(quote_, refQuote, "quote");
        assertEq(vamm.feeGrowthGlobalX128(), 0, "no swap fee accrues");
    }

    function test_LegacyFeeBuyPricesAsFeeFree() public {
        _check(true, 5e18);
    }

    function test_LegacyFeeSellPricesAsFeeFree() public {
        _check(false, 5e18);
    }

    function test_LegacyFeeDustPricesAsFeeFree() public {
        _check(true, 3);
        _check(false, 3);
    }
}

/// @notice Audit finding 93: a close of a few wei of a position whose equity sits below its initial
///         margin is not held to the initial margin check by the fixed rounding charge its realized
///         PnL carries, which exceeds the closed slice's margin of 0 wei.
contract FinalPortsTinyCloseTest is BaseTest {
    bytes32 internal constant CHEAP = keccak256("CHEAP-PERP");
    vAMM internal cheapVamm;
    MockOracle internal cheapIndex;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        cheapIndex = new MockOracle(0.5e18, 18);
        cheapIndex.setMarketRegistry(address(marketRegistry));
        cheapVamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (address(clearingHouse), address(cheapIndex), 0.5e18, 1_000e18, LIQUIDITY_INDEX, 0, 100, 1e18)
                    )
                )
            )
        );
        cheapVamm.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: CHEAP,
                vamm: address(cheapVamm),
                oracle: address(cheapIndex),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(CHEAP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 0);
        vm.stopPrank();
        fundAndDeposit(alice, 1_000e18);
    }

    /// The long's equity is below its initial margin only from its own open's price impact at the
    /// index; closing 3 wei realizes no curve loss, only the rounding charge.
    function test_TinyPartialCloseBelowInitialMarginPasses() public {
        vm.startPrank(alice);
        clearingHouse.openPosition(CHEAP, true, 10e18, 0, block.timestamp);
        vm.roll(block.number + 1);
        clearingHouse.closePosition(CHEAP, 3, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, CHEAP).size, 10e18 - 3);
        clearingHouse.closePosition(CHEAP, 1e18, 0, block.timestamp);
        vm.stopPrank();
        assertEq(clearingHouse.getPosition(alice, CHEAP).size, 9e18 - 3);
    }
}

/// @notice BaseTest plus a market quoted in a 6-decimal token (USDC6, $1, no haircut): 10% initial and
///         5% maintenance margin, no liquidation penalty, `FEE6_BPS` trade fee. Alice holds 50,000 USDC6.
abstract contract FinalPortsSixDecimalBase is BaseTest {
    bytes32 internal constant M6 = keccak256("ETH-USDC6");
    uint256 internal constant U6 = 1e6;
    uint256 internal constant UNIT6_X18 = 1e12;
    uint16 internal constant FEE6_BPS = 30;

    MockERC20 internal usdc6;
    vAMM internal vamm6;
    FeeRouter internal router6;
    InsuranceFund internal fund6;

    function setUp() public virtual override {
        super.setUp();
        vm.startPrank(admin);
        usdc6 = new MockERC20("USD Coin 6", "USDC6", 6);
        oracle.setSymbolPrice("USDC6", 1e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc6),
                baseUnit: U6,
                haircutBps: 0,
                liqIncentiveBps: 200,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC6"
            })
        );
        MockOracle index6 = new MockOracle(INITIAL_ETH_PRICE, 18);
        index6.setMarketRegistry(address(marketRegistry));
        vamm6 = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (
                            address(clearingHouse),
                            address(index6),
                            INITIAL_ETH_PRICE,
                            INITIAL_BASE_RESERVE,
                            LIQUIDITY_INDEX,
                            VAMM_FEE_BPS,
                            FUNDING_MAX_BPS_PER_HOUR,
                            FUNDING_K
                        )
                    )
                )
            )
        );
        fund6 = new InsuranceFund(address(usdc6), address(clearingHouse));
        router6 = new FeeRouter(address(usdc6), address(fund6), treasury, address(clearingHouse), 5_000, 5_000);
        fund6.setFeeRouter(address(router6), true);
        vamm6.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: M6,
                vamm: address(vamm6),
                oracle: address(index6),
                baseAsset: address(weth),
                quoteToken: address(usdc6),
                baseUnit: 1e18,
                feeBps: FEE6_BPS,
                feeRouter: address(router6),
                insuranceFund: address(fund6)
            })
        );
        clearingHouse.setRiskParams(M6, 1_000, 500, 0, 0, 0, 0);
        vm.stopPrank();

        usdc6.mint(alice, 50_000 * U6);
        vm.startPrank(alice);
        usdc6.approve(address(vault), 50_000 * U6);
        clearingHouse.deposit(address(usdc6), 50_000 * U6);
        vm.stopPrank();
    }
}

/// @notice The same tiny close on a 6-decimal quote token, where the rounding charge is collected as a
///         whole token unit (1e12 value-wei) rather than a few value-wei.
contract FinalPortsTinyCloseSixDecimalTest is FinalPortsSixDecimalBase {
    bytes32 internal constant CHEAP6 = keccak256("CHEAP-USDC6");

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        MockOracle cheapIndex = new MockOracle(0.5e18, 18);
        cheapIndex.setMarketRegistry(address(marketRegistry));
        vAMM cheapVamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (address(clearingHouse), address(cheapIndex), 0.5e18, 1_000e18, LIQUIDITY_INDEX, 0, 100, 1e18)
                    )
                )
            )
        );
        cheapVamm.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: CHEAP6,
                vamm: address(cheapVamm),
                oracle: address(cheapIndex),
                baseAsset: address(weth),
                quoteToken: address(usdc6),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(router6),
                insuranceFund: address(fund6)
            })
        );
        clearingHouse.setRiskParams(CHEAP6, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 0);
        vm.stopPrank();
    }

    function test_TinyPartialCloseBelowInitialMarginPassesSixDecimals() public {
        vm.startPrank(alice);
        clearingHouse.openPosition(CHEAP6, true, 10e18, 0, block.timestamp);
        vm.roll(block.number + 1);
        clearingHouse.closePosition(CHEAP6, 3, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, CHEAP6).size, 10e18 - 3);
        clearingHouse.closePosition(CHEAP6, 1e18, 0, block.timestamp);
        vm.stopPrank();
        assertEq(clearingHouse.getPosition(alice, CHEAP6).size, 9e18 - 3);
    }
}

/// @notice Audit finding 88 on a 6-decimal quote token: fillOpen checks amountLimit against the trade
///         fee in the whole token units it collects, so the quote plus the fee taken never exceeds it.
contract FinalPortsSixDecimalLimitTest is FinalPortsSixDecimalBase {
    uint128 internal constant SIZE = 1e18 + 7;

    /// @dev The curve quote of buying SIZE and its fee at the market rate (X18, not unit-rounded).
    function _quoteAndFee() internal view returns (uint256 curveQuote, uint256 feeX18) {
        (uint256 x, uint256 y) = vamm6.getReserves();
        curveQuote = Calculations.mulDivRoundingUp(uint256(SIZE), y * 10_000, x - uint256(SIZE));
        curveQuote = Calculations.mulDivRoundingUp(curveQuote, 1, 10_000);
        feeX18 = Calculations.mulDivRoundingUp(curveQuote, FEE6_BPS, 10_000);
    }

    /// A limit that covers the fee's value but not the whole unit collected for it is refused.
    function test_SixDecimalLimitBelowUnitRoundedFeeRefused() public {
        (uint256 curveQuote, uint256 feeX18) = _quoteAndFee();
        assertGt(feeX18 % UNIT6_X18, 0);
        vm.prank(alice);
        vm.expectRevert(bytes("slippage"));
        clearingHouse.openPosition(M6, true, SIZE, curveQuote + feeX18, block.timestamp);
    }

    /// A limit that covers the unit-rounded fee passes, and the fee collected is exactly that.
    function test_SixDecimalFeeCollectedWithinLimit() public {
        (uint256 curveQuote, uint256 feeX18) = _quoteAndFee();
        uint256 feeUnits = (feeX18 + UNIT6_X18 - 1) / UNIT6_X18;
        uint256 limit = curveQuote + feeUnits * UNIT6_X18;
        uint256 balBefore = vault.balanceOf(alice, address(usdc6));
        vm.prank(alice);
        clearingHouse.openPosition(M6, true, SIZE, limit, block.timestamp);
        uint256 seized = balBefore - vault.balanceOf(alice, address(usdc6));
        assertEq(seized, feeUnits);
        assertLe(curveQuote + seized * UNIT6_X18, limit);
    }
}

/// @dev Prices only USDC.
contract FinalPortsStrictOracle {
    function getPrice(string memory symbol) external pure returns (uint256) {
        if (keccak256(bytes(symbol)) == keccak256(bytes("USDC"))) return 1e18;
        revert("no feed");
    }
}

/// @dev A clearing house double reporting open interest per quote token.
contract FinalPortsOpenInterestCH {
    address public vault;
    mapping(address => bool) public oi;

    function setVault(address v) external {
        vault = v;
    }

    function setOpenInterest(address token, bool on) external {
        oi[token] = on;
    }

    function hasOpenInterest(address token) external view returns (bool) {
        return oi[token];
    }

    function pokeQuoteMarkets(address) external {}
}

/// @notice Audit finding 103: setOracle requires a price for a token with no liability while a market
///         quoted in it still has open interest (its holders wiped out while positions stay open).
contract FinalPortsSetOracleOpenInterestTest is Test {
    function test_SetOracleRequiresPriceForTokenWithOpenInterest() public {
        CollateralVault cv = new CollateralVault();
        FinalPortsOpenInterestCH ch = new FinalPortsOpenInterestCH();
        ch.setVault(address(cv));
        cv.setClearinghouse(address(ch));
        MockERC20 tok = new MockERC20("Wiped", "RET", 6);
        cv.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(tok),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "RET"
            })
        );
        assertEq(cv.totalBalances(address(tok)), 0);
        FinalPortsStrictOracle strict = new FinalPortsStrictOracle();

        ch.setOpenInterest(address(tok), true);
        vm.expectRevert(bytes("CV: oracle cannot price"));
        cv.setOracle(address(strict));

        ch.setOpenInterest(address(tok), false);
        cv.setOracle(address(strict));
        assertEq(cv.oracle(), address(strict));
    }

    /// Before a clearing house is wired, no token can have open interest and none needs a price.
    function test_SetOracleWithoutClearingHouse() public {
        CollateralVault cv = new CollateralVault();
        MockERC20 tok = new MockERC20("Fresh", "RET", 6);
        cv.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(tok),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "RET"
            })
        );
        FinalPortsStrictOracle strict = new FinalPortsStrictOracle();
        cv.setOracle(address(strict));
        assertEq(cv.oracle(), address(strict));
    }
}
