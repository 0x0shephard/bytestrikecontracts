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

/// @notice Finding 76: the market fee is charged on the quote the vAMM actually exchanged.
contract AuditFixesPart2Rescan76Test is BaseTest {
    uint256 internal constant U = 1e6;

    function setUp() public override {
        admin = makeAddr("admin");
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");
        vm.startPrank(admin);
        usdc = new MockERC20("USD Coin", "USDC", 6);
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

    /// @dev Finds a buy size whose quote is just above a fee-unit boundary (k * 1e15 quote at 10 bps
    ///      is k micro-USDC of fee) while the notional rebuilt from the truncated execution price is
    ///      at or below it.
    function _boundarySize() internal view returns (uint256 size, uint256 quote, uint256 k) {
        (uint256 x, uint256 y) = vamm.getReserves();
        for (k = 14_000_000; k < 14_100_000; ++k) {
            uint256 target = k * 1e15;
            uint256 base = target * x / (y + target);
            for (uint256 j = 0; j < 3; ++j) {
                size = base + j;
                quote = (size * y + (x - size) - 1) / (x - size);
                if (quote <= k * 1e15) continue;
                uint256 px = quote * 1e18 / size;
                uint256 rebuilt = (size * px + 1e18 - 1) / 1e18;
                if (rebuilt <= k * 1e15) return (size, quote, k);
            }
        }
        revert("no boundary fill found");
    }

    function test_MarketFeeIsChargedOnTheActualQuote() public {
        fundAndDeposit(alice, 100_000 * U);
        // An earlier trade leaves the reserves at ordinary, uneven values.
        bob = makeAddr("bob");
        fundAndDeposit(bob, 100_000 * U);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 1_234_567_891_234_567_891, 0, block.timestamp);
        (uint256 size, uint256 quote, uint256 k) = _boundarySize();

        uint256 before = usdc.balanceOf(address(feeRouter)) + usdc.balanceOf(address(insuranceFund));
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, uint128(size), 0, block.timestamp);
        uint256 feeUnits = usdc.balanceOf(address(feeRouter)) + usdc.balanceOf(address(insuranceFund)) - before;

        // 10 bps of the quote exchanged, rounded up to a token unit: one unit above the boundary.
        uint256 feeX18 = (quote * TRADE_FEE_BPS + 9_999) / 10_000;
        assertEq(feeUnits, (feeX18 + 1e12 - 1) / 1e12, "fee not charged on the actual quote");
        assertEq(feeUnits, k + 1, "fee below the unit its quote implies");
    }
}
