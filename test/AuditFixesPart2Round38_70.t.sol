// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {BaseTest} from "./BaseTest.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @dev Prices only USDC.
contract Round38_70StrictOracle {
    function getPrice(string memory symbol) external pure returns (uint256) {
        if (keccak256(bytes(symbol)) == keccak256(bytes("USDC"))) return 1e18;
        revert("no feed");
    }
}

/// @notice Sub-unit shares left on zero-balance holders by a socialized loss can be cleared by anyone,
///         a deposit can no longer create one, and setOracle needs no price for a retired token.
contract Round38Finding70Test is BaseTest {
    bytes32 internal constant RET_MARKET = keccak256("RET-PERP");

    MockERC20 internal retTok;
    MockOracle internal retIndex;
    address internal traderA = makeAddr("traderA");
    address internal traderB = makeAddr("traderB");

    function _depositRet(address user, uint256 amount) internal {
        retTok.mint(user, amount);
        vm.startPrank(user);
        retTok.approve(address(vault), amount);
        clearingHouse.deposit(address(retTok), amount);
        vm.stopPrank();
    }

    function _cfg(bool enabled) internal view returns (ICollateralVault.CollateralConfig memory) {
        return ICollateralVault.CollateralConfig({
            token: address(retTok),
            baseUnit: 1e6,
            haircutBps: 0,
            liqIncentiveBps: 150,
            cap: type(uint256).max,
            accountCap: type(uint256).max,
            enabled: enabled,
            depositPaused: false,
            withdrawPaused: false,
            oracleSymbol: "RET"
        });
    }

    /// The auditor's setup: two 1-unit holders, a liquidation shortfall socialized to an index of about
    /// 0.53, the other position closed and every withdrawable balance withdrawn.
    function _socializeAndRetire() internal {
        vm.startPrank(admin);
        retTok = new MockERC20("Retired USD", "RET", 6);
        oracle.setSymbolPrice("RET", 1e18);
        vault.registerCollateral(_cfg(true));
        InsuranceFund retFund = new InsuranceFund(address(retTok), address(clearingHouse));
        FeeRouter retRouter = new FeeRouter(address(retTok), address(retFund), treasury, address(clearingHouse), 5000, 5000);
        retFund.setFeeRouter(address(retRouter), true);
        retIndex = new MockOracle(10e18, 18);
        retIndex.setMarketRegistry(address(marketRegistry));
        bytes memory init = abi.encodeCall(
            vAMM.initialize, (address(clearingHouse), address(retIndex), 10e18, 100e18, 1e24, 0, 100, 1e18)
        );
        vAMM retVamm = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        retVamm.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: RET_MARKET,
                vamm: address(retVamm),
                oracle: address(retIndex),
                baseAsset: address(weth),
                quoteToken: address(retTok),
                baseUnit: 1e18,
                feeBps: 0,
                feeRouter: address(retRouter),
                insuranceFund: address(retFund)
            })
        );
        clearingHouse.setRiskParams(RET_MARKET, 500, 250, 150, 10_000e18, 0, 0);
        vm.stopPrank();

        _depositRet(alice, 1);
        _depositRet(bob, 1);
        _depositRet(traderA, 18e6);
        vm.prank(traderA);
        clearingHouse.openPosition(RET_MARKET, true, 10e18, 0, vm.getBlockTimestamp());
        _depositRet(traderB, 50e6);
        vm.prank(traderB);
        clearingHouse.openPosition(RET_MARKET, false, 25e18, 0, vm.getBlockTimestamp());

        vm.prank(admin);
        retIndex.setPrice(7e18);
        vm.prank(liquidator);
        clearingHouse.liquidate(traderA, RET_MARKET, 10e18, 0);
        // no open or close on the market in the block of a liquidation on it
        vm.roll(vm.getBlockNumber() + 1);
        assertLt(vault.lossIndex(address(retTok)), vault.RAY(), "a loss was socialized");
        assertGt(vault.lossIndex(address(retTok)), vault.RAY() / 2);
    }

    function _closeWithdrawRetire() internal {
        vm.startPrank(traderB);
        clearingHouse.closePosition(RET_MARKET, 25e18, 0, vm.getBlockTimestamp());
        clearingHouse.withdraw(address(retTok), vault.balanceOf(traderB, address(retTok)));
        vm.stopPrank();
        vm.prank(admin);
        vault.setCollateralParams(address(retTok), _cfg(false));
    }

    /// The auditor's PoC: once the zero-balance holders' sub-unit shares are cleared (by anyone), the
    /// retired token has no liability and setOracle migrates to an oracle without its feed.
    function test_ClearedDustUnblocksSetOracle() public {
        _socializeAndRetire();
        _closeWithdrawRetire();
        assertEq(vault.balanceOf(alice, address(retTok)), 0);
        assertEq(vault.balanceOf(bob, address(retTok)), 0);
        assertEq(vault.totalShares(address(retTok)), 2, "two unreachable sub-unit shares");
        assertEq(vault.totalBalances(address(retTok)), 1, "phantom liability");

        Round38_70StrictOracle replacement = new Round38_70StrictOracle();
        vm.prank(admin);
        vm.expectRevert(bytes("CV: oracle cannot price"));
        vault.setOracle(address(replacement));

        address[] memory holders = new address[](4);
        (holders[0], holders[1], holders[2], holders[3]) = (alice, bob, traderA, traderB);
        vm.prank(makeAddr("anyone"));
        vault.clearDust(address(retTok), holders);
        assertEq(vault.totalShares(address(retTok)), 0, "dust cleared");
        assertEq(vault.totalBalances(address(retTok)), 0, "no liability left");

        vm.prank(admin);
        vault.setOracle(address(replacement));
        assertEq(vault.oracle(), address(replacement));
    }

    /// clearDust leaves every holder with a positive balance untouched.
    function test_ClearDustSkipsLiveBalances() public {
        _socializeAndRetire();
        uint256 bBal = vault.balanceOf(traderB, address(retTok));
        uint256 bShares = vault.sharesOf(traderB, address(retTok));
        assertGt(bBal, 0);
        address[] memory holders = new address[](1);
        holders[0] = traderB;
        vault.clearDust(address(retTok), holders);
        assertEq(vault.balanceOf(traderB, address(retTok)), bBal);
        assertEq(vault.sharesOf(traderB, address(retTok)), bShares);
    }

    /// A 1-unit deposit at an index between 0.5 and 1 would mint a share worth nothing: refused.
    function test_DepositRoundingToZeroIsRefused() public {
        _socializeAndRetire();
        address carol = makeAddr("carol");
        retTok.mint(carol, 1);
        vm.startPrank(carol);
        retTok.approve(address(vault), 1);
        vm.expectRevert(bytes("CV: deposit rounds to 0"));
        clearingHouse.deposit(address(retTok), 1);
        vm.stopPrank();
        // two units are worth one at this index: accepted
        _depositRet(carol, 2);
        assertEq(vault.balanceOf(carol, address(retTok)), 1);
    }
}

