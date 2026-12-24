// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IClearingHouse} from "./Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "./Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "./Interfaces/IMarketRegistry.sol";
import {IOracle} from "./Interfaces/IOracle.sol";
import {IVAMM} from "./Interfaces/IVAMM.sol";
import {IInsuranceFund} from "./Interfaces/IInsuranceFund.sol";
import {Calculations} from "./Libraries/Calculations.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Storage layout and shared helpers of the ClearingHouse delegatecall targets
///         (ClearingHouseLogic, ClearingHouseViews, ClearingHouseFunding and ClearingHouseLiquidation).
/// @dev Storage layout MUST mirror ClearingHouse exactly (slots 11-12 are placeholders); checked by
///      script/check-storage-layout.sh.
///      Any addition/removal of storage variables in ClearingHouse must be reflected here.
abstract contract ClearingHouseLogicBase {
    // =========================================================================
    // Storage layout — must mirror ClearingHouse exactly
    // =========================================================================

    address public vault;           // slot 0
    address public marketRegistry;  // slot 1
    mapping(address => bool) public whitelistedLiquidators; // slot 2
    mapping(address => mapping(bytes32 => IClearingHouse.PositionView)) internal positions; // slot 3
    mapping(address => uint256) internal _totalReservedMargin; // slot 4
    mapping(bytes32 => IClearingHouse.MarketRiskParams) internal marketRiskParams; // slot 5
    mapping(address => bytes32[]) internal _userActiveMarkets; // slot 6
    mapping(address => mapping(bytes32 => bool)) internal _isMarketActive; // slot 7
    uint256 internal totalBadDebt; // slot 8
    mapping(bytes32 => uint256) internal totalLongOI; // slot 9
    mapping(bytes32 => uint256) internal totalShortOI; // slot 10
    // Slots 11-12 are set by ClearingHouse only; they are held here so the slots after them line up.
    address private _slot11AllowlistManager; // slot 11
    bool private _slot11AllowlistEnforced; // slot 11 (packed)
    mapping(address => bool) private _slot12AllowedTraders; // slot 12
    mapping(bytes32 => IClearingHouse.OpenInterestCaps) internal openInterestCaps; // slot 13 (read by checkOpenInterestCaps)
    mapping(bytes32 => uint256) internal _liquidationPriceBandBps; // slot 14 (set by ClearingHouseFunding.setLiquidationPriceBand, run for ClearingHouse.setLiquidationPriceBand)
    mapping(bytes32 => uint256) internal fundingSurplus; // slot 15
    mapping(address => mapping(address => uint256)) internal pendingTradeFees; // slot 16
    mapping(address => mapping(address => uint256)) internal pendingLiqPenalties; // slot 17
    mapping(bytes32 => IClearingHouse.HoldingFee) internal holdingFees; // slot 18
    mapping(bytes32 => uint256) internal holdingFeeLiveSecondsAt; // slot 19
    mapping(address => mapping(bytes32 => IClearingHouse.MarginLock)) internal marginLocks; // slot 20
    mapping(bytes32 => uint256) internal fundingPot; // slot 21
    mapping(address => mapping(bytes32 => uint256)) internal _fundingClaimsRaw; // slot 22
    mapping(address => IClearingHouse.ShortfallStats) internal shortfallStats; // slot 23
    mapping(bytes32 => uint256) internal holdingFeeIndexSecondsAt; // slot 24
    mapping(address => mapping(address => mapping(address => IClearingHouse.KeeperShare))) private _deprecatedDeferredKeeperShares; // slot 25 (never read)
    mapping(address => mapping(address => uint256)) private _deprecatedDeferredKeeperTotal; // slot 26 (never read)
    mapping(address => mapping(bytes32 => uint256)) internal _owedPenaltyRaw; // slot 27
    mapping(bytes32 => uint256) internal fundingSurplusCarryX18; // slot 28
    mapping(address => mapping(address => address[])) private _deprecatedDeferredKeepers; // slot 29 (never read)
    mapping(address => mapping(address => bytes32[])) private _deprecatedClosedShareMarkets; // slot 30 (never read)
    mapping(bytes32 => uint256) internal _lastLiquidationBlock; // slot 31
    mapping(address => IClearingHouse.WipeoutState) internal _wipeoutState; // slot 32
    mapping(address => mapping(bytes32 => uint128)) internal _penaltyOwedEpoch; // slot 33
    mapping(address => mapping(bytes32 => IClearingHouse.UnowedSpend)) internal _unowedSpend; // slot 34
    mapping(bytes32 => IClearingHouse.FundingState) internal _fundingState; // slot 35

    uint256 internal constant BPS_DENOMINATOR = 10_000;
    /// @dev Mirrors ClearingHouse.DEFAULT_LIQUIDATION_PRICE_BAND_BPS and MIN_LIQUIDATION_BAND_BPS.
    uint256 internal constant DEFAULT_LIQUIDATION_PRICE_BAND_BPS = 500;
    uint256 internal constant MIN_LIQUIDATION_BAND_BPS = 100;

    // =========================================================================
    // Errors — must match ClearingHouse custom errors exactly
    // =========================================================================

    error OracleNotSet();
    error OracleProbeOutOfGas();
    error OraclePriceZero();
    error MarketNotFound();
    error QuoteTokenValuationUnavailable();
    error QuoteOracleUnavailable();
    error InsufficientQuoteCollateral();
    error InsufficientQuoteForFee();
    error IMRBreach();
    error ImmediatelyLiquidatable();
    error AmountZero();
    error ZeroAddress();
    error ExceedsMaxGrossOI();
    error ExceedsMaxNetOI();
    error InvalidHoldingFeeRate();
    error BackingRatioLowered();
    error SurplusNotBooked();
    error SweepBurnsRevenue();
    error InvalidFeeRoute();
    error HasLiquidatablePosition();
    error WipeoutHoleUnfunded();
    error TooManyActiveMarkets();

    // =========================================================================
    // Shared helpers
    // =========================================================================

    /// @dev Pays up to `amount` quote tokens from the market's insurance fund into the vault, capped
    /// at the fund's tracked balance (what payout enforces). Returns the amount the vault received
    /// (its balance delta, net of any transfer fee); 0 if the fund
    /// is unset, holds a different token or is empty. A payout that reverts (the quote token paused,
    /// or the fund's address blocked by the issuer) reverts the liquidation: the fund is senior to
    /// every balance, and treating it as empty would socialize what it holds for good.
    function _drawInsurance(IMarketRegistry.Market memory m, uint256 amount) internal returns (uint256 paid) {
        if (m.insuranceFund == address(0)) return 0;
        IInsuranceFund fund = IInsuranceFund(m.insuranceFund);
        if (fund.quoteToken() != m.quoteToken) return 0;
        uint256 tracked;
        unchecked {
            tracked = fund.totalReceived() - fund.totalPaid();
        }
        // payout refuses a fund holding no tokens; capping at what it holds leaves only a failed
        // transfer to revert.
        uint256 held = IERC20(m.quoteToken).balanceOf(address(fund));
        if (held < tracked) tracked = held;
        paid = amount < tracked ? amount : tracked;
        if (paid == 0) return 0;
        // Only what the vault actually received backs the loss: a quote token with a transfer fee
        // delivers less than the payout, and the rest of the shortfall goes on down the waterfall.
        ICollateralVault cv = ICollateralVault(vault);
        uint256 before = cv.totalOf(m.quoteToken);
        fund.payout(vault, paid);
        uint256 afterBal = cv.totalOf(m.quoteToken);
        uint256 received = _subFloor(afterBal, before);
        if (received != 0) cv.recordIn(m.quoteToken, received);
        if (received < paid) paid = received;
    }

    /// @dev Recognized vault custody for `quoteToken`: min(physical totalOf, accounted custody),
    ///      so unsolicited direct ERC-20 transfers cannot bypass wipeout haircuts or reopen checks.
    function _recognizedCustody(address quoteToken) internal view returns (uint256) {
        ICollateralVault cv = ICollateralVault(vault);
        uint256 t = cv.totalOf(quoteToken);
        uint256 a = cv.accounted(quoteToken);
        return t < a ? t : a;
    }

    struct EffectivePos {
        uint256 debt;
        uint256 debtSurplus;
        uint256 roundCredit;
        uint256 claim;
        uint256 payIdx;
        uint256 recvIdx;
        uint256 surpIdx;
        bool stale;
    }

    function _vammUint(address target, bytes4 sel) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            mstore(0x00, sel)
            let ok := staticcall(gas(), target, 0x00, 0x04, 0x00, 0x20)
            if iszero(ok) {
                returndatacopy(0x00, 0x00, returndatasize())
                revert(0x00, returndatasize())
            }
            if lt(returndatasize(), 0x20) { revert(0x00, 0x00) }
            v := mload(0x00)
        }
    }

    function _subFloor(uint256 a, uint256 b) internal pure returns (uint256) {
        unchecked {
            return a > b ? a - b : 0;
        }
    }

    function _tryPrice(address indexOracle) internal view returns (uint256 px) {
        if (indexOracle == address(0)) return 0;
        uint256 g = gasleft();
        bool ok;
        assembly ("memory-safe") {
            mstore(0x00, 0x98d5fdca00000000000000000000000000000000000000000000000000000000)
            ok := staticcall(gas(), indexOracle, 0x00, 0x04, 0x00, 0x20)
            if and(ok, iszero(lt(returndatasize(), 0x20))) { px := mload(0x00) }
        }
        if (!ok) _probeGas(g);
    }

    /// @dev Rolls a market's funding epoch on wipeout pot drain / empty-pot reopen, snapshotting plain
    ///      stored vAMM cumulative indices (zero oracle calls) and clearing per-epoch pot state. Rolling
    ///      the epoch cancels pre-roll receiver claims and payer funding debt owed to receivers,
    ///      preserving the protocol's surplus share (`fundingDebtSurplus`, plus any pre-roll accrued
    ///      surplus) only up to the remaining net `due` after voided pre-roll receive/claim credit is
    ///      netted against pre-roll pay/debt first (0 when pre-roll credit covers or exceeds debt; see
    ///      `_effectivePosition`). Skips duplicate epoch increments when nothing has accrued since the
    ///      last snapshot.
    function _rollFundingEpoch(bytes32 id) internal {
        IClearingHouse.FundingState storage fs = _fundingState[id];
        fs.protectedPotUnits = 0;
        fundingSurplusCarryX18[id] = 0;
        address vammAddr = _readMarket(id).vamm;
        uint256 lp;
        uint256 sp;
        if (vammAddr != address(0)) {
            lp = _vammUint(vammAddr, IVAMM.cumulativeLongPayPerUnitX18.selector);
            sp = _vammUint(vammAddr, IVAMM.cumulativeShortPayPerUnitX18.selector);
            if (fs.epoch != 0 && fs.roundCreditTotalX18 == 0) {
                IClearingHouse.EpochSnap storage prev = fs.snaps[fs.epoch];
                if (prev.longPayX18 == lp && prev.shortPayX18 == sp) return;
            }
        }
        uint256 next = fs.epoch + 1;
        if (vammAddr != address(0)) {
            fs.snaps[next] = IClearingHouse.EpochSnap({
                longPayX18: lp,
                shortPayX18: sp,
                longReceiveX18: _vammUint(vammAddr, IVAMM.cumulativeLongReceivePerUnitX18.selector),
                shortReceiveX18: _vammUint(vammAddr, IVAMM.cumulativeShortReceivePerUnitX18.selector),
                longSurplusX18: _vammUint(vammAddr, IVAMM.cumulativeLongSurplusPerUnitX18.selector),
                shortSurplusX18: _vammUint(vammAddr, IVAMM.cumulativeShortSurplusPerUnitX18.selector)
            });
        }
        fs.epoch = next;
        fs.roundCreditTotalX18 = 0;
    }

    /// @dev Pure storage epoch-folded position funding state (zero oracle/vAMM calls). Folds across
    ///      any missed rollover epochs: nets pre-roll receive + claim - pay - debt at each snapshot,
    ///      voiding positive pre-roll residuals (receiver claims) and cancelling payer funding debt owed
    ///      to receivers; the protocol's surplus share (`fundingDebtSurplus` plus pre-roll accrued
    ///      surplus) is preserved across an epoch roll only up to the remaining net `due` after voided
    ///      pre-roll receive/claim credit is netted against pre-roll pay/debt first (0 when `preNet >= 0`).
    function _effectivePosition(address account, bytes32 id, IClearingHouse.PositionView storage pos)
        internal
        view
        returns (EffectivePos memory ep)
    {
        ep.debt = pos.fundingDebt;
        ep.debtSurplus = pos.fundingDebtSurplus;
        ep.roundCredit = pos.fundingRoundCreditX18;
        ep.claim = _fundingClaimsRaw[account][id];
        ep.payIdx = pos.lastFundingPayIndex;
        ep.recvIdx = pos.lastFundingReceiveIndex;
        ep.surpIdx = pos.lastFundingSurplusIndex;
        IClearingHouse.FundingState storage fs = _fundingState[id];
        uint256 curEpoch = fs.epoch;
        uint256 acctEpoch = fs.accountEpoch[account];
        if (acctEpoch == curEpoch) return ep;
        ep.stale = true;
        ep.roundCredit = 0;
        if (pos.size == 0) {
            uint256 due = _subFloor(ep.debt, ep.claim);
            if (ep.debtSurplus > due) ep.debtSurplus = due;
            ep.debt = ep.debtSurplus;
            ep.claim = 0;
            return ep;
        }
        bool isLong = pos.size > 0;
        uint256 absSize = uint256(isLong ? pos.size : -pos.size);
        for (uint256 e = acctEpoch + 1; e <= curEpoch; e++) {
            IClearingHouse.EpochSnap storage sn = fs.snaps[e];
            uint256 sPay = isLong ? sn.longPayX18 : sn.shortPayX18;
            uint256 sRecv = isLong ? sn.longReceiveX18 : sn.shortReceiveX18;
            uint256 sSurp = isLong ? sn.longSurplusX18 : sn.shortSurplusX18;
            uint256 payD = _subFloor(sPay, ep.payIdx);
            uint256 recvD = _subFloor(sRecv, ep.recvIdx);
            uint256 surpD = _subFloor(sSurp, ep.surpIdx);
            int256 fp = recvD >= payD
                ? int256(Calculations.mulDiv(recvD - payD, absSize, 1e18))
                : -int256(Calculations.mulDivRoundingUp(payD - recvD, absSize, 1e18));
            uint256 newSurp = Calculations.mulDiv(surpD, absSize, 1e18);
            int256 preNet = fp + int256(ep.claim) - int256(ep.debt);
            ep.claim = 0;
            if (preNet >= 0) {
                ep.debt = 0;
                ep.debtSurplus = 0;
            } else {
                uint256 due = uint256(-preNet);
                uint256 totSurp = ep.debtSurplus + newSurp;
                ep.debtSurplus = totSurp < due ? totSurp : due;
                ep.debt = ep.debtSurplus;
            }
            if (sPay > ep.payIdx) ep.payIdx = sPay;
            if (sRecv > ep.recvIdx) ep.recvIdx = sRecv;
            if (sSurp > ep.surpIdx) ep.surpIdx = sSurp;
        }
    }

    /// @dev Atomically syncs an account's stored funding state in `id` to the current funding epoch.
    function _syncFundingEpoch(address account, bytes32 id, IClearingHouse.PositionView storage pos) internal virtual {
        IClearingHouse.FundingState storage fs = _fundingState[id];
        if (fs.accountEpoch[account] == fs.epoch) return;
        EffectivePos memory ep = _effectivePosition(account, id, pos);
        pos.fundingDebt = ep.debt;
        pos.fundingDebtSurplus = ep.debtSurplus;
        pos.fundingRoundCreditX18 = 0;
        if (_fundingClaimsRaw[account][id] != 0) _fundingClaimsRaw[account][id] = 0;
        if (pos.size != 0) {
            pos.lastFundingPayIndex = ep.payIdx;
            pos.lastFundingReceiveIndex = ep.recvIdx;
            pos.lastFundingSurplusIndex = ep.surpIdx;
        }
        fs.accountEpoch[account] = fs.epoch;
    }

    /// @dev Updates `pos.fundingRoundCreditX18` while maintaining `_fundingState[id].roundCreditTotalX18`.
    ///      Callers MUST have already called `_syncFundingEpoch(account, id, pos)`.
    function _setRoundCredit(bytes32 id, IClearingHouse.PositionView storage pos, uint256 newCredit)
        internal
    {
        uint256 oldCredit = pos.fundingRoundCreditX18;
        if (newCredit == oldCredit) return;
        pos.fundingRoundCreditX18 = newCredit;
        IClearingHouse.FundingState storage fs = _fundingState[id];
        uint256 tot = fs.roundCreditTotalX18;
        fs.roundCreditTotalX18 = tot + newCredit > oldCredit ? tot + newCredit - oldCredit : 0;
    }

    function _safeTransferFrom(address token, address from, address to, uint256 amount) internal {
        if (token.code.length == 0) revert ZeroAddress();
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(IERC20.transferFrom.selector, from, to, amount));
        if (!ok) {
            if (ret.length != 0) assembly ("memory-safe") { revert(add(ret, 32), mload(ret)) }
            revert InsufficientQuoteCollateral();
        }
        if (ret.length != 0 && !abi.decode(ret, (bool))) revert InsufficientQuoteCollateral();
    }

    /// @dev Receiver-payable pot units after reserving aggregate rounding credits and unprotected
    ///      surplus carry in a single ceiling without letting carry encroach on protectedPotUnits.
    function _payablePotUnitsRaw(
        uint256 pot,
        uint256 protectedUnits,
        uint256 carryX18,
        uint256 rcX18,
        uint256 baseUnit
    ) internal pure returns (uint256) {
        if (pot == 0) return 0;
        uint256 prot = protectedUnits < pot ? protectedUnits : pot;
        uint256 unprot = pot - prot;
        uint256 unprotX18 = Calculations.mulDiv(unprot, 1e18, baseUnit);
        uint256 unprotRemX18 = _subFloor(unprotX18, rcX18);
        uint256 carryBoundX18 = carryX18 < unprotRemX18 ? carryX18 : unprotRemX18;
        uint256 totalRes = Calculations.mulDivRoundingUp(carryBoundX18 + rcX18, baseUnit, 1e18);
        return _subFloor(pot, totalRes);
    }

    function _payablePotUnits(bytes32 id, address quoteToken) internal view returns (uint256) {
        IClearingHouse.FundingState storage fs = _fundingState[id];
        return _payablePotUnitsRaw(
            fundingPot[id], fs.protectedPotUnits, fundingSurplusCarryX18[id], fs.roundCreditTotalX18, _baseUnitOf(quoteToken)
        );
    }

    // Transient caches (EIP-1153), all in ClearingHouse's context. A market's quote token never
    // changes once listed (MarketRegistry sets it only in addMarket), so it can be cached for the
    // whole transaction. The settlement mark records the timestamp at which an account's position
    // in a market was last settled in this transaction (ClearingHouseFunding._settleFundingInternal).
    bytes32 private constant _QUOTE_TAG = keccak256("ClearingHouse.quoteOf");
    bytes32 private constant _SETTLED_TAG = keccak256("ClearingHouse.settledAt");
    bytes32 private constant _QUOTE_PARAMS_TAG = keccak256("ClearingHouse.quoteParams");

    /// @dev The market's quote token: from the transient cache, else from the registry. Views can
    ///      read the cache but not fill it (TSTORE is not allowed in a static call); _quoteOfCaching
    ///      fills it.
    function _quoteOf(bytes32 marketId) internal view returns (address q) {
        bytes32 slot = _slot2(_QUOTE_TAG, marketId);
        assembly ("memory-safe") {
            q := tload(slot)
        }
        if (q == address(0)) q = _readMarket(marketId).quoteToken;
    }

    /// @dev _quoteOf, caching what it reads from the registry. Only in a state-changing context.
    function _quoteOfCaching(bytes32 marketId) internal returns (address q) {
        bytes32 slot = _slot2(_QUOTE_TAG, marketId);
        assembly ("memory-safe") {
            q := tload(slot)
        }
        if (q == address(0)) {
            q = _readMarket(marketId).quoteToken;
            assembly ("memory-safe") {
                tstore(slot, q)
            }
        }
    }

    /// @dev Records that the account's funding, holding fee, surplus and claim in `marketId` were
    ///      settled up to the vAMM's clock at this timestamp.
    function _markSettled(address account, bytes32 marketId) internal {
        bytes32 slot = _slot2(_slot2(_SETTLED_TAG, bytes32(uint256(uint160(account)))), marketId);
        uint256 t = block.timestamp;
        assembly ("memory-safe") {
            tstore(slot, t)
        }
    }

    /// @dev True if the account's position in `marketId` was settled earlier in this transaction at
    ///      the current timestamp: nothing has accrued since (funding, the holding fee and the surplus
    ///      accrue only with time), so its pending funding, fee and surplus are zero.
    function _settledNow(address account, bytes32 marketId) internal view returns (bool) {
        bytes32 slot = _slot2(_slot2(_SETTLED_TAG, bytes32(uint256(uint160(account)))), marketId);
        uint256 t;
        assembly ("memory-safe") {
            t := tload(slot)
        }
        return t == block.timestamp;
    }

    /// @dev keccak256(a, b), hashed in the scratch space (no memory allocated).
    function _slot2(bytes32 a, bytes32 b) private pure returns (bytes32 h) {
        assembly ("memory-safe") {
            mstore(0x00, a)
            mstore(0x20, b)
            h := keccak256(0x00, 0x40)
        }
    }

    /// @dev Caches `token`'s vault configuration (base unit, haircut) and its price for the rest of the
    ///      current liquidation, which reads them many times; _clearQuoteParams ends the cache when the
    ///      liquidation returns. Neither can change within it. A price that cannot be read is not
    ///      cached (each read then goes to the oracle and fails as it would without the cache).
    function _cacheQuoteParams(address token) internal {
        ICollateralVault.CollateralConfig memory cfg = _vaultConfig(token);
        uint256 px;
        uint256 g = gasleft();
        try IOracle(ICollateralVault(vault).oracle()).getPrice(cfg.oracleSymbol) returns (uint256 p) {
            px = p;
        } catch {
            _probeGas(g);
        }
        bytes32 s = _QUOTE_PARAMS_TAG;
        uint256 bu = cfg.baseUnit;
        uint256 h = cfg.haircutBps;
        assembly ("memory-safe") {
            tstore(s, token)
            tstore(add(s, 1), bu)
            tstore(add(s, 2), h)
            tstore(add(s, 3), px)
        }
    }

    function _clearQuoteParams() internal {
        bytes32 s = _QUOTE_PARAMS_TAG;
        assembly ("memory-safe") {
            tstore(s, 0)
        }
    }

    /// @dev The cached base unit, haircut and price of `token` (_cacheQuoteParams), if cached (all 0
    ///      otherwise).
    function _cachedQuote(address token) internal view returns (bool hit, uint256 bu, uint256 h, uint256 px) {
        bytes32 s = _QUOTE_PARAMS_TAG;
        address t;
        assembly ("memory-safe") {
            t := tload(s)
            bu := tload(add(s, 1))
            h := tload(add(s, 2))
            px := tload(add(s, 3))
        }
        hit = t == token && token != address(0);
        // The other slots outlive _clearQuoteParams: a miss returns nothing from them.
        if (!hit) (bu, h, px) = (0, 0, 0);
    }

    /// @dev The vault's base unit of `token` (cached during a liquidation).
    function _baseUnitOf(address token) internal view returns (uint256) {
        (bool hit, uint256 bu,,) = _cachedQuote(token);
        return hit ? bu : _vaultConfig(token).baseUnit;
    }

    /// @dev The base unit, haircut and oracle price of `token` (cached during a liquidation); the
    ///      oracle read reverts as the oracle does.
    function _quoteParams(address token) internal view returns (uint256 bu, uint256 h, uint256 px) {
        bool hit;
        (hit, bu, h, px) = _cachedQuote(token);
        if (hit && px != 0) return (bu, h, px);
        ICollateralVault.CollateralConfig memory cfg = _vaultConfig(token);
        return (cfg.baseUnit, cfg.haircutBps, IOracle(ICollateralVault(vault).oracle()).getPrice(cfg.oracleSymbol));
    }

    /// @dev The market's holding fee index brought up to now at its current rate, over the
    ///      index-weighted funding seconds the vAMM would have accrued by now
    ///      (IVAMM.currentLiveIndexSeconds).
    ///      A vAMM without the accumulator (not upgraded yet) adds nothing (_liveIndexSeconds).
    ///      While the rate is 0 the index stands (ClearingHouseFunding._accrueHoldingFee), unread.
    function _holdingFeeIndex(bytes32 marketId, address vamm) internal view returns (uint256) {
        if (holdingFees[marketId].rateBpsPerYear == 0) return holdingFees[marketId].cumulativeX18;
        (bool ok, uint256 live) = _liveIndexSeconds(vamm, true);
        uint256 at = holdingFeeIndexSecondsAt[marketId];
        return _holdingFeeGrowth(holdingFees[marketId], ok ? live : at, at);
    }

    /// @dev The vAMM's index-weighted funding seconds: IVAMM.currentLiveIndexSeconds when `current`,
    ///      else IVAMM.liveIndexSeconds. `ok` is false when the call fails or returns no word, as on a
    ///      vAMM implementation from before the accumulator: a ClearingHouse upgraded before its vAMMs
    ///      then charges no holding fee on them instead of reverting every settlement. A call that
    ///      fails because the caller gave it too little gas reverts (_probeGas).
    function _liveIndexSeconds(address vamm, bool current) internal view returns (bool ok, uint256 live) {
        uint256 g = gasleft();
        bytes memory ret;
        (ok, ret) = vamm.staticcall(
            abi.encodeWithSelector(
                current ? IVAMM.currentLiveIndexSeconds.selector : IVAMM.liveIndexSeconds.selector
            )
        );
        if (ok && ret.length >= 32) return (true, abi.decode(ret, (uint256)));
        _probeGas(g);
        return (false, 0);
    }

    /// @dev `h`'s index grown at its rate over the index-weighted seconds from `at` to `live`
    ///      (vAMM.liveIndexSeconds): the fee per unit of base, in quote value (1e18), is the rate times
    ///      the index price integrated over the live funding time.
    function _holdingFeeGrowth(IClearingHouse.HoldingFee storage h, uint256 live, uint256 at)
        internal
        view
        returns (uint256)
    {
        return live > at
            ? h.cumulativeX18 + Calculations.mulDiv(h.rateBpsPerYear * 1e14, live - at, 365 days * 1e18)
            : h.cumulativeX18;
    }

    /// @dev Holding fee a settlement charges a position up to index `feeIndex`: _holdingFeeAccrued
    ///      less the position's holding fee rounding credit (holdingFeeRoundCreditX18).
    function _holdingFeeDue(IClearingHouse.PositionView storage position, uint256 feeIndex)
        internal
        view
        returns (uint256)
    {
        return _netOfFeeCredit(position, _holdingFeeAccrued(position, feeIndex));
    }

    /// @dev `gross` less the position's holding fee rounding credit, floored at zero.
    function _netOfFeeCredit(IClearingHouse.PositionView storage position, uint256 gross)
        internal
        view
        returns (uint256)
    {
        if (gross == 0) return 0;
        uint256 credit = position.holdingFeeRoundCreditX18;
        return _subFloor(gross, credit);
    }

    /// @dev Holding fee a position owes up to index `feeIndex`: its absolute size times the index's
    ///      growth since the position's snapshot (the index already integrates the live index price
    ///      over time), rounded up.
    function _holdingFeeAccrued(IClearingHouse.PositionView storage position, uint256 feeIndex)
        internal
        view
        returns (uint256)
    {
        if (feeIndex == position.lastHoldingFeeIndexX18 || position.size == 0) return 0;
        return Calculations.mulDivRoundingUp(
            uint256(position.size > 0 ? position.size : -position.size), feeIndex - position.lastHoldingFeeIndexX18, 1e18
        );
    }

    /// @dev Funding not yet settled for a position, from the vAMM's current (accrued) indices, minus
    ///      the holding fee accrued since its last settlement.
    function _pendingFunding(address account, bytes32 marketId) internal view returns (int256) {
        IClearingHouse.PositionView storage position = positions[account][marketId];
        if (position.size == 0 || _settledNow(account, marketId)) return 0;
        return _pendingFundingOf(account, position, marketId, _readMarket(marketId));
    }

    /// @dev _pendingFunding of an open position not settled at this timestamp, for market `m`.
    function _pendingFundingOf(
        address account,
        IClearingHouse.PositionView storage position,
        bytes32 marketId,
        IMarketRegistry.Market memory m
    ) internal view returns (int256) {
        uint256 fee = _holdingFeeDue(position, _holdingFeeIndex(marketId, m.vamm));
        return _pendingFundingRaw(account, marketId, position, m.vamm) - int256(fee);
    }

    /// @dev Funding not yet settled for an open position on `vamm`, from its current (accrued)
    ///      indices, using epoch-clamped indices, without the holding fee.
    function _pendingFundingRaw(
        address account,
        bytes32 marketId,
        IClearingHouse.PositionView storage position,
        address vammAddr
    ) internal view returns (int256) {
        EffectivePos memory ep = _effectivePosition(account, marketId, position);
        uint256 curPay = _vammUint(
            vammAddr,
            position.size > 0
                ? IVAMM.currentCumulativeLongPayPerUnitX18.selector
                : IVAMM.currentCumulativeShortPayPerUnitX18.selector
        );
        uint256 curRecv = _vammUint(
            vammAddr,
            position.size > 0
                ? IVAMM.currentCumulativeLongReceivePerUnitX18.selector
                : IVAMM.currentCumulativeShortReceivePerUnitX18.selector
        );
        uint256 payDelta = _subFloor(curPay, ep.payIdx);
        uint256 receiveDelta = _subFloor(curRecv, ep.recvIdx);
        uint256 absSize = uint256(position.size > 0 ? position.size : -position.size);
        return receiveDelta >= payDelta
            ? int256(Calculations.mulDiv(receiveDelta - payDelta, absSize, 1e18))
            : -int256(Calculations.mulDivRoundingUp(payDelta - receiveDelta, absSize, 1e18));
    }

    function _reservedMarginForToken(address account, address quoteToken) internal view returns (uint256 reserved) {
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i = 0; i < markets.length; i++) {
            if (_quoteOf(markets[i]) == quoteToken) reserved += positions[account][markets[i]].margin;
        }
    }

    /// @dev True when the vault's oracle returns a non-zero price for the quote token.
    function _quoteOracleLive(address quoteToken) internal view returns (bool) {
        (bool hit,,, uint256 cachedPx) = _cachedQuote(quoteToken);
        if (hit && cachedPx != 0) return true;
        ICollateralVault.CollateralConfig memory cfg = _vaultConfig(quoteToken);
        uint256 g = gasleft();
        try IOracle(ICollateralVault(vault).oracle()).getPrice(cfg.oracleSymbol) returns (uint256 priceX18) {
            return priceX18 > 0;
        } catch {
            _probeGas(g);
            return false;
        }
    }

    /// @dev Called first in the catch block of an oracle probe, with the gas left before the call. A
    ///      probe that fails because the caller gave too little gas leaves almost none of it; taking
    ///      that for an oracle outage would let a caller pick the outcome through its gas limit, so
    ///      the transaction reverts instead.
    function _probeGas(uint256 gasBefore) internal view {
        if (gasleft() < gasBefore / 2) revert OracleProbeOutOfGas();
    }

    /// @dev Value of a quote-token amount as margin: the vault's haircut oracle value, with the token
    ///      price capped at par (1e18 per whole token, before the haircut). Realized PnL and funding
    ///      are debited at par, so a token must not back more margin than it pays at that rate.
    ///      A balance the vault values at 0 while a whole token still has a value is dust and is
    ///      valued at 0; only a token that cannot be priced reverts.
    function _quoteValueX18(address quoteToken, uint256 amount) internal view returns (uint256) {
        return _parValueX18(quoteToken, amount, true);
    }

    /// @dev Value of credited tokens (realized profit or funding credit) as margin: the same par-capped
    ///      value, but a credit the vault values at zero (dust after the haircut) backs no margin
    ///      instead of reverting, so a dust credit cannot block the settlement that carries it.
    function _creditValueX18(address quoteToken, uint256 amount) internal view returns (uint256) {
        return _parValueX18(quoteToken, amount, false);
    }

    /// @dev Par-capped USD valuation of quote collateral (accepted stablecoin depeg discount policy, #7 SW-04b):
    ///      margin collateral is valued at min(oraclePrice, 1e18) * (1 - haircutBps/10000), while realized PnL,
    ///      funding, trade fees, and liquidation penalties settle at 1:1 quote-token par (_pnlToQuoteUnits).
    ///      Markets using non-USD quote tokens (e.g. WETH) should publish quote-denominated indices.
    function _parValueX18(address quoteToken, uint256 amount, bool strict) private view returns (uint256) {
        if (amount == 0) return 0;
        (bool hit, uint256 bu, uint256 h, uint256 px) = _cachedQuote(quoteToken);
        uint256 v;
        if (hit && px != 0) {
            // CollateralVault.getTokenValueX18, from the cached base unit, haircut and price.
            v = _haircutValue(px, amount, bu, h);
        } else {
            v = _tokenValue(quoteToken, amount);
            ICollateralVault.CollateralConfig memory cfg = _vaultConfig(quoteToken);
            (bu, h) = (cfg.baseUnit, cfg.haircutBps);
        }
        if (v == 0) {
            if (
                strict
                    && (
                        hit && px != 0
                            ? _haircutValue(px, bu, bu, h)
                            : _tokenValue(quoteToken, bu)
                    ) == 0
            ) {
                revert QuoteTokenValuationUnavailable();
            }
            return 0;
        }
        uint256 par = Calculations.mulDiv(Calculations.mulDiv(1e18, amount, bu), BPS_DENOMINATOR - h, BPS_DENOMINATOR);
        return v < par ? v : par;
    }

    /// @dev CollateralVault.getTokenValueX18's arithmetic: price times amount over the base unit, less
    ///      the haircut.
    function _haircutValue(uint256 px, uint256 amount, uint256 bu, uint256 h) private pure returns (uint256 v) {
        v = Calculations.mulDiv(px, amount, bu);
        if (h != 0) v = Calculations.mulDiv(v, BPS_DENOMINATOR - h, BPS_DENOMINATOR);
    }

    /// @dev Fewest token units _quoteValueX18 values at `valueX18` or more. It inverts the valuation's
    ///      floored steps exactly: with the price capped at par p and the haircut h, the value of u
    ///      units is at least V iff floor(p * u / baseUnit) >= ceil(V / (1 - h)), iff
    ///      u >= ceil(ceil(V / (1 - h)) * baseUnit / p). The valuation's floors make it superadditive,
    ///      so a balance's average rate cannot size what may leave it; this can.
    function _unitsWorth(address quoteToken, uint256 valueX18) internal view returns (uint256) {
        if (valueX18 == 0) return 0;
        (uint256 bu, uint256 h, uint256 px) = _quoteParams(quoteToken);
        return Calculations.mulDivRoundingUp(
            Calculations.mulDivRoundingUp(valueX18, BPS_DENOMINATOR, BPS_DENOMINATOR - h), bu, px < 1e18 ? px : 1e18
        );
    }

    /// @dev Nominal margin a debit used that lowered the balance's value from `balanceValue` (> 0) to
    ///      `valueAfter`, rounded up: the value it removed while the balance covers the reserved margin
    ///      R, otherwise that value's share of R (removed * R / balanceValue), so the other margins
    ///      keep their backing ratio.
    function _marginUsed(uint256 balanceValue, uint256 valueAfter, uint256 reserved) internal pure returns (uint256) {
        return Calculations.mulDivRoundingUp(
            balanceValue - valueAfter, balanceValue < reserved ? reserved : balanceValue, balanceValue
        );
    }

    /// @dev margin + (V - R) when the balance value V covers the reserved margin R; otherwise each
    /// margin is backed only in the ratio V / R, so margin * V / R.
    function _capX18(uint256 margin, uint256 value, uint256 reserved) internal pure returns (uint256) {
        return value >= reserved ? margin + (value - reserved) : Calculations.mulDiv(margin, value, reserved);
    }

    function _getRiskPrice(IMarketRegistry.Market memory m) internal view returns (uint256) {
        if (!(m.oracle != address(0))) revert OracleNotSet();
        uint256 indexPrice = IOracle(m.oracle).getPrice();
        if (!(indexPrice > 0)) revert OraclePriceZero();
        return indexPrice;
    }

    // Moved from ClearingHouseLogic for size: shared by Logic and Views.

    /// @dev Wipe-out-epoch-scoped protocol liquidation penalty units owed by `account` on `marketId`.
    function _owedOf(address account, bytes32 marketId, address quoteToken) internal view returns (uint256 u) {
        u = _owedPenaltyRaw[account][marketId];
        if (u != 0 && _penaltyOwedEpoch[account][marketId] != _wipeoutState[quoteToken].epoch) return 0;
    }

    /// @dev Writes epoch-scoped protocol liquidation penalty units owed.
    function _setOwed(address account, bytes32 marketId, address quoteToken, uint256 units) internal {
        _owedPenaltyRaw[account][marketId] = units;
        if (units != 0) _penaltyOwedEpoch[account][marketId] = _wipeoutState[quoteToken].epoch;
    }

    /// @dev Token units the account still owes as penalty shares on `quoteToken` in the current wipe-out epoch.
    function _owedUnits(address account, address quoteToken, bytes32 marketId) internal view returns (uint256 owed) {
        owed = _owedOf(account, marketId, quoteToken);
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i = 0; i < markets.length; i++) {
            if (markets[i] != marketId && _quoteOf(markets[i]) == quoteToken) {
                owed += _owedOf(account, markets[i], quoteToken);
            }
        }
    }

    /// @dev Units of a `balance` of `quoteToken` that a trade fee may spend: those beyond the penalty
    ///      share units the account owes on the token (_owedUnits).
    function _spendableUnits(address account, address quoteToken, bytes32 marketId, uint256 balance)
        internal
        view
        returns (uint256)
    {
        uint256 owed = _owedUnits(account, quoteToken, marketId);
        return _subFloor(balance, owed);
    }

    /// @dev Value of the account's quote-token balance and the margin reserved on that token.
    function _quoteBacking(address account, address quoteToken)
        internal
        view
        returns (uint256 value, uint256 reserved)
    {
        uint256 balance = _vaultBalance(account, quoteToken);
        value = balance == 0 ? 0 : _quoteValueX18(quoteToken, balance);
        reserved = _reservedMarginForToken(account, quoteToken);
    }

    /// @dev Lowers a position's margin and the account's reserved margin by `amount`, floored at zero,
    ///      and spends its depositMargin lock by the margin removed (_spendMarginLock).
    function _reduceMargin(
        address account,
        bytes32 marketId,
        IClearingHouse.PositionView storage position,
        uint256 amount
    ) internal {
        uint256 cut = amount < position.margin ? amount : position.margin;
        position.margin -= cut;
        _totalReservedMargin[account] = _subFloor(_totalReservedMargin[account], cut);
        _spendMarginLock(account, marketId, cut);
    }

    /// @dev Lowers the position's depositMargin lock (marginLocks) by `spent`, floored at zero, where
    ///      the position's margin fell by `spent` without its size changing: a funding, holding-fee or
    ///      funding-debt debit, a liquidation penalty cut, a surplus draw for a sibling, or a realized
    ///      loss beyond the closed slice's margin. For these explicit margin cuts, the top-up is treated
    ///      as spent first, so the lock does not keep margin that later added collateral replaced
    ///      (removeMargin subtracts it whole). Socialized loss cuts (`_vaultIndex < 1e27`) do not
    ///      immediately lower nominal `position.margin` or `marginLocks`: while underbacked
    ///      `removeMargin` pro-rates `locked`, and if ordinary `deposit()` restores backing the full
    ///      nominal lock applies again and can retain replacement collateral until the position is
    ///      reduced or closed (see ClearingHouseViews.removeMargin). However, if an underbacked
    ///      account (whose pre-deposit balance valued at par after haircut is below its reserved
    ///      margin) calls `depositMargin`, `ClearingHouseLiquidation._rebaseMargins` permanently
    ///      scales down existing margins and `marginLocks` of all of that account's positions in the
    ///      quote token before adding the new margin.
    ///      Size reductions scale the lock instead (ClearingHouseLogic._applyTrade).
    function _spendMarginLock(address account, bytes32 marketId, uint256 spent) internal {
        if (spent == 0) return;
        IClearingHouse.MarginLock storage lock = marginLocks[account][marketId];
        uint256 locked = lock.amount;
        if (locked != 0) lock.amount = _subFloor(locked, spent);
    }

    /// @dev Calculations.fitDebit on the account's shares in `token`: the largest debit of at most
    ///      `units` whose drop of the vault balance stays within `room`, and that drop. After a
    ///      socialization (index below RAY) a debit can lower the balance by one unit more than it
    ///      moves; at RAY the drop is the debit.
    function _fitDebit(address account, address token, uint256 units, uint256 room)
        internal
        view
        returns (uint256, uint256)
    {
        uint256 idx = _vaultIndex(token);
        if (idx == 1e27) {
            uint256 u = units < room ? units : room;
            return (u, u);
        }
        return Calculations.fitDebit(_vaultShares(account, token), idx, units, room);
    }

    function _computeUnrealizedPnL(IClearingHouse.PositionView storage position, uint256 priceX18) internal view returns (int256) {
        int256 size = position.size;
        if (size == 0 || priceX18 == 0) return 0;
        return Calculations.pnlX18(position.entryPriceX18, priceX18, uint256(size > 0 ? size : -size), size > 0);
    }

    /// @dev Takes up to `need` token units from margin the account's open positions in `quoteToken` hold
    ///      above both their maintenance requirement (equity net of funding debt and of pending funding
    ///      owed) and their liquidation penalty floor, lowering those margins so reserved margin stays
    ///      backed by the balance. A market whose index cannot be read keeps its margin instead of
    ///      reverting the liquidation.
    ///      `skipMarket` (the market being liquidated, or 0) is never drawn from.
    function _drawSurplusMargin(
        address account,
        address quoteToken,
        uint256 need,
        uint256 balanceLeft,
        bytes32 skipMarket
    ) internal returns (uint256 drawn) {
        if (balanceLeft == 0) return 0;
        if (need > balanceLeft) need = balanceLeft;
        uint256 reserved = _reservedMarginForToken(account, quoteToken);
        if (reserved == 0) return 0;
        uint256 valueX18 = _quoteValueX18(quoteToken, balanceLeft);
        // A dust balance worth nothing backs no margin, so there is no value to draw.
        if (valueX18 == 0) return 0;
        // A balance worth less than the reserved margin backs each margin only in that ratio.
        uint256 backedX18 = valueX18 < reserved ? valueX18 : reserved;
        // The value the whole draw takes from the balance, and the value the draws so far may take:
        // the units drawn always leave the balance worth at least valueX18 - takenX18 (_unitsWorth),
        // and the margin released for a value x is x * reserved / backed rounded up, so the margins
        // left stay backed (or keep their backing ratio) to the value-wei.
        uint256 needX18 = valueX18 - _quoteValueX18(quoteToken, balanceLeft - need);
        uint256 takenX18;
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i = 0; i < markets.length && drawn < need; i++) {
            IMarketRegistry.Market memory mkt = _readMarket(markets[i]);
            if (markets[i] == skipMarket || mkt.quoteToken != quoteToken || mkt.oracle == address(0)) continue;
            IClearingHouse.PositionView storage p = positions[account][markets[i]];
            if (p.size == 0 || p.margin == 0) continue;
            uint256 riskPrice = _tryPrice(mkt.oracle);
            if (riskPrice == 0) continue;
            IClearingHouse.MarketRiskParams storage rp = marketRiskParams[markets[i]];
            uint256 notional = Calculations.mulDivRoundingUp(uint256(p.size > 0 ? p.size : -p.size), riskPrice, 1e18);
            uint256 penaltyFloor = Calculations.mulDivRoundingUp(notional, rp.liquidationPenaltyBps, BPS_DENOMINATOR);
            if (rp.penaltyCap > 0 && penaltyFloor > rp.penaltyCap) penaltyFloor = rp.penaltyCap;
            if (p.margin <= penaltyFloor) continue;
            uint256 mm = Calculations.mulDivRoundingUp(notional, rp.mmrBps, BPS_DENOMINATOR);
            uint256 backedMargin = Calculations.mulDiv(p.margin, backedX18, reserved);
            EffectivePos memory ep = _effectivePosition(account, markets[i], p);
            int256 equity = int256(backedMargin) + _computeUnrealizedPnL(p, riskPrice) - int256(ep.debt);
            // Funding it still owes (unsettled, e.g. flushed when its market was paused) is charged at its
            // next settlement, so it is not surplus either; pending credits are not counted.
            {
                int256 pending = _pendingFunding(account, markets[i]);
                if (pending < 0) equity += pending;
            }
            if (equity <= int256(mm)) continue;
            // Value that can leave: above maintenance, within the backed margin, and leaving the
            // position at least its penalty floor (taken in nominal margin below).
            // While the balance is worth less than the reserved margin (V < R) the margin released for
            // x is take = ceil(x * R / V), and the donor keeps floor((margin - take) * V' / R') of
            // backed margin, where V' / R' >= V / R (every draw keeps the ratio). take * V / R exceeds
            // x by less than V / R < 1, so its backed margin can fall by x + 1 after the floor. Drawing
            // at most equity - mm - 1 then always leaves it at or above maintenance: with x' = x - 1,
            // (margin - take') * V / R > margin * V / R - x, whose floor is at least backed - x.
            // While V >= R, take = x exactly and the margin left stays fully backed.
            uint256 x = uint256(equity - int256(mm));
            if (valueX18 < reserved) x -= 1;
            if (x > backedMargin) x = backedMargin;
            // No more than the penalty floor lets the margin release.
            uint256 xMax = Calculations.mulDiv(p.margin - penaltyFloor, backedX18, reserved);
            if (x > xMax) x = xMax;
            uint256 units;
            if (takenX18 + x >= needX18) {
                x = _subFloor(needX18, takenX18);
                units = need - drawn;
            } else {
                units = balanceLeft - _unitsWorth(quoteToken, valueX18 - takenX18 - x) - drawn;
            }
            if (units == 0) continue;
            takenX18 += x;
            uint256 take = Calculations.mulDivRoundingUp(x, reserved, backedX18);
            uint256 oldM = p.margin;
            uint256 newM = _subFloor(oldM, take);
            if (oldM != 0) _scaleSpent(account, markets[i], oldM, newM);
            _reduceMargin(account, markets[i], p, take);
            drawn += units;
        }
    }

    /// @dev Proportionally scales consumed un-owed margin weight (`marginSpent`) when a position's
    ///      nominal margin falls from `oldM` to `newM` without a funding/loss debit. Compiled only
    ///      into Liquidation and Views (never Funding).
    function _scaleSpent(address account, bytes32 id, uint256 oldM, uint256 newM) internal {
        IClearingHouse.UnowedSpend storage us = _unowedSpend[account][id];
        uint256 x = us.marginSpent;
        if (x != 0) {
            us.marginSpent = Calculations.mulDiv(x > oldM ? oldM : x, newM, oldM);
        }
    }

    // Funding debit helpers shared by ClearingHouseLogic (trade) and ClearingHouseFunding (settlement).

    function _clearUnowedSpend(address account, address quoteToken) internal {
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i = 0; i < markets.length; i++) {
            if (_quoteOf(markets[i]) == quoteToken) {
                IClearingHouse.UnowedSpend storage us = _unowedSpend[account][markets[i]];
                if (us.marginSpent != 0 || us.valueSpent != 0) delete _unowedSpend[account][markets[i]];
            }
        }
    }

    /// @dev Consumed-weight un-owed debit cap (Slot 34 `_unowedSpend.marginSpent = x_i`) with gross
    ///      cross-margin bound: `u_i = max(m_i - x_i, 0)` avoids caching external balance/price/owed
    ///      snapshots, so owed increases, `lossIndex` cuts, depegs, or sibling closes do not require
    ///      rescaling `x_i`. Note that `x_i` is stored state cleared when `owed == 0 || net >= reserved`,
    ///      on full close/flip, or scaled on margin reductions/rebasing via `_scaleSpent`, while
    ///      `addMargin` top-ups leave any existing `x_i` in place. Conservative rounding in
    ///      `_recordUnowedSpend` keeps split debits within the combined un-owed cap.
    function _debitCapUnits(
        address account,
        bytes32 marketId,
        address quoteToken,
        uint256 margin,
        uint256 available,
        uint256 balanceValue,
        uint256 reserved,
        uint256 owed
    ) internal view returns (uint256 cap, uint256 net, uint256 selfU, uint256 totalU) {
        if (balanceValue == 0 || available <= owed) return (0, 0, 0, 0);
        uint256 unowed = available - owed;
        net = owed == 0 ? balanceValue : _quoteValueX18(quoteToken, unowed);
        if (net == 0) return (0, 0, 0, 0);
        uint256 grossCapX18 = _capX18(margin, balanceValue, reserved);
        uint256 capX18;
        if (owed == 0 || net >= reserved) {
            capX18 = _capX18(margin, net, reserved);
            if (capX18 > grossCapX18) capX18 = grossCapX18;
        } else {
            uint256 xSelf = _unowedSpend[account][marketId].marginSpent;
            selfU = _subFloor(margin, xSelf);
            bytes32[] memory markets = _userActiveMarkets[account];
            for (uint256 i = 0; i < markets.length; i++) {
                bytes32 id = markets[i];
                if (_quoteOf(id) == quoteToken) {
                    if (id == marketId) {
                        totalU += selfU;
                    } else {
                        uint256 mkM = positions[account][id].margin;
                        uint256 mkX = _unowedSpend[account][id].marginSpent;
                        if (mkM > mkX) totalU += mkM - mkX;
                    }
                }
            }
            if (!_isMarketActive[account][marketId]) totalU += selfU;
            uint256 unowedCapX18 = totalU == 0 ? 0 : _capX18(selfU, net, totalU);
            if (unowedCapX18 > net) unowedCapX18 = net;
            capX18 = unowedCapX18 < grossCapX18 ? unowedCapX18 : grossCapX18;
        }
        uint256 keepUnowed = _unitsWorth(quoteToken, _subFloor(net, capX18));
        cap = _subFloor(unowed, keepUnowed);
    }

    function _recordUnowedSpend(
        address account,
        bytes32 marketId,
        address quoteToken,
        uint256 owed,
        uint256 netBefore,
        uint256 selfU,
        uint256 totalU,
        uint256 newMargin
    ) internal {
        uint256 availAfter = _vaultBalance(account, quoteToken);
        uint256 netAfter = availAfter > owed ? _quoteValueX18(quoteToken, availAfter - owed) : 0;
        uint256 d = _subFloor(netBefore, netAfter);
        if (d == 0 || netBefore == 0) return;
        uint256 w = netBefore < totalU ? Calculations.mulDivRoundingUp(d, totalU, netBefore) : d;
        uint256 uAfter = _subFloor(selfU, w);
        _unowedSpend[account][marketId].marginSpent = _subFloor(newMargin, uAfter);
    }

    /// @dev Charges a funding debit of `debitX18` (of which `surplusX18` is the surplus share, the
    ///      last part paid) like any funding debit (_chargeFunding): the paid surplus share is booked
    ///      to fundingSurplus and the rest of what was paid goes into the market's pot; the unpaid
    ///      part is carried as funding debt with up to its size of the surplus share.
    ///      The position's funding rounding credit (what earlier debits' rounding up to whole token
    ///      units took beyond them, held in the pot) is taken off the debit first, and what this
    ///      debit's rounding takes beyond it becomes the credit (_roundingExcessX18). The surplus share
    ///      the credit covers is booked to fundingSurplus out of the pot. So repeated settlements of a
    ///      position take the whole-token debit round-up once in total; after a socialized loss cut
    ///      (`_vaultIndex < 1e27`), however, vault share-burn rounding in `_chargeFunding` (`_fitDebit`)
    ///      can still cost up to 1 extra raw unit of balance drop per charge.
    ///      The surplus share is booked in whole units from unprotected pot capacity above aggregate
    ///      rounding credits; unbooked surplus stays carried for the market (_bookPot).
    function _chargeToPot(
        address account,
        bytes32 marketId,
        IClearingHouse.PositionView storage position,
        address quoteToken,
        uint256 debitX18,
        uint256 surplusX18
    ) internal {
        _syncFundingEpoch(account, marketId, position);
        uint256 credit = position.fundingRoundCreditX18;
        if (credit != 0) {
            uint256 used = credit < debitX18 ? credit : debitX18;
            credit -= used;
            debitX18 -= used;
        }
        (uint256 paid, uint256 unpaidX18) = _chargeFunding(account, marketId, position, quoteToken, debitX18);
        credit += _roundingExcessX18(paid, debitX18, unpaidX18, quoteToken);
        _setRoundCredit(marketId, position, credit);
        // The surplus share is the last part of the (credited) debit paid.
        uint256 payingSurplusX18 = surplusX18 < debitX18 ? surplusX18 : debitX18;
        uint256 carried = payingSurplusX18 < unpaidX18 ? payingSurplusX18 : unpaidX18;
        position.fundingDebt += unpaidX18;
        position.fundingDebtSurplus += carried;
        _bookPot(account, marketId, quoteToken, surplusX18 - carried, paid);
    }

    /// @dev Routes `paid` units and `shareX18` of paid surplus share between fundingPot and
    ///      fundingSurplus, protecting `protectedPotUnits` and aggregate `roundCreditTotalX18` so
    ///      socialized depositor/pot inflows are never diverted into protocol surplus.
    function _bookPot(address account, bytes32 marketId, address quoteToken, uint256 shareX18, uint256 paid) internal {
        IClearingHouse.FundingState storage fs = _fundingState[marketId];
        uint256 pot = fundingPot[marketId] + paid;
        uint256 prot = fs.protectedPotUnits;
        if (prot > pot) {
            prot = pot;
            fs.protectedPotUnits = pot;
        }
        uint256 unprot = pot - prot;
        uint256 bu = _baseUnitOf(quoteToken);
        uint256 rcRes = Calculations.mulDivRoundingUp(fs.roundCreditTotalX18, bu, 1e18);
        uint256 surpCap = _subFloor(unprot, rcRes);
        uint256 carry = fundingSurplusCarryX18[marketId];
        uint256 s = shareX18 + carry;
        uint256 units = Calculations.mulDiv(s, bu, 1e18);
        if (units > surpCap) units = surpCap;
        uint256 bookedX18 = Calculations.mulDiv(units, 1e18, bu);
        uint256 left = _subFloor(s, bookedX18);
        if (prot != 0) {
            uint256 unitX18 = Calculations.mulDiv(1, 1e18, bu);
            if (unitX18 != 0 && left >= unitX18) left = left % unitX18;
        }
        if (left != carry) fundingSurplusCarryX18[marketId] = left;
        if (units != 0) fundingSurplus[marketId] += units;
        fundingPot[marketId] = pot - units;
        if (paid != units) {
            emit IClearingHouse.FundingPotMoved(marketId, account, int256(paid) - int256(units), 0);
        }
    }

    function _chargeFunding(
        address account,
        bytes32 marketId,
        IClearingHouse.PositionView storage position,
        address quoteToken,
        uint256 debitX18
    ) internal returns (uint256 paid, uint256 unpaidX18) {
        unpaidX18 = debitX18;
        while (unpaidX18 != 0) {
            uint256 available = _vaultBalance(account, quoteToken);
            uint256 balanceValue = available == 0 ? 0 : _quoteValueX18(quoteToken, available);
            uint256 reserved = _reservedMarginForToken(account, quoteToken);
            uint256 owed = _owedUnits(account, quoteToken, marketId);
            (uint256 cap, uint256 net, uint256 selfU, uint256 totalU) =
                _debitCapUnits(account, marketId, quoteToken, position.margin, available, balanceValue, reserved, owed);
            if (owed == 0 || net >= reserved) {
                _clearUnowedSpend(account, quoteToken);
            }
            uint256 units = _pnlToQuoteUnits(unpaidX18, quoteToken, true);
            // The cap bounds the balance drop, not the units moved: after a socialization the vault
            // burns shares rounded up, and the drop can be one unit more than the debit (_fitDebit).
            (uint256 p,) = _fitDebit(account, quoteToken, units, cap);
            if (p == 0) break;
            bool capped = p < units;
            uint256 pX18 =
                capped ? Calculations.mulDiv(p, 1e18, _baseUnitOf(quoteToken)) : unpaidX18;
            ICollateralVault(vault).settlePnL(account, quoteToken, -int256(p));
            uint256 cut = (capped && owed == 0)
                ? position.margin
                : _marginUsed(balanceValue, _balanceValue(account, quoteToken), reserved);
            _reduceMargin(account, marketId, position, cut);
            if (owed != 0 && net < reserved) {
                _recordUnowedSpend(account, marketId, quoteToken, owed, net, selfU, totalU, position.margin);
            }
            paid += p;
            unpaidX18 -= pX18;
            if (!capped) break;
        }
    }

    /// @dev Value (1e18) by which the `paid` token units a debit of `debitX18` took exceed the part of
    ///      it they settled (`debitX18` less `unpaidX18`): the rounding up to whole token units, under
    ///      one unit; zero when nothing was paid or the debit was capped.
    function _roundingExcessX18(uint256 paid, uint256 debitX18, uint256 unpaidX18, address quoteToken)
        internal
        view
        returns (uint256)
    {
        if (paid == 0) return 0;
        uint256 paidX18 = Calculations.mulDiv(paid, 1e18, _baseUnitOf(quoteToken));
        uint256 settledX18 = debitX18 - unpaidX18;
        return _subFloor(paidX18, settledX18);
    }

    /// @dev The account's quote-token balance, its gross value, reserved margin, and (when `netOwed`)
    ///      epoch-scoped owed penalty share units.
    function _debitBacking(address account, address quoteToken, bytes32 marketId, bool netOwed)
        internal
        view
        returns (uint256 available, uint256 balanceValue, uint256 reserved, uint256 owed)
    {
        available = _vaultBalance(account, quoteToken);
        balanceValue = available == 0 ? 0 : _quoteValueX18(quoteToken, available);
        reserved = _reservedMarginForToken(account, quoteToken);
        if (netOwed) owed = _owedUnits(account, quoteToken, marketId);
    }

    /// @dev Routes a fee just seized into `router` (which held `shBefore` shares / `balBefore` balance),
    ///      syncing pre-existing ledgers first, bounding sub-RAY pushFee to newly minted shares so existing
    ///      pending fees are never eroded, and booking any unpushed growth cleanly.
    function _pushOrBook(address router, address token, uint256 shBefore, uint256 balBefore, bool isPenalty) internal {
        uint256 balAfter = _vaultBalance(router, token);
        uint256 grown = _subFloor(balAfter, balBefore);
        if (grown == 0) return;
        _syncPending(router, token, grown);
        uint256 pushAmt = grown;
        uint256 idx = _vaultIndex(token);
        if (idx < 1e27) {
            uint256 shAfter = _vaultShares(router, token);
            uint256 minted = _subFloor(shAfter, shBefore);
            uint256 safePush = Calculations.mulDiv(minted, idx, 1e27);
            if (safePush < pushAmt) pushAmt = safePush;
        }
        bool pushed;
        if (pushAmt != 0) {
            (pushed,) = address(this).call(
                abi.encodeWithSignature("pushFeeEager(address,address,uint256,bool)", router, token, pushAmt, isPenalty)
            );
        }
        if (!pushed) {
            _bookPending(router, token, grown, isPenalty);
        } else if (grown > pushAmt) {
            uint256 balNow = _vaultBalance(router, token);
            uint256 rem = _subFloor(balNow, balBefore);
            uint256 extra = grown - pushAmt;
            _bookPending(router, token, extra < rem ? extra : rem, isPenalty);
        }
    }

    /// @dev Value of the account's balance in `quoteToken` now (after a debit).
    function _balanceValue(address account, address quoteToken) internal view returns (uint256) {
        return _quoteValueX18(quoteToken, _vaultBalance(account, quoteToken));
    }

    /// @dev Credits `units` to the account's vault balance and returns what the balance grew by. After
    ///      a socialization (index below RAY) the vault mints the credit's shares rounded down, so the
    ///      balance can grow by one unit less than the credit; margin reserved for a credit is the
    ///      value of that growth, so it never exceeds what the balance gained.
    function _credit(address account, address quoteToken, uint256 units) internal returns (uint256) {
        if (units == 0) return 0;
        uint256 before = _vaultBalance(account, quoteToken);
        ICollateralVault(vault).settlePnL(account, quoteToken, int256(units));
        return _vaultBalance(account, quoteToken) - before;
    }

    /// @dev Converts realized PnL, funding, trade fees, and liquidation penalties (1e18 quote value)
    ///      to quote-token units at a fixed rate of one whole token (`baseUnit`, i.e. 10**decimals) per
    ///      1e18 of quote value, independent of the live quote-token oracle. Profits round down, losses,
    ///      fees, and penalties round up. Margin valuation uses the live oracle price capped at par.
    function _pnlToQuoteUnits(uint256 amountX18, address quoteToken, bool roundUp) internal view returns (uint256) {
        if (amountX18 == 0) return 0;
        uint256 baseUnit = _baseUnitOf(quoteToken);
        return roundUp
            ? Calculations.mulDivRoundingUp(amountX18, baseUnit, 1e18)
            : Calculations.mulDiv(amountX18, baseUnit, 1e18);
    }

    // Shared by ClearingHouseViews and ClearingHouseLiquidation.

    /// @notice Largest base size a close can trade from the current vAMM reserves with its average
    ///         fill no worse than index * (1 - d) closing a long, or index * (1 + d) closing a short.
    /// @dev ClearingHouseLiquidation._liquidationFill passes d = mmrBps - liquidationPenaltyBps, so a
    ///      position at the maintenance edge always keeps enough margin for its loss and the penalty.
    ///      (A voluntary reduction through a reserve floor is bounded by where it leaves the mark
    ///      instead, ClearingHouseViews._maxBandMarkBase.) Constant product with no swap fee (the vAMM
    ///      fee is fixed at 0): selling dx fills at y / (x + dx), buying dx at y / (x - dx). The size
    ///      allows for the vAMM's rounding of the quote, so the executed quote itself meets the bound.
    function _maxBandFillBase(IVAMM vamm, uint256 d, bool closingLong, uint256 indexPriceX18)
        internal
        view
        returns (uint256 maxBase, uint256 preX)
    {
        uint256 y;
        (preX, y) = vamm.getReserves();
        // `edge` is the base reserve at which the unrounded average fill meets the bound price.
        uint256 boundPx;
        uint256 edge;
        if (closingLong) {
            boundPx = Calculations.mulDivRoundingUp(indexPriceX18, BPS_DENOMINATOR - d, BPS_DENOMINATOR);
            edge = Calculations.mulDiv(y, 1e18, boundPx);
            maxBase = _subFloor(edge, preX);
        } else {
            boundPx = Calculations.mulDiv(indexPriceX18, BPS_DENOMINATOR + d, BPS_DENOMINATOR);
            edge = Calculations.mulDivRoundingUp(y, 1e18, boundPx);
            maxBase = _subFloor(preX, edge);
        }
        if (maxBase == 0) return (0, preX);
        // The vAMM rounds the quote against the trader (a sale's output down, a purchase's input up),
        // and the bound in quote is rounded the other way, so the size is cut by enough base to gain
        // two quote wei on the bound: stepping the reserve k wei back from the edge gains
        // k * boundPx / 1e18 per unit of the remaining size, and k = ceil(8e18 * edge / (boundPx * maxBase))
        // + 1 gains 2 * (edge + k) / (maxBase - k) while k <= maxBase / 2 and k <= edge. A size too
        // small to give that up is dust and is not filled.
        uint256 k = Calculations.mulDivRoundingUp(Calculations.mulDivRoundingUp(8e18, edge, boundPx), 1, maxBase) + 1;
        if (k > maxBase / 2 || k > edge) return (0, preX);
        return (maxBase - k, preX);
    }


    /// @dev Effective liquidation price band of a market (ClearingHouse.liquidationPriceBandBps).
    function _bandBps(bytes32 marketId) internal view returns (uint256) {
        uint256 band = _liquidationPriceBandBps[marketId];
        if (band == 0) band = DEFAULT_LIQUIDATION_PRICE_BAND_BPS;
        IClearingHouse.MarketRiskParams storage rp = marketRiskParams[marketId];
        uint256 maxBand = _subFloor(rp.mmrBps, rp.liquidationPenaltyBps);
        return band < maxBand ? band : maxBand;
    }

    /// @dev The pending trade-fee and penalty ledgers of `feeRouter` in `token`, cut to the router's
    ///      live vault balance less `excluded` (units just credited to it and not booked yet) when a
    ///      socialized shortfall (CollateralVault.socializeLoss) has cut that balance below their sum:
    ///      both are scaled by live / (tradeFees + liqPenalties), so the cut falls on each ledger pro
    ///      rata and the two results sum to the live balance. `cut` is true when they were scaled.
    ///      The router's vault balance holds exactly its two ledgers, and between two bookings only a
    ///      cut moves it, in proportion. `_bookPending` (including holding-fee booking in
    ///      `ClearingHouseFunding._chargeHoldingFee`) scales the ledgers first (`_syncPending`) only
    ///      when the other ledger is non-empty, so a single-ledger `pendingTradeFees` (or
    ///      `pendingLiqPenalties`) can remain overstated above the live balance after a cut until
    ///      `_livePending` clamps it on sweep/reroute (no extra value moves, and when both ledgers
    ///      are present a cut stays with the ledgers it cut so the router's different splits move no
    ///      value between the insurance fund and the treasury).
    function _livePending(address feeRouter, address token, uint256 excluded)
        internal
        view
        returns (uint256 tradeFees, uint256 liqPenalties, bool cut)
    {
        tradeFees = pendingTradeFees[feeRouter][token];
        liqPenalties = pendingLiqPenalties[feeRouter][token];
        uint256 total = tradeFees + liqPenalties;
        if (total == 0) return (0, 0, false);
        uint256 live = _vaultBalance(feeRouter, token);
        live = _subFloor(live, excluded);
        if (total <= live) return (tradeFees, liqPenalties, false);
        tradeFees = Calculations.mulDiv(tradeFees, live, total);
        return (tradeFees, live - tradeFees, true);
    }

    /// @dev _livePending, writing the scaled ledgers back.
    function _syncPending(address feeRouter, address token, uint256 excluded) internal {
        (uint256 tradeFees, uint256 liqPenalties, bool cut) = _livePending(feeRouter, token, excluded);
        if (cut) {
            pendingTradeFees[feeRouter][token] = tradeFees;
            pendingLiqPenalties[feeRouter][token] = liqPenalties;
        }
    }

    /// @dev Books `amount` units, already credited to `feeRouter`'s vault balance, on its penalty
    ///      (`isLiquidationPenalty`) or trade-fee ledger. When the other ledger holds anything, both
    ///      are first scaled to the balance as it was before the credit (_syncPending), so a cut made
    ///      since the last booking stays with the ledgers it cut. With the other ledger empty this is
    ///      not needed: a single ledger is always swept or rerouted at the whole live balance.
    function _bookPending(address feeRouter, address token, uint256 amount, bool isLiquidationPenalty) internal {
        if (amount == 0) return;
        mapping(address => mapping(address => uint256)) storage ledger =
            isLiquidationPenalty ? pendingLiqPenalties : pendingTradeFees;
        mapping(address => mapping(address => uint256)) storage other =
            isLiquidationPenalty ? pendingTradeFees : pendingLiqPenalties;
        if (other[feeRouter][token] != 0) _syncPending(feeRouter, token, amount);
        ledger[feeRouter][token] += amount;
    }

    /// @dev Value of the account's balance in `quoteToken` without the penalty share units it still
    ///      owes on the token (_owedUnits), above the margin reserved on it
    ///      (ClearingHouseLiquidation.unowedFreeValue).
    function _unowedFreeValue(address account, address quoteToken, bytes32 marketId) internal view returns (uint256) {
        uint256 balance = _vaultBalance(account, quoteToken);
        uint256 owed = _owedUnits(account, quoteToken, marketId);
        if (balance <= owed) return 0;
        uint256 value = _quoteValueX18(quoteToken, balance - owed);
        uint256 reserved = _reservedMarginForToken(account, quoteToken);
        return _subFloor(value, reserved);
    }

    function _readMarket(bytes32 marketId) internal view returns (IMarketRegistry.Market memory) {
        return IMarketRegistry(marketRegistry).getMarket(marketId);
    }

    function _vaultBalance(address account, address token) internal view returns (uint256) {
        return ICollateralVault(vault).balanceOf(account, token);
    }

    function _vaultConfig(address token) internal view returns (ICollateralVault.CollateralConfig memory) {
        return ICollateralVault(vault).getConfig(token);
    }

    function _vaultShares(address account, address token) internal view returns (uint256) {
        return ICollateralVault(vault).sharesOf(account, token);
    }

    function _vaultIndex(address token) internal view returns (uint256) {
        return ICollateralVault(vault).lossIndex(token);
    }

    function _markPrice(IVAMM vamm) internal view returns (uint256) {
        return _vammUint(address(vamm), IVAMM.getMarkPrice.selector);
    }

    function _tokenValue(address token, uint256 amount) internal view returns (uint256) {
        return ICollateralVault(vault).getTokenValueX18(token, amount);
    }

    function _marketActive(bytes32 marketId) internal view returns (bool) {
        return IMarketRegistry(marketRegistry).isActive(marketId);
    }

    function _wipedOut(address token) internal view returns (bool) {
        return ICollateralVault(vault).wipedOut(token);
    }

    function _marketIds(address token) internal view returns (bytes32[] memory) {
        return IMarketRegistry(marketRegistry).marketIdsForQuote(token);
    }
}
