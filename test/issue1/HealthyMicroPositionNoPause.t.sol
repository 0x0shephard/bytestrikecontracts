// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {vAMM} from "../../src/vAMM.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

// Regression: the vault used to wipe the ledger out after any ordinary debit that left it below 1e-4
// of a whole token behind open interest. A healthy, unliquidatable micro-position (margin below that
// bound, minPositionSize 0) then paused every deposit in the quote token on its own trade-fee sweep,
// and its owner re-paused them after each admin reopen with a 1-wei withdrawal. An ordinary debit now
// never wipes the ledger out; only a liquidation shortfall reaching socializeLoss does.
contract HealthyMicroPositionNoPauseTest is BaseTest {
    bytes32 internal constant MARKET6 = keccak256("ETH-USDC6-MICRO");

    address internal attacker;
    MockERC20 internal usdc6;

    function setUp() public override {
        super.setUp();
        attacker = makeAddr("attacker");

        vm.startPrank(admin);
        usdc6 = new MockERC20("USDC6", "USDC6", 6);
        oracle.setSymbolPrice("USDC6", 1e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc6),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 1_000_000_000e6,
                accountCap: 1_000_000_000e6,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC6"
            })
        );
        InsuranceFund fund6 = new InsuranceFund(address(usdc6), address(clearingHouse));
        FeeRouter router6 = new FeeRouter(address(usdc6), address(fund6), treasury, address(clearingHouse), 5000, 3000);
        fund6.setFeeRouter(address(router6), true);
        fund6.setAuthorized(address(clearingHouse), true);

        MockOracle mkOracle = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(mkOracle),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        vAMM mkVamm = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        mkVamm.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: MARKET6,
                vamm: address(mkVamm),
                oracle: address(mkOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc6),
                baseUnit: 1e6,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(router6),
                insuranceFund: address(fund6)
            })
        );
        clearingHouse.setRiskParams(
            MARKET6, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
    }

    function _deposit(address token, address who, uint256 amt) internal {
        MockERC20(token).mint(who, amt);
        vm.startPrank(who);
        MockERC20(token).approve(address(vault), amt);
        clearingHouse.deposit(token, amt);
        vm.stopPrank();
    }

    function _assertOpen(address token) internal view {
        assertFalse(vault.wipedOut(token), "wipedOut set");
        assertFalse(vault.isDepositPaused(token), "deposits paused");
    }

    function _assertDepositAccepted(address token, address who, uint256 amt) internal {
        uint256 before = vault.balanceOf(who, token);
        _deposit(token, who, amt);
        assertEq(vault.balanceOf(who, token), before + amt, "deposit not credited");
    }

    /// @dev The auditors' PoC, inverted: the healthy micro-position and the 1-wei withdrawal after a
    ///      reopen leave deposits open.
    function test_HealthyMicroPositionDoesNotPauseDeposits() public {
        assertEq(vault.totalBalances(address(usdc)), 0, "vault not empty at start");
        _assertOpen(address(usdc));

        // 0.00005 USDC (below the 1e-4 token bound) and a tiny healthy long
        uint256 dustDeposit = 5e13;
        uint128 microSize = 1e11;
        fundAndDeposit(attacker, dustDeposit);
        vm.prank(attacker);
        clearingHouse.openPosition(ETH_PERP, true, microSize, 0, block.timestamp);

        assertEq(clearingHouse.getPosition(attacker, ETH_PERP).size, int256(uint256(microSize)), "position not open");
        assertFalse(clearingHouse.isLiquidatable(attacker, ETH_PERP), "healthy position read liquidatable");
        assertTrue(clearingHouse.hasOpenInterest(address(usdc)), "no open interest");
        assertLt(vault.totalBalances(address(usdc)), 1e14, "ledger not below the dust bound");
        // The trade-fee sweep left the attacker's balance behind the position: no wipe-out
        _assertOpen(address(usdc));

        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.NotLiquidatable.selector);
        clearingHouse.liquidate(attacker, ETH_PERP, microSize, 0);

        // Honest depositors are admitted
        _assertDepositAccepted(address(usdc), bob, 10_000e18);
        vm.prank(bob);
        clearingHouse.withdraw(address(usdc), 10_000e18);

        // The PoC's admin reopen (a no-op now) and the attacker's 1-wei withdrawal
        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        vm.prank(attacker);
        clearingHouse.withdraw(address(usdc), 1);
        _assertOpen(address(usdc));

        // Repeated 1-wei withdrawals do not pause deposits either
        for (uint256 i; i < 5; ++i) {
            vm.prank(attacker);
            clearingHouse.withdraw(address(usdc), 1);
            _assertOpen(address(usdc));
        }
        _assertDepositAccepted(address(usdc), bob, 10_000e18);
    }

    /// @dev The same on a 6-decimal quote token (dust bound 100 units).
    function test_HealthyMicroPositionDoesNotPauseDeposits6Dec() public {
        _deposit(address(usdc6), attacker, 50);
        vm.prank(attacker);
        clearingHouse.openPosition(MARKET6, true, 1e11, 0, block.timestamp);
        assertFalse(clearingHouse.isLiquidatable(attacker, MARKET6), "healthy position read liquidatable");
        assertTrue(clearingHouse.hasOpenInterest(address(usdc6)), "no open interest");
        assertLt(vault.totalBalances(address(usdc6)), 100, "ledger not below the dust bound");
        _assertOpen(address(usdc6));

        uint256 freeBal = vault.balanceOf(attacker, address(usdc6));
        for (uint256 i; i < 5 && freeBal > 1; ++i) {
            vm.prank(attacker);
            try clearingHouse.withdraw(address(usdc6), 1) {} catch { break; }
            _assertOpen(address(usdc6));
        }
        _assertDepositAccepted(address(usdc6), bob, 10_000e6);
    }

    /// @dev Random healthy micro-positions and withdrawals of free collateral on a fresh ledger (18 or
    ///      6 decimals) never pause deposits, and a deposit is credited at the end.
    function testFuzz_HealthyMicroPositionsNeverPause(uint256 seed, bool sixDec) public {
        address token = sixDec ? address(usdc6) : address(usdc);
        bytes32 marketId = sixDec ? MARKET6 : ETH_PERP;
        uint256 unit = sixDec ? 1e6 : 1e18;
        // value-wei per token unit at par
        uint256 unitValue = 1e18 / unit;
        address[3] memory who = [attacker, makeAddr("micro2"), makeAddr("micro3")];
        bool opened;

        for (uint256 k; k < 12; ++k) {
            uint256 r = uint256(keccak256(abi.encode(seed, k)));
            address u = who[r % 3];
            uint256 op = (r >> 8) % 3;
            if (op == 0) {
                // Deposit up to 10x the dust bound
                uint256 amt = (r >> 16) % (unit / 1e3) + 1;
                _deposit(token, u, amt);
            } else if (op == 1) {
                // Open a micro-position sized to the account's balance (IMR 5% at ~2,000)
                uint256 bal = vault.balanceOf(u, token);
                uint256 cap = bal * unitValue / 200;
                if (cap == 0) continue;
                uint128 size = uint128((r >> 16) % cap + 1);
                bool isLong = (r >> 200) % 2 == 0;
                vm.prank(u);
                try clearingHouse.openPosition(marketId, isLong, size, 0, block.timestamp) {
                    opened = true;
                } catch {}
            } else {
                // Withdraw part or all of what the account may take out
                uint256 bal = vault.balanceOf(u, token);
                if (bal == 0) continue;
                uint256 amt = (r >> 16) % 2 == 0 ? (r >> 24) % bal + 1 : bal;
                for (uint256 tries; tries < 3 && amt != 0; ++tries) {
                    vm.prank(u);
                    try clearingHouse.withdraw(token, amt) {
                        break;
                    } catch {
                        amt /= 4;
                    }
                }
            }
            _assertOpen(token);
        }
        // Every open position is healthy (nothing moved the price)
        for (uint256 i; i < 3; ++i) {
            if (clearingHouse.getPosition(who[i], marketId).size != 0) {
                assertFalse(clearingHouse.isLiquidatable(who[i], marketId), "fixture: position liquidatable");
            }
        }
        if (opened) assertTrue(clearingHouse.hasOpenInterest(token), "fixture: no open interest");
        _assertDepositAccepted(token, bob, 1_000 * unit);
    }
}
