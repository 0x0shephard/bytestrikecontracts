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
import {R66fOwnMessageToken} from "./AuditFixesPart2Round33_66f.t.sol";

/// @dev Sender surcharge of `bps` rounded up (own message on shortage) plus an anti-bot cooldown:
///      a sender may make one transfer per block.
contract R66gCooldownSurchargeToken is MockERC20 {
    uint256 public immutable bps;
    mapping(address => uint256) public lastBlock;

    constructor(uint256 bps_) MockERC20("Cooldown", "USDC", 6) {
        bps = bps_;
    }

    function surcharge(uint256 value) public view returns (uint256) {
        return (value * bps + 9_999) / 10_000;
    }

    function _update(address from, address to, uint256 value) internal override {
        bool moves = from != address(0) && to != address(0);
        uint256 fee = moves ? surcharge(value) : 0;
        if (moves) {
            require(lastBlock[from] != block.number, "CD: cooldown");
            lastBlock[from] = block.number;
            require(balanceOf(from) >= value + fee, "CD: exceeds balance");
        }
        super._update(from, to, value);
        if (fee != 0) super._update(from, address(0), fee);
    }
}

/// @notice Finding 66: a cooldown never makes a payout pay less or 0; under an own-message surcharge
///         token, dust and the rounding no probe rules out revert until the fund is topped up.
contract AuditFixesPart2Round33_66gDustTest is Test {
    address internal ch = makeAddr("ch");
    address internal vaultAddr = makeAddr("vault");

    /// A 5% sender-surcharge token with a one-transfer-per-block cooldown. The fund tracks 1,000,000;
    /// a payout of 940,000 (cost 987,000) leaves 13,000 tracked. In a later block the payout of
    /// 13,000 finds 12,380 to fit (cost 12,999) and 12,381 failing with the token's own message (cost
    /// 13,001), which a cap refusing exactly there would match, so it reverts. One more unit donated
    /// makes 12,381 cost exactly what the fund holds, and it pays that.
    function test_CooldownProbeDoesNotStrandTheRemainder() public {
        R66gCooldownSurchargeToken token = new R66gCooldownSurchargeToken(500);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 2_000_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(1_000_000);

        vm.roll(100);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 940_000), 940_000);
        assertEq(fund.totalReceived() - fund.totalPaid(), 13_000, "13,000 left tracked");

        vm.roll(200);
        vm.prank(ch);
        vm.expectRevert(bytes("CD: exceeds balance"));
        fund.payout(vaultAddr, 13_000);

        fund.donate(1);
        vm.prank(ch);
        uint256 paid = fund.payout(vaultAddr, 13_000);
        assertGe(paid, 12_000, "the remainder is paid in the next block");
        assertLe(paid, 12_381, "no more than fits");
        assertEq(token.balanceOf(vaultAddr), 940_000 + paid);
        assertEq(fund.totalReceived() - fund.totalPaid(), token.balanceOf(address(fund)), "backed");
    }

    /// The same cooldown token, a smaller draw in the next block: it pays in full.
    function test_CooldownProbeLeavesSmallerDrawsPayable() public {
        R66gCooldownSurchargeToken token = new R66gCooldownSurchargeToken(500);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 2_000_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(1_000_000);
        vm.roll(100);
        vm.prank(ch);
        fund.payout(vaultAddr, 940_000);
        vm.roll(101);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 12_000), 12_000);
    }

    /// A flat 2-unit surcharge (own message) after a partial payout of 97 from 100 leaves 1 unit; a
    /// later payout of it reverts with the token's shortage (never pays 0), and a deny list on the
    /// recipient reverts with the deny list.
    function test_FlatSurchargeDustRevertsWithTheShortage() public {
        R66fOwnMessageToken token = new R66fOwnMessageToken(2, 0);
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 1_000);
        token.approve(address(fund), type(uint256).max);
        fund.donate(100);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, 97), 97);
        vm.roll(block.number + 5);
        vm.prank(ch);
        vm.expectRevert(bytes("ERC20: transfer amount exceeds balance"));
        fund.payout(vaultAddr, 1);
        // a deny list on the recipient is not the shortage: it reverts
        token.setBlocked(vaultAddr, true);
        vm.prank(ch);
        vm.expectRevert(bytes("OWN: blocked"));
        fund.payout(vaultAddr, 1);
    }

    /// A draining payout under 1% rounded up (own message) with rounding slack: 990,000 fits and
    /// 990,001 fails with the token's own message, so the payout reverts until topped up.
    function test_RoundingSlackRevertsUntilToppedUp() public {
        R66fOwnMessageToken token = new R66fOwnMessageToken(0, 100);
        uint256 t = 101 * 9_900 + 1;
        InsuranceFund fund = new InsuranceFund(address(token), ch);
        token.mint(address(this), 3 * t);
        token.approve(address(fund), type(uint256).max);
        fund.donate(t);
        vm.prank(ch);
        vm.expectRevert(bytes("ERC20: transfer amount exceeds balance"));
        fund.payout(vaultAddr, t);
        fund.donate(1);
        vm.prank(ch);
        assertEq(fund.payout(vaultAddr, t), 990_001);
    }
}

