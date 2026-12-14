// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IInsuranceFund} from "./Interfaces/IInsuranceFund.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {HandoverOwnable} from "./Libraries/HandoverOwnable.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {BudgetedTransfer, IBudgetedSender} from "./Libraries/BudgetedTransfer.sol";

/// @dev MarketRegistry dependency records the fund reads before revoking a permission.
interface IFundDependencies {
    function fundMarketCount(address fund) external view returns (uint256);
    function fundRouterMarketCount(address fund, address router) external view returns (uint256);
}

/// @dev ClearingHouse getters the fund reads: its registry and the fees still booked for a router.
interface IFundClearingHouse {
    function marketRegistry() external view returns (address);
    function pendingTradeFees(address feeRouter, address token) external view returns (uint256);
    function pendingLiqPenalties(address feeRouter, address token) external view returns (uint256);
}

/// @dev FeeRouter split getters.
interface IFundRouterSplits {
    function tradeToFundBps() external view returns (uint16);
    function liqToFundBps() external view returns (uint16);
}

/// @title InsuranceFund
/// @notice Minimal ERC20-based fund that holds quote reserves, receives fee share, and pays out bad debt.
/// @dev Caller auth is intentionally simple: owner sets router and authorized modules (e.g., Clearinghouse).
///      Every owner function reverts while an ownership transfer is pending (HandoverOwnable), so an
///      outgoing owner cannot authorize itself, rescue tokens or rewire routers before the new owner
///      accepts.
contract InsuranceFund is IInsuranceFund, IBudgetedSender, HandoverOwnable {
    using SafeERC20 for IERC20;
    using EnumerableSet for EnumerableSet.AddressSet;

    // ========= Roles / Wiring =========
    address private _clearinghouse;
    address private _quoteToken;
    mapping(address => bool) private _routers; // fee routers allowed to push fees
    /// @dev Modules allowed to request payouts, enumerable so a key handover can list every grantee
    EnumerableSet.AddressSet private _authorized;

    // ========= Accounting =========
    uint256 private _totalReceived;
    uint256 private _totalPaid;
    /// @dev The tracked balance a payout left when the fund cannot send any of it (see payout); a
    ///      later payout of at most this pays 0. Every inflow clears it.
    uint256 private _dust;
    /// @dev How the one-unit probe after the payout that left the dust failed: the hash of its revert
    ///      data, or zero when the unit went through and cost more than what is left (a proof).
    bytes32 private _dustFailure;

    /// @notice A payout left `amount` tracked units the fund cannot send (see payout).
    event DustRecorded(uint256 amount);

    /// @param quoteToken_ ERC20 token used for all accounting and payouts (e.g., USDC/WETH).
    /// @param clearinghouse_ Core clearinghouse authorized to request payouts. There is no later setter and
    ///        MarketRegistry only lists a fund that names its ClearingHouse, so pass the proxy here; a
    ///        fund constructed with zero can never back a market.
    constructor(address quoteToken_, address clearinghouse_) Ownable(msg.sender) {
        require(quoteToken_ != address(0), "IF: quote=0");
        _quoteToken = quoteToken_;
        if (clearinghouse_ != address(0)) {
            _clearinghouse = clearinghouse_;
            _authorized.add(clearinghouse_);
            emit ClearinghouseUpdated(clearinghouse_);
            emit AuthorizedUpdated(clearinghouse_, true);
        }
    }

    // ========= Admin/Mutative =========
    /// @inheritdoc IInsuranceFund
    /// @dev Uses pull-pattern: verifies actual token balance increase to prevent spoofed accounting.
    function onFeeReceived(uint256 amount) external override {
        require(_routers[msg.sender], "IF: not router");
        require(amount > 0, "IF: amount=0");
        
        // Pull-pattern: verify tokens were actually transferred by checking balance delta
        uint256 balanceBefore = IERC20(_quoteToken).balanceOf(address(this));
        IERC20(_quoteToken).safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = IERC20(_quoteToken).balanceOf(address(this)) - balanceBefore;
        // FeeRouter matches this exact reason to keep a share delivered as nothing with the treasury.
        require(received > 0, "IF: no tokens received");
        
        _totalReceived += received;
        _dust = 0;
        emit FeeReceived(msg.sender, received);
    }

    /// @inheritdoc IInsuranceFund
    /// @dev Books what the fund actually lost. A quote token that takes a surcharge from the sender
    ///      costs the fund more than it pays out, so the payout is sized for the payout and its
    ///      surcharge together to fit the tracked balance and the tokens held
    ///      (BudgetedTransfer.sendWithin). It pays less, possibly nothing, only on proof that the
    ///      payout and its surcharge do not fit what the fund may spend (its tracked balance, capped
    ///      at what it holds), and the tracked balance never exceeds the tokens behind it. Any other
    ///      failure reverts: a pause, a deny list, an allowlist, a minimum transfer, a cooldown or rate
    ///      limit, a per-transfer limit the payout cannot cross in a few parts (see BudgetedTransfer for the exact rule and
    ///      what it makes revert).
    ///      Dust. A payout that paid a surcharge can leave a tracked balance too small to send anything
    ///      out of, under a token that does not name the fund short (e.g. a flat surcharge of 2 and 1
    ///      unit left, or a 1% surcharge rounded up and 1 unit left). No transfer can prove that, so
    ///      the next payout would revert. The payout that leaves it records it instead, when what is
    ///      left tracked is at most the surcharge this payout paid, the fund holds all of it, and a
    ///      one-unit transfer to the same recipient right after (a probe, undone) went through costing
    ///      more than what is left (a proof: under the surcharge model nothing fits) or failed. A
    ///      failed probe proves nothing by itself: right after the payout's own transfer a token can
    ///      refuse it for another reason (a cooldown, a per-block transfer count or outflow cap, a
    ///      pause after an outflow). So the record keeps the probe's revert data, and a later payout of
    ///      at most the dust pays 0 without a transfer only when, in its own transaction, a one-unit
    ///      probe to its recipient fails with exactly that data again (or the record is the proof);
    ///      any other outcome (the unit moves within the budget, or fails differently: a pause, a deny
    ///      list, a cooldown that is over and a shortage reported instead) runs the payout as usual,
    ///      which pays what fits or bubbles the failure. Every inflow (donate, onFeeReceived,
    ///      onSurplusReceived, sync) clears the record. What this can leave unpaid is at most the dust
    ///      (a payout of more cannot exist while it is recorded: payouts are capped at the tracked
    ///      balance), and only under a token that refuses a one-unit transfer with the same revert
    ///      data in both transactions for a reason other than a shortage: a minimum transfer above one
    ///      unit while a larger amount up to the dust (at most the surcharge just paid) fits, or a
    ///      cooldown or rate limit active in both, under which no amount at all could move in that
    ///      transaction.
    function payout(address to, uint256 amount) external override returns (uint256 paid) {
        require(_authorized.contains(msg.sender), "IF: not authorized");
        require(to != address(0), "IF: to=0");
        require(amount > 0, "IF: amount=0");
        uint256 budget = _totalReceived - _totalPaid;
        require(amount <= budget, "IF: payout exceeds tracked");
        uint256 held = IERC20(_quoteToken).balanceOf(address(this));
        if (held < budget) budget = held;
        if (amount <= _dust && _stillDust(to, budget)) {
            emit Payout(to, 0);
            return 0;
        }
        require(budget > 0, "IF: no balance");
        uint256 loss;
        (paid, loss) = BudgetedTransfer.sendWithin(IERC20(_quoteToken), to, amount, budget);
        _totalPaid += loss;
        if (loss > paid) _recordDust(to, loss - paid);
        emit Payout(to, paid);
    }

    /// @dev After a payout to `to` that paid `surcharge` on top of what it sent: records the tracked
    ///      balance left as dust when it is at most `surcharge`, all of it is held, and a one-unit
    ///      transfer to `to` (probed, undone) went through costing more than it, or failed (its revert
    ///      data is kept and checked again before the dust pays 0; see payout).
    function _recordDust(address to, uint256 surcharge) internal {
        uint256 left = _totalReceived - _totalPaid;
        if (left == 0 || left > surcharge || IERC20(_quoteToken).balanceOf(address(this)) < left) return;
        (bool moved, uint256 cost, bytes memory reason) = BudgetedTransfer.probe(IERC20(_quoteToken), to, 1);
        if (moved && cost <= left) return;
        _dust = left;
        _dustFailure = moved ? bytes32(0) : keccak256(reason);
        emit DustRecorded(left);
    }

    /// @dev Whether the recorded dust still cannot move in this transaction: it was proven so, or a
    ///      one-unit transfer to `to` (probed, undone) goes through costing more than `budget` or fails
    ///      with exactly the revert data recorded with the dust.
    function _stillDust(address to, uint256 budget) internal returns (bool) {
        bytes32 recorded = _dustFailure;
        if (recorded == bytes32(0)) return true;
        (bool moved, uint256 cost, bytes memory reason) = BudgetedTransfer.probe(IERC20(_quoteToken), to, 1);
        return moved ? cost > budget : keccak256(reason) == recorded;
    }

    /// @inheritdoc IBudgetedSender
    /// @dev Self-call of payout (BudgetedTransfer.sendWithin): transfers `amount` and reverts,
    ///      undoing the transfer, when the fund's balance fell by more than `maxLoss`.
    function budgetedSend(address token, address to, uint256 amount, uint256 maxLoss)
        external
        override
        returns (uint256 loss)
    {
        return BudgetedTransfer.sendCapped(token, to, amount, maxLoss);
    }

    /// @inheritdoc IInsuranceFund
    /// @notice Allows anyone to donate quote tokens to the insurance fund.
    /// @dev Uses pull-pattern: transfers tokens from sender and verifies balance delta.
    function donate(uint256 amount) external override {
        require(amount > 0, "IF: amount=0");

        // Pull tokens from sender and verify actual receipt
        uint256 balanceBefore = IERC20(_quoteToken).balanceOf(address(this));
        IERC20(_quoteToken).safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = IERC20(_quoteToken).balanceOf(address(this)) - balanceBefore;
        require(received > 0, "IF: no tokens received");

        _totalReceived += received;
        _dust = 0;
        emit Donated(msg.sender, received);
    }

    /// @inheritdoc IInsuranceFund
    /// @dev The fund's ClearingHouse cannot lose its payout authorization while a registered market
    ///      uses this fund (MarketRegistry.fundMarketCount): the market's uncovered losses and keeper
    ///      incentives would then be refused although the reserves are here. Move every such market to
    ///      a funded, authorized replacement fund (MarketRegistry.setMarketParams) first.
    function setAuthorized(address caller, bool allowed) external override onlyActiveOwner {
        if (!allowed && caller == _clearinghouse) {
            address registry = _marketRegistry();
            require(
                registry == address(0) || IFundDependencies(registry).fundMarketCount(address(this)) == 0,
                "IF: fund in use"
            );
        }
        if (allowed) _authorized.add(caller);
        else _authorized.remove(caller);
        emit AuthorizedUpdated(caller, allowed);
    }

    /// @inheritdoc IInsuranceFund
    /// @notice Enables or disables a fee router address. Only callable by the owner.
    /// @dev A router cannot be disabled while a registered market pairs it with this fund and it
    ///      sends a share of fees here, nor while the ClearingHouse still holds fees booked for it
    ///      (sweep them first with ClearingHouse.sweepFees): its pushes would be refused and the fees
    ///      left pending. Move the markets to another router and fund, sweep, then disable.
    function setFeeRouter(address router_, bool allowed) external override onlyActiveOwner {
        require(router_ != address(0), "IF: router=0");
        if (!allowed && _routers[router_]) require(!_routerInUse(router_), "IF: router in use");
        _routers[router_] = allowed;
        emit RouterUpdated(router_, allowed);
    }

    /// @inheritdoc IInsuranceFund
    /// @dev The ClearingHouse pays a market's funding surplus straight from the vault into the fund
    ///      and books it with this call (ClearingHouse.sweepFundingSurplus), so the tokens move once.
    ///      Only tokens that are in the fund and not yet tracked can be booked, and no more than
    ///      `amount`: other plain transfers stay untracked until the owner's `sync`.
    function onSurplusReceived(uint256 amount) external override returns (uint256 booked) {
        require(_authorized.contains(msg.sender), "IF: not authorized");
        uint256 tokenBalance = IERC20(_quoteToken).balanceOf(address(this));
        uint256 tracked = _totalReceived - _totalPaid;
        if (tokenBalance > tracked) {
            booked = tokenBalance - tracked;
            if (booked > amount) booked = amount;
            _totalReceived += booked;
            _dust = 0;
            emit Donated(msg.sender, booked);
        }
    }

    /// @inheritdoc IInsuranceFund
    /// @dev Books quote tokens that reached the fund without `donate`/`onFeeReceived` (plain
    /// transfers) into `_totalReceived`, so they become available for payouts.
    function sync() external override onlyActiveOwner returns (uint256 booked) {
        uint256 tokenBalance = IERC20(_quoteToken).balanceOf(address(this));
        uint256 tracked = _totalReceived - _totalPaid;
        if (tokenBalance > tracked) {
            booked = tokenBalance - tracked;
            _totalReceived += booked;
            _dust = 0;
            emit Synced(booked);
        }
    }

    /// @inheritdoc IInsuranceFund
    function rescueToken(address token, address to, uint256 amount) external override onlyActiveOwner {
        require(token != _quoteToken, "IF: cannot rescue quote");
        require(to != address(0), "IF: to=0");
        IERC20(token).safeTransfer(to, amount);
        emit TokenRescued(token, to, amount);
    }

    /// @dev The registry read by the fund's ClearingHouse, or zero when the fund has none.
    function _marketRegistry() internal view returns (address) {
        address ch = _clearinghouse;
        if (ch == address(0) || ch.code.length == 0) return address(0);
        return IFundClearingHouse(ch).marketRegistry();
    }

    /// @dev Whether a market still pushes a fund share through `router_`, or fees booked for it are
    ///      still waiting in the ClearingHouse.
    function _routerInUse(address router_) internal view returns (bool) {
        address registry = _marketRegistry();
        if (registry == address(0)) return false;
        IFundClearingHouse ch = IFundClearingHouse(_clearinghouse);
        if (ch.pendingTradeFees(router_, _quoteToken) != 0 || ch.pendingLiqPenalties(router_, _quoteToken) != 0) {
            return true;
        }
        if (IFundDependencies(registry).fundRouterMarketCount(address(this), router_) == 0) return false;
        return IFundRouterSplits(router_).tradeToFundBps() != 0 || IFundRouterSplits(router_).liqToFundBps() != 0;
    }

    // ========= Views =========
    /// @inheritdoc IInsuranceFund
    function quoteToken() external view override returns (address) {
        return _quoteToken; 
    }

    /// @inheritdoc IInsuranceFund
    function clearinghouse() external view override returns (address) { 
        return _clearinghouse; 
    }

    /// @inheritdoc IInsuranceFund
    function isRouter(address router_) external view override returns (bool) {
        return _routers[router_];
    }

    /// @inheritdoc IInsuranceFund
    function isAuthorized(address caller) external view override returns (bool) {
        return _authorized.contains(caller);
    }

    /// @notice Number of addresses that may request payouts.
    function authorizedCount() external view returns (uint256) {
        return _authorized.length();
    }

    /// @notice The `index`-th address that may request payouts (order changes on removal).
    function authorizedAt(uint256 index) external view returns (address) {
        return _authorized.at(index);
    }

    /// @inheritdoc IInsuranceFund
    function balance() external view override returns (uint256) {
        return IERC20(_quoteToken).balanceOf(address(this));
    }

    /// @inheritdoc IInsuranceFund
    function totalReceived() external view override returns (uint256) {
        return _totalReceived; 
    }

    /// @notice Tracked units a payout left that the fund cannot send; a payout of at most this pays 0
    ///         until an inflow clears it (see payout).
    function unspendableDust() external view returns (uint256) {
        return _dust;
    }

    /// @inheritdoc IInsuranceFund
    function totalPaid() external view override returns (uint256) {
        return _totalPaid;
    }

    /// @notice Disabled: renouncing would permanently remove authorization and fee-router authority.
    function renounceOwnership() public pure override {
        revert("IF: renounce disabled");
    }
}
