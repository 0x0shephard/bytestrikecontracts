// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {BaseTest} from "./BaseTest.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MockERC20} from "script/MockERC20.sol";
import {MockOracle} from "test/mocks/MockOracle.sol";
import {CollateralVault} from "src/CollateralVault.sol";
import {MarketRegistry} from "src/MarketRegistry.sol";
import {ClearingHouse} from "src/ClearingHouse.sol";
import {ClearingHouseLogic} from "src/ClearingHouseLogic.sol";
import {ClearingHouseFunding} from "src/ClearingHouseFunding.sol";
import {vAMM} from "src/vAMM.sol";
import {FeeRouter} from "src/FeeRouter.sol";
import {InsuranceFund} from "src/InsuranceFund.sol";
import {IMarketRegistry} from "src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "src/Interfaces/ICollateralVault.sol";
import {Calculations} from "src/Libraries/Calculations.sol";

/// @notice Audit finding 24, round 38: depositMargin on an underbacked account and the lock in
///         removeMargin.
contract Round38Finding24Test is BaseTest {
    function _setHaircut(uint16 bps) internal {
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = bps;
        vm.prank(admin);
        vault.setCollateralParams(address(usdc), cfg);
    }

    function _free(address user) internal view returns (uint256) {
        uint256 bal = vault.balanceOf(user, address(usdc));
        uint256 reserved = clearingHouse._totalReservedMargin(user);
        return bal > reserved ? bal - reserved : 0;
    }

    /// @dev Alice holds a 1 ETH long with no free collateral: balance == reserved margin.
    function _fullyAllocatedLong() internal {
        fundAndDeposit(alice, 1_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, vm.getBlockTimestamp());
        clearingHouse.withdraw(address(usdc), _free(alice));
        vm.stopPrank();
        assertEq(_free(alice), 0);
    }

    /// A top-up on an underbacked account rebases the stale nominal margin to its backing first, so
    /// collateral added later is free again instead of filling a phantom reserve gap.
    function test_TopUpOnUnderbackedAccountLeavesLaterCollateralFree() public {
        _fullyAllocatedLong();
        uint256 marginBefore = clearingHouse.getPosition(alice, ETH_PERP).margin;

        // The balance backs only 60% of the reserved margin
        _setHaircut(4_000);
        usdc.mint(alice, 100e18);
        vm.startPrank(alice);
        usdc.approve(address(vault), type(uint256).max);
        clearingHouse.depositMargin(ETH_PERP, 30e18);
        vm.stopPrank();

        // The margin was rebased to 60% before the top-up's value (60% of 30) was added
        uint256 marginAfter = clearingHouse.getPosition(alice, ETH_PERP).margin;
        assertApproxEqAbs(marginAfter, marginBefore * 6 / 10 + 18e18, 2);
        assertEq(clearingHouse._totalReservedMargin(alice), marginAfter);
        (uint256 locked,) = clearingHouse.marginLocks(alice, ETH_PERP);
        assertEq(locked, 18e18);

        // Backing restored: what the haircut took is free collateral again and can be withdrawn
        _setHaircut(0);
        uint256 free = _free(alice);
        assertGt(free, marginBefore * 4 / 10);
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), free);
    }

    /// A rebase scales the depositMargin lock with the margin and never leaves it above the margin.
    function test_RebaseScalesLockWithMargin() public {
        fundAndDeposit(alice, 1_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, vm.getBlockTimestamp());
        // Index dips: a shortfall opens and a top-up is locked
        oracle.setPrice(1_960e18);
        vm.startPrank(alice);
        usdc.approve(address(vault), type(uint256).max);
        usdc.mint(alice, 100e18);
        clearingHouse.depositMargin(ETH_PERP, 30e18);
        clearingHouse.withdraw(address(usdc), _free(alice));
        vm.stopPrank();
        (uint256 lockedBefore,) = clearingHouse.marginLocks(alice, ETH_PERP);
        assertEq(lockedBefore, 30e18);

        _setHaircut(5_000);
        vm.prank(alice);
        clearingHouse.depositMargin(ETH_PERP, 2e18);
        (uint256 lockedAfter,) = clearingHouse.marginLocks(alice, ETH_PERP);
        // Half of the old lock plus the new top-up's value (half of 2)
        assertApproxEqAbs(lockedAfter, 15e18 + 1e18, 1);
        assertLe(lockedAfter, clearingHouse.getPosition(alice, ETH_PERP).margin);
    }

    /// removeMargin scales the lock by the account's backing ratio, as it scales the margin left.
    function test_RemoveMarginScalesLockOnUnderbackedAccount() public {
        fundAndDeposit(alice, 1_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, vm.getBlockTimestamp());

        // Index dips: lock 30 through depositMargin
        oracle.setPrice(1_960e18);
        vm.startPrank(alice);
        usdc.approve(address(vault), type(uint256).max);
        usdc.mint(alice, 100e18);
        clearingHouse.depositMargin(ETH_PERP, 30e18);
        vm.stopPrank();

        // Index back; 40 of unlocked margin on top, then no free collateral
        oracle.setPrice(2_000e18);
        vm.startPrank(alice);
        clearingHouse.addMargin(ETH_PERP, 40e18);
        clearingHouse.withdraw(address(usdc), _free(alice));
        vm.stopPrank();

        // 75% backing: margin ~170 backs ~127.5, of which the lock's share is 22.5 and the unlocked
        // backed excess above the ~100 initial margin is a few units
        _setHaircut(2_500);
        vm.prank(alice);
        clearingHouse.removeMargin(ETH_PERP, 1e18);
    }
}

