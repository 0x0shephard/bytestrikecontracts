// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {CollateralVault} from "../../src/CollateralVault.sol";
import {MarketRegistry} from "../../src/MarketRegistry.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../../src/ClearingHouseLogic.sol";
import {ClearingHouseFunding} from "../../src/ClearingHouseFunding.sol";
import {vAMM} from "../../src/vAMM.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {IFeeRouter} from "../../src/Interfaces/IFeeRouter.sol";

/// @dev Flat sender-surcharge token (OZ5 ERC20InsufficientBalance).
contract G5FlatSurchargeToken is MockERC20 {
    uint256 public immutable surcharge;

    constructor(uint256 surcharge_, uint8 dec_) MockERC20("FlatSurcharge", "FST", dec_) {
        surcharge = surcharge_;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 bal = balanceOf(from);
            uint256 need = value + surcharge;
            if (bal < need) revert ERC20InsufficientBalance(from, bal, need);
            if (surcharge > 0) super._update(from, address(0), surcharge);
        }
        super._update(from, to, value);
    }
}

/// @dev 10% sender-surcharge token with optional allowance-first spending of (value + surcharge).
contract G5PctSurchargeToken is MockERC20 {
    bool public immutable allowanceFirst;

    constructor(bool allowanceFirst_) MockERC20("PctSurcharge", "PST", 6) {
        allowanceFirst = allowanceFirst_;
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        if (allowanceFirst) {
            uint256 fee = value / 10;
            _spendAllowance(from, _msgSender(), value + fee);
            _transfer(from, to, value);
            return true;
        }
        return super.transferFrom(from, to, value);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value / 10;
            uint256 bal = balanceOf(from);
            uint256 need = value + fee;
            if (bal < need) revert ERC20InsufficientBalance(from, bal, need);
            if (fee > 0) super._update(from, address(0), fee);
        }
        super._update(from, to, value);
    }
}

/// @dev Reentrant token attempting to re-enter InsuranceFund.donate / sync / payout during transfer.
contract G5ReentrantToken is MockERC20 {
    InsuranceFund public target;
    bool public attack;

    constructor() MockERC20("Reentrant", "REENT", 6) {}

    function arm(InsuranceFund target_, bool on) external {
        target = target_;
        attack = on;
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (attack && from != address(0) && to != address(0)) {
            attack = false;
            target.donate(1);
        }
    }
}

contract G5QuoteStub {
    address public immutable quoteToken;

    constructor(address q) {
        quoteToken = q;
    }
}

