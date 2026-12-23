// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {Test} from "forge-std/Test.sol";
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";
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
import {BudgetedTransfer} from "../src/Libraries/BudgetedTransfer.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @dev Burns from the sender an extra amount equal to the amount sent
contract Round32FullSurchargeToken is MockERC20 {
    constructor() MockERC20("Full", "FUL", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (from != address(0) && to != address(0)) super._update(from, address(0), value);
    }
}

/// @dev Burns a flat 2 units from the sender on every transfer
contract Round32FlatSurchargeToken is MockERC20 {
    constructor() MockERC20("Flat", "USDC", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (from != address(0) && to != address(0)) super._update(from, address(0), 2);
    }
}

/// @dev Refuses every transfer to a blocked recipient, like a token with a deny list
contract Round32BlockingToken is MockERC20 {
    address public blocked;

    constructor() MockERC20("Block", "BLK", 6) {}

    function setBlocked(address who) external {
        blocked = who;
    }

    function _update(address from, address to, uint256 value) internal override {
        require(to != blocked || to == address(0), "blocked");
        super._update(from, to, value);
    }
}

/// @notice Finding 66, round 32: CollateralVault.withdrawWithin on its own, the test playing the
///         ClearingHouse. A sender surcharge never makes a budgeted withdrawal revert: an odd budget
///         under a surcharge as large as the amount sends half, and a budget the first part cannot fit
///         sends nothing and keeps the amount booked.
contract AuditFixesPart2Round32_66VaultTest is Test {
    CollateralVault internal vault;
    address internal alice = makeAddr("alice");
    address internal router = makeAddr("router");
    address internal other = makeAddr("other");

    function setUp() public {
        vault = new CollateralVault();
        // the test plays the ClearingHouse, which must name the vault (CollateralVault.setClearinghouse)
        vm.mockCall(address(this), abi.encodeWithSignature("vault()"), abi.encode(address(vault)));
        vault.setClearinghouse(address(this));
    }

    function _register(MockERC20 token) internal {
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(token),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "X"
            })
        );
        token.mint(alice, 40_000_000);
        vm.prank(alice);
        token.approve(address(vault), type(uint256).max);
        vault.deposit(address(token), 10_000_000, alice);
    }

    function _backed(MockERC20 token, address booked) internal view {
        assertGe(
            token.balanceOf(address(vault)),
            vault.balanceOf(alice, address(token)) + vault.balanceOf(booked, address(token)),
            "claims underbacked"
        );
    }

    function test_OddBudgetWithFullSurchargeSendsHalf() public {
        Round32FullSurchargeToken token = new Round32FullSurchargeToken();
        _register(token);
        vault.seize(alice, router, address(token), 1_000_001);
        (uint256 received, uint256 debited) = vault.withdrawWithin(router, address(token), 1_000_001, router);
        assertEq(received, 500_000, "half the budget, rounded down, goes out");
        assertEq(debited, 1_000_000, "the debit stays within the budget");
        assertEq(vault.balanceOf(router, address(token)), 1, "the unit left stays booked");
        _backed(token, router);

        // the remaining unit cannot go out (a half of 0); nothing is sent and nothing reverts
        (received, debited) = vault.withdrawWithin(router, address(token), 1, router);
        assertEq(received, 0);
        assertEq(debited, 0);
        assertEq(vault.balanceOf(router, address(token)), 1);
    }

    function test_EvenBudgetWithFullSurchargeStillSendsHalf() public {
        Round32FullSurchargeToken token = new Round32FullSurchargeToken();
        _register(token);
        vault.seize(alice, router, address(token), 1_000_000);
        (uint256 received, uint256 debited) = vault.withdrawWithin(router, address(token), 1_000_000, router);
        assertEq(received, 500_000);
        assertEq(debited, 1_000_000);
        _backed(token, router);
    }

    function test_FlatSurchargeOnADustLedgerSendsWhatFitsOrNothing() public {
        Round32FlatSurchargeToken token = new Round32FlatSurchargeToken();
        _register(token);
        vault.seize(alice, router, address(token), 3);
        // the whole 3 would cost 5; 1 goes out and costs 3
        (uint256 received, uint256 debited) = vault.withdrawWithin(router, address(token), 3, router);
        assertEq(received, 1);
        assertEq(debited, 3);
        assertEq(vault.balanceOf(router, address(token)), 0);

        // a budget of 2: the first part (1) would cost 3, so nothing is sent
        vault.seize(alice, router, address(token), 2);
        (received, debited) = vault.withdrawWithin(router, address(token), 2, router);
        assertEq(received, 0);
        assertEq(debited, 0);
        assertEq(vault.balanceOf(router, address(token)), 2, "the amount stays booked");
        _backed(token, router);

        // a larger ledger goes out as one part, the budget less the surcharge the whole cost
        vault.seize(alice, other, address(token), 1_000);
        (received, debited) = vault.withdrawWithin(other, address(token), 1_000, other);
        assertEq(received, 998);
        assertEq(debited, 1_000);
    }

    function test_SurplusWithoutAccountKeepsWhatDidNotFit() public {
        Round32FlatSurchargeToken token = new Round32FlatSurchargeToken();
        _register(token);
        uint256 before = token.balanceOf(address(vault));
        (uint256 received, uint256 debited) = vault.withdrawWithin(address(0), address(token), 2, router);
        assertEq(received, 0);
        assertEq(debited, 0);
        assertEq(token.balanceOf(address(vault)), before);
    }

    function test_FailureUnrelatedToTheBudgetStillReverts() public {
        Round32BlockingToken token = new Round32BlockingToken();
        _register(token);
        vault.seize(alice, router, address(token), 1_000);
        token.setBlocked(router);
        vm.expectRevert(bytes("blocked"));
        vault.withdrawWithin(router, address(token), 1_000, router);
    }

    function test_BudgetedSendIsSelfOnly() public {
        Round32FlatSurchargeToken token = new Round32FlatSurchargeToken();
        _register(token);
        vm.expectRevert(BudgetedTransfer.NotSelf.selector);
        vault.budgetedSend(address(token), address(this), 1, 10);
    }

    /// @dev Any booked amount and any surcharge up to the amount sent: never reverts, never debits
    ///      more than the budget, and the vault keeps covering every claim.
    function testFuzz_NeverRevertsAndStaysWithinBudget(uint256 budget, bool full) public {
        budget = bound(budget, 1, 5_000_000);
        MockERC20 token = full ? MockERC20(new Round32FullSurchargeToken()) : MockERC20(new Round32FlatSurchargeToken());
        _register(token);
        vault.seize(alice, router, address(token), budget);
        (uint256 received, uint256 debited) = vault.withdrawWithin(router, address(token), budget, router);
        assertLe(debited, budget);
        assertLe(received, debited);
        assertEq(vault.balanceOf(router, address(token)), budget - debited);
        _backed(token, router);
        if (full && budget > 1) assertEq(received, budget / 2);
    }
}

