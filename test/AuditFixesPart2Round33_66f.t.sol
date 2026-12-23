// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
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

/// @dev Sender surcharge of `flat` plus `bps` of the amount rounded up, taken on every transfer; a
///      shortage is reported with the token's own message (no account named). Pausable, with a deny
///      list on either side.
contract R66fOwnMessageToken is MockERC20 {
    uint256 public immutable flat;
    uint256 public immutable bps;
    bool public paused;
    mapping(address => bool) public blocked;

    constructor(uint256 flat_, uint256 bps_) MockERC20("OwnMsg", "USDC", 6) {
        flat = flat_;
        bps = bps_;
    }

    function setPaused(bool p) external {
        paused = p;
    }

    function setBlocked(address a, bool b) external {
        blocked[a] = b;
    }

    function surcharge(uint256 value) public view returns (uint256) {
        return flat + (value * bps + 9_999) / 10_000;
    }

    function _update(address from, address to, uint256 value) internal override {
        bool moves = from != address(0) && to != address(0);
        uint256 fee = moves ? surcharge(value) : 0;
        if (moves) {
            require(!paused, "OWN: paused");
            require(!blocked[from] && !blocked[to], "OWN: blocked");
            require(balanceOf(from) >= value + fee, "ERC20: transfer amount exceeds balance");
        }
        super._update(from, to, value);
        if (fee != 0) super._update(from, address(0), fee);
    }
}

