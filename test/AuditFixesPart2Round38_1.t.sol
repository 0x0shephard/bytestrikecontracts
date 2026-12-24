// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {BaseTest} from "./BaseTest.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";
import {ClearingHouseLogicBase} from "../src/ClearingHouseLogicBase.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";

/// @notice Point 1: the penalty charge releases margin only for units collected or booked.
contract Round38Finding1Test is Test {
    MockERC20 internal usdc;
    MockERC20 internal weth;
    MockOracle internal oracleA;
    MockOracle internal oracleB;
    MockOracle internal oracleC;
    CollateralVault internal vault;
    MarketRegistry internal registry;
    ClearingHouse internal ch;
    vAMM internal vammA;
    vAMM internal vammB;
    vAMM internal vammC;
    FeeRouter internal feeRouter;
    InsuranceFund internal insuranceFund;

    address internal admin = makeAddr("admin");
    address internal treasury = makeAddr("treasury");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal keeper = makeAddr("keeper");

    bytes32 internal constant MARKET_A = keccak256("MKT-A");
    bytes32 internal constant MARKET_B = keccak256("MKT-B");
    bytes32 internal constant MARKET_C = keccak256("MKT-C");

    function setUp() public {
        vm.startPrank(admin);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockERC20("Base", "BASE", 18);
        oracleA = new MockOracle(100e18, 18);
        oracleB = new MockOracle(100e18, 18);
        oracleC = new MockOracle(100e18, 18);
        oracleA.setSymbolPrice("USDC", 1e18);

        vault = new CollateralVault();
        vault.setOracle(address(oracleA));
        registry = new MarketRegistry();
        oracleA.setMarketRegistry(address(registry));
        oracleB.setMarketRegistry(address(registry));
        oracleC.setMarketRegistry(address(registry));

        ClearingHouseLogic logic = new ClearingHouseLogic();
        ClearingHouse impl = new ClearingHouse(address(logic), address(new ClearingHouseFunding()));
        ch = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(impl),
                    abi.encodeWithSelector(ClearingHouse.initialize.selector, address(vault), address(registry), admin)
                )
            )
        );

        insuranceFund = new InsuranceFund(address(usdc), address(ch));
        feeRouter = new FeeRouter(address(usdc), address(insuranceFund), treasury, address(ch), 5000, 5000);
        insuranceFund.setFeeRouter(address(feeRouter), true);
        vault.setClearinghouse(address(ch));
        registry.setClearingHouse(address(ch));

        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 200,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC"
            })
        );

        vammA = _addMarket(MARKET_A, oracleA, 1000);
        vammB = _addMarket(MARKET_B, oracleB, 2000);
        vammC = _addMarket(MARKET_C, oracleC, 1000);

        ch.setWhitelistedLiquidator(keeper, true);
        vm.stopPrank();

        _deposit(bob, 500_000e6);
    }

    function _addMarket(bytes32 id, MockOracle idxOracle, uint256 imrBps) internal returns (vAMM v) {
        vAMM vImpl = new vAMM();
        v = vAMM(
            address(
                new ERC1967Proxy(
                    address(vImpl),
                    abi.encodeWithSelector(
                        vAMM.initialize.selector,
                        address(ch),
                        address(idxOracle),
                        100e18,
                        100_000e18,
                        uint128(1e24),
                        uint16(0),
                        100,
                        1e18
                    )
                )
            )
        );
        v.setRegistry(address(registry));
        registry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: id,
                vamm: address(v),
                oracle: address(idxOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        ch.setRiskParams(id, imrBps, 500, 200, 1000e18, 0, 0);
    }

    function _deposit(address user, uint256 amt) internal {
        usdc.mint(user, amt);
        vm.startPrank(user);
        usdc.approve(address(vault), amt);
        ch.deposit(address(usdc), amt);
        vm.stopPrank();
    }

    function _shortMarkTo(bytes32 id, vAMM v, uint256 targetPriceX18) internal {
        (uint256 x, uint256 y) = v.getReserves();
        uint256 xTarget = Calculations.sqrt(Calculations.mulDiv(x, y, targetPriceX18 / 1e18));
        vm.prank(bob);
        ch.openPosition(id, false, uint128(xTarget - x), 0, vm.getBlockTimestamp());
    }

    function test_PenaltyReleasesNothingWhenNothingIsCollected() public {
        _deposit(alice, 1_500e6);
        uint256 nowTs = vm.getBlockTimestamp();
        vm.startPrank(alice);
        ch.openPosition(MARKET_A, true, 100e18, 0, nowTs);
        ch.openPosition(MARKET_B, true, 10e18, 0, nowTs);
        ch.openPosition(MARKET_C, true, 1e18, 0, nowTs);
        uint256 keepUnits = (ch._totalReservedMargin(alice) + 1e12 - 1) / 1e12;
        ch.withdraw(address(usdc), vault.balanceOf(alice, address(usdc)) - keepUnits);
        vm.stopPrank();

        // Pause deposits and top up healthy Market B via depositMargin to create a locked top-up
        oracleB.setPrice(90e18);
        vm.prank(admin);
        vault.setPause(address(usdc), true, false);
        usdc.mint(alice, 70e6);
        vm.startPrank(alice);
        usdc.approve(address(vault), 70e6);
        ch.depositMargin(MARKET_B, 70e6);
        vm.stopPrank();
        oracleB.setPrice(100e18);

        // Move Market A down so Alice is liquidatable while Market C has an unreadable index
        _shortMarkTo(MARKET_A, vammA, 91e18);
        oracleA.setPrice(91e18);
        oracleC.setPrice(0);

        uint256 marginBBefore = ch.getPosition(alice, MARKET_B).margin;
        (uint256 lockBBefore,) = ch.marginLocks(alice, MARKET_B);
        assertEq(lockBBefore, 70e18);

        vm.prank(keeper);
        ch.liquidate(alice, MARKET_A, 100e18, 0);
        vm.roll(vm.getBlockNumber() + 1);

        // Nothing was collected for either the keeper or the protocol
        assertEq(ch.getPosition(alice, MARKET_A).size, 0);
        assertEq(vault.balanceOf(keeper, address(usdc)), 0);
        assertEq(vault.balanceOf(address(feeRouter), address(usdc)), 0);
        assertEq(ch.liquidationPenaltyOwedUnits(alice, MARKET_A), 0);

        // and the healthy sibling keeps its margin and its depositMargin lock
        (uint256 lockBAfter,) = ch.marginLocks(alice, MARKET_B);
        assertEq(ch.getPosition(alice, MARKET_B).margin, marginBBefore, "sibling margin released for nothing");
        assertEq(lockBAfter, lockBBefore, "sibling lock erased for nothing");
    }
}

