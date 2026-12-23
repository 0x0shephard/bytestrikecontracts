// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {CollateralVault} from "../../src/CollateralVault.sol";
import {MarketRegistry} from "../../src/MarketRegistry.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../../src/ClearingHouseLogic.sol";
import {ClearingHouseFunding} from "../../src/ClearingHouseFunding.sol";
import {vAMM} from "../../src/vAMM.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {IFeeRouter} from "../../src/Interfaces/IFeeRouter.sol";
import {HandoverOwnable} from "../../src/Libraries/HandoverOwnable.sol";
import {HandoverOwnableUpgradeable} from "../../src/Libraries/HandoverOwnableUpgradeable.sol";
import {AdminHandoverRules} from "../../src/Libraries/AdminHandoverRules.sol";
import {
    Oracle,
    Oracle_IncompatibleFeed,
    PriceIsStale
} from "../../src/Oracle/Oracle.sol";
import {CuOracle} from "../../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../../src/Oracle/CuOracleAdapter.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

// =============================================================================
// Helper mocks & observers (prefixed R2_ to avoid symbol collisions)
// =============================================================================

interface IR2ReceiverHook {
    function onTransferReceived(uint256 amount) external;
}

contract R2ReceiverCallbackToken is ERC20 {
    mapping(address => bool) public hookReceivers;

    constructor() ERC20("Receiver CB USD", "RCBUSD") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setHookReceiver(address target, bool enabled) external {
        hookReceivers[target] = enabled;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        bool ok = super.transfer(to, amount);
        if (hookReceivers[to]) {
            IR2ReceiverHook(to).onTransferReceived(amount);
        }
        return ok;
    }
}

contract R2WithdrawCallbackObserver is IR2ReceiverHook {
    ClearingHouse public immutable ch;
    CollateralVault public immutable cv;
    address public immutable token;

    uint256 public observedWalletBal;
    uint256 public observedVaultBal;
    int256 public observedAccountVal;

    bytes32 public addMarginMkt;
    uint256 public addMarginAmt;

    constructor(ClearingHouse _ch, CollateralVault _cv, address _token) {
        ch = _ch;
        cv = _cv;
        token = _token;
    }

    function depositAll(uint256 amount) external {
        ERC20(token).approve(address(cv), type(uint256).max);
        ch.deposit(token, amount);
    }

    function openPos(bytes32 mkt, bool isLong, uint128 size) external {
        ch.openPosition(mkt, isLong, size, 0, block.timestamp);
    }

    function runWithdraw(uint256 amount, bytes32 mkt, uint256 addAmt) external {
        addMarginMkt = mkt;
        addMarginAmt = addAmt;
        ch.withdraw(token, amount);
    }

    function onTransferReceived(uint256) external override {
        observedWalletBal = ERC20(token).balanceOf(address(this));
        observedVaultBal = cv.balanceOf(address(this), token);
        observedAccountVal = ch.getAccountValue(address(this));
        if (addMarginAmt > 0) {
            uint256 a = addMarginAmt;
            addMarginAmt = 0;
            ch.addMargin(addMarginMkt, a);
        }
    }
}

/// @dev OZ5 flat sender-surcharge token.
contract R2FlatSurchargeToken is MockERC20 {
    uint256 public immutable surcharge;

    constructor(uint256 surcharge_, uint8 dec_) MockERC20("FlatSurcharge", "FST", dec_) {
        surcharge = surcharge_;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 bal = balanceOf(from);
            uint256 need = value + surcharge;
            if (bal < need) revert ERC20InsufficientBalance(from, bal, need);
            if (surcharge > 0) super._update(from, address(0), surcharge);
        }
        super._update(from, to, value);
    }
}

/// @dev Flat sender-surcharge token reporting shortages with a custom string revert (non-OZ5).
contract R2CustomMsgFlatSurchargeToken is MockERC20 {
    uint256 public immutable surcharge;

    constructor(uint256 surcharge_) MockERC20("CustomFlat", "CFT", 6) {
        surcharge = surcharge_;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 bal = balanceOf(from);
            require(bal >= value + surcharge, "custom: short");
            if (surcharge > 0) super._update(from, address(0), surcharge);
        }
        super._update(from, to, value);
    }
}

/// @dev OZ5 rounded-up 10% proportional sender-surcharge token (sending 1 costs 2).
contract R2RoundedUpPctSurchargeToken is MockERC20 {
    constructor() MockERC20("PctUp", "PUP", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = (value + 9) / 10;
            uint256 bal = balanceOf(from);
            uint256 need = value + fee;
            if (bal < need) revert ERC20InsufficientBalance(from, bal, need);
            if (fee > 0) super._update(from, address(0), fee);
        }
        super._update(from, to, value);
    }
}

/// @dev Monotonic stepped sender-surcharge token with heavy per-transfer gas (~300k gas).
contract R2SteppedHeavyToken is MockERC20 {
    constructor() MockERC20("SteppedHeavy", "SHV", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 surcharge = value > 400 ? 700 : 0;
            uint256 bal = balanceOf(from);
            uint256 need = value + surcharge;
            if (bal < need) revert ERC20InsufficientBalance(from, bal, need);
            uint256 h = value;
            for (uint256 i = 0; i < 200; i++) {
                h = uint256(keccak256(abi.encodePacked(h, i)));
            }
            require(h != 0, "unreachable");
            if (surcharge > 0) super._update(from, address(0), surcharge);
        }
        super._update(from, to, value);
    }
}

/// @dev Recipient-side flat fee-on-transfer token delivering 0 when amount <= fee.
contract R2RecipientFlatFeeToken is MockERC20 {
    uint256 public immutable flatFee;

    constructor(uint256 flatFee_) MockERC20("FlatFee", "RFF", 18) {
        flatFee = flatFee_;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value < flatFee ? value : flatFee;
            super._update(from, address(0), fee);
            if (value > fee) super._update(from, to, value - fee);
            return;
        }
        super._update(from, to, value);
    }
}

contract R2CL53Feed {
    uint80 public roundId = 1;
    int256 public answer = 1e8;
    uint256 public startedAt;
    uint256 public updatedAt;
    uint80 public answeredInRound = 1;

    function set(int256 a, uint256 s, uint256 u) external {
        answer = a;
        startedAt = s;
        updatedAt = u;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (roundId, answer, startedAt, updatedAt, answeredInRound);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        if (id == roundId) return (roundId, answer, startedAt, updatedAt, answeredInRound);
        return (id, 0, 0, 0, 0);
    }
}

contract R2CL54ClampedFeed {
    int256 public answer;
    uint256 public ts;
    int192 public constant minAnswer = 1e6;
    int192 public constant maxAnswer = 1e10;

    constructor(int256 a, uint256 t) {
        answer = a;
        ts = t;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function aggregator() external view returns (address) {
        return address(this);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, ts, ts, 1);
    }
}

contract R2CL54NoBoundsAggregator {}

contract R2CL54BrokenAggFeed {
    address public immutable agg;
    uint256 public ts;

    constructor(uint256 t) {
        agg = address(new R2CL54NoBoundsAggregator());
        ts = t;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function aggregator() external view returns (address) {
        return agg;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, 1e8, ts, ts, 1);
    }
}

contract R2CL54UptimeUpFeed {
    uint256 public startedAt;

    constructor(uint256 s) {
        startedAt = s;
    }

    function decimals() external pure returns (uint8) {
        return 0;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, 0, startedAt, startedAt, 1);
    }
}

/// @dev Oracle contract whose fallback succeeds with 0 bytes (< 32 bytes).
contract R2ShortReturnOracle {
    fallback() external {}
}

contract R2L007Feed {
    struct R {
        int256 answer;
        uint256 updatedAt;
    }

    mapping(uint80 => R) internal rounds;
    uint64 public currentAggRound;
    uint80 public latestId;
    uint8 public immutable dec;
    int192 public constant minAnswer = 1e6;
    int192 public constant maxAnswer = 1e10;

    constructor(uint8 dec_) {
        dec = dec_;
    }

    function push(int256 answer) external {
        currentAggRound += 1;
        latestId = (uint80(1) << 64) | uint80(currentAggRound);
        rounds[latestId] = R(answer, block.timestamp);
    }

    function decimals() external view returns (uint8) {
        return dec;
    }

    function aggregator() external view returns (address) {
        return address(this);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        R memory r = rounds[latestId];
        return (latestId, r.answer, r.updatedAt, r.updatedAt, latestId);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        R memory r = rounds[id];
        return (id, r.answer, r.updatedAt, r.updatedAt, id);
    }
}

