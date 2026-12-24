// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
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
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

// Finding 67, round 38. removeMargin settles every position on the market's quote token before
// its checks, as addMargin does: on an underbacked account a sibling's unsettled funded credit raises
// the backing ratio the removal is checked against, so a removal valid after that settlement is not
// refused before it.
contract Round38Finding67Test is BaseTest {
    uint256 internal constant U = 1e6;
    uint256 internal constant UNIT_X18 = 1e12;
    bytes32 internal constant M0 = keccak256("M0");
    bytes32 internal constant M1 = keccak256("M1");
    
    MockOracle[2] internal idx;
    bytes32[2] internal ids;

    function setUp() public override {
        admin = makeAddr("admin");
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        liquidator = makeAddr("liquidator");

        vm.startPrank(admin);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        oracle = new MockOracle(INITIAL_ETH_PRICE, 18);
        oracle.setSymbol("ETH");
        oracle.setSymbolPrice("USDC", 1e18);

        vault = new CollateralVault();
        vault.setOracle(address(oracle));
        marketRegistry = new MarketRegistry();
        oracle.setMarketRegistry(address(marketRegistry));

        ClearingHouseLogic logic = new ClearingHouseLogic();
        clearingHouse = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(new ClearingHouse(address(logic), address(new ClearingHouseFunding()))),
                    abi.encodeCall(ClearingHouse.initialize, (address(vault), address(marketRegistry), admin))
                )
            )
        );
        insuranceFund = new InsuranceFund(address(usdc), address(clearingHouse));
        feeRouter = new FeeRouter(
            address(usdc), address(insuranceFund), treasury, address(clearingHouse), FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS
        );
        insuranceFund.setFeeRouter(address(feeRouter), true);
        insuranceFund.setAuthorized(address(clearingHouse), true);
        vault.setClearinghouse(address(clearingHouse));
        marketRegistry.setClearingHouse(address(clearingHouse));
        vault.registerCollateral(
            ICollateralVault.CollateralConfig(
                address(usdc), U, 0, uint16(LIQUIDATION_PENALTY_BPS), type(uint256).max, type(uint256).max, true, false, false, "USDC"
            )
        );
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), admin);
        ids = [M0, M1];
        for (uint256 i = 0; i < 2; i++) {
            idx[i] = new MockOracle(INITIAL_ETH_PRICE, 18);
            idx[i].setMarketRegistry(address(marketRegistry));
            vAMM v = vAMM(
                address(
                    new ERC1967Proxy(
                        address(new vAMM()),
                        abi.encodeCall(
                            vAMM.initialize,
                            (
                                address(clearingHouse),
                                address(idx[i]),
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
            v.setRegistry(address(marketRegistry));
            marketRegistry.addMarket(
                IMarketRegistry.AddMarketConfig(
                    ids[i], address(v), address(idx[i]), address(weth), address(usdc), U, 0, address(feeRouter), address(insuranceFund)
                )
            );
            clearingHouse.setRiskParams(ids[i], 1000, 500, 0, 0, 0, 0);
        }
        clearingHouse.setWhitelistedLiquidator(liquidator, true);
        vm.stopPrank();
    }

    /// @dev Alice holds longs on A (M0) and B (M1); Bob's large short on B pays longs funding into
    ///      B's pot. Alice's balance is then cut below her reserved margin, with B's credit unsettled.
    function _setUp() internal {
        uint256 t = vm.getBlockTimestamp();
        fundAndDeposit(alice, 10_000 * U);
        fundAndDeposit(bob, 1_000_000 * U);
        vm.startPrank(alice);
        clearingHouse.openPosition(M0, true, 1e18, 0, t);
        clearingHouse.openPosition(M1, true, 1e18, 0, t);
        clearingHouse.addMargin(M0, 1_000e18);
        // Alice keeps only her reserved margin
        uint256 keep = clearingHouse._totalReservedMargin(alice) / 1e12 + 1;
        clearingHouse.withdraw(address(usdc), vault.balanceOf(alice, address(usdc)) - keep);
        vm.stopPrank();
        // A's index at its mark: no funding on A
        idx[0].setPrice(_vamm(0).getMarkPrice());
        vm.prank(bob);
        clearingHouse.openPosition(M1, false, 50e18, 0, t);
        for (uint256 h = 0; h < 6; h++) {
            t += 1 hours;
            vm.warp(t);
            clearingHouse.settleFunding(M1, bob);
        }
        // A socialized loss cuts every balance by 20%
        uint256 cut = vault.totalBalances(address(usdc)) / 5;
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), cut);
        assertGt(clearingHouse.fundingPot(M1), 0, "pot");
    }

    function _vamm(uint256 i) internal view returns (vAMM) {
        return vAMM(marketRegistry.getMarket(ids[i]).vamm);
    }

    function _tryRemove(uint256 amount) internal returns (bool ok) {
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        (ok,) = address(clearingHouse).call(abi.encodeCall(ClearingHouse.removeMargin, (M0, amount)));
        vm.revertToState(snap);
    }

    function test_RemoveMarginSettlesSiblingFirst() public {
        _setUp();
        uint256 pending = uint256(_pendingFunding(alice, M1));
        assertGt(pending, 20e18, "B credit");

        // Largest removal from A once B's credit is settled
        uint256 snap = vm.snapshotState();
        clearingHouse.settleFunding(M1, alice);
        uint256 lo = 0;
        uint256 hi = clearingHouse.getPosition(alice, M0).margin;
        while (hi - lo > 1e12) {
            uint256 mid = (lo + hi) / 2;
            if (_tryRemove(mid)) lo = mid;
            else hi = mid;
        }
        vm.revertToState(snap);
        assertGt(lo, 0, "removable");

        // Without a separate settlement of B, the same removal goes through.
        vm.prank(alice);
        clearingHouse.removeMargin(M0, lo);
        assertEq(uint256(_pendingFunding(alice, M1)), 0, "B settled by the removal");
    }

    function _pendingFunding(address account, bytes32 mid) internal returns (int256) {
        vm.prank(address(clearingHouse));
        bytes memory ret =
            clearingHouse.delegateView(abi.encodeWithSignature("pendingFunding(address,bytes32)", account, mid));
        return abi.decode(ret, (int256));
    }
}