/// @notice Points 2, 6, 8 and 9: debits bound by owed penalty share units.
contract Round38Finding1OwedTest is Test {
    MockERC20 internal usdc;
    MockERC20 internal weth;
    MockOracle internal oracleA;
    MockOracle internal oracleB;
    MockOracle internal oracleC;
    CollateralVault internal vault;
    MarketRegistry internal registry;
    ClearingHouse internal ch;
    vAMM internal vammA;
    vAMM internal vammB;
    vAMM internal vammC;
    FeeRouter internal feeRouter;
    InsuranceFund internal insuranceFund;

    address internal admin = makeAddr("admin");
    address internal treasury = makeAddr("treasury");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal keeper = makeAddr("keeper");

    bytes32 internal constant MARKET_A = keccak256("MKT-A");
    bytes32 internal constant MARKET_B = keccak256("MKT-B");
    bytes32 internal constant MARKET_C = keccak256("MKT-C");

    function setUp() public {
        vm.startPrank(admin);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockERC20("Base", "BASE", 18);
        oracleA = new MockOracle(100e18, 18);
        oracleB = new MockOracle(100e18, 18);
        oracleC = new MockOracle(100e18, 18);
        oracleA.setSymbolPrice("USDC", 1e18);

        vault = new CollateralVault();
        vault.setOracle(address(oracleA));
        registry = new MarketRegistry();
        oracleA.setMarketRegistry(address(registry));
        oracleB.setMarketRegistry(address(registry));
        oracleC.setMarketRegistry(address(registry));

        ClearingHouseLogic logic = new ClearingHouseLogic();
        ClearingHouse impl = new ClearingHouse(address(logic), address(new ClearingHouseFunding()));
        ch = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(impl),
                    abi.encodeWithSelector(ClearingHouse.initialize.selector, address(vault), address(registry), admin)
                )
            )
        );

        insuranceFund = new InsuranceFund(address(usdc), address(ch));
        feeRouter = new FeeRouter(address(usdc), address(insuranceFund), treasury, address(ch), 5000, 5000);
        insuranceFund.setFeeRouter(address(feeRouter), true);
        vault.setClearinghouse(address(ch));
        registry.setClearingHouse(address(ch));

        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 250,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC"
            })
        );

        vammA = _addMarket(MARKET_A, oracleA, 250);
        vammB = _addMarket(MARKET_B, oracleB, 250);
        vammC = _addMarket(MARKET_C, oracleC, 0);

        ch.setWhitelistedLiquidator(keeper, true);
        vm.stopPrank();

        _deposit(bob, 1_000_000e6);
    }

    function _addMarket(bytes32 id, MockOracle idxOracle, uint256 liqPenaltyBps) internal returns (vAMM v) {
        vAMM vImpl = new vAMM();
        v = vAMM(
            address(
                new ERC1967Proxy(
                    address(vImpl),
                    abi.encodeWithSelector(
                        vAMM.initialize.selector,
                        address(ch),
                        address(idxOracle),
                        100e18,
                        100_000e18,
                        uint128(1e24),
                        uint16(0),
                        100,
                        1e18
                    )
                )
            )
        );
        v.setRegistry(address(registry));
        registry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: id,
                vamm: address(v),
                oracle: address(idxOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        ch.setRiskParams(id, 1000, 500, liqPenaltyBps, 0, 0, 0);
    }

    function _deposit(address user, uint256 amt) internal {
        usdc.mint(user, amt);
        vm.startPrank(user);
        usdc.approve(address(vault), amt);
        ch.deposit(address(usdc), amt);
        vm.stopPrank();
    }

    function _shortMarkTo(bytes32 id, vAMM v, uint256 targetPriceX18) internal {
        (uint256 x, uint256 y) = v.getReserves();
        uint256 xTarget = Calculations.sqrt(Calculations.mulDiv(x, y, targetPriceX18) * 1e18);
        vm.prank(bob);
        ch.openPosition(id, false, uint128(xTarget - x), 0, vm.getBlockTimestamp());
    }

    function _setupPositionsAndOwedPenalty() internal returns (uint256 owed) {
        _deposit(alice, 2_000e6);
        uint256 nowTs = vm.getBlockTimestamp();
        vm.startPrank(alice);
        ch.openPosition(MARKET_A, true, 10e18, 0, nowTs);
        ch.openPosition(MARKET_B, true, 100e18, 0, nowTs);
        ch.openPosition(MARKET_C, true, 50e18, 0, nowTs);
        uint256 keepUnits = (ch._totalReservedMargin(alice) + 1e12 - 1) / 1e12;
        ch.withdraw(address(usdc), vault.balanceOf(alice, address(usdc)) - keepUnits);
        vm.stopPrank();

        // Lock 15 USDC via depositMargin on Market A
        oracleA.setPrice(98e18);
        usdc.mint(alice, 15e6);
        vm.startPrank(alice);
        usdc.approve(address(vault), 15e6);
        ch.depositMargin(MARKET_A, 15e6);
        vm.stopPrank();
        oracleA.setPrice(100e18);

        // Partial liquidation of Market B books owed protocol penalty units
        _shortMarkTo(MARKET_B, vammB, 93e18);
        oracleB.setPrice(93e18);
        vm.prank(keeper);
        ch.liquidate(alice, MARKET_B, 99e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        owed = ch.liquidationPenaltyOwedUnits(alice, MARKET_B);
        assertGt(owed, 100e6);

        // Sibling liquidation of Market C drains balance to just above owed
        uint256 balAfterB = vault.balanceOf(alice, address(usdc));
        uint256 entryC = ch.getPosition(alice, MARKET_C).entryPriceX18;
        uint256 targetLossX18 = (balAfterB - owed - 3e6) * 1e12;
        uint256 targetPxC = entryC - targetLossX18 / 50;
        _shortMarkTo(MARKET_C, vammC, targetPxC);
        oracleC.setPrice(targetPxC);
        vm.prank(keeper);
        ch.liquidate(alice, MARKET_C, 50e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _accrueHoldingFeeA() internal {
        vm.prank(admin);
        ch.setHoldingFeeRate(MARKET_A, 10_000);
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i = 0; i < 40; i++) {
            t += 1 hours;
            vm.warp(t);
            ch.settleFunding(MARKET_A, address(0));
        }
    }

    /// @dev Point 2: a debit the owed units bind uses only the margin of the value it removed.
    function test_OwedBoundDebitDoesNotWipeMargin() public {
        uint256 owed = _setupPositionsAndOwedPenalty();
        uint256 balBefore = vault.balanceOf(alice, address(usdc));
        assertLt(balBefore - owed, 4e6);
        uint256 marginABefore = ch.getPosition(alice, MARKET_A).margin;
        (uint256 lockBefore,) = ch.marginLocks(alice, MARKET_A);
        uint256 reserved = ch._totalReservedMargin(alice);
        _accrueHoldingFeeA();

        vm.prank(carol);
        ch.settleFunding(MARKET_A, alice);

        uint256 debited = balBefore - vault.balanceOf(alice, address(usdc));
        assertGt(debited, 0, "nothing debited");
        assertLe(debited, balBefore - owed, "owed units spent");
        uint256 marginAAfter = ch.getPosition(alice, MARKET_A).margin;
        assertGt(marginAAfter, 0, "margin wiped");
        // The margin falls by no more than the margin the removed value backed (at par, 1e12 per
        // unit: reserved / balance value per unit while the balance is worth less than the reserved
        // margin), not by the whole margin
        // (one value-wei of rounding up per debit: the settlement retries the debt until a round
        // pays nothing, finding 61, so the fee can be paid in more than one debit)
        uint256 backedCut = Calculations.mulDivRoundingUp(debited * 1e12, reserved > balBefore * 1e12 ? reserved : balBefore * 1e12, balBefore * 1e12);
        assertGe(marginAAfter + backedCut + 2, marginABefore, "margin cut beyond the debit");
        (uint256 lockAfter,) = ch.marginLocks(alice, MARKET_A);
        assertGe(lockAfter + backedCut + 2, lockBefore, "lock erased");
    }

    /// @dev Point 8: one position's debit is bounded by its share of the unowed value.
    function test_DebitLeavesSiblingItsShareOfUnowedValue() public {
        uint256 owed = _setupPositionsAndOwedPenalty();
        uint256 net0 = vault.balanceOf(alice, address(usdc)) - owed;
        uint256 marginB = ch.getPosition(alice, MARKET_B).margin;
        uint256 reserved0 = ch._totalReservedMargin(alice);
        _accrueHoldingFeeA();

        vm.recordLogs();
        vm.prank(carol);
        ch.settleFunding(MARKET_A, alice);

        // The first debit (Market A's holding fee) leaves B its share of the unowed value
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("PnLSettled(address,address,int256)");
        uint256 first;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length == 3 && logs[i].topics[0] == sig && address(uint160(uint256(logs[i].topics[1]))) == alice) {
                int256 amount = abi.decode(logs[i].data, (int256));
                if (amount < 0) {
                    first = uint256(-amount);
                    break;
                }
            }
        }
        assertGt(first, 0, "nothing debited");
        assertGe((net0 - first) * 1e12 + 1e12, marginB * net0 * 1e12 / reserved0, "sibling share spent");
    }

    /// @dev Point 6: owed units booked before a wipe-out are void after it.
    function test_OwedUnitsDoNotSurviveWipeOut() public {
        uint256 owed = _setupPositionsAndOwedPenalty();
        assertGt(owed, 0);
        uint256 epoch = vault.lossEpoch(address(usdc));
        vm.prank(address(ch));
        vault.socializeLoss(address(usdc), type(uint256).max);
        assertTrue(vault.wipedOut(address(usdc)));
        assertEq(vault.lossEpoch(address(usdc)), epoch + 1, "no new epoch");

        ch.settleFunding(MARKET_A, alice);
        assertEq(ch.liquidationPenaltyOwedUnits(alice, MARKET_B), 0, "stale owed units kept");
    }

    /// @dev Point 9: a healthy partial close at a loss beside an owed sibling, at no trade fee.
    function test_PartialCloseAtLossBesideOwedSibling() public {
        uint256 owed = _setupPositionsAndOwedPenalty();
        // The partly liquidated sibling recovers, so only the close itself is checked
        oracleB.setPrice(100e18);
        assertFalse(ch.isLiquidatable(alice, MARKET_B));
        uint256 reserved = ch._totalReservedMargin(alice);
        uint256 bal = vault.balanceOf(alice, address(usdc));
        // Top the balance up so it covers the reserved margin while the unowed part does not
        uint256 gross = (reserved + 1e12 - 1) / 1e12 + 20e6;
        if (gross > bal) _deposit(alice, gross - bal);
        bal = vault.balanceOf(alice, address(usdc));
        assertGe(bal * 1e12, reserved);
        assertLt((bal - owed) * 1e12, reserved);

        // Market A moves 2% against Alice (still healthy)
        _shortMarkTo(MARKET_A, vammA, 98e18);
        oracleA.setPrice(98e18);
        assertFalse(ch.isLiquidatable(alice, MARKET_A));

        vm.prank(alice);
        ch.closePosition(MARKET_A, 5e18, 0, vm.getBlockTimestamp());
        assertEq(ch.getPosition(alice, MARKET_A).size, 5e18);
    }
}
/// @notice Points 3, 13 and 16: fee amounts and owed collections after a partial socialization.
contract Round38Finding1FeeTest is BaseTest {
    uint256 internal constant U = 1e6;
    address internal carol;

    function setUp() public override {
        admin = makeAddr("admin");
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        carol = makeAddr("carol");
        liquidator = makeAddr("liquidator");

        vm.startPrank(admin);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        oracle = new MockOracle(INITIAL_ETH_PRICE, 18);
        oracle.setSymbol("ETH");
        oracle.setSymbolPrice("USDC", 1e18);

        vault = new CollateralVault();
        vault.setOracle(address(oracle));
        marketRegistry = new MarketRegistry();
        oracle.setMarketRegistry(address(marketRegistry));

        ClearingHouseLogic logic = new ClearingHouseLogic();
        clearingHouse = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(new ClearingHouse(address(logic), address(new ClearingHouseFunding()))),
                    abi.encodeCall(ClearingHouse.initialize, (address(vault), address(marketRegistry), admin))
                )
            )
        );

        vAMM impl = new vAMM();
        vamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(impl),
                    abi.encodeCall(
                        vAMM.initialize,
                        (
                            address(clearingHouse),
                            address(oracle),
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

        // Leave InsuranceFund unfunded so a liquidation shortfall reaches socializeLoss
        insuranceFund = new InsuranceFund(address(usdc), address(clearingHouse));
        feeRouter = new FeeRouter(
            address(usdc), address(insuranceFund), treasury, address(clearingHouse), 0, 10_000
        );

        insuranceFund.setFeeRouter(address(feeRouter), true);
        insuranceFund.setAuthorized(address(clearingHouse), true);
        vault.setClearinghouse(address(clearingHouse));
        vamm.setRegistry(address(marketRegistry));
        marketRegistry.setClearingHouse(address(clearingHouse));

        vault.registerCollateral(
            ICollateralVault.CollateralConfig(
                address(usdc),
                U,
                0,
                uint16(LIQUIDATION_PENALTY_BPS),
                type(uint256).max,
                type(uint256).max,
                true,
                false,
                false,
                "USDC"
            )
        );

        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), admin);
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig(
                ETH_PERP,
                address(vamm),
                address(oracle),
                address(weth),
                address(usdc),
                U,
                TRADE_FEE_BPS,
                address(feeRouter),
                address(insuranceFund)
            )
        );

        clearingHouse.setRiskParams(
            ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        clearingHouse.setWhitelistedLiquidator(liquidator, true);
        vm.stopPrank();
    }

    function _socializePartially() internal returns (uint256 t) {
        t = vm.getBlockTimestamp();
        fundAndDeposit(alice, 150 * U);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, t);
        fundAndDeposit(bob, 200_000 * U);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 291e18, 0, t);
        oracle.setPrice(1200e18);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 1e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertLt(vault.lossIndex(address(usdc)), 1e27);
        assertFalse(vault.wipedOut(address(usdc)));
    }

    /// @dev Point 3: pushes and bookings never take more than the router's balance gained.
    function test_FeePushesDoNotErodeRouterBalance() public {
        uint256 t = _socializePartially();
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 10_000);
        t += 3600;
        vm.warp(t);
        clearingHouse.settleFunding(ETH_PERP, bob);
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 0);

        uint256 sharesBefore = vault.sharesOf(address(feeRouter), address(usdc));
        uint256 bookedBefore = clearingHouse.pendingTradeFees(address(feeRouter), address(usdc));
        assertGt(bookedBefore, 100);

        fundAndDeposit(carol, 10_000 * U);
        for (uint256 i = 0; i < 25; i++) {
            vm.prank(carol);
            clearingHouse.openPosition(ETH_PERP, true, 1e12, 0, t);
            vm.roll(vm.getBlockNumber() + 1);
            vm.prank(carol);
            clearingHouse.closePosition(ETH_PERP, 1e12, 0, t);
            vm.roll(vm.getBlockNumber() + 1);
        }
        assertGe(vault.sharesOf(address(feeRouter), address(usdc)), sharesBefore, "router shares eroded");
        assertLe(
            clearingHouse.pendingTradeFees(address(feeRouter), address(usdc))
                + clearingHouse.pendingLiqPenalties(address(feeRouter), address(usdc)),
            vault.balanceOf(address(feeRouter), address(usdc)),
            "unbacked booking"
        );
    }

    /// @dev Point 13: an owed share collected from ample free collateral is collected in full.
    function _protocolUnits() internal view returns (uint256) {
        return vault.balanceOf(address(feeRouter), address(usdc)) + usdc.balanceOf(address(feeRouter))
            + usdc.balanceOf(address(insuranceFund)) + usdc.balanceOf(treasury);
    }

    function test_OwedShareCollectedInFullAfterSocialization() public {
        _socializePartially();
        fundAndDeposit(carol, 10_000 * U);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, vm.getBlockTimestamp());
        bytes32 owedSlot = keccak256(abi.encode(ETH_PERP, keccak256(abi.encode(carol, uint256(27)))));
        bytes32 epochSlot = keccak256(abi.encode(ETH_PERP, keccak256(abi.encode(carol, uint256(32)))));
        uint256[8] memory amounts = [uint256(3), 5, 7, 11, 13, 17, 19, 23];
        for (uint256 i = 0; i < amounts.length; i++) {
            uint256 snap = vm.snapshotState();
            vm.store(address(clearingHouse), owedSlot, bytes32(amounts[i]));
            vm.store(address(clearingHouse), epochSlot, bytes32(vault.lossEpoch(address(usdc))));
            uint256 protocolBefore = _protocolUnits();
            clearingHouse.settleFunding(ETH_PERP, carol);
            assertEq(clearingHouse.liquidationPenaltyOwedUnits(carol, ETH_PERP), 0, "owed unit stranded");
            // The protocol receives the share (pushed through the router or booked to it), less at
            // most one unit of the vault's share rounding
            assertGe(_protocolUnits() + 1, protocolBefore + amounts[i], "owed share not collected");
            vm.revertToState(snap);
        }
    }
}

