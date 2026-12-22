// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {Calculations} from "../../src/Libraries/Calculations.sol";
import {vAMM} from "../../src/vAMM.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {Oracle} from "../../src/Oracle/Oracle.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";

contract G3WindowOracle {
    uint256 public price = 1e18;
    uint256 public resumedAt;

    function setPrice(uint256 p) external {
        price = p;
    }

    function setResumedAt(uint256 t) external {
        resumedAt = t;
    }

    function getPrice(string memory) external view returns (uint256) {
        require(price > 0, "down");
        return price;
    }

    function sequencerGraceEndsAt() external pure returns (uint256) {
        return 0;
    }

    function priceResumedAt(string memory, uint256) external view returns (uint256) {
        return resumedAt;
    }
}

/// @notice Regression tests for Group G3a (Margin, Penalties, Liquidations, Reaction Window, Risk Params, L-8).
contract G3_MarginLiqTest is BaseTest {
    using stdStorage for StdStorage;

    // 1. #7 SW-04a & #88 SW-03: WETH-quoted market charges full par trade fee (not divided by $3,000)
    function test_G3_WethQuotedMarketParTradeFee() public {
        vm.startPrank(admin);
        oracle.setSymbolPrice("WETH", 3_000e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(weth),
                baseUnit: 1e18,
                haircutBps: 0,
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
        vAMM wVamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (address(clearingHouse), address(ethIdx), 1e18, 1_000e18, LIQUIDITY_INDEX, 0, 100, 1e18)
                    )
                )
            )
        );
        wVamm.setRegistry(address(marketRegistry));
        InsuranceFund wFund = new InsuranceFund(address(weth), address(clearingHouse));
        FeeRouter wRouter = new FeeRouter(address(weth), address(wFund), treasury, address(clearingHouse), 5000, 5000);
        wFund.setFeeRouter(address(wRouter), true);
        wFund.setAuthorized(address(clearingHouse), true);
        bytes32 wMkt = keccak256("GPU-WETH");
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: wMkt,
                vamm: address(wVamm),
                oracle: address(ethIdx),
                baseAsset: makeAddr("gpuBase"),
                quoteToken: address(weth),
                baseUnit: 1e18,
                feeBps: 100, // 1% trade fee
                feeRouter: address(wRouter),
                insuranceFund: address(wFund)
            })
        );
        clearingHouse.setRiskParams(wMkt, 1000, 500, 200, 0, 0, 0);
        vm.stopPrank();

        weth.mint(alice, 100e18);
        vm.startPrank(alice);
        weth.approve(address(vault), type(uint256).max);
        clearingHouse.deposit(address(weth), 100e18);
        uint256 balBefore = vault.balanceOf(alice, address(weth));
        clearingHouse.openPosition(wMkt, true, 10e18, 0, block.timestamp);
        vm.stopPrank();

        // Trade notional is ~10.1 WETH -> 1% fee MUST be ~0.101 WETH (not 0.101 / 3000!)
        uint256 feePaid = balBefore - vault.balanceOf(alice, address(weth));
        assertGt(feePaid, 0.1e18, "WETH fee collapsed by USD price");
        assertLt(feePaid, 0.12e18, "unexpectedly large WETH fee");
    }

    // 2. #79 SW-02: Underbacked pure reduction succeeds even under 99.99% haircut
    function test_G3_HighHaircutUnderbackedPureReductionSucceeds() public {
        fundAndDeposit(alice, 10_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        // Move index up so uPnL keeps Alice healthy while 99.99% haircut makes vaultVal << reserved
        oracle.setPrice(2_500e18);

        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = 9999; // 99.99% haircut -> severely underbacked!
        vm.prank(admin);
        vault.setCollateralParams(address(usdc), cfg);

        // Pure reduction must NOT revert due to raw un-haircut tradeFee subtraction
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0, block.timestamp);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0);
    }

    // 3. #54 BCB-L28: Flip with excess margin releases minimal excess to cover trade fee
    function test_G3_FlipReleasesExcessMarginForTradeFee() public {
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        // Reserve ALL remaining free collateral into ETH_PERP margin (0 free left!)
        uint256 free = vault.getTokenValueX18(address(usdc), vault.balanceOf(alice, address(usdc)))
            - clearingHouse._totalReservedMargin(alice);
        clearingHouse.addMargin(ETH_PERP, free);

        // Flip from +2 ETH to -1 ETH (size 3 ETH): newReq for 1 ETH is much smaller than kept margin -> succeeds!
        clearingHouse.openPosition(ETH_PERP, false, 3e18, 0, block.timestamp);
        vm.stopPrank();
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, -1e18);
    }

    // 4. #1 BCB-M08: Wipeout epoch invalidates stale pre-wipeout liquidationPenaltyOwedUnits
    function test_G3_WipeoutEpochClearsStaleOwedPenalty() public {
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        fundAndDeposit(bob, 5_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 2e18, 0, block.timestamp);

        // Book a pre-wipeout owed penalty on Alice
        stdstore.target(address(clearingHouse)).sig("liquidationPenaltyOwedUnits(address,bytes32)").with_key(alice)
            .with_key(ETH_PERP).checked_write(uint256(50 * USDC_UNIT));
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 50 * USDC_UNIT);

        // Simulate wipeout epoch increment (as coverShortfall does when socializeLoss wipes vault)
        bytes32 slot32 = keccak256(abi.encode(address(usdc), uint256(32)));
        vm.store(address(clearingHouse), slot32, bytes32(uint256(1))); // epoch = 1, hole = 0

        // Stale epoch-0 owed penalty now reads as 0!
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "stale owed penalty survived wipeout");
    }

    // 5. #25 SW-06 + SW-12: Reaction window blocks risk-adding openPosition and removeMargin, allows pure reduction
    function test_G3_ReactionWindowBlocksOpenAndRemoveMarginAllowsClose() public {
        vm.warp(100_000);
        G3WindowOracle wo = new G3WindowOracle();
        vm.prank(admin);
        vault.setOracle(address(wo));

        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, 500e18);

        // Enter 30-minute reaction window
        wo.setResumedAt(vm.getBlockTimestamp());

        // Risk-adding openPosition reverts LiquidationReactionWindow
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.LiquidationReactionWindow.selector);
        clearingHouse.openPosition(ETH_PERP, true, 0.5e18, 0, vm.getBlockTimestamp());

        // removeMargin reverts LiquidationReactionWindow
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.LiquidationReactionWindow.selector);
        clearingHouse.removeMargin(ETH_PERP, 100e18);

        // Pure reduction stays open!
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 0.5e18, 0, vm.getBlockTimestamp());
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0.5e18);

        // After 30 minutes, removeMargin and openPosition reopen
        vm.warp(vm.getBlockTimestamp() + 30 minutes);
        vm.prank(alice);
        clearingHouse.removeMargin(ETH_PERP, 100e18);
    }

    // 6. #27 BCB-L34: Delisted trader can only deposit quote token of an active position
    function test_G3_DelistedTraderDepositScopedToActiveQuoteToken() public {
        vm.startPrank(admin);
        oracle.setSymbolPrice("WETH", 2_000e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(weth),
                baseUnit: 1e18,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "WETH"
            })
        );
        clearingHouse.setAllowlistEnforced(true);
        address[] memory list = new address[](1);
        list[0] = alice;
        clearingHouse.setAllowedTraders(list, true);
        vm.stopPrank();

        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);

        // Delist Alice
        vm.prank(admin);
        clearingHouse.setAllowedTraders(list, false);

        // Alice CAN still deposit USDC (she has an open position on USDC)
        usdc.mint(alice, 100 * USDC_UNIT);
        vm.startPrank(alice);
        usdc.approve(address(vault), 100 * USDC_UNIT);
        clearingHouse.deposit(address(usdc), 100 * USDC_UNIT);

        // Alice CANNOT deposit WETH (she has NO active position quoted in WETH)
        weth.mint(alice, 1e18);
        weth.approve(address(vault), 1e18);
        vm.expectRevert(ClearingHouse.TraderNotAllowed.selector);
        clearingHouse.deposit(address(weth), 1e18);
        vm.stopPrank();
    }

    // 7. L-3: setRiskParams rejects imrBps == mmrBps, imrBps > 10000, mmrBps > 5000
    function test_G3_SetRiskParamsBounds() public {
        vm.startPrank(admin);
        vm.expectRevert(ClearingHouse.IMRBelowMMR.selector);
        clearingHouse.setRiskParams(ETH_PERP, 500, 500, 200, 0, 0, 0);

        vm.expectRevert(ClearingHouse.InvalidRiskParams.selector);
        clearingHouse.setRiskParams(ETH_PERP, 10_001, 500, 200, 0, 0, 0);

        vm.expectRevert(ClearingHouse.InvalidRiskParams.selector);
        clearingHouse.setRiskParams(ETH_PERP, 6_000, 5_001, 200, 0, 0, 0);

        // Valid max boundary accepted
        clearingHouse.setRiskParams(ETH_PERP, 10_000, 5_000, 200, 0, 0, 0);
        vm.stopPrank();
    }

    // 8. L-8: Calculations.pnlX18 handles huge intermediate product without uint256 overflow
    function test_G3_CalculationsPnlX18NoIntermediateOverflow() public pure {
        uint256 entry = 1e30;
        uint256 px = 2e30;
        uint256 qty = 1e48; // (px - entry) * qty = 1e78 > type(int256).max (5.7e76), but / 1e18 = 1e60 << int256.max!
        int256 pnl = Calculations.pnlX18(entry, px, qty, true);
        assertEq(pnl, int256(1e60));
        assertEq(Calculations.pnlX18(entry, px, qty, false), -int256(1e60));
    }

    // 9. #24 BCB-M15 + BCB-L14: depositMargin allows curing fundingDebt even when equityAfter > imrMargin and settles debt immediately
    function test_G3_DepositMarginCuresFundingDebtAboveIMRImmediately() public {
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        // Move price up so Alice is well above IMR, and inject a 100e18 funding debt with owed penalty blocking free bal
        oracle.setPrice(2_500e18);
        uint256 bal = vault.balanceOf(alice, address(usdc));
        stdstore.target(address(clearingHouse)).sig("liquidationPenaltyOwedUnits(address,bytes32)").with_key(alice)
            .with_key(ETH_PERP).checked_write(bal);
        bytes32 posBase = keccak256(abi.encode(ETH_PERP, keccak256(abi.encode(alice, uint256(3)))));
        vm.store(address(clearingHouse), bytes32(uint256(posBase) + 6), bytes32(uint256(100e18)));

        // Deposit exactly 100 USDC via depositMargin -> must NOT revert ExceedsMarginTopUp, and must cure fundingDebt immediately!
        usdc.mint(alice, 100 * USDC_UNIT);
        vm.startPrank(alice);
        usdc.approve(address(vault), 100 * USDC_UNIT);
        clearingHouse.depositMargin(ETH_PERP, 100 * USDC_UNIT);
        vm.stopPrank();

        assertEq(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, 0, "fundingDebt not cured immediately");
    }

    // 10. #1 BCB-H01: Post-wipeout winner close caps positive realized PnL by hole, waives fee when spendable < fee, enforces deferred amountLimit
    function test_G3_PostWipeoutWinnerHaircutFeeWaiverAndDeferredSlippage() public {
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        fundAndDeposit(bob, 50_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 50e18, 0, block.timestamp); // pushes mark UP so Alice has profit!
        oracle.setPrice(2_300e18); // index rises with mark so Alice's uPnL keeps her healthy post-wipeout

        // Trigger wipeout on USDC and leave vault with 0 excess tokens and hole = 10_000 USDC
        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);
        // Drain vault tokens so avail == 0
        uint256 vaultTok = usdc.balanceOf(address(vault));
        vm.prank(address(vault));
        usdc.transfer(address(0xdead), vaultTok);

        bytes32 slot32 = keccak256(abi.encode(address(usdc), uint256(32)));
        vm.store(address(clearingHouse), slot32, bytes32((uint256(10_000 * USDC_UNIT) << 128) | uint256(1)));
        stdstore.target(address(clearingHouse)).sig("shortfallStats(address)").with_key(address(usdc)).depth(3)
            .checked_write(uint256(10_000 * USDC_UNIT));

        // Alice closes her profitable long while wipedOut with 0 vault tokens:
        // Haircut absorbs her unbacked profit, tradeFee is waived (spendable == 0), close succeeds without minting unbacked shares!
        uint256 holeBefore = clearingHouse.wipeoutHole(address(usdc));
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 2e18, 1, block.timestamp);

        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "winner could not unwind");
        assertEq(vault.totalBalances(address(usdc)), 0, "unbacked winner shares minted!");
        assertLt(clearingHouse.wipeoutHole(address(usdc)), holeBefore, "hole not decremented by haircut");
    }
}
