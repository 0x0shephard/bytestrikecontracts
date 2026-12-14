// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IInsuranceFund} from "./Interfaces/IInsuranceFund.sol";
import {IFeeRouter} from "./Interfaces/IFeeRouter.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {BudgetedTransfer} from "./Libraries/BudgetedTransfer.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {HandoverOwnable} from "./Libraries/HandoverOwnable.sol";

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
contract FeeRouter is IFeeRouter, HandoverOwnable {
	/// @dev Result of probeZeroTransfer, carried by its revert.
	error ZeroTransferProbe(bool ok);

	using SafeERC20 for IERC20;

	uint256 public constant BPS_DENOMINATOR = 10_000;

	address public immutable quoteToken;    // ERC20 this router handles
	address public clearinghouse;           // single CH allowed to call hooks
	address public insuranceFund;           // destination for fund share
	address public treasuryAdmin;           // address authorized to withdraw treasury share

	// Basis points splits. Remainder (if any) goes to treasury.
	uint16 public tradeToFundBps;           // out of 10000
	uint16 public liqToFundBps;             // out of 10000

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

		// Use actual balance for fee-on-transfer support
		uint256 actualBalance = IERC20(quoteToken).balanceOf(address(this));
		uint256 actualAmount = actualBalance < amount ? actualBalance : amount;

		if (actualAmount == 0) {
			emit TradeFeeRouted(amount, 0, 0);
			return;
		}

		uint256 toFund = _payFund((actualAmount * tradeToFundBps) / BPS_DENOMINATOR);
		uint256 toTreasury = actualAmount - toFund;

		emit TradeFeeRouted(actualAmount, toFund, toTreasury);
	}

	/// @inheritdoc IFeeRouter
	/// @dev Takes no balance delta: it splits `amount` capped at the router's whole token balance (see
	/// onTradeFee). A zero amount routes nothing
	/// (see onTradeFee).
	function onLiquidationPenalty(uint256 amount) external override onlyCH {

		// Use actual balance for fee-on-transfer support
		uint256 actualBalance = IERC20(quoteToken).balanceOf(address(this));
		uint256 actualAmount = actualBalance < amount ? actualBalance : amount;

		if (actualAmount == 0) {
			emit LiquidationPenaltyRouted(amount, 0, 0);
			return;
		}

		uint256 toFund = _payFund((actualAmount * liqToFundBps) / BPS_DENOMINATOR);
		uint256 toTreasury = actualAmount - toFund;

		emit LiquidationPenaltyRouted(actualAmount, toFund, toTreasury);
	}

	/// @dev Lets the insurance fund pull its share of a fee (pull pattern) and returns what it pulled.
	///      A quote token that takes a surcharge from the sender on top of the amount costs the router
	///      more than the fund pulls. The treasury's share normally absorbs it; when the fund's share
	///      leaves too little for that (a split close to 100%), the pull of the whole share fails. It
	///      is then pulled half first (rounded down: with a surcharge no larger than the part, the part
	///      and its surcharge never exceed the share the router holds), which shows the surcharge, and
	///      then what still fits, so the fee is routed instead of staying booked in the ClearingHouse.
	///      A share of one unit has no smaller part: when its whole pull fails for want of tokens it
	///      stays with the treasury, and any other failure of it reverts. For a larger share, any other
	///      failure of the fund repeats on the first half and reverts as before; a second part that does
	///      not fit is left with the treasury.
	///      A share (or its first half) that the token delivers to the fund as nothing, e.g. dust
	///      under a fee taken from the recipient, is refused by the fund ("IF: no tokens received");
	///      that pull is undone and the share stays with the treasury instead of reverting the fee's
	///      routing, so a dust fee cannot block the sweep of the router's other ledger.
	function _payFund(uint256 share) internal returns (uint256 pulled) {
		if (share == 0) return 0;
		IERC20 token = IERC20(quoteToken);
		IInsuranceFund fund = IInsuranceFund(insuranceFund);
		token.forceApprove(address(fund), share);
		try fund.onFeeReceived(share) {
			return share;
		} catch (bytes memory err) {
			if (_nothingReceived(err)) {
				token.forceApprove(address(fund), 0);
				return 0;
			}
			// A one-unit share has no half to retry with, so its failure is classified here: it stays
			// with the treasury only when it failed for want of tokens: the router holds less than two
			// units, and the token reverted with an insufficient-balance error
			// (BudgetedTransfer.isShortageRevert) or a transfer of nothing to the fund goes through. A
			// paused or blocked token or a refusing fund shows neither and reverts, as it does for a
			// larger share.
			if (
				share == 1
					&& !(
						token.balanceOf(address(this)) < 2
							&& (BudgetedTransfer.isShortageRevert(err) || _zeroTransferSucceeds(address(fund)))
					)
			) {
				assembly ("memory-safe") {
					revert(add(err, 32), mload(err))
				}
			}
		}
		pulled = share / 2;
		if (pulled != 0) {
			uint256 budget = token.balanceOf(address(this));
			try fund.onFeeReceived(pulled) {}
			catch (bytes memory err) {
				if (!_nothingReceived(err)) {
					assembly ("memory-safe") {
						revert(add(err, 32), mload(err))
					}
				}
				token.forceApprove(address(fund), 0);
				return 0;
			}
			uint256 loss = budget - token.balanceOf(address(this));
			uint256 room = budget - loss;
			uint256 surcharge = loss > pulled ? loss - pulled : 0;
			room = room > surcharge ? room - surcharge : 0;
			uint256 second = share - pulled;
			if (second > room) second = room;
			if (second > 0) {
				try fund.onFeeReceived(second) {
					pulled += second;
				} catch {}
			}
		}
		token.forceApprove(address(fund), 0);
	}

	/// @dev Self-call of _zeroTransferSucceeds: transfers nothing from the router to `to` and always
	///      reverts, reporting whether the transfer went through, so it leaves nothing behind.
	function probeZeroTransfer(address to) external {
		require(msg.sender == address(this), "FR: self only");
		(bool success, bytes memory ret) = quoteToken.call(abi.encodeCall(IERC20.transfer, (to, 0)));
		bool ok = success && (ret.length == 0 ? quoteToken.code.length != 0 : (ret.length >= 32 && abi.decode(ret, (bool))));
		revert ZeroTransferProbe(ok);
	}

	/// @dev Whether a transfer of nothing from the router to `to` would go through (undone afterwards).
	function _zeroTransferSucceeds(address to) internal returns (bool ok) {
		try this.probeZeroTransfer(to) {}
		catch (bytes memory r) {
			if (r.length == 36 && bytes4(r) == ZeroTransferProbe.selector) {
				assembly ("memory-safe") {
					ok := mload(add(r, 36))
				}
			}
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
		_requireFundAcceptsRouter(fund, tradeToFundBps, liqToFundBps);
		insuranceFund = fund;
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
