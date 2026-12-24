// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IInsuranceFund} from "./Interfaces/IInsuranceFund.sol";
import {IFeeRouter} from "./Interfaces/IFeeRouter.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {BudgetedTransfer, IBudgetedSender} from "./Libraries/BudgetedTransfer.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {HandoverOwnable} from "./Libraries/HandoverOwnable.sol";
import {Calculations} from "./Libraries/Calculations.sol";

/// @dev The ClearingHouse's registry getter.
interface IRouterClearingHouse {
	function marketRegistry() external view returns (address);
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

	/// @notice The fund's share of past trade fees still below one token unit, in token units times
	///         BPS_DENOMINATOR: each push adds it to `amount * tradeToFundBps` before dividing, and keeps
	///         the new remainder, so splitting fees into small pushes cannot round the fund's share away.
	uint256 public tradeFundRemainder;
	/// @notice The same carried remainder for liquidation penalties (liqToFundBps).
	uint256 public liqFundRemainder;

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
		require(IInsuranceFund(_insuranceFund).quoteToken() == _quoteToken, "FR: fund token mismatch");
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
	/// The fund's share carries its sub-unit remainder from push to push (tradeFundRemainder).
	function onTradeFee(uint256 amount) external override onlyCH {
		(uint256 actualAmount, uint256 toFund, uint256 toTreasury) = _route(amount, false);
		emit TradeFeeRouted(actualAmount, toFund, toTreasury);
	}

	/// @inheritdoc IFeeRouter
	/// @dev Takes no balance delta: it splits `amount` capped at the router's whole token balance (see
	/// onTradeFee). A zero amount routes nothing (see onTradeFee). The fund's share carries its
	/// sub-unit remainder from push to push (liqFundRemainder).
	function onLiquidationPenalty(uint256 amount) external override onlyCH {
		(uint256 actualAmount, uint256 toFund, uint256 toTreasury) = _route(amount, true);
		emit LiquidationPenaltyRouted(actualAmount, toFund, toTreasury);
	}

	/// @dev Splits a fee of `amount` (capped at the router's balance; reported as `amount` when that
	///      is zero) between the fund and the treasury. The fund's share is
	///      (fee * split + carried remainder) / BPS_DENOMINATOR, rounded down, and the new remainder is
	///      carried to the next push of the same ledger: integer division on each push would otherwise
	///      give the fund nothing for every fee with fee * split below BPS_DENOMINATOR, so fees pushed
	///      in small pieces (split fills, holding fees swept as they accrue) would all go to the
	///      treasury. The carried remainder is below one unit, so the share never exceeds the fee.
	function _route(uint256 amount, bool liq) internal returns (uint256 actualAmount, uint256 toFund, uint256 toTreasury) {
		// Use actual balance for fee-on-transfer support
		uint256 actualBalance = IERC20(quoteToken).balanceOf(address(this));
		actualAmount = actualBalance < amount ? actualBalance : amount;
		if (actualAmount == 0) return (amount, 0, 0);

		// (actualAmount * bps + remainder) / BPS_DENOMINATOR, without forming the product, which can
		// overflow for a token with a very large supply: the whole part by mulDiv, the sub-unit parts
		// (each below BPS_DENOMINATOR) added up separately.
		uint256 bps = liq ? liqToFundBps : tradeToFundBps;
		uint256 rem = mulmod(actualAmount, bps, BPS_DENOMINATOR) + (liq ? liqFundRemainder : tradeFundRemainder);
		if (liq) liqFundRemainder = rem % BPS_DENOMINATOR;
		else tradeFundRemainder = rem % BPS_DENOMINATOR;
		uint256 loss;
		(toFund, loss) =
			_payFund(Calculations.mulDiv(actualAmount, bps, BPS_DENOMINATOR) + rem / BPS_DENOMINATOR, actualAmount);
		toTreasury = actualAmount - loss;
	}

	/// @dev Lets the insurance fund pull its share of a fee (pull pattern) and returns what it pulled
	///      and what the router lost doing so. The pull's budget is the fee being routed (`budget`,
	///      what this push delivered), never the router's balance: the treasury's earlier fees sit in
	///      the same balance until withdrawTreasury, and a pull and its surcharge may only spend the
	///      fee in hand, so no push can draw on them. A quote token that takes a surcharge from the
	///      sender on top of the amount costs the router more than the fund pulls. The treasury's
	///      share of this fee normally absorbs it; when the fund's share leaves too little for that
	///      (a split close to 100%), the share is cut so that the pull and its surcharge fit the fee
	///      (BudgetedTransfer.sendWithin), every move, probes included, being the fund's real pull
	///      (budgetedSend), so the fund's own checks run each time. The treasury's part is the fee less
	///      what the router lost.
	///      What does not fit stays with the treasury only on proof that the whole share does not fit
	///      the fee (see BudgetedTransfer); any other failure (a paused or blocked token, a
	///      per-transfer limit on a share the router could send, a fund refusing this router) reverts.
	///      A share (or part) that the token delivers to the fund as nothing, e.g. dust under a fee
	///      taken from the recipient, is refused by the fund ("IF: no tokens received"); that pull is
	///      undone and the part stays with the treasury instead of reverting the fee's routing.
	///      A share whose failure carries no proof reverts the routing even when it is dust: e.g. a flat
	///      surcharge `s` reported with the token's own message and a fee of at most `s` (the fund
	///      refuses zero pulls, so no move shows the surcharge). Such a fee stays booked in the
	///      ClearingHouse, and ClearingHouse.sweepFees pushes each ledger on its own, so it cannot hold
	///      back the sweep of the router's other ledger.
	function _payFund(uint256 share, uint256 budget) internal returns (uint256 pulled, uint256 loss) {
		if (share == 0) return (0, 0);
		(pulled, loss) = BudgetedTransfer.sendWithin(IERC20(quoteToken), insuranceFund, share, budget);
	}