/// @notice Finding 66, round 32: InsuranceFund.payout and FeeRouter under a sender surcharge.
contract AuditFixesPart2Round32_66FundRouterTest is Test {
    address internal ch = makeAddr("ch");
    address internal to = makeAddr("to");

    function test_PayoutOfAnOddDrawUnderFullSurchargeDoesNotRevert() public {
        Round32FullSurchargeToken token = new Round32FullSurchargeToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 10_000_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(1_000_001);
        // the fund holds more than it tracks
        token.mint(address(fund), 5_000_000);
        vm.prank(ch);
        uint256 paid = fund.payout(to, 1_000_001);
        assertEq(paid, 500_000);
        assertEq(token.balanceOf(to), 500_000);
        assertEq(fund.totalPaid(), 1_000_000, "loss booked");
    }

    function test_PayoutOfADustReserveUnderFlatSurchargePaysWhatFits() public {
        Round32FlatSurchargeToken token = new Round32FlatSurchargeToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 10_000_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(2);
        token.mint(address(fund), 5_000_000);
        vm.prank(ch);
        uint256 paid = fund.payout(to, 2);
        assertEq(paid, 0, "nothing fits: the payout pays nothing instead of reverting");
        assertEq(fund.totalPaid(), 0);
    }

    function test_PayoutWhenTheFundHoldsOnlyWhatItTracks() public {
        Round32FlatSurchargeToken token = new Round32FlatSurchargeToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 10_000_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(3);
        // whole 3 needs 5 tokens and the fund holds 3: the transfer itself fails, which counts as
        // not fitting; 1 then goes out for a loss of 3
        vm.prank(ch);
        uint256 paid = fund.payout(to, 3);
        assertEq(paid, 1);
        assertEq(fund.totalPaid(), 3);
        assertEq(token.balanceOf(address(fund)), 0);
    }

    function test_RouterAcceptsAZeroPushAndRoutesAnOddFullShare() public {
        Round32FullSurchargeToken token = new Round32FullSurchargeToken();
        address treasury = makeAddr("treasury");
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        FeeRouter router = new FeeRouter(address(token), address(fund), treasury, ch, 10_000, 10_000);
        fund.setFeeRouter(address(router), true);

        // a push that sent nothing routes nothing
        vm.startPrank(ch);
        router.onTradeFee(0);
        router.onLiquidationPenalty(0);
        vm.stopPrank();

        // an odd fee whose whole share goes to the fund: half (rounded down) is pulled
        token.mint(address(router), 1_000_001);
        vm.prank(ch);
        router.onTradeFee(1_000_001);
        assertEq(fund.totalReceived(), 500_000);
        assertEq(token.balanceOf(address(router)), 1);
    }
}

