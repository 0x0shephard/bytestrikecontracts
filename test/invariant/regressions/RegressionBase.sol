// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Issue1Deploy} from "../Issue1Deploy.sol";
import {IClearingHouse} from "../../../src/Interfaces/IClearingHouse.sol";

/// @notice Shared helpers for the invariant-suite regressions: the same deployment as the campaign
///         (empty insurance funds), plus deterministic index moves and mark restoration.
abstract contract RegressionBase is Issue1Deploy {
    uint256 internal nonceCtr;

    function _funded() internal pure override returns (bool) {
        return false;
    }

    function _noGap() internal pure override returns (bool) {
        return false;
    }

    function setUp() public virtual {
        _deploy();
    }

    /// @dev Owner commit / reveal of a new index for market m.
    function _setIndex(uint256 m, uint256 next) internal {
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.roll(vm.getBlockNumber() + 1);
        bytes32 nonce = keccak256(abi.encode(m, next, ++nonceCtr));
        vm.prank(sys.admin);
        sys.cu.commitPrice(sys.assets[m], keccak256(abi.encodePacked(next, nonce)), block.timestamp);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(sys.admin);
        sys.cu.updatePrices(sys.assets[m], next, nonce);
    }

    /// @dev The arbitrageur trades market m's mark to its index (as the invariant handler does).
    function _restore(uint256 m) internal {
        (uint256 x, uint256 y) = sys.vamms[m].getReserves();
        uint256 index = sys.adapters[m].getPrice();
        uint256 xT = _sqrt(x * y / index * 1e18);
        uint256 diff = xT > x ? xT - x : x - xT;
        if (diff == 0) return;
        vm.prank(sys.arb);
        sys.ch.openPosition(sys.ids[m], xT < x, uint128(diff), 0, block.timestamp);
        // keeps its position margined at 25% of notional, so an index gap does not make it liquidatable
        IClearingHouse.PositionView memory p = sys.ch.getPosition(sys.arb, sys.ids[m]);
        uint256 notional = _size(sys.arb, m) * index / 4e18;
        if (p.size != 0 && p.margin < notional) {
            vm.prank(sys.arb);
            try sys.ch.addMargin(sys.ids[m], notional - p.margin) {} catch {}
        }
    }

    function _size(address a, uint256 m) internal view returns (uint256) {
        IClearingHouse.PositionView memory p = sys.ch.getPosition(a, sys.ids[m]);
        return uint256(p.size > 0 ? p.size : -p.size);
    }

    function _sqrt(uint256 x) internal pure returns (uint256 z) {
        if (x == 0) return 0;
        z = x;
        uint256 y = (x + 1) / 2;
        while (y < z) {
            z = y;
            y = (x / y + y) / 2;
        }
    }
}
