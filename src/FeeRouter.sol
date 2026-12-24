// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IInsuranceFund} from "./Interfaces/IInsuranceFund.sol";
import {IFeeRouter} from "./Interfaces/IFeeRouter.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {BudgetedTransfer, IBudgetedSender} from "./Libraries/BudgetedTransfer.sol";
import {Calculations} from "./Libraries/Calculations.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {HandoverOwnable} from "./Libraries/HandoverOwnable.sol";

/// @dev The ClearingHouse getters read by FeeRouter.
interface IRouterClearingHouse {
	function marketRegistry() external view returns (address);
	function pendingTradeFees(address feeRouter, address token) external view returns (uint256);
	function pendingLiqPenalties(address feeRouter, address token) external view returns (uint256);
}

/// @dev MarketRegistry's count of markets routing through a router.
interface IRouterDependencies {
	function routerMarketCount(address router) external view returns (uint256);
}

/// @title FeeRouter
/// @notice Token-specific router that receives fees and routes to InsuranceFund.
/// @dev Deploy one instance per quote token. Clearinghouse should transfer tokens here first, then call hooks.
///      The owner's levers (splits, fund, treasury admin, treasury withdrawals) freeze while an
///      ownership transfer is pending (HandoverOwnable), so the outgoing key cannot change what the
///      new owner accepts.
contract FeeRouter is IFeeRouter, IBudgetedSender, HandoverOwnable {
	using SafeERC20 for IERC20;

	error UneconomicCatchUp();

	uint256 public constant BPS_DENOMINATOR = 10_000;

	address public immutable quoteToken;    // ERC20 this router handles
	address public clearinghouse;           // single CH allowed to call hooks
	address public insuranceFund;           // destination for fund share
	address public treasuryAdmin;           // address authorized to withdraw treasury share

	// Basis points splits. Remainder (if any) goes to treasury.
	uint16 public tradeToFundBps;           // out of 10000
	uint16 public liqToFundBps;             // out of 10000
	uint16 private _tradeFundRemainder;     // sub-unit numerator carry (< BPS_DENOMINATOR), packed
	uint16 private _liqFundRemainder;       // sub-unit numerator carry (< BPS_DENOMINATOR), packed
	uint256 public tradeFundOwed;           // deferred fund share (budget-exhausted or uneconomic catch-up; raw top-ups alone do not resolve uneconomic deferrals — larger or accumulated smaller receipts can resolve an uneconomic catch-up once toFund >= max(surcharge - actualAmount, 0); separately, the active owner can use settleOwed() whenever the router can deliver totalOwed() in full, including transfer costs)
	uint256 public liqFundOwed;             // deferred fund share (budget-exhausted or uneconomic catch-up; raw top-ups alone do not resolve uneconomic deferrals — larger or accumulated smaller receipts can resolve an uneconomic catch-up once toFund >= max(surcharge - actualAmount, 0); separately, the active owner can use settleOwed() whenever the router can deliver totalOwed() in full, including transfer costs)
	uint256 public tradePool;               // gross deferred trade-fee balance (owed + deferred treasury)
	uint256 public liqPool;                 // gross deferred liq-penalty balance (owed + deferred treasury)

	modifier onlyCH() {
		require(msg.sender == clearinghouse, "FR: not CH");
		_;
	}

	/// @param _quoteToken ERC20 token to route.
	/// @param _insuranceFund Insurance fund address for this token.
	/// @param _treasuryAdmin Address authorized to withdraw accumulated treasury fees.
	/// @param _clearinghouse Central clearinghouse allowed to trigger routing.
	/// @param _tradeToFundBps Portion of trade fees sent to insurance fund.
	/// @param _liqToFundBps Portion of liquidation penalties sent to insurance fund.
	constructor(
		address _quoteToken,
		address _insuranceFund,
		address _treasuryAdmin,
		address _clearinghouse,
		uint16 _tradeToFundBps,
		uint16 _liqToFundBps
	) Ownable(msg.sender) {
		require(_quoteToken != address(0), "FR: token=0");
		require(_insuranceFund != address(0), "FR: fund=0");
		require(_treasuryAdmin != address(0), "FR: treasury admin=0");
		require(_clearinghouse != address(0), "FR: CH=0");
		require(_tradeToFundBps <= BPS_DENOMINATOR && _liqToFundBps <= BPS_DENOMINATOR, "FR: bps>1e4");
		require(IInsuranceFund(_insuranceFund).quoteToken() == _quoteToken, "FR: fund quote mismatch");
		require(IInsuranceFund(_insuranceFund).clearinghouse() == _clearinghouse, "FR: fund CH mismatch");
		quoteToken = _quoteToken;
		insuranceFund = _insuranceFund;
		treasuryAdmin = _treasuryAdmin;
		clearinghouse = _clearinghouse;
		tradeToFundBps = _tradeToFundBps;
		liqToFundBps = _liqToFundBps;
		emit InsuranceFundSet(_insuranceFund);
		emit TreasuryAdminSet(_treasuryAdmin);
		emit ClearinghouseSet(_clearinghouse);
		emit SplitsSet(_tradeToFundBps, _liqToFundBps);
	}

	/// @inheritdoc IFeeRouter
	/// @dev Takes no balance delta: it splits `amount` capped at the router's unreserved token balance
	/// (`actualBalance - tradePool - liqPool`), so a fee whose transfer delivered less (or tokens already held)
	/// bounds what is split. A zero amount (a push whose sender surcharge left no room to send anything,
	/// the fee staying booked in the ClearingHouse) routes nothing instead of reverting, so it cannot
	/// block the push of another ledger.
	function onTradeFee(uint256 amount) external override onlyCH {
		_route(amount, false);
	}

	/// @inheritdoc IFeeRouter
	/// @dev Takes no balance delta: it splits `amount` capped at the router's unreserved token balance (see
	/// onTradeFee). A zero amount routes nothing (see onTradeFee).
	function onLiquidationPenalty(uint256 amount) external override onlyCH {
		_route(amount, true);
	}

	/// @dev Splits `amount` (capped at the router's unreserved balance) using per-ledger numerator carry
	///      and sends the fund's share via BudgetedTransfer.sendWithinEx bounded by `min(avail, oldPool + actualAmount)`,
	///      preserving both deferred fund shares and their paired treasury catch-up budget (`tradePool`/`liqPool`).
	///      Emits newly released treasury funds as `toTreasury` (excluding any deferred fund share and
	///      its paired deferred pool), and tracks deferrals/write-offs explicitly (`FundShareDeferred`'s
	///      3rd argument emits that ledger's updated owed balance, not the combined `totalOwed()`). If
	///      the router holds zero unreserved balance to split (`actualAmount == 0`), the emitted
	///      `TradeFeeRouted` / `LiquidationPenaltyRouted` event still reports the full requested `amount`
	///      as `totalAmount` with `0, 0` splits.
	function _route(uint256 amount, bool isLiq) internal {
		IERC20 token = IERC20(quoteToken);
		uint256 actualBalance = BudgetedTransfer.tokenBalance(quoteToken, address(this));
		uint256 oldPool = isLiq ? liqPool : tradePool;
		uint256 otherPool = isLiq ? tradePool : liqPool;
		uint256 unreserved = actualBalance > oldPool + otherPool ? actualBalance - oldPool - otherPool : 0;
		uint256 actualAmount = unreserved < amount ? unreserved : amount;

		if (actualAmount == 0) {
			if (isLiq) emit LiquidationPenaltyRouted(amount, 0, 0);
			else emit TradeFeeRouted(amount, 0, 0);
			return;
		}

		uint256 bps = isLiq ? liqToFundBps : tradeToFundBps;
		uint256 toFund;
		uint256 toTreasury = actualAmount;
		if (bps != 0) {
			uint256 rem = mulmod(actualAmount, bps, BPS_DENOMINATOR)
				+ uint256(isLiq ? _liqFundRemainder : _tradeFundRemainder);
			uint256 share = Calculations.mulDiv(actualAmount, bps, BPS_DENOMINATOR) + rem / BPS_DENOMINATOR;
			if (isLiq) _liqFundRemainder = uint16(rem % BPS_DENOMINATOR);
			else _tradeFundRemainder = uint16(rem % BPS_DENOMINATOR);

			uint256 oldOwed = isLiq ? liqFundOwed : tradeFundOwed;
			uint256 target = share + oldOwed;
			uint256 availOtherPool = actualBalance > otherPool ? actualBalance - otherPool : 0;
			uint256 budget = oldPool + actualAmount;
			if (budget > availOtherPool) budget = availOtherPool;
			uint256 loss;
			bool budgetExhausted;
			if (oldPool != 0) {
				try this.sendCatchUp(target, budget, actualAmount) returns (
					uint256 sent, uint256 spent, bool exh
				) {
					(toFund, loss, budgetExhausted) = (sent, spent, exh);
				} catch (bytes memory err) {
					if (err.length == 4 && bytes4(err) == UneconomicCatchUp.selector) {
						budgetExhausted = true;
					} else {
						_bubble(err);
					}
				}
			} else {
				(toFund, loss, budgetExhausted) = BudgetedTransfer.sendWithinEx(token, insuranceFund, target, budget);
			}

			if (toFund == 0 && !budgetExhausted && target > 0 && budget > 0) {
				// NothingDelivered (recipient-side fee consumed entire pull): keep prior owed/pool intact,
				// release current receipt to treasury, and report current share as written off.
				if (share > 0) emit FundShareWrittenOff(isLiq, share);
			} else {
				uint256 remaining = budget > loss ? budget - loss : 0;
				uint256 shortfall = target > toFund ? target - toFund : 0;
				uint256 nextOwed = shortfall < remaining ? shortfall : remaining;
				uint256 nextPool = nextOwed == 0 ? 0 : remaining;
				toTreasury = remaining - nextPool;

				if (nextOwed > oldOwed) {
					emit FundShareDeferred(isLiq, nextOwed - oldOwed, nextOwed);
				}
				uint256 writtenOff = shortfall - nextOwed;
				if (writtenOff > 0) {
					emit FundShareWrittenOff(isLiq, writtenOff);
				}

				if (isLiq) {
					liqFundOwed = nextOwed;
					liqPool = nextPool;
				} else {
					tradeFundOwed = nextOwed;
					tradePool = nextPool;
				}
			}
		}

		if (isLiq) emit LiquidationPenaltyRouted(actualAmount, toFund, toTreasury);
		else emit TradeFeeRouted(actualAmount, toFund, toTreasury);
	}

	/// @dev Router-only self-call wrapping BudgetedTransfer.sendWithinEx for deferred-pool catch-up:
	///      reverts UneconomicCatchUp (undoing the transfer so `_route` defers instead) when the transfer
	///      surcharge drawn from the reserved pool exceeds `toFund` delivered to the insurance fund.
	function sendCatchUp(uint256 target, uint256 budget, uint256 actualAmount)
		external
		returns (uint256 toFund, uint256 loss, bool budgetExhausted)
	{
		if (msg.sender != address(this)) revert BudgetedTransfer.NotSelf();
		(toFund, loss, budgetExhausted) =
			BudgetedTransfer.sendWithinEx(IERC20(quoteToken), insuranceFund, target, budget);
		uint256 surcharge = loss > toFund ? loss - toFund : 0;
		if (surcharge > actualAmount && surcharge - actualAmount > toFund) revert UneconomicCatchUp();
	}

	/// @inheritdoc IBudgetedSender
	/// @dev Self-call of _route (BudgetedTransfer.sendWithin): approves max so allowance-first
	///      sender-surcharge tokens surface balance shortages rather than allowance reverts, lets the
	///      fund pull (InsuranceFund.onFeeReceived), resets approval to 0, and settles the router's loss.
	function budgetedSend(address token, address to, uint256 amount, uint256 maxLoss)
		external
		override
		returns (uint256 loss)
	{
		if (msg.sender != address(this)) revert BudgetedTransfer.NotSelf();
		uint256 balanceBefore = IERC20(token).balanceOf(address(this));
		IERC20(token).forceApprove(to, type(uint256).max);
		try IInsuranceFund(to).onFeeReceived(amount) {}
		catch (bytes memory err) {
			if (_nothingReceived(err)) revert BudgetedTransfer.NothingDelivered();
			_bubble(err);
		}
		IERC20(token).forceApprove(to, 0);
		return BudgetedTransfer.settle(token, balanceBefore, maxLoss);
	}

	function _bubble(bytes memory err) internal pure {
		assembly ("memory-safe") {
			revert(add(err, 32), mload(err))
		}
	}

	/// @dev True for the fund's refusal of a pull that delivered no tokens.
	function _nothingReceived(bytes memory err) internal pure returns (bool) {
		return keccak256(err) == keccak256(abi.encodeWithSignature("Error(string)", "IF: no tokens received"));
	}

	// ===== Admin =====

	/// @inheritdoc IFeeRouter
	/// @dev While a share of fees goes to the fund, the new fund must already accept this router
	///      (InsuranceFund.setFeeRouter), or every push would be refused and the fees left pending.
	/// @dev Refused while a registered market routes through this router (the count kept by the
	///      registry of this router's ClearingHouse): retargeting would send the market's fees to a
	///      fund other than the one its losses are drawn from. To rotate a live destination, deploy a
	///      new router for the new fund and switch the market's pair with MarketRegistry.setMarketParams.
	function setInsuranceFund(address fund) external override onlyActiveOwner {
		require(fund != address(0), "FR: fund=0");
		require(liveMarketCount() == 0, "FR: router in use");
		require(IInsuranceFund(fund).quoteToken() == quoteToken, "FR: fund quote mismatch");
		require(IInsuranceFund(fund).clearinghouse() == clearinghouse, "FR: fund CH mismatch");
		if (clearinghouse.code.length != 0) {
			require(
				IRouterClearingHouse(clearinghouse).pendingTradeFees(address(this), quoteToken) == 0
					&& IRouterClearingHouse(clearinghouse).pendingLiqPenalties(address(this), quoteToken) == 0,
				"FR: pending fees"
			);
		}
		_requireFundAcceptsRouter(fund, tradeToFundBps, liqToFundBps);
		require(totalOwed() == 0, "FR: owed to fund");
		insuranceFund = fund;
		tradePool = 0;
		liqPool = 0;
		emit InsuranceFundSet(fund);
	}

	/// @inheritdoc IFeeRouter
	function totalOwed() public view override returns (uint256) {
		return tradeFundOwed + liqFundOwed;
	}

	/// @inheritdoc IFeeRouter
	/// @dev Atomically settles all deferred insurance-fund debt using the router's full token balance
	///      as budget; reverts if the balance cannot deliver `totalOwed()` in full (top up router first).
	function settleOwed() external override onlyActiveOwner {
		uint256 owed = totalOwed();
		if (owed == 0) return;
		uint256 bal = BudgetedTransfer.tokenBalance(quoteToken, address(this));
		(uint256 sent, uint256 loss,) = BudgetedTransfer.sendWithinEx(IERC20(quoteToken), insuranceFund, owed, bal);
		require(sent == owed, "FR: settle short");
		uint256 pooled = tradePool + liqPool;
		uint256 released = pooled > loss ? pooled - loss : 0;
		tradeFundOwed = 0;
		liqFundOwed = 0;
		tradePool = 0;
		liqPool = 0;
		emit FundOwedSettled(sent, loss);
		if (released != 0) emit DeferredTreasuryReleased(released);
	}

	/// @inheritdoc IFeeRouter
	function setTreasuryAdmin(address _treasuryAdmin) external override onlyActiveOwner {
		require(_treasuryAdmin != address(0), "FR: treasury admin=0");
		treasuryAdmin = _treasuryAdmin;
		emit TreasuryAdminSet(_treasuryAdmin);
	}

	/// @inheritdoc IFeeRouter
	/// @dev Callable by `_activeOwner()` (down to `totalOwed()`, deterministically trimming deferred
	///      treasury pools `tradePool` then `liqPool` and emitting `DeferredTreasuryReleased`) or by
	///      `treasuryAdmin` (floored at `tradePool + liqPool`). If one address holds both active owner
	///      and `treasuryAdmin`, the active-owner floor applies.
	function withdrawTreasury(address to, uint256 amount) external override {
		bool isActiveOwner = msg.sender == _activeOwner();
		require(isActiveOwner || msg.sender == treasuryAdmin, "FR: not treasury admin");
		require(to != address(0), "FR: to=0");
		require(amount > 0, "FR: amount=0");
		IERC20(quoteToken).safeTransfer(to, amount);
		uint256 postBal = BudgetedTransfer.tokenBalance(quoteToken, address(this));
		uint256 pools = tradePool + liqPool;
		if (isActiveOwner) {
			require(postBal >= totalOwed(), "FR: owed to fund");
			if (postBal < pools) {
				uint256 released = pools - postBal;
				uint256 rem = released;
				uint256 tradeExcess = tradePool > tradeFundOwed ? tradePool - tradeFundOwed : 0;
				uint256 cutTrade = rem < tradeExcess ? rem : tradeExcess;
				if (cutTrade != 0) {
					tradePool -= cutTrade;
					rem -= cutTrade;
				}
				if (rem != 0) {
					liqPool -= rem;
				}
				emit DeferredTreasuryReleased(released);
			}
		} else {
			require(postBal >= pools, "FR: owed to fund");
		}
		emit TreasuryWithdrawn(to, amount);
	}

	/// @inheritdoc IFeeRouter
	/// @dev A positive fund share needs the fund to accept this router first (InsuranceFund.setFeeRouter).
	function setSplits(uint16 _tradeToFundBps, uint16 _liqToFundBps) external override onlyActiveOwner {
		require(_tradeToFundBps <= BPS_DENOMINATOR && _liqToFundBps <= BPS_DENOMINATOR, "FR: bps>1e4");
		_requireFundAcceptsRouter(insuranceFund, _tradeToFundBps, _liqToFundBps);
		if (_tradeToFundBps == 0) require(tradeFundOwed == 0, "FR: owed to fund");
		if (_liqToFundBps == 0) require(liqFundOwed == 0, "FR: owed to fund");
		tradeToFundBps = _tradeToFundBps;
		liqToFundBps = _liqToFundBps;
		emit SplitsSet(_tradeToFundBps, _liqToFundBps);
	}

	/// @notice Registered markets that route their fees through this router, read from the registry
	///         of this router's ClearingHouse.
	function liveMarketCount() public view returns (uint256) {
		if (clearinghouse.code.length == 0) return 0;
		address registry = IRouterClearingHouse(clearinghouse).marketRegistry();
		return IRouterDependencies(registry).routerMarketCount(address(this));
	}

	/// @dev With a positive fund share, `fund` must list this router as a fee router.
	function _requireFundAcceptsRouter(address fund, uint16 tradeBps, uint16 liqBps) internal view {
		if (tradeBps > 0 || liqBps > 0) {
			require(IInsuranceFund(fund).isRouter(address(this)), "FR: fund does not accept router");
		}
	}

	function transferOwnership(address newOwner) public override {
		_checkOwner();
		if (newOwner != address(0) && newOwner != owner()) {
			require(newOwner != treasuryAdmin, "FR: new owner is treasury admin");
		}
		super.transferOwnership(newOwner);
	}

	function _requireHandoverReady() internal view override {
		require(treasuryAdmin != owner(), "FR: owner is treasury admin");
	}

	/// @notice Disabled: renouncing would permanently remove split, insurance fund and treasury-admin authority.
	function renounceOwnership() public pure override {
		revert("FR: renounce disabled");
	}
}