	/// @inheritdoc IBudgetedSender
	/// @dev Self-call of _payFund (BudgetedTransfer.sendWithin): approves the fund without limit, lets it
	///      pull `amount` (InsuranceFund.onFeeReceived) and settles the router's loss, reverting (undoing the
	///      pull) over `maxLoss` or for a probe. The fund's refusal of a pull that delivered nothing is
	///      reported as BudgetedTransfer.NothingDelivered; any other failure is bubbled.
	///      The approval is unlimited because a token may also spend its sender surcharge out of the
	///      allowance: an approval of exactly `amount` would then fail every pull with
	///      ERC20InsufficientAllowance, which is no shortage, so the transfer would revert instead of
	///      being sized. What the router may lose is bounded by `maxLoss` (settle), not by the
	///      allowance. The allowance is set back to zero right after the pull; a pull that fails
	///      reverts this call, which undoes the approval with it, so no allowance outlives the call.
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
	/// @dev The fund must hold this router's quote token. While a share of fees goes to the fund, the
	///      new fund must already accept this router (InsuranceFund.setFeeRouter), or every push would
	///      be refused and the fees left pending.
	/// @dev Refused while a registered market routes through this router (the count kept by the
	///      registry of this router's ClearingHouse): retargeting would send the market's fees to a
	///      fund other than the one its losses are drawn from. To rotate a live destination, deploy a
	///      new router for the new fund and switch the market's pair with MarketRegistry.setMarketParams.
	function setInsuranceFund(address fund) external override onlyActiveOwner {
		require(fund != address(0), "FR: fund=0");
		require(IInsuranceFund(fund).quoteToken() == quoteToken, "FR: fund token mismatch");
		require(liveMarketCount() == 0, "FR: router in use");
		_requireFundAcceptsRouter(fund, tradeToFundBps, liqToFundBps);
		insuranceFund = fund;
		emit InsuranceFundSet(fund);
	}

	/// @dev An ownership transfer cannot start while the owner is the treasury admin: the treasury admin
	///      is not an owner lever, so the outgoing owner would keep withdrawing through it during the
	///      handover and after it retires. Name a separate treasury admin first.
	function _requirePublishingSurvivesHandover() internal view override {
		require(treasuryAdmin != owner(), "FR: owner is treasury admin");
	}

	/// @inheritdoc IFeeRouter
	function setTreasuryAdmin(address _treasuryAdmin) external override onlyActiveOwner {
		require(_treasuryAdmin != address(0), "FR: treasury admin=0");
		treasuryAdmin = _treasuryAdmin;
		emit TreasuryAdminSet(_treasuryAdmin);
	}

	/// @inheritdoc IFeeRouter
	/// @dev The owner, also when it is the treasury admin, withdraws only while its levers are live, so
	///      an outgoing owner cannot drain the treasury while a transfer is pending or cooling down.
	function withdrawTreasury(address to, uint256 amount) external override {
		if (msg.sender == owner()) require(!_handoverFrozen(), "FR: not treasury admin");
		else require(msg.sender == treasuryAdmin, "FR: not treasury admin");
		require(to != address(0), "FR: to=0");
		require(amount > 0, "FR: amount=0");
		IERC20(quoteToken).safeTransfer(to, amount);
		emit TreasuryWithdrawn(to, amount);
	}

	/// @inheritdoc IFeeRouter
	/// @dev A positive fund share needs the fund to accept this router first (InsuranceFund.setFeeRouter).
	function setSplits(uint16 _tradeToFundBps, uint16 _liqToFundBps) external override onlyActiveOwner {
		require(_tradeToFundBps <= BPS_DENOMINATOR && _liqToFundBps <= BPS_DENOMINATOR, "FR: bps>1e4");
		_requireFundAcceptsRouter(insuranceFund, _tradeToFundBps, _liqToFundBps);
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

	/// @notice Disabled: renouncing would permanently remove split, insurance fund and treasury-admin authority.
	function renounceOwnership() public pure override {
		revert("FR: renounce disabled");
	}
}
