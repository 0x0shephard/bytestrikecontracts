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
    /// @dev Hash of the revert data with which the token refused, right after a transfer out of the
    ///      fund went through, one more than the fund held: a shortage (see payout). A fact about
    ///      the token, refreshed by every payout that sends something.
    bytes32 private _shortage;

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
        _recordFirstShortage();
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
    ///      Dust. Under a sender surcharge the fund can hold a tracked balance too small to send
    ///      anything out of (left by a payout, brought into an empty fund by a small inflow, or left
    ///      below a surcharge the issuer raised), under a token that does not name the fund short
    ///      (e.g. a flat surcharge of 2 and 1 unit held). No transfer in that state can tell it from a
    ///      refusal: a pause fails a unit and zero too. So the fund records how the token reports a
    ///      shortage: right after a transfer out of it went through (every payout that sends
    ///      something, one that fits whole included), the revert data of one more than it holds,
    ///      which costs more than it holds, unless a zero move fails with the same data (a refusal the
    ///      transfer set off, like a cooldown); before sizing a payout once a unit has moved, the same
    ///      probe on the balance then; and, while there is no record yet, on a donation, fee or surplus
    ///      the fund books (see _recordFirstShortage). Revert data that tells nothing apart (none,
    ///      or a false return) is never recorded. A payout that does not go through whole at no surcharge
    ///      (tried first with a budget of exactly the amount, undone if it costs more) probes one
    ///      unit (undone): if it fails with exactly the recorded shortage data, no amount fits (none
    ///      costs less than a unit) and the payout pays 0 without a transfer. Any other failure (a
    ///      pause, a deny list, a cooldown, a minimum transfer) runs the payout as usual, which pays
    ///      what fits or bubbles the failure, unless the token reports the real shortage before
    ///      checking those (nothing could be paid then anyway). Nothing is recorded about the balance
    ///      or the surcharge, so neither can go stale. This relies on the token reporting a shortage
    ///      with data it gives no refusal (see the README's supported quote tokens): a token that
    ///      reports a refusal exactly as a shortage (returning false for both, say) would have it
    ///      read as a shortage here.
    function payout(address to, uint256 amount) external override returns (uint256 paid) {
        require(_authorized.contains(msg.sender), "IF: not authorized");
        require(to != address(0), "IF: to=0");
        require(amount > 0, "IF: amount=0");
        uint256 budget = _totalReceived - _totalPaid;
        require(amount <= budget, "IF: payout exceeds tracked");
        uint256 held = IERC20(_quoteToken).balanceOf(address(this));
        if (held < budget) budget = held;
        require(budget > 0, "IF: no balance");
        // A token that takes nothing from the fund beyond the amount pays it whole, without probes
        try IBudgetedSender(address(this)).budgetedSend(_quoteToken, to, amount, amount) returns (uint256 l) {
            _totalPaid += l;
            _recordShortage(to, amount);
            emit Payout(to, amount);
            return amount;
        } catch {}
        (bool moved,, bytes memory reason) = BudgetedTransfer.probe(IERC20(_quoteToken), to, 1);
        if (!moved) {
            // A unit refused as a shortage: no amount fits (none costs less than a unit)
            if (keccak256(reason) == _shortage) {
                emit Payout(to, 0);
                return 0;
            }
        } else {
            // A unit moves, so nothing refuses every transfer: one more than held fails as a shortage
            (bool more,, bytes memory r) = BudgetedTransfer.probe(IERC20(_quoteToken), to, held + 1);
            if (!more) _setShortage(r);
        }
        uint256 loss;
        (paid, loss) = BudgetedTransfer.sendWithin(IERC20(_quoteToken), to, amount, budget);
        _totalPaid += loss;
        // (a unit that moved shows no minimum transfer above one unit can be what refuses the probe)
        if (paid != 0 && moved) _recordShortage(to, 1);
        emit Payout(to, paid);
    }

    /// @dev Right after a transfer to `to` went through in which an amount of at least `floor`
    ///      moved: records the revert data with which the token refuses one more than the fund holds,
    ///      or `floor` if larger (either costs more than the fund holds, and an amount that moved is
    ///      not below a minimum transfer), unless a zero move fails with the same data (a refusal the
    ///      transfer itself set off, a cooldown say, may fail every amount; a shortage lets zero
    ///      through or fails it differently, except under a surcharge on zero moves above what is
    ///      left, when the earlier record stays).
    function _recordShortage(address to, uint256 floor) internal {
        IERC20 token = IERC20(_quoteToken);
        uint256 a = token.balanceOf(address(this)) + 1;
        (bool moved,, bytes memory reason) = BudgetedTransfer.probe(token, to, a > floor ? a : floor);
        if (moved) return;
        bytes memory zero;
        (moved,, zero) = BudgetedTransfer.probe(token, to, 0);
        if (moved || keccak256(zero) != keccak256(reason)) _setShortage(reason);
    }

    /// @dev Records `reason` as the token's shortage data unless it tells nothing apart: no data, or
    ///      a false return (a token may report a pause the same way).
    function _setShortage(bytes memory reason) internal {
        if (reason.length == 0 || (reason.length == 4 && bytes4(reason) == BudgetedTransfer.TransferReturnedFalse.selector)) {
            return;
        }
        _shortage = keccak256(reason);
    }

    /// @dev Until the fund has a shortage record, an inflow it books records one: the revert data
    ///      with which the token refuses a transfer of one more than the fund holds to the fund
    ///      itself (it costs more than the fund holds). Tokens just came in, so the fund is not
    ///      paused or blocked out; the fund as recipient means a deny list on a payout recipient
    ///      cannot be what is recorded. One more than the fund holds is more than the inflow, which
    ///      moved in one transfer, so a minimum transfer cannot refuse it either (sync, which books
    ///      tokens no transfer may have brought, records nothing). A token refusing a self-transfer
    ///      ahead of its balance check records that refusal, which no payout probe to another
    ///      recipient matches (a payout reverts instead of paying 0 until a payout that sends
    ///      something records the shortage).
    function _recordFirstShortage() internal {
        if (_shortage != bytes32(0)) return;
        IERC20 token = IERC20(_quoteToken);
        (bool moved,, bytes memory reason) =
            BudgetedTransfer.probe(token, address(this), token.balanceOf(address(this)) + 1);
        if (!moved) _setShortage(reason);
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
        _recordFirstShortage();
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
        if (amount > 0 && tokenBalance > tracked) {
            booked = tokenBalance - tracked;
            if (booked > amount) booked = amount;
            _totalReceived += booked;
            _recordFirstShortage();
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


    /// @inheritdoc IInsuranceFund
    function totalPaid() external view override returns (uint256) {
        return _totalPaid;
    }

    /// @notice Disabled: renouncing would permanently remove authorization and fee-router authority.
    function renounceOwnership() public pure override {
        revert("IF: renounce disabled");
    }
}
