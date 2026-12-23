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
import {Calculations} from "../src/Libraries/Calculations.sol";

/// @notice The keeper/protocol split of the penalty is carried across the episode.
contract Round38Finding74Test is Test {
    MockERC20 internal quote;
    MockERC20 internal weth;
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
    address internal keeper = makeAddr("keeper");

    bytes32 internal constant MARKET_A = keccak256("MKT-A");

    function setUp() public {
        vm.startPrank(admin);
        quote = new MockERC20("Two Decimal USD", "USD2", 2);
        weth = new MockERC20("Base", "BASE", 18);
        oracle = new MockOracle(100e18, 18);
        oracle.setSymbolPrice("USD2", 1e18);

        vault = new CollateralVault();
        vault.setOracle(address(oracle));
        registry = new MarketRegistry();
        oracle.setMarketRegistry(address(registry));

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

        insuranceFund = new InsuranceFund(address(quote), address(ch));
        feeRouter = new FeeRouter(address(quote), address(insuranceFund), treasury, address(ch), 5000, 5000);
        insuranceFund.setFeeRouter(address(feeRouter), true);
        vault.setClearinghouse(address(ch));
        registry.setClearingHouse(address(ch));

        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(quote),
                baseUnit: 100,
                haircutBps: 0,
                liqIncentiveBps: 250,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USD2"
            })
        );

        vAMM vImpl = new vAMM();
        vamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(vImpl),
                    abi.encodeWithSelector(
                        vAMM.initialize.selector,
                        address(ch),
                        address(oracle),
                        100e18,
                        100_000e18,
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
                marketId: MARKET_A,
                vamm: address(vamm),
                oracle: address(oracle),
                baseAsset: address(weth),
                quoteToken: address(quote),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        ch.setRiskParams(MARKET_A, 1000, 500, 250, 1000e18, 0, 0);
        ch.setWhitelistedLiquidator(keeper, true);
        vm.stopPrank();

        _deposit(bob, 500_000 * 100);
    }

    function _deposit(address user, uint256 amt) internal {
        quote.mint(user, amt);
        vm.startPrank(user);
        quote.approve(address(vault), amt);
        ch.deposit(address(quote), amt);
        vm.stopPrank();
    }

    function test_SplitLiquidationKeepsProtocolShare() public {
        _deposit(alice, 2_000 * 100);
        uint256 nowTs = vm.getBlockTimestamp();
        vm.startPrank(alice);
        ch.openPosition(MARKET_A, true, 100e18, 0, nowTs);
        uint256 keepUnits = (ch._totalReservedMargin(alice) + 1e16 - 1) / 1e16;
        ch.withdraw(address(quote), vault.balanceOf(alice, address(quote)) - keepUnits);
        vm.stopPrank();

        // Move mark and index to $94.50 so Alice is liquidatable
        (uint256 x, uint256 y) = vamm.getReserves();
        uint256 xTarget = Calculations.sqrt(Calculations.mulDiv(x, y, 945) * 10);
        vm.prank(bob);
        ch.openPosition(MARKET_A, false, uint128(xTarget - x), 0, nowTs);
        oracle.setPrice(94.5e18);
        assertTrue(ch.isLiquidatable(alice, MARKET_A));

        // Chunk size yielding exactly 1 raw quote unit ($0.01) of penalty at $94.50 and 250 bps
        uint128 chunk = 4_232_804_232_804_232;
        uint256 snap = vm.snapshotState();

        // Baseline: single partial liquidation of 20 chunks splits 50/50 (10 keeper, 10 protocol)
        vm.prank(keeper);
        ch.liquidate(alice, MARKET_A, chunk * 20, 0);
        assertEq(vault.balanceOf(keeper, address(quote)), 10);
        assertEq(ch.liquidationPenaltyOwedUnits(alice, MARKET_A), 10);

        // Split into 20 calls of one chunk each: the protocol still gets its half of the episode
        vm.revertToState(snap);
        vm.startPrank(keeper);
        for (uint256 i = 0; i < 20; i++) {
            ch.liquidate(alice, MARKET_A, chunk, 0);
        }
        vm.stopPrank();

        uint256 keeperUnits = vault.balanceOf(keeper, address(quote));
        uint256 protocolUnits = ch.liquidationPenaltyOwedUnits(alice, MARKET_A)
            + vault.balanceOf(address(feeRouter), address(quote)) + quote.balanceOf(address(feeRouter))
            + quote.balanceOf(address(insuranceFund)) + quote.balanceOf(treasury);
        assertEq(keeperUnits + protocolUnits, 20, "penalty units lost");
        assertGe(protocolUnits, 10, "protocol share diverted");
        assertLe(keeperUnits, 10, "keeper took more than half");
    }
}