contract R2L030ShadowPhaseProxy {
    struct R {
        int256 answer;
        uint256 updatedAt;
    }

    mapping(uint80 => R) internal rounds;
    uint16 public currentPhase = 1;
    uint64 public currentAggRound;
    uint80 public latestId;
    int192 public constant minAnswer = 1e6;
    int192 public constant maxAnswer = 1e10;

    function pushAt(uint16 phase, uint64 aggRound, int256 answer, uint256 ts, bool makeLatest) external {
        uint80 id = (uint80(phase) << 64) | uint80(aggRound);
        rounds[id] = R(answer, ts);
        if (makeLatest) {
            currentPhase = phase;
            currentAggRound = aggRound;
            latestId = id;
        }
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function aggregator() external view returns (address) {
        return address(this);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        R memory r = rounds[latestId];
        return (latestId, r.answer, r.updatedAt, r.updatedAt, latestId);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        R memory r = rounds[id];
        return (id, r.answer, r.updatedAt, r.updatedAt, id);
    }
}

// =============================================================================
// Round 2 Peripherals & Oracles Regression Tests
// =============================================================================

/// @notice Passing regression tests for confirmed Round 2 peripheral, fee/insurance,
///         handover, vault, and oracle fixes (CL-24, CL-26, CL-33, CL-36, CL-38, CL-39,
///         CL-42, CL-47, CL-53, CL-54, CL-55, CL-58, CL-61, CL-62, CL-63, DR-L007,
///         DR-L020, DR-L030).
contract R2_PeripheralsOraclesTest is BaseTest {
    bytes32 internal constant CL24_MKT = keccak256("R2-CL24-MKT");
    bytes32 internal constant CL36_MKT = keccak256("R2-CL36-MKT");
    bytes32 internal constant CL47_MKT6 = keccak256("R2-CL47-USDC6");
    bytes32 internal constant CL55_ASSET = keccak256("R2-CL55-H100");
    bytes32 internal constant CL55_MKT = keccak256("R2-CL55-H100-PERP");

    struct CL36Env {
        CollateralVault cv;
        MarketRegistry mr;
        ClearingHouse ch;
        InsuranceFund ifund;
        FeeRouter router;
        vAMM mVamm;
        MockOracle mOracle;
    }

    // =========================================================================
    // CL-24: CollateralVault.withdrawFor strict CEI + CH nonReentrant
    // =========================================================================

    function _setupCL24Market() internal returns (R2ReceiverCallbackToken rToken, MockOracle mOracle) {
        vm.startPrank(admin);
        rToken = new R2ReceiverCallbackToken();
        oracle.setSymbolPrice("RCBUSD", 1e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(rToken),
                baseUnit: 1e18,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "RCBUSD"
            })
        );
        mOracle = new MockOracle(100e18, 18);
        mOracle.setMarketRegistry(address(marketRegistry));
        vAMM v = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (address(clearingHouse), address(mOracle), 100e18, 10_000e18, LIQUIDITY_INDEX, 0, 100, 1e18)
                    )
                )
            )
        );
        v.setRegistry(address(marketRegistry));
        InsuranceFund f = new InsuranceFund(address(rToken), address(clearingHouse));
        FeeRouter r = new FeeRouter(address(rToken), address(f), treasury, address(clearingHouse), 5000, 5000);
        f.setFeeRouter(address(r), true);
        f.setAuthorized(address(clearingHouse), true);
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: CL24_MKT,
                vamm: address(v),
                oracle: address(mOracle),
                baseAsset: address(weth),
                quoteToken: address(rToken),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(r),
                insuranceFund: address(f)
            })
        );
        clearingHouse.setRiskParams(CL24_MKT, 1000, 500, 200, 0, 0, 0);
        vm.stopPrank();
    }

    function test_CL24_WithdrawForCEIBlocksReadOnlyReentrancy() public {
        (R2ReceiverCallbackToken rToken,) = _setupCL24Market();
        R2WithdrawCallbackObserver obs = new R2WithdrawCallbackObserver(clearingHouse, vault, address(rToken));
        rToken.setHookReceiver(address(obs), true);
        rToken.mint(address(obs), 1_000e18);
        obs.depositAll(1_000e18);

        obs.runWithdraw(1_000e18, bytes32(0), 0);

        // Strict CEI debits vault balance before safeTransfer invokes the receiver callback
        assertEq(obs.observedWalletBal(), 1_000e18, "wallet received withdrawn tokens");
        assertEq(obs.observedVaultBal(), 0, "vault balance already debited during callback");
        assertEq(obs.observedAccountVal(), 0, "getAccountValue sees post-debit balance during callback");
        assertEq(vault.balanceOf(address(obs), address(rToken)), 0, "vault balance zero after withdraw");
    }

    function test_CL24_WithdrawForNestedAddMarginBlockedByReentrancyGuard() public {
        (R2ReceiverCallbackToken rToken, MockOracle mOracle) = _setupCL24Market();
        R2WithdrawCallbackObserver obs = new R2WithdrawCallbackObserver(clearingHouse, vault, address(rToken));
        rToken.setHookReceiver(address(obs), true);
        rToken.mint(address(obs), 1_000e18);
        obs.depositAll(1_000e18);
        obs.openPos(CL24_MKT, true, 10e18);

        // Write 100e18 directly to ClearingHouse slot 27 (_owedPenaltyRaw[obs][CL24_MKT])
        bytes32 owedSlot = keccak256(abi.encode(CL24_MKT, keccak256(abi.encode(address(obs), uint256(27)))));
        vm.store(address(clearingHouse), owedSlot, bytes32(uint256(100e18)));
        assertEq(clearingHouse.liquidationPenaltyOwedUnits(address(obs), CL24_MKT), 100e18);

        mOracle.setPrice(94e18);
        assertTrue(clearingHouse.isLiquidatable(address(obs), CL24_MKT), "position should be liquidatable");

        uint256 balBefore = vault.balanceOf(address(obs), address(rToken));
        vm.expectRevert(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        obs.runWithdraw(50e18, CL24_MKT, 200e18);

        assertEq(vault.balanceOf(address(obs), address(rToken)), balBefore, "balance untouched on blocked reentry");
        assertEq(
            rToken.balanceOf(address(vault)),
            vault.totalBalances(address(rToken)),
            "no tokens stranded in vault"
        );
    }

    // =========================================================================
    // CL-26: Quote oracle outage fail-closed for funded vs non-reverting zero-bal
    // =========================================================================

    function test_CL26_QuoteOracleOutageFailsClosedFundedAndReturnsCleanlyWhenZeroBalance() public {
        fundAndDeposit(alice, 5_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        skipTime(10);

        // 1. Funded position (bal > 0 && reserved > 0) intentionally fails closed during quote oracle outage
        vm.mockCallRevert(
            address(oracle),
            abi.encodeWithSignature("getPrice(string)", "USDC"),
            abi.encode("stale")
        );
        vm.expectRevert();
        clearingHouse.isLiquidatable(alice, ETH_PERP);
        vm.expectRevert();
        clearingHouse.getMarginRatio(alice, ETH_PERP);

        vm.clearMockedCalls();
        vm.mockCall(
            address(oracle),
            abi.encodeWithSignature("getPrice(string)", "USDC"),
            abi.encode(uint256(0))
        );
        vm.expectRevert(ClearingHouse.QuoteTokenValuationUnavailable.selector);
        clearingHouse.isLiquidatable(alice, ETH_PERP);
        vm.expectRevert(ClearingHouse.QuoteTokenValuationUnavailable.selector);
        clearingHouse.getMarginRatio(alice, ETH_PERP);

        // 2. Zero-balance position (bal == 0) returns cleanly without reverting during quote oracle outage
        vm.clearMockedCalls();
        uint256 totalLiab = vault.totalBalances(address(usdc));
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), totalLiab);
        assertEq(vault.balanceOf(alice, address(usdc)), 0);

        vm.mockCallRevert(
            address(oracle),
            abi.encodeWithSignature("getPrice(string)", "USDC"),
            abi.encode("stale")
        );
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "zero-bal position liquidatable on revert outage");
        assertEq(clearingHouse.getMarginRatio(alice, ETH_PERP), 0, "zero-bal margin ratio 0 on revert outage");

        vm.clearMockedCalls();
        vm.mockCall(
            address(oracle),
            abi.encodeWithSignature("getPrice(string)", "USDC"),
            abi.encode(uint256(0))
        );
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "zero-bal position liquidatable on zero-px outage");
        assertEq(clearingHouse.getMarginRatio(alice, ETH_PERP), 0, "zero-bal margin ratio 0 on zero-px outage");
        vm.clearMockedCalls();
    }

    // =========================================================================
    // CL-33 / CL-67 / CL-68: getAccountValue reports true USD across quote tokens
    // =========================================================================

    function test_CL33_GetAccountValueReportsTrueUSDWithoutDiscontinuousJump() public {
        vm.startPrank(admin);
        oracle.setSymbolPrice("WETH", 3_000e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(weth),
                baseUnit: 1e18,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "WETH"
            })
        );
        MockOracle ethIdx = new MockOracle(1e18, 18);
        ethIdx.setMarketRegistry(address(marketRegistry));
        vAMM wVamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize,
                        (address(clearingHouse), address(ethIdx), 1e18, 1_000e18, LIQUIDITY_INDEX, 0, 100, 1e18)
                    )
                )
            )
        );
        wVamm.setRegistry(address(marketRegistry));
        InsuranceFund wFund = new InsuranceFund(address(weth), address(clearingHouse));
        FeeRouter wRouter = new FeeRouter(address(weth), address(wFund), treasury, address(clearingHouse), 5000, 5000);
        wFund.setFeeRouter(address(wRouter), true);
        wFund.setAuthorized(address(clearingHouse), true);
        bytes32 wMkt = keccak256("R2-CL33-GPU-WETH");
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: wMkt,
                vamm: address(wVamm),
                oracle: address(ethIdx),
                baseAsset: makeAddr("gpuBase"),
                quoteToken: address(weth),
                baseUnit: 1e18,
                feeBps: 10,
                feeRouter: address(wRouter),
                insuranceFund: address(wFund)
            })
        );
        clearingHouse.setRiskParams(wMkt, 1000, 500, 200, 0, 0, 0);
        vm.stopPrank();

        // Alice deposits 1,000 USDC ($1,000) and 10 WETH ($30,000) -> $31,000
        fundAndDeposit(alice, 1_000 * USDC_UNIT);
        weth.mint(alice, 10e18);
        vm.startPrank(alice);
        weth.approve(address(vault), 10e18);
        clearingHouse.deposit(address(weth), 10e18);
        vm.stopPrank();

        int256 valBeforeOpen = clearingHouse.getAccountValue(alice);
        assertEq(valBeforeOpen, 31_000e18, "before open: true USD equity ($31,000)");

        // Opening 1e18 long on GPU-WETH keeps valuation in true USD (no unit mixing drop)
        vm.prank(alice);
        clearingHouse.openPosition(wMkt, true, 1e18, 0, block.timestamp);
        int256 valWhileOpen = clearingHouse.getAccountValue(alice);
        assertGt(valWhileOpen, 30_950e18, "while open: stays in true USD (~$30,994)");
        assertLe(valWhileOpen, 31_000e18, "while open: bounded by initial equity minus fees/impact");

        // Closing the 1e18 position has no discontinuous jump
        vm.prank(alice);
        clearingHouse.closePosition(wMkt, 1e18, 0, block.timestamp);
        int256 valAfterClose = clearingHouse.getAccountValue(alice);
        assertGt(valAfterClose, 30_950e18, "after close: stays in true USD");
        assertApproxEqAbs(valAfterClose, valWhileOpen, 20e18, "no discontinuous jump across open/close");
    }

    // =========================================================================
    // CL-36: pushFeeEager >10% burn guard + sweep loss / handover freeze guard
    // =========================================================================

    function _deployCL36Env(address tokenAddr, uint16 tradeToFundBps) internal returns (CL36Env memory e) {
        vm.startPrank(admin);
        MockERC20 baseAsset = new MockERC20("Base", "BASE", 18);
        e.mOracle = new MockOracle(100e18, 18);
        e.mOracle.setSymbolPrice("TKN", 1e18);

        e.cv = new CollateralVault();
        e.cv.setOracle(address(e.mOracle));
        e.mr = new MarketRegistry();
        e.mOracle.setMarketRegistry(address(e.mr));

        ClearingHouse impl = new ClearingHouse(address(new ClearingHouseLogic()), address(new ClearingHouseFunding()));
        e.ch = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(impl),
                    abi.encodeWithSelector(ClearingHouse.initialize.selector, address(e.cv), address(e.mr), admin)
                )
            )
        );
        e.ifund = new InsuranceFund(tokenAddr, address(e.ch));
        e.router = new FeeRouter(tokenAddr, address(e.ifund), treasury, address(e.ch), tradeToFundBps, 5_000);
        e.ifund.setFeeRouter(address(e.router), true);
        e.cv.setClearinghouse(address(e.ch));
        e.mr.setClearingHouse(address(e.ch));

        e.cv.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: tokenAddr,
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 200,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "TKN"
            })
        );
        e.mVamm = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeWithSelector(
                        vAMM.initialize.selector,
                        address(e.ch),
                        address(e.mOracle),
                        100e18,
                        1_000_000e18,
                        uint128(1e24),
                        uint16(0),
                        100,
                        1e18
                    )
                )
            )
        );
        e.mVamm.setRegistry(address(e.mr));
        e.mr.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: CL36_MKT,
                vamm: address(e.mVamm),
                oracle: address(e.mOracle),
                baseAsset: address(baseAsset),
                quoteToken: tokenAddr,
                baseUnit: 1e18,
                feeBps: 10,
                feeRouter: address(e.router),
                insuranceFund: address(e.ifund)
            })
        );
        e.ch.setRiskParams(CL36_MKT, 1000, 500, 200, 0, 0, 0);
        e.ch.setHoldingFeeRate(CL36_MKT, 1000);
        vm.stopPrank();
    }

    function test_CL36_PushFeeEagerAbortsHighBurnAndBooksFeeForOwnerSweep() public {
        uint256 surcharge = 1_000;
        R2FlatSurchargeToken tkn = new R2FlatSurchargeToken(surcharge, 6);
        CL36Env memory e = _deployCL36Env(address(tkn), 5_000);
        address griefer = makeAddr("griefer");

        tkn.mint(alice, 10_000e6 + surcharge);
        vm.startPrank(alice);
        tkn.approve(address(e.cv), 10_000e6);
        e.ch.deposit(address(tkn), 10_000e6);

        uint256 supplyBefore = tkn.totalSupply();
        // Trade notional ~$1.0005 -> feeUnits = 1_001 raw units; surcharge (1_000) > 10% -> pushFeeEager aborts & books
        e.ch.openPosition(CL36_MKT, true, 0.010005e18, 0, block.timestamp);
        vm.stopPrank();

        assertEq(supplyBefore - tkn.totalSupply(), 0, "pushFeeEager aborted >10% burn with zero supply burned");
        assertGt(e.ch.pendingTradeFees(address(e.router), address(tkn)), surcharge, "fee booked in pendingTradeFees");
        assertEq(tkn.balanceOf(address(e.router)) + tkn.balanceOf(address(e.ifund)), 0, "no premature dust push");

        // Griefer cannot sweep burning fee; active owner can
        vm.prank(griefer);
        vm.expectRevert(ClearingHouse.SweepBurnsRevenue.selector);
        e.ch.sweepFees(address(e.router), address(tkn));

        vm.prank(admin);
        e.ch.sweepFees(address(e.router), address(tkn));
        assertEq(e.ch.pendingTradeFees(address(e.router), address(tkn)), 0, "active owner swept booked fee");
    }

    function test_CL36_OutgoingOwnerBlockedFromBurningSweepsDuringHandoverFreeze() public {
        uint256 surcharge = 1_000;
        R2FlatSurchargeToken tkn = new R2FlatSurchargeToken(surcharge, 6);
        CL36Env memory e = _deployCL36Env(address(tkn), 5_000);
        address newOwner = makeAddr("newOwner");

        for (uint256 i = 0; i < 2; i++) {
            address u = i == 0 ? alice : bob;
            tkn.mint(u, 500_000e6 + surcharge);
            vm.startPrank(u);
            tkn.approve(address(e.cv), 500_000e6);
            e.ch.deposit(address(tkn), 500_000e6);
            vm.stopPrank();
        }

        uint256 t = vm.getBlockTimestamp();
        vm.prank(bob);
        e.ch.openPosition(CL36_MKT, false, 0.005e18, 0, t);
        vm.prank(alice);
        e.ch.openPosition(CL36_MKT, true, 1e18, 0, t);
        e.mOracle.setPrice(99.1e18);

        vm.warp(t + 3600);
        e.ch.settleFunding(CL36_MKT, alice);
        uint256 surplusBefore = e.ch.fundingSurplus(CL36_MKT);
        uint256 pendingBefore = e.ch.pendingTradeFees(address(e.router), address(tkn));
        assertGt(surplusBefore, surcharge, "surplus accrued");
        assertGt(pendingBefore, surcharge, "pending trade fee accrued");

        // Start handover -> outgoing owner is no longer activeOwner()
        vm.prank(admin);
        e.ch.transferOwnership(newOwner);
        assertEq(e.ch.activeOwner(), address(0), "activeOwner zero while handover frozen");

        uint256 supplyBefore = tkn.totalSupply();
        vm.startPrank(admin);
        vm.expectRevert(HandoverOwnableUpgradeable.OwnershipHandoverPending.selector);
        e.ch.setHoldingFeeRate(CL36_MKT, 500);

        vm.expectRevert(ClearingHouse.SweepBurnsRevenue.selector);
        e.ch.sweepFundingSurplus(CL36_MKT);

        vm.expectRevert(ClearingHouse.SweepBurnsRevenue.selector);
        e.ch.sweepFees(address(e.router), address(tkn));
        vm.stopPrank();

        assertEq(tkn.totalSupply(), supplyBefore, "no surcharge burned during handover freeze");
        assertEq(e.ch.fundingSurplus(CL36_MKT), surplusBefore, "funding surplus preserved");
        assertEq(e.ch.pendingTradeFees(address(e.router), address(tkn)), pendingBefore, "pending fees preserved");
    }

    // =========================================================================
    // CL-38: FeeRouter tradeFundOwed / liqFundOwed prevents treasury sweep & catches up
    // =========================================================================

    function test_CL38_OZ5FlatSurchargeTracksOwedBlocksTreasurySweepAndCatchesUp() public {
        uint256 s = 10;
        address chAddr = makeAddr("cl38Ch");
        R2FlatSurchargeToken tkn = new R2FlatSurchargeToken(s, 6);
        InsuranceFund ifund = new InsuranceFund(address(tkn), chAddr);
        FeeRouter router = new FeeRouter(address(tkn), address(ifund), treasury, chAddr, 10_000, 10_000);
        ifund.setFeeRouter(address(router), true);

        // Push 1: actualAmount == s (10) -> budget exhausted -> deferred to tradeFundOwed
        tkn.mint(address(router), s);
        vm.expectEmit(false, false, false, true, address(router));
        emit IFeeRouter.TradeFeeRouted(s, 0, 0);
        vm.prank(chAddr);
        router.onTradeFee(s);

        assertEq(router.tradeFundOwed(), s, "deferred fund share recorded in tradeFundOwed");
        assertEq(tkn.balanceOf(address(ifund)), 0);

        // Even with extra balance to cover transfer surcharge, treasury cannot sweep owed fund share
        tkn.mint(address(router), s);
        vm.prank(treasury);
        vm.expectRevert(bytes("FR: owed to fund"));
        router.withdrawTreasury(treasury, 1);

        // Push 2: routes against combined target (share + owed) and catches up InsuranceFund
        vm.prank(chAddr);
        router.onTradeFee(s);
        assertEq(tkn.balanceOf(address(ifund)), 10, "InsuranceFund caught up on next route");
        assertEq(router.tradeFundOwed(), 0, "tradeFundOwed cleared after catch-up");

        // Remaining 8 pushes of 10 -> 4 more catch-ups (total 50 delivered to InsuranceFund)
        for (uint256 i = 0; i < 8; i++) {
            tkn.mint(address(router), s);
            vm.prank(chAddr);
            router.onTradeFee(s);
        }
        assertEq(tkn.balanceOf(address(ifund)), 50, "InsuranceFund received 50 across 10 pushes");
        assertEq(tkn.balanceOf(address(router)), 0, "no fund share diverted to treasury");
        assertEq(router.tradeFundOwed(), 0);
    }

    function test_CL38_NonOZ5FlatSurchargeWithPriorTreasuryTracksLiqOwedAndCatchesUp() public {
        uint256 s = 10;
        address chAddr = makeAddr("cl38CustomCh");
        R2CustomMsgFlatSurchargeToken tkn = new R2CustomMsgFlatSurchargeToken(s);
        InsuranceFund ifund = new InsuranceFund(address(tkn), chAddr);
        FeeRouter router = new FeeRouter(address(tkn), address(ifund), treasury, chAddr, 5_000, 10_000);
        ifund.setFeeRouter(address(router), true);

        // Initial trade fee builds 40 treasury reserve
        tkn.mint(address(router), 100);
        vm.prank(chAddr);
        router.onTradeFee(100);
        assertEq(tkn.balanceOf(address(ifund)), 50);
        assertEq(tkn.balanceOf(address(router)), 40);

        // Liq penalty of 10 (<= s) defers to liqFundOwed instead of becoming withdrawable treasury
        tkn.mint(address(router), s);
        vm.prank(chAddr);
        router.onLiquidationPenalty(s);
        assertEq(router.liqFundOwed(), s, "liq penalty deferred to liqFundOwed");

        // Treasury cannot sweep into the 10 owed to fund (31 + 10 surcharge = 41 leaves 9 < 10)
        vm.prank(treasury);
        vm.expectRevert(bytes("FR: owed to fund"));
        router.withdrawTreasury(treasury, 31);

        // Next liq penalty of 10 catches up InsuranceFund (+10) while keeping 40 treasury intact
        tkn.mint(address(router), s);
        vm.prank(chAddr);
        router.onLiquidationPenalty(s);
        assertEq(tkn.balanceOf(address(ifund)), 60, "InsuranceFund caught up on next liq penalty");
        assertEq(router.liqFundOwed(), 0, "liqFundOwed cleared");
        assertEq(tkn.balanceOf(address(router)), 40, "prior treasury reserve preserved");
    }

    function test_CL38_RoundedUpProportionalSurchargeTracksOwedAndCatchesUp() public {
        address chAddr = makeAddr("cl38PctCh");
        R2RoundedUpPctSurchargeToken tkn = new R2RoundedUpPctSurchargeToken();
        InsuranceFund ifund = new InsuranceFund(address(tkn), chAddr);
        FeeRouter router = new FeeRouter(address(tkn), address(ifund), treasury, chAddr, 10_000, 10_000);
        ifund.setFeeRouter(address(router), true);

        for (uint256 i = 0; i < 50; i++) {
            tkn.mint(address(router), 1);
            vm.prank(chAddr);
            router.onTradeFee(1);
        }

        // Every pair of 1-unit pushes pays 1 (cost 2) to InsuranceFund -> 25 delivered, 0 diverted
        assertEq(tkn.balanceOf(address(ifund)), 25, "InsuranceFund caught up across 1-unit pushes");
        assertEq(tkn.balanceOf(address(router)), 0, "no fund share diverted to treasury");
        assertEq(router.tradeFundOwed(), 0);
    }

    // =========================================================================
    // CL-39: BudgetedTransfer._attempt gasleft() OOG guard
    // =========================================================================

    function test_CL39_GasStarveCannotTruncateInsuranceFundPayout() public {
        address chAddr = makeAddr("cl39Ch");
        R2SteppedHeavyToken tkn = new R2SteppedHeavyToken();
        InsuranceFund ifund = new InsuranceFund(address(tkn), chAddr);

        tkn.mint(alice, 1_700);
        vm.startPrank(alice);
        tkn.approve(address(ifund), 1_000);
        ifund.donate(1_000);
        vm.stopPrank();

        uint256 baseSnap = vm.snapshotState();

        uint256 g0 = gasleft();
        vm.prank(chAddr);
        uint256 fullPaid = ifund.payout(bob, 1_000);
        uint256 gFull = g0 - gasleft();
        assertEq(fullPaid, 1_000, "full-gas payout delivers all 1_000");

        vm.revertToState(baseSnap);

        // No reduced gas limit may commit a truncated payout (< 1_000)
        uint256 step = 25_000;
        for (uint256 g = gFull; g > step; g -= step) {
            uint256 s = vm.snapshotState();
            vm.prank(chAddr);
            (bool ok, bytes memory ret) =
                address(ifund).call{gas: g}(abi.encodeCall(InsuranceFund.payout, (bob, 1_000)));
            if (ok) {
                uint256 paid = abi.decode(ret, (uint256));
                assertEq(paid, 1_000, "gas-starved payout must not succeed truncated");
            }
            vm.revertToState(s);
        }
    }

    function test_CL39_GasStarveCannotDivertFeeRouterShareToTreasury() public {
        address chAddr = makeAddr("cl39RouterCh");
        R2SteppedHeavyToken tkn = new R2SteppedHeavyToken();
        InsuranceFund ifund = new InsuranceFund(address(tkn), chAddr);
        FeeRouter router = new FeeRouter(address(tkn), address(ifund), treasury, chAddr, 10_000, 10_000);
        ifund.setFeeRouter(address(router), true);

        tkn.mint(address(router), 1_000);
        uint256 baseSnap = vm.snapshotState();

        uint256 g0 = gasleft();
        vm.prank(chAddr);
        router.onTradeFee(1_000);
        uint256 gFull = g0 - gasleft();
        assertEq(tkn.balanceOf(address(ifund)), 1_000, "full-gas routes all 1_000 to fund");
        assertEq(tkn.balanceOf(address(router)), 0, "full-gas leaves 0 for treasury");

        vm.revertToState(baseSnap);

        // No reduced gas limit may commit a truncated fund share / divert to treasury
        uint256 step = 25_000;
        for (uint256 g = gFull; g > step; g -= step) {
            uint256 s = vm.snapshotState();
            vm.prank(chAddr);
            (bool ok,) = address(router).call{gas: g}(abi.encodeCall(FeeRouter.onTradeFee, (1_000)));
            if (ok) {
                assertEq(tkn.balanceOf(address(ifund)), 1_000, "gas-starved route must not truncate fund share");
                assertEq(tkn.balanceOf(address(router)), 0, "gas-starved route must not divert to treasury");
            }
            vm.revertToState(s);
        }
    }

    // =========================================================================
    // CL-42: FeeRouter.setInsuranceFund pending-fees & clearinghouse parity checks
    // =========================================================================

    function test_CL42_SetInsuranceFundBlocksPendingFeesAndMismatchedCH() public {
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 10_000);

        fundAndDeposit(alice, 100_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, vm.getBlockTimestamp());

        vm.warp(vm.getBlockTimestamp() + 1 hours);
        clearingHouse.settleFunding(ETH_PERP, alice);

        uint256 pendingBefore = clearingHouse.pendingTradeFees(address(feeRouter), address(usdc));
        assertGt(pendingBefore, 0, "pending fees accrued under old fund");

        vm.startPrank(admin);
        InsuranceFund fund2 = new InsuranceFund(address(usdc), address(clearingHouse));
        FeeRouter router2 = new FeeRouter(
            address(usdc), address(fund2), treasury, address(clearingHouse), FEE_TO_INSURANCE_BPS, FEE_TO_INSURANCE_BPS
        );
        fund2.setFeeRouter(address(router2), true);
        fund2.setFeeRouter(address(feeRouter), true);

        marketRegistry.setMarketParams(ETH_PERP, TRADE_FEE_BPS, address(router2), address(fund2));
        assertEq(feeRouter.liveMarketCount(), 0, "old router has 0 live markets");

        // Retargeting old feeRouter while fees are still pending in ClearingHouse reverts
        vm.expectRevert(bytes("FR: pending fees"));
        feeRouter.setInsuranceFund(address(fund2));
        vm.stopPrank();

        // Sweep pending fees -> old insuranceFund receives its earned share
        uint256 oldFundBefore = usdc.balanceOf(address(insuranceFund));
        uint256 expectedFundShare = (pendingBefore * FEE_TO_INSURANCE_BPS) / 10_000;
        vm.prank(makeAddr("sweeper"));
        clearingHouse.sweepFees(address(feeRouter), address(usdc));
        assertEq(clearingHouse.pendingTradeFees(address(feeRouter), address(usdc)), 0);
        assertEq(usdc.balanceOf(address(insuranceFund)) - oldFundBefore, expectedFundShare, "old fund paid");

        // Mismatched ClearingHouse fund is rejected by setInsuranceFund
        vm.startPrank(admin);
        InsuranceFund wrongChFund = new InsuranceFund(address(usdc), makeAddr("otherCH"));
        vm.expectRevert(bytes("FR: fund CH mismatch"));
        feeRouter.setInsuranceFund(address(wrongChFund));

        // Once pending fees are swept, valid same-CH fund2 succeeds
        feeRouter.setInsuranceFund(address(fund2));
        vm.stopPrank();
        assertEq(feeRouter.insuranceFund(), address(fund2));
    }

    // =========================================================================
    // CL-47: CollateralVault._pull received > 0 & _creditDeposit strict growth
    // =========================================================================

    function test_CL47_HundredPctFeeDustDepositRevertsWithoutBurningTokens() public {
        R2RecipientFlatFeeToken rff = new R2RecipientFlatFeeToken(100);
        vm.startPrank(admin);
        oracle.setSymbolPrice("RFF", 1e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(rff),
                baseUnit: 1e18,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: type(uint256).max,
                accountCap: type(uint256).max,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "RFF"
            })
        );
        vm.stopPrank();

        rff.mint(alice, 100);
        vm.startPrank(alice);
        rff.approve(address(vault), 100);
        vm.expectRevert(bytes("CV: received=0"));
        clearingHouse.deposit(address(rff), 100);
        vm.stopPrank();

        assertEq(rff.balanceOf(alice), 100, "alice tokens preserved on revert");
        assertEq(vault.balanceOf(alice, address(rff)), 0);
    }

    function test_CL47_ZeroGrowthDepositAndDepositMarginRevertAtSubRayIndex() public {
        vm.startPrank(admin);
        MockERC20 usdc6 = new MockERC20("USD Coin", "USDC6", 6);
        oracle.setSymbolPrice("USDC6", 1e18);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc6),
                baseUnit: 1e6,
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

        InsuranceFund fund6 = new InsuranceFund(address(usdc6), address(clearingHouse));
        FeeRouter router6 = new FeeRouter(address(usdc6), address(fund6), treasury, address(clearingHouse), 5_000, 5_000);
        fund6.setFeeRouter(address(router6), true);

        MockOracle idxOracle = new MockOracle(100e18, 18);
        idxOracle.setMarketRegistry(address(marketRegistry));
        vAMM vamm6 = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeWithSelector(
                        vAMM.initialize.selector,
                        address(clearingHouse),
                        address(idxOracle),
                        100e18,
                        1_000_000e18,
                        LIQUIDITY_INDEX,
                        uint16(0),
                        100,
                        1e18
                    )
                )
            )
        );
        vamm6.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: CL47_MKT6,
                vamm: address(vamm6),
                oracle: address(idxOracle),
                baseAsset: address(weth),
                quoteToken: address(usdc6),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(router6),
                insuranceFund: address(fund6)
            })
        );
        clearingHouse.setRiskParams(CL47_MKT6, 1000, 500, 200, 0, 0, 0);
        vm.stopPrank();

        usdc6.mint(alice, 10_100_000);
        vm.startPrank(alice);
        usdc6.approve(address(vault), 10_100_000);
        clearingHouse.deposit(address(usdc6), 10_100_000);
        clearingHouse.openPosition(CL47_MKT6, true, 1e18, 0, vm.getBlockTimestamp());
        vm.stopPrank();

        usdc6.mint(bob, 999_900_000);
        vm.startPrank(bob);
        usdc6.approve(address(vault), 999_900_000);
        clearingHouse.deposit(address(usdc6), 999_900_000);
        vm.stopPrank();

        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc6), 404e6);
        assertEq(vault.lossIndex(address(usdc6)), 0.6e27);
        assertEq(vault.balanceOf(alice, address(usdc6)), 6_060_000);

        // Both depositMargin and deposit of 1 unit revert with "CV: dust deposit" for non-zero holder
        usdc6.mint(alice, 1);
        vm.startPrank(alice);
        usdc6.approve(address(vault), 1);
        vm.expectRevert(bytes("CV: dust deposit"));
        clearingHouse.depositMargin(CL47_MKT6, 1);

        vm.expectRevert(bytes("CV: dust deposit"));
        clearingHouse.deposit(address(usdc6), 1);
        vm.stopPrank();

        assertEq(usdc6.balanceOf(alice), 1, "alice dust unit not burned");
    }

    // =========================================================================
    // CL-53: Oracle MAX_STALE_PERIOD cap, updatedAt == 0 & future timestamp check
    // =========================================================================

    function test_CL53_BoundedStalePeriodAndUpdatedAtZeroValidation() public {
        uint256 t0 = 1_000_000;
        vm.warp(t0);

        Oracle o = new Oracle();
        R2CL53Feed feed = new R2CL53Feed();
        feed.set(1e8, t0, 0); // incomplete round (updatedAt == 0)

        // 1. Stale period capped at MAX_STALE_PERIOD (30 days)
        uint256 maxStale = o.MAX_STALE_PERIOD();
        vm.expectRevert(Oracle_IncompatibleFeed.selector);
        o.setPriceStalePeriodForToken("USDC", type(uint256).max);
        vm.expectRevert(Oracle_IncompatibleFeed.selector);
        o.setPriceStalePeriodForToken("USDC", maxStale + 1);

        o.setPriceStalePeriodForToken("USDC", 600);

        // 2. setPriceFeed rejects updatedAt == 0 when stale period is configured
        vm.expectRevert(Oracle_IncompatibleFeed.selector);
        o.setPriceFeed("USDC", address(feed));

        // 3. Even if feed transitions to updatedAt == 0 later, getPrice reverts PriceIsStale()
        feed.set(1e8, t0, t0);
        o.setPriceFeed("USDC", address(feed));
        assertEq(o.getPrice("USDC"), 1e18);

        feed.set(1e8, t0, 0);
        vm.expectRevert(PriceIsStale.selector);
        o.getPrice("USDC");
    }

    function test_CL53_FutureUpdatedAtRevertsPriceIsStaleNotArithmeticPanic() public {
        uint256 t0 = 1_000_000;
        vm.warp(t0);

        Oracle o = new Oracle();
        R2CL53Feed feed = new R2CL53Feed();
        feed.set(1e8, t0, t0);
        o.setPriceFeed("USDC", address(feed));
        o.setPriceStalePeriodForToken("USDC", 600);

        // Future updatedAt reverts cleanly with PriceIsStale() instead of arithmetic underflow panic
        feed.set(1e8, t0, t0 + 10);
        vm.expectRevert(PriceIsStale.selector);
        o.getPrice("USDC");
    }

    // =========================================================================
    // CL-54: Oracle.setPriceFeed bounds check & setSequencerUptimeFeed domain check
    // =========================================================================

    function test_CL54_SetPriceFeedRejectsClampedAndBrokenAggregatorFeeds() public {
        uint256 t0 = 1_000_000;
        vm.warp(t0);

        Oracle o = new Oracle();
        R2CL54ClampedFeed healthy = new R2CL54ClampedFeed(1e8, t0);
        o.setPriceFeed("USDC", address(healthy));
        o.setPriceStalePeriodForToken("USDC", 600);
        assertEq(o.getPrice("USDC"), 1e18);

        // 1. Feed pinned at minAnswer is rejected by setPriceFeed
        R2CL54ClampedFeed clamped = new R2CL54ClampedFeed(1e6, t0);
        vm.expectRevert(Oracle_IncompatibleFeed.selector);
        o.setPriceFeed("USDC", address(clamped));

        // 2. Feed with aggregator lacking minAnswer/maxAnswer is rejected by setPriceFeed
        R2CL54BrokenAggFeed brokenAgg = new R2CL54BrokenAggFeed(t0);
        vm.expectRevert(Oracle_IncompatibleFeed.selector);
        o.setPriceFeed("USDC", address(brokenAgg));

        // Healthy feed remained untouched
        assertEq(o.getPrice("USDC"), 1e18);
    }

    function test_CL54_SetSequencerUptimeFeedRejectsPriceFeedAndAvoidsSpuriousWindow() public {
        uint256 t0 = 1_000_000;
        vm.warp(t0);

        Oracle o = new Oracle();
        R2CL54ClampedFeed usdcFeed = new R2CL54ClampedFeed(1e8, t0);
        R2CL54ClampedFeed ethPriceFeed = new R2CL54ClampedFeed(3000e8, t0);
        o.setPriceFeed("USDC", address(usdcFeed));
        o.setPriceStalePeriodForToken("USDC", 600);

        // Chainlink price feed (answer = 3000e8 not in {0, 1}) is rejected
        vm.expectRevert(Oracle_IncompatibleFeed.selector);
        o.setSequencerUptimeFeed(address(ethPriceFeed));

        // Prices remain readable and no reaction window was triggered
        assertEq(o.getPrice("USDC"), 1e18);
        assertEq(o.sequencerRestoredAt(), 0);

        // Setting a valid healthy uptime feed succeeds cleanly with sequencerRestoredAt == 0
        R2CL54UptimeUpFeed realUp = new R2CL54UptimeUpFeed(t0 - 10_000);
        o.setSequencerUptimeFeed(address(realUp));
        assertEq(o.sequencerRestoredAt(), 0, "no spurious reaction window on healthy uptime feed");
        assertEq(o.getPrice("USDC"), 1e18);
    }

    // =========================================================================
    // CL-55: CuOracle cross-slot stale reveal does not overwrite or inherit timestamp
    // =========================================================================

    function test_CL55_CrossSlotStaleRevealClearsSlotWithoutOverwritingOrExtendingLockout() public {
        uint256 tStart = 10_000;
        vm.warp(tStart);

        address pub = makeAddr("cl55Publisher");
        address pub2 = makeAddr("cl55Publisher2");
        address anchor = makeAddr("cl55Anchor");
        uint256 maxAge = 3600; // handoverPriceBound() = 1800s

        vm.startPrank(admin);
        CuOracle cu = new CuOracle(admin, 1);
        cu.registerAsset(CL55_ASSET);
        cu.grantRole(pub);
        cu.grantRole(pub2);
        cu.setAnchorPublisher(anchor);
        cu.setMarketRegistry(address(marketRegistry));
        vm.stopPrank();

        vm.prank(anchor);
        cu.acceptAnchorPublisher();

        // Seed initial price $100
        _cuReveal(cu, admin, CL55_ASSET, 100e18, bytes32(uint256(1)));

        vm.startPrank(admin);
        CuOracleAdapter adapter = new CuOracleAdapter(address(cu), CL55_ASSET, maxAge);
        bytes memory init = abi.encodeWithSelector(
            vAMM.initialize.selector,
            address(clearingHouse),
            address(adapter),
            100e18,
            INITIAL_BASE_RESERVE,
            LIQUIDITY_INDEX,
            VAMM_FEE_BPS,
            FUNDING_MAX_BPS_PER_HOUR,
            FUNDING_K
        );
        vAMM gpuVamm = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        gpuVamm.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: CL55_MKT,
                vamm: address(gpuVamm),
                oracle: address(adapter),
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: address(feeRouter),
                insuranceFund: address(insuranceFund)
            })
        );
        assertEq(cu.handoverPriceBound(), 1800);

        cu.transferOwnership(alice);
        vm.stopPrank();

        // 1. Anchor commits P_old = $100 at tCommit
        uint256 tCommit = vm.getBlockTimestamp();
        bytes32 anchorNonce = bytes32(uint256(2));
        vm.prank(anchor);
        cu.commitPrice(CL55_ASSET, keccak256(abi.encodePacked(uint256(100e18), anchorNonce)), block.timestamp);

        // 2. Publisher commits & reveals fresh price $101 at pubCommitTs = tCommit + 1798
        uint256 pubCommitTs = tCommit + 1798;
        vm.warp(pubCommitTs);
        bytes32 pubNonce = bytes32(uint256(3));
        vm.prank(pub);
        cu.commitPrice(CL55_ASSET, keccak256(abi.encodePacked(uint256(101e18), pubNonce)), block.timestamp);
        vm.warp(pubCommitTs + 1);
        vm.prank(pub);
        cu.updatePrices(CL55_ASSET, 101e18, pubNonce);
        uint256 histCountBefore = adapter.priceUpdateCount();

        // 3. At tCommit + 1800, anchor suspends pub and reveals its stale commit (commitTime < prevTime)
        vm.warp(tCommit + 1800);
        vm.startPrank(anchor);
        cu.suspendPublisher(pub);
        cu.updatePrices(CL55_ASSET, 100e18, anchorNonce);
        vm.stopPrank();

        // Slot cleared without overwriting live price, timestamp, history, or anchor-slot lockout
        (bytes32 remCommit, uint256 remTs) = cu.anchorCommitOf(CL55_ASSET);
        assertEq(remCommit, bytes32(0), "anchor commit slot cleared");
        assertEq(remTs, 0);

        CuOracle.PriceData memory latest = cu.getLatestPrice(CL55_ASSET);
        assertEq(latest.price, 101e18, "stale anchor reveal did not overwrite fresher publisher price");
        assertEq(latest.lastUpdatedAt, pubCommitTs, "fresh publisher timestamp preserved");
        assertEq(adapter.priceUpdateCount(), histCountBefore, "no stale history entry recorded");
        assertFalse(cu.publisherSuspended(pub, CL55_ASSET), "no anchor-slot lockout from unpublished stale reveal");

        // R1-P2-A: Stale regular-publisher reveal (!publish) must NOT overwrite _lastPublisherPrices
        // or block the anchor publisher from refreshing its own live price within handover.
        vm.warp(tCommit + 1810);
        bytes32 stalePubNonce = bytes32(uint256(4));
        // Publisher2 commits $100.50 before anchor commits & reveals $101.90 (within 1.9% full band)
        vm.prank(pub2);
        cu.commitPrice(CL55_ASSET, keccak256(abi.encodePacked(uint256(100.5e18), stalePubNonce)), block.timestamp);
        vm.warp(tCommit + 1812);
        bytes32 anchorMoveNonce = bytes32(uint256(5));
        vm.prank(anchor);
        cu.commitPrice(CL55_ASSET, keccak256(abi.encodePacked(uint256(101.9e18), anchorMoveNonce)), block.timestamp);
        vm.warp(tCommit + 1814);
        vm.prank(anchor);
        cu.updatePrices(CL55_ASSET, 101.9e18, anchorMoveNonce);
        assertEq(cu.getLatestPrice(CL55_ASSET).price, 101.9e18, "anchor published $101.90");

        // Publisher2 reveals stale $100.50 commit (commitTime < anchor commitTime -> !publish):
        // must clear slot without pinning half-band reference to $100.50
        vm.warp(tCommit + 1815);
        vm.prank(pub2);
        cu.updatePrices(CL55_ASSET, 100.5e18, stalePubNonce);
        assertEq(cu.getLatestPrice(CL55_ASSET).price, 101.9e18, "stale publisher reveal did not overwrite $101.90");

        // Anchor can immediately refresh $101.90 (would have reverted PriceMoveTooLarge if $100.50 pinned half-band!)
        vm.warp(tCommit + 1816);
        bytes32 anchorRefreshNonce = bytes32(uint256(6));
        vm.prank(anchor);
        cu.commitPrice(CL55_ASSET, keccak256(abi.encodePacked(uint256(101.9e18), anchorRefreshNonce)), block.timestamp);
        vm.warp(tCommit + 1818);
        vm.prank(anchor);
        cu.updatePrices(CL55_ASSET, 101.9e18, anchorRefreshNonce);
        assertEq(cu.getLatestPrice(CL55_ASSET).price, 101.9e18, "anchor refresh at $101.90 succeeded cleanly");
    }

    function _cuReveal(CuOracle cu, address who, bytes32 assetId, uint256 px, bytes32 nonce) internal {
        vm.warp(vm.getBlockTimestamp() + 2);
        vm.prank(who);
        cu.commitPrice(assetId, keccak256(abi.encodePacked(px, nonce)), block.timestamp);
        vm.warp(vm.getBlockTimestamp() + 2);
        vm.prank(who);
        cu.updatePrices(assetId, px, nonce);
    }

    // =========================================================================
    // CL-58: CollateralVault._tryPrice low-level staticcall handles <32B return
    // =========================================================================

    function test_CL58_ShortReturningOracleSkippedCleanlyInAccountValuationViews() public {
        R2ShortReturnOracle shortOracle = new R2ShortReturnOracle();

        assertEq(vault.totalBalances(address(usdc)), 0);
        vm.prank(admin);
        vault.setOracle(address(shortOracle));

        fundAndDeposit(alice, 100e18);
        assertEq(vault.balanceOf(alice, address(usdc)), 100e18);

        // Both views skip the unreadable short-returning feed cleanly instead of panicking
        assertEq(vault.getAccountCollateralValueX18(alice), 0, "vault view returns 0 cleanly");
        assertEq(clearingHouse.getAccountValue(alice), 0, "CH getAccountValue returns 0 cleanly");
    }

    // =========================================================================
    // CL-61: AdminHandoverRules blocks beginDefaultAdminTransfer on pending delay
    // =========================================================================

    function test_CL61_PendingDelayReductionBlocksBeginDefaultAdminTransfer() public {
        uint256 t0 = 1_000_000;
        vm.warp(t0);

        address newAdmin = makeAddr("newMultisig");
        CollateralVault cv = new CollateralVault();
        MarketRegistry mr = new MarketRegistry();

        // Raise defaultAdminDelay to 9 days (<= MAX_ADMIN_DELAY)
        cv.changeDefaultAdminDelay(9 days);
        mr.changeDefaultAdminDelay(9 days);

        vm.warp(t0 + 5 days + 1);
        assertEq(cv.defaultAdminDelay(), 9 days);

        // Schedule a reduction back to 1 day -> delaySchedule != 0
        cv.changeDefaultAdminDelay(1 days);
        mr.changeDefaultAdminDelay(1 days);

        // beginDefaultAdminTransfer MUST revert while a delay change is pending
        vm.warp(t0 + 6 days + 2);
        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        cv.beginDefaultAdminTransfer(newAdmin);

        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        mr.beginDefaultAdminTransfer(newAdmin);
    }

    function test_CL61_SameBlockCancelFreezesAdminPreventingBackdoorRoleInjection() public {
        vm.warp(1_000_000);
        address newAdmin = makeAddr("newMultisig");
        address guardian = makeAddr("guardian");
        address backdoor = makeAddr("backdoor");
        CollateralVault cv = new CollateralVault();
        cv.grantRole(cv.VAULT_ADMIN_ROLE(), guardian);

        cv.beginDefaultAdminTransfer(newAdmin);
        cv.cancelDefaultAdminTransfer();

        // Cooldown immediately freezes DEFAULT_ADMIN_ROLE so no backdoor role can be granted
        assertEq(cv.adminHandoverCooldownUntil(), 1_000_000 + cv.HANDOVER_CANCEL_DELAY());
        bytes32 vaultAdminRole = cv.VAULT_ADMIN_ROLE();
        vm.expectRevert(AdminHandoverRules.AdminHandoverPending.selector);
        cv.grantRole(vaultAdminRole, backdoor);
    }

    // =========================================================================
    // CL-62: ClearingHouse blocks owner liquidator whitelisting & frozen liquidation
    // =========================================================================

    function test_CL62_OwnerCannotBeWhitelistedOrLiquidateDuringHandoverAndCooldown() public {
        address incomingMultisig = makeAddr("incomingMultisig");
        address thirdAdmin = makeAddr("thirdAdmin");

        // Layer 1: owner cannot whitelist itself as liquidator
        vm.prank(admin);
        vm.expectRevert(ClearingHouse.InvalidAdmin.selector);
        clearingHouse.setWhitelistedLiquidator(admin, true);

        // Setup a liquidatable position for Alice
        fundAndDeposit(alice, 120e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);

        fundAndDeposit(bob, 500_000e18);
        vm.prank(bob);
        clearingHouse.openPosition(ETH_PERP, false, 20e18, 0, block.timestamp);

        setOraclePrice(vamm.getMarkPrice());
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "alice must be liquidatable");

        uint256 snap = vm.snapshotState();

        // Layer 2: L-26 blocks nominating a whitelisted liquidator as pendingOwner directly,
        // and even if a whitelisted address is owner in legacy storage, it cannot start handover until unwhitelisted
        vm.startPrank(admin);
        clearingHouse.setWhitelistedLiquidator(incomingMultisig, true);
        vm.expectRevert(ClearingHouse.InvalidAdmin.selector);
        clearingHouse.transferOwnership(incomingMultisig);
        clearingHouse.setWhitelistedLiquidator(incomingMultisig, false);
        clearingHouse.transferOwnership(incomingMultisig);
        vm.stopPrank();

        vm.prank(incomingMultisig);
        clearingHouse.acceptOwnership();
        assertEq(clearingHouse.owner(), incomingMultisig);

        // Simulate legacy storage where owner is also whitelisted in slot 2
        bytes32 legacyWlSlot = keccak256(abi.encode(incomingMultisig, uint256(2)));
        vm.store(address(clearingHouse), legacyWlSlot, bytes32(uint256(1)));
        assertTrue(clearingHouse.whitelistedLiquidators(incomingMultisig));

        vm.prank(incomingMultisig);
        vm.expectRevert(ClearingHouse.InvalidAdmin.selector);
        clearingHouse.transferOwnership(thirdAdmin);

        vm.prank(incomingMultisig);
        clearingHouse.setWhitelistedLiquidator(incomingMultisig, false);
        vm.prank(incomingMultisig);
        clearingHouse.transferOwnership(thirdAdmin);
        assertEq(clearingHouse.pendingOwner(), thirdAdmin);

        vm.revertToState(snap);

        // Layer 3: even if owner is whitelisted in legacy storage (slot 2), liquidate() reverts during
        // both pending handover and the 7-day cancel cooldown
        vm.prank(admin);
        clearingHouse.transferOwnership(incomingMultisig);

        bytes32 wlSlot = keccak256(abi.encode(admin, uint256(2)));
        vm.store(address(clearingHouse), wlSlot, bytes32(uint256(1)));
        assertTrue(clearingHouse.whitelistedLiquidators(admin));

        vm.prank(admin);
        vm.expectRevert(ClearingHouse.NotWhitelistedLiquidator.selector);
        clearingHouse.liquidate(alice, ETH_PERP, 1e17, 0);

        vm.prank(admin);
        clearingHouse.transferOwnership(address(0));
        assertGt(clearingHouse.handoverCooldownUntil(), block.timestamp);

        vm.prank(admin);
        vm.expectRevert(ClearingHouse.NotWhitelistedLiquidator.selector);
        clearingHouse.liquidate(alice, ETH_PERP, 1e17, 0);
    }

    // =========================================================================
    // CL-63: InsuranceFund blocks handover while owner holds role & blocks frozen payout
    // =========================================================================

    function test_CL63_OutgoingOwnerBlockedFromHandoverWhileAuthorizedAndCannotDrain() public {
        address incomingMultisig = makeAddr("incomingMultisig");
        uint256 fundBal = insuranceFund.balance();
        assertEq(fundBal, 100_000e18);

        // 1. Outgoing owner holding payout authorization cannot start ownership handover
        vm.startPrank(admin);
        insuranceFund.setAuthorized(admin, true);
        vm.expectRevert(bytes("IF: owner has role"));
        insuranceFund.transferOwnership(incomingMultisig);

        // 2. After revoking its own role, handover starts and outgoing owner cannot re-authorize or drain
        insuranceFund.setAuthorized(admin, false);
        insuranceFund.transferOwnership(incomingMultisig);

        vm.expectRevert(HandoverOwnable.OwnershipHandoverPending.selector);
        insuranceFund.setAuthorized(admin, true);

        vm.expectRevert(bytes("IF: not authorized"));
        insuranceFund.payout(admin, fundBal / 2);

        // 3. Even after cancelling into 7-day cooldown, outgoing owner cannot re-authorize or drain
        insuranceFund.transferOwnership(address(0));
        assertGt(insuranceFund.handoverCooldownUntil(), block.timestamp);

        vm.expectRevert(HandoverOwnable.OwnershipHandoverPending.selector);
        insuranceFund.setAuthorized(admin, true);

        vm.expectRevert(bytes("IF: not authorized"));
        insuranceFund.payout(admin, fundBal / 2);
        vm.stopPrank();

        assertEq(insuranceFund.balance(), fundBal, "100% of InsuranceFund reserves preserved");
    }

    // =========================================================================
    // DR-L007: CollateralVault.setOracle & symbol switch trigger 30m reaction window
    // =========================================================================

    function test_DR_L007_SetOracleRecoveryEnforcesLiquidationReactionWindow() public {
        vm.warp(1_000_000);

        vm.startPrank(admin);
        Oracle oldOracle = new Oracle();
        R2L007Feed oldFeed = new R2L007Feed(8);
        oldFeed.push(1e8);
        oldOracle.setPriceFeed("USDC", address(oldFeed));
        oldOracle.setPriceStalePeriodForToken("USDC", 10 minutes);
        vault.setOracle(address(oldOracle));
        clearingHouse.setRiskParams(ETH_PERP, 1000, 500, 250, PENALTY_CAP, 0, 0);
        vm.stopPrank();

        fundAndDeposit(alice, 3_000 * USDC_UNIT);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        uint256 free = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        if (free > 0) clearingHouse.withdraw(address(usdc), free);
        vm.stopPrank();

        // Quote feed goes stale; index falls 6.5% so Alice is below MMR
        vm.warp(block.timestamp + 15 minutes);
        oracle.setPrice(1_870e18);

        // Admin recovers by switching CollateralVault to a fresh Oracle
        vm.startPrank(admin);
        Oracle newOracle = new Oracle();
        R2L007Feed newFeed = new R2L007Feed(8);
        newFeed.push(1e8);
        newOracle.setPriceFeed("USDC", address(newFeed));
        newOracle.setPriceStalePeriodForToken("USDC", 10 minutes);
        vault.setOracle(address(newOracle));
        vm.stopPrank();

        assertEq(vault.quoteOracleRestoredAt(address(usdc)), block.timestamp, "vault recorded quote recovery timestamp");
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "Alice is liquidatable");

        // Immediate liquidation is blocked by the 30-minute reaction window
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.LiquidationReactionWindow.selector);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);

        // Advance 30 minutes keeping newFeed fresh (no new stale gap) -> liquidation now opens
        for (uint256 i = 0; i < 3; i++) {
            vm.warp(block.timestamp + 8 minutes);
            newFeed.push(1e8);
        }
        vm.warp(block.timestamp + 6 minutes);
        newFeed.push(1e8);

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "liquidation succeeds after 30m window");
    }

    function test_DR_L007_OracleSymbolSwitchRecoveryEnforcesLiquidationReactionWindow() public {
        vm.warp(1_000_000);

        vm.startPrank(admin);
        Oracle quoteOracle = new Oracle();
        R2L007Feed staleFeed = new R2L007Feed(8);
        R2L007Feed freshFeed = new R2L007Feed(8);
        staleFeed.push(1e8);
        freshFeed.push(1e8);
        quoteOracle.setPriceFeed("USDC", address(staleFeed));
        quoteOracle.setPriceStalePeriodForToken("USDC", 10 minutes);
        quoteOracle.setPriceFeed("USDC_BACKUP", address(freshFeed));
        quoteOracle.setPriceStalePeriodForToken("USDC_BACKUP", 10 minutes);
        vault.setOracle(address(quoteOracle));
        clearingHouse.setRiskParams(ETH_PERP, 1000, 500, 250, PENALTY_CAP, 0, 0);
        vm.stopPrank();

        fundAndDeposit(alice, 3_000 * USDC_UNIT);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10e18, 0, block.timestamp);
        uint256 free = vault.balanceOf(alice, address(usdc)) - clearingHouse._totalReservedMargin(alice);
        if (free > 0) clearingHouse.withdraw(address(usdc), free);
        vm.stopPrank();

        // Stale primary symbol; refresh backup symbol so it never went stale
        vm.warp(block.timestamp + 8 minutes);
        freshFeed.push(1e8);
        vm.warp(block.timestamp + 5 minutes);
        oracle.setPrice(1_870e18);

        // Admin recovers by switching oracleSymbol via setCollateralParams
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.oracleSymbol = "USDC_BACKUP";
        vm.prank(admin);
        vault.setCollateralParams(address(usdc), cfg);

        assertEq(vault.quoteOracleRestoredAt(address(usdc)), block.timestamp, "vault recorded symbol-switch recovery");

        // Immediate liquidation is blocked by the 30-minute reaction window
        vm.prank(liquidator);
        vm.expectRevert(ClearingHouse.LiquidationReactionWindow.selector);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);

        // Advance 30 minutes keeping backup feed fresh (push every <= 5m so no fresh stale gap forms)
        freshFeed.push(1e8);
        for (uint256 i = 0; i < 6; i++) {
            vm.warp(block.timestamp + 5 minutes);
            freshFeed.push(1e8);
        }

        vm.prank(liquidator);
        clearingHouse.liquidate(alice, ETH_PERP, 10e18, 0);
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "liquidation succeeds after 30m window");
    }

    // =========================================================================
    // DR-L020: AdminHandoverRules MAX_ADMIN_DELAY cap & pending delay handover block
    // =========================================================================

    function test_DR_L020_AdminDelayCappedAndPendingDelayChangeBlocksHandover() public {
        vm.warp(1_700_000_000);
        address oldAdmin = makeAddr("l020OldAdmin");
        address newAdmin = makeAddr("l020NewAdmin");
        address thirdAdmin = makeAddr("l020ThirdAdmin");

        vm.startPrank(oldAdmin);
        MarketRegistry mr = new MarketRegistry();
        CollateralVault cv = new CollateralVault();

        // 1. Unbounded delay increases (> MAX_ADMIN_DELAY = 30 days) revert
        uint48 maxMrDelay = mr.MAX_ADMIN_DELAY();
        uint48 maxCvDelay = cv.MAX_ADMIN_DELAY();
        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        mr.changeDefaultAdminDelay(type(uint48).max);
        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        cv.changeDefaultAdminDelay(type(uint48).max);
        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        mr.changeDefaultAdminDelay(maxMrDelay + 1);
        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        cv.changeDefaultAdminDelay(maxCvDelay + 1);

        // 2. Even a valid delay change blocks beginDefaultAdminTransfer until it matures
        mr.changeDefaultAdminDelay(10 days);
        cv.changeDefaultAdminDelay(10 days);

        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        mr.beginDefaultAdminTransfer(newAdmin);
        vm.expectRevert(AdminHandoverRules.HandoverNotCancellable.selector);
        cv.beginDefaultAdminTransfer(newAdmin);

        // 3. Once the delay change matures (5 days + 1s), handover and future rotations work cleanly
        vm.warp(block.timestamp + 5 days + 1);
        assertEq(mr.defaultAdminDelay(), 10 days);
        assertEq(cv.defaultAdminDelay(), 10 days);

        address guardian = makeAddr("guardian");
        mr.grantRole(mr.PAUSE_GUARDIAN_ROLE(), guardian);
        mr.grantRole(mr.MARKET_ADMIN_ROLE(), guardian);
        cv.grantRole(cv.VAULT_ADMIN_ROLE(), guardian);

        mr.beginDefaultAdminTransfer(newAdmin);
        cv.beginDefaultAdminTransfer(newAdmin);
        vm.stopPrank();

        vm.warp(block.timestamp + 10 days + 1);
        vm.startPrank(newAdmin);
        mr.acceptDefaultAdminTransfer();
        cv.acceptDefaultAdminTransfer();
        assertEq(mr.defaultAdmin(), newAdmin);
        assertEq(cv.defaultAdmin(), newAdmin);

        // New admin can rotate cleanly with zero uint48 overflow
        mr.beginDefaultAdminTransfer(thirdAdmin);
        cv.beginDefaultAdminTransfer(thirdAdmin);
        vm.stopPrank();
    }

    // =========================================================================
    // DR-L030: Oracle excludes pre-confirmation shadow rounds from priceLiveSeconds
    // =========================================================================

    function test_DR_L030_PreConfirmationShadowRoundsExcludedFromLiveSeconds() public {
        uint256 t0 = 1_000_000;
        vm.warp(t0);

        Oracle o = new Oracle();
        R2L030ShadowPhaseProxy proxy = new R2L030ShadowPhaseProxy();

        // Phase 1 last updated at t0 - 1h (goes stale right at t0)
        proxy.pushAt(1, 1, 1e8, t0 - 1 hours, true);
        o.setPriceFeed("USDC", address(proxy));
        o.setPriceStalePeriodForToken("USDC", 1 hours);

        // During Phase 1 outage, getPrice reverts
        vm.warp(t0 + 15 minutes);
        vm.expectRevert(PriceIsStale.selector);
        o.getPrice("USDC");

        // At t0 + 29m, Phase 2 confirms with pre-confirmation shadow rounds at t0 - 10m, t0 + 10m, t0 + 28m
        vm.warp(t0 + 29 minutes);
        proxy.pushAt(2, 1, 1e8, t0 - 10 minutes, false);
        proxy.pushAt(2, 2, 1e8, t0 + 10 minutes, false);
        proxy.pushAt(2, 3, 1e8, t0 + 28 minutes, true);

        uint256 snap = vm.snapshotState();

        // Case 1: Before recordPriceResume acknowledges Phase 2, unacknowledged phase reports 0 live
        // seconds and holds priceResumedAt open
        vm.warp(t0 + 30 minutes);
        assertEq(o.priceLiveSeconds("USDC", t0, t0 + 30 minutes, 1 hours), 0, "unacknowledged phase not counted live");
        assertEq(o.priceResumedAt("USDC", 30 minutes), t0 + 30 minutes, "reaction window held open until acknowledged");

        // Case 2: Once permissionless recordPriceResume runs at t0 + 29m, only post-confirmation
        // seconds (1 minute) are counted live — never the 29-minute Phase 1 outage
        vm.revertToState(snap);
        o.recordPriceResume("USDC");

        vm.warp(t0 + 30 minutes);
        uint256 live = o.priceLiveSeconds("USDC", t0, t0 + 30 minutes, 1 hours);
        assertEq(live, 1 minutes, "only post-confirmation time counted live; 29m outage excluded");
    }
}
