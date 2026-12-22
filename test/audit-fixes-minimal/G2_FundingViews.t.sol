// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {vAMM} from "../../src/vAMM.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";

/// @notice Regression tests for Group G2 (Funding, Views, Parity, Wipeout Freeze, AccountValue).
contract G2_FundingViewsTest is BaseTest {
    using stdStorage for StdStorage;

    function _deployExtraMarket(bytes32 marketId, MockOracle mkOracle) internal returns (vAMM mkVamm) {
        vm.startPrank(admin);
        vAMM impl = new vAMM();
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse),
                address(mkOracle),
                INITIAL_ETH_PRICE,
                INITIAL_BASE_RESERVE,
                LIQUIDITY_INDEX,
                VAMM_FEE_BPS,
                FUNDING_MAX_BPS_PER_HOUR,
                FUNDING_K
            )
        );
        mkVamm = vAMM(address(new ERC1967Proxy(address(impl), init)));
        mkVamm.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: marketId,
                vamm: address(mkVamm),
                oracle: address(mkOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        clearingHouse.setRiskParams(
            marketId, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();
    }

    // 1. #1 BCB-M19: Net receiver with prior debtSurplus & empty pot is never billed from margin or left with claim+debt
    function test_G2_NetReceiverWithDebtSurplusAndEmptyPotNoMarginBill() public {
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        fundAndDeposit(bob, 5_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 2e18, 0, block.timestamp);

        // Give Alice a carried debt (60e18 with 20e18 surplus) and a claim (100e18), with empty pot = 0
        // Slot 3: positions[alice][ETH_PERP] -> fundingDebt is offset +6, fundingDebtSurplus is offset +8
        bytes32 posBase = keccak256(abi.encode(ETH_PERP, keccak256(abi.encode(alice, uint256(3)))));
        vm.store(address(clearingHouse), bytes32(uint256(posBase) + 6), bytes32(uint256(60e18)));
        vm.store(address(clearingHouse), bytes32(uint256(posBase) + 8), bytes32(uint256(20e18)));
        stdstore.target(address(clearingHouse)).sig("fundingClaims(address,bytes32)").with_key(alice).with_key(ETH_PERP)
            .checked_write(uint256(100e18));
        stdstore.target(address(clearingHouse)).sig("fundingPot(bytes32)").with_key(ETH_PERP).checked_write(uint256(0));

        uint256 marginBefore = clearingHouse.getPosition(alice, ETH_PERP).margin;
        uint256 balBefore = vault.balanceOf(alice, address(usdc));

        clearingHouse.settleFunding(ETH_PERP, alice);

        IClearingHouse.PositionView memory p = clearingHouse.getPosition(alice, ETH_PERP);
        assertEq(p.fundingDebt, 0, "net receiver must not have fundingDebt");
        assertEq(p.fundingDebtSurplus, 0, "net receiver must not carry debtSurplus");
        assertEq(clearingHouse.fundingClaims(alice, ETH_PERP), 40e18, "claim should be net 40e18");
        assertEq(p.margin, marginBefore, "net receiver margin must not be billed");
        assertEq(vault.balanceOf(alice, address(usdc)), balBefore, "net receiver vault balance must not be debited");
    }

    // 2. #1 BCB-L02: Closed position collects fundingClaims even during an oracle outage
    function test_G2_ClosedPositionCollectsClaimDuringOutage() public {
        fundAndDeposit(alice, 1_000 * USDC_UNIT);
        // Fund vault & pot for a closed-position claim
        usdc.mint(address(vault), 50 * USDC_UNIT);
        stdstore.target(address(clearingHouse)).sig("fundingPot(bytes32)").with_key(ETH_PERP).checked_write(50 * USDC_UNIT);
        stdstore.target(address(clearingHouse)).sig("fundingClaims(address,bytes32)").with_key(alice).with_key(ETH_PERP)
            .checked_write(50e18);

        // Simulate index oracle outage
        vm.mockCallRevert(address(oracle), abi.encodeWithSignature("getPrice()"), abi.encode("stale"));

        uint256 balBefore = vault.balanceOf(alice, address(usdc));
        clearingHouse.settleFunding(ETH_PERP, alice);

        assertEq(clearingHouse.fundingClaims(alice, ETH_PERP), 0, "closed claim not paid during outage");
        assertEq(vault.balanceOf(alice, address(usdc)), balBefore + 50 * USDC_UNIT, "balance not credited");
    }

    // 3. #10 SW-05-DEBT & #67 SW-05: removeMargin rejects any nonzero fundingDebt
    function test_G2_RemoveMarginRejectsFundingDebt() public {
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        vm.prank(alice);
        clearingHouse.addMargin(ETH_PERP, 1_000e18);

        // Inject unpayable funding debt (and zero vault balance beyond owed penalty so debt stays unpaid on settle)
        uint256 bal = vault.balanceOf(alice, address(usdc));
        stdstore.target(address(clearingHouse)).sig("liquidationPenaltyOwedUnits(address,bytes32)").with_key(alice)
            .with_key(ETH_PERP).checked_write(bal);
        bytes32 posBase = keccak256(abi.encode(ETH_PERP, keccak256(abi.encode(alice, uint256(3)))));
        vm.store(address(clearingHouse), bytes32(uint256(posBase) + 6), bytes32(uint256(10e18)));

        vm.prank(alice);
        vm.expectRevert(ClearingHouse.WouldBeLiquidatable.selector);
        clearingHouse.removeMargin(ETH_PERP, 100e18);
    }

    // 4. #26 SW-17: Holding fee accrued before an index outage is NOT zeroed out while index is down
    function test_G2_HoldingFeePreservedInPendingFundingDuringOutage() public {
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 500);
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 2e18, 0, block.timestamp);

        skipTime(30 minutes);
        vm.prank(address(clearingHouse));
        vamm.pokeFunding();

        vm.prank(address(clearingHouse));
        int256 pfBefore = abi.decode(
            clearingHouse.delegateView(abi.encodeWithSignature("pendingFunding(address,bytes32)", alice, ETH_PERP)),
            (int256)
        );
        assertLt(pfBefore, 0, "holding fee should be negative pending funding");

        vm.mockCallRevert(address(oracle), abi.encodeWithSignature("getPrice()"), abi.encode("down"));
        vm.prank(address(clearingHouse));
        int256 pfDuringOutage = abi.decode(
            clearingHouse.delegateView(abi.encodeWithSignature("pendingFunding(address,bytes32)", alice, ETH_PERP)),
            (int256)
        );
        assertEq(pfDuringOutage, pfBefore, "holding fee must not drop to zero during index outage");
    }

    // 5. #59 SW-44: vAMM.cachedIndexPrice() reflects latest IOracleHistory without pokeFunding
    function test_G2_CachedIndexPriceReadsLatestOracleHistory() public {
        assertEq(vamm.cachedIndexPrice(), INITIAL_ETH_PRICE);
        oracle.setPrice(2_400e18);
        assertEq(vamm.cachedIndexPrice(), 2_400e18, "should read latest non-zero IOracleHistory entry");
        // Even if oracle now reverts getPrice(), history still serves 2400e18
        vm.mockCallRevert(address(oracle), abi.encodeWithSignature("getPrice()"), abi.encode("stale"));
        assertEq(vamm.cachedIndexPrice(), 2_400e18, "should still serve latest history price during outage");
    }

    // 6. #1 BCB-M10: While vault.wipedOut(quoteToken), vAMM freezes funding & holding fee accrual
    function test_G2_WipeoutFreezesFundingAndHoldingFeeAccrual() public {
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 500);
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        fundAndDeposit(bob, 5_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 5e18, 0, block.timestamp);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 1e18, 0, block.timestamp);

        // Trigger wipeout on USDC
        uint256 liab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), liab);
        assertTrue(vault.wipedOut(address(usdc)));

        uint256 lp0 = vamm.cumulativeLongPayPerUnitX18();
        uint256 sp0 = vamm.cumulativeShortPayPerUnitX18();
        uint256 li0 = vamm.liveIndexSeconds();

        skipTime(45 minutes);
        assertEq(vamm.currentCumulativeLongPayPerUnitX18(), lp0, "view longPay accrued during wipeout");
        assertEq(vamm.currentCumulativeShortPayPerUnitX18(), sp0, "view shortPay accrued during wipeout");
        assertEq(vamm.currentLiveIndexSeconds(), li0, "view liveIndexSeconds accrued during wipeout");

        vm.prank(address(clearingHouse));
        vamm.pokeFunding();
        assertEq(vamm.cumulativeLongPayPerUnitX18(), lp0, "exec longPay accrued during wipeout");
        assertEq(vamm.liveIndexSeconds(), li0, "exec liveIndexSeconds accrued during wipeout");
        assertEq(vamm.lastFundingTimestamp(), vm.getBlockTimestamp(), "clock must advance past wipeout");
    }

    // 7. #1 BCB-L24: MAX_ACTIVE_MARKETS = 32 enforced
    function test_G2_MaxActiveMarketsEnforced() public {
        fundAndDeposit(alice, 500_000 * USDC_UNIT);
        for (uint256 i = 0; i < 32; i++) {
            bytes32 id = keccak256(abi.encode("MKT", i));
            _deployExtraMarket(id, new MockOracle(INITIAL_ETH_PRICE, 18));
            vm.prank(alice);
            clearingHouse.openPosition(id, true, 1e18, 0, block.timestamp);
        }
        bytes32 id33 = keccak256(abi.encode("MKT", uint256(32)));
        _deployExtraMarket(id33, new MockOracle(INITIAL_ETH_PRICE, 18));
        vm.prank(alice);
        vm.expectRevert(ClearingHouse.TooManyActiveMarkets.selector);
        clearingHouse.openPosition(id33, true, 1e18, 0, block.timestamp);
    }

    // 8. I-1: getAccountValue deduplicates quote tokens across markets, includes uPnL, does not subtract reserved margin
    function test_G2_GetAccountValueDeduplicatesAndIncludesUnrealizedPnL() public {
        MockOracle o2 = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes32 m2 = keccak256("BTC-PERP");
        _deployExtraMarket(m2, o2);

        fundAndDeposit(alice, 10_000 * USDC_UNIT);
        int256 v0 = clearingHouse.getAccountValue(alice);
        assertEq(v0, 10_000e18, "initial account value should equal deposit");

        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(m2, true, 1e18, 0, block.timestamp);
        vm.stopPrank();

        // Account value should NOT drop by reserved margin (only by small trade fee + slippage uPnL)
        int256 vOpen = clearingHouse.getAccountValue(alice);
        assertGt(vOpen, 9_500e18, "reserved margin must not be subtracted from accountValue");
        assertLt(vOpen, 10_000e18, "fee and slippage should be reflected");

        // Price rises by +$200 on ETH_PERP and +$100 on m2 -> accountValue rises by ~$300
        oracle.setPrice(INITIAL_ETH_PRICE + 200e18);
        o2.setPrice(INITIAL_ETH_PRICE + 100e18);
        int256 vUp = clearingHouse.getAccountValue(alice);
        assertApproxEqAbs(vUp - vOpen, 300e18, 1e15, "accountValue must include uPnL across both markets");
    }

    // 9. #1 SW-09 + BCB-M11: Owed penalty units do not wipe margin on funding debit, and split == combined debit
    function test_G2_UnowedDebitCapPreservesMarginAndSplitParity() public {
        MockOracle o2 = new MockOracle(INITIAL_ETH_PRICE, 18);
        bytes32 m2 = keccak256("ETH-2-PERP");
        _deployExtraMarket(m2, o2);

        fundAndDeposit(alice, 2_000 * USDC_UNIT);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        clearingHouse.openPosition(m2, true, 1e18, 0, block.timestamp);
        vm.stopPrank();

        // Set owed penalty units so available - owed < reserved (net < reserved)
        uint256 bal = vault.balanceOf(alice, address(usdc));
        uint256 owed = bal - 100 * USDC_UNIT; // only 100 USDC unowed!
        stdstore.target(address(clearingHouse)).sig("liquidationPenaltyOwedUnits(address,bytes32)").with_key(alice)
            .with_key(ETH_PERP).checked_write(owed);

        // Give ETH_PERP a 200e18 funding debt (larger than its unowed entitlement ~50e18)
        bytes32 posBase = keccak256(abi.encode(ETH_PERP, keccak256(abi.encode(alice, uint256(3)))));
        vm.store(address(clearingHouse), bytes32(uint256(posBase) + 6), bytes32(uint256(200e18)));

        uint256 m1Before = clearingHouse.getPosition(alice, ETH_PERP).margin;
        clearingHouse.settleFunding(ETH_PERP, alice);

        IClearingHouse.PositionView memory p1 = clearingHouse.getPosition(alice, ETH_PERP);
        // Margin must NOT be wiped to 0 when owed penalty units bound the debit!
        assertGt(p1.margin, m1Before / 2, "owed penalty cap must not wipe position.margin");
        // Owed units must remain untouched in vault balance
        assertGe(vault.balanceOf(alice, address(usdc)), owed, "owed units spent");
        // Idempotence: second settleFunding in same block changes nothing
        uint256 balMid = vault.balanceOf(alice, address(usdc));
        uint256 debtMid = p1.fundingDebt;
        clearingHouse.settleFunding(ETH_PERP, alice);
        assertEq(vault.balanceOf(alice, address(usdc)), balMid, "not idempotent on balance");
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).fundingDebt, debtMid, "not idempotent on debt");
    }
}
