// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FinalPortsSixDecimalBase} from "./FinalPorts.t.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {vAMM} from "../src/vAMM.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {console2} from "forge-std/console2.sol";

/// @notice Tiny close of a position whose account balance is worth less than its reserved margin
///         (reached by a plain withdrawal down to the maintenance margin), on fee-free markets.
contract AttackTinyCloseUnderBackedTest is FinalPortsSixDecimalBase {
    bytes32 internal constant C6 = keccak256("CHEAP0-USDC6");
    bytes32 internal constant C18 = keccak256("CHEAP0-USDC");

    function _market(bytes32 id, address quote, address router, address fund, uint16 fee) internal {
        MockOracle idx = new MockOracle(0.5e18, 18);
        idx.setMarketRegistry(address(marketRegistry));
        vAMM v = vAMM(
            address(
                new ERC1967Proxy(
                    address(new vAMM()),
                    abi.encodeCall(
                        vAMM.initialize, (address(clearingHouse), address(idx), 0.5e18, 1_000e18, LIQUIDITY_INDEX, 0, 100, 1e18)
                    )
                )
            )
        );
        v.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: id,
                vamm: address(v),
                oracle: address(idx),
                baseAsset: address(weth),
                quoteToken: quote,
                baseUnit: 1e18,
                feeBps: fee,
                feeRouter: router,
                insuranceFund: fund
            })
        );
        clearingHouse.setRiskParams(id, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS, PENALTY_CAP, 0, 0);
    }

    address internal carol = makeAddr("carol");
    address internal dave = makeAddr("dave");

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        _market(C6, address(usdc6), address(router6), address(fund6), 0);
        _market(C18, address(usdc), address(feeRouter), address(insuranceFund), 0);
        vm.stopPrank();
        usdc6.mint(carol, 0.5e6);
        vm.startPrank(carol);
        usdc6.approve(address(vault), 0.5e6);
        clearingHouse.deposit(address(usdc6), 0.5e6);
        vm.stopPrank();
        fundAndDeposit(dave, 0.5e18);
        fundAndDeposit(bob, 1_000e18);
    }

    /// The account opens on its whole balance, then a loss socialization (vault index cut by half)
    /// leaves its balance worth less than its reserved margin, still above maintenance.
    function _run(address user, bytes32 id, address token) internal {
        vm.prank(user);
        clearingHouse.openPosition(id, true, 10e18, 0, block.timestamp);
        vm.roll(block.number + 1);
        uint256 cut = vault.totalBalances(token) / 2;
        vm.prank(address(clearingHouse));
        vault.socializeLoss(token, cut);
        assertFalse(vault.wipedOut(token));
        console2.log("reserved", clearingHouse._totalReservedMargin(user));
        console2.log("balance", vault.balanceOf(user, token));
        vm.startPrank(user);
        uint256 snap = vm.snapshotState();
        // A larger close passes.
        clearingHouse.closePosition(id, 1e18, 0, block.timestamp);
        vm.revertToState(snap);
        // A tiny close passes too: its rounding charge, as margin at the account's backing, is not
        // held against the slice.
        clearingHouse.closePosition(id, 3, 0, block.timestamp);
        vm.stopPrank();
        assertEq(clearingHouse.getPosition(user, id).size, 10e18 - 3);
    }

    function test_TinyCloseUnderBackedSixDecimalsPasses() public {
        _run(carol, C6, address(usdc6));
    }

    function test_TinyCloseUnderBackedEighteenDecimalsPasses() public {
        _run(dave, C18, address(usdc));
    }
}
