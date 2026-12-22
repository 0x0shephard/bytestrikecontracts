// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {vAMM} from "../../src/vAMM.sol";
import {IVAMM} from "../../src/Interfaces/IVAMM.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Issue 1 redesign: the per-quote-token solvency ledger of consult section 1.3,
///         E(q) = T - L - P - S - U + X, checked by the replay tests after every step.
/// @dev    T: quote tokens the vault holds. L: CollateralVault.totalBalances (every vault balance).
///         P: sum of the funding pots of the tracked markets. S: sum of their unswept fundingSurplus.
///         U: what every open position on those markets would realize if all closed on the curve,
///         (Y_now - Y_0) - sum of signed entry notionals, Y_0 being the quote reserve when the market
///         had no open position (vAMM fee 0, constant product). X: shortfallStats.uncovered (price
///         loss no tier covered; uncovered funding never enters P, so it needs no X term).
///         The test quote token has 18 decimals and par PnL conversion is 1:1.
abstract contract Issue1LedgerBase is BaseTest {
    /// @dev wei-level rounding allowance per check (entry prices round per fill toward the smaller loss)
    uint256 internal constant LEDGER_TOL = 1e9;

    address[] internal actors;
    bytes32[] internal ledgerMarkets;
    mapping(bytes32 => uint256) internal y0;
    int256 internal lastE;

    address internal carol;
    address internal dave;
    address internal erin;
    address internal restorer;

    function setUp() public virtual override {
        super.setUp();
        carol = makeAddr("carol");
        dave = makeAddr("dave");
        erin = makeAddr("erin");
        restorer = makeAddr("restorer");
        actors.push(alice);
        actors.push(bob);
        actors.push(carol);
        actors.push(dave);
        actors.push(erin);
        actors.push(restorer);
        actors.push(liquidator);
        _trackMarket(ETH_PERP);
    }

    // ---------------------------------------------------------------------------------------------
    // Ledger
    // ---------------------------------------------------------------------------------------------

    function _trackMarket(bytes32 id) internal {
        ledgerMarkets.push(id);
        (, uint256 y) = IVAMM(marketRegistry.getMarket(id).vamm).getReserves();
        y0[id] = y;
    }

    function _pots() internal view returns (uint256 p) {
        for (uint256 i; i < ledgerMarkets.length; i++) p += clearingHouse.fundingPot(ledgerMarkets[i]);
    }

    function _surpluses() internal view returns (uint256 s) {
        for (uint256 i; i < ledgerMarkets.length; i++) s += clearingHouse.fundingSurplus(ledgerMarkets[i]);
    }

    function _U() internal view returns (int256 u) {
        for (uint256 i; i < ledgerMarkets.length; i++) {
            bytes32 id = ledgerMarkets[i];
            (, uint256 y) = IVAMM(marketRegistry.getMarket(id).vamm).getReserves();
            int256 c;
            for (uint256 j; j < actors.length; j++) {
                IClearingHouse.PositionView memory p = clearingHouse.getPosition(actors[j], id);
                if (p.size > 0) c += int256(uint256(p.size) * p.entryPriceX18 / 1e18);
                else if (p.size < 0) c -= int256(uint256(-p.size) * p.entryPriceX18 / 1e18);
            }
            u += int256(y) - int256(y0[id]) - c;
        }
    }

    function _uncovered() internal view returns (uint256 x) {
        (,,, x,) = clearingHouse.shortfallStats(address(usdc));
    }

    function _socialized() internal view returns (uint256 s) {
        (,, s,,) = clearingHouse.shortfallStats(address(usdc));
    }

    function _fromInsurance() internal view returns (uint256 f) {
        (f,,,,) = clearingHouse.shortfallStats(address(usdc));
    }

    function _E() internal view returns (int256) {
        int256 t = int256(usdc.balanceOf(address(vault)));
        int256 l = int256(vault.totalBalances(address(usdc)));
        return t - l - int256(_pots()) - int256(_surpluses()) - _U() + int256(_uncovered());
    }

    /// @dev SOLV-1 after a step: E >= 0 and no step decreases E (up to rounding); every pot and
    ///      surplus is backed by vault tokens; totalBalances equals the sum of the known balances
    ///      when every holder is tracked.
    function _ledger(string memory step) internal {
        int256 e = _E();
        assertGe(e + int256(LEDGER_TOL), 0, string.concat("E < 0 after ", step));
        assertGe(e + int256(LEDGER_TOL), lastE, string.concat("E decreased at ", step));
        lastE = e;
        uint256 t = usdc.balanceOf(address(vault));
        // Up to the per-fill rounding dust the ledger tolerates: entry rounding favours traders, and
        // once every balance is withdrawn that dust is what the pots and surplus are short.
        assertLe(_pots() + _surpluses(), t + LEDGER_TOL, string.concat("pots/surplus without tokens after ", step));
    }

    function _sumBalances() internal view returns (uint256 s) {
        for (uint256 j; j < actors.length; j++) s += getCollateralBalance(actors[j]);
        s += getCollateralBalance(address(feeRouter)) + getCollateralBalance(address(clearingHouse));
    }

    function _claimsOf(bytes32 id) internal view returns (uint256 c) {
        for (uint256 j; j < actors.length; j++) c += clearingHouse.fundingClaims(actors[j], id);
    }

    function _trackedInsurance() internal view returns (uint256) {
        unchecked {
            return insuranceFund.totalReceived() - insuranceFund.totalPaid();
        }
    }

    function _drainInsuranceTo(uint256 remaining) internal {
        uint256 tracked = _trackedInsurance();
        if (tracked <= remaining) return;
        vm.prank(address(clearingHouse));
        insuranceFund.payout(treasury, tracked - remaining);
    }

    // ---------------------------------------------------------------------------------------------
    // Fixtures
    // ---------------------------------------------------------------------------------------------

    /// @dev Adds a second USDC market `id` with its own MockOracle index at `price`, a base reserve of
    ///      `baseReserve`, the shared fee router and insurance fund, and the default risk parameters
    ///      with `minSize` as its minimum position size. Tracked by the ledger.
    function _addMarket(bytes32 id, uint256 price, uint256 baseReserve, uint256 minSize)
        internal
        returns (vAMM v, MockOracle idx)
    {
        vm.startPrank(admin);
        idx = new MockOracle(price, 18);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(idx),
                price,
                baseReserve,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        v = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        v.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: id,
                vamm: address(v),
                oracle: address(idx),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(
            id, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, minSize
        );
        vm.stopPrank();
        _trackMarket(id);
    }

    /// @dev Trades the mark of `id` to `target` through `trader` (fee set to 0 for the trade).
    function _moveMark(bytes32 id, uint256 target, address trader) internal {
        IMarketRegistry.Market memory m = marketRegistry.getMarket(id);
        (uint256 x, uint256 y) = IVAMM(m.vamm).getReserves();
        uint256 xTarget = _sqrtBase((x * y / target) * 1e18);
        if (xTarget == x) return;
        _setMarketFee(id, m, 0);
        vm.prank(trader);
        clearingHouse.openPosition(id, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0, block.timestamp);
        _setMarketFee(id, m, m.feeBps);
    }

    function _absSize(address user, bytes32 id) internal view returns (uint128) {
        int256 s = clearingHouse.getPosition(user, id).size;
        return uint128(uint256(s > 0 ? s : -s));
    }

    function _closeAll(address user, bytes32 id) internal {
        uint128 s = _absSize(user, id);
        if (s == 0) return;
        vm.prank(user);
        clearingHouse.closePosition(id, s, 0, block.timestamp);
    }

    function _accrueHours(uint256 n, uint256 index) internal {
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i; i < n; i++) {
            t += 1 hours;
            vm.warp(t);
            setOraclePrice(index);
            vm.prank(address(clearingHouse));
            vamm.pokeFunding();
        }
    }
}