/// @notice Regression tests for Group G5 (#66, M-2, L-2, L-4, L-7, L-8 #2, L-10, I-3 #3, I-4 #4).
contract G5FeeInsuranceTest is Test {
    address internal admin = makeAddr("admin");
    address internal treasury = makeAddr("treasury");
    address internal chAddr = makeAddr("ch");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal griefer = makeAddr("griefer");

    bytes32 internal constant MKT = keccak256("G5-MKT");

    // -------------------------------------------------------------------------
    // M-2 + I-4 #4: FeeRouter budgets against actualAmount & emits actualAmount - loss
    // -------------------------------------------------------------------------
    function test_M2_and_I4_FeeRouterPreservesPriorTreasuryAndEmitsNetTreasury() public {
        G5PctSurchargeToken token = new G5PctSurchargeToken(false);
        InsuranceFund fund = new InsuranceFund(address(token), chAddr);
        FeeRouter router = new FeeRouter(address(token), address(fund), treasury, chAddr, 5_000, 10_000);
        fund.setFeeRouter(address(router), true);

        // Trade fee of 2,000 -> share = 1,000, cost = 1,100 -> 900 left for treasury
        token.mint(address(router), 2_000);
        vm.expectEmit(false, false, false, true, address(router));
        emit IFeeRouter.TradeFeeRouted(2_000, 1_000, 900);
        vm.prank(chAddr);
        router.onTradeFee(2_000);
        assertEq(token.balanceOf(address(router)), 900, "treasury reserve");
        assertEq(token.balanceOf(address(fund)), 1_000, "fund share");

        // 9 liquidation penalties of 1,000 each at 100% bps: each must stay within its 1,000 budget
        for (uint256 i = 0; i < 9; i++) {
            token.mint(address(router), 1_000);
            vm.prank(chAddr);
            router.onLiquidationPenalty(1_000);
        }
        assertGe(token.balanceOf(address(router)), 900, "M-2: prior treasury reserves drained");
        assertEq(token.balanceOf(address(fund)), 1_000 + 9 * 910, "fund got budgeted pulls");
    }

    // -------------------------------------------------------------------------
    // L-10: Allowance-first sender-surcharge token in FeeRouter.budgetedSend
    // -------------------------------------------------------------------------
    function test_L10_AllowanceFirstSurchargeTokenRoutesCleanlyAndResetsAllowance() public {
        G5PctSurchargeToken token = new G5PctSurchargeToken(true);
        InsuranceFund fund = new InsuranceFund(address(token), chAddr);
        FeeRouter router = new FeeRouter(address(token), address(fund), treasury, chAddr, 10_000, 10_000);
        fund.setFeeRouter(address(router), true);

        token.mint(address(router), 1_000);
        vm.prank(chAddr);
        router.onTradeFee(1_000);

        assertEq(token.balanceOf(address(fund)), 910, "budgeted pull succeeded despite allowance-first");
        assertEq(token.allowance(address(router), address(fund)), 0, "allowance reset to zero");
    }

    // -------------------------------------------------------------------------
    // L-4: Per-ledger remainder carry accumulates sub-unit splits without cross-leakage
    // -------------------------------------------------------------------------
    function test_L4_PerLedgerCarryAccumulatesDustFeesWithoutCrossLeakage() public {
        MockERC20 token = new MockERC20("Plain", "PLN", 6);
        InsuranceFund fund = new InsuranceFund(address(token), chAddr);
        // 20% trade split, 50% liq split
        FeeRouter router = new FeeRouter(address(token), address(fund), treasury, chAddr, 2_000, 5_000);
        fund.setFeeRouter(address(router), true);

        for (uint256 i = 0; i < 100; i++) {
            token.mint(address(router), 1);
            vm.prank(chAddr);
            router.onTradeFee(1);
        }
        assertEq(token.balanceOf(address(fund)), 20, "100 x 1-unit trade fees @ 20% -> 20 to fund");

        for (uint256 i = 0; i < 100; i++) {
            token.mint(address(router), 1);
            vm.prank(chAddr);
            router.onLiquidationPenalty(1);
        }
        assertEq(token.balanceOf(address(fund)), 70, "100 x 1-unit liq fees @ 50% -> +50 to fund");
    }

    // -------------------------------------------------------------------------
    // L-8 #2: FeeRouter mulDiv overflow + BudgetedTransfer._next target+up overflow
    // -------------------------------------------------------------------------
    function test_L8_FeeRouterLargeAmountNoOverflow() public {
        MockERC20 token = new MockERC20("Huge", "HUG", 77);
        InsuranceFund fund = new InsuranceFund(address(token), chAddr);
        FeeRouter router = new FeeRouter(address(token), address(fund), treasury, chAddr, 5_000, 5_000);
        fund.setFeeRouter(address(router), true);

        uint256 huge = type(uint256).max / 10;
        token.mint(address(router), huge);
        vm.prank(chAddr);
        router.onTradeFee(huge);
        assertEq(token.balanceOf(address(fund)), huge / 2, "50% routed without mul overflow");
    }

    function test_L8_BudgetedTransferNextNoTargetPlusUpOverflow() public {
        uint256 budget = (uint256(1) << 255) + 10;
        uint256 extra = 90;
        uint256 surcharge = 5;
        address depositor = makeAddr("depositor");
        address feeRouterAddr = makeAddr("feeRouter");
        address recipient = makeAddr("recipient");

        G5FlatSurchargeToken vaultToken = new G5FlatSurchargeToken(surcharge, 77);
        CollateralVault vault = new CollateralVault();
        vm.mockCall(chAddr, abi.encodeWithSignature("vault()"), abi.encode(address(vault)));
        vault.setClearinghouse(chAddr);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(vaultToken),
                baseUnit: 10 ** 77,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "FST"
            })
        );
        vaultToken.mint(depositor, budget + extra + surcharge);
        vm.prank(depositor);
        vaultToken.approve(address(vault), budget + extra);
        vm.prank(chAddr);
        vault.deposit(address(vaultToken), budget + extra, depositor);
        vm.prank(chAddr);
        vault.seize(depositor, feeRouterAddr, address(vaultToken), budget);

        vm.prank(chAddr);
        (uint256 recv, uint256 debited) = vault.withdrawWithin(feeRouterAddr, address(vaultToken), budget, feeRouterAddr);
        assertEq(recv, budget - surcharge, "vault withdrawWithin succeeded without overflow");
        assertEq(debited, budget);

        G5FlatSurchargeToken fundToken = new G5FlatSurchargeToken(surcharge, 77);
        InsuranceFund fund = new InsuranceFund(address(fundToken), chAddr);
        fundToken.mint(depositor, budget + surcharge);
        vm.startPrank(depositor);
        fundToken.approve(address(fund), budget);
        fund.donate(budget);
        vm.stopPrank();
        fundToken.mint(address(fund), extra);

        vm.prank(chAddr);
        uint256 paid = fund.payout(recipient, budget);
        assertEq(paid, budget - surcharge, "fund payout succeeded without overflow");
    }

    // -------------------------------------------------------------------------
    // L-2: InsuranceFund ReentrancyGuardTransient blocks reentrant transfer hooks
    // -------------------------------------------------------------------------
    function test_L2_InsuranceFundBlocksReentrantTokenCallback() public {
        G5ReentrantToken token = new G5ReentrantToken();
        InsuranceFund fund = new InsuranceFund(address(token), chAddr);
        token.mint(alice, 1_000);
        vm.prank(alice);
        token.approve(address(fund), type(uint256).max);
        token.arm(fund, true);

        vm.prank(alice);
        vm.expectRevert(); // ReentrancyGuardReentrantCall
        fund.donate(100);
    }

    // -------------------------------------------------------------------------
    // L-7: InsuranceFund modular unchecked accumulators wrap cleanly
    // -------------------------------------------------------------------------
    function test_L7_InsuranceFundAccumulatorsWrapCleanly() public {
        MockERC20 token = new MockERC20("Plain", "PLN", 6);
        InsuranceFund fund = new InsuranceFund(address(token), chAddr);

        // Locate _totalReceived / _totalPaid slots via real donate + payout delta or direct known state
        token.mint(alice, 100);
        vm.startPrank(alice);
        token.approve(address(fund), 100);
        fund.donate(100);
        vm.stopPrank();
        vm.prank(chAddr);
        fund.payout(bob, 40);

        // Find _totalReceived (100) and _totalPaid (40) storage slots dynamically
        bytes32 recvSlot;
        bytes32 paidSlot;
        for (uint256 s = 0; s < 30; s++) {
            uint256 val = uint256(vm.load(address(fund), bytes32(s)));
            if (val == 100) recvSlot = bytes32(s);
            if (val == 40) paidSlot = bytes32(s);
        }
        assertTrue(recvSlot != bytes32(0) && paidSlot != bytes32(0), "located slots");

        // Set _totalReceived = max - 10, _totalPaid = max - 70 (modular tracked == 60 == token balance)
        vm.store(address(fund), recvSlot, bytes32(type(uint256).max - 10));
        vm.store(address(fund), paidSlot, bytes32(type(uint256).max - 70));

        // Donate 50 -> wraps _totalReceived past uint256.max
        token.mint(alice, 50);
        vm.startPrank(alice);
        token.approve(address(fund), 50);
        fund.donate(50);
        vm.stopPrank();

        uint256 tracked;
        unchecked {
            tracked = fund.totalReceived() - fund.totalPaid();
        }
        assertEq(tracked, 110, "modular tracked preserved across wrap");

        // Payout 90 -> wraps _totalPaid past uint256.max
        vm.prank(chAddr);
        uint256 paid = fund.payout(bob, 90);
        assertEq(paid, 90);
        unchecked {
            tracked = fund.totalReceived() - fund.totalPaid();
        }
        assertEq(tracked, 20, "modular tracked preserved after payout wrap");
    }

    // -------------------------------------------------------------------------
    // I-3 #3: Symmetric quoteToken checks on FeeRouter & InsuranceFund
    // -------------------------------------------------------------------------
    function test_I3_QuoteTokenMismatchRejected() public {
        MockERC20 usdc = new MockERC20("USDC", "USDC", 6);
        MockERC20 usdt = new MockERC20("USDT", "USDT", 6);
        InsuranceFund usdcFund = new InsuranceFund(address(usdc), chAddr);
        InsuranceFund usdtFund = new InsuranceFund(address(usdt), chAddr);

        vm.expectRevert(bytes("FR: fund quote mismatch"));
        new FeeRouter(address(usdc), address(usdtFund), treasury, chAddr, 5_000, 5_000);

        FeeRouter usdcRouter = new FeeRouter(address(usdc), address(usdcFund), treasury, chAddr, 5_000, 5_000);
        FeeRouter usdtRouter = new FeeRouter(address(usdt), address(usdtFund), treasury, chAddr, 5_000, 5_000);

        vm.expectRevert(bytes("FR: fund quote mismatch"));
        usdcRouter.setInsuranceFund(address(usdtFund));

        vm.expectRevert(bytes("IF: router quote mismatch"));
        usdcFund.setFeeRouter(address(usdtRouter), true);

        // EOA rejected on allowed=true
        vm.expectRevert();
        usdcFund.setFeeRouter(makeAddr("eoa"), true);

        // Compatible router accepted and removable
        usdcFund.setFeeRouter(address(usdcRouter), true);
        assertTrue(usdcFund.isRouter(address(usdcRouter)));
        usdcFund.setFeeRouter(address(usdcRouter), false);
        assertFalse(usdcFund.isRouter(address(usdcRouter)));
    }

    // -------------------------------------------------------------------------
    // #66 (BCB-L04): Flat-surcharge dust sweep blocked for non-owner, allowed for owner,
    //                AND plain ERC-20 post-socialization sweep stays permissionless!
    // -------------------------------------------------------------------------
    function test_Issue66_FlatSurchargeDustSweepBlockedForGrieferAndAllowedForOwner() public {
        uint256 surcharge = 2;
        vm.startPrank(admin);
        G5FlatSurchargeToken token = new G5FlatSurchargeToken(surcharge, 6);
        MockERC20 baseAsset = new MockERC20("Base", "BASE", 18);
        MockOracle oracle = new MockOracle(100e18, 18);
        oracle.setSymbolPrice("FST", 1e18);

        CollateralVault vault = new CollateralVault();
        vault.setOracle(address(oracle));
        MarketRegistry registry = new MarketRegistry();
        oracle.setMarketRegistry(address(registry));

        ClearingHouse impl = new ClearingHouse(address(new ClearingHouseLogic()), address(new ClearingHouseFunding()));
        ClearingHouse ch = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(impl),
                    abi.encodeWithSelector(ClearingHouse.initialize.selector, address(vault), address(registry), admin)
                )
            )
        );
        InsuranceFund fund = new InsuranceFund(address(token), address(ch));
        FeeRouter router = new FeeRouter(address(token), address(fund), treasury, address(ch), 5_000, 5_000);
        fund.setFeeRouter(address(router), true);
        vault.setClearinghouse(address(ch));
        registry.setClearingHouse(address(ch));

        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(token),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 200,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "FST"
            })
        );
        vAMM vamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeWithSelector(
                        vAMM.initialize.selector,
                        address(ch),
                        address(oracle),
                        100e18,
                        1_000_000e18,
                        uint128(1e24),
                        uint16(0),
                        100,
                        1e18
                    )
                )
            )
        );
        vamm.setRegistry(address(registry));
        registry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: MKT,
                vamm: address(vamm),
                oracle: address(oracle),
                baseAsset: address(baseAsset),
                quoteToken: address(token),
                baseUnit: 1e18,
                feeBps: 10,
                feeRouter: address(router),
                insuranceFund: address(fund)
            })
        );
        ch.setRiskParams(MKT, 1000, 500, 200, 0, 0, 0);
        ch.setHoldingFeeRate(MKT, 1000);
        vm.stopPrank();

        // Deposit for alice & bob
        for (uint256 i = 0; i < 2; i++) {
            address u = i == 0 ? alice : bob;
            token.mint(u, 500_000e6 + surcharge);
            vm.startPrank(u);
            token.approve(address(vault), 500_000e6);
            ch.deposit(address(token), 500_000e6);
            vm.stopPrank();
        }

        uint256 t = vm.getBlockTimestamp();
        vm.prank(bob);
        ch.openPosition(MKT, false, 0.005e18, 0, t);
        vm.prank(alice);
        ch.openPosition(MKT, true, 1e18, 0, t);
        oracle.setPrice(99.1e18);

        vm.warp(t + 10);
        ch.settleFunding(MKT, alice);
        assertGt(ch.fundingSurplus(MKT), surcharge, "surplus accrued");
        assertGt(ch.pendingTradeFees(address(router), address(token)), surcharge, "pending trade fee accrued");

        // Griefer cannot burn surcharge revenue via sweepFundingSurplus or sweepFees
        vm.prank(griefer);
        vm.expectRevert(ClearingHouse.SweepBurnsRevenue.selector);
        ch.sweepFundingSurplus(MKT);

        vm.prank(griefer);
        vm.expectRevert(ClearingHouse.SweepBurnsRevenue.selector);
        ch.sweepFees(address(router), address(token));

        // Owner CAN sweep cleanly
        vm.prank(admin);
        ch.sweepFundingSurplus(MKT);
        assertEq(ch.fundingSurplus(MKT), 0, "owner swept surplus");

        vm.prank(admin);
        ch.sweepFees(address(router), address(token));
        assertEq(ch.pendingTradeFees(address(router), address(token)), 0, "owner swept fees");
    }

    function test_Issue66_PlainERC20PostSocializationSweepStaysPermissionless() public {
        vm.startPrank(admin);
        MockERC20 token = new MockERC20("PlainUSDC", "USDC", 6);
        MockERC20 baseAsset = new MockERC20("Base", "BASE", 18);
        MockOracle oracle = new MockOracle(100e18, 18);
        oracle.setSymbolPrice("USDC", 1e18);

        CollateralVault vault = new CollateralVault();
        vault.setOracle(address(oracle));
        MarketRegistry registry = new MarketRegistry();
        oracle.setMarketRegistry(address(registry));

        ClearingHouse impl = new ClearingHouse(address(new ClearingHouseLogic()), address(new ClearingHouseFunding()));
        ClearingHouse ch = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(impl),
                    abi.encodeWithSelector(ClearingHouse.initialize.selector, address(vault), address(registry), admin)
                )
            )
        );
        InsuranceFund fund = new InsuranceFund(address(token), address(ch));
        FeeRouter router = new FeeRouter(address(token), address(fund), treasury, address(ch), 5_000, 5_000);
        fund.setFeeRouter(address(router), true);
        vault.setClearinghouse(address(ch));
        registry.setClearingHouse(address(ch));

        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(token),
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
        vAMM vamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeWithSelector(
                        vAMM.initialize.selector,
                        address(ch),
                        address(oracle),
                        100e18,
                        1_000_000e18,
                        uint128(1e24),
                        uint16(0),
                        100,
                        1e18
                    )
                )
            )
        );
        vamm.setRegistry(address(registry));
        registry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: MKT,
                vamm: address(vamm),
                oracle: address(oracle),
                baseAsset: address(baseAsset),
                quoteToken: address(token),
                baseUnit: 1e18,
                feeBps: 10,
                feeRouter: address(router),
                insuranceFund: address(fund)
            })
        );
        ch.setRiskParams(MKT, 1000, 500, 200, 0, 0, 0);
        ch.setHoldingFeeRate(MKT, 1000);
        vm.stopPrank();

        token.mint(alice, 1_000e6);
        vm.startPrank(alice);
        token.approve(address(vault), 1_000e6);
        ch.deposit(address(token), 1_000e6);
        ch.openPosition(MKT, true, 1e18, 0, vm.getBlockTimestamp());
        vm.stopPrank();

        // Book pending holding fee, then socialize a tiny loss so lossIndex < RAY (sub-RAY share rounding)
        vm.warp(vm.getBlockTimestamp() + 3600);
        ch.settleFunding(MKT, alice);
        assertGt(ch.pendingTradeFees(address(router), address(token)), 0);

        vm.prank(address(ch));
        vault.socializeLoss(address(token), 333);
        assertLt(vault.lossIndex(address(token)), 1e27, "index strictly below RAY");

        // Permissionless sweepFees MUST still succeed on plain ERC-20 despite sub-RAY share rounding!
        vm.prank(griefer);
        ch.sweepFees(address(router), address(token));
        assertEq(ch.pendingTradeFees(address(router), address(token)), 0, "plain ERC20 sweep succeeded permissionlessly");
    }
}