/// @notice Finding 66: under a surcharge token that reports a shortage with its own message, a
///         payout never pays less than fits without proof. A balance no transfer can send out of
///         (dust), or the rounding a measured probe does not rule out, reverts with the token's
///         shortage until the fund is topped up; it never pays 0 and socializes reserves. Pauses
///         and deny lists still revert.
contract AuditFixesPart2Round33_66fFundDustTest is Test {
    address internal ch = makeAddr("ch");
    address internal vaultAddr = makeAddr("vault");

    function _fund(R66fOwnMessageToken token, uint256 amount) internal returns (InsuranceFund fund) {
        fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 3 * amount + 1e9);
        token.approve(address(fund), type(uint256).max);
        fund.donate(amount);
    }

    function _tracked(InsuranceFund fund) internal view returns (uint256) {
        return fund.totalReceived() - fund.totalPaid();
    }

    /// A draining payout under a 1% surcharge rounded up (own message) whose tracked balance no
    /// amount costs exactly: 990,000 costs 999,900 of 999,901, and 990,001 fails with the token's
    /// own message, which a cap refusing exactly there would match, so the payout reverts instead of
    /// keeping the unit. One unit donated makes 990,001 cost exactly what the fund holds: it pays
    /// that and empties the fund. A unit donated then is dust the token does not name, so its payout
    /// reverts too.
    function test_DrainingPayoutRoundingRevertsUntilToppedUp() public {
        R66fOwnMessageToken token = new R66fOwnMessageToken(0, 100);
        uint256 t = 101 * 9_900 + 1;
        InsuranceFund fund = _fund(token, t);

        vm.prank(ch);
        vm.expectRevert(bytes("ERC20: transfer amount exceeds balance"));
        fund.payout(vaultAddr, t);
        assertEq(_tracked(fund), t, "nothing booked");

        fund.donate(1);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, t), 990_001, "pays what fits");
        assertEq(_tracked(fund), 0, "emptied");
        assertEq(token.balanceOf(address(fund)), 0, "and holds nothing");

        fund.donate(1);

        // what ClearingHouseLogicBase._drawInsurance would draw next: reverts, never pays 0
        vm.prank(ch);
        vm.expectRevert(bytes("ERC20: transfer amount exceeds balance"));
        fund.payout(vaultAddr, 1);
        assertEq(_tracked(fund), 1);

        // topped up, the fund pays again
        fund.donate(100);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 50), 50);
    }

    /// A partial payout under a flat 2-unit surcharge (own message) leaves 1 unit; the next payout
    /// of it reverts with the token's shortage (no move shows the surcharge). Paused, it reverts with
    /// the pause, and after a donation a paused payout reverts too.
    function test_PartialPayoutDustReverts() public {
        R66fOwnMessageToken token = new R66fOwnMessageToken(2, 0);
        InsuranceFund fund = _fund(token, 100);

        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 97), 97); // costs 99
        assertEq(token.balanceOf(address(fund)), 1);
        assertEq(_tracked(fund), 1);

        vm.prank(ch);
        vm.expectRevert(bytes("ERC20: transfer amount exceeds balance"));
        fund.payout(vaultAddr, 1);

        token.setPaused(true);
        vm.prank(ch);
        vm.expectRevert(bytes("OWN: paused"));
        fund.payout(vaultAddr, 1);
        token.setPaused(false);
        vm.prank(ch);
        vm.expectRevert(bytes("ERC20: transfer amount exceeds balance"));
        fund.payout(vaultAddr, 1);

        fund.donate(10);
        token.setPaused(true);
        vm.prank(ch);
        vm.expectRevert(bytes("OWN: paused"));
        fund.payout(vaultAddr, 5);
        token.setPaused(false);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 5), 5);
    }

    /// A partial payout of 101 from a fund of 106 under a 5% surcharge rounded up: 101 costs 107, and
    /// the probe of 100 (cost 105) does not rule it out. The failure of 101 is the token's own
    /// message, which a cap refusing exactly there would match, so the payout reverts rather than
    /// keep the last unit. Paused, it reverts with the pause. One more unit in the fund pays 101.
    function test_PartialPayoutRoundingReverts() public {
        R66fOwnMessageToken token = new R66fOwnMessageToken(0, 500);
        InsuranceFund fund = _fund(token, 106);

        token.setPaused(true);
        vm.prank(ch);
        vm.expectRevert(bytes("OWN: paused"));
        fund.payout(vaultAddr, 101);
        token.setPaused(false);

        vm.prank(ch);
        vm.expectRevert(bytes("ERC20: transfer amount exceeds balance"));
        fund.payout(vaultAddr, 101);

        fund.donate(1);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 101), 101);
        assertEq(token.balanceOf(vaultAddr), 101);
        assertEq(_tracked(fund), 0);
    }

    /// A remainder that some unit can still leave is not dust: under a 1% surcharge rounded up, ten
    /// units left after a payout (one unit costs two), and the next payout sends some.
    function test_RemainderThatCanMoveIsNotDust() public {
        R66fOwnMessageToken token = new R66fOwnMessageToken(0, 100);
        InsuranceFund fund = _fund(token, 1_000);
        // 980 costs 990, leaving 10 (surcharge 10): one unit costs 2 <= 10, so not dust
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 980), 980);
        assertEq(_tracked(fund), 10);
        vm.prank(ch);
        uint256 paid = fund.payout(vaultAddr, 10);
        assertGt(paid, 0);
    }

    /// Fuzz: sequences of partial and draining payouts under flat, proportional rounded-up and mixed
    /// sender surcharges reported with the token's own message. A payout either reverts with the
    /// token's own shortage message (dust or rounding no probe rules out: nothing moves or is booked)
    /// or goes through; none pays more than asked, the tracked balance stays backed, and while
    /// anything is tracked, a pause or a deny list on the fund or the recipient reverts a payout.
    function testFuzz_OwnPayoutsNeverStrandTheFund(uint256 seed, uint8 kind, uint256 param, uint256 start) public {
        uint256 flat;
        uint256 bps;
        kind %= 3;
        if (kind == 0) flat = bound(param, 1, 20);
        else if (kind == 1) bps = bound(param, 1, 1_000);
        else (flat, bps) = (bound(param, 1, 5), bound(param >> 8, 1, 500));
        start = bound(start, 25 + 3 * flat, 1e10);
        R66fOwnMessageToken token = new R66fOwnMessageToken(flat, bps);
        InsuranceFund fund = _fund(token, start);

        for (uint256 i = 0; i < 8; i++) {
            uint256 tracked = _tracked(fund);
            if (tracked == 0) break;
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 amount = r % 3 == 0 ? tracked : bound(r >> 2, 1, tracked);
            uint256 heldBefore = token.balanceOf(address(fund));
            vm.prank(ch);
            try fund.payout(vaultAddr, amount) returns (uint256 paid) {
                assertLe(paid, amount, "pays at most what is asked");
                assertEq(heldBefore - token.balanceOf(address(fund)), tracked - _tracked(fund), "books what it lost");
            } catch (bytes memory err) {
                assertEq(
                    keccak256(err),
                    keccak256(abi.encodeWithSignature("Error(string)", "ERC20: transfer amount exceeds balance")),
                    "only the token's shortage reverts"
                );
                assertEq(token.balanceOf(address(fund)), heldBefore, "a reverted payout moves nothing");
                assertEq(_tracked(fund), tracked, "and books nothing");
            }
            assertLe(_tracked(fund), token.balanceOf(address(fund)), "tracked stays backed");
        }

        uint256 left = _tracked(fund);
        if (left > 0) {
            token.setPaused(true);
            vm.prank(ch);
            vm.expectRevert(bytes("OWN: paused"));
            fund.payout(vaultAddr, left);
            token.setPaused(false);

            token.setBlocked(address(fund), true);
            vm.prank(ch);
            vm.expectRevert(bytes("OWN: blocked"));
            fund.payout(vaultAddr, left);
            token.setBlocked(address(fund), false);

            token.setBlocked(vaultAddr, true);
            vm.prank(ch);
            vm.expectRevert(bytes("OWN: blocked"));
            fund.payout(vaultAddr, left);
            token.setBlocked(vaultAddr, false);
        }
    }
}

