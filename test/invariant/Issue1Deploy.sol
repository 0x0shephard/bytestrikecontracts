// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {CollateralVault} from "../../src/CollateralVault.sol";
import {MarketRegistry} from "../../src/MarketRegistry.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {ClearingHouseFunding} from "../../src/ClearingHouseFunding.sol";
import {ClearingHouseLogic} from "../../src/ClearingHouseLogic.sol";
import {vAMM} from "../../src/vAMM.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {CuOracle} from "../../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../../src/Oracle/CuOracleAdapter.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Sys} from "./InvariantTypes.sol";

/// @notice Deploys the production contracts (ClearingHouse proxy + logic + views, vault, registry, three
///         vAMMs, CuOracle index feeds with a publisher and an owner, insurance funds and fee routers)
///         with two markets on a 6-decimal USDC (m0 ETH, m1 BTC) and one on an 18-decimal second quote
///         token (m2 SOL). Risk: IMR 10%, MMR 5%, penalty 2% (fill bound and band 3%), fee 10 bps, 1%
///         USDC haircut, 10%/yr holding fee on m0. Used by the invariant suite and its regressions.
abstract contract Issue1Deploy is Test {
    Sys internal sys;

    function _funded() internal pure virtual returns (bool);
    function _noGap() internal pure virtual returns (bool);

    // =====================================================================================
    //                                      DEPLOYMENT
    // =====================================================================================

    function _deploy() internal {
        vm.warp(1_750_000_000);
        address admin = makeAddr("admin");
        sys.admin = admin;
        sys.publisher = makeAddr("publisher");
        sys.keeper = makeAddr("keeper");
        sys.arb = makeAddr("arb");
        sys.depositor = makeAddr("depositor");
        sys.treasury = makeAddr("treasury");
        for (uint256 i = 0; i < 6; i++) sys.traders[i] = makeAddr(string.concat("trader", vm.toString(i)));
        sys.funded = _funded();
        sys.noGap = _noGap();

        vm.startPrank(admin);
        sys.tok[0] = new MockERC20("USD Coin", "USDC", 6);
        sys.tok[1] = new MockERC20("Quote Two", "QT2", 18);
        MockERC20 baseToken = new MockERC20("Base", "BASE", 18);
        sys.qOracle = new MockOracle(1e18, 18);
        sys.qOracle.setSymbolPrice("USDC", 1e18);
        sys.qOracle.setSymbolPrice("QT2", 1e18);

        // index feeds: CuOracle commit / reveal, owner (gaps) and a publisher (bounded steps)
        sys.cu = new CuOracle(admin, 1);
        sys.cu.grantRole(sys.publisher);
        uint256[3] memory px = [uint256(2_000e18), uint256(30_000e18), uint256(100e18)];
        uint256[3] memory baseRes = [uint256(2_000e18), uint256(150e18), uint256(40_000e18)];
        sys.assets = [keccak256("ETH"), keccak256("BTC"), keccak256("SOL")];
        for (uint256 m = 0; m < 3; m++) {
            sys.cu.registerAsset(sys.assets[m]);
            sys.cu.commitPrice(sys.assets[m], keccak256(abi.encodePacked(px[m], bytes32(uint256(m + 1)))), block.timestamp);
        }
        vm.warp(block.timestamp + 1);
        for (uint256 m = 0; m < 3; m++) {
            sys.cu.updatePrices(sys.assets[m], px[m], bytes32(uint256(m + 1)));
            sys.adapters[m] = new CuOracleAdapter(address(sys.cu), sys.assets[m], 0);
        }

        sys.vault = new CollateralVault();
        sys.vault.setOracle(address(sys.qOracle));
        sys.reg = new MarketRegistry();
        // the registry only lists adapters whose oracle names it (so the oracle cannot remove a read asset)
        sys.cu.setMarketRegistry(address(sys.reg));
        ClearingHouseLogic chLogic = new ClearingHouseLogic();
        ClearingHouse chImpl = new ClearingHouse(address(chLogic), address(new ClearingHouseFunding()));
        sys.ch = ClearingHouse(
            address(
                new ERC1967Proxy(
                    address(chImpl),
                    abi.encodeWithSelector(ClearingHouse.initialize.selector, address(sys.vault), address(sys.reg), admin)
                )
            )
        );
        vAMM vammImpl = new vAMM();
        sys.ids = [keccak256("ETH-PERP"), keccak256("BTC-PERP"), keccak256("SOL-PERP")];
        sys.mTok = [uint8(0), uint8(0), uint8(1)];
        for (uint256 m = 0; m < 3; m++) {
            sys.vamms[m] = vAMM(
                address(
                    new ERC1967Proxy(
                        address(vammImpl),
                        abi.encodeWithSelector(
                            vAMM.initialize.selector,
                            address(sys.ch),
                            address(sys.adapters[m]),
                            px[m],
                            baseRes[m],
                            uint128(1e24),
                            uint16(0),
                            uint256(100),
                            uint256(1e18)
                        )
                    )
                )
            );
            sys.vamms[m].setRegistry(address(sys.reg));
        }
        uint16 split = _funded() ? 5000 : 0;
        for (uint256 t = 0; t < 2; t++) {
            sys.funds[t] = new InsuranceFund(address(sys.tok[t]), address(sys.ch));
            sys.routers[t] =
                new FeeRouter(address(sys.tok[t]), address(sys.funds[t]), sys.treasury, address(sys.ch), split, split);
            sys.funds[t].setFeeRouter(address(sys.routers[t]), true);
        }
        sys.vault.setClearinghouse(address(sys.ch));
        sys.reg.setClearingHouse(address(sys.ch));
        sys.vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(sys.tok[0]),
                baseUnit: 1e6,
                haircutBps: 100,
                liqIncentiveBps: 200,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC"
            })
        );
        sys.vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(sys.tok[1]),
                baseUnit: 1e18,
                haircutBps: 0,
                liqIncentiveBps: 200,
                cap: 0,
                accountCap: 0,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "QT2"
            })
        );
        for (uint256 m = 0; m < 3; m++) {
            uint256 t = sys.mTok[m];
            sys.reg.addMarket(
                IMarketRegistry.AddMarketConfig({
                    marketId: sys.ids[m],
                    vamm: address(sys.vamms[m]),
                    oracle: address(sys.adapters[m]),
                    baseAsset: address(baseToken),
                    quoteToken: address(sys.tok[t]),
                    baseUnit: 1e18,
                    feeBps: 10,
                    feeRouter: address(sys.routers[t]),
                    insuranceFund: address(sys.funds[t])
                })
            );
            sys.ch.setRiskParams(sys.ids[m], 1000, 500, 200, 50_000e18, 0, 0);
        }
        sys.ch.setHoldingFeeRate(sys.ids[0], 1000);
        sys.ch.setWhitelistedLiquidator(sys.keeper, true);
        if (_funded()) {
            for (uint256 t = 0; t < 2; t++) {
                uint256 amt = 10_000 * 10 ** sys.tok[t].decimals();
                sys.tok[t].mint(admin, amt);
                sys.tok[t].approve(address(sys.funds[t]), amt);
                sys.funds[t].donate(amt);
            }
        }
        vm.stopPrank();

        for (uint256 i = 0; i < 6; i++) {
            _depositBoth(sys.traders[i], 30_000);
        }
        _depositBoth(sys.depositor, 100_000);
        _depositBoth(sys.arb, 20_000_000);
        _afterDeploy();
    }

    /// @dev Optional post-deploy hook for derived suites (e.g., configuring H-1 safe OI caps).
    function _afterDeploy() internal virtual {}

    function _depositBoth(address who, uint256 whole) internal {
        for (uint256 t = 0; t < 2; t++) {
            uint256 amt = whole * 10 ** sys.tok[t].decimals();
            sys.tok[t].mint(who, amt);
            vm.startPrank(who);
            sys.tok[t].approve(address(sys.vault), amt);
            sys.ch.deposit(address(sys.tok[t]), amt);
            vm.stopPrank();
        }
    }
}
