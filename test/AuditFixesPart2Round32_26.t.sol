// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";

/// @notice Finding 26: the holding fee index grows by the rate times the index price integrated over
///         the live funding time (vAMM.liveIndexSeconds), so a position's fee follows the index path
///         and does not depend on when it is settled.
contract AuditFixesPart2Round32_26Test is BaseTest {
    uint256 internal constant RATE_BPS = 10_000;

    function setUp() public override {
        super.setUp();
        fundAndDeposit(alice, 20_000e18);
        fundAndDeposit(bob, 20_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0);
    }

    function _cumulative() internal view returns (uint256 cum) {
        (, cum,) = clearingHouse.holdingFees(ETH_PERP);
    }

    function _pending() internal view returns (uint256) {
        return clearingHouse.pendingTradeFees(address(feeRouter), address(usdc));
    }

    function _pokeHourly(uint256 hoursCount) internal {
        address keeper = makeAddr("keeper");
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i = 0; i < hoursCount; i++) {
            t += 1 hours;
            vm.warp(t);
            clearingHouse.settleFunding(ETH_PERP, keeper);
        }
    }

    function _settleAndMeasure(address account) internal returns (uint256) {
        uint256 before = _pending();
        clearingHouse.settleFunding(ETH_PERP, account);
        return _pending() - before;
    }

    /// @dev The repository proof of concept, inverted: alice settled once after a high and a low
    ///      stretch pays what bob, settled after each stretch, pays in total.
    function test_HoldingFeeDoesNotDependOnSettlementTime() public {
        uint256 p0 = oracle.getPrice();
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, RATE_BPS);

        oracle.setPrice(p0 * 12 / 10);
        _pokeHourly(12);
        uint256 bobFirst = _settleAndMeasure(bob);

        oracle.setPrice(p0 * 8 / 10);
        _pokeHourly(12);
        uint256 aliceFee = _settleAndMeasure(alice);
        uint256 bobFee = bobFirst + _settleAndMeasure(bob);

        assertGt(aliceFee, 0, "no fee");
        assertApproxEqAbs(aliceFee, bobFee, 2, "fee depends on settlement time");
    }

    /// @dev A third party settling a position right after an index spike charges it only the spike's
    ///      own stretch at the spike price: the stretch before is priced at the index then.
    function test_SettlingAtASpikeChargesOnlyTheSpike() public {
        uint256 p0 = oracle.getPrice();
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, RATE_BPS);

        _pokeHourly(23);
        oracle.setPrice(p0 * 2);
        _pokeHourly(1);
        uint256 aliceFee = _settleAndMeasure(alice);
        // 24 hours, the price read in each accrual's stretch: 23 hours at p0 and the spike hour, whose
        // stretch is priced at the index cached at its start (the mock keeps no index history), p0.
        // The whole day at the spike price would be about 2 * p0 * rate / 365.
        uint256 dayAtP0 = p0 * RATE_BPS / 10_000 / 365;
        assertApproxEqRel(aliceFee, dayAtP0, 0.01e18, "spike priced the whole period");
    }

    /// @dev With an index oracle that lists its updates, each stretch is priced at the update current
    ///      in it, the same split funding uses.
    function test_FeeFollowsIndexHistory() public {
        oracle.enableHistory();
        uint256 p0 = oracle.getPrice();
        address keeper = makeAddr("keeper");
        // An accrual after the oracle starts its running totals stores the first reading (a market
        // gets it when its oracle is set)
        vm.warp(vm.getBlockTimestamp() + 1);
        clearingHouse.settleFunding(ETH_PERP, keeper);
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, RATE_BPS);
        uint256 t = vm.getBlockTimestamp();
        // Half an hour at p0, then half an hour at 3 * p0, settled once at the end of the hour.
        vm.warp(t + 30 minutes);
        oracle.setPrice(p0 * 3);
        vm.warp(t + 1 hours);
        clearingHouse.settleFunding(ETH_PERP, keeper);
        uint256 aliceFee = _settleAndMeasure(alice);
        uint256 expected = (p0 * 30 minutes + 3 * p0 * 30 minutes) * RATE_BPS / 10_000 / 365 days;
        assertApproxEqAbs(aliceFee, expected, 2, "stretches not priced at their own index");
    }

    /// @dev A ClearingHouse upgraded before its vAMM: the vAMM has no liveIndexSeconds yet. Funding
    ///      settlements and closes go on, the holding fee index does not grow while the call fails,
    ///      and the fee accrues from the clock's value once the vAMM has the accumulator.
    function test_VammWithoutLiveIndexSecondsDoesNotBrick() public {
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, RATE_BPS);
        vm.mockCallRevert(address(vamm), abi.encodeWithSignature("liveIndexSeconds()"), "");
        vm.mockCallRevert(address(vamm), abi.encodeWithSignature("currentLiveIndexSeconds()"), "");
        uint256 cumBefore = _cumulative();

        vm.warp(vm.getBlockTimestamp() + 1 hours);
        clearingHouse.settleFunding(ETH_PERP, alice);
        vm.prank(alice);
        clearingHouse.closePosition(ETH_PERP, 1e18, 0);
        clearingHouse.settleFunding(ETH_PERP, bob);
        assertEq(_cumulative(), cumBefore, "index grew without the clock");

        vm.clearMockedCalls();
        _pokeHourly(1);
        assertGt(_cumulative(), cumBefore, "fee did not resume");
        assertGt(_settleAndMeasure(bob), 0, "no fee after the upgrade");
    }
}
