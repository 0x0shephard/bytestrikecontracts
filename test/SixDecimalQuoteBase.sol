// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice BaseTest plus a market quoted in a 6-decimal token (USDC6, $1, no haircut): 10% initial
///         and 5% maintenance margin, no liquidation penalty, `FEE6_BPS` trade fee.
abstract contract SixDecimalQuoteBase is BaseTest {
    bytes32 internal constant M6 = keccak256("ETH-USDC6");
    uint256 internal constant U6 = 1e6;
    uint256 internal constant UNIT6_X18 = 1e12;
    uint16 internal constant FEE6_BPS = 30;

    MockERC20 internal usdc6;
    MockOracle internal index6;
    vAMM internal vamm6;

    function setUp() public virtual override {
        super.setUp();
        vm.startPrank(admin);
        usdc6 = new MockERC20("USD Coin 6", "USDC6", 6);
        oracle.setSymbolPrice("USDC6", 1e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc6),
                baseUnit: U6,
                haircutBps: 0,
                liqIncentiveBps: 200,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC6"
            })
        );
        index6 = new MockOracle(INITIAL_ETH_PRICE, 18);
        index6.setMarketRegistry(address(marketRegistry));
        vamm6 = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (
                            address(clearingHouse),
                            address(index6),
                            INITIAL_ETH_PRICE,
                            INITIAL_BASE_RESERVE,
                            LIQUIDITY_INDEX,
                            VAMM_FEE_BPS,
                            FUNDING_MAX_BPS_PER_HOUR,
                            FUNDING_K
                        )
                    )
                )
            )
        );
        InsuranceFund fund6 = new InsuranceFund(address(usdc6), address(clearingHouse));
        FeeRouter router6 = new FeeRouter(address(usdc6), address(fund6), treasury, address(clearingHouse), 5_000, 5_000);
        fund6.setFeeRouter(address(router6), true);
        vamm6.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: M6,
                vamm: address(vamm6),
                oracle: address(index6),
                baseAsset: address(weth),
                quoteToken: address(usdc6),
                baseUnit: 1e18,
                feeBps: FEE6_BPS,
                feeRouter: address(router6),
                insuranceFund: address(fund6)
            })
        );
        clearingHouse.setRiskParams(M6, 1_000, 500, 0, 0, 0, 0);
        vm.stopPrank();
    }

    function _deposit6(address user, uint256 units) internal {
        usdc6.mint(user, units);
        vm.startPrank(user);
        usdc6.approve(address(vault), units);
        clearingHouse.deposit(address(usdc6), units);
        vm.stopPrank();
    }

    /// @dev Withdraws everything but the fewest units backing the reserved margin.
    function _withdrawFree6(address user) internal {
        uint256 keep = (clearingHouse._totalReservedMargin(user) + UNIT6_X18 - 1) / UNIT6_X18;
        uint256 bal = vault.balanceOf(user, address(usdc6));
        if (bal > keep) {
            vm.prank(user);
            clearingHouse.withdraw(address(usdc6), bal - keep);
        }
    }
}
