// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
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

/// @dev Burns a flat 2 units from the sender on every transfer
contract Round33FlatSurchargeToken is MockERC20 {
    constructor() MockERC20("Flat", "USDC", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (from != address(0) && to != address(0)) super._update(from, address(0), 2);
    }
}

/// @dev A token of configurable shape: a flat and a percentage (rounded up) surcharge, charged to the
///      sender on top of the amount or deducted from what the recipient gets; optionally charged on
///      zero transfers, refusing zero transfers, reporting a shortage with its own message or by
///      returning false instead of OpenZeppelin's error; and a pause and a deny-listed recipient that
///      refuse every transfer, zero included.
contract Round33ShapeToken is MockERC20 {
    struct Shape {
        uint256 flat;
        uint256 pctBps;
        bool onZero;
        bool refuseZero;
        bool recipientPays;
        bool opaque;
        bool returnFalse;
    }

    Shape internal shape;
    bool public paused;
    address public blocked;

    constructor() MockERC20("Shape", "SHP", 6) {}

    function setShape(Shape calldata s) external {
        shape = s;
    }

    function setPaused(bool p) external {
        paused = p;
    }

    function setBlocked(address who) external {
        blocked = who;
    }

    function feeOf(uint256 value) public view returns (uint256 fee) {
        if (value == 0 && !shape.onZero) return 0;
        fee = shape.flat + (value * shape.pctBps + 9_999) / 10_000;
        if (shape.recipientPays && fee > value) fee = value;
    }

    function _fits(address from, uint256 value) internal view returns (bool) {
        uint256 cost = shape.recipientPays ? value : value + feeOf(value);
        return balanceOf(from) >= cost;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        if (shape.returnFalse && !_fits(msg.sender, value)) return false;
        return super.transfer(to, value);
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        if (shape.returnFalse && !_fits(from, value)) return false;
        return super.transferFrom(from, to, value);
    }

    function _update(address from, address to, uint256 value) internal override {
        bool moving = from != address(0) && to != address(0);
        if (moving) {
            require(!paused, "paused");
            require(to != blocked, "blocked");
            require(!shape.refuseZero || value > 0, "zero transfer");
            if (shape.opaque) require(_fits(from, value), "cannot send");
        }
        super._update(from, to, value);
        if (moving) {
            uint256 fee = feeOf(value);
            if (fee != 0) super._update(shape.recipientPays ? to : from, address(0), fee);
        }
    }
}

