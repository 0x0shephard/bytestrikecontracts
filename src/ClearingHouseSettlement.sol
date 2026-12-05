// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ClearingHouseLogicBase} from "./ClearingHouseLogicBase.sol";
import {IClearingHouse} from "./Interfaces/IClearingHouse.sol";
import {ICollateralVault} from "./Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "./Interfaces/IMarketRegistry.sol";
import {IVAMM} from "./Interfaces/IVAMM.sol";
import {Calculations} from "./Libraries/Calculations.sol";
import {IClearingHouseSelfCalls} from "./ClearingHouseLogic.sol";

/// @notice Settlement of a liquidation debt out of the debtor's position, at the index and without
///         the pool (ClearingHouse.settleDebtFromPosition, and the first step of ClearingHouse.liquidate
///         for a liquidatable position of an account that owes liquidation debt).
///         Also keeps the insurance fund's advance for unpaid funding debt (syncFundingAdvance).
/// @dev Deployed by the ClearingHouse implementation's constructor and only ever reached by
///      delegatecall from the ClearingHouse proxy, whose storage layout ClearingHouseLogicBase mirrors.
///      The trade bookkeeping, funding settlement, debt collection and liquidatable checks run in
///      ClearingHouseLogic (and, through its fallback, ClearingHouseViews), delegatecalled from here.
contract ClearingHouseSettlement is ClearingHouseLogicBase {
    /// @dev ClearingHouseLogic of the ClearingHouse implementation that deployed this contract.
    address private immutable _logic;

    error MarketNotActive();
    error IndexUpdatePending();
    error PoolPaysMore();
    error PoolExpected();

    constructor(address logic) {
        _logic = logic;
    }

    /// @notice Moves the part of `account`'s position in `marketId` that clears its liquidation debt on
    ///         the market's quote token to the backstop account, at the index.
    /// @dev Delegatecall target of ClearingHouse, which decides who may ask: the account itself
    ///      (settleDebtFromPosition, `keeper` 0), or a keeper's liquidation of that position
    ///      (liquidate, `keeper` 1 or 2). The keeper's call goes through unless the pool pays more
    ///      (PoolPaysMore): the average price of the fill a liquidation of the whole position would
    ///      make on the pool (ClearingHouseViews.liquidationFill, from the pool's reserves as they
    ///      stand), less the penalty that liquidation would actually charge (capped by what is left
    ///      of the market's penaltyCap), is better for the position than the index. It is judged on the whole position, whatever size the keeper asked for, so the
    ///      size of the call cannot choose the branch. Taking a position at the index while the
    ///      pool would pay more for it is the account's choice alone; when the pool would pay no
    ///      more, the index loses the account and the fund nothing. A liquidation that could not
    ///      fill at all (mark outside the band) settles. With `keeper` 2 the keeper has said it
    ///      expects the pool (a nonzero amountLimit), and where the pool pays no more the call
    ///      reverts PoolExpected instead of settling: a trade placed in front of the keeper's
    ///      transaction cannot turn a liquidation that was quoted on the pool into a settlement.
    ///
    ///      Both accounts' funding is settled and the account's free balance collected first; if
    ///      that already clears the debt nothing moves. Moving a share of the position at the index
    ///      realizes that share of its profit at the index and releases that share of its margin.
    ///      The size moved is the smallest whose two shares cover, in value: the debt left, the
    ///      funding debt the account's positions on the token carry, each in the whole token units
    ///      it is paid in (plus two units for the rounding of the credit), and what the account's
    ///      balance is short of its reserved margin and owed penalty shares. It is the whole
    ///      position when no part is enough; the realized profit then pays the moved position's own
    ///      funding debt first (ClearingHouseLogic._settleFundingDebt). A remainder under the
    ///      market's minimum size is allowed here (the account closes it whole later): forcing the
    ///      whole position out for a small debt would hand more of it to the backstop than the debt
    ///      needs. A part that moves must clear the debt, and the remainder may not be liquidatable
    ///      (ClearingHouseLogic.applyTrade's maintenance check).
    ///
    ///      The account's quote is the size at the index, rounded against it (down for a long, up
    ///      for a short). The backstop takes the same size and quote: an opposite position it holds
    ///      is reduced first and the rest opens, so no leg flips. Each of its legs reserves initial
    ///      margin at the index and tops its position up to initial margin from its free collateral
    ///      (OFF_CURVE_TAKER), so neither a mark someone pushed nor what its position lost or paid
    ///      since the last settlement makes the next one fail while the backstop has the collateral.
    ///
    ///      Reverts if the market is not active or its index cannot be read; if no backstop is set,
    ///      or it is the account or owes liquidation debt itself; if the account owes nothing or the
    ///      position has no profit at the index; if the index oracle has a price commit waiting to
    ///      be revealed (IndexUpdatePending): the index is then about to move and whoever can see
    ///      the reveal would settle at the price it replaces. The debtor waits for the reveal, or
    ///      for the commit to expire, and so does a keeper's call that would settle
    ///      (ClearingHouse.liquidate). It also reverts if, after the move, a
    ///      position of the account on the token is liquidatable (HasLiquidatablePosition): the
    ///      debt is not collected from an account in that state (recoupLiquidationDebt), on a paused
    ///      market too, so the move would recover nothing until that position is topped up or
    ///      liquidated. Positions of either account in other markets whose index cannot be read do
    ///      not stop it. Nor does the state of the settled position before the move: one that is
    ///      liquidatable but still has a profit at the index is settled like any other, the part
    ///      moved paying its funding debt and the debt without the pool, provided what stays passes
    ///      the maintenance check; a keeper's liquidation of it stays open all the while.
    ///
    ///      `keeper` 3 is ClearingHouse.liquidate's second attempt, made after the call with
    ///      `keeper` 1 found the pool paying no more and then failed: the whole position moves, and
    ///      the check that no position of the account on the token is liquidatable after the move
    ///      is skipped. The realized profit stays in the account's balance, where it backs the
    ///      account's other positions and repays the debt once none of them is liquidatable, so a
    ///      second liquidatable position cannot send this one to the pool at a price under the index.
    function settleDebt(address account, bytes32 marketId, uint256 keeper) external {
        if (!IMarketRegistry(marketRegistry).isActive(marketId)) revert MarketNotActive();
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        address token = m.quoteToken;
        address backstop = backstopAccount;
        if (backstop == address(0) || backstop == account || _debtOf(backstop, token) != 0) revert InvalidBackstop();
        if (_debtOf(account, token) == 0) revert NoLiquidationDebt();

        bytes memory settleFunding =
            abi.encodeWithSignature("settleAccountFunding(address,bytes32,bool)", account, marketId, true);
        _logicCall(settleFunding);
        _logicCall(abi.encodeWithSignature("settleAccountFunding(address,bytes32,bool)", backstop, marketId, true));
        bytes memory recoup = abi.encodeWithSignature("recoupLiquidationDebt(address,address)", account, token);
        _logicCall(recoup);
        uint256 debt = _debtOf(account, token);
        if (debt == 0) return;

        IClearingHouse.PositionView storage position = positions[account][marketId];
        uint256 priceX18 = _getRiskPrice(m);
        bool isLong = position.size > 0;
        uint256 absSize = uint256(isLong ? position.size : -position.size);
        uint256 size;
        {
            int256 pnl = _computeUnrealizedPnL(position, priceX18);
            if (pnl <= 0) revert NoProfitAtIndex();
            if (keeper != 0) {
                if (_poolPaysMore(account, m.vamm, marketId, isLong, absSize, priceX18)) revert PoolPaysMore();
                if (keeper == 2) revert PoolExpected();
            }
            if (_commitPending(m.oracle)) revert IndexUpdatePending();
            uint256 need = _quoteValueX18(token, debt + 2 + _fundingDebtUnits(account, token))
                + _reservedMarginForToken(account, token) + _owedPenaltyShares(account, token, bytes32(0));
            uint256 value = _quoteValueX18(token, ICollateralVault(vault).balanceOf(account, token));
            need = need > value ? need - value : 0;
            // what the whole position gives: its margin, and its profit as it would be credited
            uint256 gives = position.margin
                + _creditValueX18(
                    token, Calculations.mulDiv(uint256(pnl), ICollateralVault(vault).getConfig(token).baseUnit, 1e18)
                );
            size = Calculations.mulDivRoundingUp(need, absSize, gives);
            if (size > absSize || keeper == 3) size = absSize;
            if (size == 0) size = 1;
        }
        uint256 quote =
            isLong ? Calculations.mulDiv(size, priceX18, 1e18) : Calculations.mulDivRoundingUp(size, priceX18, 1e18);

        int256 base = isLong ? int256(size) : -int256(size);
        _trade(account, marketId, -base, quote, OFF_CURVE);
        {
            // the backstop's side: an opposite position it holds is reduced first
            uint256 firstLeg = size;
            int256 held = positions[backstop][marketId].size;
            if (held != 0 && (held > 0) != isLong) {
                uint256 absHeld = uint256(held > 0 ? held : -held);
                if (absHeld < size) firstLeg = absHeld;
            }
            int256 first = isLong ? int256(firstLeg) : -int256(firstLeg);
            uint256 firstQuote = quote * firstLeg / size;
            _trade(backstop, marketId, first, firstQuote, OFF_CURVE_TAKER);
            if (firstLeg != size) _trade(backstop, marketId, base - first, quote - firstQuote, OFF_CURVE_TAKER);
        }
        // A position moved whole leaves the account's active markets, where nothing would end its
        // penalty episode: the protocol's owed share is collected now, as a close collects it.
        if (size == absSize) {
            IClearingHouse.PositionView storage moved = positions[account][marketId];
            if (moved.liquidationPenaltyCharged != 0 || moved.liquidationPenaltyOwed != 0) {
                IClearingHouseSelfCalls(address(this)).endPenaltyEpisode(account, marketId);
            }
        }
        // The realized profit now pays the funding debt the account's other positions on the token
        // carry. The debt is not collected while a position of the account is liquidatable
        // (recoupLiquidationDebt, which this check mirrors), so the move is refused then.
        _logicCall(settleFunding);
        if (
            keeper != 3
                && abi.decode(
                _logicCall(
                    abi.encodeWithSignature(
                        "hasLiquidatable(address,address,bytes32,uint256)", account, token, bytes32(0), uint256(1)
                    )
                ),
                (uint256)
            ) == 1
        ) revert HasLiquidatablePosition();
        _logicCall(recoup);
        if (size != absSize && _debtOf(account, token) != 0) revert LiquidationDebtOutstanding();
        emit IClearingHouse.DebtSettledFromPosition(account, marketId, backstop, base, priceX18);
    }

    /// @notice Keeps an insurance fund's advance for a position's unpaid funding debt
    ///         (IClearingHouse.FundingAdvance) equal to the token units of that debt less its surplus
    ///         share: the part of the debt whose receivers were credited without the payer paying it.
    /// @dev Reached from ClearingHouseLogic through ClearingHouse.syncFundingAdvance (a self-call that
    ///      delegatecalls here), after a funding settlement or a trade changed the position's funding
    ///      debt. The debt is paid in layers: first the part no fund backs,
    ///      then the advanced part, the surplus share last. So what is left of the advance is the
    ///      units of the debt less its surplus share, rounded up, at most the advance: the units a
    ///      payment took off it are booked for the fund that advanced them (its vault balance and
    ///      recoveredAdvances, paid by sweepRecoveredAdvances), as recoupLiquidationDebt books a
    ///      recovered advance. Where the debt left needs more units than the advance holds, the fund
    ///      pays the difference into the vault (_drawInsurance, as much as it can; what the vault
    ///      received, net of a transfer fee); a fund that cannot pay leaves the gap, and later
    ///      settlements of the position try again. The fund is the one that made the advance while
    ///      any of it is left, else the market's. `writtenOff` (a liquidation that closed the side)
    ///      is the part of the advance it could not collect: it stays owed by the account to the
    ///      fund as liquidation debt and was not drawn a second time.
    function syncFundingAdvance(address account, bytes32 marketId, uint256 writtenOff) external {
        IClearingHouse.FundingAdvance storage a = fundingAdvances[account][marketId];
        IClearingHouse.PositionView storage p = positions[account][marketId];
        IMarketRegistry.Market memory m = IMarketRegistry(marketRegistry).getMarket(marketId);
        uint256 units = a.units;
        if (units != 0) m.insuranceFund = a.insuranceFund;
        if (writtenOff != 0) {
            units -= writtenOff;
            _recordLiquidationDebt(account, m.quoteToken, marketId, m.insuranceFund, writtenOff, 0);
        }
        uint256 owed = p.fundingDebt > p.fundingDebtSurplus ? p.fundingDebt - p.fundingDebtSurplus : 0;
        owed = Calculations.mulDivRoundingUp(owed, ICollateralVault(vault).getConfig(m.quoteToken).baseUnit, 1e18);
        if (owed < units) {
            uint256 repaid = units - owed;
            units = owed;
            ICollateralVault(vault).settlePnL(m.insuranceFund, m.quoteToken, int256(repaid));
            recoveredAdvances[m.insuranceFund][m.quoteToken] += repaid;
            emit IClearingHouse.FundingAdvanceRepaid(account, marketId, m.insuranceFund, repaid);
        } else if (owed > units) {
            uint256 drawn = _drawInsurance(m, owed - units);
            if (drawn != 0) {
                units += drawn;
                emit IClearingHouse.FundingDebtAdvanced(account, marketId, m.insuranceFund, drawn);
            }
        }
        a.units = units;
        a.insuranceFund = units == 0 ? address(0) : m.insuranceFund;
    }

    /// @dev Whether a liquidation of `size` of the position on the pool, at the pool's reserves as
    ///      they stand, would leave the account more than the same size at the index: the quote the
    ///      fill pays (a short: costs), less (plus) the penalty that liquidation would actually
    ///      charge, against the fill's value at the index. The fill is the one
    ///      ClearingHouse.liquidate would make (capped by ClearingHouseViews.liquidationFill);
    ///      constant product with no swap fee: selling dx pays y * dx / (x + dx), buying costs
    ///      y * dx / (x - dx). The penalty is computed as ClearingHouseViews.chargeLiquidationPenalty
    ///      computes it, so it is capped by what is left of the market's penaltyCap for the
    ///      position's liquidation episode. False when that liquidation could not fill.
    function _poolPaysMore(
        address account,
        address vamm,
        bytes32 marketId,
        bool isLong,
        uint256 size,
        uint256 priceX18
    ) private returns (bool) {
        (bool ok, bytes memory ret) = _logic.delegatecall(
            abi.encodeWithSignature(
                "liquidationFill(bytes32,bool,uint128,uint256,uint256)", marketId, isLong, uint128(size), uint256(0), priceX18
            )
        );
        if (!ok) return false;
        (uint128 fill,,) = abi.decode(ret, (uint128, uint256, bool));
        (uint256 x, uint256 y) = IVAMM(vamm).getReserves();
        uint256 atIndex = Calculations.mulDiv(fill, priceX18, 1e18);
        uint256 penalty;
        {
            IClearingHouse.MarketRiskParams storage rp = marketRiskParams[marketId];
            penalty = Calculations.mulDivRoundingUp(
                Calculations.mulDivRoundingUp(fill, priceX18, 1e18), rp.liquidationPenaltyBps, 10_000
            );
            if (rp.penaltyCap > 0) {
                uint256 charged = positions[account][marketId].liquidationPenaltyCharged;
                uint256 left = rp.penaltyCap > charged ? rp.penaltyCap - charged : 0;
                if (penalty > left) penalty = left;
            }
        }
        if (isLong) return Calculations.mulDiv(y, fill, x + fill) > atIndex + penalty;
        return fill < x && Calculations.mulDivRoundingUp(y, fill, x - fill) + penalty < atIndex;
    }

    function _debtOf(address account, address token) private view returns (uint256) {
        IClearingHouse.LiquidationDebt storage d = liquidationDebts[account][token];
        return d.insurance + d.penalty;
    }

    /// @dev Token units that pay the funding debt carried by the account's positions on `token`:
    ///      each position's debt is paid on its own, rounded up to a whole unit.
    function _fundingDebtUnits(address account, address token) private view returns (uint256 units) {
        uint256 baseUnit = ICollateralVault(vault).getConfig(token).baseUnit;
        bytes32[] memory markets = _userActiveMarkets[account];
        for (uint256 i = 0; i < markets.length; i++) {
            if (IMarketRegistry(marketRegistry).getMarket(markets[i]).quoteToken == token) {
                units += Calculations.mulDivRoundingUp(positions[account][markets[i]].fundingDebt, baseUnit, 1e18);
            }
        }
    }

    function _trade(address account, bytes32 marketId, int256 base, uint256 quote, uint256 kind) private {
        _logicCall(
            abi.encodeWithSignature(
                "applyTrade(address,bytes32,int256,int256,bool,uint256)",
                account,
                marketId,
                base,
                base > 0 ? -int256(quote) : int256(quote),
                false,
                kind
            )
        );
    }

    /// @dev Whether the market's index oracle is a commit-reveal adapter (CuOracleAdapter: it names
    ///      its CuOracle and asset) whose asset has a commit that can still be revealed: one made
    ///      and not older than the oracle's maxCommitAge, after which CuOracle.updatePrices refuses
    ///      it. Any other oracle has no pending state to read and never reports one.
    function _commitPending(address oracle) private view returns (bool) {
        (bool ok, bytes memory ret) = oracle.staticcall(abi.encodeWithSignature("cuOracle()"));
        if (!ok || ret.length != 32) return false;
        address cu = abi.decode(ret, (address));
        (ok, ret) = oracle.staticcall(abi.encodeWithSignature("assetId()"));
        if (!ok || ret.length != 32 || cu.code.length == 0) return false;
        bytes32 asset = abi.decode(ret, (bytes32));
        if (ICommitReveal(cu).priceCommits(asset) == 0) return false;
        return block.timestamp <= ICommitReveal(cu).commitTimestamps(asset) + ICommitReveal(cu).maxCommitAge();
    }

    function _logicCall(bytes memory data) private returns (bytes memory ret) {
        bool ok;
        (ok, ret) = _logic.delegatecall(data);
        if (!ok) assembly { revert(add(ret, 32), mload(ret)) }
    }
}

/// @dev The part of CuOracle the settlement reads.
interface ICommitReveal {
    function priceCommits(bytes32 assetId) external view returns (bytes32);
    function commitTimestamps(bytes32 assetId) external view returns (uint256);
    function maxCommitAge() external view returns (uint256);
}