/// @notice Point 4: the open-interest probe cannot be starved of gas.
contract Round38Finding1GasTest is BaseTest {
    uint256 internal constant EMPTY_MARKETS = 600;
    bytes32 internal constant ACTIVE_MARKET = keccak256("ACTIVE-DUST-MARKET");

    MockERC20 internal quote2;
    InsuranceFund internal fund2;
    FeeRouter internal router2;
    MockOracle internal activeOracle;

    function _setupQuoteAndMarkets() internal {
        vm.startPrank(admin);
        quote2 = new MockERC20("USD Two", "USD2", 6);
        oracle.setSymbolPrice("USD2", 1e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(quote2),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 150,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USD2"
            })
        );

        fund2 = new InsuranceFund(address(quote2), address(clearingHouse));
        router2 = new FeeRouter(address(quote2), address(fund2), treasury, address(clearingHouse), 5000, 5000);
        fund2.setFeeRouter(address(router2), true);

        vAMM vammImpl = new vAMM();
        MockOracle batchOracle;
        for (uint256 i = 0; i < EMPTY_MARKETS; i++) {
            if (i % 8 == 0) {
                batchOracle = new MockOracle(10e18, 18);
                batchOracle.setMarketRegistry(address(marketRegistry));
            }
            bytes memory init = abi.encodeCall(
                vAMM.initialize, (address(clearingHouse), address(batchOracle), 10e18, 100e18, 1e24, 0, 100, 1e18)
            );
            vAMM v = vAMM(address(new ERC1967Proxy(address(vammImpl), init)));
            v.setRegistry(address(marketRegistry));
            marketRegistry.addMarket(
                IMarketRegistry.AddMarketConfig({
                    marketId: keccak256(abi.encode("EMPTY", i)),
                    vamm: address(v),
                    oracle: address(batchOracle),
                    baseAsset: address(weth),
                    quoteToken: address(quote2),
                    baseUnit: 1e18,
                    feeBps: 0,
                    feeRouter: address(router2),
                    insuranceFund: address(fund2)
                })
            );
        }

        activeOracle = new MockOracle(10e18, 18);
        activeOracle.setMarketRegistry(address(marketRegistry));
        bytes memory activeInit = abi.encodeCall(
            vAMM.initialize, (address(clearingHouse), address(activeOracle), 10e18, 100e18, 1e24, 0, 100, 1e18)
        );
        vAMM activeVamm = vAMM(address(new ERC1967Proxy(address(vammImpl), activeInit)));
        activeVamm.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: ACTIVE_MARKET,
                vamm: address(activeVamm),
                oracle: address(activeOracle),
                baseAsset: address(weth),
                quoteToken: address(quote2),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(router2),
                insuranceFund: address(fund2)
            })
        );
        clearingHouse.setRiskParams(ACTIVE_MARKET, 500, 250, 150, 10_000e18, 0, 0);
        vm.stopPrank();
    }

    function _depositQuote2(address user, uint256 amount) internal {
        quote2.mint(user, amount);
        vm.startPrank(user);
        quote2.approve(address(vault), amount);
        clearingHouse.deposit(address(quote2), amount);
        vm.stopPrank();
    }

    function _prepareDustLiquidation() internal {
        _depositQuote2(alice, 18e6);
        vm.prank(alice);
        clearingHouse.openPosition(ACTIVE_MARKET, true, 10e18, 0, vm.getBlockTimestamp());

        _depositQuote2(bob, 50e6);
        vm.prank(bob);
        clearingHouse.openPosition(ACTIVE_MARKET, false, 25e18, 0, vm.getBlockTimestamp());

        vm.prank(admin);
        activeOracle.setPrice(7e18);

        // Measure the exact shortfall on a throwaway snapshot so bob can leave 50 units (< dust = 100)
        uint256 probeSnap = vm.snapshotState();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ACTIVE_MARKET, 10e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        (,, uint256 shortfall,,) = clearingHouse.shortfallStats(address(quote2));
        vm.revertToState(probeSnap);

        uint256 bobBal = vault.balanceOf(bob, address(quote2));
        vm.prank(bob);
        clearingHouse.withdraw(address(quote2), bobBal - (shortfall + 50));
    }

    function test_StarvedProbeNeverSkipsWipeOut() public {
        _setupQuoteAndMarkets();
        _prepareDustLiquidation();

        uint256 preLiqSnap = vm.snapshotState();

        // With full gas, hasOpenInterest returns true and socializeLoss wipes dust and pauses deposits
        uint256 g0 = gasleft();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ACTIVE_MARKET, 10e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 fullGas = g0 - gasleft();
        assertTrue(vault.wipedOut(address(quote2)), "full-gas liquidation must wipe out");
        assertTrue(vault.isDepositPaused(address(quote2)), "full-gas liquidation must pause deposits");

        // Binary search for a gas limit that starves hasOpenInterest while the outer liquidate commits
        uint256 lo = 0;
        uint256 hi = fullGas;
        uint256 bypassGas = 0;
        for (uint256 step = 0; step < 24 && lo <= hi; step++) {
            uint256 mid = (lo + hi) / 2;
            vm.revertToState(preLiqSnap);
            vm.prank(liquidator);
            try clearingHouse.liquidate{gas: mid}(alice, ACTIVE_MARKET, 10e18, 0) {
                if (!vault.wipedOut(address(quote2))) {
                    bypassGas = mid;
                    break;
                }
                hi = mid - 1;
            } catch {
                lo = mid + 1;
            }
        }
        assertEq(bypassGas, 0, "a gas limit skipped the dust wipe-out");
    }
}

