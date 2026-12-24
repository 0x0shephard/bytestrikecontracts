// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {UpgradeClearingHouse} from "./UpgradeClearingHouse.s.sol";

/**
 * @title UpgradeClearingHouseRiskControls
 * @notice Kept under its old name for existing runbooks. Runs the one ClearingHouse upgrade
 *         procedure (UpgradeClearingHouse): it refuses to upgrade over holding fee state in the old
 *         units, upgrades every market's vAMM before the ClearingHouse, checkpoints each non-zero-rate
 *         market's holding fee clock afterwards (zero-rate markets skip the clock write), and
 *         reconciles/audits OI caps.
 * @dev Env: CLEARING_HOUSE_PROXY, MARKET_IDS (see UpgradeClearingHouse).
 */
contract UpgradeClearingHouseRiskControls is UpgradeClearingHouse {}