/// @notice Finding 66, round 33: a budgeted transfer that fails for want of tokens is recognized
///         whatever the ratio of the holder's balance to the amount. InsuranceFund.payout pays nothing
///         instead of reverting for a fund holding 2 units under a flat 2-unit surcharge, the router
///         keeps a fund share (or its first half) whose pull fails for want of tokens with the
///         treasury, and over every surcharge shape, balance and amount the vault, the fund and the
///         router never revert because of a surcharge, while a pause or a deny-listed recipient still
///         reverts.
contract AuditFixesPart2Round33_66Test is Test {
    address internal ch = makeAddr("ch");
    address internal to = makeAddr("to");
    address internal donor = makeAddr("donor");

    /// @dev The first review PoC inverted: the fund holds exactly what it tracks (2 units) under a flat
    ///      2-unit sender surcharge; draws of 2 and of 1 pay nothing instead of reverting.
    function test_FundHoldingTwoUnitsUnderAFlatTwoUnitSurchargePaysNothing() public {
        Round33FlatSurchargeToken token = new Round33FlatSurchargeToken();
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 4);
        token.approve(address(fund), type(uint256).max);
        fund.donate(2);
        assertEq(token.balanceOf(address(fund)), 2);

        vm.prank(ch);
        assertEq(fund.payout(to, 2), 0, "draw of 2 pays nothing");
        vm.prank(ch);
        assertEq(fund.payout(to, 1), 0, "draw of 1 pays nothing");
        assertEq(fund.totalPaid(), 0);
        assertEq(token.balanceOf(address(fund)), 2, "the fund keeps its tokens");
        assertEq(token.balanceOf(to), 0);
    }

    /// @dev Every flat surcharge s and every tracked balance from 1 to 2s: no draw reverts.
    function test_FlatSurchargeDustFundNeverReverts() public {
        for (uint256 s = 1; s <= 4; s++) {
            for (uint256 b = 1; b <= 2 * s + 2; b++) {
                for (uint256 a = 1; a <= b; a++) {
                    (Round33ShapeToken token, InsuranceFund fund) = _fundHolding(_flat(s), b);
                    uint256 tracked = fund.totalReceived();
                    if (a > tracked) continue;
                    vm.prank(ch);
                    fund.payout(to, a);
                    assertLe(fund.totalPaid(), tracked);
                    assertGe(token.balanceOf(address(fund)), fund.totalReceived() - fund.totalPaid());
                }
            }
        }
    }

    /// @dev The router's fund share of 2 units under a flat 2-unit surcharge (100% and 50% splits),
    ///      whose whole pull and first half both fail for want of tokens, stays with the treasury.
    function test_RouterKeepsAShareThatFailsForWantOfTokensWithTheTreasury() public {
        for (uint16 bps = 5_000; bps <= 10_000; bps += 5_000) {
            Round33FlatSurchargeToken token = new Round33FlatSurchargeToken();
            InsuranceFund fund = new InsuranceFund(address(token), ch);
            FeeRouter router = new FeeRouter(address(token), address(fund), makeAddr("treasury"), ch, bps, bps);
            fund.setFeeRouter(address(router), true);
            token.mint(address(router), 2);
            vm.prank(ch);
            router.onTradeFee(2);
            vm.prank(ch);
            router.onLiquidationPenalty(2);
            assertEq(fund.totalReceived(), 0);
            assertEq(token.balanceOf(address(router)), 2, "stays with the treasury");
        }
    }

    /// @dev Over every surcharge shape, balance and amount: InsuranceFund.payout, the vault's budgeted
    ///      withdrawal and the router's split never revert, stay within their budget and keep what they
    ///      track backed.
    function testFuzz_BudgetedTransfersNeverRevertForASurcharge(
        uint256 flat,
        uint256 pctBps,
        uint8 flags,
        uint256 balance,
        uint256 amount,
        uint16 splitBps
    ) public {
        Round33ShapeToken.Shape memory s = _shape(flat, pctBps, flags);
        balance = bound(balance, 1, 400);
        amount = bound(amount, 1, balance);
        splitBps = uint16(bound(splitBps, 0, 10_000));

        // InsuranceFund.payout
        {
            (Round33ShapeToken token, InsuranceFund fund) = _fundHolding(s, balance);
            uint256 tracked = fund.totalReceived();
            if (tracked != 0) {
                uint256 draw = amount > tracked ? tracked : amount;
                vm.prank(ch);
                uint256 paid = fund.payout(to, draw);
                assertLe(paid, draw);
                assertLe(fund.totalPaid(), tracked, "within the tracked balance");
                assertGe(token.balanceOf(address(fund)), fund.totalReceived() - fund.totalPaid(), "tracked backed");
            }
        }
        // CollateralVault.withdrawWithin (tokens held for no account, as for the funding surplus)
        {
            Round33ShapeToken token = new Round33ShapeToken();
            CollateralVault vault = new CollateralVault();
            // the test plays the ClearingHouse, which must name the vault (CollateralVault.setClearinghouse)
            vm.mockCall(address(this), abi.encodeWithSignature("vault()"), abi.encode(address(vault)));
            vault.setClearinghouse(address(this));
            token.mint(address(vault), balance);
            token.setShape(s);
            (uint256 received, uint256 debited) = vault.withdrawWithin(address(0), address(token), amount, to);
            assertLe(debited, amount, "within the budget");
            assertLe(received, debited);
            assertEq(balance - token.balanceOf(address(vault)), debited, "debit is the vault's loss");
        }
        // FeeRouter.onTradeFee / onLiquidationPenalty
        {
            (Round33ShapeToken token, InsuranceFund fund, FeeRouter router) = _router(s, balance, splitBps);
            vm.prank(ch);
            router.onTradeFee(amount);
            uint256 left = token.balanceOf(address(router));
            vm.prank(ch);
            router.onLiquidationPenalty(left);
            assertLe(fund.totalReceived(), balance);
            assertGe(token.balanceOf(address(fund)), fund.totalReceived());
        }
    }

    /// @dev A pause or a deny-listed recipient still reverts every budgeted transfer, whatever the
    ///      shape, the balance and the amount (with the token's error, or TransferReturnedFalse for a
    ///      token that reports the failure by returning false).
    function testFuzz_UnrelatedFailuresStillRevert(
        uint256 flat,
        uint256 pctBps,
        uint8 flags,
        uint256 balance,
        uint256 amount,
        bool pause
    ) public {
        Round33ShapeToken.Shape memory s = _shape(flat, pctBps, flags);
        s.opaque = (flags & 4) != 0;
        s.returnFalse = (flags & 8) != 0;
        s.refuseZero = (flags & 128) != 0; // any token may refuse zero transfers here
        balance = bound(balance, 1, 400);
        amount = bound(amount, 1, balance);

        {
            (Round33ShapeToken token, InsuranceFund fund) = _fundHolding(s, balance);
            uint256 tracked = fund.totalReceived();
            if (tracked != 0) {
                if (pause) token.setPaused(true);
                else token.setBlocked(to);
                vm.prank(ch);
                vm.expectRevert();
                fund.payout(to, amount > tracked ? tracked : amount);
            }
        }
        {
            Round33ShapeToken token = new Round33ShapeToken();
            CollateralVault vault = new CollateralVault();
            // the test plays the ClearingHouse, which must name the vault (CollateralVault.setClearinghouse)
            vm.mockCall(address(this), abi.encodeWithSignature("vault()"), abi.encode(address(vault)));
            vault.setClearinghouse(address(this));
            token.mint(address(vault), balance);
            token.setShape(s);
            if (pause) token.setPaused(true);
            else token.setBlocked(to);
            vm.expectRevert();
            vault.withdrawWithin(address(0), address(token), amount, to);
        }
        {
            (Round33ShapeToken token, InsuranceFund fund, FeeRouter router) = _router(s, balance, 10_000);
            if (pause) token.setPaused(true);
            else token.setBlocked(address(fund));
            vm.prank(ch);
            vm.expectRevert();
            router.onTradeFee(amount);
        }
    }

    // ------------------------------------------------------------------------------------------

    /// @dev Shapes whose shortage the token reports with OpenZeppelin's error. A token reporting it with
    ///      its own message or by returning false is covered by AuditFixesPart2Round33_66b, which
    ///      asserts exactly which of its shortages can be shown.
    function _shape(uint256 flat, uint256 pctBps, uint8 flags) internal pure returns (Round33ShapeToken.Shape memory s) {
        s.flat = bound(flat, 0, 300);
        s.pctBps = bound(pctBps, 0, 30_000);
        s.onZero = (flags & 1) != 0;
        s.recipientPays = (flags & 2) != 0;
        s.opaque = false;
        s.returnFalse = false;
        s.refuseZero = (flags & 16) != 0;
    }

    function _flat(uint256 flat) internal pure returns (Round33ShapeToken.Shape memory s) {
        s.flat = flat;
        s.onZero = true;
    }

    /// @dev A fund that tracks and holds what a donation of `amount` delivered (the donor pays any
    ///      sender surcharge)
    function _fundHolding(Round33ShapeToken.Shape memory s, uint256 amount)
        internal
        returns (Round33ShapeToken token, InsuranceFund fund)
    {
        token = new Round33ShapeToken();
        fund = new InsuranceFund(address(token), ch);
        token.setShape(s);
        token.mint(donor, 10 * amount + 10_000);
        vm.startPrank(donor);
        token.approve(address(fund), type(uint256).max);
        try fund.donate(amount) {} catch {}
        vm.stopPrank();
    }

    function _router(Round33ShapeToken.Shape memory s, uint256 balance, uint16 splitBps)
        internal
        returns (Round33ShapeToken token, InsuranceFund fund, FeeRouter router)
    {
        token = new Round33ShapeToken();
        fund = new InsuranceFund(address(token), ch);
        router = new FeeRouter(address(token), address(fund), makeAddr("treasury"), ch, splitBps, splitBps);
        fund.setFeeRouter(address(router), true);
        token.mint(address(router), balance);
        token.setShape(s);
    }
}

