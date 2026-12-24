// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {MockERC20} from "../../script/MockERC20.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {CollateralVault} from "../../src/CollateralVault.sol";
import {MarketRegistry} from "../../src/MarketRegistry.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {vAMM} from "../../src/vAMM.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {CuOracle} from "../../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../../src/Oracle/CuOracleAdapter.sol";

/// @notice Everything the invariant handler needs to drive the deployed system.
struct Sys {
    ClearingHouse ch;
    CollateralVault vault;
    MarketRegistry reg;
    MockOracle qOracle; // vault (quote-token) oracle
    CuOracle cu; // index oracle (commit / reveal)
    address admin; // owner of everything, CuOracle owner (gap reveals)
    address publisher; // CuOracle publisher (bounded steps)
    address keeper; // whitelisted liquidator
    address arb; // restores the mark
    address depositor; // idle depositor, never trades
    address treasury;
    MockERC20[2] tok; // tok[0]: 6-decimal USDC, tok[1]: 18-decimal second quote token
    bytes32[3] ids; // m0, m1 on tok[0]; m2 on tok[1]
    vAMM[3] vamms;
    CuOracleAdapter[3] adapters;
    bytes32[3] assets;
    uint8[3] mTok; // quote token index of each market
    InsuranceFund[2] funds; // per quote token (m0 and m1 share funds[0])
    FeeRouter[2] routers;
    address[6] traders; // traders[4], traders[5] are the colluding pair
    bool funded; // insurance funded mode (false: empty fund, no fee split, no surplus sweep)
    bool noGap; // NOGAP mode: bounded index steps, keeper pass after every action
    bool capped; // H-1 / M-1 capped-OI mode: exact sqrt SafeOiCaps configured; index uses NOGAP bounds ([50%, 200%] trend reversal, [30%, 300%] hard limits)
}