/// @notice Finding 66, round 32: with a flat sender surcharge, a dust liquidation-penalty ledger no
///         longer makes ClearingHouse.sweepFees revert, so the trade-fee ledger beside it is swept.
contract AuditFixesPart2Round32_66SweepTest is BaseTest {
    using stdStorage for StdStorage;

    uint256 internal constant U = 1e6;

    function setUp() public override {
        admin = makeAddr("admin");
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        liquidator = makeAddr("liquidator");
        vm.startPrank(admin);
        usdc = new Round32FlatSurchargeToken();
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        oracle = new MockOracle(INITIAL_ETH_PRICE, 18);
        oracle.setSymbol("ETH");
        oracle.setSymbolPrice("USDC", 1e18);
        vault = new CollateralVault();
        vault.setOracle(address(oracle));
        marketRegistry = new MarketRegistry();
        ClearingHouseLogic logic = new ClearingHouseLogic();
        clearingHouse = ClearingHouse(address(new ERC1967Proxy(
            address(new ClearingHouse(address(logic), address(new ClearingHouseFunding()))),
            abi.encodeCall(ClearingHouse.initialize, (address(vault), address(marketRegistry), admin))
        )));
        vAMM impl = new vAMM();
        vamm = vAMM(address(new ERC1967Proxy(
            address(impl), abi.encodeCall(vAMM.initialize, (
                address(clearingHouse), address(oracle), INITIAL_ETH_PRICE, INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX, VAMM_FEE_BPS, FUNDING_MAX_BPS_PER_HOUR, FUNDING_K
            ))
        )));
        insuranceFund = new InsuranceFund(address(usdc), address(clearingHouse));
        feeRouter = new FeeRouter(
            address(usdc), address(insuranceFund), treasury, address(clearingHouse),
            FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS
        );
        insuranceFund.setFeeRouter(address(feeRouter), true);
        insuranceFund.setAuthorized(address(clearingHouse), true);
        vault.setClearinghouse(address(clearingHouse));
        vamm.setRegistry(address(marketRegistry));
        marketRegistry.setClearingHouse(address(clearingHouse));
        vault.registerCollateral(ICollateralVault.CollateralConfig(
            address(usdc), U, 0, uint16(LIQUIDATION_PENALTY_BPS),
            type(uint256).max, type(uint256).max, true, false, false, "USDC"
        ));
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), admin);
        marketRegistry.addMarket(IMarketRegistry.AddMarketConfig(
            ETH_PERP, address(vamm), address(oracle), address(weth), address(usdc), 1e18,
            TRADE_FEE_BPS, address(feeRouter), address(insuranceFund)
        ));
        clearingHouse.setRiskParams(
            ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS,
            PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
    }

    function test_DustPenaltyLedgerDoesNotBlockTheTradeFeeSweep() public {
        address router = address(feeRouter);
        usdc.mint(alice, 10_000 * U + 2);
        vm.startPrank(alice);
        usdc.approve(address(vault), type(uint256).max);
        clearingHouse.deposit(address(usdc), 10_000 * U);
        vm.stopPrank();

        // alice's trade fee stays booked: withdrawals of the token are paused when she trades
        vm.prank(admin);
        vault.setPause(address(usdc), false, true);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        uint256 fees = clearingHouse.pendingTradeFees(router, address(usdc));
        assertGt(fees, 4, "no fee booked");

        // a 2-unit penalty share also booked for the router, with its vault balance behind it
        vm.prank(address(clearingHouse));
        vault.seize(alice, router, address(usdc), 2);
        stdstore.target(address(clearingHouse)).sig("pendingLiqPenalties(address,address)").with_key(router)
            .with_key(address(usdc)).checked_write(uint256(2));

        uint256 routerTokens = usdc.balanceOf(router);
        // the token takes a surcharge, so only the owner sweeps (finding 66, round 38)
        vm.prank(admin);
        clearingHouse.sweepFees(router, address(usdc));
        assertGt(usdc.balanceOf(router) + insuranceFund.totalReceived(), routerTokens, "trade fees not swept");
        assertEq(clearingHouse.pendingLiqPenalties(router, address(usdc)), 2, "the dust penalty stays booked");
        assertLt(clearingHouse.pendingTradeFees(router, address(usdc)), fees, "trade fees still pending");
        assertEq(
            vault.balanceOf(router, address(usdc)),
            clearingHouse.pendingTradeFees(router, address(usdc)) + 2,
            "booked fees not backed"
        );
    }
}