/// @notice Audit finding 24, round 38: depositMargin pays the position's funding debt first.
/// @dev Setup from the auditor's proof of concept: an above-initial-margin position on market A
///      carries a one-unit holding-fee debt that its balance cannot pay, because every unit of it is
///      held by owed penalty shares, while the vault's deposits are paused.
contract Round38Finding24DebtTest is Test {
    MockERC20 internal usdc;
    MockERC20 internal base;
    MockOracle internal oracleA;
    MockOracle internal oracleB;
    MockOracle internal oracleC;
    CollateralVault internal vault;
    MarketRegistry internal registry;
    ClearingHouse internal ch;
    vAMM internal vammA;
    vAMM internal vammB;
    vAMM internal vammC;
    FeeRouter internal feeRouter;
    InsuranceFund internal insuranceFund;

    address internal admin = makeAddr("admin");
    address internal treasury = makeAddr("treasury");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal keeper = makeAddr("keeper");

    bytes32 internal constant MARKET_A = keccak256("MKT-A");
    bytes32 internal constant MARKET_B = keccak256("MKT-B");
    bytes32 internal constant MARKET_C = keccak256("MKT-C");

    function setUp() public {
        vm.startPrank(admin);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        base = new MockERC20("Base", "BASE", 18);
        oracleA = new MockOracle(100e18, 18);
        oracleB = new MockOracle(100e18, 18);
        oracleC = new MockOracle(100e18, 18);
        oracleA.setSymbolPrice("USDC", 1e18);

        vault = new CollateralVault();
        vault.setOracle(address(oracleA));
        registry = new MarketRegistry();
        oracleA.setMarketRegistry(address(registry));
        oracleB.setMarketRegistry(address(registry));
        oracleC.setMarketRegistry(address(registry));

        ClearingHouseLogic logic = new ClearingHouseLogic();
        ClearingHouse impl = new ClearingHouse(address(logic), address(new ClearingHouseFunding()));
        ch = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(impl),
                    abi.encodeWithSelector(ClearingHouse.initialize.selector, address(vault), address(registry), admin)
                )
            )
        );

        insuranceFund = new InsuranceFund(address(usdc), address(ch));
        feeRouter = new FeeRouter(address(usdc), address(insuranceFund), treasury, address(ch), 5000, 5000);
        insuranceFund.setFeeRouter(address(feeRouter), true);
        insuranceFund.setAuthorized(address(ch), true);
        vault.setClearinghouse(address(ch));
        registry.setClearingHouse(address(ch));

        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 250,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC"
            })
        );

        vammA = _addMarket(MARKET_A, oracleA, 250);
        vammB = _addMarket(MARKET_B, oracleB, 250);
        vammC = _addMarket(MARKET_C, oracleC, 0);

        ch.setWhitelistedLiquidator(keeper, true);
        vm.stopPrank();

        _deposit(bob, 5_000_000e6);
    }

    function _addMarket(bytes32 id, MockOracle idxOracle, uint256 liqPenaltyBps) internal returns (vAMM v) {
        vAMM vImpl = new vAMM();
        v = vAMM(
            address(
                new ERC1967Proxy(
                    address(vImpl),
                    abi.encodeWithSelector(
                        vAMM.initialize.selector,
                        address(ch),
                        address(idxOracle),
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
        v.setRegistry(address(registry));
        registry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: id,
                vamm: address(v),
                oracle: address(idxOracle),
                baseAsset: address(base),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        ch.setRiskParams(id, 1000, 500, liqPenaltyBps, 0, 0, 0);
    }

    function _deposit(address user, uint256 amt) internal {
        usdc.mint(user, amt);
        vm.startPrank(user);
        usdc.approve(address(vault), amt);
        ch.deposit(address(usdc), amt);
        vm.stopPrank();
    }

    function _moveMarkTo(bytes32 id, vAMM v, uint256 targetPriceX18) internal {
        (uint256 x, uint256 y) = v.getReserves();
        uint256 xTarget = Calculations.sqrt(Calculations.mulDiv(x, y, targetPriceX18) * 1e18);
        if (xTarget == x) return;
        bool isLong = xTarget < x;
        uint128 qty = uint128(isLong ? x - xTarget : xTarget - x);
        vm.prank(bob);
        ch.openPosition(id, isLong, qty, 0, vm.getBlockTimestamp());
    }

    /// @dev Builds the encumbered state; returns the owed units and the balance.
    function _encumber() internal returns (uint256 owed, uint256 bal) {
        uint256 t = vm.getBlockTimestamp();
        _deposit(alice, 4_000e6);
        vm.startPrank(alice);
        ch.openPosition(MARKET_A, true, 10e18, 0, t);
        ch.addMargin(MARKET_A, 20e18);
        ch.openPosition(MARKET_B, true, 200e18, 0, t);
        ch.openPosition(MARKET_C, true, 100e18, 0, t);
        uint256 keepUnits = (ch._totalReservedMargin(alice) + 1e12 - 1) / 1e12;
        ch.withdraw(address(usdc), vault.balanceOf(alice, address(usdc)) - keepUnits);
        vm.stopPrank();

        _moveMarkTo(MARKET_B, vammB, 93e18);
        oracleB.setPrice(93e18);
        vm.prank(keeper);
        ch.liquidate(alice, MARKET_B, 199e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        owed = ch.liquidationPenaltyOwedUnits(alice, MARKET_B);

        uint256 balAfterB = vault.balanceOf(alice, address(usdc));
        uint256 entryC = ch.getPosition(alice, MARKET_C).entryPriceX18;
        uint256 targetLossX18 = (balAfterB - owed + 2e6) * 1e12;
        uint256 targetPxC = entryC - targetLossX18 / 100;
        _moveMarkTo(MARKET_C, vammC, targetPxC);
        oracleC.setPrice(targetPxC);
        vm.prank(keeper);
        ch.liquidate(alice, MARKET_C, 100e18, 0);
        vm.roll(vm.getBlockNumber() + 1);

        _moveMarkTo(MARKET_B, vammB, 100e18);
        oracleB.setPrice(vammB.getMarkPrice());
        oracleA.setPrice(101e18);

        bal = vault.balanceOf(alice, address(usdc));
        assertLe(bal, owed);
        assertGt(bal * 1e12, ch._totalReservedMargin(alice));

        vm.startPrank(admin);
        vault.setPause(address(usdc), true, false);
        ch.setHoldingFeeRate(MARKET_A, 100);
        vm.stopPrank();

        vm.warp(t + 2);
        ch.settleFunding(MARKET_A, alice);
        uint256 debt = ch.getPosition(alice, MARKET_A).fundingDebt;
        assertGt(debt, 0);
        assertLe(debt, 1e12);
        assertTrue(ch.isLiquidatable(alice, MARKET_A));

        usdc.mint(alice, 20e6);
        vm.prank(alice);
        usdc.approve(address(vault), 20e6);
    }

    /// A one-unit top-up pays the one-unit debt: the position is no longer liquidatable.
    function test_DepositMarginPaysDebtFirst() public {
        _encumber();
        vm.prank(alice);
        ch.depositMargin(MARKET_A, 1);
        assertEq(ch.getPosition(alice, MARKET_A).fundingDebt, 0);
        assertFalse(ch.isLiquidatable(alice, MARKET_A));
    }

    /// The debt is paid in storage within depositMargin: the paid unit is booked for the insurance
    /// fund (a holding-fee debt) in the same call, and the deposited unit adds no margin.
    function test_DepositMarginSettlesDebtInStorage() public {
        _encumber();
        uint256 marginBefore = ch.getPosition(alice, MARKET_A).margin;
        uint256 surplusBefore = ch.fundingSurplus(MARKET_A) + ch.fundingPot(MARKET_A);
        vm.prank(alice);
        ch.depositMargin(MARKET_A, 1);
        assertEq(ch.getPosition(alice, MARKET_A).fundingDebt, 0);
        assertEq(ch.getPosition(alice, MARKET_A).fundingDebtSurplus, 0);
        assertEq(ch.fundingSurplus(MARKET_A) + ch.fundingPot(MARKET_A), surplusBefore + 1);
        assertEq(ch.getPosition(alice, MARKET_A).margin, marginBefore);
    }

    /// What a top-up adds beyond the debt is still bounded by the initial margin.
    function test_RemainderAboveDebtStillBounded() public {
        _encumber();
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.ExceedsMarginTopUp.selector);
        ch.depositMargin(MARKET_A, 10e6);
    }
}
