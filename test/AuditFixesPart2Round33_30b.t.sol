// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";
import {CutoverFixture} from "./utils/CutoverFixture.sol";
import {CutoverBase} from "../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";
import {VerifyProtocolKeyState} from "../script/VerifyProtocolKeyState.s.sol";

/// @notice Finding 30 (round 33, second pass): the cutover snapshot also records the owner-settable
///         sets that no contract enumerates, over the accounts and assets the scripts know: which named
///         accounts are CuOracle publishers (a swap that keeps the count is caught), which named
///         accounts a fund accepts as fee routers, which market assets each CuOracle supports and each
///         MultiAssetOracle registers, and the time of a vAMM's last owner reserve reset.
contract AuditFixesPart2Round33_30bTest is CutoverFixture {
    using stdStorage for StdStorage;

    MultisigKeyCutover internal cutover;
    VerifyProtocolKeyState internal verifier;

    function setUp() public override {
        super.setUp();
        cutover = new MultisigKeyCutover();
        verifier = new VerifyProtocolKeyState();
        _handAllToDeployer();
        _keep(cutover.execute(_config()));
        _multisigsAcceptByHand();
        verifier.execute(_config());
    }

    function _expectChanged(string memory label) internal {
        CutoverBase.Config memory c = _config();
        CutoverBase.Targets memory t = verifier.cutoverTargets(c);
        vm.expectRevert(bytes(string.concat("cutover snapshot: changed since the cutover: ", label)));
        verifier.requireSnapshotUnchanged(c, t);
    }

    /// @dev Revoking ORACLE_PUBLISHER and granting a named key keeps the publisher count; the snapshot
    ///      still names the CuOracle.
    function test_Finding30_publisherSwapKeepingTheCountIsCaught() public {
        vm.startPrank(oracleMs);
        cuOracle2.grantRole(mainMs);
        cuOracle2.revokeRole(publisher);
        vm.stopPrank();
        _expectChanged(string.concat("CuOracle ", vm.toString(address(cuOracle2))));
    }

    /// @dev A fund accepting a named key as a fee router is caught.
    function test_Finding30_fundAcceptingANamedRouterIsCaught() public {
        // The named address reports the fund's token, as InsuranceFund.setFeeRouter requires
        vm.mockCall(treasuryMs, abi.encodeWithSignature("quoteToken()"), abi.encode(insuranceFund2.quoteToken()));
        vm.prank(mainMs);
        insuranceFund2.setFeeRouter(treasuryMs, true);
        _expectChanged(string.concat("InsuranceFund ", vm.toString(address(insuranceFund2))));
    }

    /// @dev The owner's reserve reset changes the vAMM entry, although reserves themselves are not
    ///      recorded.
    function test_Finding30_reserveResetIsCaught() public {
        vm.warp(block.timestamp + 2 days);
        uint256 mark = vamm3.getMarkPrice();
        vm.prank(mainMs);
        vamm3.resetReserves(mark, 2 * INITIAL_BASE_RESERVE);
        _expectChanged(string.concat("vAMM ", vm.toString(address(vamm3)), " config"));
    }

    /// @dev A market asset's support or registration changing is caught (written directly: the
    ///      oracles refuse to remove an asset a market reads).
    function test_Finding30_marketAssetSetChangeIsCaught() public {
        uint256 id = vm.snapshotState();
        stdstore.target(address(multiOracle)).sig("registeredAssets(bytes32)").with_key(H100_ASSET).checked_write(false);
        _expectChanged(string.concat("Index oracle ", vm.toString(address(multiOracle))));
        vm.revertToState(id);

        stdstore.target(address(cuOracle2)).sig("supportedAssets(bytes32)").with_key(A100_ASSET).checked_write(false);
        _expectChanged(string.concat("CuOracle ", vm.toString(address(cuOracle2))));
    }
}