/// @dev Refuses every transfer while paused, whatever the amount
contract Round32PausableToken is MockERC20 {
    bool public paused;

    constructor() MockERC20("Pause", "PAU", 6) {}

    function setPaused(bool p) external {
        paused = p;
    }

    function _update(address from, address to, uint256 value) internal override {
        require(!paused || from == address(0), "paused");
        super._update(from, to, value);
    }
}

/// @notice Finding 66, follow-up: a failure unrelated to the budget reverts whatever the amount, also
///         for a single unit (which has no half to retry with) and when the holder holds less than
///         twice the amount, while a failure for want of tokens still sends nothing.
contract AuditFixesPart2Round32_66OneUnitTest is Test {
    address internal ch = makeAddr("ch");
    address internal to = makeAddr("to");
    address internal alice = makeAddr("alice");

    function _vaultHolding(MockERC20 token, uint256 amount) internal returns (CollateralVault vault) {
        vault = new CollateralVault();
        // the test plays the ClearingHouse, which must name the vault (CollateralVault.setClearinghouse)
        vm.mockCall(address(this), abi.encodeWithSignature("vault()"), abi.encode(address(vault)));
        vault.setClearinghouse(address(this));
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(token),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "X"
            })
        );
        token.mint(alice, 2 * amount); // room for a sender surcharge on the deposit
        vm.prank(alice);
        token.approve(address(vault), type(uint256).max);
        vault.deposit(address(token), amount, alice);
    }

    function test_OneUnitWithdrawalToABlockedRecipientReverts() public {
        Round32BlockingToken token = new Round32BlockingToken();
        CollateralVault vault = _vaultHolding(token, 1);
        token.setBlocked(to);
        vm.expectRevert(bytes("blocked"));
        vault.withdrawWithin(alice, address(token), 1, to);
    }

    function test_OneUnitWithdrawalOfAPausedTokenReverts() public {
        Round32PausableToken token = new Round32PausableToken();
        CollateralVault vault = _vaultHolding(token, 1);
        token.setPaused(true);
        vm.expectRevert(bytes("paused"));
        vault.withdrawWithin(alice, address(token), 1, to);
        // also with a balance below twice a larger amount, where the half step would have run
        token.setPaused(false);
        CollateralVault vault3 = _vaultHolding(token, 3);
        token.setPaused(true);
        vm.expectRevert(bytes("paused"));
        vault3.withdrawWithin(alice, address(token), 3, to);
    }

    function test_OneUnitUnderASurchargeStillSendsNothing() public {
        Round32FullSurchargeToken token = new Round32FullSurchargeToken();
        CollateralVault vault = _vaultHolding(token, 1);
        (uint256 received, uint256 debited) = vault.withdrawWithin(alice, address(token), 1, to);
        assertEq(received, 0);
        assertEq(debited, 0);
        assertEq(vault.balanceOf(alice, address(token)), 1, "kept booked");
    }

    function test_OneUnitPayoutOfAPausedTokenReverts() public {
        Round32PausableToken token = new Round32PausableToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 1);
        token.approve(address(fund), type(uint256).max);
        fund.donate(1);
        token.setPaused(true);
        vm.prank(ch);
        vm.expectRevert(bytes("paused"));
        fund.payout(to, 1);
    }

    function test_OneUnitFundShareOfAPausedTokenReverts() public {
        Round32PausableToken token = new Round32PausableToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        FeeRouter router = new FeeRouter(address(token), address(fund), makeAddr("treasury"), ch, 10_000, 10_000);
        fund.setFeeRouter(address(router), true);
        token.mint(address(router), 1);
        token.setPaused(true);
        vm.prank(ch);
        vm.expectRevert(bytes("paused"));
        router.onTradeFee(1);
    }

    function test_OneUnitFundShareUnderASurchargeStaysWithTheTreasury() public {
        Round32FullSurchargeToken token = new Round32FullSurchargeToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        FeeRouter router = new FeeRouter(address(token), address(fund), makeAddr("treasury"), ch, 10_000, 10_000);
        fund.setFeeRouter(address(router), true);
        token.mint(address(router), 1);
        vm.prank(ch);
        router.onTradeFee(1);
        assertEq(fund.totalReceived(), 0);
        assertEq(token.balanceOf(address(router)), 1);
    }
}
