// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IInsuranceFund} from "./Interfaces/IInsuranceFund.sol";
import {IFeeRouter} from "./Interfaces/IFeeRouter.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {HandoverOwnable} from "./Libraries/HandoverOwnable.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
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
contract InsuranceFund is IInsuranceFund, IBudgetedSender, HandoverOwnable, ReentrancyGuardTransient {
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
    /// @dev Modular live tracked reserve (exact whenever the live reserve < 2^256).
    function _tracked() private view returns (uint256) {
        unchecked {
            return _totalReceived - _totalPaid;
        }
    }

    /// @inheritdoc IInsuranceFund
    /// @dev Uses pull-pattern: verifies actual token balance increase to prevent spoofed accounting.
    function onFeeReceived(uint256 amount) external override nonReentrant {
        require(_routers[msg.sender], "IF: not router");
        require(!(msg.sender == owner() && _handoverFrozen()), "IF: handover pending");
        require(amount > 0, "IF: amount=0");
        
        // Pull-pattern: verify tokens were actually transferred by checking balance delta
        uint256 balanceBefore = IERC20(_quoteToken).balanceOf(address(this));
        IERC20(_quoteToken).safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = IERC20(_quoteToken).balanceOf(address(this)) - balanceBefore;
        // FeeRouter matches this exact reason to keep a share delivered as nothing with the treasury.
        require(received > 0, "IF: no tokens received");
        
        unchecked {
            _totalReceived += received;
        }
        emit FeeReceived(msg.sender, received);
    }

    /// @inheritdoc IInsuranceFund
    /// @dev Books what the fund actually lost. A quote token that takes a surcharge from the sender
    ///      costs the fund more than it pays out, so the payout is sized for the payout and its
    ///      surcharge together to fit what the fund may spend, its tracked balance capped at the
    ///      tokens it holds (BudgetedTransfer.sendWithin). Reverts if amount exceeds the tracked
    ///      balance or if the spendable balance (tracked balance capped at actual token holdings) is
    ///      zero; otherwise a token that takes nothing beyond the amount pays amount whole in one
    ///      transfer when the initial whole transfer succeeds (if the initial whole transfer fails,
    ///      BudgetedTransfer probes and may pay in parts or revert; live balance below tracked caps
    ///      the budget). Less, possibly
    ///      nothing, is paid only on proof that the payout and its surcharge do not fit: a move that
    ///      went through showing its surcharge, or OpenZeppelin 5's ERC20InsufficientBalance naming
    ///      the fund. Every other failure reverts the payout (and the liquidation drawing on it): a
    ///      pause, a freeze or deny list on either side, a cooldown, a per-block limit, a
    ///      per-transfer limit the payout cannot cross in a few parts, a minimum transfer, a token
    ///      that returns false, whatever the token does with a zero transfer. The fund keeps no record of earlier transfers or failures, so no earlier
    ///      inflow, payout or token state can make a later payout pay less.
    ///      Dust under a sender surcharge (a tracked balance too small to send any amount out of,
    ///      e.g. 1 unit under a flat surcharge of 2) pays 0 when the token names the fund short with
    ///      ERC20InsufficientBalance; under a token that reports it otherwise, the payout reverts
    ///      until the fund is topped up (see the README's supported quote tokens).
    function payout(address to, uint256 amount) external override nonReentrant returns (uint256 paid) {
        require(_authorized.contains(msg.sender), "IF: not authorized");
        require(!(msg.sender == owner() && _handoverFrozen()), "IF: handover pending");
        require(to != address(0), "IF: to=0");
        require(amount > 0, "IF: amount=0");
        uint256 budget = _tracked();
        require(amount <= budget, "IF: payout exceeds tracked");
        uint256 held = IERC20(_quoteToken).balanceOf(address(this));
        if (held < budget) budget = held;
        require(budget > 0, "IF: no balance");
        uint256 loss;
        (paid, loss) = BudgetedTransfer.sendWithin(IERC20(_quoteToken), to, amount, budget);
        unchecked {
            _totalPaid += loss;
        }
        emit Payout(to, paid);
    }

    /// @inheritdoc IBudgetedSender
    /// @dev Self-call of payout (BudgetedTransfer.sendWithin): transfers `amount` and reverts,
    ///      undoing the transfer, when the fund's balance fell by more than `maxLoss`.
    ///      MUST remain unguarded (no nonReentrant) so payout()'s self-call executes.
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
    function donate(uint256 amount) external override nonReentrant {
        require(amount > 0, "IF: amount=0");

        // Pull tokens from sender and verify actual receipt
        uint256 balanceBefore = IERC20(_quoteToken).balanceOf(address(this));
        IERC20(_quoteToken).safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = IERC20(_quoteToken).balanceOf(address(this)) - balanceBefore;
        require(received > 0, "IF: no tokens received");

        unchecked {
            _totalReceived += received;
        }
        emit Donated(msg.sender, received);
    }

    /// @inheritdoc IInsuranceFund
    /// @dev The fund's ClearingHouse cannot lose its payout authorization while a registered market
    ///      uses this fund (MarketRegistry.fundMarketCount): the market's uncovered losses and funding
    ///      debt shortfalls would then be refused although the reserves are here (keeper incentives are
    ///      paid only from the liquidated account's collateral). Move every such market to a funded,
    ///      authorized replacement fund (MarketRegistry.setMarketParams) first.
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
    ///      (sweep them first with ClearingHouse.sweepFees), nor while the router still owes an
    ///      unsettled share to this fund (settle it first with FeeRouter.settleOwed): its pushes
    ///      would be refused and the fees left pending. Move the markets to another router and fund,
    ///      sweep, settle owed shares, then disable.
    function setFeeRouter(address router_, bool allowed) external override onlyActiveOwner {
        require(router_ != address(0), "IF: router=0");
        if (allowed) require(IFeeRouter(router_).quoteToken() == _quoteToken, "IF: router quote mismatch");
        else if (_routers[router_]) require(!_routerInUse(router_), "IF: router in use");
        _routers[router_] = allowed;
        emit RouterUpdated(router_, allowed);
    }

    /// @inheritdoc IInsuranceFund
    /// @dev The ClearingHouse pays a market's funding surplus straight from the vault into the fund
    ///      and books it with this call (ClearingHouse.sweepFundingSurplus), so the tokens move once.
    ///      Only tokens that are in the fund and not yet tracked can be booked, and no more than
    ///      `amount`: other plain transfers stay untracked until the owner's `sync`.
    function onSurplusReceived(uint256 amount) external override nonReentrant returns (uint256 booked) {
        require(_authorized.contains(msg.sender), "IF: not authorized");
        require(!(msg.sender == owner() && _handoverFrozen()), "IF: handover pending");
        uint256 tokenBalance = IERC20(_quoteToken).balanceOf(address(this));
        uint256 tracked = _tracked();
        if (amount > 0 && tokenBalance > tracked) {
            booked = tokenBalance - tracked;
            if (booked > amount) booked = amount;
            unchecked {
                _totalReceived += booked;
            }
            emit Donated(msg.sender, booked);
        }
    }

    /// @inheritdoc IInsuranceFund
    /// @dev Books quote tokens that reached the fund without `donate`/`onFeeReceived` (plain
    /// transfers) into `_totalReceived`, so they become available for payouts.
    function sync() external override onlyActiveOwner nonReentrant returns (uint256 booked) {
        uint256 tokenBalance = IERC20(_quoteToken).balanceOf(address(this));
        uint256 tracked = _tracked();
        if (tokenBalance > tracked) {
            booked = tokenBalance - tracked;
            unchecked {
                _totalReceived += booked;
            }
            emit Synced(booked);
        }
    }

    /// @inheritdoc IInsuranceFund
    function rescueToken(address token, address to, uint256 amount) external override onlyActiveOwner nonReentrant {
        require(token != _quoteToken, "IF: cannot rescue quote");
        require(to != address(0), "IF: to=0");
        uint256 quoteBefore = IERC20(_quoteToken).balanceOf(address(this));
        IERC20(token).safeTransfer(to, amount);
        require(IERC20(_quoteToken).balanceOf(address(this)) >= quoteBefore, "IF: cannot rescue quote");
        emit TokenRescued(token, to, amount);
    }

    /// @dev The registry read by the fund's ClearingHouse, or zero when the fund has none.
    function _marketRegistry() internal view returns (address) {
        address ch = _clearinghouse;
        if (ch == address(0) || ch.code.length == 0) return address(0);
        return IFundClearingHouse(ch).marketRegistry();
    }

    function _staticWord(address target, bytes4 sel) internal view returns (bool ok, uint256 val) {
        if (target.code.length == 0) return (false, 0);
        assembly ("memory-safe") {
            mstore(0x00, sel)
            let success := staticcall(gas(), target, 0x00, 0x04, 0x00, 0x20)
            if and(success, iszero(lt(returndatasize(), 0x20))) {
                ok := 1
                val := mload(0x00)
            }
        }
    }

    function _routerOwedHere(address router_) internal view returns (uint256) {
        (bool okF, uint256 fWord) = _staticWord(router_, bytes4(keccak256("insuranceFund()")));
        if (!okF || address(uint160(fWord)) != address(this)) return 0;
        (bool okT, uint256 tot) = _staticWord(router_, bytes4(keccak256("totalOwed()")));
        if (okT) return tot;
        (bool ok1, uint256 tOwed) = _staticWord(router_, bytes4(keccak256("tradeFundOwed()")));
        (bool ok2, uint256 lOwed) = _staticWord(router_, bytes4(keccak256("liqFundOwed()")));
        return (ok1 ? tOwed : 0) + (ok2 ? lOwed : 0);
    }

    /// @dev Whether a market still pushes a fund share through `router_`, fees booked for it are
    ///      still waiting in the ClearingHouse, or the router still owes deferred shares to this fund.
    function _routerInUse(address router_) internal view returns (bool) {
        if (_routerOwedHere(router_) != 0) return true;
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

    function transferOwnership(address newOwner) public override {
        _checkOwner();
        if (newOwner != address(0) && newOwner != owner()) {
            require(!_authorized.contains(newOwner) && !_routers[newOwner], "IF: new owner has role");
        }
        super.transferOwnership(newOwner);
    }

    function _requireHandoverReady() internal view override {
        address currentOwner = owner();
        require(!_authorized.contains(currentOwner) && !_routers[currentOwner], "IF: owner has role");
    }

    /// @notice Disabled: renouncing would permanently remove authorization and fee-router authority.
    function renounceOwnership() public pure override {
        revert("IF: renounce disabled");
    }
}
