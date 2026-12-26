// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {BaseTest} from "./BaseTest.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Audit finding 93: a vAMM proxy initialized with a nonzero swap fee before the fee was fixed
///         at 0 prices its swaps as a fee-free vAMM does, so the size bounds that assume no fee hold.
contract FinalPortsLegacyFeeTest is BaseTest {
    uint256 internal constant FEE_SLOT = 5;

    /// @dev Writes `fee` into the stored feeBps, as a proxy initialized before the rule would hold it.
    function _setLegacyFee(uint16 fee) internal {
        bytes32 word = vm.load(address(vamm), bytes32(FEE_SLOT));
        word = (word & ~bytes32(uint256(0xffff))) | bytes32(uint256(fee));
        vm.store(address(vamm), bytes32(FEE_SLOT), word);
        assertEq(vamm.feeBps(), fee, "feeBps slot");
    }

    function _swap(bool buy, uint128 size) internal returns (int256 baseDelta, int256 quoteDelta) {
        vm.prank(address(clearingHouse));
        (baseDelta, quoteDelta,) = buy ? vamm.buyBase(size, 0) : vamm.sellBase(size, 0);
    }

    function _check(bool buy, uint128 size) internal {
        uint256 snap = vm.snapshotState();
        (int256 refBase, int256 refQuote) = _swap(buy, size);
        vm.revertToState(snap);
        _setLegacyFee(30);
        (int256 base_, int256 quote_) = _swap(buy, size);
        assertEq(base_, refBase, "base");
        assertEq(quote_, refQuote, "quote");
        assertEq(vamm.feeGrowthGlobalX128(), 0, "no swap fee accrues");
    }

    function test_LegacyFeeBuyPricesAsFeeFree() public {
        _check(true, 5e18);
    }

    function test_LegacyFeeSellPricesAsFeeFree() public {
        _check(false, 5e18);
    }

    function test_LegacyFeeDustPricesAsFeeFree() public {
        _check(true, 3);
        _check(false, 3);
    }
}
