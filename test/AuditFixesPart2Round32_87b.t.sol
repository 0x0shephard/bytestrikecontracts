// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {UpgradeVAMMWithReserveProtection} from "../script/UpgradeVAMMWithReserveProtection.s.sol";
import {AuthorizeNewClearingHouse} from "../script/AuthorizeNewClearingHouse.s.sol";
import {DiagnoseB200Liquidatable} from "../script/DiagnoseB200Liquidatable.s.sol";
import {SetupH100Live} from "../script/SetupH100Live.s.sol";

/// @notice Finding 87, follow-up: every script that acts on hard-coded testnet addresses refuses to run
///         on any other chain, so a deployment on another chain cannot be pointed at a contract that
///         the published deployer key placed at the same address there.
contract AuditFixesPart2Round32_87bTest is Test {
    bytes internal constant WRONG_CHAIN = bytes("ChainGuard: wrong chain for this script");

    /// @dev Files whose literals are not addresses of one deployment: DeployConfig keys its feeds by
    ///      chain id, ChainGuard holds none.
    function _exempt(string memory path) internal pure returns (bool) {
        return _endsWith(path, "/DeployConfig.sol") || _endsWith(path, "/ChainGuard.sol");
    }

    /// @notice Source scan: a script under script/ that holds an address literal, or reads or writes a
    ///         deployment record under deployments/ (readFile / parseJson / writeJson), checks the chain,
    ///         and does so before every broadcast.
    function test_Finding87_everyScriptWithFixedAddressesIsChainGuarded() public view {
        Vm.DirEntry[] memory entries = vm.readDir("./script");
        uint256 guarded;
        for (uint256 i = 0; i < entries.length; i++) {
            string memory path = entries[i].path;
            if (entries[i].isDir || !_endsWith(path, ".sol") || _exempt(path)) continue;
            bytes memory src = bytes(vm.readFile(path));
            string memory s = string(src);
            if (!_hasAddressLiteral(src) && !_usesDeploymentRecord(s)) continue;
            bool chainChecked = vm.contains(s, "ChainGuard.requireChain(") || vm.contains(s, "block.chainid !=");
            if (!chainChecked && _usesDeploymentRecord(s)) {
                // a record keyed by chain id (file name or content) is checked against the chain
                chainChecked = vm.contains(s, "block.chainid");
            }
            assertTrue(chainChecked, string.concat(path, ": fixed addresses without a chain check"));
            if (vm.contains(s, "ChainGuard.requireChain(")) {
                uint256 broadcasts = _count(s, "vm.startBroadcast(") + _count(s, "vm.broadcast(");
                assertGe(
                    _count(s, "ChainGuard.requireChain("), broadcasts, string.concat(path, ": a broadcast without a chain check")
                );
            }
            guarded++;
        }
        assertGt(guarded, 50, "scan found the scripts");
    }

    /// @notice Representative scripts revert off their chain before reading or sending anything.
    function test_Finding87_guardRevertsOffChain() public {
        assertEq(block.chainid, 31337);
        UpgradeVAMMWithReserveProtection upgrade = new UpgradeVAMMWithReserveProtection();
        vm.expectRevert(WRONG_CHAIN);
        upgrade.run();

        AuthorizeNewClearingHouse authorize = new AuthorizeNewClearingHouse();
        vm.expectRevert(WRONG_CHAIN);
        authorize.run();

        DiagnoseB200Liquidatable diagnose = new DiagnoseB200Liquidatable();
        vm.expectRevert(WRONG_CHAIN);
        diagnose.run();

        SetupH100Live battle = new SetupH100Live();
        vm.chainId(11155111); // a BattleChain script refuses Sepolia too
        vm.expectRevert(WRONG_CHAIN);
        battle.run();
    }

    /// @dev Reads or writes a deployment record under deployments/: its addresses are fixed per chain
    ///      even though the source holds no literal
    function _usesDeploymentRecord(string memory s) internal pure returns (bool) {
        return vm.contains(s, "deployments/")
            && (vm.contains(s, "vm.readFile(") || vm.contains(s, "vm.parseJson") || vm.contains(s, "vm.writeJson("));
    }

    function _hasAddressLiteral(bytes memory src) internal pure returns (bool) {
        if (src.length < 42) return false;
        for (uint256 i = 0; i + 42 <= src.length; i++) {
            if (src[i] != "0" || (src[i + 1] != "x" && src[i + 1] != "X")) continue;
            if (i > 0 && _isHex(src[i - 1])) continue;
            uint256 j = i + 2;
            while (j < src.length && _isHex(src[j])) j++;
            if (j - i - 2 == 40) return true;
            i = j - 1;
        }
        return false;
    }

    function _isHex(bytes1 c) internal pure returns (bool) {
        return (c >= "0" && c <= "9") || (c >= "a" && c <= "f") || (c >= "A" && c <= "F");
    }

    function _count(string memory s, string memory needle) internal pure returns (uint256 n) {
        bytes memory a = bytes(s);
        bytes memory b = bytes(needle);
        for (uint256 i = 0; i + b.length <= a.length; i++) {
            bool eq = true;
            for (uint256 k = 0; k < b.length; k++) {
                if (a[i + k] != b[k]) {
                    eq = false;
                    break;
                }
            }
            if (eq) n++;
        }
    }

    function _endsWith(string memory s, string memory suffix) internal pure returns (bool) {
        bytes memory a = bytes(s);
        bytes memory b = bytes(suffix);
        if (b.length > a.length) return false;
        for (uint256 i = 0; i < b.length; i++) {
            if (a[a.length - b.length + i] != b[i]) return false;
        }
        return true;
    }
}
