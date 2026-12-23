// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseTest} from "../BaseTest.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {vAMM} from "../../src/vAMM.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {CuOracle} from "../../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../../src/Oracle/CuOracleAdapter.sol";
import {Oracle} from "../../src/Oracle/Oracle.sol";
import {MultiAssetOracle} from "../../src/Oracle/MultiAssetOracle.sol";
import {MultiAssetOracleAdapter} from "../../src/Oracle/MultiAssetOracleAdapter.sol";
import {UpdatableETHOracle} from "../../src/Oracle/UpdatableETHOracle.sol";
import {CutoverBase} from "../../script/CutoverBase.sol";
import {VerifyProtocolKeyState} from "../../script/VerifyProtocolKeyState.s.sol";
import {ClearingHouseLogic} from "../../src/ClearingHouseLogic.sol";

/// @notice A local deployment with every kind of market the key cutover has to find: the base
///         ETH-PERP market (an ownerless mock index), a market with its own fee router and insurance
///         fund whose index is a MultiAssetOracleAdapter, a market indexed by an UpdatableETHOracle,
///         a market whose index is a CuOracleAdapter over a second CuOracle (not CU_ORACLE), and a
///         market read through a CuOracleAdapter over CU_ORACLE.
/// @dev The scripts broadcast from DEFAULT_SENDER in tests, so it plays the retiring deployer key.
abstract contract CutoverFixture is BaseTest {
    bytes32 internal constant H100_PERP = keccak256("H100-PERP");
    bytes32 internal constant UETH_PERP = keccak256("UETH-PERP");
    bytes32 internal constant A100_PERP = keccak256("A100-PERP");
    bytes32 internal constant H100_ASSET = keccak256("H100");
    bytes32 internal constant A100_ASSET = keccak256("A100");
    bytes32 internal constant B200_PERP = keccak256("B200-PERP");
    bytes32 internal constant B200_ASSET = keccak256("B200");

    CuOracle internal cuOracle;
    CuOracle internal cuOracle2;
    Oracle internal collateralOracle;
    MultiAssetOracle internal multiOracle;
    UpdatableETHOracle internal updatableOracle;
    FeeRouter internal feeRouter2;
    InsuranceFund internal insuranceFund2;
    vAMM internal vamm2;
    vAMM internal vamm3;
    vAMM internal vamm4;
    vAMM internal vamm5;

    address internal deployer;
    address internal mainMs;
    address internal oracleMs;
    /// @dev ORACLE_ANCHOR_PUBLISHER: its own key, apart from the oracle multisig that becomes the owner
    address internal anchorMs;
    /// @dev OLD_ORACLE_PUBLISHER: the legacy publisher key the cutover retires
    address internal legacyPub;
    address internal treasuryMs;
    address internal pauseMs;
    address internal publisher;
    address internal keeper;

    uint256 internal _now;

    /// @dev The snapshot the last cutover recorded (abi-encoded labels and values), passed to the
    ///      acceptance and the verifier by _config()
    bytes internal _snapBlob;

    /// @dev The audited build the scripts are pinned to (abi-encoded CutoverBase.ImplementationPins),
    ///      taken from the deployment at the end of setUp
    bytes internal _pinsBlob;

    function setUp() public virtual override {
        super.setUp();
        deployer = DEFAULT_SENDER;
        mainMs = makeAddr("mainMultisig");
        oracleMs = makeAddr("oracleMultisig");
        anchorMs = makeAddr("oracleAnchorPublisher");
        legacyPub = makeAddr("legacyPublisher");
        treasuryMs = makeAddr("treasuryMultisig");
        pauseMs = makeAddr("pauseMultisig");
        publisher = makeAddr("publisher");
        keeper = makeAddr("keeperBot");

        vm.startPrank(admin);
        cuOracle = new CuOracle(admin, 1);
        // The cases here count steps of a 3% band (the default is 1%); the band size is not what they check
        cuOracle.updateMaxPriceMoveBps(300);
        collateralOracle = new Oracle();
        // The vault prices collateral through the Oracle the cutover hands over
        vault.setOracle(address(collateralOracle));

        // Market 2: own router and fund, index read through a MultiAssetOracleAdapter
        multiOracle = new MultiAssetOracle();
        multiOracle.registerAsset(H100_ASSET, 4e18);
        multiOracle.setMarketRegistry(address(marketRegistry));
        insuranceFund2 = new InsuranceFund(address(usdc), address(clearingHouse));
        feeRouter2 = new FeeRouter(address(usdc), address(insuranceFund2), treasury, address(clearingHouse), 5000, 5000);
        insuranceFund2.setFeeRouter(address(feeRouter2), true);
        vamm2 = _addMarket(H100_PERP, address(new MultiAssetOracleAdapter(address(multiOracle), H100_ASSET, 0)), 4e18, address(feeRouter2), address(insuranceFund2));

        // Market 3: UpdatableETHOracle index, shared router and fund
        updatableOracle = new UpdatableETHOracle(2000e18);
        updatableOracle.setMarketRegistry(address(marketRegistry));
        // The flows below warp days ahead without publishing: give this index a long freshness bound
        // (applied by the fresh publish below) so the handover runs on a readable index
        updatableOracle.setMaxAge(30 days);
        updatableOracle.updatePrice(2000e18, block.timestamp);
        vamm3 = _addMarket(UETH_PERP, address(updatableOracle), 2000e18, address(feeRouter), address(insuranceFund));

        // Market 4: CuOracleAdapter over a second CuOracle
        cuOracle2 = new CuOracle(admin, 1);
        cuOracle2.updateMaxPriceMoveBps(300);
        cuOracle2.registerAsset(A100_ASSET);
        cuOracle2.setMarketRegistry(address(marketRegistry));
        vamm4 = _addMarket(A100_PERP, address(new CuOracleAdapter(address(cuOracle2), A100_ASSET, 0)), 3e18, address(feeRouter), address(insuranceFund));

        // Market 5: CuOracleAdapter over CU_ORACLE
        cuOracle.registerAsset(B200_ASSET);
        cuOracle.setMarketRegistry(address(marketRegistry));
        vamm5 = _addMarket(B200_PERP, address(new CuOracleAdapter(address(cuOracle), B200_ASSET, 0)), 5e18, address(feeRouter), address(insuranceFund));

        // Every market's index has a price: the cutover refuses to start a handover on a stale index
        cuOracle2.commitPrice(A100_ASSET, keccak256(abi.encodePacked(uint256(3e18), bytes32(uint256(1)))));
        cuOracle.commitPrice(B200_ASSET, keccak256(abi.encodePacked(uint256(5e18), bytes32(uint256(1)))));
        vm.warp(block.timestamp + 10);
        cuOracle2.updatePrices(A100_ASSET, 3e18, bytes32(uint256(1)));
        cuOracle.updatePrices(B200_ASSET, 5e18, bytes32(uint256(1)));
        vm.stopPrank();
        _pinCurrentBuild();
    }

    /// @dev Pins the ClearingHouse implementation and modules and every vAMM implementation deployed
    ///      now as the audited build (EXPECT_* in the scripts)
    function _pinCurrentBuild() internal {
        _pinsBlob = abi.encode(_currentPins());
    }

    function _currentPins() internal view returns (CutoverBase.ImplementationPins memory p) {
        p.chImpl = _implementationOf(address(clearingHouse));
        p.chImplCodehash = p.chImpl.codehash;
        (p.logic, p.funding, p.liquidation) = clearingHouse.modules();
        p.views = ClearingHouseLogic(p.logic).viewsModule();
        p.logicCodehash = p.logic.codehash;
        p.fundingCodehash = p.funding.codehash;
        p.liquidationCodehash = p.liquidation.codehash;
        p.viewsCodehash = p.views.codehash;
        address[] memory vamms = _allVamms();
        p.vammImpls = new address[](vamms.length);
        p.vammImplCodehashes = new bytes32[](vamms.length);
        for (uint256 i = 0; i < vamms.length; i++) {
            p.vammImpls[i] = _implementationOf(vamms[i]);
            p.vammImplCodehashes[i] = p.vammImpls[i].codehash;
        }
    }

    function _implementationOf(address proxy) internal view returns (address) {
        return address(
            uint160(uint256(vm.load(proxy, 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc)))
        );
    }

    /// @dev Every registered market's vAMM proxy
    function _allVamms() internal view returns (address[] memory list) {
        uint256 n = marketRegistry.marketCount();
        list = new address[](n);
        for (uint256 i = 0; i < n; i++) list[i] = marketRegistry.getMarket(marketRegistry.marketIds(i)).vamm;
    }

    function _addMarket(bytes32 id, address indexOracle, uint256 price, address router, address fund)
        internal
        returns (vAMM v)
    {
        bytes memory init = abi.encodeWithSelector(
            vAMM.initialize.selector,
            address(clearingHouse),
            indexOracle,
            price,
            INITIAL_BASE_RESERVE,
            LIQUIDITY_INDEX,
            VAMM_FEE_BPS,
            FUNDING_MAX_BPS_PER_HOUR,
            FUNDING_K
        );
        v = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        v.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(
            IMarketRegistry.AddMarketConfig({
                marketId: id,
                vamm: address(v),
                oracle: indexOracle,
                baseAsset: address(weth),
                quoteToken: address(usdc),
                baseUnit: 1e18,
                feeBps: TRADE_FEE_BPS,
                feeRouter: router,
                insuranceFund: fund
            })
        );
    }

    function _warpPastAdminDelay() internal {
        if (_now == 0) _now = block.timestamp;
        _now += marketRegistry.INITIAL_DEFAULT_ADMIN_DELAY() + 1;
        vm.warp(_now);
    }

    function _mainOwnables() internal view returns (address[] memory list) {
        list = new address[](8);
        list[0] = address(clearingHouse);
        list[1] = address(vamm);
        list[2] = address(vamm2);
        list[3] = address(vamm3);
        list[4] = address(vamm4);
        list[5] = address(feeRouter);
        list[6] = address(feeRouter2);
        list[7] = address(insuranceFund);
        list = _append(list, address(insuranceFund2));
        list = _append(list, address(vamm5));
    }

    function _oracleOwnables() internal view returns (address[] memory list) {
        list = new address[](5);
        list[0] = address(cuOracle);
        list[1] = address(cuOracle2);
        list[2] = address(multiOracle);
        list[3] = address(updatableOracle);
        list[4] = address(collateralOracle);
    }

    function _append(address[] memory list, address a) internal pure returns (address[] memory out) {
        out = new address[](list.length + 1);
        for (uint256 i = 0; i < list.length; i++) out[i] = list[i];
        out[list.length] = a;
    }

    /// @dev Hands every admin power `admin` holds to the deployer key, which accepts it all.
    function _handAllToDeployer() internal {
        address[] memory main = _mainOwnables();
        address[] memory oracles = _oracleOwnables();
        vm.startPrank(admin);
        // A CuOracle hands over only with a publisher outside the owner levers; the legacy publisher key
        // (OLD_ORACLE_PUBLISHER) is the one the cutover retires. It is not the deployer: a CuOracle never
        // lets a publisher become its owner.
        cuOracle.grantRole(legacyPub);
        cuOracle2.grantRole(legacyPub);
        // Likewise an index oracle hands over only with a publisher other than its owner
        multiOracle.setPublisher(legacyPub);
        updatableOracle.setPublisher(legacyPub);
        // and an accepted anchor publisher other than the owner and the publisher it needs, to move the
        // band while the owner is frozen
        cuOracle.setAnchorPublisher(makeAddr("legacyAnchorPublisher"));
        cuOracle2.setAnchorPublisher(makeAddr("legacyAnchorPublisher"));
        vm.stopPrank();
        vm.startPrank(makeAddr("legacyAnchorPublisher"));
        cuOracle.acceptAnchorPublisher();
        cuOracle2.acceptAnchorPublisher();
        vm.stopPrank();
        vm.startPrank(admin);
        for (uint256 i = 0; i < main.length; i++) IOwnable2StepT(main[i]).transferOwnership(deployer);
        for (uint256 i = 0; i < oracles.length; i++) IOwnable2StepT(oracles[i]).transferOwnership(deployer);
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), deployer);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), deployer);
        marketRegistry.grantRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), deployer);
        vault.grantRole(vault.VAULT_ADMIN_ROLE(), deployer);
        // A default admin transfer starts only once the outgoing admin holds no other role
        _dropOtherAdminRoles(admin);
        marketRegistry.beginDefaultAdminTransfer(deployer);
        vault.beginDefaultAdminTransfer(deployer);
        vm.stopPrank();

        _warpPastAdminDelay();
        vm.startPrank(deployer);
        for (uint256 i = 0; i < main.length; i++) IOwnable2StepT(main[i]).acceptOwnership();
        for (uint256 i = 0; i < oracles.length; i++) IOwnable2StepT(oracles[i]).acceptOwnership();
        marketRegistry.acceptDefaultAdminTransfer();
        vault.acceptDefaultAdminTransfer();
        marketRegistry.revokeRole(marketRegistry.MARKET_ADMIN_ROLE(), admin);
        vault.revokeRole(vault.VAULT_ADMIN_ROLE(), admin);
        vm.stopPrank();
        // The cutover's first step: the retiring key nominates ORACLE_ANCHOR_PUBLISHER as anchor publisher
        // on every CuOracle (MultisigKeyCutover.nominate) and it accepts
        _nominateAndAcceptAnchorPublisher(anchorMs);
    }

    /// @dev Revokes every registry and vault role `who` (the pranked default admin) holds besides the
    ///      default admin role, as the cutover does before it starts a default admin transfer
    function _dropOtherAdminRoles(address who) internal {
        marketRegistry.revokeRole(marketRegistry.MARKET_ADMIN_ROLE(), who);
        marketRegistry.revokeRole(marketRegistry.PARAM_ADMIN_ROLE(), who);
        marketRegistry.revokeRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), who);
        vault.revokeRole(vault.VAULT_ADMIN_ROLE(), who);
    }

    /// @dev The deployer nominates `who` as both CuOracles' anchor publisher and `who` accepts
    function _nominateAndAcceptAnchorPublisher(address who) internal {
        vm.startPrank(deployer);
        cuOracle.setAnchorPublisher(who);
        cuOracle2.setAnchorPublisher(who);
        vm.stopPrank();
        vm.startPrank(who);
        cuOracle.acceptAnchorPublisher();
        cuOracle2.acceptAnchorPublisher();
        vm.stopPrank();
    }

    /// @dev The configuration the scripts would read from the environment. The tests pass it to
    ///      execute() instead, since the process environment is shared by tests running in parallel.
    function _config() internal view virtual returns (CutoverBase.Config memory c) {
        c.oldAdmin = deployer;
        c.mainAdmin = mainMs;
        c.oracleAdmin = oracleMs;
        c.anchorPublisher = anchorMs;
        c.riskParamAdmin = mainMs;
        c.pauseGuardian = pauseMs;
        c.treasury = treasuryMs;
        c.oraclePublisher = publisher;
        c.oldOraclePublisher = legacyPub;
        c.newLiquidator = keeper;
        c.clearingHouse = address(clearingHouse);
        c.vault = address(vault);
        c.registry = address(marketRegistry);
        c.feeRouter = address(feeRouter);
        c.insuranceFund = address(insuranceFund);
        c.cuOracle = address(cuOracle);
        c.collateralOracle = address(collateralOracle);
        c.transferCollateralOracle = true;
        c.acceptMain = true;
        c.acceptOracles = true;
        c.ownerlessOracles = new address[](1);
        c.ownerlessOracles[0] = address(oracle);
        if (_snapBlob.length != 0) {
            (c.snapshot.labels, c.snapshot.values) = abi.decode(_snapBlob, (string[], bytes32[]));
        }
        if (_pinsBlob.length != 0) c.pins = abi.decode(_pinsBlob, (CutoverBase.ImplementationPins));
    }

    /// @dev The oracle multisig hands every oracle it owns to `to`. The CuOracles' anchor publisher stays
    ///      ORACLE_ANCHOR_PUBLISHER, apart from the owner, so no re-nomination is needed for the transfer.
    function _oracleMsHandsOraclesTo(address to) internal {
        address[] memory oracles = _oracleOwnables();
        vm.startPrank(oracleMs);
        for (uint256 i = 0; i < oracles.length; i++) IOwnable2StepT(oracles[i]).transferOwnership(to);
        vm.stopPrank();
        VerifyProtocolKeyState v = new VerifyProtocolKeyState();
        CutoverBase.Config memory c = _config();
        _keep(v.stateSnapshot(c, v.cutoverTargets(c)));
    }

    /// @dev Keeps the snapshot a cutover returned for later _config() calls
    function _keep(CutoverBase.Snapshot memory s) internal {
        _snapBlob = abi.encode(s.labels, s.values);
    }

    /// @dev The multisigs accept every pending handover by hand and the main multisig revokes the
    ///      old key's own registry/vault roles.
    function _multisigsAcceptByHand() internal {
        address[] memory main = _mainOwnables();
        address[] memory oracles = _oracleOwnables();
        _warpPastAdminDelay();
        vm.startPrank(mainMs);
        for (uint256 i = 0; i < main.length; i++) IOwnable2StepT(main[i]).acceptOwnership();
        marketRegistry.acceptDefaultAdminTransfer();
        vault.acceptDefaultAdminTransfer();
        marketRegistry.revokeRole(marketRegistry.MARKET_ADMIN_ROLE(), deployer);
        marketRegistry.revokeRole(marketRegistry.PARAM_ADMIN_ROLE(), deployer);
        marketRegistry.revokeRole(marketRegistry.PAUSE_GUARDIAN_ROLE(), deployer);
        vault.revokeRole(vault.VAULT_ADMIN_ROLE(), deployer);
        vm.stopPrank();
        vm.startPrank(oracleMs);
        for (uint256 i = 0; i < oracles.length; i++) IOwnable2StepT(oracles[i]).acceptOwnership();
        vm.stopPrank();
    }
}

interface IOwnable2StepT {
    function owner() external view returns (address);
    function pendingOwner() external view returns (address);
    function transferOwnership(address newOwner) external;
    function acceptOwnership() external;
}
