// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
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
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

// Finding 61, round 38. (1) The funding-debt retry is repeated until a round pays no debt in the
// settledMargin view and in a public settlement (mode 2), as in a liquidation's settlement: on an
// underbacked account a capped debit that wipes a later market's margin can raise the backing of an
// earlier market, which then pays its debt one round later. (2) The retry's pot set-off: the
// settledMargin replay agrees with the liquidation on an account whose first pass parks a round-up
// unit in the pot.
contract Round38Finding61Test is BaseTest {
    uint256 internal constant U = 1e6;
    uint256 internal constant UNIT_X18 = 1e12;
    bytes32 internal constant M0 = keccak256("M0");
    bytes32 internal constant M1 = keccak256("M1");
    bytes32 internal constant M2 = keccak256("M2");

    MockOracle[3] internal idx;
    bytes32[3] internal ids;

    function setUp() public override {
        admin = makeAddr("admin");
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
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
        insuranceFund = new InsuranceFund(address(usdc), address(clearingHouse));
        feeRouter = new FeeRouter(
            address(usdc), address(insuranceFund), treasury, address(clearingHouse), FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS
        );
        insuranceFund.setFeeRouter(address(feeRouter), true);
        insuranceFund.setAuthorized(address(clearingHouse), true);
        vault.setClearinghouse(address(clearingHouse));
        marketRegistry.setClearingHouse(address(clearingHouse));
        vault.registerCollateral(
            ICollateralVault.CollateralConfig(
                address(usdc), U, 0, uint16(LIQUIDATION_PENALTY_BPS), type(uint256).max, type(uint256).max, true, false, false, "USDC"
            )
        );
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), admin);
        ids = [M0, M1, M2];
        for (uint256 i = 0; i < 3; i++) {
            idx[i] = new MockOracle(INITIAL_ETH_PRICE, 18);
            idx[i].setMarketRegistry(address(marketRegistry));
            vAMM v = vAMM(
                address(
                    new ERC1967Proxy(
                        address(new vAMM()),
                        abi.encodeCall(
                            vAMM.initialize,
                            (
                                address(clearingHouse),
                                address(idx[i]),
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
            v.setRegistry(address(marketRegistry));
            marketRegistry.addMarket(
                IMarketRegistry.AddMarketConfig(
                    ids[i], address(v), address(idx[i]), address(weth), address(usdc), U, 0, address(feeRouter), address(insuranceFund)
                )
            );
            // 1% maintenance margin, initial margin one bps above it, no penalty
            clearingHouse.setRiskParams(ids[i], 101, 100, 0, 0, 0, 0);
        }
        clearingHouse.setWhitelistedLiquidator(liquidator, true);
        vm.stopPrank();
    }

    function _vamm(uint256 i) internal view returns (vAMM) {
        return vAMM(marketRegistry.getMarket(ids[i]).vamm);
    }

    function _pendingFunding(address account, bytes32 mid) internal returns (int256) {
        vm.prank(address(clearingHouse));
        bytes memory ret =
            clearingHouse.delegateView(abi.encodeWithSignature("pendingFunding(address,bytes32)", account, mid));
        return abi.decode(ret, (int256));
    }

    function _debt(uint256 i) internal view returns (uint256) {
        return clearingHouse.getPosition(alice, ids[i]).fundingDebt;
    }

    /// @dev Three longs with margins [0.5, 1.5, 3] units on a balance cut to 3 units (R = 5 units), each
    ///      owing a holding fee of [0.5, 2, 2] units:
    ///      pass 1: M0 and M1 can pay no whole unit, M2 pays 1 (capped) and loses its margin: 2 units back 2;
    ///      retry round 0: M0 still pays nothing, M1 pays 1 (capped) and loses its margin: 1 unit backs 0.5;
    ///      retry round 1: M0's cap is now a whole unit and it pays its whole debt.
    function _setUpThreeRoundAccount() internal {
        fundAndDeposit(alice, 6);
        uint256 t = vm.getBlockTimestamp();
        uint128[3] memory sizes = [uint128(1.25e10), uint128(5e10), uint128(5e10)];
        uint256[3] memory margins = [uint256(0.5e12), 1.5e12, 3e12];
        vm.startPrank(alice);
        for (uint256 i = 0; i < 3; i++) {
            clearingHouse.openPosition(ids[i], true, sizes[i], 0, t);
        }
        vm.stopPrank();
        for (uint256 i = 0; i < 3; i++) {
            // Index at the mark: no funding accrues, only the holding fee.
            idx[i].setPrice(_vamm(i).getMarkPrice());
            uint256 m = clearingHouse.getPosition(alice, ids[i]).margin;
            vm.prank(alice);
            clearingHouse.addMargin(ids[i], margins[i] - m);
        }
        assertEq(clearingHouse._totalReservedMargin(alice), 5e12, "reserved");

        // A socialized loss halves every balance: alice's 6 units become 3 against 5 units reserved.
        fundAndDeposit(bob, 1_000 * U);
        uint256 total = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), total / 2);
        assertEq(vault.balanceOf(alice, address(usdc)), 3, "balance");

        vm.startPrank(admin);
        for (uint256 i = 0; i < 3; i++) {
            clearingHouse.setHoldingFeeRate(ids[i], 10_000);
        }
        vm.stopPrank();
        for (uint256 h = 0; h < 175; h++) {
            t += 1 hours;
            vm.warp(t);
            for (uint256 i = 0; i < 3; i++) {
                clearingHouse.settleFunding(ids[i], address(0));
            }
        }
        uint256 d0 = uint256(-_pendingFunding(alice, M0));
        uint256 d1 = uint256(-_pendingFunding(alice, M1));
        uint256 d2 = uint256(-_pendingFunding(alice, M2));
        assertTrue(d0 > 0 && d0 <= UNIT_X18, "d0");
        assertTrue(d1 > UNIT_X18 && d1 <= 4 * UNIT_X18, "d1");
        assertTrue(d2 > UNIT_X18 && d2 <= 4 * UNIT_X18, "d2");
        // M0's index rises 5%: once its debt is paid it is healthy on its profit alone.
        idx[0].setPrice(idx[0].getPrice() * 105 / 100);
    }

    function test_ViewAndLiquidationAgreeAfterSecondRetryRound() public {
        _setUpThreeRoundAccount();
        (uint256 viewDebt,) = abi.decode(_settledMarginOf(alice, M0), (uint256, int256));
        assertEq(viewDebt, 0, "view leaves M0 in debt");
        assertFalse(clearingHouse.isLiquidatable(alice, M0), "view liquidatable");

        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.NotLiquidatable.selector);
        clearingHouse.liquidate(alice, M0, 1.25e10, 0);
    }

    function test_PublicSettlementRetriesToFixpointAndIsFinal() public {
        _setUpThreeRoundAccount();
        clearingHouse.settleFunding(M0, alice);
        assertEq(_debt(0), 0, "M0 debt paid in the second retry round");
        assertGt(_debt(1), 0, "M1 debt");
        assertGt(_debt(2), 0, "M2 debt");
        assertEq(vault.balanceOf(alice, address(usdc)), 0, "balance spent");

        // A second settlement in the same block changes nothing.
        uint256[3] memory before = [_debt(0), _debt(1), _debt(2)];
        clearingHouse.settleFunding(M1, alice);
        for (uint256 i = 0; i < 3; i++) {
            assertEq(_debt(i), before[i], "second settlement changed a debt");
        }
    }

    function _settledMarginOf(address account, bytes32 mid) internal returns (bytes memory) {
        vm.prank(address(clearingHouse));
        return clearingHouse.delegateView(abi.encodeWithSignature("settledMargin(address,bytes32)", account, mid));
    }

    /// @dev The auditor's reproduction of the pot set-off in the retry: the first pass parks a
    ///      round-up unit in the pot, which the retry pays back. The view and the liquidation agree.
    function test_RetryPotSetOffMatchesLiquidation() public {
        bytes32 m = M0;
        vm.prank(admin);
        clearingHouse.setRiskParams(m, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 0);
        fundAndDeposit(alice, 10_100);
        uint256 t = vm.getBlockTimestamp();
        vm.prank(alice);
        clearingHouse.openPosition(m, true, 1e14, 0, t);

        idx[0].setPrice(100_000e18);
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(m, 10_000);
        for (uint256 i = 0; i < 9; i++) {
            t += 3600;
            vm.warp(t);
            clearingHouse.settleFunding(m, address(0));
        }
        clearingHouse.settleFunding(m, alice);

        uint256 debt = clearingHouse.getPosition(alice, m).fundingDebt;
        assertGt(debt % 1e12, 0, "fractional debt");
        assertEq(vault.balanceOf(alice, address(usdc)), 0, "balance");
        assertEq(clearingHouse.fundingPot(m), 0, "pot");

        fundAndDeposit(alice, debt / 1e12 + 1);
        fundAndDeposit(bob, 1_000 * U);
        vm.prank(bob);
        clearingHouse.openPosition(m, false, 1e15, 0, t);
        t += 2;
        vm.warp(t);

        assertFalse(clearingHouse.isLiquidatable(alice, m), "view");
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.NotLiquidatable.selector);
        clearingHouse.liquidate(alice, m, 1e14, 0);
    }
}