/// @notice Finding 66: a fund that refuses the router fails only the pushes that send it a share. With
///         a trade ledger whose fund share rounds to 0, the sweep goes through for it, and the
///         penalty ledger the fund refused stays booked and backed, reported by FeeSweepFailed.
contract AuditFixesPart2Round33_66gSweepTest is BaseTest {
    using stdStorage for StdStorage;

    uint256 internal constant U = 1e6;

    function setUp() public override {
        admin = makeAddr("admin");
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        liquidator = makeAddr("liquidator");
        vm.startPrank(admin);
        usdc = MockERC20(address(new R66fOwnMessageToken(0, 0)));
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
            address(usdc), address(insuranceFund), treasury, address(clearingHouse), 5_000, 5_000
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

    function test_DenyListedFundLeavesOnlyThePenaltyLedgerBooked() public {
        address router = address(feeRouter);
        usdc.mint(alice, 10_000 * U);
        vm.startPrank(alice);
        usdc.approve(address(vault), type(uint256).max);
        clearingHouse.deposit(address(usdc), 10_000 * U);
        vm.stopPrank();
        vm.prank(address(clearingHouse));
        vault.seize(alice, router, address(usdc), 1_001);
        stdstore.target(address(clearingHouse)).sig("pendingTradeFees(address,address)").with_key(router)
            .with_key(address(usdc)).checked_write(uint256(1));
        stdstore.target(address(clearingHouse)).sig("pendingLiqPenalties(address,address)").with_key(router)
            .with_key(address(usdc)).checked_write(uint256(1_000));

        R66fOwnMessageToken(address(usdc)).setBlocked(address(insuranceFund), true);
        uint256 routerBalance = vault.balanceOf(router, address(usdc));
        vm.expectEmit(true, true, false, false, address(clearingHouse));
        emit ClearingHouse.FeeSweepFailed(router, address(usdc), true, 1_000, "");
        clearingHouse.sweepFees(router, address(usdc));
        assertEq(clearingHouse.pendingTradeFees(router, address(usdc)), 0, "trade ledger swept");
        assertEq(clearingHouse.pendingLiqPenalties(router, address(usdc)), 1_000, "penalty ledger stays booked");
        assertGe(vault.balanceOf(router, address(usdc)), 1_000, "and backed");
        assertLe(vault.balanceOf(router, address(usdc)), routerBalance, "nothing created");

        // once the fund accepts again, a later sweep sends it
        R66fOwnMessageToken(address(usdc)).setBlocked(address(insuranceFund), false);
        clearingHouse.sweepFees(router, address(usdc));
        assertEq(clearingHouse.pendingLiqPenalties(router, address(usdc)), 0, "swept later");
    }
}
