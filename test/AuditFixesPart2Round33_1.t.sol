// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @dev Owed protocol penalty shares are held as token units only, on open positions only. Market
///      B shares ETH_PERP's quote token (USDC) and, when `ownRouter` is set, has its own fee router,
///      insurance fund and treasury.
contract Round33Finding1Base is BaseTest {
    bytes32 internal constant MARKET_B = keccak256("ETH-B-PERP");
    bytes4 internal constant PRICE_STALE = bytes4(keccak256("CuOracleAdapter_PriceStale()"));
    bytes4 internal constant QUOTE_STALE = bytes4(keccak256("PriceIsStale()"));

    MockOracle internal oracleB;
    vAMM internal vammB;
    FeeRouter internal routerB;
    InsuranceFund internal fundB;
    address internal treasuryB;
    address internal arb;

    function setUp() public virtual override {
        super.setUp();
        arb = makeAddr("arb");
        treasuryB = makeAddr("treasuryB");
        fundAndDeposit(arb, 10_000_000e18);
    }

    function _addMarketB(bool ownRouter) internal {
        vm.startPrank(admin);
        address router = address(feeRouter);
        address fund = address(insuranceFund);
        if (ownRouter) {
            fundB = new InsuranceFund(address(usdc), address(clearingHouse));
            routerB = new FeeRouter(
                address(usdc), address(fundB), treasuryB, address(clearingHouse), FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS
            );
            fundB.setFeeRouter(address(routerB), true);
            router = address(routerB);
            fund = address(fundB);
        }
        oracleB = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(oracleB),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        vammB = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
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
                feeRouter: router,
                insuranceFund: fund
            })
        );
        clearingHouse.setRiskParams(
            MARKET_B, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
    }

    function _moveMarkTo(vAMM amm, bytes32 marketId, uint256 target) internal {
        (uint256 x, uint256 y) = amm.getReserves();
        uint256 xTarget = _sqrtBase((x * y / target) * 1e18);
        if (xTarget == x) return;
        vm.prank(arb);
        clearingHouse.openPosition(
            marketId, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0, block.timestamp
        );
    }

    function _staleB() internal {
        vm.mockCallRevert(address(oracleB), abi.encodeWithSignature("getPrice()"), abi.encodeWithSelector(PRICE_STALE));
    }

    function _keeperBalance() internal view returns (uint256) {
        return vault.balanceOf(liquidator, address(usdc));
    }

    /// @dev Market A's (ETH_PERP's) router, fund and treasury holdings.
    function _heldA() internal view returns (uint256) {
        return vault.balanceOf(address(feeRouter), address(usdc)) + usdc.balanceOf(address(feeRouter))
            + usdc.balanceOf(address(insuranceFund)) + usdc.balanceOf(treasury);
    }

    /// @dev Market B's own router, fund and treasury holdings.
    function _heldB() internal view returns (uint256) {
        return vault.balanceOf(address(routerB), address(usdc)) + usdc.balanceOf(address(routerB))
            + usdc.balanceOf(address(fundB)) + usdc.balanceOf(treasuryB);
    }

    /// @dev The value _quoteValueX18 gives `units` of USDC (18 decimals, no haircut): the oracle
    ///      value capped at par.
    function _value(uint256 units) internal view returns (uint256) {
        uint256 v = vault.getTokenValueX18(address(usdc), units);
        return v < units ? v : units;
    }

    /// @dev Alice holds a long on ETH_PERP (A) and a long of `sizeB` on MARKET_B, B's index at
    ///      `indexB`; A's index then falls until A is liquidatable.
    function _setup(uint128 sizeB, uint256 indexB) internal {
        fundAndDeposit(alice, 10_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, sizeB, 0, block.timestamp);
        vm.stopPrank();
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
        _moveMarkTo(vammB, MARKET_B, INITIAL_ETH_PRICE);
        if (indexB != INITIAL_ETH_PRICE) {
            oracleB.setPrice(indexB);
            _moveMarkTo(vammB, MARKET_B, indexB);
        }
        uint256 p = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            p -= 10e18;
            setOraclePrice(p);
        }
        _moveMarkTo(vamm, ETH_PERP, p);
    }

    /// @dev A partly liquidated during B's outage and cured by a top-up, still owing its share.
    function _curedAOwingShare() internal returns (uint256 owed) {
        _setup(20e18, 1_700e18);
        _staleB();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 5e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(owed, 0, "no owed share");
        fundAndDeposit(alice, 5_000e18);
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, 5_000e18);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "A still liquidatable");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "owed share dropped");
    }

    /// @dev Tries to close A in full while B's index is stale; the close beside the unreadable
    ///      sibling cannot collect A's owed share, so it reverts (PenaltyShareNotCovered).
    function _closeADuringOutage() internal {
        vm.clearMockedCalls();
        _moveMarkTo(vamm, ETH_PERP, oracle.getPrice());
        _staleB();
        uint128 size = uint128(uint256(clearingHouse.getPosition(alice, ETH_PERP).size));
        vm.prank(alice);
        vm.expectRevert(bytes4(keccak256("PenaltyShareNotCovered()")));
        clearingHouse.closePosition(ETH_PERP, size, 0, block.timestamp);
        assertGt(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A closed");
    }
}

