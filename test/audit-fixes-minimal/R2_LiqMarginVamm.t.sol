// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {BaseTest} from "../BaseTest.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {Calculations} from "../../src/Libraries/Calculations.sol";
import {vAMM} from "../../src/vAMM.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";

// =============================================================================
// Helper Contracts
// =============================================================================

contract R2TraderLeg {
    ClearingHouse public immutable ch;

    constructor(ClearingHouse _ch) {
        ch = _ch;
    }

    function deposit(address vaultAddr, address token, uint256 amount) external {
        IERC20(token).approve(vaultAddr, amount);
        ch.deposit(token, amount);
    }

    function openPos(bytes32 marketId, bool isLong, uint128 size) external {
        ch.openPosition(marketId, isLong, size, 0, block.timestamp);
    }

    function closePos(bytes32 marketId, uint128 size) external {
        ch.closePosition(marketId, size, 0, block.timestamp);
    }
}

contract R2AtomicOppositeLiqAttacker {
    ClearingHouse public immutable ch;
    R2TraderLeg public immutable legA1;
    R2TraderLeg public immutable legA2;

    constructor(ClearingHouse _ch) {
        ch = _ch;
        legA1 = new R2TraderLeg(_ch);
        legA2 = new R2TraderLeg(_ch);
    }

    function executeSameBlockSandwich(
        bytes32 marketId,
        address victim,
        uint128 a1Size,
        uint128 victimSize,
        uint128 a2Size
    ) external {
        legA1.closePos(marketId, a1Size);
        ch.liquidate(victim, marketId, victimSize, 0);
        ch.liquidate(address(legA2), marketId, a2Size, 0);
    }
}

interface IR2SenderHook {
    function onTransferFrom(uint256 amount) external;
}

contract R2CallbackQuoteToken is ERC20 {
    constructor() ERC20("Callback USD", "CBUSD") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        if (from.code.length > 0) {
            IR2SenderHook(from).onTransferFrom(amount);
        }
        return super.transferFrom(from, to, amount);
    }
}

contract R2ReenterDepositMarginAttacker is IR2SenderHook {
    ClearingHouse public immutable ch;
    bytes32 public targetM2;
    uint8 public reenterMode; // 0 = none, 1 = removeMargin, 2 = addMargin

    constructor(ClearingHouse _ch) {
        ch = _ch;
    }

    function setupAndDeposit(address vaultAddr, address token, uint256 amount) external {
        ERC20(token).approve(vaultAddr, type(uint256).max);
        ch.deposit(token, amount);
    }

    function openPos(bytes32 mkt, bool isLong, uint128 size) external {
        ch.openPosition(mkt, isLong, size, 0, block.timestamp);
    }

    function addM(bytes32 mkt, uint256 amount) external {
        ch.addMargin(mkt, amount);
    }

    function attackDepositMargin(bytes32 m1, bytes32 m2, uint256 amount, uint8 mode) external {
        targetM2 = m2;
        reenterMode = mode;
        ch.depositMargin(m1, amount);
        reenterMode = 0;
    }

    function onTransferFrom(uint256) external override {
        uint8 mode = reenterMode;
        if (mode != 0) {
            reenterMode = 0;
            if (mode == 1) {
                ch.removeMargin(targetM2, 1);
            } else {
                ch.addMargin(targetM2, 1);
            }
        }
    }
}

contract R2CalculationsHarness {
    function mulDiv(uint256 a, uint256 b, uint256 d) external pure returns (uint256) {
        return Calculations.mulDiv(a, b, d);
    }

    function sqrtRatio(uint256 a, uint256 b, uint256 d, bool roundUp) external pure returns (uint256) {
        return Calculations.sqrtRatio(a, b, d, roundUp);
    }
}

// =============================================================================
// Round 2 Regression Tests: Liquidation, Margin & vAMM
// =============================================================================

