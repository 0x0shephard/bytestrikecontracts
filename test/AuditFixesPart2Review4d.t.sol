// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Alice holds a long on ETH and a long on a zero-fee market Z, both on the same quote token. A
/// capped liquidation of the ETH long leaves the protocol's half of its penalty owed and the long still
/// liquidatable; the ETH index then recovers just enough to make the long healthy. A voluntary close of Z
/// may lose at most Z's margin plus the free collateral net of that owed share, so however far a second
/// account pushes the Z mark, the owed share is still collected in full when the episode ends.
contract AuditFixesPart2Review4dTest is BaseTest {
    bytes32 internal constant MARKET_Z = keccak256("Z-PERP");

    uint256 internal constant CAP = 1_000e18;
    uint128 internal constant ALICE_SIZE = 50e18;
    uint128 internal constant ALICE_Z_SIZE = 10e18;
    uint256 internal constant INDEX = 1_920e18;
    // free collateral alice keeps next to her positions before the ETH index falls
    uint256 internal constant SPARE = 300e18;

    MockOracle internal oracleZ;

    function setUp() public override {
        super.setUp();

        vm.startPrank(admin);
        clearingHouse.setRiskParams(
            ETH_PERP, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        oracleZ = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(oracleZ),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        vAMM vammZ = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        vammZ.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: MARKET_Z,
                vamm: address(vammZ),
                oracle: address(oracleZ),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(
            MARKET_Z, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();

        fundAndDeposit(bob, 2_000_000e18);

        // alice opens a 50 ETH long and a 10 unit long on Z, and keeps SPARE of free collateral
        fundAndDeposit(alice, 20_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, ALICE_SIZE, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_Z, true, ALICE_Z_SIZE, 0, block.timestamp);
        vm.stopPrank();
        uint256 excess = _free() - SPARE;
        vm.prank(alice);
        clearingHouse.withdraw(address(usdc), excess);
        assertEq(_free(), SPARE, "spare");

        // the ETH index falls and bob's short brings the ETH mark to it
        setOraclePrice(INDEX);
        (uint256 x, uint256 y) = getReserves();
        uint256 xTarget = _sqrtBase((x * y / INDEX) * 1e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, uint128(xTarget - x), 0, block.timestamp);
        assertTrue(isLiquidatable(alice), "ETH long not liquidatable");
    }

    // value of alice's vault balance above her reserved margin (USDC at par, no haircut)
    function _free() internal view returns (uint256) {
        uint256 bal = getCollateralBalance(alice);
        uint256 reserved = clearingHouse._totalReservedMargin(alice);
        return bal > reserved ? bal - reserved : 0;
    }

    // true if, after bob sells `push` on Z, alice's full close of Z goes through
    function _closePasses(uint256 push) internal returns (bool ok) {
        uint256 snap = vm.snapshotState();
        ok = true;
        if (push > 0) {
            vm.prank(bob);
            try clearingHouse.openPosition(MARKET_Z, false, uint128(push), 0, block.timestamp) {}
            catch {
                ok = false;
            }
        }
        if (ok) {
            vm.prank(alice);
            try clearingHouse.closePosition(MARKET_Z, ALICE_Z_SIZE, 0, block.timestamp) {}
            catch {
                ok = false;
            }
        }
        vm.revertToState(snap);
    }

    // largest push (to 0.001 base) after which alice's close of Z still passes the voluntary loss cap
    function _largestPassingPush() internal returns (uint256 lo) {
        uint256 hi = 1_000e18;
        assertTrue(_closePasses(0), "close at the fair mark reverts");
        assertFalse(_closePasses(hi), "the loss cap never binds");
        while (hi - lo > 1e15) {
            uint256 mid = (lo + hi) / 2;
            if (_closePasses(mid)) lo = mid;
            else hi = mid;
        }
    }

    function test_SiblingCloseCannotSpendOwedPenaltyShare() public {
        // one capped liquidation call: the protocol's half stays owed and the long stays liquidatable
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, ALICE_SIZE, 0);
        uint256 owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(owed, 0, "nothing owed");
        assertNotEq(getPosition(alice).size, 0, "closed");
        assertTrue(isLiquidatable(alice), "healthy after one call");
        assertGt(_free(), owed, "owed share not in free collateral");

        // the ETH index recovers just enough to make the long healthy; nothing ends the episode yet
        uint256 price = INDEX;
        while (isLiquidatable(alice)) {
            price += 1e18;
            require(price < 2_100e18, "never healthy");
            setOraclePrice(price);
        }
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "episode ended");
        uint256 badDebtBefore = clearingHouse.totalBadDebt();
        uint256 freeBefore = _free();

        // bob pushes the Z mark down as far as the loss cap lets alice's close through, and alice closes Z
        uint256 marginZ = clearingHouse.getPosition(alice, MARKET_Z).margin;
        uint256 push = _largestPassingPush();
        uint256 aliceBefore = getCollateralBalance(alice);
        vm.prank(bob);
        clearingHouse.openPosition(MARKET_Z, false, uint128(push), 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.closePosition(MARKET_Z, ALICE_Z_SIZE, 0, block.timestamp);
        uint256 loss = aliceBefore - getCollateralBalance(alice);

        // the close lost at most Z's margin plus the free collateral net of the owed share
        assertLe(loss, marginZ + freeBefore - owed, "close spent the owed share");
        assertGe(_free(), owed, "owed share no longer backed by free collateral");
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "episode ended by the close");

        // the episode ends at the next settlement and collects the owed share in full
        uint256 routerBefore = usdc.balanceOf(address(feeRouter)) + insuranceFund.totalReceived();
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), 0, "episode not ended");
        assertEq(clearingHouse.totalBadDebt(), badDebtBefore, "owed share recorded as bad debt");
        assertGt(usdc.balanceOf(address(feeRouter)) + insuranceFund.totalReceived(), routerBefore, "owed share not routed");
    }
}