/// @notice Points 5, 7, 10, 11, 12, 14 and 15 on the base deployment (18-decimal quote token).
contract Round38Finding1WipeTest is BaseTest {
    function _posSlot(address user, bytes32 id, uint256 field) internal pure returns (bytes32) {
        return bytes32(uint256(keccak256(abi.encode(id, keccak256(abi.encode(user, uint256(3)))))) + field);
    }

    function _slot2(address user, bytes32 id, uint256 slot) internal pure returns (bytes32) {
        return keccak256(abi.encode(id, keccak256(abi.encode(user, slot))));
    }

    function _wipe() internal {
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), type(uint256).max);
        assertTrue(vault.wipedOut(address(usdc)));
    }

    /// @dev Bob short 10 ETH, Alice short 100 ETH behind him, index at the new mark.
    function _bobWinningShort() internal {
        fundAndDeposit(bob, 100_000e18);
        fundAndDeposit(alice, 100_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 100e18, 0, block.timestamp);
        setOraclePrice(vamm.getMarkPrice());
        vm.roll(vm.getBlockNumber() + 1);
    }

    /// @dev Point 5: while the book is wiped out, realized profit is credited only beyond the
    ///      uncovered shortfall left.
    function test_RealizedProfitHaircutByUncoveredShortfall() public {
        _bobWinningShort();
        _wipe();
        uint256 snap = vm.snapshotState();
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 10e18, 0, block.timestamp);
        uint256 full = getCollateralBalance(bob);
        assertGt(full, 1_000e18);
        vm.revertToState(snap);

        vm.store(address(clearingHouse), keccak256(abi.encode(address(usdc), uint256(31))), bytes32(uint256(1_000e18)));
        assertEq(clearingHouse.uncoveredLeft(address(usdc)), 1_000e18);
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 10e18, 0, block.timestamp);
        assertEq(getCollateralBalance(bob), full - 1_000e18, "profit not haircut");
        assertEq(clearingHouse.uncoveredLeft(address(usdc)), 0);
        assertLe(vault.totalBalances(address(usdc)), usdc.balanceOf(address(vault)), "vault insolvent");
    }

    /// @dev Point 5: deposits reopen after a wipe-out only on a solvent vault.
    function test_ReopenRequiresSolventVault() public {
        _bobWinningShort();
        _wipe();
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 10e18, 0, block.timestamp);
        uint256 owed = vault.totalBalances(address(usdc)) + clearingHouse.protocolHeld(address(usdc));
        assertGt(owed, 0);
        uint256 held = usdc.balanceOf(address(vault));
        deal(address(usdc), address(vault), owed - 1);
        vm.prank(admin);
        vm.expectRevert(bytes("CV: insolvent"));
        vault.setPause(address(usdc), false, false);
        assertTrue(vault.wipedOut(address(usdc)));

        deal(address(usdc), address(vault), held);
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        assertFalse(vault.wipedOut(address(usdc)));
    }

    /// @dev Point 7: a healthy position left only with funding debt it cannot pay (deposits closed
    ///      after a wipe-out) can still be closed in full; a partial close still cannot.
    function test_FullCloseWithUnpaidDebtAfterWipeOut() public {
        fundAndDeposit(alice, 10_000e18);
        fundAndDeposit(bob, 100_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 100e18, 0, block.timestamp);
        setOraclePrice(2_400e18);
        _wipe();
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 10_000);
        skipTime(1 hours);
        setOraclePrice(2_400e18);
        settleFunding(alice);
        assertGt(getPosition(alice).fundingDebt, 0, "no funding debt");
        assertTrue(isLiquidatable(alice));
        vm.roll(vm.getBlockNumber() + 1);

        vm.prank(alice);
        vm.expectRevert(ClearingHouse.PositionLiquidatable.selector);
        clearingHouse.closePosition(ETH_PERP, 5e18, 0, block.timestamp);

        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 10e18, 0, block.timestamp);
        assertEq(getPosition(alice).size, 0);
        assertEq(getPosition(alice).fundingDebt, 0);
        assertGt(getCollateralBalance(alice), 0);
    }

    /// @dev Point 10: an uncovered surplus share is set off against the position's own claim.
    function test_UncoveredSurplusSetOffAgainstClaim() public {
        fundAndDeposit(alice, 10_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        uint256 marginBefore = getPosition(alice).margin;
        uint256 balBefore = getCollateralBalance(alice);
        vm.store(address(clearingHouse), _posSlot(alice, ETH_PERP, 6), bytes32(uint256(50e18)));
        vm.store(address(clearingHouse), _posSlot(alice, ETH_PERP, 8), bytes32(uint256(50e18)));
        vm.store(address(clearingHouse), _slot2(alice, ETH_PERP, 22), bytes32(uint256(80e18)));
        assertEq(clearingHouse.fundingPot(ETH_PERP), 0);

        settleFunding(alice);
        assertEq(getPosition(alice).margin, marginBefore, "healthy receiver charged");
        assertEq(getCollateralBalance(alice), balBefore, "balance charged");
        assertEq(getPosition(alice).fundingDebt, 0);
        assertEq(getPosition(alice).fundingDebtSurplus, 50e18);
        assertEq(clearingHouse.fundingClaims(alice, ETH_PERP), 30e18, "gross claim kept");
        assertFalse(isLiquidatable(alice));

        // Once the pot can pay, the surplus share is booked first and the rest paid to Alice
        vm.store(address(clearingHouse), keccak256(abi.encode(ETH_PERP, uint256(21))), bytes32(uint256(100e18)));
        deal(address(usdc), address(vault), usdc.balanceOf(address(vault)) + 100e18);
        uint256 surplusBefore = clearingHouse.fundingSurplus(ETH_PERP);
        vm.warp(block.timestamp + 1);
        settleFunding(alice);
        assertEq(clearingHouse.fundingSurplus(ETH_PERP), surplusBefore + 50e18, "surplus not booked first");
        assertEq(clearingHouse.fundingClaims(alice, ETH_PERP), 0);
        assertGe(getCollateralBalance(alice), balBefore + 30e18 - 1);
    }

    /// @dev Point 11: a closed position's claim is paid while the index oracle is down.
    function test_ClosedClaimPaidDuringOutage() public {
        fundAndDeposit(alice, 10_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
        uint256 bal = getCollateralBalance(alice);
        vm.store(address(clearingHouse), _slot2(alice, ETH_PERP, 22), bytes32(uint256(20e18)));
        vm.store(address(clearingHouse), keccak256(abi.encode(ETH_PERP, uint256(21))), bytes32(uint256(50e18)));
        deal(address(usdc), address(vault), usdc.balanceOf(address(vault)) + 50e18);
        oracle.setPrice(0);

        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(clearingHouse.fundingClaims(alice, ETH_PERP), 0, "claim held by the outage");
        assertEq(getCollateralBalance(alice), bal + 20e18);
    }

    /// @dev Point 12: a surplus sweep never sends depositors' custody.
    function test_SurplusSweepKeepsDepositorCustody() public {
        fundAndDeposit(alice, 1_000e18);
        uint256 held = usdc.balanceOf(address(vault));
        assertEq(held, vault.totalBalances(address(usdc)));
        vm.store(address(clearingHouse), keccak256(abi.encode(ETH_PERP, uint256(15))), bytes32(uint256(10e18)));
        uint256 fundBefore = usdc.balanceOf(address(insuranceFund));

        clearingHouse.sweepFundingSurplus(ETH_PERP);
        assertEq(usdc.balanceOf(address(vault)), held, "custody sent away");
        assertEq(usdc.balanceOf(address(insuranceFund)), fundBefore);
        assertEq(clearingHouse.fundingSurplus(ETH_PERP), 10e18, "booking dropped");
    }

    function _addMarket(bytes32 id) internal {
        MockOracle o = new MockOracle(10e18, 18);
        o.setMarketRegistry(address(marketRegistry));
        vAMM v = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(vAMM.initialize, (address(clearingHouse), address(o), 10e18, 100_000e18, 1e24, 0, 100, 1e18))
                )
            )
        );
        v.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: id,
                vamm: address(v),
                oracle: address(o),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(id, 500, 250, 150, 10_000e18, 0, 0);
    }

    function _openMany(uint256 n) internal returns (bytes32[] memory ids) {
        ids = new bytes32[](n);
        vm.startPrank(admin);
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), admin);
        for (uint256 i = 0; i < n; i++) {
            ids[i] = keccak256(abi.encode("R38-1", i));
            _addMarket(ids[i]);
        }
        vm.stopPrank();
        fundAndDeposit(alice, 100_000e18);
        for (uint256 i = 0; i < n; i++) {
            vm.prank(alice);
            clearingHouse.openPosition(ids[i], true, 10e18, 0, block.timestamp);
        }
    }

    /// @dev Point 14: an account holds a bounded number of open positions.
    function test_ActiveMarketsAreCapped() public {
        bytes32[] memory ids = _openMany(20);
        vm.startPrank(admin);
        _addMarket(keccak256("R38-1-extra"));
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert(ClearingHouseLogicBase.TooManyActiveMarkets.selector);
        clearingHouse.openPosition(keccak256("R38-1-extra"), true, 10e18, 0, block.timestamp);
        assertEq(ids.length, 20);
    }

    /// @dev Point 14: sub-unit claim dust does not turn off the settled fast path: what the dust
    ///      adds to a close grows linearly with the number of markets (each claim's own pot read),
    ///      not with its square as a replay of every market per market would.
    function test_ClaimDustKeepsFastPath() public {
        uint256 snap0 = vm.snapshotState();
        uint256 extra5 = _dustOverhead(5);
        vm.revertToState(snap0);
        uint256 extra15 = _dustOverhead(15);
        assertLe(extra15, extra5 * 3 + extra5 / 2, "dust claims forced the replay");
    }

    function _dustOverhead(uint256 n) internal returns (uint256) {
        bytes32[] memory ids = _openMany(n);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        uint256 g0 = gasleft();
        clearingHouse.closePosition(ids[0], 1e18, 0, block.timestamp);
        uint256 clean = g0 - gasleft();
        vm.revertToState(snap);
        for (uint256 i = 0; i < ids.length; i++) {
            vm.store(address(clearingHouse), _slot2(alice, ids[i], 22), bytes32(uint256(1)));
        }
        vm.prank(alice);
        g0 = gasleft();
        clearingHouse.closePosition(ids[0], 1e18, 0, block.timestamp);
        uint256 dusty = g0 - gasleft();
        return dusty > clean ? dusty - clean : 0;
    }

    /// @dev Point 15: the admin can wipe out a book left with only sub-unit dust behind open
    ///      interest, and anyone can convert a stale holder's shares.
    function test_ExplicitWipeOutOfInsolventDust() public {
        fundAndDeposit(alice, 1_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.prank(admin);
        vm.expectRevert(ClearingHouse.NotInsolventDust.selector);
        clearingHouse.wipeOutQuote(address(usdc));

        uint256 cut = vault.totalBalances(address(usdc)) - 0.5e18;
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), cut);
        assertFalse(vault.wipedOut(address(usdc)));
        assertLt(vault.totalBalances(address(usdc)), 1e18);

        vm.prank(bob);
        vm.expectRevert();
        clearingHouse.wipeOutQuote(address(usdc));
        vm.prank(admin);
        clearingHouse.wipeOutQuote(address(usdc));
        assertTrue(vault.wipedOut(address(usdc)));
        assertTrue(vault.isDepositPaused(address(usdc)));

        vm.prank(bob);
        clearingHouse.syncShares(alice, address(usdc));
        assertEq(vault.balanceOf(alice, address(usdc)), 0);
    }
}