/// @notice Finding 66: a dust trade-fee ledger whose fund share the router cannot prove too small (a
///         flat 2-unit surcharge reported with the token's own message, a 100% fund split, the fund
///         refusing zero pulls) no longer blocks the sweep of the penalty ledger. It stays booked and
///         is reported; a pause still reverts the whole sweep.
contract AuditFixesPart2Round33_66fSweepTest is BaseTest {
    using stdStorage for StdStorage;

    uint256 internal constant U = 1e6;

    function setUp() public override {
        admin = makeAddr("admin");
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        liquidator = makeAddr("liquidator");
        vm.startPrank(admin);
        usdc = MockERC20(address(new R66fOwnMessageToken(2, 0)));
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

    function _bookLedgers(uint256 tradeFees, uint256 liqPenalties) internal returns (address router) {
        router = address(feeRouter);
        usdc.mint(alice, 10_000 * U + 2);
        vm.startPrank(alice);
        usdc.approve(address(vault), type(uint256).max);
        clearingHouse.deposit(address(usdc), 10_000 * U);
        vm.stopPrank();
        vm.prank(address(clearingHouse));
        vault.seize(alice, router, address(usdc), tradeFees + liqPenalties);
        stdstore.target(address(clearingHouse)).sig("pendingTradeFees(address,address)").with_key(router)
            .with_key(address(usdc)).checked_write(tradeFees);
        stdstore.target(address(clearingHouse)).sig("pendingLiqPenalties(address,address)").with_key(router)
            .with_key(address(usdc)).checked_write(liqPenalties);
        assertEq(usdc.balanceOf(router), 0, "router holds no treasury tokens");
    }

    function test_DustTradeLedgerDoesNotBlockThePenaltySweep() public {
        address router = _bookLedgers(4, 1_000);

        vm.recordLogs();
        // the token takes a surcharge, so only the owner sweeps (finding 66, round 38)
        vm.prank(admin);
        clearingHouse.sweepFees(router, address(usdc));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool reported;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == ClearingHouse.FeeSweepFailed.selector) {
                (bool isLiq, uint256 amount, bytes memory reason) = abi.decode(logs[i].data, (bool, uint256, bytes));
                assertFalse(isLiq);
                assertEq(amount, 4);
                assertEq(reason, abi.encodeWithSignature("Error(string)", "ERC20: transfer amount exceeds balance"));
                reported = true;
            }
        }
        assertTrue(reported, "failed ledger reported");
        assertEq(clearingHouse.pendingLiqPenalties(router, address(usdc)), 0, "penalty ledger swept");
        assertEq(clearingHouse.pendingTradeFees(router, address(usdc)), 4, "dust ledger stays booked");
        assertEq(vault.balanceOf(router, address(usdc)), 4, "and backed");
        assertGt(insuranceFund.totalReceived(), 0, "the fund got the penalty share");

        // the dust ledger alone still reverts the sweep (nothing moved), keeping it booked
        vm.prank(admin);
        vm.expectRevert(bytes("ERC20: transfer amount exceeds balance"));
        clearingHouse.sweepFees(router, address(usdc));
        assertEq(clearingHouse.pendingTradeFees(router, address(usdc)), 4);
    }

    function test_PausedTokenStillRevertsTheSweep() public {
        address router = _bookLedgers(4, 1_000);
        R66fOwnMessageToken(address(usdc)).setPaused(true);
        vm.expectRevert(bytes("OWN: paused"));
        clearingHouse.sweepFees(router, address(usdc));
        assertEq(clearingHouse.pendingTradeFees(router, address(usdc)), 4);
        assertEq(clearingHouse.pendingLiqPenalties(router, address(usdc)), 1_000);
        assertEq(vault.balanceOf(router, address(usdc)), 1_004);
    }

    function test_BlockedRouterStillRevertsTheSweep() public {
        address router = _bookLedgers(4, 1_000);
        R66fOwnMessageToken(address(usdc)).setBlocked(router, true);
        vm.expectRevert(bytes("OWN: blocked"));
        clearingHouse.sweepFees(router, address(usdc));
        assertEq(clearingHouse.pendingLiqPenalties(router, address(usdc)), 1_000);
    }
}
