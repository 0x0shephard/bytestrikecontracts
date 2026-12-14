// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "test/BaseTest.sol";
import {MockERC20} from "script/MockERC20.sol";
import {MockOracle} from "test/mocks/MockOracle.sol";
import {CollateralVault} from "src/CollateralVault.sol";
import {MarketRegistry} from "src/MarketRegistry.sol";
import {ClearingHouse} from "src/ClearingHouse.sol";
import {ClearingHouseFunding} from "src/ClearingHouseFunding.sol";
import {ClearingHouseLogic} from "src/ClearingHouseLogic.sol";
import {vAMM} from "src/vAMM.sol";
import {FeeRouter} from "src/FeeRouter.sol";
import {InsuranceFund} from "src/InsuranceFund.sol";
import {ICollateralVault} from "src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @dev Burns an extra 2% from the sender on every transfer; the recipient gets the full amount.
contract Rescan66SurchargeToken is MockERC20 {
    constructor() MockERC20("Surcharge USD", "USDC", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (from != address(0) && to != address(0)) super._update(from, address(0), value * 2 / 100);
    }
}

/// @notice Finding 66: a withdrawal is checked against reserved margin on the balance the vault
///         leaves, which includes a sender-side surcharge debited from the account.
contract AuditFixesPart2Rescan66WithdrawTest is BaseTest {
    uint256 internal constant U = 1e6;

    function setUp() public override {
        admin = makeAddr("admin");
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");
        vm.startPrank(admin);
        usdc = new Rescan66SurchargeToken();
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
            ETH_PERP, address(vamm), address(oracle), address(weth), address(usdc), U,
            TRADE_FEE_BPS, address(feeRouter), address(insuranceFund)
        ));
        clearingHouse.setRiskParams(
            ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS,
            PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
    }

    function _deposit(address user, uint256 amount) internal {
        usdc.mint(user, amount * 102 / 100);
        vm.startPrank(user);
        usdc.approve(address(vault), type(uint256).max);
        clearingHouse.deposit(address(usdc), amount);
        vm.stopPrank();
    }

    /// @dev Whether the vault debits a sender-side surcharge from the withdrawing account.
    function _vaultDebitsSurcharge() internal returns (bool debits) {
        uint256 snap = vm.snapshotState();
        _deposit(bob, 100 * U);
        vm.prank(bob);
        clearingHouse.withdraw(address(usdc), 50 * U);
        debits = vault.balanceOf(bob, address(usdc)) == 49 * U;
        vm.revertToState(snap);
    }

    function test_WithdrawalCannotLeaveTheBalanceUnderReservedMargin() public {
        bob = makeAddr("bob");
        // The vault debits the surcharge from the withdrawing account.
        assertTrue(_vaultDebitsSurcharge(), "vault does not debit the surcharge");
        _deposit(alice, 10_000 * U);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        uint256 reservedUnits = (reserved + 1e12 - 1) / 1e12;
        uint256 balance = vault.balanceOf(alice, address(usdc));

        // Withdrawing everything above reserved margin would leave the balance under it once the
        // 2% surcharge is debited as well.
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.InsufficientQuoteCollateral.selector);
        clearingHouse.withdraw(address(usdc), balance - reservedUnits);

        // An amount that leaves room for its surcharge goes through, and reserved margin stays backed.
        uint256 amount = (balance - reservedUnits) * 100 / 102;
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), amount);
        assertGe(
            vault.getTokenValueX18(address(usdc), vault.balanceOf(alice, address(usdc))),
            reserved,
            "balance under reserved margin"
        );
        assertEq(usdc.balanceOf(address(vault)), vault.balanceOf(alice, address(usdc)) + vault.balanceOf(address(feeRouter), address(usdc)));
    }
}
