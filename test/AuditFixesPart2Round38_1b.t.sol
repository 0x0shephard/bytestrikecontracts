// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Round38Finding1OwedTest} from "./AuditFixesPart2Round38_1.t.sol";
import {BaseTest} from "./BaseTest.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";

/// @notice Point 6 follow-up: owed penalty share units are voided only by a wipe-out. An epoch the
///         vault starts without one (a socialization that takes the index below MIN_INDEX, whose
///         balances carry over) leaves them owed, and the settled-margin view reads them as the
///         settlement leaves them.
contract Round38Finding1bEpochTest is Round38Finding1OwedTest {
    function _total() internal view returns (uint256) {
        return vault.totalBalances(address(usdc));
    }

    /// @dev Leaves the index just above MIN_INDEX (1e18) without a wipe-out, then books an owed share
    ///      for Alice on fresh deposits.
    function _owedNearMinIndex() internal returns (uint256 owed) {
        uint256 t = _total();
        vm.prank(address(ch));
        vault.socializeLoss(address(usdc), t - 1010);
        assertFalse(vault.wipedOut(address(usdc)));
        assertEq(vault.lossEpoch(address(usdc)), 0);
        _deposit(bob, 1_000_000e6);
        owed = _setupPositionsAndOwedPenalty();
    }

    function test_EpochWithoutWipeOutKeepsOwedShare() public {
        uint256 owed = _owedNearMinIndex();
        uint256 epoch0 = vault.lossEpoch(address(usdc));
        // A 2% cut crosses MIN_INDEX: a new epoch, every balance carried over.
        uint256 cut = _total() / 50;
        vm.prank(address(ch));
        vault.socializeLoss(address(usdc), cut);
        assertFalse(vault.wipedOut(address(usdc)));
        assertEq(vault.lossEpoch(address(usdc)), epoch0 + 1);

        bool viewBefore = ch.isLiquidatable(alice, MARKET_A);
        ch.settleFunding(MARKET_A, alice);
        assertEq(ch.liquidationPenaltyOwedUnits(alice, MARKET_B), owed, "owed share voided");
        assertEq(ch.isLiquidatable(alice, MARKET_A), viewBefore, "view and settlement disagree");

        // A later wipe-out still voids it.
        vm.prank(address(ch));
        vault.socializeLoss(address(usdc), type(uint256).max);
        assertTrue(vault.wipedOut(address(usdc)));
        ch.settleFunding(MARKET_A, alice);
        assertEq(ch.liquidationPenaltyOwedUnits(alice, MARKET_B), 0, "stale owed units kept");
    }

    /// @dev Across several epochs, one of them a wipe-out, the units are void.
    function test_WipeOutBehindLaterEpochVoidsOwedShare() public {
        _owedNearMinIndex();
        vm.prank(address(ch));
        vault.socializeLoss(address(usdc), type(uint256).max);
        assertTrue(vault.wipedOut(address(usdc)));
        ch.settleFunding(MARKET_A, alice);
        assertEq(ch.liquidationPenaltyOwedUnits(alice, MARKET_B), 0, "stale owed units kept");
    }
}

/// @notice Point 15 follow-up: wipeOutQuote needs the book's balances worth less than 1 USD as well
///         as less than one whole token, so a solvent book of a token worth more is never wiped out.
contract Round38Finding1bWipeOutTest is BaseTest {
    function test_WipeOutQuoteRefusesBookWorthADollar() public {
        fundAndDeposit(alice, 1_000e18);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 1e18, 0, block.timestamp);
        uint256 cut = vault.totalBalances(address(usdc)) - 0.5e18;
        vm.prank(address(clearingHouse));
        vault.socializeLoss(address(usdc), cut);
        assertFalse(vault.wipedOut(address(usdc)));
        assertLt(vault.totalBalances(address(usdc)), 1e18);

        // Half a token of a token worth 1,000 USD: a solvent book, not dust.
        oracle.setSymbolPrice("USDC", 1_000e18);
        vm.prank(admin);
        vm.expectRevert(ClearingHouse.NotInsolventDust.selector);
        clearingHouse.wipeOutQuote(address(usdc));

        // At 1 USD a token the same half token is dust.
        oracle.setSymbolPrice("USDC", 1e18);
        vm.prank(admin);
        clearingHouse.wipeOutQuote(address(usdc));
        assertTrue(vault.wipedOut(address(usdc)));
    }
}

/// @dev Calls onTokenReceived() on a contract recipient after every transfer.
contract Round38Finding1bHookToken is MockERC20 {
    constructor() MockERC20("Hook USD", "USDC", 6) {}

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (from != address(0) && to.code.length != 0) {
            (bool ok,) = to.call(abi.encodeWithSignature("onTokenReceived()"));
            ok;
        }
    }
}

/// @dev Records its vault balance when the withdrawn tokens arrive.
contract Round38Finding1bHookReceiver {
    ClearingHouse internal immutable ch;
    CollateralVault internal immutable vault;
    address internal immutable token;
    uint256 public seen;
    bool public hit;

    constructor(ClearingHouse ch_, CollateralVault vault_, address token_) {
        ch = ch_;
        vault = vault_;
        token = token_;
    }

    function onTokenReceived() external {
        if (msg.sender != token) return;
        seen = vault.balanceOf(address(this), token);
        hit = true;
    }

    function deposit(uint256 amount) external {
        IERC20(token).approve(address(vault), amount);
        ch.deposit(token, amount);
    }

    function withdraw(uint256 amount) external {
        ch.withdraw(token, amount);
    }
}

/// @notice Point 16 follow-up: withdrawFor debits the amount before the transfer, so a recipient
///         callback never sees the withdrawn amount still credited.
contract Round38Finding1bWithdrawOrderTest is BaseTest {
    function setUp() public override {
        admin = makeAddr("admin");
        vm.startPrank(admin);
        usdc = MockERC20(address(new Round38Finding1bHookToken()));
        oracle = new MockOracle(INITIAL_ETH_PRICE, 18);
        oracle.setSymbolPrice("USDC", 1e18);
        vault = new CollateralVault();
        vault.setOracle(address(oracle));
        marketRegistry = new MarketRegistry();
        ClearingHouseLogic logic = new ClearingHouseLogic();
        clearingHouse = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(new ClearingHouse(address(logic), address(new ClearingHouseFunding()))),
                    abi.encodeCall(ClearingHouse.initialize, (address(vault), address(marketRegistry), admin))
                )
            )
        );
        vault.setClearinghouse(address(clearingHouse));
        vault.registerCollateral(
            ICollateralVault.CollateralConfig(
                address(usdc), 1e6, 0, 250, type(uint256).max, type(uint256).max, true, false, false, "USDC"
            )
        );
        vm.stopPrank();
    }

    function test_WithdrawDebitsBeforeTheTransfer() public {
        Round38Finding1bHookReceiver r = new Round38Finding1bHookReceiver(clearingHouse, vault, address(usdc));
        usdc.mint(address(r), 100e6);
        r.deposit(100e6);
        r.withdraw(40e6);
        assertTrue(r.hit(), "no callback");
        assertEq(r.seen(), 60e6, "callback saw the withdrawn amount still credited");
        assertEq(vault.balanceOf(address(r), address(usdc)), 60e6);
        assertEq(usdc.balanceOf(address(r)), 40e6);
    }
}
