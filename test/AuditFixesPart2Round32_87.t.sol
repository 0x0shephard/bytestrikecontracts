// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {CutoverFixture} from "./utils/CutoverFixture.sol";
import {CutoverBase} from "../script/CutoverBase.sol";
import {MultisigKeyCutover} from "../script/MultisigKeyCutover.s.sol";
import {AcceptMultisigOwnership} from "../script/AcceptMultisigOwnership.s.sol";
import {VerifyProtocolKeyState} from "../script/VerifyProtocolKeyState.s.sol";
import {CuOracle} from "../src/Oracle/CuOracle.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {SeedAndUnpauseH100} from "../script/SeedAndUnpauseH100.s.sol";
import {DeployMockTokens} from "../script/DeployMockTokens.s.sol";

/// @dev Answers every ownership and role query the end-state checks make with whatever it is told,
///      like a decoy deployed at a stale default address
contract Decoy87 {
    address public owner;
    address public pendingOwner;

    constructor(address owner_) {
        owner = owner_;
    }

    function transferOwnership(address newOwner) external {
        pendingOwner = newOwner;
    }

    function acceptOwnership() external {
        owner = pendingOwner;
    }

    function marketRegistry() external view returns (address) {
        return address(this);
    }

    function vault() external view returns (address) {
        return address(this);
    }
}

/// @notice Finding 87: the cutover, acceptance and verification scripts have no fallback addresses.
/// Every contract address and the old admin must be given, must hold code, and the set must agree
/// with itself and with the registry's markets before any script acts on it.
contract AuditFixesPart2Round32_87Test is CutoverFixture {
    MultisigKeyCutover internal cutover;
    VerifyProtocolKeyState internal verifier;

    function setUp() public override {
        super.setUp();
        cutover = new MultisigKeyCutover();
        verifier = new VerifyProtocolKeyState();
        _handAllToDeployer();
    }

    function test_Finding87_scriptsCarryNoFallbackAddresses() public view {
        string[4] memory files = [
            "./script/CutoverBase.sol",
            "./script/MultisigKeyCutover.s.sol",
            "./script/AcceptMultisigOwnership.s.sol",
            "./script/VerifyProtocolKeyState.s.sol"
        ];
        for (uint256 i = 0; i < files.length; i++) {
            string memory src = vm.readFile(files[i]);
            assertFalse(vm.contains(src, "0xDf4DDD4019097B335dD507f916984A1A53E40a0d"), "Sepolia ClearingHouse literal");
            assertFalse(vm.contains(src, "0x27F4970bd037c09440823755657c5fcF107532ae"), "Sepolia Oracle literal");
            assertFalse(vm.contains(src, "0xCc624fFA5df1F3F4b30aa8abd30186a86254F406"), "Sepolia deployer literal");
            assertFalse(vm.contains(src, "DEFAULT_CLEARING_HOUSE"), "default address constant");
        }
    }

    function test_Finding87_decoyClearingHouseRefused() public {
        CutoverBase.Config memory c = _config();
        c.clearingHouse = address(new Decoy87(mainMs));
        vm.expectRevert(bytes("registry.clearingHouse != CLEARING_HOUSE"));
        c.snapshot = cutover.execute(c);
        _keep(c.snapshot);
        vm.expectRevert(bytes("registry.clearingHouse != CLEARING_HOUSE"));
        verifier.execute(c);
    }

    function test_Finding87_collateralOracleMustBeTheVaultsOracle() public {
        CutoverBase.Config memory c = _config();
        c.collateralOracle = address(new Decoy87(oracleMs));
        vm.expectRevert(bytes("vault.oracle != COLLATERAL_ORACLE"));
        c.snapshot = cutover.execute(c);
        _keep(c.snapshot);
    }

    function test_Finding87_envRouterFundAndCuOracleMustBeTheMarkets() public {
        CutoverBase.Config memory c = _config();
        vm.startPrank(admin);
        InsuranceFund strayFund = new InsuranceFund(address(usdc), address(clearingHouse));
        FeeRouter strayRouter = new FeeRouter(address(usdc), address(strayFund), treasury, address(clearingHouse), 0, 0);
        CuOracle strayCu = new CuOracle(admin, 1);
        vm.stopPrank();

        c.feeRouter = address(strayRouter);
        vm.expectRevert(bytes("FEE_ROUTER is not a market router"));
        c.snapshot = cutover.execute(c);
        _keep(c.snapshot);

        c = _config();
        c.insuranceFund = address(strayFund);
        vm.expectRevert(bytes("INSURANCE_FUND is not a market fund"));
        c.snapshot = cutover.execute(c);
        _keep(c.snapshot);

        c = _config();
        c.cuOracle = address(strayCu);
        vm.expectRevert(bytes("CU_ORACLE is not read by any market"));
        c.snapshot = cutover.execute(c);
        _keep(c.snapshot);
    }

    function test_Finding87_addressWithoutCodeOrMissingRefused() public {
        CutoverBase.Config memory c = _config();
        c.vault = makeAddr("emptyVault");
        vm.expectRevert(bytes("COLLATERAL_VAULT has no code"));
        verifier.execute(c);

        c = _config();
        c.insuranceFund = address(0);
        vm.expectRevert(bytes("INSURANCE_FUND not set"));
        verifier.execute(c);
    }

    /// @notice The verifier and the acceptance need the old admin named: there is no default key.
    function test_Finding87_oldAdminRequired() public {
        CutoverBase.Config memory c = _config();
        c.oldAdmin = address(0);
        vm.expectRevert(bytes("OLD_ADMIN not set"));
        verifier.execute(c);
        AcceptMultisigOwnership accept = new AcceptMultisigOwnership();
        vm.expectRevert(bytes("OLD_ADMIN not set"));
        accept.execute(c);
    }

    /// @notice SeedAndUnpauseH100 takes its addresses from the committed deployments/sepolia.json (no
    ///         address literal) and broadcasts owner actions on them. It now refuses any chain but
    ///         Sepolia before reading the record or sending anything, and checks the chain before every
    ///         broadcast; DeployMockTokens, which writes the Sepolia token record, does the same.
    function test_Finding87_deploymentRecordScriptsAreChainGuarded() public {
        string memory src = vm.readFile("script/SeedAndUnpauseH100.s.sol");
        assertTrue(vm.contains(src, "deployments/sepolia.json"));
        assertTrue(vm.contains(src, "ChainGuard.requireChain(ChainGuard.SEPOLIA)"), "chain guard");

        assertEq(block.chainid, 31337);
        SeedAndUnpauseH100 seed = new SeedAndUnpauseH100();
        vm.expectRevert(bytes("ChainGuard: wrong chain for this script"));
        seed.run();
        DeployMockTokens tokens = new DeployMockTokens();
        vm.expectRevert(bytes("ChainGuard: wrong chain for this script"));
        tokens.run();
    }
}
