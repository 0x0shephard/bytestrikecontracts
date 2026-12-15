// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "test/BaseTest.sol";
import {MockOracle} from "test/mocks/MockOracle.sol";
import {MockERC20} from "script/MockERC20.sol";
import {CollateralVault} from "src/CollateralVault.sol";
import {MarketRegistry} from "src/MarketRegistry.sol";
import {ClearingHouse} from "src/ClearingHouse.sol";
import {ClearingHouseFunding} from "src/ClearingHouseFunding.sol";
import {ClearingHouseLogic} from "src/ClearingHouseLogic.sol";
import {vAMM} from "src/vAMM.sol";
import {FeeRouter} from "src/FeeRouter.sol";
import {InsuranceFund} from "src/InsuranceFund.sol";
import {IMarketRegistry} from "src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "src/Interfaces/ICollateralVault.sol";
import {IClearingHouse} from "src/Interfaces/IClearingHouse.sol";
import {IFeeRouter} from "src/Interfaces/IFeeRouter.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice Finding 67: addMargin settles the account's same-quote siblings before it reads the free
///         collateral, so a sibling's pending funding debit cannot block a top-up.
contract AuditFixesPart2Rescan67Test is BaseTest {
    uint256 constant U = 1e6;
    bytes32 constant B_PERP = keccak256("B-PERP");
    MockOracle oracleB;
    vAMM vammB;
    address restorer;
    address carol;

    function _setUpSixDecimal() internal {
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
        ClearingHouseLogic logic = new ClearingHouseLogic();
        clearingHouse = ClearingHouse(address(new ERC1967Proxy(address(new ClearingHouse(address(logic), address(new ClearingHouseFunding()))), abi.encodeCall(ClearingHouse.initialize, (address(vault), address(marketRegistry), admin)))));
        vAMM vimpl = new vAMM();
        vamm = vAMM(address(new ERC1967Proxy(address(vimpl), abi.encodeCall(vAMM.initialize, (address(clearingHouse), address(oracle), INITIAL_ETH_PRICE, INITIAL_BASE_RESERVE, LIQUIDITY_INDEX, VAMM_FEE_BPS, FUNDING_MAX_BPS_PER_HOUR, FUNDING_K)))));
        insuranceFund = new InsuranceFund(address(usdc), address(clearingHouse));
        feeRouter = new FeeRouter(address(usdc), address(insuranceFund), treasury, address(clearingHouse), FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS);
        insuranceFund.setFeeRouter(address(feeRouter), true);
        insuranceFund.setAuthorized(address(clearingHouse), true);
        vault.setClearinghouse(address(clearingHouse));
        vamm.setRegistry(address(marketRegistry));
        marketRegistry.setClearingHouse(address(clearingHouse));
        vault.registerCollateral(ICollateralVault.CollateralConfig(address(usdc), U, 100, uint16(LIQUIDATION_PENALTY_BPS), type(uint256).max, type(uint256).max, true, false, false, "USDC"));
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), admin);
        marketRegistry.addMarket(IMarketRegistry.AddMarketConfig(ETH_PERP, address(vamm), address(oracle), address(weth), address(usdc), U, TRADE_FEE_BPS, address(feeRouter), address(insuranceFund)));
        clearingHouse.setRiskParams(ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, 1_000e18, 0, 0);
        clearingHouse.setWhitelistedLiquidator(liquidator, true);
        usdc.mint(admin, 100_000 * U);
        usdc.approve(address(insuranceFund), 100_000 * U);
        insuranceFund.donate(100_000 * U);
        vm.stopPrank();
    }

    function setUp() public override {
        _setUpSixDecimal();
        restorer = makeAddr("restorer");
        carol = makeAddr("carol");
        vm.startPrank(admin);
        oracleB = new MockOracle(2_000e18, 18);
        vAMM impl = new vAMM();
        bytes memory init = abi.encodeCall(vAMM.initialize, (address(clearingHouse), address(oracleB), 2_000e18, INITIAL_BASE_RESERVE, LIQUIDITY_INDEX, 0, 100, 1e18));
        vammB = vAMM(address(new ERC1967Proxy(address(impl), init)));
        vammB.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(IMarketRegistry.AddMarketConfig(B_PERP, address(vammB), address(oracleB), address(weth), address(usdc), U, TRADE_FEE_BPS, address(feeRouter), address(insuranceFund)));
        clearingHouse.setRiskParams(B_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 0);
        clearingHouse.setRiskParams(ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, 1_000e18, 0, 0);
        vm.stopPrank();
        fundAndDeposit(restorer, 300_000 * U);
        fundAndDeposit(bob, 200_000 * U);
        fundAndDeposit(carol, 20_000 * U);
        fundAndDeposit(alice, 16_000 * U);
        vm.startPrank(alice);
        clearingHouse.openPosition(B_PERP, false, 10e18, 0, block.timestamp);
        clearingHouse.openPosition(ETH_PERP, true, 50e18, 0, block.timestamp);
        vm.stopPrank();
        vm.prank(carol);
        clearingHouse.openPosition(B_PERP, true, 5e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(B_PERP, false, 40e18, 0, block.timestamp);
    }

    function _free() internal view returns (uint256) {
        uint256 value = vault.getTokenValueX18(address(usdc), vault.balanceOf(alice, address(usdc)));
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        return value > reserved ? value - reserved : 0;
    }

    function test_AddMarginSettlesSiblingFundingFirst() public {
        // A 1% haircut on the quote token.
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = 100;
        vm.prank(admin);
        vault.setCollateralParams(address(usdc), cfg);
        // The B index sits 1% above its mark, so shorts pay funding.
        oracleB.setPrice(2_020e18);
        clearingHouse.settleFunding(B_PERP, bob);
        // Leave only a little free collateral.
        uint256 free = _free();
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), (free - 5e18) * 100 / 99 / 1e12);
        // Alice's B short pays funding for three hours; nobody settles it for her.
        for (uint256 i; i < 3; ++i) {
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            clearingHouse.settleFunding(B_PERP, bob);
        }
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP));
        assertFalse(clearingHouse.isLiquidatable(alice, B_PERP));

        // The state a direct settlement of the B sibling leaves: its funding indices, margin and
        // debt, Alice's balance and B's funding pot.
        IClearingHouse.PositionView memory bBefore = clearingHouse.getPosition(alice, B_PERP);
        uint256 balBefore = vault.balanceOf(alice, address(usdc));
        uint256 potBefore = clearingHouse.fundingPot(B_PERP);
        uint256 freeBefore = _free();
        uint256 snap = vm.snapshotState();
        clearingHouse.settleFunding(B_PERP, alice);
        IClearingHouse.PositionView memory bSettled = clearingHouse.getPosition(alice, B_PERP);
        uint256 balSettled = vault.balanceOf(alice, address(usdc));
        uint256 potSettled = clearingHouse.fundingPot(B_PERP);
        uint256 freeAfter = _free();
        vm.revertToState(snap);
        // The sibling has funding pending, so its settlement is observable.
        assertGt(bSettled.lastFundingPayIndex, bBefore.lastFundingPayIndex, "no funding pending on B");
        assertLt(balSettled, balBefore, "B's debit not pending");
        assertGt(potSettled, potBefore, "B's pot not credited by the settlement");

        // A top-up on the ETH position settles the B sibling first: afterwards B, Alice's balance and
        // B's pot are exactly as the direct settlement left them.
        uint256 topUp = freeBefore < freeAfter ? freeBefore : freeAfter;
        uint256 marginBefore = clearingHouse.getPosition(alice, ETH_PERP).margin;
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, topUp);
        IClearingHouse.PositionView memory bAfter = clearingHouse.getPosition(alice, B_PERP);
        assertEq(bAfter.lastFundingPayIndex, bSettled.lastFundingPayIndex, "B pay index not settled");
        assertEq(bAfter.lastFundingReceiveIndex, bSettled.lastFundingReceiveIndex, "B receive index not settled");
        assertEq(bAfter.lastHoldingFeeIndexX18, bSettled.lastHoldingFeeIndexX18, "B holding fee not settled");
        assertEq(bAfter.margin, bSettled.margin, "B margin not settled");
        assertEq(bAfter.fundingDebt, bSettled.fundingDebt, "B debt not settled");
        assertEq(vault.balanceOf(alice, address(usdc)), balSettled, "B debit not taken from the balance");
        assertEq(clearingHouse.fundingPot(B_PERP), potSettled, "B pot not credited");
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).margin, marginBefore + topUp);
    }
}
