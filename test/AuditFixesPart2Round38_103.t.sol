// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";

/// @notice Audit finding 103, round 38: validation on administrative setters and oracle reads.
contract Round38Finding103Test is BaseTest {
    /// 1. A pause of an unregistered token is refused instead of reporting a pause that is not there.
    function test_SetPauseRequiresRegisteredToken() public {
        vm.prank(admin);
        vm.expectRevert(bytes("CV: not registered"));
        vault.setPause(address(weth), true, true);
    }

    /// 2. A token's oracle symbol cannot be empty, and a new or changed symbol must be priced; an
    ///    update that keeps the symbol passes while its feed is down.
    function test_OracleSymbolValidated() public {
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.oracleSymbol = "";
        vm.prank(admin);
        vm.expectRevert(bytes("CV: no oracle symbol"));
        vault.setCollateralParams(address(usdc), cfg);

        oracle.setPrice(0);
        cfg.oracleSymbol = "UNPRICED";
        vm.prank(admin);
        vm.expectRevert(bytes("CV: oracle price 0"));
        vault.setCollateralParams(address(usdc), cfg);

        oracle.setSymbolPrice("USDC", 0);
        cfg.oracleSymbol = "USDC";
        cfg.enabled = false;
        vm.prank(admin);
        vault.setCollateralParams(address(usdc), cfg);
        assertFalse(vault.isEnabled(address(usdc)));
    }

    /// 3. A router and a fund must route the same quote token.
    function test_RouterAndFundTokensMatch() public {
        InsuranceFund wethFund = new InsuranceFund(address(weth), address(clearingHouse));
        vm.expectRevert(bytes("FR: fund token mismatch"));
        new FeeRouter(address(usdc), address(wethFund), treasury, address(clearingHouse), 0, 0);

        FeeRouter unused = new FeeRouter(address(usdc), address(insuranceFund), treasury, address(clearingHouse), 0, 0);
        vm.expectRevert(bytes("FR: fund token mismatch"));
        unused.setInsuranceFund(address(wethFund));

        vm.expectRevert(bytes("IF: router token mismatch"));
        wethFund.setFeeRouter(address(unused), true);
    }

    /// 4 and 6. minTimeInterval is bounded by MAX_COMMIT_AGE and the commit-reveal delay cannot be 0.
    function test_CuOracleIntervalBounds() public {
        uint256 maxAge = 30 days;
        vm.expectRevert(CuOracle.InvalidInterval.selector);
        new CuOracle(address(this), maxAge + 1);
        CuOracle cu = new CuOracle(address(this), 60);
        vm.expectRevert(CuOracle.InvalidInterval.selector);
        cu.updateMinTimeInterval(maxAge + 1);
        cu.updateMinTimeInterval(maxAge);
        vm.expectRevert(CuOracle.InvalidInterval.selector);
        cu.updateCommitRevealDelay(0);
    }

    /// 5. A codeless oracle is refused, and the aggregate view skips an oracle without code instead
    ///    of reverting.
    function test_VaultOracleMustHaveCode() public {
        vm.prank(admin);
        vm.expectRevert(bytes("CV: oracle=0"));
        vault.setOracle(makeAddr("eoa"));

        fundAndDeposit(alice, 1_000e18);
        assertEq(vault.getAccountCollateralValueX18(alice), 1_000e18);
        vm.etch(address(oracle), "");
        assertEq(vault.getAccountCollateralValueX18(alice), 0);
    }
}
