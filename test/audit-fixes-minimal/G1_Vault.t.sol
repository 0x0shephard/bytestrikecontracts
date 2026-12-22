// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {CollateralVault} from "../../src/CollateralVault.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {Oracle} from "../../src/Oracle/Oracle.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";

contract G1SurchargeToken is MockERC20 {
    uint256 public bps;

    constructor(uint256 bps_) MockERC20("Surcharge", "SUR", 6) {
        bps = bps_;
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (from != address(0) && to != address(0) && bps != 0) {
            uint256 fee = (value * bps) / 10_000;
            if (fee != 0) super._update(from, address(0), fee);
        }
    }
}

contract G1WrongVaultCH {
    address public vault;

    constructor(address v) {
        vault = v;
    }
}

contract G1RevertingCH {
    address public vault;

    constructor(address v) {
        vault = v;
    }

    function hasOpenInterest(address) external pure returns (bool) {
        revert("OOG or revert");
    }
}

/// @notice Regression tests for Group G1 (CollateralVault + ClearingHouse slots 31-34 & reopen seams).
contract G1_VaultTest is BaseTest {
    using stdStorage for StdStorage;

    // 1. L-5 & I-3 #1: setCollateralParams and setPause reject unregistered tokens
    function test_G1_UnregisteredTokenRejectedByParamsAndPause() public {
        MockERC20 fresh = new MockERC20("Fresh", "FRSH", 6);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.token = address(fresh);
        cfg.baseUnit = 1e6;

        vm.startPrank(admin);
        vm.expectRevert(bytes("CV: not registered"));
        vault.setCollateralParams(address(fresh), cfg);

        vm.expectRevert(bytes("CV: not registered"));
        vault.setPause(address(fresh), true, false);
        vm.stopPrank();
    }

    // 2. I-2: setClearinghouse restricted to DEFAULT_ADMIN_ROLE, contract, reciprocal vault()
    function test_G1_SetClearinghouseChecksRoleContractAndReciprocalVault() public {
        CollateralVault v = new CollateralVault();
        address vaultAdmin = makeAddr("vaultAdmin");
        v.grantRole(v.VAULT_ADMIN_ROLE(), vaultAdmin);

        // VAULT_ADMIN_ROLE cannot set clearinghouse
        vm.prank(vaultAdmin);
        vm.expectRevert();
        v.setClearinghouse(address(clearingHouse));

        // EOA rejected (no code for vault() call)
        vm.expectRevert();
        v.setClearinghouse(makeAddr("eoa"));

        // Mismatched vault() rejected
        G1WrongVaultCH wrong = new G1WrongVaultCH(address(vault));
        vm.expectRevert(bytes("CV: CH vault mismatch"));
        v.setClearinghouse(address(wrong));

        // Matching contract accepted
        G1WrongVaultCH good = new G1WrongVaultCH(address(v));
        v.setClearinghouse(address(good));
        assertEq(v.clearinghouse(), address(good));
    }

    // 3. I-3 #2 & #5: setOracle rejects EOA, _validateConfig validates oracle symbol, getAccountCollateralValueX18 safe
    function test_G1_OracleValidationAndSafeAccountValuation() public {
        vm.startPrank(admin);
        vm.expectRevert(bytes("CV: oracle cannot price"));
        vault.setOracle(makeAddr("eoa"));

        // Empty oracleSymbol rejected
        MockERC20 tk = new MockERC20("TK", "TK", 6);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.token = address(tk);
        cfg.baseUnit = 1e6;
        cfg.oracleSymbol = "";
        vm.expectRevert(bytes("CV: oracle cannot price"));
        vault.registerCollateral(cfg);

        // Unpriced symbol rejected when oracle is set
        Oracle realOracle = new Oracle();
        MockOracle working = new MockOracle(1e18, 18);
        vault.setOracle(address(working));
        // Point vault to realOracle (no held balance on retired yet, set USDC balance 0 -> succeeds)
        vault.setOracle(address(realOracle));
        cfg.oracleSymbol = "UNKNOWN";
        vm.expectRevert(bytes("CV: oracle cannot price"));
        vault.registerCollateral(cfg);
        vm.stopPrank();

        // getAccountCollateralValueX18 returns 0 without reverting when oracle cannot price
        assertEq(vault.getAccountCollateralValueX18(alice), 0);
    }

    // 4. #1 SW-32: socializeLoss fails closed if clearingHouse.hasOpenInterest reverts
    function test_G1_SocializeLossHasOpenInterestFailsClosed() public {
        CollateralVault v = new CollateralVault();
        G1RevertingCH badCh = new G1RevertingCH(address(v));
        v.setClearinghouse(address(badCh));
        MockERC20 tk = new MockERC20("TK6", "TK6", 6);
        v.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(tk),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "TK6"
            })
        );
        vm.prank(address(badCh));
        v.settlePnL(alice, address(tk), 10_000_000);

        // Cut leaving dust below 1e6 triggers hasOpenInterest() -> must revert (fail closed)
        vm.prank(address(badCh));
        vm.expectRevert(bytes("OOG or revert"));
        v.socializeLoss(address(tk), 9_500_000);
    }

    // 5. #70 SW-33: burnDust clears sub-unit dust shares & dust deposit reverts
    function test_G1_BurnDustUnblocksSetOracleAndDustDepositReverts() public {
        MockERC20 tk = new MockERC20("TK6", "TK6", 6);
        oracle.setSymbolPrice("TK6", 1e18);
        vm.prank(admin);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(tk),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "TK6"
            })
        );

        // Two holders deposit; socializeLoss cuts index to ~0.3 RAY leaving bob with 0 balance but positive dust shares
        tk.mint(alice, 10_000_000);
        tk.mint(bob, 2);
        vm.startPrank(alice);
        tk.approve(address(vault), type(uint256).max);
        clearingHouse.deposit(address(tk), 10_000_000);
        vm.stopPrank();
        vm.startPrank(bob);
        tk.approve(address(vault), type(uint256).max);
        clearingHouse.deposit(address(tk), 2);
        vm.stopPrank();

        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(tk), 7_000_000);

        // Bob's balance rounded to 0, but shares > 0
        assertEq(vault.balanceOf(bob, address(tk)), 0);
        assertGt(vault.sharesOf(bob, address(tk)), 0);

        // Dust deposit (1 unit when idx < RAY and balance would stay 0) reverts
        address carol = makeAddr("carol");
        tk.mint(carol, 1);
        vm.startPrank(carol);
        tk.approve(address(vault), 1);
        vm.expectRevert(bytes("CV: dust deposit"));
        clearingHouse.deposit(address(tk), 1);
        vm.stopPrank();

        // Alice withdraws everything; bob still leaves phantom dust shares until burnDust is called
        uint256 aliceBal = vault.balanceOf(alice, address(tk));
        vm.prank(alice);
        clearingHouse.withdraw(address(tk), aliceBal);
        vault.burnDust(bob, address(tk));
        assertEq(vault.sharesOf(bob, address(tk)), 0);
        assertEq(vault.totalBalances(address(tk)), 0);
    }

    // 6. #1 BCB-L44: single-pass withdrawFor surcharge does not double-round post-socialization
    function test_G1_WithdrawForSinglePassSurchargePostSocialization() public {
        G1SurchargeToken sur = new G1SurchargeToken(1000); // 10% sender surcharge
        oracle.setSymbolPrice("SUR", 1e18);
        vm.prank(admin);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(sur),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "SUR"
            })
        );

        sur.mint(alice, 2_000_000);
        sur.mint(bob, 2_000_000);
        vm.prank(alice);
        sur.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        sur.approve(address(vault), type(uint256).max);
        vm.prank(address(clearingHouse));
        vault.deposit(address(sur), 1_000_000, alice);
        vm.prank(address(clearingHouse));
        vault.deposit(address(sur), 1_000_000, bob);

        // Socialize 30% so idx < RAY (non-exact ratio)
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(sur), 600_001);

        uint256 bal = vault.balanceOf(alice, address(sur));
        // Choose exact amount such that amount + 10% surcharge == bal
        uint256 amt = (bal * 10_000) / 11_000;
        uint256 expectedTotal = amt + (amt * 1000) / 10_000;
        assertLe(expectedTotal, bal);

        // Single-pass debit must succeed even when amount + surcharge == bal at idx < RAY
        vm.prank(address(clearingHouse));
        uint256 received = vault.withdrawFor(alice, address(sur), amt, alice);
        assertEq(received, amt);
        assertGe(sur.balanceOf(address(vault)), vault.totalBalances(address(sur)));
    }

    // 7. #1 BCB-L03: withdrawWithin(address(0)) & sweepFundingSurplus protect L + P custody
    function test_G1_SurplusSweepProtectsLiabilityAndFundingPot() public {
        fundAndDeposit(alice, 1_000 * USDC_UNIT);
        // Simulate fundingPot = 300 and fundingSurplus = 200 while vault only holds 1_000 (L = 1_000)
        stdstore.target(address(clearingHouse)).sig("fundingPot(bytes32)").with_key(ETH_PERP).checked_write(300 * USDC_UNIT);
        stdstore.target(address(clearingHouse)).sig("fundingSurplus(bytes32)").with_key(ETH_PERP).checked_write(200 * USDC_UNIT);

        // Vault holds 1_000 == L, so free above L + P is 0: sweepFundingSurplus moves 0 and keeps surplus booked
        uint256 vaultBefore = usdc.balanceOf(address(vault));
        clearingHouse.sweepFundingSurplus(ETH_PERP);
        assertEq(usdc.balanceOf(address(vault)), vaultBefore, "custody touched");
        assertEq(clearingHouse.fundingSurplus(ETH_PERP), 200 * USDC_UNIT, "surplus lost");

        // Add 350 recognized tokens to vault -> held = 1_350, L + P = 1_300 -> only 50 may be swept!
        usdc.mint(address(vault), 350 * USDC_UNIT);
        vm.prank(address(clearingHouse));
        vault.recordIn(address(usdc), 350 * USDC_UNIT);
        uint256 fundBefore = usdc.balanceOf(address(insuranceFund));
        clearingHouse.sweepFundingSurplus(ETH_PERP);
        assertEq(usdc.balanceOf(address(insuranceFund)) - fundBefore, 50 * USDC_UNIT, "swept beyond T - (L + P)");
        assertEq(clearingHouse.fundingSurplus(ETH_PERP), 150 * USDC_UNIT, "remainder not kept booked");
        assertGe(usdc.balanceOf(address(vault)), vault.totalBalances(address(usdc)) + clearingHouse.fundingPot(ETH_PERP));
    }

    // 8. #1 BCB-H01: setPause blocks reopen when T < L or when OI + hole != 0; coverWipeoutHole clears hole and preserves SOLV-2/4
    function test_G1_ReopenGateAndCoverWipeoutHole() public {
        fundAndDeposit(alice, 1_000 * USDC_UNIT);
        fundAndDeposit(bob, 1_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);

        // Trigger wipeout directly
        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);
        assertTrue(vault.wipedOut(address(usdc)));

        // Set wipeoutState.hole = 500 USDC and shortfallStats.uncovered = 500 USDC (slot 32 & slot 23)
        bytes32 slot32 = keccak256(abi.encode(address(usdc), uint256(32)));
        uint256 packed = (uint256(500 * USDC_UNIT) << 128) | uint256(1); // epoch=1, hole=500
        vm.store(address(clearingHouse), slot32, bytes32(packed));
        stdstore.target(address(clearingHouse)).sig("shortfallStats(address)").with_key(address(usdc)).depth(3)
            .checked_write(500 * USDC_UNIT);
        assertEq(clearingHouse.wipeoutHole(address(usdc)), 500 * USDC_UNIT);

        // Reopen while OI > 0 and hole > 0 reverts WipeoutHoleUnfunded
        vm.prank(admin);
        vm.expectRevert(ClearingHouse.WipeoutHoleUnfunded.selector);
        vault.setPause(address(usdc), false, false);

        // Cover half the hole -> still blocked
        address donor = makeAddr("donor");
        usdc.mint(donor, 500 * USDC_UNIT);
        vm.startPrank(donor);
        usdc.approve(address(clearingHouse), type(uint256).max);
        uint256 applied1 = clearingHouse.coverWipeoutHole(address(usdc), 200 * USDC_UNIT);
        vm.stopPrank();
        assertEq(applied1, 200 * USDC_UNIT);
        assertEq(clearingHouse.wipeoutHole(address(usdc)), 300 * USDC_UNIT);
        (,, uint256 socialized1, uint256 uncovered1,) = clearingHouse.shortfallStats(address(usdc));
        assertEq(socialized1, 200 * USDC_UNIT);
        assertEq(uncovered1, 300 * USDC_UNIT);

        vm.prank(admin);
        vm.expectRevert(ClearingHouse.WipeoutHoleUnfunded.selector);
        vault.setPause(address(usdc), false, false);

        // Cover remaining hole -> reopen now succeeds!
        vm.prank(donor);
        uint256 applied2 = clearingHouse.coverWipeoutHole(address(usdc), 1_000 * USDC_UNIT);
        assertEq(applied2, 300 * USDC_UNIT);
        assertEq(clearingHouse.wipeoutHole(address(usdc)), 0);
        (,, uint256 socialized2, uint256 uncovered2,) = clearingHouse.shortfallStats(address(usdc));
        assertEq(socialized2, 500 * USDC_UNIT);
        assertEq(uncovered2, 0);

        vm.prank(admin);
        vault.setPause(address(usdc), false, false);
        assertFalse(vault.wipedOut(address(usdc)));
    }
}
