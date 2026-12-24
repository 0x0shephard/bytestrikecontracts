// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Round33Finding1Base} from "./AuditFixesPart2Round33_1.t.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {Vm} from "forge-std/Vm.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";

/// @dev A voluntary action never spends the owed penalty share units: a trade's realized loss, its
///      fee and a funding or holding-fee debit are bounded, in units, by the balance beyond the owed
///      units, even when the balance without them is worth less than the reserved margin (a quote
///      below par, a haircut). A close whose loss would need them reverts, so a colluding account
///      pushing the mark cannot take them through the fill, and the last close of a position always
///      finds the share in the balance.
contract Round33Finding1fBase is Round33Finding1Base {
    uint256 internal owed;
    uint256 internal px;

    function setUp() public virtual override {
        super.setUp();
        _setFee(0);
        fundAndDeposit(bob, 1_000_000e18);

        fundAndDeposit(alice, 3_000e18);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        clearingHouse.withdraw(
            address(usdc), vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice) - 20e18
        );
        vm.stopPrank();
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
        uint256 p = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            p -= 2e18;
            setOraclePrice(p);
        }
        _moveMarkTo(vamm, ETH_PERP, p);
        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 4e18, 0);
        vm.roll(vm.getBlockNumber() + 1);
        owed = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        assertGt(owed, 0, "no owed share");
        setOraclePrice(INITIAL_ETH_PRICE);
        _moveMarkTo(vamm, ETH_PERP, INITIAL_ETH_PRICE);
        px = 1e18;
    }

    function _setFee(uint256 feeBps) internal {
        vm.startPrank(admin);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(ETH_PERP, uint16(feeBps), address(feeRouter), address(insuranceFund));
        vm.stopPrank();
    }

    function _setHaircut(uint256 bps) internal {
        vm.startPrank(admin);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = uint16(bps);
        vault.setCollateralParams(address(usdc), cfg);
        vm.stopPrank();
    }

    function _quote(uint256 quotePx) internal {
        setQuoteMarginValue(quotePx);
        px = quotePx;
    }

    /// @dev A back near its maintenance edge.
    function _toEdge() internal {
        // The mark-moving account's own position stays well margined while the index falls.
        if (clearingHouse.getPosition(arb, ETH_PERP).size != 0) {
            vm.prank(arb);
            clearingHouse.addMargin(ETH_PERP, 100_000e18);
        }
        uint256 p = INITIAL_ETH_PRICE;
        while (!clearingHouse.isLiquidatable(alice, ETH_PERP)) {
            p -= 1e18;
            setOraclePrice(p);
        }
        setOraclePrice(p + 1e18);
        _moveMarkTo(vamm, ETH_PERP, p + 1e18);
    }

    /// @dev Penalty-share units seized from alice to the router in the recorded logs: every Seize from
    ///      alice to the router, less her trade fees in units.
    function _shareSeized() internal returns (uint256 seized) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 fees;
        bytes32 tradeSig =
            keccak256("TradeExecuted(address,bytes32,int256,int256,uint256,int256,uint256,int256,uint256)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].emitter == address(vault) && logs[i].topics[0] == ICollateralVault.Seize.selector
                    && logs[i].topics[1] == bytes32(uint256(uint160(alice)))
                    && logs[i].topics[2] == bytes32(uint256(uint160(address(feeRouter))))
            ) seized += abi.decode(logs[i].data, (uint256));
            if (logs[i].topics[0] == tradeSig && logs[i].topics[1] == bytes32(uint256(uint160(alice)))) {
                (,,,,,, uint256 fee) =
                    abi.decode(logs[i].data, (int256, int256, uint256, int256, uint256, int256, uint256));
                // Trade fees are converted at par (audit finding 7)
                if (fee != 0) fees += fee;
            }
        }
        seized -= fees;
    }

    function _sizeA() internal view returns (uint128) {
        return uint128(uint256(clearingHouse.getPosition(alice, ETH_PERP).size));
    }

    /// @dev Bob shorts `push`, alice closes `size` of A with no price limit, bob buys back. Returns
    ///      whether alice's close went through and the share units it paid.
    function _pushAndClose(uint128 push, uint128 size) internal returns (bool ok, uint256 receipt) {
        if (push != 0) {
            vm.prank(bob);
            clearingHouse.openPosition(ETH_PERP, false, push, 0, block.timestamp);
        }
        vm.recordLogs();
        vm.prank(alice);
        try clearingHouse.closePosition(ETH_PERP, size, 0, block.timestamp) {
            ok = true;
        } catch {}
        receipt = _shareSeized();
        if (push != 0) {
            vm.prank(bob);
            clearingHouse.closePosition(ETH_PERP, push, 0, block.timestamp);
        }
    }
}

