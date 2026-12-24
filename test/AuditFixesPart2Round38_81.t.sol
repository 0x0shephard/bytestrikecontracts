// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";

// Finding 81, round 38. (1) A bankrupt liquidation close of a position in funding debt takes the
// balance first, drops the unpaid surplus share in value and rounds up only the receivers' part left
// for the shortfall waterfall: no insurance draw for a debt that is all surplus share, and no
// rounding credit minted or surplus carry moved for units nobody paid. (2) A surplus share a rounding
// credit covered that the pot cannot give is carried again, not discarded. (3) A receiver paid from
// the units that back a credit and the carry leaves that surplus unit carried, and it is booked once
// the pot refills: nothing is forfeited.
contract Round38Finding81Test is Test {
    MockERC20 internal usdc;
    MockERC20 internal weth;
    MockOracle internal oracleA;
    MockOracle internal oracleB;
    CollateralVault internal vault;
    MarketRegistry internal registry;
    ClearingHouse internal ch;
    vAMM internal vammA;
    vAMM internal vammB;
    FeeRouter internal feeRouter;
    InsuranceFund internal insuranceFund;

    address internal admin = makeAddr("admin");
    address internal treasury = makeAddr("treasury");
    address internal alice = makeAddr("alice");
    address internal dave = makeAddr("dave");
    address internal bob1 = makeAddr("bob1");
    address internal bob2 = makeAddr("bob2");
    address internal nudge1 = makeAddr("nudge1");
    address internal nudge2 = makeAddr("nudge2");
    address internal keeper = makeAddr("keeper");

    bytes32 internal constant MARKET_A = keccak256("MKT-A");
    bytes32 internal constant MARKET_B = keccak256("MKT-B");

    function setUp() public {
        vm.startPrank(admin);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockERC20("Base", "BASE", 18);
        oracleA = new MockOracle(100e18, 18);
        oracleB = new MockOracle(100e18, 18);
        oracleA.setSymbolPrice("USDC", 1e18);

        vault = new CollateralVault();
        vault.setOracle(address(oracleA));
        registry = new MarketRegistry();
        oracleA.setMarketRegistry(address(registry));
        oracleB.setMarketRegistry(address(registry));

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
                liqIncentiveBps: 0,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC"
            })
        );

        vammA = _addMarket(MARKET_A, oracleA, 1_000_000e18);
        vammB = _addMarket(MARKET_B, oracleB, 100_000e18);
        ch.setHoldingFeeRate(MARKET_A, 1000);
        ch.setWhitelistedLiquidator(keeper, true);

        usdc.mint(admin, 100_000e6);
        usdc.approve(address(insuranceFund), 100_000e6);
        insuranceFund.donate(100_000e6);
        vm.stopPrank();

        _deposit(bob1, 1_000_000e6);
        _deposit(bob2, 1_000_000e6);
        _deposit(nudge1, 100e6);
        _deposit(nudge2, 100e6);
    }

    function _addMarket(bytes32 id, MockOracle idxOracle, uint256 reserveBase) internal returns (vAMM v) {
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
                        reserveBase,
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
        ch.setRiskParams(id, 1000, 500, 0, 0, 0, 0);
    }

    function _deposit(address user, uint256 amt) internal {
        usdc.mint(user, amt);
        vm.startPrank(user);
        usdc.approve(address(vault), amt);
        ch.deposit(address(usdc), amt);
        vm.stopPrank();
    }

    function _bankruptViaB(address trader, address shorter, address nudger, uint256 dropPriceX18) internal {
        uint256 nowTs = vm.getBlockTimestamp();
        _deposit(trader, 120e6);
        vm.startPrank(trader);
        ch.openPosition(MARKET_A, true, 1e18, 0, nowTs);
        ch.openPosition(MARKET_B, true, 10e18, 0, nowTs);
        uint256 keepUnits = (ch._totalReservedMargin(trader) + 1e12 - 1) / 1e12;
        if (vault.balanceOf(trader, address(usdc)) > keepUnits) {
            ch.withdraw(address(usdc), vault.balanceOf(trader, address(usdc)) - keepUnits);
        }
        vm.stopPrank();

        // Crash Market B so liquidating B empties trader's vault balance to zero
        (uint256 x, uint256 y) = vammB.getReserves();
        uint256 xTarget = Calculations.sqrt(Calculations.mulDiv(x, y, dropPriceX18 / 1e18));
        vm.prank(shorter);
        ch.openPosition(MARKET_B, false, uint128(xTarget - x), 0, nowTs);
        oracleB.setPrice(dropPriceX18);
        vm.prank(keeper);
        ch.liquidate(trader, MARKET_B, 10e18, 0);
        assertEq(vault.balanceOf(trader, address(usdc)), 0);
        vm.roll(vm.getBlockNumber() + 1);

        // Nudge Market A mark up by ~0.2 micro-USDC so closing A realizes 0 < realized < 1e12 (0 trade shortfall, 0 credit)
        vm.prank(nudger);
        ch.openPosition(MARKET_A, true, 1e15, 0, nowTs);
    }

    function test_BankruptCloseOfSurplusDebtDrawsAndCreditsNothing() public {
        // Case 1: 100%-surplus holding-fee debt draws 1 unit from InsuranceFund into fundingPot
        _bankruptViaB(alice, bob1, nudge1, 80e18);
        vm.warp(vm.getBlockTimestamp() + 2);
        ch.settleFunding(MARKET_A, alice);

        IClearingHouse.PositionView memory posA = ch.getPosition(alice, MARKET_A);
        assertGt(posA.fundingDebt, 0);
        assertLt(posA.fundingDebt, 1e12);
        assertEq(posA.fundingDebt, posA.fundingDebtSurplus);

        (uint256 insBefore,,,,) = ch.shortfallStats(address(usdc));
        uint256 potBefore = ch.fundingPot(MARKET_A);

        vm.prank(keeper);
        ch.liquidate(alice, MARKET_A, 1e18, 0);
        vm.roll(vm.getBlockNumber() + 1);

        (uint256 insAfter,,,,) = ch.shortfallStats(address(usdc));
        assertEq(insAfter, insBefore, "insurance drawn for an all-surplus debt");
        assertEq(ch.fundingPot(MARKET_A), potBefore, "pot");
        assertEq(ch.getPosition(alice, MARKET_A).fundingRoundCreditX18, 0, "credit minted");
        assertEq(ch.getPosition(alice, MARKET_A).fundingDebt, 0, "debt");

        // Case 2: a second bankrupt account leaves the market's surplus carry where it was.
        _bankruptViaB(dave, bob2, nudge2, 60e18);
        vm.warp(vm.getBlockTimestamp() + 2);
        ch.settleFunding(MARKET_A, dave);

        IClearingHouse.PositionView memory posD = ch.getPosition(dave, MARKET_A);
        assertEq(posD.fundingDebt, posD.fundingDebtSurplus);
        (uint256 insBefore2,,,,) = ch.shortfallStats(address(usdc));
        uint256 potBefore2 = ch.fundingPot(MARKET_A);
        uint256 surBefore2 = ch.fundingSurplus(MARKET_A);
        uint256 carryBefore2 = _carry(MARKET_A);

        vm.prank(keeper);
        ch.liquidate(dave, MARKET_A, 1e18, 0);

        (uint256 insAfter2,,,,) = ch.shortfallStats(address(usdc));
        assertEq(insAfter2, insBefore2);
        assertEq(ch.fundingPot(MARKET_A), potBefore2);
        assertEq(ch.fundingSurplus(MARKET_A), surBefore2);
        assertEq(_carry(MARKET_A), carryBefore2, "carry moved");
        assertEq(ch.getPosition(dave, MARKET_A).fundingRoundCreditX18, 0, "credit minted");
    }

    // ---- storage helpers (ClearingHouse slots: positions 3, fundingPot 21, fundingClaims 22,
    //      fundingSurplusCarryX18 28; PositionView fields fundingDebt 6, fundingDebtSurplus 8,
    //      fundingRoundCreditX18 13) ----

    function _posSlot(address a, bytes32 m, uint256 field) internal pure returns (bytes32) {
        return bytes32(uint256(keccak256(abi.encode(m, keccak256(abi.encode(a, uint256(3)))))) + field);
    }

    function _setDebt(address a, bytes32 m, uint256 debt, uint256 surplus) internal {
        vm.store(address(ch), _posSlot(a, m, 6), bytes32(debt));
        vm.store(address(ch), _posSlot(a, m, 8), bytes32(surplus));
    }

    function _carry(bytes32 m) internal view returns (uint256) {
        return uint256(vm.load(address(ch), keccak256(abi.encode(m, uint256(28)))));
    }

    function _openB(address a) internal {
        _deposit(a, 1_000e6);
        vm.prank(a);
        ch.openPosition(MARKET_B, true, 1e18, 0, vm.getBlockTimestamp());
    }

    function test_EmptyPotCarriesCreditCoveredSurplus() public {
        _openB(alice);
        // credit 0.9 units, carry 0.5 units, empty pot; a carried all-surplus debt of 0.6 units
        vm.store(address(ch), _posSlot(alice, MARKET_B, 13), bytes32(uint256(0.9e12)));
        vm.store(address(ch), keccak256(abi.encode(MARKET_B, uint256(28))), bytes32(uint256(0.5e12)));
        _setDebt(alice, MARKET_B, 0.6e12, 0.6e12);
        assertEq(ch.fundingPot(MARKET_B), 0);
        uint256 surplus0 = ch.fundingSurplus(MARKET_B);

        // The credit covers the debt; the unit of surplus it books cannot come out of the empty pot
        ch.settleFunding(MARKET_B, alice);
        assertEq(ch.getPosition(alice, MARKET_B).fundingDebt, 0, "debt");
        assertEq(ch.fundingSurplus(MARKET_B), surplus0, "surplus");
        assertEq(_carry(MARKET_B), 1.1e12, "unit of surplus discarded");

        // A later debit books it from what it pays
        _setDebt(alice, MARKET_B, 0.5e12, 0.5e12);
        ch.settleFunding(MARKET_B, alice);
        assertEq(ch.fundingSurplus(MARKET_B), surplus0 + 1, "carried unit not booked");
        assertEq(_carry(MARKET_B), 0.6e12, "carry");
    }

    function test_ReceiverPaidFromParkedUnitsForfeitsNoSurplus() public {
        _openB(alice);
        uint256 surplus0 = ch.fundingSurplus(MARKET_B);
        // 1. Payer A settles an all-surplus 0.2-unit debit: 1 unit enters the pot, credit 0.8, carry 0.2
        _setDebt(alice, MARKET_B, 0.2e12, 0.2e12);
        ch.settleFunding(MARKET_B, alice);
        assertEq(ch.fundingPot(MARKET_B), 1, "pot");
        assertEq(ch.getPosition(alice, MARKET_B).fundingRoundCreditX18, 0.8e12, "credit");
        assertEq(_carry(MARKET_B), 0.2e12, "carry");

        // 2. Receiver R, owed a 1-unit claim, is paid the pot's unit
        vm.store(address(ch), keccak256(abi.encode(MARKET_B, keccak256(abi.encode(bob1, uint256(22))))), bytes32(uint256(1e12)));
        ch.settleFunding(MARKET_B, bob1);
        assertEq(ch.fundingPot(MARKET_B), 0, "pot drained");

        // 3. Payer A's all-surplus 0.8-unit debit is covered by its credit: the surplus unit is carried
        _setDebt(alice, MARKET_B, 0.8e12, 0.8e12);
        ch.settleFunding(MARKET_B, alice);
        assertEq(ch.fundingSurplus(MARKET_B), surplus0, "surplus");
        assertEq(_carry(MARKET_B), 1e12, "surplus unit forfeited");

        // 4. The next unit paid into the pot books it
        _setDebt(alice, MARKET_B, 0.5e12, 0);
        ch.settleFunding(MARKET_B, alice);
        assertEq(ch.fundingSurplus(MARKET_B), surplus0 + 1, "surplus unit not booked");
        assertEq(_carry(MARKET_B), 0, "carry left");
    }
}
