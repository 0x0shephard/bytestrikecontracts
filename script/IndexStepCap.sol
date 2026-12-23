// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {CuOracle} from "../src/Oracle/CuOracle.sol";

/// @notice Brings an existing CuOracle's index step down to the smallest liquidation penalty a script
///         lists against it. A CuOracle deployed before the 1% default keeps its old step, so a script
///         listing markets on an already deployed oracle sets it here (README, risk parameters).
library IndexStepCap {
    function capTo(address cuOracle, uint256 minPenaltyBps) internal {
        if (CuOracle(cuOracle).maxPriceMoveBps() > minPenaltyBps) {
            CuOracle(cuOracle).updateMaxPriceMoveBps(minPenaltyBps);
        }
    }
}
