// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Test} from "forge-std/Test.sol";

/// @dev Six-decimal quote token that burns an extra 2% from the sender on every transfer; the
///      recipient gets the full amount
contract Round15SurchargeToken is MockERC20 {
    constructor() MockERC20("Surcharge USD", "USDC", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (from != address(0) && to != address(0)) super._update(from, address(0), value * 2 / 100);
    }
}

/// @dev Burns a flat 7 units from the sender on every transfer
contract Round15FlatSurchargeToken is MockERC20 {
    constructor() MockERC20("Flat Surcharge", "FLT", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (from != address(0) && to != address(0)) super._update(from, address(0), 7);
    }
}

/// @dev The protocol stack of BaseTest with the 2% sender-surcharge quote token
abstract contract Round15SurchargeBase is BaseTest {
    uint256 internal constant U = 1e6;

    function _marketFeeBps() internal pure virtual returns (uint16) {
        return TRADE_FEE_BPS;
    }

    function setUp() public virtual override {
        admin = makeAddr("admin");
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        liquidator = makeAddr("liquidator");
        vm.startPrank(admin);
        usdc = new Round15SurchargeToken();
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        oracle = new MockOracle(INITIAL_ETH_PRICE, 18);
        oracle.setSymbol("ETH");
        oracle.setSymbolPrice("USDC", 1e18);
        vault = new CollateralVault();
        vault.setOracle(address(oracle));
        marketRegistry = new MarketRegistry();
        ClearingHouseLogic logic = new ClearingHouseLogic();
        clearingHouse = ClearingHouse(address(new ERC1967Proxy(
            address(new ClearingHouse(address(logic))),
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
            _marketFeeBps(), address(feeRouter), address(insuranceFund)
        ));
        clearingHouse.setRiskParams(
            ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS,
            PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        clearingHouse.setWhitelistedLiquidator(liquidator, true);
        vm.stopPrank();
    }

    function _deposit(address user, uint256 amount) internal {
        usdc.mint(user, amount * 102 / 100 + 1);
        vm.startPrank(user);
        usdc.approve(address(vault), type(uint256).max);
        clearingHouse.deposit(address(usdc), amount);
        vm.stopPrank();
    }

    function _pending(address router) internal view returns (uint256) {
        return clearingHouse.pendingTradeFees(router, address(usdc))
            + clearingHouse.pendingLiqPenalties(router, address(usdc));
    }

    function _tracked() internal view returns (uint256) {
        return insuranceFund.totalReceived() - insuranceFund.totalPaid();
    }
}

/// @notice Finding 66, round 15: the protocol's own withdrawals of a sender-surcharge quote token stay
///         within the amount they book, so fees and funding surplus are routed and whatever stays
///         booked keeps its vault balance behind it.
contract AuditFixesPart2Round15_66FeesTest is Round15SurchargeBase {
    function test_FeePushStaysWithinTheBookedFee() public {
        address router = address(feeRouter);
        _deposit(alice, 10_000 * U);
        uint256 aliceBefore = vault.balanceOf(alice, address(usdc));
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        uint256 fee = aliceBefore - vault.balanceOf(alice, address(usdc));
        assertGt(fee, 0, "no fee charged");

        // the fee was pushed: the router holds tokens and split them with the fund. The surcharge came
        // out of the fee itself, and the few units it left no room to send stay booked and backed
        assertGt(usdc.balanceOf(router), 0, "fee was not pushed");
        assertGt(insuranceFund.totalReceived(), 0, "fund got no share");
        assertLt(_pending(router), fee / 100, "most of the fee stayed booked");
        assertEq(vault.balanceOf(router, address(usdc)), _pending(router), "booked fee not backed");
        assertEq(
            usdc.balanceOf(address(vault)),
            vault.balanceOf(alice, address(usdc)) + vault.balanceOf(router, address(usdc)),
            "claims not backed by the vault's tokens"
        );

        // sweeping sends the rest
        uint256 routerTokens = usdc.balanceOf(router);
        clearingHouse.sweepFees(router, address(usdc));
        assertGt(usdc.balanceOf(router), routerTokens, "sweep sent nothing");
        assertEq(vault.balanceOf(router, address(usdc)), _pending(router), "booked fee not backed after the sweep");
        while (_pending(router) != 0) clearingHouse.sweepFees(router, address(usdc));
        assertEq(vault.balanceOf(router, address(usdc)), 0, "router balance left");
    }

    function test_LaterPushLeavesAnEarlierBookedFeeBacked() public {
        address router = address(feeRouter);
        // alice's fee stays booked: withdrawals of the token are paused when she trades
        _deposit(alice, 10_000 * U);
        vm.prank(admin);
        vault.setPause(address(usdc), false, true);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        uint256 booked = clearingHouse.pendingTradeFees(router, address(usdc));
        assertGt(booked, 0, "fee was pushed");
        assertEq(vault.balanceOf(router, address(usdc)), booked);
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);

        // bob's fee is pushed; its surcharge does not come out of the balance behind alice's fee
        _deposit(bob, 10_000 * U);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0, block.timestamp);
        assertGe(clearingHouse.pendingTradeFees(router, address(usdc)), booked, "booked fee lost");
        assertEq(vault.balanceOf(router, address(usdc)), _pending(router), "booked fee no longer backed");

        // so the booked fee can be swept
        uint256 routerTokens = usdc.balanceOf(router);
        clearingHouse.sweepFees(router, address(usdc));
        assertGe(usdc.balanceOf(router) - routerTokens, booked * 95 / 100 / 2, "booked fee not swept");
        assertEq(vault.balanceOf(router, address(usdc)), _pending(router), "booked fee not backed after the sweep");
        assertLt(_pending(router), booked / 100, "most of the booked fee is still pending");
    }

    function test_PendingFeesCanBeReroutedAndSwept() public {
        address router = address(feeRouter);
        _deposit(alice, 10_000 * U);
        _deposit(bob, 10_000 * U);
        vm.prank(admin);
        vault.setPause(address(usdc), false, true);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 10e18, 0, block.timestamp);
        uint256 pending = _pending(router);
        assertGt(pending, 0);

        vm.startPrank(admin);
        FeeRouter router2 = new FeeRouter(
            address(usdc), address(insuranceFund), treasury, address(clearingHouse),
            FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS
        );
        insuranceFund.setFeeRouter(address(router2), true);
        clearingHouse.reroutePendingFees(router, address(router2), address(usdc));
        vm.stopPrank();
        assertEq(_pending(router), 0);
        assertEq(_pending(address(router2)), pending);
        assertEq(vault.balanceOf(address(router2), address(usdc)), pending, "rerouted fees not backed");

        clearingHouse.sweepFees(address(router2), address(usdc));
        assertGt(usdc.balanceOf(address(router2)), 0, "rerouted fees not swept");
        assertEq(vault.balanceOf(address(router2), address(usdc)), _pending(address(router2)));
    }

    function test_FullFundShareIsRouted() public {
        // the whole fee goes to the fund, so no treasury share is left to absorb the surcharge on
        // the fund's pull from the router
        vm.prank(admin);
        feeRouter.setSplits(10_000, 10_000);
        _deposit(alice, 10_000 * U);
        uint256 aliceBefore = vault.balanceOf(alice, address(usdc));
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        uint256 fee = aliceBefore - vault.balanceOf(alice, address(usdc));

        assertLt(_pending(address(feeRouter)), fee / 100, "fee stayed booked");
        assertGe(insuranceFund.totalReceived(), fee * 94 / 100, "fund did not get the fee");
        assertEq(_tracked(), insuranceFund.balance(), "fund's tracked balance differs from its tokens");
        assertEq(usdc.allowance(address(feeRouter), address(insuranceFund)), 0, "allowance left");
    }

    function test_FundingSurplusSweepStaysWithinTheBookedSurplus() public {
        address carol = makeAddr("carol");
        address dave = makeAddr("dave");
        // a 10 ETH long pays funding to a 0.01 ETH short: most of what it pays has no receiver
        _deposit(alice, 100_000 * U);
        _deposit(carol, 1_000 * U);
        _deposit(dave, 1_000 * U);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 0.01e18, 0, block.timestamp);
        vm.prank(dave);
        clearingHouse.openPosition(ETH_PERP, true, 0.01e18, 0, block.timestamp);
        uint256 t = block.timestamp;
        for (uint256 i; i < 5; i++) {
            t += 1 hours;
            vm.warp(t);
            setOraclePrice(1_960e18);
            vm.prank(address(clearingHouse));
            vamm.pokeFunding();
        }
        settleFunding(alice);
        settleFunding(carol);
        settleFunding(dave);
        uint256 surplus = clearingHouse.fundingSurplus(ETH_PERP);
        assertGt(surplus, 100, "no surplus booked");

        uint256 trackedBefore = _tracked();
        uint256 fundTokens = insuranceFund.balance();
        uint256 vaultTokens = usdc.balanceOf(address(vault));
        clearingHouse.sweepFundingSurplus(ETH_PERP);

        // the fund received and booked the surplus less the surcharge; the vault lost no more than
        // the surplus, and what it did not lose is still booked
        uint256 arrived = insuranceFund.balance() - fundTokens;
        uint256 left = clearingHouse.fundingSurplus(ETH_PERP);
        assertGe(arrived, surplus * 97 / 100, "surplus not paid to the fund");
        assertEq(_tracked() - trackedBefore, arrived, "fund did not book what arrived");
        assertEq(vaultTokens - usdc.balanceOf(address(vault)), surplus - left, "vault lost more than it unbooked");
        assertLt(left, surplus / 100 + 2, "most of the surplus stayed booked");
        assertEq(vault.balanceOf(address(clearingHouse), address(usdc)), 0, "sweep left a vault balance");
    }
}

