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
	uint256 public tradeFundOwed;           // deferred fund share from budget-exhausted routes
	uint256 public liqFundOwed;             // deferred fund share from budget-exhausted routes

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
	/// @dev Takes no balance delta: it splits `amount` capped at the router's whole token balance, so a
	/// fee whose transfer delivered less (or tokens already held) bound what is split. A zero amount (a push whose
	/// sender surcharge left no room to send anything, the fee staying booked in the ClearingHouse)
	/// routes nothing instead of reverting, so it cannot block the push of another ledger.
	function onTradeFee(uint256 amount) external override onlyCH {
		_route(amount, false);
	}

	/// @inheritdoc IFeeRouter
	/// @dev Takes no balance delta: it splits `amount` capped at the router's whole token balance (see
	/// onTradeFee). A zero amount routes nothing (see onTradeFee).
	function onLiquidationPenalty(uint256 amount) external override onlyCH {
		_route(amount, true);
	}

	/// @dev Splits `amount` (capped at the router's balance) using per-ledger numerator carry and sends
	///      the fund's share via BudgetedTransfer.sendWithinEx bounded by `min(actualBalance, actualAmount + owed)`,
	///      so prior accumulated treasury reserves are never drained by sender-side surcharges.
	///      Emits actual balance increase (`actualAmount - loss`) as `toTreasury`.
	function _route(uint256 amount, bool isLiq) internal {
		IERC20 token = IERC20(quoteToken);
		uint256 actualBalance = BudgetedTransfer.tokenBalance(quoteToken, address(this));
		uint256 actualAmount = actualBalance < amount ? actualBalance : amount;

		if (actualAmount == 0) {
			if (isLiq) emit LiquidationPenaltyRouted(amount, 0, 0);
			else emit TradeFeeRouted(amount, 0, 0);
			return;
		}

		uint256 bps = isLiq ? liqToFundBps : tradeToFundBps;
		uint256 toFund;
		uint256 loss;
		if (bps != 0) {
			uint256 rem = mulmod(actualAmount, bps, BPS_DENOMINATOR)
				+ uint256(isLiq ? _liqFundRemainder : _tradeFundRemainder);
			uint256 share = Calculations.mulDiv(actualAmount, bps, BPS_DENOMINATOR) + rem / BPS_DENOMINATOR;
			if (isLiq) _liqFundRemainder = uint16(rem % BPS_DENOMINATOR);
			else _tradeFundRemainder = uint16(rem % BPS_DENOMINATOR);

			uint256 owed = isLiq ? liqFundOwed : tradeFundOwed;
			uint256 target = share + owed;
			uint256 budget = actualBalance < actualAmount + owed ? actualBalance : actualAmount + owed;
			bool budgetExhausted;
			(toFund, loss, budgetExhausted) = BudgetedTransfer.sendWithinEx(token, insuranceFund, target, budget);
			if (toFund == 0 && budgetExhausted && share > 0) {
				owed += share;
			} else if (toFund != 0) {
				uint256 extraFund = toFund > share ? toFund - share : 0;
				uint256 extraLoss = loss > actualAmount ? loss - actualAmount : 0;
				uint256 drop = extraFund > extraLoss ? extraFund : extraLoss;
				owed = owed > drop ? owed - drop : 0;
			}
			if (isLiq) liqFundOwed = owed;
			else tradeFundOwed = owed;
		}
		uint256 toTreasury = actualAmount > loss ? actualAmount - loss : 0;

		if (isLiq) emit LiquidationPenaltyRouted(actualAmount, toFund, toTreasury);
		else emit TradeFeeRouted(actualAmount, toFund, toTreasury);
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
		insuranceFund = fund;
		tradeFundOwed = 0;
		liqFundOwed = 0;
		emit InsuranceFundSet(fund);
	}

	/// @inheritdoc IFeeRouter
	function setTreasuryAdmin(address _treasuryAdmin) external override onlyActiveOwner {
		require(_treasuryAdmin != address(0), "FR: treasury admin=0");
		treasuryAdmin = _treasuryAdmin;
		emit TreasuryAdminSet(_treasuryAdmin);
	}

	/// @inheritdoc IFeeRouter
	function withdrawTreasury(address to, uint256 amount) external override {
		require(msg.sender == treasuryAdmin || msg.sender == _activeOwner(), "FR: not treasury admin");
		require(to != address(0), "FR: to=0");
		require(amount > 0, "FR: amount=0");
		IERC20(quoteToken).safeTransfer(to, amount);
		require(
			BudgetedTransfer.tokenBalance(quoteToken, address(this)) >= tradeFundOwed + liqFundOwed,
			"FR: owed to fund"
		);
		emit TreasuryWithdrawn(to, amount);
	}

	/// @inheritdoc IFeeRouter
	/// @dev A positive fund share needs the fund to accept this router first (InsuranceFund.setFeeRouter).
	function setSplits(uint16 _tradeToFundBps, uint16 _liqToFundBps) external override onlyActiveOwner {
		require(_tradeToFundBps <= BPS_DENOMINATOR && _liqToFundBps <= BPS_DENOMINATOR, "FR: bps>1e4");
		_requireFundAcceptsRouter(insuranceFund, _tradeToFundBps, _liqToFundBps);
		tradeToFundBps = _tradeToFundBps;
		liqToFundBps = _liqToFundBps;
		if (_tradeToFundBps == 0) tradeFundOwed = 0;
		if (_liqToFundBps == 0) liqFundOwed = 0;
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

	function _requireHandoverReady() internal view override {
		require(treasuryAdmin != owner(), "FR: owner is treasury admin");
	}

	/// @notice Disabled: renouncing would permanently remove split, insurance fund and treasury-admin authority.
	function renounceOwnership() public pure override {
		revert("FR: renounce disabled");
	}
}
