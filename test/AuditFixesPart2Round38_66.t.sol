// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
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
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";

/// @dev Flat sender surcharge `s` on every transfer, shortage reported with ERC20InsufficientBalance.
contract Round38_66FlatSurchargeToken is MockERC20 {
    uint256 public immutable flatSurcharge;
    uint256 public burned;

    constructor(uint256 s) MockERC20("FlatSurchargeUSD", "FSUSD", 6) {
        flatSurcharge = s;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 s = flatSurcharge;
            uint256 bal = balanceOf(from);
            if (bal < value + s) revert ERC20InsufficientBalance(from, bal, value + s);
            if (s > 0) {
                super._update(from, address(0), s);
                burned += s;
            }
        }
        super._update(from, to, value);
    }
}

/// @notice Under a quote token that takes a fee per transfer, booked fees and funding surplus leave
///         the vault only in the owner's sweeps: no other caller can burn them in dust transfers, and
///         a trade's own fee push books the fee instead of paying the flat fee on it.
contract Round38Finding66Test is Test {
    Round38_66FlatSurchargeToken internal token;
    MockOracle internal oracle;
    CollateralVault internal vault;
    MarketRegistry internal registry;
    ClearingHouse internal ch;
    vAMM internal vamm;
    FeeRouter internal feeRouter;
    InsuranceFund internal insuranceFund;

    address internal admin = makeAddr("admin");
    address internal treasury = makeAddr("treasury");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal griefer = makeAddr("griefer");

    bytes32 internal constant MARKET = keccak256("MKT-FS");
    uint256 internal constant SURCHARGE = 2;

    function setUp() public {
        vm.startPrank(admin);
        token = new Round38_66FlatSurchargeToken(SURCHARGE);
        MockERC20 baseAsset = new MockERC20("Base", "BASE", 18);
        oracle = new MockOracle(100e18, 18);
        oracle.setSymbolPrice("FSUSD", 1e18);

        vault = new CollateralVault();
        vault.setOracle(address(oracle));
        registry = new MarketRegistry();
        oracle.setMarketRegistry(address(registry));

        ClearingHouse impl = new ClearingHouse(address(new ClearingHouseLogic()), address(new ClearingHouseFunding()));
        ch = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(impl),
                    abi.encodeWithSelector(ClearingHouse.initialize.selector, address(vault), address(registry), admin)
                )
            )
        );

        insuranceFund = new InsuranceFund(address(token), address(ch));
        feeRouter = new FeeRouter(address(token), address(insuranceFund), treasury, address(ch), 5000, 5000);
        insuranceFund.setFeeRouter(address(feeRouter), true);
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
                oracleSymbol: "FSUSD"
            })
        );

        vamm = vAMM(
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
                marketId: MARKET,
                vamm: address(vamm),
                oracle: address(oracle),
                baseAsset: address(baseAsset),
                quoteToken: address(token),
                baseUnit: 1e18,
                feeBps: 10,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        ch.setRiskParams(MARKET, 1000, 500, 200, 0, 0, 0);
        vm.stopPrank();

        _deposit(alice, 500_000e6);
        _deposit(bob, 500_000e6);
    }

    function _deposit(address user, uint256 amt) internal {
        token.mint(user, amt + SURCHARGE);
        vm.startPrank(user);
        token.approve(address(vault), amt);
        ch.deposit(address(token), amt);
        vm.stopPrank();
    }

    function _pending() internal view returns (uint256) {
        return ch.pendingTradeFees(address(feeRouter), address(token));
    }

    /// A trade's own fee push would pay the flat fee on every trade: it books the fee instead.
    function test_TradePushBooksLossyFee() public {
        uint256 routerTokens = token.balanceOf(address(feeRouter));
        vm.prank(alice);
        ch.openPosition(MARKET, true, 1e18, 0, block.timestamp);
        assertGt(_pending(), 0, "fee booked, not pushed");
        assertEq(vault.balanceOf(address(feeRouter), address(token)), _pending(), "booked fee backed");
        assertEq(token.balanceOf(address(feeRouter)), routerTokens, "nothing moved to the router");
    }

    /// The auditor's dust-sweep cycle on booked fees: every non-owner sweep reverts and burns nothing;
    /// the owner sweeps once, paying the flat fee once.
    function test_NonOwnerFeeSweepCannotBurnFees() public {
        uint256 nowTs = block.timestamp;
        vm.prank(admin);
        ch.setHoldingFeeRate(MARKET, 1000);
        vm.prank(alice);
        ch.openPosition(MARKET, true, 1e18, 0, nowTs);

        uint256 burnedBefore = token.burned();
        for (uint256 i = 0; i < 10; i++) {
            uint256 target = _pending() + SURCHARGE + 1;
            while (_pending() < target) {
                nowTs += 1;
                vm.warp(nowTs);
                ch.settleFunding(MARKET, alice);
            }
            uint256 booked = _pending();
            vm.prank(griefer);
            vm.expectRevert(ClearingHouseFunding.LossySweepNotOwner.selector);
            ch.sweepFees(address(feeRouter), address(token));
            assertEq(_pending(), booked, "still booked");
        }
        assertEq(token.burned(), burnedBefore, "no surcharge burned by dust sweeps");

        uint256 booked = _pending();
        vm.prank(admin);
        ch.sweepFees(address(feeRouter), address(token));
        assertEq(_pending(), 0, "owner swept everything");
        // one transfer out of the vault, one pull into the fund
        assertEq(token.burned() - burnedBefore, 2 * SURCHARGE, "owner's sweep pays the flat fee once per leg");
        assertEq(
            token.balanceOf(address(feeRouter)) + insuranceFund.totalReceived(),
            booked - 2 * SURCHARGE,
            "protocol kept the rest"
        );
    }

    /// The auditor's dust-sweep cycle on funding surplus: non-owner sweeps revert; the owner sweeps.
    function test_NonOwnerSurplusSweepReverts() public {
        uint256 nowTs = block.timestamp;
        vm.prank(bob);
        ch.openPosition(MARKET, false, 0.005e18, 0, nowTs);
        vm.prank(alice);
        ch.openPosition(MARKET, true, 0.15e18, 0, nowTs);
        vm.prank(admin);
        oracle.setPrice(99.1e18);

        uint256 burnedBefore = token.burned();
        for (uint256 i = 0; i < 5; i++) {
            uint256 target = ch.fundingSurplus(MARKET) + SURCHARGE + 1;
            while (ch.fundingSurplus(MARKET) < target) {
                nowTs += 1;
                vm.warp(nowTs);
                ch.settleFunding(MARKET, alice);
            }
            uint256 surplus = ch.fundingSurplus(MARKET);
            vm.prank(griefer);
            vm.expectRevert(ClearingHouseFunding.LossySweepNotOwner.selector);
            ch.sweepFundingSurplus(MARKET);
            assertEq(ch.fundingSurplus(MARKET), surplus, "surplus still booked");
        }
        assertEq(token.burned(), burnedBefore, "no surcharge burned by dust sweeps");

        uint256 swept = ch.fundingSurplus(MARKET);
        vm.prank(admin);
        ch.sweepFundingSurplus(MARKET);
        assertEq(ch.fundingSurplus(MARKET), 0, "owner swept the surplus");
        assertEq(insuranceFund.totalReceived(), swept - SURCHARGE, "one flat fee for the whole surplus");
    }
}
