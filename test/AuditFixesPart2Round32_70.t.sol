// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";

contract Round32SymbolOnlyOracle {
    mapping(bytes32 => uint256) internal px;

    function setPrice(string memory sym, uint256 p) external {
        px[keccak256(bytes(sym))] = p;
    }

    function getPrice(string memory sym) external view returns (uint256) {
        uint256 p = px[keccak256(bytes(sym))];
        require(p != 0, "no feed");
        return p;
    }
}

/// @notice Finding 70, round 32: CollateralVault.setOracle decides which tokens need a price from the
///         vault's ledger (totalBalances), so tokens sent to the vault outside deposit cannot block an
///         oracle migration, while a token the vault owes to a holder still must be priced.
contract AuditFixesPart2Round32_70Test is BaseTest {
    MockERC20 internal retired;
    Round32SymbolOnlyOracle internal first;
    Round32SymbolOnlyOracle internal second;

    function setUp() public override {
        super.setUp();
        retired = new MockERC20("Bridged USDC", "USDC.e", 18);
        vm.startPrank(admin);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(retired),
                baseUnit: 1e18,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDCE"
            })
        );
        vm.stopPrank();
        first = new Round32SymbolOnlyOracle();
        first.setPrice("USDC", 1e18);
        first.setPrice("ETH", 2_000e18);
        second = new Round32SymbolOnlyOracle();
        second.setPrice("USDC", 1e18);
        second.setPrice("ETH", 2_000e18);
    }

    function test_DonationDoesNotBlockOracleMigration() public {
        vm.prank(admin);
        vault.setOracle(address(first));

        // anyone sends tokens of the unheld registered token straight to the vault
        address donor = makeAddr("donor");
        retired.mint(donor, 1_000e18);
        vm.prank(donor);
        retired.transfer(address(vault), 1_000e18);
        assertEq(vault.totalBalances(address(retired)), 0);

        // the migration is still accepted: no holder needs the symbol
        vm.prank(admin);
        vault.setOracle(address(second));
        assertEq(address(vault.oracle()), address(second));
    }

    function test_CreditedBalanceStillNeedsAPrice() public {
        // a holder is credited the token through a deposit
        retired.mint(alice, 10e18);
        vm.startPrank(alice);
        retired.approve(address(vault), type(uint256).max);
        clearingHouse.deposit(address(retired), 10e18);
        vm.stopPrank();
        assertGt(vault.totalBalances(address(retired)), 0);

        vm.startPrank(admin);
        vm.expectRevert(bytes("CV: oracle cannot price"));
        vault.setOracle(address(second));
        second.setPrice("USDCE", 1e18);
        vault.setOracle(address(second));
        vm.stopPrank();
        assertEq(address(vault.oracle()), address(second));
    }

    function test_FullyWithdrawnTokenNoLongerNeedsAPrice() public {
        retired.mint(alice, 10e18);
        vm.startPrank(alice);
        retired.approve(address(vault), type(uint256).max);
        clearingHouse.deposit(address(retired), 10e18);
        clearingHouse.withdraw(address(retired), 10e18);
        vm.stopPrank();
        assertEq(vault.totalBalances(address(retired)), 0);
        // a leftover transfer to the vault does not count either
        retired.mint(address(vault), 1);

        vm.prank(admin);
        vault.setOracle(address(second));
        assertEq(address(vault.oracle()), address(second));
    }
}