/// @dev Burns an extra 2% from the sender on every transfer; the recipient gets the full amount.
contract Round38Finding1SurchargeToken is MockERC20 {
    constructor() MockERC20("Surcharge USD", "USDC", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (from != address(0) && to != address(0)) super._update(from, address(0), value * 2 / 100);
    }
}

/// @notice Point 16: a full-balance withdrawal with a surcharge after a partial socialization.
contract Round38Finding1SurchargeTest is BaseTest {
    uint256 internal constant U = 1e6;

    function setUp() public override {
        admin = makeAddr("admin");
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        vm.startPrank(admin);
        usdc = new Round38Finding1SurchargeToken();
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        oracle = new MockOracle(INITIAL_ETH_PRICE, 18);
        oracle.setSymbol("ETH");
        oracle.setSymbolPrice("USDC", 1e18);
        vault = new CollateralVault();
        vault.setOracle(address(oracle));
        marketRegistry = new MarketRegistry();
        ClearingHouseLogic logic = new ClearingHouseLogic();
        clearingHouse = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(new ClearingHouse(address(logic), address(new ClearingHouseFunding()))),
                    abi.encodeCall(ClearingHouse.initialize, (address(vault), address(marketRegistry), admin))
                )
            )
        );
        vault.setClearinghouse(address(clearingHouse));
        vault.registerCollateral(
            ICollateralVault.CollateralConfig(
                address(usdc), U, 0, uint16(LIQUIDATION_PENALTY_BPS), type(uint256).max, type(uint256).max, true, false, false, "USDC"
            )
        );
        vm.stopPrank();
    }

    function _deposit(address user, uint256 amount) internal {
        usdc.mint(user, amount * 103 / 100);
        vm.startPrank(user);
        usdc.approve(address(vault), type(uint256).max);
        clearingHouse.deposit(address(usdc), amount);
        vm.stopPrank();
    }

    function test_FullWithdrawalWithSurchargeAfterSocialization() public {
        _deposit(bob, 1_000 * U);
        uint256[5] memory amounts = [uint256(100 * U + 1), 333 * U + 7, 77 * U + 3, 51 * U + 13, 999 * U + 1];
        for (uint256 i = 0; i < amounts.length; i++) {
            address user = makeAddr(string(abi.encode("w", i)));
            _deposit(user, amounts[i]);
        }
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), 7);
        assertLt(vault.lossIndex(address(usdc)), 1e27);
        for (uint256 i = 0; i < amounts.length; i++) {
            address user = makeAddr(string(abi.encode("w", i)));
            uint256 bal = vault.balanceOf(user, address(usdc));
            uint256 a = bal * 100 / 102;
            while (a + a * 2 / 100 > bal) a--;
            while (a + 1 + (a + 1) * 2 / 100 <= bal) a++;
            vm.prank(user);
            clearingHouse.withdraw(address(usdc), a);
            assertLe(vault.balanceOf(user, address(usdc)), 1, "balance left");
        }
    }
}
