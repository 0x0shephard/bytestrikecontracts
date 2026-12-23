// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";
import {AdminHandoverRules} from "../src/Libraries/AdminHandoverRules.sol";

/// @notice The vault's write-once ClearingHouse slot is set only by the active default admin, and only
///         to a contract that already names this vault.
contract Round38Finding102Test is Test {
    address internal vaultAdmin = makeAddr("vaultAdmin");

    CollateralVault internal vault;
    MarketRegistry internal registry;
    ClearingHouse internal impl;

    function setUp() public {
        vault = new CollateralVault();
        registry = new MarketRegistry();
        impl = new ClearingHouse(address(new ClearingHouseLogic()), address(new ClearingHouseFunding()));
        vault.grantRole(vault.VAULT_ADMIN_ROLE(), vaultAdmin);
    }

    function _proxyFor(address v) internal returns (address) {
        return address(
            new ERC1967Proxy(address(impl), abi.encodeCall(ClearingHouse.initialize, (v, address(registry), address(this))))
        );
    }

    function test_RejectsEOA() public {
        vm.expectRevert(bytes("CV: CH not a contract"));
        vault.setClearinghouse(makeAddr("eoa"));
    }

    function test_RejectsImplementationInsteadOfProxy() public {
        vm.expectRevert(bytes("CV: CH vault mismatch"));
        vault.setClearinghouse(address(impl));
    }

    function test_RejectsContractWithoutVaultGetter() public {
        vm.expectRevert(bytes("CV: CH vault mismatch"));
        vault.setClearinghouse(address(registry));
    }

    function test_RejectsProxyBoundToAnotherVault() public {
        address other = _proxyFor(address(new CollateralVault()));
        vm.expectRevert(bytes("CV: CH vault mismatch"));
        vault.setClearinghouse(other);
        assertEq(vault.clearinghouse(), address(0), "slot still free");
    }

    function test_VaultAdminCannotWire() public {
        address ch = _proxyFor(address(vault));
        bytes32 role = vault.DEFAULT_ADMIN_ROLE();
        vm.prank(vaultAdmin);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, vaultAdmin, role));
        vault.setClearinghouse(ch);
        assertEq(vault.clearinghouse(), address(0), "slot still free");
    }

    function test_FrozenDuringDefaultAdminHandover() public {
        address ch = _proxyFor(address(vault));
        vault.beginDefaultAdminTransfer(makeAddr("next"));
        vm.expectRevert(AdminHandoverRules.AdminHandoverPending.selector);
        vault.setClearinghouse(ch);
    }

    function test_WiresMatchingProxy() public {
        address ch = _proxyFor(address(vault));
        vault.setClearinghouse(ch);
        assertEq(vault.clearinghouse(), ch);
    }
}
