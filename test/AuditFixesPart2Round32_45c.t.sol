// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "./BaseTest.sol";
import {Vm} from "forge-std/Vm.sol";
import {vAMM} from "../src/vAMM.sol";
import {IndexWiring} from "../script/IndexWiring.sol";

/// @dev An index oracle as deployed before price histories existed: getPrice() only, no price list.
contract LegacyIndexOracle45c {
    uint256 public price;

    constructor(uint256 p) {
        price = p;
    }

    function getPrice() external view returns (uint256) {
        return price;
    }

    function getPrice(string memory) external view returns (uint256) {
        return price;
    }
}

/// @dev Exposes the upgrade scripts' wiring check.
contract WiringHarness45c {
    function requireWired(address vamm, address registry) external view {
        IndexWiring.requireWired(vamm, registry);
    }
}

/// @notice A vAMM upgraded in place on a market that still reads a getPrice-only index cannot price
///         funding or the holding fee. The upgrade procedure refuses such a market (the script's
///         wiring check and the vAMM's own upgrade-time check), and a vAMM left in that state says so
///         on every accrual while trading and closing go on.
contract AuditFixesPart2Round32_45cTest is BaseTest {
    event IndexHistoryMissing(address indexed oracle, uint64 timestamp);

    address internal carol;
    LegacyIndexOracle45c internal legacy;
    WiringHarness45c internal harness;

    function setUp() public override {
        super.setUp();
        carol = makeAddr("carol");
        harness = new WiringHarness45c();
        fundAndDeposit(alice, 100_000 * USDC_UNIT);
        fundAndDeposit(carol, 100_000 * USDC_UNIT);
        vm.prank(alice);
        clearingHouse.openPosition(ETH_PERP, true, 10 ether, 0, block.timestamp);
        vm.prank(carol);
        clearingHouse.openPosition(ETH_PERP, false, 10 ether, 0, block.timestamp);
        legacy = new LegacyIndexOracle45c(getMarkPrice() * 110 / 100);
    }

    /// @dev Points the vAMM at the legacy index, as a market listed before the history change reads
    ///      (vAMM.oracle is slot 2).
    function _useLegacyIndex() internal {
        vm.store(address(vamm), bytes32(uint256(2)), bytes32(uint256(uint160(address(legacy)))));
        assertEq(vamm.oracle(), address(legacy));
    }

    /// @notice The inverted PoC: every accrual on a legacy index emits IndexHistoryMissing, the vAMM's
    ///         check reverts, and the market keeps trading (the position closes).
    function test_LegacyIndexIsSignalledOnChain() public {
        vamm.requireIndexHistory(); // the listed index lists its history
        vm.prank(admin);
        clearingHouse.setHoldingFeeRate(ETH_PERP, 1000);
        _useLegacyIndex();
        vm.expectRevert("Index lists no history");
        vamm.requireIndexHistory();

        uint256 t0 = vm.getBlockTimestamp();
        for (uint256 i = 1; i <= 4; i++) {
            vm.warp(t0 + i * 30 minutes);
            vm.expectEmit(true, false, false, true, address(vamm));
            emit IndexHistoryMissing(address(legacy), uint64(t0 + i * 30 minutes));
            settleFunding(address(0));
        }
        // Nothing is charged at a price the vAMM cannot place in time, and nothing blocks
        assertEq(vamm.lastFundingTimestamp(), t0 + 2 hours);
        closePosition(alice, 10 ether, 0);
        assertEq(getPosition(alice).size, 0);
    }

    /// @notice An outage of a listed index is not a wiring fault: no IndexHistoryMissing.
    function test_IndexOutageEmitsNoWiringFault() public {
        vm.recordLogs();
        vm.warp(block.timestamp + 30 minutes);
        vm.mockCallRevert(address(oracle), abi.encodeWithSignature("getPrice()"), "down");
        settleFunding(address(0));
        vm.clearMockedCalls();
        vm.warp(block.timestamp + 30 minutes);
        settleFunding(address(0));
        // Neither the outage accrual nor the following live one names a missing history
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(logs[i].topics.length == 0 || logs[i].topics[0] != IndexHistoryMissing.selector);
        }
    }

    /// @notice The vAMM upgrade the scripts send (upgradeToAndCall with requireIndexHistory) reverts on
    ///         a market reading a legacy index and succeeds on a listed one.
    function test_UpgradeRefusesLegacyIndexMarket() public {
        vAMM impl = new vAMM();
        bytes memory check = abi.encodeCall(vAMM.requireIndexHistory, ());
        address owner = vamm.owner();

        _useLegacyIndex();
        vm.prank(owner);
        vm.expectRevert("Index lists no history");
        vamm.upgradeToAndCall(address(impl), check);

        vm.store(address(vamm), bytes32(uint256(2)), bytes32(uint256(uint160(address(oracle)))));
        vm.prank(owner);
        vamm.upgradeToAndCall(address(impl), check);
    }

    /// @notice The scripts' pre-flight check (IndexWiring.requireWired) passes on a listed market and
    ///         refuses a legacy index, a registry without the publish listener roster, a vAMM the
    ///         registry does not poke, and a vAMM naming another registry.
    function test_WiringCheckRefusesUnwiredMarkets() public {
        harness.requireWired(address(vamm), address(marketRegistry));

        // A registry from before onIndexPublish has no listener roster
        vm.mockCallRevert(
            address(marketRegistry), abi.encodeWithSignature("indexListeners(address,bytes32)"), ""
        );
        vm.expectRevert(
            bytes("IndexWiring: the registry predates onIndexPublish; full redeployment and cutover required")
        );
        harness.requireWired(address(vamm), address(marketRegistry));
        vm.clearMockedCalls();

        // A registry that does not poke this vAMM
        vm.mockCall(
            address(marketRegistry),
            abi.encodeWithSignature("indexListeners(address,bytes32)"),
            abi.encode(new address[](0))
        );
        vm.expectRevert(bytes("IndexWiring: the registry does not poke this vAMM on publish: re-list its index (setOracle)"));
        harness.requireWired(address(vamm), address(marketRegistry));
        vm.clearMockedCalls();

        // The vAMM names another registry
        vm.expectRevert(bytes("IndexWiring: the vAMM must name the registry (setRegistry)"));
        harness.requireWired(address(vamm), address(0xBEEF));

        // A legacy index names no publisher and lists no history
        _useLegacyIndex();
        vm.expectRevert(bytes("IndexWiring: index oracle names no publisher (IIndexSource)"));
        harness.requireWired(address(vamm), address(marketRegistry));
    }
}