/// @notice Finding 66, round 15: InsuranceFund.payout books what the fund lost and sizes the payout so
///         that the payout and its surcharge fit the fund, so a later draw pays what the fund holds
///         instead of reverting and being recorded as bad debt in full.
contract AuditFixesPart2Round15_66PayoutTest is Round15SurchargeBase {
    uint128 internal constant ALICE_SIZE = 30e18;

    // no trade fee, so the fund's only token movements are payouts
    function _marketFeeBps() internal pure override returns (uint16) {
        return 0;
    }

    function _donate(uint256 amount) internal {
        usdc.mint(admin, amount * 102 / 100 + 1);
        vm.startPrank(admin);
        usdc.approve(address(insuranceFund), type(uint256).max);
        insuranceFund.donate(amount);
        vm.stopPrank();
    }

    /// @dev A 30 ETH long whose loss after a 10% index drop exceeds its balance, in a 10x deeper vAMM
    ///      so the close fits one liquidation call
    function _setUpUnderwaterLong() internal {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(admin);
        vamm.resetReserves(INITIAL_ETH_PRICE, 10 * INITIAL_BASE_RESERVE);

        _deposit(alice, 4_300 * U);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, ALICE_SIZE, 0, block.timestamp);
        clearingHouse.addMargin(ETH_PERP, 1_000e18);
        vm.stopPrank();

        setOraclePrice(1_800e18);
        _deposit(bob, 100_000 * U);
        (uint256 x, uint256 y) = getReserves();
        uint128 bobSize = uint128(_sqrtBase((x * y / 1_800e18) * 1e18) - x);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, bobSize, 0, block.timestamp);
        assertTrue(isLiquidatable(alice), "alice should be liquidatable");
    }

    function test_KeeperDrawIsPaidFromWhatTheFundHolds() public {
        _setUpUnderwaterLong();

        // Dry run with an ample fund: measure the bad-debt draw into the vault and the keeper draw
        uint256 snap = vm.snapshotState();
        _donate(1_000_000 * U);
        uint256 vaultBefore = usdc.balanceOf(address(vault));
        uint256 keeperBefore = usdc.balanceOf(liquidator);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        uint256 lossDraw = usdc.balanceOf(address(vault)) - vaultBefore;
        uint256 keeperDraw = usdc.balanceOf(liquidator) - keeperBefore;
        uint256 badDebtWithAmpleFund = clearingHouse.totalBadDebt();
        assertGt(lossDraw, 0, "dry run: fund covered part of the loss");
        assertGt(keeperDraw, 0, "dry run: fund paid the keeper incentive shortfall");
        assertGt(keeperDraw, lossDraw * 2 / 100, "dry run: construction needs keeper draw above loss surcharge");
        // the fund's books follow its tokens: both draws and their surcharges are counted as paid
        assertEq(_tracked(), insuranceFund.balance(), "dry run: tracked balance differs from the tokens held");
        assertGt(insuranceFund.totalPaid(), lossDraw + keeperDraw, "dry run: surcharges not booked");
        vm.revertToState(snap);

        // Real run: the fund holds exactly the nominal sum the two draws need
        _donate(lossDraw + keeperDraw);
        assertEq(insuranceFund.balance(), lossDraw + keeperDraw, "fund holds both draws");
        assertEq(_tracked(), lossDraw + keeperDraw, "tracked equals balance before the liquidation");
        vaultBefore = usdc.balanceOf(address(vault));
        keeperBefore = usdc.balanceOf(liquidator);

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);

        // The loss draw went into the vault, and the fund booked the draw and its surcharge
        assertEq(usdc.balanceOf(address(vault)) - vaultBefore, lossDraw, "loss draw paid into the vault");
        // The keeper draw paid what the fund still held, less the surcharge on it
        uint256 keeperGot = usdc.balanceOf(liquidator) - keeperBefore;
        uint256 heldForKeeper = keeperDraw - lossDraw * 2 / 100;
        assertGe(keeperGot, heldForKeeper * 97 / 100, "keeper draw paid too little");
        assertLe(keeperGot, heldForKeeper, "keeper draw paid more than the fund held");
        assertEq(_tracked(), insuranceFund.balance(), "tracked balance differs from the tokens held");
        assertLe(insuranceFund.balance(), heldForKeeper / 100, "fund kept tokens it could have paid");
        // Only the part of the incentive the fund could not pay is bad debt
        assertEq(
            clearingHouse.totalBadDebt(), badDebtWithAmpleFund + keeperDraw - keeperGot, "bad debt beyond the unpaid part"
        );
        // and the account owes the fund what it advanced
        (uint256 owed,,) = clearingHouse.liquidationDebts(alice, address(usdc));
        assertEq(owed, lossDraw + keeperGot, "advance not owed");
    }

    function test_PayoutReturnsWhatItPaidAndBooksItsLoss() public {
        _donate(1_000 * U);
        address to = makeAddr("to");
        // an amount with room for its surcharge is paid in full
        vm.prank(address(clearingHouse));
        uint256 paid = insuranceFund.payout(to, 400 * U);
        assertEq(paid, 400 * U);
        assertEq(usdc.balanceOf(to), 400 * U);
        assertEq(insuranceFund.totalPaid(), 408 * U, "surcharge not booked");
        assertEq(_tracked(), insuranceFund.balance());

        // the whole tracked balance: the fund pays what fits with the surcharge
        uint256 tracked = _tracked();
        vm.prank(address(clearingHouse));
        paid = insuranceFund.payout(to, tracked);
        assertEq(usdc.balanceOf(to), 400 * U + paid);
        assertGe(paid, tracked * 97 / 100);
        assertLt(paid, tracked);
        assertEq(_tracked(), insuranceFund.balance());
        assertLe(insuranceFund.balance(), tracked / 100);
    }
}