/// @dev The review's case, inverted: zero-fee market, A is alice's last position, USDC at 0.90 or
///      0.80, A near maintenance; bob pushes the mark and alice closes A into it with no price limit.
contract Round33Finding1fLastCloseTest is Round33Finding1fBase {
    function _run(uint256 quotePx) internal {
        _quote(quotePx);
        _toEdge();
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "A liquidatable");
        uint256 bal = vault.balanceOf(alice, address(usdc));
        assertGt(bal, owed, "balance does not hold the share");
        // The balance net of the owed units is worth less than the reserved margin: the state in
        // which the value cap counts owed units as backing.
        assertLt(_value(bal - owed), clearingHouse._totalReservedMargin(alice), "not underbacked");

        uint256 snap = vm.snapshotState();
        (bool refOk, uint256 refReceipt) = _pushAndClose(0, _sizeA());
        assertTrue(refOk, "fair close reverted");
        assertEq(refReceipt, owed, "fair close did not pay the share");
        vm.revertToState(snap);

        // Every push: the close either pays the whole share or reverts; a push deep enough that the
        // loss would need the owed units reverts with InsufficientQuoteCollateral.
        bool reverted;
        for (uint128 push = 0.5e18; push <= 60e18; push += 0.5e18) {
            uint256 s = vm.snapshotState();
            (bool ok, uint256 receipt) = _pushAndClose(push, _sizeA());
            if (ok) {
                assertEq(receipt, owed, "share forgiven after a pushed close");
                assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A open");
            } else {
                reverted = true;
            }
            vm.revertToState(s);
        }
        assertTrue(reverted, "no push reverted");
    }

    function test_Dip90PushedLastClosePaysShareOrReverts() public {
        _run(0.90e18);
    }

    function test_Dip80PushedLastClosePaysShareOrReverts() public {
        _run(0.80e18);
    }

    /// @dev The close whose loss would spend owed units reverts with InsufficientQuoteCollateral.
    function test_LossNeedingOwedUnitsReverts() public {
        _quote(0.80e18);
        _toEdge();
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 40e18, 0, block.timestamp);
        uint128 size = _sizeA();
        vm.prank(alice);
        vm.expectRevert(bytes4(keccak256("InsufficientQuoteCollateral()")));
        clearingHouse.closePosition(ETH_PERP, size, 0, block.timestamp);
    }

    /// @dev A deposit lets the same pushed close through, and it then pays the share in full.
    function test_DepositThenPushedClosePaysShare() public {
        _quote(0.80e18);
        _toEdge();
        fundAndDeposit(alice, 2_000e18);
        (bool ok, uint256 receipt) = _pushAndClose(40e18, _sizeA());
        assertTrue(ok, "close reverted after a deposit");
        assertEq(receipt, owed, "share not paid in full");
    }

    /// @dev Funding a long pays while the mark sits above the index, settled hour by hour by anyone
    ///      (settleFunding), never spends the owed units, also once the balance without them is worth
    ///      less than the reserved margin: the balance keeps them, the owed share stays booked, and
    ///      what the balance beyond them cannot pay becomes funding debt (which a liquidation's
    ///      settlement, senior to the share, may later pay from them).
    function test_FundingNeverSpendsOwedUnits() public {
        _quote(0.80e18);
        _toEdge();
        uint256 idx = oracle.getPrice();
        // mark above index: longs pay
        _moveMarkTo(vamm, ETH_PERP, idx * 103 / 100);
        for (uint256 h = 0; h < 96; h++) {
            vm.warp(block.timestamp + 1 hours);
            setOraclePrice(idx);
            clearingHouse.settleFunding(ETH_PERP, alice);
            assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed, "owed share moved");
            assertGe(vault.balanceOf(alice, address(usdc)), owed, "funding spent owed units");
            if (clearingHouse.getPosition(alice, ETH_PERP).fundingDebt != 0) break;
        }
        // The bound was reached: what the balance beyond the owed units could not pay became debt.
        assertGt(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, 0, "funding bound never reached");
        assertGe(vault.balanceOf(alice, address(usdc)), owed, "funding spent owed units");
    }
}

/// @dev Fuzz over the quote price (0.75-1), the haircut, the trade fee (0 or 10 bps), the mark push
///      and the close (partial, full beside another open position, last): a voluntary close never
///      reduces the owed units except by paying them to the router, never leaves the balance below
///      the units still owed, and the last close pays the whole share whenever the balance held it.
contract Round33Finding1fFuzzTest is Round33Finding1fBase {
    function testFuzz_VoluntaryCloseNeverSpendsOwedUnits(
        uint256 quotePx,
        uint256 haircut,
        bool fee,
        uint256 push,
        uint8 mode,
        bool edge
    ) public {
        quotePx = bound(quotePx, 0.75e18, 1e18);
        haircut = bound(haircut, 0, 1000);
        push = bound(push, 0, 50) * 1e18;
        mode = uint8(bound(mode, 0, 2));
        if (fee) _setFee(TRADE_FEE_BPS);
        if (mode == 1) {
            // a small open position on another market of the same quote token
            _addMarketB(false);
            fundAndDeposit(alice, 300e18);
            vm.prank(alice);
            clearingHouse.openPosition(MARKET_B, true, 1e18, 0, block.timestamp);
            _moveMarkTo(vammB, MARKET_B, INITIAL_ETH_PRICE);
        }
        // The quote value below par and the haircut combine into one haircut: margin is valued at
        // par less the haircut (audit finding 7)
        _setHaircut(10_000 - (10_000 - haircut) * quotePx / 1e18);
        if (edge) _toEdge();
        if (clearingHouse.isLiquidatable(alice, ETH_PERP)) return;

        uint256 owed0 = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        uint256 bal0 = vault.balanceOf(alice, address(usdc));
        assertGe(bal0, owed0, "balance does not hold the share");
        uint128 size = mode == 0 ? _sizeA() / 2 : _sizeA();
        (bool ok, uint256 receipt) = _pushAndClose(uint128(push), size);
        if (!ok) {
            assertEq(clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP), owed0, "reverted close moved owed");
            return;
        }
        uint256 owedAfter = clearingHouse.liquidationPenaltyOwedUnits(alice, ETH_PERP);
        // nothing forgiven: what left the owed units went to the router
        assertEq(receipt + owedAfter, owed0, "owed units reduced without being paid");
        assertGe(vault.balanceOf(alice, address(usdc)), owedAfter, "balance below owed units");
        if (mode != 0) {
            assertEq(owedAfter, 0, "share outlived the position");
            assertEq(receipt, owed0, "close did not pay the share");
        }
    }
}