/// @notice Finding 66, round 33: the second review PoC inverted. With a flat 2-unit sender surcharge
///         and a 100% fund split, a trade-fee ledger of 4 reaches the empty router as 2; the fund's
///         pull of 2 and of its half 1 both fail for want of tokens and stay with the treasury, and
///         ClearingHouse.sweepFees sweeps both ledgers instead of reverting.
contract AuditFixesPart2Round33_66SweepTest is BaseTest {
    using stdStorage for StdStorage;

    uint256 internal constant U = 1e6;

    function setUp() public override {
        admin = makeAddr("admin");
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        liquidator = makeAddr("liquidator");
        vm.startPrank(admin);
        usdc = new Round33FlatSurchargeToken();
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
        feeRouter.setSplits(10_000, 10_000);
        vm.stopPrank();
    }

    function test_DustFundShareDoesNotBlockTheFeeSweep() public {
        address router = address(feeRouter);
        usdc.mint(alice, 10_000 * U + 2);
        vm.startPrank(alice);
        usdc.approve(address(vault), type(uint256).max);
        clearingHouse.deposit(address(usdc), 10_000 * U);
        vm.stopPrank();

        vm.prank(address(clearingHouse));
        vault.seize(alice, router, address(usdc), 1_004);
        stdstore.target(address(clearingHouse)).sig("pendingTradeFees(address,address)").with_key(router)
            .with_key(address(usdc)).checked_write(uint256(4));
        stdstore.target(address(clearingHouse)).sig("pendingLiqPenalties(address,address)").with_key(router)
            .with_key(address(usdc)).checked_write(uint256(1_000));
        assertEq(usdc.balanceOf(router), 0, "router holds no treasury tokens");

        // the token takes a surcharge, so only the owner sweeps (finding 66, round 38)
        vm.prank(admin);
        clearingHouse.sweepFees(router, address(usdc));
        assertEq(clearingHouse.pendingTradeFees(router, address(usdc)), 0, "trade ledger swept");
        assertEq(clearingHouse.pendingLiqPenalties(router, address(usdc)), 0, "penalty ledger swept");
        assertEq(vault.balanceOf(router, address(usdc)), 0);
        assertGt(insuranceFund.totalReceived(), 0, "the penalty's share reached the fund");
    }
}