/// @notice Finding 66, round 15: CollateralVault.withdrawWithin on its own, the test playing the
///         ClearingHouse.
contract AuditFixesPart2Round15_66VaultTest is Test {
    CollateralVault internal vault;
    address internal router = makeAddr("router");
    address internal other = makeAddr("other");
    uint256 internal constant UNIT = 1e6;

    function setUp() public {
        vault = new CollateralVault();
        vault.setClearinghouse(address(this));
    }

    function _register(MockERC20 token, string memory symbol) internal {
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(token),
                baseUnit: UNIT,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: symbol
            })
        );
        // `other` deposits 1,000 and 100 of it is booked to the router, as a fee is
        token.mint(other, 2_000 * UNIT);
        vm.prank(other);
        token.approve(address(vault), type(uint256).max);
        vault.deposit(address(token), 1_000 * UNIT, other);
        vault.seize(other, router, address(token), 100 * UNIT);
    }

    function _claims(MockERC20 token) internal view returns (uint256) {
        return vault.balanceOf(other, address(token)) + vault.balanceOf(router, address(token));
    }

    function test_PlainTokenIsWithdrawnInFull() public {
        MockERC20 plain = new MockERC20("Plain", "PLN", 6);
        _register(plain, "PLN");
        (uint256 received, uint256 debited) = vault.withdrawWithin(router, address(plain), 100 * UNIT, router);
        assertEq(received, 100 * UNIT);
        assertEq(debited, 100 * UNIT);
        assertEq(plain.balanceOf(router), 100 * UNIT);
        assertEq(vault.balanceOf(router, address(plain)), 0);
        assertEq(plain.balanceOf(address(vault)), _claims(plain));

        // an odd amount of one unit
        vault.seize(other, router, address(plain), 1);
        (received, debited) = vault.withdrawWithin(router, address(plain), 1, router);
        assertEq(received, 1);
        assertEq(debited, 1);
    }

    function test_ProportionalSurchargeFitsTheBudget() public {
        Round15SurchargeToken token = new Round15SurchargeToken();
        _register(token, "USDC");
        (uint256 received, uint256 debited) = vault.withdrawWithin(router, address(token), 100 * UNIT, router);
        // 50 goes first and costs 51; the other 49 left is cut by the 1 its own surcharge may take
        assertEq(received, 98 * UNIT);
        assertEq(debited, 99_960_000);
        assertEq(token.balanceOf(router), received);
        assertEq(vault.balanceOf(router, address(token)), 100 * UNIT - debited);
        assertEq(vault.balanceOf(other, address(token)), 900 * UNIT, "another account paid the surcharge");
        assertEq(token.balanceOf(address(vault)), _claims(token), "claims underbacked");
    }

    function test_FlatSurchargeFitsTheBudget() public {
        Round15FlatSurchargeToken token = new Round15FlatSurchargeToken();
        _register(token, "FLT");
        (uint256 received, uint256 debited) = vault.withdrawWithin(router, address(token), 100 * UNIT, router);
        assertEq(received, 100 * UNIT - 14);
        assertEq(debited, 100 * UNIT);
        assertEq(vault.balanceOf(other, address(token)), 900 * UNIT, "another account paid the surcharge");
        assertEq(token.balanceOf(address(vault)), _claims(token), "claims underbacked");

        // a budget the surcharge alone exceeds cannot be withdrawn
        vault.seize(other, router, address(token), 5);
        vm.expectRevert(bytes("BT: over budget"));
        vault.withdrawWithin(router, address(token), 5, router);
    }

    function test_ChecksOfAWithdrawal() public {
        MockERC20 plain = new MockERC20("Plain", "PLN", 6);
        _register(plain, "PLN");
        vm.expectRevert(bytes("CV: insufficient balance"));
        vault.withdrawWithin(router, address(plain), 100 * UNIT + 1, router);
        vm.expectRevert(bytes("CV: amount=0"));
        vault.withdrawWithin(router, address(plain), 0, router);
        vault.setPause(address(plain), false, true);
        vm.expectRevert(bytes("CV: withdrawals paused"));
        vault.withdrawWithin(router, address(plain), 100 * UNIT, router);
        vault.setPause(address(plain), false, false);
        vm.prank(other);
        vm.expectRevert();
        vault.withdrawWithin(router, address(plain), 100 * UNIT, router);
    }
}
