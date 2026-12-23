// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Alice's ETH long is liquidated with a loss larger than her whole balance, leaving her balance at 0
/// while her long on a second market keeps its reserved margin. With a 1% haircut on the 18-decimal quote
/// token one token unit values at 0; a 1-unit deposit is then valued at 0 instead of reverting, so the
/// second long stays liquidatable and keepers can still liquidate it. A token that cannot be priced at all
/// still reverts.
contract AuditFixesPart2Review64dTest is BaseTest {
    bytes32 internal constant MARKET_B = keccak256("B-PERP");
    vAMM internal vammB;
    MockOracle internal oracleB;
    address internal restorer;

    uint128 internal constant ALICE_SIZE = 30e18;
    uint128 internal constant SIZE_B = 1e18;
    uint128 internal constant BOB_SIZE = 84e18;
    uint256 internal constant GAP_INDEX = 1_800e18;
    uint16 internal constant HAIRCUT_BPS = 100;

    function setUp() public override {
        super.setUp();
        restorer = makeAddr("restorer");

        vm.startPrank(admin);
        // market B shares the quote token and has its own index oracle
        oracleB = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory initData = abi.encodeWithSelector(
            vAMM.initialize.selector,
            address(clearingHouse),
            address(oracleB),
            INITIAL_ETH_PRICE,
            INITIAL_BASE_RESERVE,
            LIQUIDITY_INDEX,
            VAMM_FEE_BPS,
            FUNDING_MAX_BPS_PER_HOUR,
            FUNDING_K
        );
        vammB = vAMM(address(new ERC1967Proxy(address(new vAMM()), initData)));
        vammB.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: MARKET_B,
                vamm: address(vammB),
                oracle: address(oracleB),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(
            MARKET_B, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();

        // the quote token carries a 1% haircut
        _setQuoteHaircut(HAIRCUT_BPS);

        // trades the mark back to the index between capped liquidation calls, as an arbitrageur would
        fundAndDeposit(restorer, 200_000e18);

        // alice holds a 1 ETH long on B and a 30 ETH long on ETH_PERP
        fundAndDeposit(alice, 5_600e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(MARKET_B, true, SIZE_B, 0, block.timestamp);
        clearingHouse.openPosition(ETH_PERP, true, ALICE_SIZE, 0, block.timestamp);
        vm.stopPrank();

        // the ETH index gaps down to 1,800 and bob opens an 84 ETH short that brings the mark to it
        setOraclePrice(GAP_INDEX);
        fundAndDeposit(bob, 100_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, BOB_SIZE, 0, block.timestamp);
    }

    function _setQuoteHaircut(uint16 haircutBps) internal {
        vm.startPrank(admin);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = haircutBps;
        vault.setCollateralParams(address(usdc), cfg);
        vm.stopPrank();
    }

    function test_DustBalanceDoesNotBlockLiquidation() public {
        // the ETH long's loss exceeds alice's whole balance, so its liquidation leaves her balance at 0
        assertTrue(isLiquidatable(alice), "ETH long not liquidatable");
        liquidateFully(alice, ETH_PERP, restorer);
        assertEq(getPosition(alice).size, 0, "ETH long still open");
        assertEq(getCollateralBalance(alice), 0, "balance left after the loss");

        // the B long keeps reserved margin that nothing backs, so it is liquidatable
        assertGt(clearingHouse.getPosition(alice, MARKET_B).margin, 0, "B margin gone");
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B long not liquidatable");

        // alice deposits one token unit, which the vault values at 0 after the haircut
        fundAndDeposit(alice, 1);
        assertEq(vault.getTokenValueX18(address(usdc), 1), 0);

        // the unit counts as 0: the B long is still liquidatable, a day later too, and a keeper liquidates it
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B long not liquidatable after the dust deposit");
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertTrue(clearingHouse.isLiquidatable(alice, MARKET_B), "B long not liquidatable a day later");
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, MARKET_B, SIZE_B, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(clearingHouse.getPosition(alice, MARKET_B).size, 0, "B long not liquidated");
    }

    function test_UnpricedQuoteTokenStillReverts() public {
        liquidateFully(alice, ETH_PERP, restorer);
        fundAndDeposit(alice, 1);
        // the quote token's price is unavailable: its balance cannot be valued, so the check reverts
        vm.mockCall(
            address(vault),
            abi.encodeWithSelector(ICollateralVault.getTokenValueX18.selector),
            abi.encode(uint256(0))
        );
        vm.expectRevert(ClearingHouse.QuoteTokenValuationUnavailable.selector);
        clearingHouse.isLiquidatable(alice, MARKET_B);
    }
}