/// @dev A clearing house double reporting open interest on one token.
contract Round38_70OpenInterestCH {
    address public vault;
    mapping(address => bool) public oi;

    function setVault(address v) external {
        vault = v;
    }

    function setOpenInterest(address token, bool on) external {
        oi[token] = on;
    }

    function hasOpenInterest(address token) external view returns (bool) {
        return oi[token];
    }
}

/// @notice The defensive suggestion: a token with no liability but open interest on a market quoted
///         in it (its holders wiped out while positions stay open) still needs a price.
contract Round38Finding70OpenInterestTest is Test {
    function test_SetOracleRequiresPriceForTokenWithOpenInterest() public {
        CollateralVault vault = new CollateralVault();
        Round38_70OpenInterestCH ch = new Round38_70OpenInterestCH();
        ch.setVault(address(vault));
        vault.setClearinghouse(address(ch));
        MockERC20 tok = new MockERC20("Wiped", "RET", 6);
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(tok),
                baseUnit: 1e6,
                haircutBps: 0,
                liqIncentiveBps: 0,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "RET"
            })
        );
        assertEq(vault.totalBalances(address(tok)), 0);
        Round38_70StrictOracle strict = new Round38_70StrictOracle();

        ch.setOpenInterest(address(tok), true);
        vm.expectRevert(bytes("CV: oracle cannot price"));
        vault.setOracle(address(strict));

        ch.setOpenInterest(address(tok), false);
        vault.setOracle(address(strict));
        assertEq(vault.oracle(), address(strict));
    }
}