/// @dev Review problems 1 and 2 (a deferred keeper share's units cut by a partial settlement, an
///      expired share blocking withdrawals during a quote outage) concerned deferred keeper shares,
///      which no longer exist: a keeper is paid at the liquidation or not at all. What remains to
///      check is that a liquidation during a sibling's outage leaves nothing reserved, so a
///      position-free account withdraws without any quote price.
contract Round33Finding1ExpiryTest is Round33Finding1Base {
    address internal quietDepositor;

    function setUp() public override {
        super.setUp();
        quietDepositor = makeAddr("quietDepositor");
        _addMarketB(false);
    }

    /// @dev A is liquidated during B's outage (nothing is booked for the keeper or kept for the
    ///      protocol), then B, alice's last position, is liquidated. A week later, with the quote
    ///      oracle reverting, the position-free account withdraws everything, like a depositor that
    ///      never traded.
    function test_PositionFreeAccountWithdrawsDuringQuoteOutage() public {
        fundAndDeposit(quietDepositor, 1_000e18);
        _setup(2e18, INITIAL_ETH_PRICE);
        vm.mockCallRevert(address(oracleB), abi.encodeWithSignature("getPrice()"), "stale");
        uint256 keeperBefore = _keeperBalance();
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A not closed");
        assertEq(_keeperBalance(), keeperBefore, "keeper paid during the outage");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "protocol share kept");

        vm.clearMockedCalls();
        uint256 pB = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, MARKET_B)) {
            pB -= 10e18;
            oracleB.setPrice(pB);
        }
        _moveMarkTo(vammB, MARKET_B, pB);
        liquidateFully(alice, MARKET_B, arb);
        assertEq(clearingHouse.getPosition(alice, MARKET_B).size, 0, "B not closed");
        // the position-free account owes nothing
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "A's share left");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), 0, "B's share left");

        skip(7 days);
        vm.mockCallRevert(
            address(oracle), abi.encodeWithSignature("getPrice(string)", "USDC"), abi.encodeWithSelector(QUOTE_STALE)
        );
        vm.prank(quietDepositor);
        clearingHouse.withdraw(address(usdc), 1e18);
        uint256 balance = vault.balanceOf(alice, address(usdc));
        assertGt(balance, 1e18, "nothing left to withdraw");
        uint256 heldAAfterB = _heldA();
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), balance);
        assertEq(vault.balanceOf(alice, address(usdc)), 0, "alice could not withdraw");
        assertEq(_heldA(), heldAAfterB, "withdrawal paid a penalty share");
    }
}

/// @dev Review problem 3: an owed protocol share is paid only to its own market's fee router. An
///      open position's share is collected by its own episode end, with its own market; a closing
///      position's share is paid then or forgiven, and never moves to a sibling.
contract Round33Finding1ClosedShareTest is Round33Finding1Base {
    function setUp() public override {
        super.setUp();
        _addMarketB(true);
    }

    /// @dev A's share, left owed by a cure during B's outage, is collected to A's router once B is
    ///      back; B's router, fund and treasury receive nothing of it.
    function test_OwedShareRoutedToItsOwnMarket() public {
        assertTrue(marketRegistry.getMarket(ETH_PERP).feeRouter != marketRegistry.getMarket(MARKET_B).feeRouter);
        uint256 owed = _curedAOwingShare();
        uint256 heldABefore = _heldA();
        uint256 heldBBefore = _heldB();
        vm.clearMockedCalls();
        oracleB.setPrice(INITIAL_ETH_PRICE);
        // B's own settlement routes nothing of A's share
        clearingHouse.settleFunding(MARKET_B, alice);
        assertEq(_heldA(), heldABefore, "A's share collected by B's settlement");
        // A's episode end, at the account's next settlement, pays A's share to A's router
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), 1e18);
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "owed share not paid");
        assertEq(_heldA() - heldABefore, owed, "A's recipients did not receive A's share");
        assertEq(_heldB(), heldBBefore, "B's recipients received A's share");
    }

    /// @dev Closing A during B's outage reverts: nothing is kept elsewhere or moved onto B. Once B is
    ///      back the close pays A's share to A's recipients, and B's receive nothing of it.
    function test_CloseDuringOutageNeverRoutesToSibling() public {
        uint256 owed = _curedAOwingShare();
        assertGt(owed, 0, "no owed share");
        uint256 owedB = clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B);
        _closeADuringOutage();
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "share dropped");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, MARKET_B), owedB, "share moved to B");
        uint256 heldABefore = _heldA();
        uint256 heldBBefore = _heldB();

        vm.clearMockedCalls();
        oracleB.setPrice(INITIAL_ETH_PRICE);
        clearingHouse.settleFunding(MARKET_B, alice);
        assertEq(_heldB(), heldBBefore, "A's share paid to B");
        uint128 size = uint128(uint256(clearingHouse.getPosition(alice, ETH_PERP).size));
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, size, 0, block.timestamp);
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "share kept with A");
        assertGe(_heldA() - heldABefore, owed, "A's share not paid to A");
        assertEq(_heldB(), heldBBefore, "A's share paid to B");
    }
}
