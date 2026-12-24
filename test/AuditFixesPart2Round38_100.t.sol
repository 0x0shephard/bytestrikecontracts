// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {Oracle, ChainlinkOracle_ZeroPrice, Oracle_InvalidBaseUnit} from "../src/Oracle/Oracle.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {MultiAssetOracle} from "../src/Oracle/MultiAssetOracle.sol";
import {UpdatableETHOracle} from "../src/Oracle/UpdatableETHOracle.sol";

/// @dev Chainlink-style feed with 24 decimals and a settable answer.
contract Feed24 {
    int256 public answer = 1;

    function setAnswer(int256 a) external {
        answer = a;
    }

    function decimals() external pure returns (uint8) {
        return 24;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, block.timestamp, block.timestamp, 1);
    }
}

/// @notice Audit finding 100, round 38: extreme supplies and feeds no longer overflow or truncate.
contract Round38Finding100Test is BaseTest {
    /// A fee whose amount times the split exceeds 256 bits is split, not reverted.
    function test_FeeRouterSplitsHugeFee() public {
        MockERC20 big = new MockERC20("Big", "BIG", 18);
        InsuranceFund fund = new InsuranceFund(address(big), address(clearingHouse));
        FeeRouter router = new FeeRouter(address(big), address(fund), treasury, address(clearingHouse), 5_000, 5_000);
        fund.setFeeRouter(address(router), true);
        uint256 amount = type(uint256).max / 5_000 + 1;
        big.mint(address(router), amount);
        vm.prank(address(clearingHouse));
        router.onTradeFee(amount);
        assertEq(big.balanceOf(address(fund)), amount / 2);
        assertEq(router.tradeFundRemainder(), (amount % 2) * 5_000);
    }

    /// The index oracles refuse a price above MAX_PRICE, which keeps PnL products inside 256 bits.
    function test_IndexOraclesCapThePrice() public {
        vm.expectRevert(UpdatableETHOracle.InvalidPrice.selector);
        new UpdatableETHOracle(1e36 + 1);
        new UpdatableETHOracle(1e36);

        MultiAssetOracle multi = new MultiAssetOracle();
        vm.expectRevert(MultiAssetOracle.InvalidPrice.selector);
        multi.registerAsset(keccak256("H100"), 1e36 + 1);

        CuOracle cu = new CuOracle(address(this), 60);
        assertEq(cu.MAX_PRICE(), 1e36);
    }

    /// A positive answer of a feed with more than 18 decimals that is below one 1e18 unit reverts
    /// instead of reading as a zero price; the underlying price uses mulDiv and a bounded base unit.
    function test_OracleNormalizationNeverReturnsZero() public {
        Oracle o = new Oracle();
        Feed24 feed = new Feed24();
        o.setPriceFeed("X", address(feed));
        o.setPriceStalePeriodForToken("X", 1 hours);
        vm.expectRevert(ChainlinkOracle_ZeroPrice.selector);
        o.getPrice("X");

        vm.expectRevert(Oracle_InvalidBaseUnit.selector);
        o.setBaseUnit("X", 0);
        vm.expectRevert(Oracle_InvalidBaseUnit.selector);
        o.setBaseUnit("X", 1e36 + 1);
        o.setBaseUnit("X", 1e36);
        feed.setAnswer(1e24);
        assertEq(o.getPrice("X"), 1e18);
        feed.setAnswer(1e6);
        assertEq(o.getPrice("X"), 1);
        vm.expectRevert(ChainlinkOracle_ZeroPrice.selector);
        o.getUnderlyingPrice("X");
    }
}