/// @notice Permanent regression tests for confirmed Round 2 Solace findings on ClearingHouse
///         liquidation, margin management, vAMM, and Calculations:
///         CL-10, CL-17, CL-21, CL-22, CL-23, CL-25, CL-28, CL-29, CL-30, CL-34,
///         CL-35, CL-49, CL-65, CL-69-S2, CL-70-S1/S3, CL-71, DR-L011, DR-L035, DR-L036.
contract R2_LiqMarginVammTest is BaseTest {
    // -------------------------------------------------------------------------
    // Internal Helpers
    // -------------------------------------------------------------------------

    /// @dev Writes directly to ClearingHouse slot 27 (_owedPenaltyRaw) + slot 33 (_penaltyOwedEpoch = 0)
    ///      since liquidationPenaltyOwedUnits is a custom epoch-scoped getter.
    function _setOwedPenalty(address account, bytes32 marketId, uint256 units) internal {
        bytes32 owedSlot = keccak256(abi.encode(marketId, keccak256(abi.encode(account, uint256(27)))));
        bytes32 epochSlot = keccak256(abi.encode(marketId, keccak256(abi.encode(account, uint256(33)))));
        vm.store(address(clearingHouse), owedSlot, bytes32(units));
        vm.store(address(clearingHouse), epochSlot, bytes32(uint256(0)));
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(account, marketId), units, "owed penalty slot mismatch");
    }

    /// @dev Writes directly to positions[account][marketId].fundingDebt (slot 3 base + 6).
    function _setFundingDebt(address account, bytes32 marketId, uint256 debt) internal {
        bytes32 posBase = keccak256(abi.encode(marketId, keccak256(abi.encode(account, uint256(3)))));
        vm.store(address(clearingHouse), bytes32(uint256(posBase) + 6), bytes32(debt));
        assertEq(clearingHouse.getPosition(account, marketId).fundingDebt, debt, "fundingDebt slot mismatch");
    }

    function _deployVamm(
        MockOracle mOracle,
        uint256 initPrice,
        uint256 initBase,
        uint256 kFunding
    ) internal returns (vAMM v) {
        v = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (
                            address(clearingHouse),
                            address(mOracle),
                            initPrice,
                            initBase,
                            LIQUIDITY_INDEX,
                            VAMM_FEE_BPS,
                            FUNDING_MAX_BPS_PER_HOUR,
                            kFunding
                        )
                    )
                )
            )
        );
        v.setRegistry(address(marketRegistry));
    }

    function _deployUsdcMarket(
        bytes32 marketId,
        uint256 initPrice,
        uint256 initBase,
        uint16 feeBps,
        uint256 kFunding,
        uint256 imr,
        uint256 mmr,
        uint256 pen
    ) internal returns (MockOracle mOracle, vAMM mVamm) {
        vm.startPrank(admin);
        mOracle = new MockOracle(initPrice, 18);
        mOracle.setMarketRegistry(address(marketRegistry));
        mVamm = _deployVamm(mOracle, initPrice, initBase, kFunding);
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: marketId,
                vamm: address(mVamm),
                oracle: address(mOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: feeBps,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(marketId, imr, mmr, pen, 0, 0, 0);
        vm.stopPrank();
    }

    // -------------------------------------------------------------------------
    // CL-10: depositMargin cures multi-position fundingDebt first via payTopUpDebt,
    //        rebases underbacked margins, and bounds depeg top-ups cleanly
    // -------------------------------------------------------------------------

    function test_CL10_DepositMarginCuresMultiPositionFundingDebt() public {
        bytes32 btcPerp = keccak256("CL10-BTC-PERP");
        _deployUsdcMarket(
            btcPerp, INITIAL_ETH_PRICE, INITIAL_BASE_RESERVE, TRADE_FEE_BPS, FUNDING_K, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS
        );

        fundAndDeposit(alice, 2_200 * USDC_UNIT);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(btcPerp, true, 1e18, 0, block.timestamp);
        uint256 free = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        clearingHouse.addMargin(btcPerp, free);
        vm.stopPrank();

        // Pause ordinary deposits; move ETH up so ETH_PERP has healthy unrealized profit
        oracle.setPrice(2_300e18);
        vm.prank(admin);
        vault.setPause(address(usdc), true, false);

        // Encumber full vault balance with owed penalty on sibling and inject 10e18 fundingDebt on ETH_PERP
        uint256 bal = vault.balanceOf(alice, address(usdc));
        _setOwedPenalty(alice, btcPerp, bal);
        _setFundingDebt(alice, ETH_PERP, 10e18);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "ETH_PERP liquidatable due to fundingDebt");

        // Depositing exact debt (10 USDC) via depositMargin cures fundingDebt completely via payTopUpDebt
        usdc.mint(alice, 30 * USDC_UNIT);
        vm.startPrank(alice);
        usdc.approve(address(vault), type(uint256).max);
        clearingHouse.depositMargin(ETH_PERP, 10 * USDC_UNIT);

        assertEq(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, 0, "fundingDebt must be cured in full");
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "position must no longer be liquidatable");
        (uint256 locked,) = clearingHouse.marginLocks(alice, ETH_PERP);
        assertEq(locked, 0, "pure debt cure locks zero margin");

        // Excess top-up above IMR once debt is cured still reverts ExceedsMarginTopUp
        vm.expectRevert(ClearingHouse.ExceedsMarginTopUp.selector);
        clearingHouse.depositMargin(ETH_PERP, 20 * USDC_UNIT);
        vm.stopPrank();
    }

    function test_CL10_DepositMarginRebasesUnderbackedAndCapsDepegTopUp() public {
        bytes32 btcPerp = keccak256("CL10-DEPEG-BTC");
        _deployUsdcMarket(
            btcPerp, INITIAL_ETH_PRICE, INITIAL_BASE_RESERVE, TRADE_FEE_BPS, FUNDING_K, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS
        );

        fundAndDeposit(alice, 5_600 * USDC_UNIT);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(btcPerp, true, 1e18, 0, block.timestamp);
        clearingHouse.addMargin(ETH_PERP, 400e18);
        uint256 rem = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        clearingHouse.addMargin(btcPerp, rem);
        vm.stopPrank();

        uint256 snap = vm.snapshotState();

        // Case 1: Underbacked after socializeLoss (parValue < reserved) -> _rebaseMargins prevents sibling dilution
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), 2_800 * USDC_UNIT);
        oracle.setPrice(1_700e18);

        uint256 m1Before = clearingHouse.getPosition(alice, ETH_PERP).margin;
        uint256 resBefore = clearingHouse._totalReservedMargin(alice);
        uint256 valBefore = vault.getTokenValueX18(address(usdc), vault.balanceOf(alice, address(usdc)));
        uint256 m1BackedBefore = Calculations.mulDiv(m1Before, valBefore, resBefore);

        usdc.mint(alice, 100 * USDC_UNIT);
        vm.startPrank(alice);
        usdc.approve(address(vault), 100 * USDC_UNIT);
        clearingHouse.depositMargin(ETH_PERP, 100 * USDC_UNIT);
        vm.stopPrank();

        uint256 m1After = clearingHouse.getPosition(alice, ETH_PERP).margin;
        uint256 resAfter = clearingHouse._totalReservedMargin(alice);
        uint256 valAfter = vault.getTokenValueX18(address(usdc), vault.balanceOf(alice, address(usdc)));
        uint256 m1BackedAfter = resAfter > valAfter ? Calculations.mulDiv(m1After, valAfter, resAfter) : m1After;

        assertGe(m1BackedAfter - m1BackedBefore, 99e18, "rebased depositMargin must not dilute into sibling");

        // Case 2: Under quote depeg (USDC = $0.50), nominal margin addition and lock stay bounded by live value
        vm.revertToState(snap);
        oracle.setSymbolPrice("USDC", 0.5e18);
        oracle.setPrice(1_700e18);

        m1Before = clearingHouse.getPosition(alice, ETH_PERP).margin;
        resBefore = clearingHouse._totalReservedMargin(alice);
        valBefore = vault.getTokenValueX18(address(usdc), vault.balanceOf(alice, address(usdc)));
        m1BackedBefore = Calculations.mulDiv(m1Before, valBefore, resBefore);

        usdc.mint(alice, 200 * USDC_UNIT);
        vm.startPrank(alice);
        usdc.approve(address(vault), 200 * USDC_UNIT);
        clearingHouse.depositMargin(ETH_PERP, 200 * USDC_UNIT);
        vm.stopPrank();

        m1After = clearingHouse.getPosition(alice, ETH_PERP).margin;
        resAfter = clearingHouse._totalReservedMargin(alice);
        valAfter = vault.getTokenValueX18(address(usdc), vault.balanceOf(alice, address(usdc)));
        m1BackedAfter = Calculations.mulDiv(m1After, valAfter, resAfter);

        (uint256 locked,) = clearingHouse.marginLocks(alice, ETH_PERP);
        assertEq(locked, 200e18, "non-diluting nominal lock equals par-at-1 cap (200e18)");
        assertEq(m1After, m1Before + 200e18, "nominal margin addition preserves full $100 backed value without sibling dilution");
        assertGe(m1BackedAfter - m1BackedBefore, 99e18, "full $100 live value backs target position under 50% depeg");
    }

    // -------------------------------------------------------------------------
    // CL-17: Underbacked & owed-encumbered partial liquidation preserves margin
    //        ratio and does NOT cut margin while paying keeper 0
    // -------------------------------------------------------------------------

    function test_CL17_UnderbackedPartialLiquidationPreservesMarginAndRatio() public {
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 1000, 500, 200, 0, 0, 0);

        fundAndDeposit(alice, 300 * USDC_UNIT);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        uint256 free = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        if (free > 0) clearingHouse.addMargin(ETH_PERP, free);
        vm.stopPrank();

        // Oracle falls to $1,820 and USDC depegs to $0.80 -> underbacked (value < reserved)
        oracle.setPrice(1_820e18);
        oracle.setSymbolPrice("USDC", 0.8e18);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "alice should be liquidatable");

        uint256 keeperBefore = vault.balanceOf(liquidator, address(usdc));
        uint256 marginBefore = clearingHouse.getPosition(alice, ETH_PERP).margin;
        uint256 ratioBefore = clearingHouse.getMarginRatio(alice, ETH_PERP);

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 0.1e18, 0);

        uint256 keeperPaid = vault.balanceOf(liquidator, address(usdc)) - keeperBefore;
        uint256 marginAfter = clearingHouse.getPosition(alice, ETH_PERP).margin;

        assertGe(clearingHouse.getMarginRatio(alice, ETH_PERP), ratioBefore, "margin ratio must not degrade");
        if (keeperPaid == 0) {
            assertGe(marginAfter, (marginBefore * 9) / 10, "margin must NOT be cut beyond sliceMargin when keeper paid 0");
        }
    }

    function test_CL17_OwedEncumberedPartialLiquidationDoesNotCutMarginOnZeroKeeperPay() public {
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 1000, 500, 200, 0, 0, 0);

        fundAndDeposit(alice, 300 * USDC_UNIT);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        uint256 free = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        if (free > 0) clearingHouse.addMargin(ETH_PERP, free);
        vm.stopPrank();

        fundAndDeposit(bob, 100_000 * USDC_UNIT);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 15e18, 0, block.timestamp);

        _setOwedPenalty(alice, ETH_PERP, 40 * USDC_UNIT);
        oracle.setPrice(1_790e18);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "alice should be liquidatable");

        uint256 keeperBefore = vault.balanceOf(liquidator, address(usdc));
        uint256 marginBefore = clearingHouse.getPosition(alice, ETH_PERP).margin;
        uint256 ratioBefore = clearingHouse.getMarginRatio(alice, ETH_PERP);

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 0.1e18, 0);

        uint256 keeperPaid = vault.balanceOf(liquidator, address(usdc)) - keeperBefore;
        int256 realized = clearingHouse.getPosition(alice, ETH_PERP).realizedPnL;
        assertGt(realized, 0, "trade realized positive PnL");

        uint256 postTrade = marginBefore + uint256(realized);
        uint256 expectedPostTradeMargin = postTrade - Calculations.mulDiv(postTrade, 0.1e18, 1e18);
        uint256 marginAfter = clearingHouse.getPosition(alice, ETH_PERP).margin;

        assertGe(clearingHouse.getMarginRatio(alice, ETH_PERP), ratioBefore, "margin ratio must not degrade");
        assertEq(keeperPaid, 0, "keeper payout is 0 when owed encumbers balance above ratio floor");
        assertEq(marginAfter, expectedPostTradeMargin, "position.margin must NOT be cut when keeper payout is 0");
    }

    // -------------------------------------------------------------------------
    // CL-21: Same-block opposite-side liquidation sandwich reverts SameBlockPostLiquidationTrade
    // -------------------------------------------------------------------------

    function test_CL21_SameBlockOppositeSideLiquidationReverts() public {
        bytes32 mkt = keccak256("CL21-MKT");
        (MockOracle mOracle,) = _deployUsdcMarket(mkt, 1e18, 1_000e18, 10, FUNDING_K, 1000, 500, 200);

        R2AtomicOppositeLiqAttacker attacker = new R2AtomicOppositeLiqAttacker(clearingHouse);
        vm.prank(admin);
        clearingHouse.setWhitelistedLiquidator(address(attacker), true);

        // Pre-block delta-neutral setup: A1 long 10e18, A2 short 10e18
        usdc.mint(address(attacker.legA1()), 2e18);
        attacker.legA1().deposit(address(vault), address(usdc), 2e18);
        attacker.legA1().openPos(mkt, true, 10e18);

        usdc.mint(address(attacker.legA2()), 1.02e18);
        attacker.legA2().deposit(address(vault), address(usdc), 1.02e18);
        attacker.legA2().openPos(mkt, false, 10e18);

        // Market rallies to $1.14; victim Alice opens 10e18 long near top
        mOracle.setPrice(1.14e18);
        fundAndDeposit(bob, 100e18);
        vm.prank(bob);
        clearingHouse.openPosition(mkt, true, 63e18, 0, block.timestamp);

        fundAndDeposit(alice, 1.35e18);
        vm.prank(alice);
        clearingHouse.openPosition(mkt, true, 10e18, 0, block.timestamp);

        // Mark pulls back and index settles at $1.065 -> both Alice (long) and A2 (short) liquidatable
        vm.prank(bob);
        clearingHouse.closePosition(mkt, 35e18, 0, block.timestamp);
        mOracle.setPrice(1.065e18);
        assertTrue(clearingHouse.isLiquidatable(address(attacker.legA2()), mkt), "A2 short liquidatable");
        assertTrue(clearingHouse.isLiquidatable(alice, mkt), "victim alice liquidatable");

        // Atomic same-block opposite-side liquidation sandwich MUST revert SameBlockPostLiquidationTrade
        vm.roll(block.number + 1);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        attacker.executeSameBlockSandwich(mkt, alice, 10e18, 10e18, 10e18);

        // Liquidating Alice (long) succeeds, opposite-side A2 (short) reverts in same block, succeeds next block
        address legA2 = address(attacker.legA2());
        vm.startPrank(address(attacker));
        clearingHouse.liquidate(alice, mkt, 10e18, 0);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.liquidate(legA2, mkt, 10e18, 0);
        vm.roll(block.number + 1);
        clearingHouse.liquidate(legA2, mkt, 10e18, 0);
        vm.stopPrank();
        assertEq(clearingHouse.getPosition(address(attacker.legA2()), mkt).size, 0, "next-block opposite liq succeeds");
    }

    // -------------------------------------------------------------------------
    // CL-22: Bankrupt partial liquidation reverts MustLiquidateMore;
    //        1-wei / sub-1bps / sub-minSize partial liquidation reverts RemainingBelowMinLiquidateFull
    // -------------------------------------------------------------------------

    function test_CL22_BankruptPartialLiquidationRevertsMustLiquidateMore() public {
        bytes32 mkt6 = keccak256("CL22-USDC6");

        vm.startPrank(admin);
        MockERC20 usdc6 = new MockERC20("USD Coin 6", "USDC6", 6);
        oracle.setSymbolPrice("USDC6", 1e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc6),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC6"
            })
        );
        MockOracle oracle6 = new MockOracle(100e18, 18);
        oracle6.setMarketRegistry(address(marketRegistry));
        vAMM vamm6 = _deployVamm(oracle6, 100e18, 200e18, FUNDING_K);
        InsuranceFund fund6 = new InsuranceFund(address(usdc6), address(clearingHouse));
        FeeRouter router6 = new FeeRouter(address(usdc6), address(fund6), treasury, address(clearingHouse), 5000, 5000);
        fund6.setFeeRouter(address(router6), true);
        fund6.setAuthorized(address(clearingHouse), true);
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: mkt6,
                vamm: address(vamm6),
                oracle: address(oracle6),
                baseAsset: address(weth),
                quoteToken: address(usdc6),
                baseUnit: 1e18,
                feeBps: 10,
                feeRouter: address(router6),
                insuranceFund: address(fund6)
            })
        );
        clearingHouse.setRiskParams(mkt6, 1000, 500, 200, 0, 0, 1e18);
        usdc6.mint(admin, 100_000e6);
        usdc6.approve(address(fund6), 100_000e6);
        fund6.donate(100_000e6);
        vm.stopPrank();

        // Alice opens 15e18 long; Bob shorts 80e18 to crash mark
        usdc6.mint(alice, 320e6);
        vm.startPrank(alice);
        usdc6.approve(address(vault), 320e6);
        clearingHouse.deposit(address(usdc6), 320e6);
        clearingHouse.openPosition(mkt6, true, 15e18, 0, block.timestamp);
        vm.stopPrank();

        usdc6.mint(bob, 50_000e6);
        vm.startPrank(bob);
        usdc6.approve(address(vault), 50_000e6);
        clearingHouse.deposit(address(usdc6), 50_000e6);
        clearingHouse.openPosition(mkt6, false, 80e18, 0, block.timestamp);
        vm.stopPrank();

        // Band-capped full liquidation leaves Alice bankrupt (balance == 0, margin == 0, size > minSize)
        oracle6.setPrice(vamm6.getMarkPrice());
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, mkt6, 15e18, 0);

        assertEq(vault.balanceOf(alice, address(usdc6)), 0, "alice must be bankrupt");
        assertEq(clearingHouse.getPosition(alice, mkt6).margin, 0, "alice margin must be 0");
        int256 remSize = clearingHouse.getPosition(alice, mkt6).size;
        assertGt(remSize, 2e18, "alice has > 2e18 open");

        oracle6.setPrice(vamm6.getMarkPrice());
        uint256 fundBefore = usdc6.balanceOf(address(fund6));

        vm.roll(block.number + 1);
        vm.startPrank(liquidator);
        // 1-wei partial liquidation on bankrupt account reverts MustLiquidateMore
        vm.expectRevert(ClearingHouse.MustLiquidateMore.selector);
        clearingHouse.liquidate(alice, mkt6, 1, 0);

        // Even >= minSize partial liquidation on bankrupt account reverts MustLiquidateMore
        vm.expectRevert(ClearingHouse.MustLiquidateMore.selector);
        clearingHouse.liquidate(alice, mkt6, 2e18, 0);
        vm.stopPrank();

        assertEq(usdc6.balanceOf(address(fund6)), fundBefore, "InsuranceFund not drained by reverted dust liqs");

        // Bob is NOT censored in this block because the dust liquidations reverted
        vm.prank(bob);
        clearingHouse.closePosition(mkt6, 1e18, 0, block.timestamp);

        // Full liquidation request (even if band-capped) still succeeds
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, mkt6, uint128(uint256(remSize)), 0);
        assertLt(clearingHouse.getPosition(alice, mkt6).size, remSize, "full liquidation attempt succeeded");
    }

    function test_CL22_DustAndSubMinPartialLiquidationReverts() public {
        // Non-bankrupt liquidatable position (effectiveMarginBefore > 0 && vaultBalance > 0)
        fundAndDeposit(alice, 1_500 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);

        oracle.setPrice(1_920e18);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "alice liquidatable");
        assertGt(vault.balanceOf(alice, address(usdc)), 0, "alice non-bankrupt");

        vm.startPrank(liquidator);
        // tradeSize <= 1 reverts RemainingBelowMinLiquidateFull
        vm.expectRevert(ClearingHouse.RemainingBelowMinLiquidateFull.selector);
        clearingHouse.liquidate(alice, ETH_PERP, 1, 0);

        // Sub-1bps partial liquidation (0.0005 ETH out of 10 ETH = 0.5 bps) reverts RemainingBelowMinLiquidateFull
        vm.expectRevert(ClearingHouse.RemainingBelowMinLiquidateFull.selector);
        clearingHouse.liquidate(alice, ETH_PERP, 5e14, 0);
        vm.stopPrank();

        // With minPositionSize = 1e18, partial liquidation < minSize (0.5e18) reverts RemainingBelowMinLiquidateFull
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 1e18);

        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.RemainingBelowMinLiquidateFull.selector);
        clearingHouse.liquidate(alice, ETH_PERP, 0.5e18, 0);
    }

    // -------------------------------------------------------------------------
    // CL-23: removeMargin & addMargin have nonReentrant blocking depositMargin callback reentrancy
    // -------------------------------------------------------------------------

    function test_CL23_DepositMarginCallbackReentrancyBlockedOnRemoveAndAddMargin() public {
        bytes32 m1 = keccak256("CL23-M1");
        bytes32 m2 = keccak256("CL23-M2");

        vm.startPrank(admin);
        R2CallbackQuoteToken cbToken = new R2CallbackQuoteToken();
        oracle.setSymbolPrice("CBUSD", 1e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(cbToken),
                baseUnit: 1e18,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "CBUSD"
            })
        );
        MockOracle o1 = new MockOracle(100e18, 18);
        MockOracle o2 = new MockOracle(100e18, 18);
        o1.setMarketRegistry(address(marketRegistry));
        o2.setMarketRegistry(address(marketRegistry));
        InsuranceFund f = new InsuranceFund(address(cbToken), address(clearingHouse));
        FeeRouter r = new FeeRouter(address(cbToken), address(f), treasury, address(clearingHouse), 5000, 5000);
        f.setFeeRouter(address(r), true);
        f.setAuthorized(address(clearingHouse), true);

        vAMM v1 = _deployVamm(o1, 100e18, 10_000e18, FUNDING_K);
        vAMM v2 = _deployVamm(o2, 100e18, 10_000e18, FUNDING_K);
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: m1,
                vamm: address(v1),
                oracle: address(o1),
                baseAsset: address(weth),
                quoteToken: address(cbToken),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(r),
                insuranceFund: address(f)
            })
        );
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: m2,
                vamm: address(v2),
                oracle: address(o2),
                baseAsset: address(weth),
                quoteToken: address(cbToken),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(r),
                insuranceFund: address(f)
            })
        );
        clearingHouse.setRiskParams(m1, 1000, 500, 200, 0, 0, 0);
        clearingHouse.setRiskParams(m2, 1000, 500, 200, 0, 0, 0);
        vm.stopPrank();

        R2ReenterDepositMarginAttacker attacker = new R2ReenterDepositMarginAttacker(clearingHouse);
        cbToken.mint(address(attacker), 2_000e18);
        attacker.setupAndDeposit(address(vault), address(cbToken), 1_500e18);

        attacker.openPos(m1, true, 50e18);
        attacker.openPos(m2, true, 40e18);
        attacker.addM(m2, 100e18);
        o1.setPrice(99.5e18);

        _setOwedPenalty(address(attacker), m2, 400e18);

        vm.prank(admin);
        vault.setPause(address(cbToken), true, false);

        // Callback reentering removeMargin reverts ReentrancyGuardReentrantCall
        vm.expectRevert(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        attacker.attackDepositMargin(m1, m2, 400e18, 1);

        // Callback reentering addMargin also reverts ReentrancyGuardReentrantCall
        vm.expectRevert(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        attacker.attackDepositMargin(m1, m2, 400e18, 2);

        assertEq(clearingHouse.liquidationPenaltyOwedUnits(address(attacker), m2), 400e18, "M2 owed intact");
        assertEq(vault.balanceOf(address(attacker), address(cbToken)), 1_500e18, "no tokens injected while paused");
    }

    // -------------------------------------------------------------------------
    // CL-25: Zero-entry-price short open reverts AmountZero
    // -------------------------------------------------------------------------

    function test_CL25_ZeroEntryPriceShortOpenRevertsAmountZero() public {
        bytes32 micro = keccak256("CL25-MICRO");
        _deployUsdcMarket(micro, 1, 10_000e18, 10, FUNDING_K, 1000, 500, 200);

        address attackerB = makeAddr("cl25AttackerB");
        fundAndDeposit(bob, 100_000 * USDC_UNIT);
        fundAndDeposit(alice, 200 * USDC_UNIT);
        fundAndDeposit(attackerB, 200 * USDC_UNIT);

        // Nudge reserveQuote slightly above 10_000 so 1.9e18 short gets quoteOut == 1 -> execPxX18 == 0
        vm.prank(attackerB);
        clearingHouse.openPosition(micro, true, 100e18, 0, block.timestamp);

        vm.prank(alice);
        vm.expectRevert(ClearingHouse.AmountZero.selector);
        clearingHouse.openPosition(micro, false, 1.9e18, 0, block.timestamp);

        assertEq(clearingHouse.getPosition(alice, micro).size, 0, "zero-entry short must not open");
    }

    // -------------------------------------------------------------------------
    // CL-28: Zero-fee market releases flipExcess margin for underbacked flips
    // -------------------------------------------------------------------------

    function test_CL28_ZeroFeeMarketUnderbackedFlipSucceeds() public {
        vm.startPrank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 1000, 500, 200, 0, 0, 0);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(ETH_PERP, 0, address(feeRouter), address(insuranceFund));
        vm.stopPrank();

        fundAndDeposit(alice, 1_000 * USDC_UNIT);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        uint256 free = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        if (free > 0) clearingHouse.addMargin(ETH_PERP, free);
        vm.stopPrank();

        // USDC depegs to $0.90 -> underbacked ($900 < $1,000), healthy, well above newReq (~$100)
        oracle.setSymbolPrice("USDC", 0.9e18);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "alice is healthy");

        // Flip from +2 ETH to -0.5 ETH succeeds directly with feeBps == 0
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 2.5e18, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, -0.5e18, "zero-fee underbacked flip succeeded");
    }

    // -------------------------------------------------------------------------
    // CL-29: Short band-capped liquidation with strict non-zero amountLimit
    //        that scales to 0 reverts "slippage" instead of disabling slippage check
    // -------------------------------------------------------------------------

    function test_CL29_ShortBandCappedLiquidationStrictAmountLimitRevertsSlippage() public {
        bytes32 mkt = keccak256("CL29-SHORT-SLIP");
        (MockOracle mOracle,) = _deployUsdcMarket(mkt, 1e18, 100e18, 0, FUNDING_K, 1000, 500, 200);

        fundAndDeposit(alice, 30 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(mkt, false, 50e18, 0, block.timestamp);

        fundAndDeposit(bob, 1_000 * USDC_UNIT);
        vm.prank(bob);
        clearingHouse.openPosition(mkt, true, 50e18, 0, block.timestamp);

        mOracle.setPrice(1.25e18);
        assertTrue(clearingHouse.isLiquidatable(alice, mkt), "alice short liquidatable");

        // Strict non-zero amountLimit = 2 wei scales to 0 on band-capped short -> MUST revert "slippage"
        vm.prank(liquidator);
        vm.expectRevert(bytes("slippage"));
        clearingHouse.liquidate(alice, mkt, 50e18, 2);

        // Explicit 0 sentinel (no limit) still succeeds
        int256 sizeBefore = clearingHouse.getPosition(alice, mkt).size;
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, mkt, 50e18, 0);
        assertGt(clearingHouse.getPosition(alice, mkt).size, sizeBefore, "uncapped-limit liq succeeds");
    }

    // -------------------------------------------------------------------------
    // CL-30: checkCloseFill allows 1-wei short and 3-wei long closes at mark == index
    //        when a same-quote sibling oracle is down
    // -------------------------------------------------------------------------

    function test_CL30_CheckCloseFillAllowsSmallShortAndLongCloseAtMarkEqualsIndex() public {
        bytes32 mktShort = keccak256("CL30-SHORT-1");
        bytes32 mktLong = keccak256("CL30-LONG-05");
        bytes32 mktSib = keccak256("CL30-SIBLING");

        (MockOracle oShort, vAMM vShort) = _deployUsdcMarket(mktShort, 1e18, 1_000e18, 0, FUNDING_K, 1000, 500, 200);
        (MockOracle oLong, vAMM vLong) = _deployUsdcMarket(mktLong, 0.5e18, 1_000e18, 0, FUNDING_K, 1000, 500, 200);
        (MockOracle oSib,) = _deployUsdcMarket(mktSib, 100e18, 1_000e18, 0, FUNDING_K, 1000, 500, 200);

        fundAndDeposit(alice, 1_000 * USDC_UNIT);
        fundAndDeposit(bob, 1_000 * USDC_UNIT);

        vm.startPrank(alice);
        clearingHouse.openPosition(mktShort, false, 1e18, 0, block.timestamp);
        clearingHouse.closePosition(mktShort, uint128(1e18 - 1), 0, block.timestamp);
        clearingHouse.openPosition(mktLong, true, 1e18, 0, block.timestamp);
        clearingHouse.closePosition(mktLong, uint128(1e18 - 3), 0, block.timestamp);
        clearingHouse.openPosition(mktSib, true, 1e18, 0, block.timestamp);
        vm.stopPrank();

        vm.prank(bob);
        clearingHouse.openPosition(mktShort, true, 1e18, 0, block.timestamp);
        oShort.setPrice(vShort.getMarkPrice());
        oLong.setPrice(vLong.getMarkPrice());

        // Sibling oracle down -> triggers checkCloseFill on both closes
        vm.mockCallRevert(address(oSib), abi.encodeWithSignature("getPrice()"), abi.encode("down"));

        vm.startPrank(alice);
        clearingHouse.closePosition(mktShort, 1, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, mktShort).size, 0, "1-wei short closed cleanly");

        clearingHouse.closePosition(mktLong, 3, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, mktLong).size, 0, "3-wei long closed cleanly");
        vm.stopPrank();
    }

    // -------------------------------------------------------------------------
    // CL-34: Buy-side and sell-side floor-parked mark-restoring opens succeed
    // -------------------------------------------------------------------------

    function test_CL34_BuySideFloorParkedMarkRestoreSucceeds() public {
        bytes32 mktBuyFloor = keccak256("CL34-BUY-FLOOR");
        address charlie = makeAddr("cl34Charlie");
        address arb = makeAddr("cl34Arb");

        (MockOracle mOracle, vAMM v) = _deployUsdcMarket(mktBuyFloor, 100e18, 1_000e18, 0, 100e18, 1000, 500, 200);
        vm.prank(admin);
        v.setMinReserves(500e18, 0);

        fundAndDeposit(bob, 5_000_000e18);
        fundAndDeposit(charlie, 5_000_000e18);
        fundAndDeposit(arb, 5_000_000e18);

        uint256 nowTs = vm.getBlockTimestamp();

        vm.prank(bob);
        clearingHouse.openPosition(mktBuyFloor, false, 100e18, 0, nowTs);

        mOracle.setPrice(380e18);
        vm.prank(charlie);
        clearingHouse.openPosition(mktBuyFloor, true, 590e18, 0, nowTs);

        // Alice parks reserveBase EXACTLY at minReserveBase (500e18)
        mOracle.setPrice(400e18);
        fundAndDeposit(alice, 2_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(mktBuyFloor, true, 10e18, 0, nowTs);
        clearingHouse.withdraw(
            address(usdc), vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice)
        );
        vm.stopPrank();

        (uint256 xParked,) = v.getReserves();
        assertEq(xParked, v.minReserveBase(), "reserveBase parked exactly at minReserveBase");

        // Accrue funding debt on Alice so she becomes liquidatable
        mOracle.setPrice(390e18);
        for (uint256 i = 0; i < 120; i++) {
            nowTs += 1 hours;
            vm.warp(nowTs);
            clearingHouse.settleFunding(mktBuyFloor, alice);
        }
        assertTrue(clearingHouse.isLiquidatable(alice, mktBuyFloor), "Alice liquidatable via funding debt");

        // Index moves above mark / (1 - band): mark (~400) < 430 * 0.97 = 417.1
        mOracle.setPrice(430e18);
        uint256 markNow = v.getMarkPrice();
        uint256 bandFloor = (430e18 * 9700) / 10_000;
        assertLt(markNow, bandFloor, "mark below liquidation band");

        vm.prank(liquidator);
        vm.expectRevert(abi.encodeWithSelector(ClearingHouse.LiquidationPriceOutOfBand.selector, markNow, 430e18));
        clearingHouse.liquidate(alice, mktBuyFloor, 10e18, 0);

        // Single-account mark-restoring long open SUCCEEDS even with x == minReserveBase
        vm.prank(arb);
        clearingHouse.openPosition(mktBuyFloor, true, 15e18, 0, nowTs);
        assertGe(v.getMarkPrice(), bandFloor, "mark restored inside liquidation band");

        // Liquidation is now unblocked
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, mktBuyFloor, 10e18, 0);
        assertLt(clearingHouse.getPosition(alice, mktBuyFloor).size, 10e18, "liquidation unblocked");
    }

    function test_CL34_SellSideNearFloorMarkRestoreSucceeds() public {
        bytes32 mktSellFloor = keccak256("CL34-SELL-FLOOR");
        address arb = makeAddr("cl34SellArb");

        (MockOracle mOracle, vAMM v) = _deployUsdcMarket(mktSellFloor, 1_000e18, 1_000e18, 0, 100e18, 1000, 500, 200);
        vm.prank(admin);
        v.setMinReserves(0, 499_999e18 + 500);

        fundAndDeposit(bob, 5_000_000e18);
        fundAndDeposit(arb, 5_000_000e18);

        uint256 nowTs = vm.getBlockTimestamp();

        // Bob's oversized short clamps reserveQuote near minReserveQuote (y >= minReserveQuote)
        mOracle.setPrice(250e18);
        vm.prank(bob);
        clearingHouse.openPosition(mktSellFloor, false, 2_000e18, 0, nowTs);

        (, uint256 yParked) = v.getReserves();
        assertGe(yParked, v.minReserveQuote(), "reserveQuote at or strictly above minReserveQuote");

        mOracle.setPrice(100e18);
        uint256 markBefore = v.getMarkPrice();
        assertGt(markBefore, (100e18 * 10_300) / 10_000, "mark above liquidation band");

        // Single-account mark-restoring short open SUCCEEDS across near-floor reserveQuote
        vm.prank(arb);
        clearingHouse.openPosition(mktSellFloor, false, 10e18, 0, nowTs);
        assertEq(clearingHouse.getPosition(arb, mktSellFloor).size, -10e18, "arb short opened");
        assertLt(v.getMarkPrice(), markBefore, "mark moved toward index");
    }

    // -------------------------------------------------------------------------
    // CL-35: Overflow-safe sqrtRatio in _maxBandMarkBase allows closing positions
    //        under high reserves and extreme price-crash ratios
    // -------------------------------------------------------------------------

    function test_CL35_HighSupplyLowPriceCloseSucceeds() public {
        bytes32 mkt = keccak256("CL35-HIGH-SUPPLY");
        (, vAMM v) = _deployUsdcMarket(mkt, 1e6, 1e39, 0, FUNDING_K, 1000, 500, 200);
        vm.prank(admin);
        v.setMinReserves(1e38, 1e26);

        fundAndDeposit(alice, 10_000e18);
        uint256 nowTs = vm.getBlockTimestamp();

        vm.startPrank(alice);
        clearingHouse.openPosition(mkt, true, uint128(1e30), 0, nowTs);
        assertEq(clearingHouse.getPosition(alice, mkt).size, int256(1e30));

        clearingHouse.closePosition(mkt, uint128(1e30), 0, nowTs);
        assertEq(clearingHouse.getPosition(alice, mkt).size, 0, "high-supply close succeeded without overflow");
        vm.stopPrank();
    }

    function test_CL35_SubUint128ReservesCrashRatioCloseSucceeds() public {
        bytes32 mkt = keccak256("CL35-CRASH-RATIO");
        (MockOracle mOracle, vAMM v) = _deployUsdcMarket(mkt, 1e10, 1e35, 0, FUNDING_K, 1000, 500, 200);
        vm.prank(admin);
        v.setMinReserves(1e34, 1e26);

        fundAndDeposit(alice, 10_000e18);
        uint256 nowTs = vm.getBlockTimestamp();

        vm.prank(alice);
        clearingHouse.openPosition(mkt, false, uint128(1e26), 0, nowTs);
        assertEq(clearingHouse.getPosition(alice, mkt).size, -int256(1e26));

        // Index crashes to 10 wei; Alice is profitable and closes without mulDiv overflow
        mOracle.setPrice(10);
        assertFalse(clearingHouse.isLiquidatable(alice, mkt));

        vm.prank(alice);
        clearingHouse.closePosition(mkt, uint128(1e26), 0, nowTs);
        assertEq(clearingHouse.getPosition(alice, mkt).size, 0, "crash-ratio short close succeeded without overflow");
    }

    // -------------------------------------------------------------------------
    // CL-49 & CL-69-S2: vAMM.resetReserves enforces maxAllowedChange >= 1 below 10 wei
    // -------------------------------------------------------------------------

    function test_CL49_CL69S2_ResetReservesMakesProgressBelow10Wei() public {
        vm.startPrank(admin);
        MockOracle lowOracle = new MockOracle(5, 18);
        lowOracle.setMarketRegistry(address(marketRegistry));
        vAMM lowVamm = _deployVamm(lowOracle, 5, 1_000e18, FUNDING_K);
        assertEq(lowVamm.getMarkPrice(), 5, "initial mark is 5 wei");

        // Index recovers to $1.00: each cooldown step moves mark up by at least 1 wei
        lowOracle.setPrice(1e18);
        for (uint256 i = 1; i <= 6; i++) {
            vm.warp(vm.getBlockTimestamp() + lowVamm.RESET_COOLDOWN());
            lowVamm.resetReserves(1e18, 1_000e18);
            assertEq(lowVamm.getMarkPrice(), 5 + i, "resetReserves must advance >= 1 wei per step");
        }
        assertEq(lowVamm.getMarkPrice(), 11, "mark escaped < 10 wei regime cleanly");

        // Downward stepping from 10 wei -> 9 wei -> 8 wei does not trap at 9 wei
        MockOracle tenOracle = new MockOracle(10, 18);
        tenOracle.setMarketRegistry(address(marketRegistry));
        vAMM tenVamm = _deployVamm(tenOracle, 10, 1_000e18, FUNDING_K);
        tenOracle.setPrice(1);

        vm.warp(vm.getBlockTimestamp() + tenVamm.RESET_COOLDOWN());
        tenVamm.resetReserves(1, 1_000e18);
        assertEq(tenVamm.getMarkPrice(), 9, "10 wei steps down to 9 wei");

        vm.warp(vm.getBlockTimestamp() + tenVamm.RESET_COOLDOWN());
        tenVamm.resetReserves(1, 1_000e18);
        assertEq(tenVamm.getMarkPrice(), 8, "9 wei steps down to 8 wei (not trapped)");
        vm.stopPrank();
    }

    // -------------------------------------------------------------------------
    // CL-65: Non-USD >= $1 quote token trade fee & liquidation penalty par conversion
    // -------------------------------------------------------------------------

    function test_CL65_NonUsdQuoteTokenParFeeAndLiquidationPenalty() public {
        bytes32 wMkt = keccak256("CL65-GPU-WETH");
        vm.startPrank(admin);
        oracle.setSymbolPrice("WETH", 3_000e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(weth),
                baseUnit: 1e18,
                haircutBps: 2000, // 20% haircut to verify event & penalty split stay at 1:1 par
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "WETH"
            })
        );
        MockOracle ethIdx = new MockOracle(1e18, 18); // 1 base = 1 WETH
        ethIdx.setMarketRegistry(address(marketRegistry));
        vAMM wVamm = _deployVamm(ethIdx, 1e18, 1_000e18, FUNDING_K);
        InsuranceFund wFund = new InsuranceFund(address(weth), address(clearingHouse));
        FeeRouter wRouter = new FeeRouter(address(weth), address(wFund), treasury, address(clearingHouse), 5000, 5000);
        wFund.setFeeRouter(address(wRouter), true);
        wFund.setAuthorized(address(clearingHouse), true);
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: wMkt,
                vamm: address(wVamm),
                oracle: address(ethIdx),
                baseAsset: makeAddr("cl65GpuBase"),
                quoteToken: address(weth),
                baseUnit: 1e18,
                feeBps: 100, // 1% trade fee
                feeRouter: address(wRouter),
                insuranceFund: address(wFund)
            })
        );
        clearingHouse.setRiskParams(wMkt, 1000, 500, 200, 0, 0, 0);
        vm.stopPrank();

        weth.mint(alice, 2e18);
        vm.startPrank(alice);
        weth.approve(address(vault), type(uint256).max);
        clearingHouse.deposit(address(weth), 2e18);
        uint256 balBefore = vault.balanceOf(alice, address(weth));
        clearingHouse.openPosition(wMkt, true, 10e18, 0, block.timestamp);
        vm.stopPrank();

        // Trade notional ~10.1 WETH -> 1% par trade fee is ~0.101 WETH (neither /3000 nor haircut-scaled)
        uint256 feePaid = balBefore - vault.balanceOf(alice, address(weth));
        assertGt(feePaid, 0.1e18, "WETH trade fee must be at par");
        assertLt(feePaid, 0.11e18, "unexpectedly large WETH trade fee");

        // Drop index to 0.94 WETH so Alice is liquidatable and execute full liquidation
        ethIdx.setPrice(0.94e18);
        assertTrue(clearingHouse.isLiquidatable(alice, wMkt), "alice liquidatable on WETH market");

        uint256 keeperBefore = vault.balanceOf(liquidator, address(weth));
        vm.recordLogs();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, wMkt, 10e18, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 keeperPaid = vault.balanceOf(liquidator, address(weth)) - keeperBefore;
        // Notional = 10 * 0.94 = 9.4 WETH; 2% penalty = 0.188 WETH; 50/50 split = 0.094 WETH each at par
        assertEq(keeperPaid, 0.094e18, "keeper paid exact par WETH units");

        bytes32 liqSig =
            keccak256("LiquidationExecuted(bytes32,address,address,uint128,uint256,uint256,uint256,uint256,uint256)");
        bool found;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == liqSig) {
                (, uint256 notional, uint256 penalty, uint256 liqReward, uint256 protoFee,) =
                    abi.decode(logs[i].data, (uint128, uint256, uint256, uint256, uint256, uint256));
                assertEq(notional, 9.4e18, "event notional at par");
                assertEq(penalty, 0.188e18, "event penalty at par");
                assertEq(liqReward, 0.094e18, "event liquidatorReward at par (no haircut/USD distortion)");
                assertEq(protoFee, 0.094e18, "event protocolFee at par (no haircut/USD distortion)");
                found = true;
            }
        }
        assertTrue(found, "LiquidationExecuted event emitted");
    }

    // -------------------------------------------------------------------------
    // CL-70-S1 & CL-70-S3: vAMM funding mulDiv, getSqrtPriceX96, and Calculations edge bounds
    // -------------------------------------------------------------------------

    function test_CL70S1_CL70S3_VammFundingMulDivAndSqrtRatioEdgeBounds() public {
        // 1. High-price vAMM where priceX18 * 2^192 / 1e18 >= 2^256 AND rate * OI >= 2^256
        vm.startPrank(admin);
        MockOracle hiOracle = new MockOracle(1e38, 18);
        hiOracle.setMarketRegistry(address(marketRegistry));
        vAMM hiVamm = _deployVamm(hiOracle, 1e38, 1e14, FUNDING_K); // Y = 1e34 <= _checkReserveBounds
        vm.stopPrank();

        // CL-70-S3: getSqrtPriceX96 uses sqrtRatio without 512-bit mulDiv overflow
        uint160 sqrtPx = hiVamm.getSqrtPriceX96();
        assertGt(sqrtPx, 0, "getSqrtPriceX96 succeeds at 1e38 mark price");

        // CL-70-S1: _bookFunding uses Calculations.mulDiv when rate * OI > 2^256
        hiOracle.setPrice(2e38);
        vm.prank(address(clearingHouse));
        hiVamm.updateOpenInterest(1e45, 2e45); // rate (~2e36) * 1e45 = 2e81 > 2^256

        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.prank(address(clearingHouse));
        hiVamm.pokeFunding();

        assertEq(hiVamm.cumulativeShortPayPerUnitX18(), 2e36, "clamped short pay index");
        assertEq(hiVamm.cumulativeLongReceivePerUnitX18(), 2e36, "long receive index matches rate");
        assertEq(hiVamm.cumulativeShortSurplusPerUnitX18(), 1e36, "mulDiv shortSurplus computed without overflow");

        // 2. Calculations.mulDiv & Calculations.sqrtRatio edge bounds
        R2CalculationsHarness calc = new R2CalculationsHarness();
        assertEq(calc.mulDiv(type(uint256).max, 1e18, 1e18), type(uint256).max, "mulDiv max boundary");
        assertEq(
            calc.mulDiv(type(uint256).max, type(uint256).max - 1, type(uint256).max),
            type(uint256).max - 1,
            "mulDiv 512-bit exact"
        );
        vm.expectRevert(bytes("Calculations: div0"));
        calc.mulDiv(1, 1, 0);
        vm.expectRevert(bytes("Calculations: overflow"));
        calc.mulDiv(type(uint256).max, 2, 1);

        assertEq(calc.sqrtRatio(0, 123, 1, false), 0, "sqrtRatio zero");
        assertEq(
            calc.sqrtRatio(uint256(1) << 140, uint256(1) << 140, 1, false),
            uint256(1) << 140,
            "sqrtRatio exact shifted power-of-two floor"
        );
        assertEq(
            calc.sqrtRatio(uint256(1) << 140, uint256(1) << 140, 1, true),
            uint256(1) << 140,
            "sqrtRatio exact shifted power-of-two ceil"
        );
        assertLe(calc.sqrtRatio(1e40, 1e40, 1, false), 1e40, "sqrtRatio large floor <= exact");
        assertGe(calc.sqrtRatio(1e40, 1e40, 1, true), 1e40, "sqrtRatio large ceil >= exact");
        // R1-P2-B: [2^256 - 1, 2^256) boundary where mulDivRoundingUp would overflow but ceil(sqrt) == 2^128 fits
        uint256 maxU = type(uint256).max;
        assertEq(calc.sqrtRatio(maxU - 1, maxU - 1, maxU - 2, true), uint256(1) << 128, "sqrtRatio [2^256-1, 2^256) ceil");
        assertEq(calc.sqrtRatio(maxU - 1, maxU - 1, maxU - 2, false), (uint256(1) << 128) - 1, "sqrtRatio [2^256-1, 2^256) floor");
        assertEq(
            calc.sqrtRatio(type(uint256).max, type(uint256).max, 1, true),
            type(uint256).max,
            "sqrtRatio saturates safely at uint256.max"
        );
        vm.expectRevert(bytes("Calculations: div0"));
        calc.sqrtRatio(10, 10, 0, false);
    }

    // -------------------------------------------------------------------------
    // CL-71: Arbitrum Nova (chainid 42170) uses ArbSys(0x64).arbBlockNumber()
    // -------------------------------------------------------------------------

    function test_CL71_ArbitrumNovaArbSysBlockNumberUsed() public {
        vm.chainId(42170);
        vm.mockCall(address(0x64), abi.encodeWithSignature("arbBlockNumber()"), abi.encode(uint256(777)));

        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 800, 500, 200, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE);

        fundAndDeposit(alice, 3_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 15e18, 0, block.timestamp);

        fundAndDeposit(bob, 50_000 * USDC_UNIT);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 35e18, 0, block.timestamp);

        oracle.setPrice(1_923e18);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "alice liquidatable");

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 15e18, 0);

        // Even if L1 block.number rolls forward, same Nova L2 block (777) still blocks post-liq trades
        vm.roll(block.number + 10);
        vm.startPrank(bob);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
        vm.expectRevert(ClearingHouse.SameBlockPostLiquidationTrade.selector);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.stopPrank();

        // Advancing Nova L2 block to 778 immediately unlocks trading without rolling L1 block.number
        vm.mockCall(address(0x64), abi.encodeWithSignature("arbBlockNumber()"), abi.encode(uint256(778)));
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(bob, ETH_PERP).size, -34e18, "next Nova L2 block unlocked trading");
    }

    // -------------------------------------------------------------------------
    // DR-L011: liquidationSizeRef recorded even when penaltyCap == 0 so setting
    //          penaltyCap mid-episode enforces exact pro-rata share on remainder
    // -------------------------------------------------------------------------

    function test_DR_L011_PenaltyCapSetFromZeroMidEpisodePreservesProRataCap() public {
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 1000, 500, 250, 0, 0, 0);

        fundAndDeposit(alice, 20_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 5e18, 0, block.timestamp);

        oracle.setPrice(1_880e18);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "Alice liquidatable");

        // Call 1 while penaltyCap == 0: liquidate 90% (4.5 ETH) -> liquidationSizeRef MUST record 5 ETH
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 4.5e18, 0);

        IClearingHouse.PositionView memory posMid = clearingHouse.getPosition(alice, ETH_PERP);
        assertEq(posMid.size, 0.5e18, "0.5 ETH remaining");
        assertEq(posMid.liquidationSizeRef, 5e18, "liquidationSizeRef recorded during uncapped first call");

        // Admin sets penaltyCap = $20 mid-episode
        uint256 newCap = 20e18;
        vm.prank(admin);
        clearingHouse.setRiskParams(ETH_PERP, 1000, 500, 250, newCap, 0, 0);

        // Call 2: liquidate remaining 0.5 ETH (10% of 5 ETH) -> capped at $2.00 total ($1.00 keeper share)
        uint256 liqBefore = vault.balanceOf(liquidator, address(usdc));
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 0.5e18, 0);

        uint256 keeperPaidCall2 = vault.balanceOf(liquidator, address(usdc)) - liqBefore;
        uint256 expectedKeeperShare = (newCap / 10) / 2; // $1.00
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "position closed");
        assertEq(keeperPaidCall2, expectedKeeperShare, "Call 2 charged exact 10% pro-rata cap share");
    }

    // -------------------------------------------------------------------------
    // DR-L035 & DR-L036: resetReserves rejects depth changes whenever nonzero OI is open
    // -------------------------------------------------------------------------

    function test_DR_L035_ResetReservesRejectsDepthChangeWithBalancedNonzeroOI() public {
        fundAndDeposit(alice, 100_000 * USDC_UNIT);
        fundAndDeposit(bob, 100_000 * USDC_UNIT);

        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 100e18, 0, block.timestamp);
        vm.warp(block.timestamp + vamm.RESET_COOLDOWN());

        vm.prank(admin);
        vm.expectRevert(bytes("Net OI open"));
        vamm.resetReserves(INITIAL_ETH_PRICE, 10 * INITIAL_BASE_RESERVE);

        // Bob balances OI (longOI == shortOI == 100e18)
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 100e18, 0, block.timestamp);
        assertEq(vamm.totalLongOI(), vamm.totalShortOI(), "OI balanced");

        uint256 markBefore = vamm.getMarkPrice();
        vm.startPrank(admin);
        // Deepening reset with balanced nonzero OI reverts "OI open"
        vm.expectRevert(bytes("OI open"));
        vamm.resetReserves(markBefore, 10 * INITIAL_BASE_RESERVE);

        // Shallowing reset with balanced nonzero OI also reverts "OI open"
        vm.expectRevert(bytes("OI open"));
        vamm.resetReserves(markBefore, INITIAL_BASE_RESERVE / 2);

        // Same-depth reset still works when OI is balanced
        vamm.resetReserves(markBefore, INITIAL_BASE_RESERVE);
        vm.stopPrank();

        // Once all OI closes (totalLongOI == totalShortOI == 0), depth reset succeeds after cooldown
        vm.prank(bob);
        clearingHouse.closePosition(ETH_PERP, 100e18, 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 100e18, 0, block.timestamp);

        vm.warp(block.timestamp + vamm.RESET_COOLDOWN());
        uint256 markNow = vamm.getMarkPrice();
        vm.prank(admin);
        vamm.resetReserves(markNow, 10 * INITIAL_BASE_RESERVE);
        (uint256 newBase,) = vamm.getReserves();
        assertEq(newBase, 10 * INITIAL_BASE_RESERVE, "depth reset succeeded once OI == 0");
    }

    function test_DR_L036_ResetReservesCannotDeepenPoolWithBalancedOI() public {
        fundAndDeposit(alice, 20_000 * USDC_UNIT);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, false, 50e18, 0, block.timestamp);
        clearingHouse.addMargin(ETH_PERP, 1_000e18);
        uint256 free = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        if (free > 0) clearingHouse.withdraw(address(usdc), free);
        vm.stopPrank();

        fundAndDeposit(bob, 50_000 * USDC_UNIT);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 50e18, 0, block.timestamp);
        assertEq(vamm.totalLongOI(), vamm.totalShortOI(), "balanced OI");

        vm.warp(block.timestamp + vamm.RESET_COOLDOWN());
        oracle.setPrice(2_200e18);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "alice liquidatable");

        // Admin cannot deepen reserves toward indexNow while balanced OI is open
        vm.prank(admin);
        vm.expectRevert(bytes("OI open"));
        vamm.resetReserves(2_200e18, 10 * INITIAL_BASE_RESERVE);

        // Liquidating Alice on the unreset curve incurs 0 insurance fund bad debt
        (uint256 insBefore,,,,) = clearingHouse.shortfallStats(address(usdc));
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 50e18, 0);
        (uint256 insAfter,,,,) = clearingHouse.shortfallStats(address(usdc));
        assertEq(insAfter, insBefore, "zero bad debt on unreset curve");
    }
}
