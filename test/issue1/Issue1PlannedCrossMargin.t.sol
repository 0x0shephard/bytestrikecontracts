// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// Fixture: the thread PoC test/cyfrin-pocs/PlannedCrossMarginInsurance.t.sol (issue 1, Solace comment
// of 2026-12-02), unchanged except for the contract names, the
// registry wiring the current head requires (marketRegistry.setClearingHouse, CuOracle.setMarketRegistry) and the final test, which now asserts the
// outcome under the issue 1 redesign (consult section 4, replay cases 5 and 16).

import {Test, console} from "forge-std/Test.sol";
import {MockERC20} from "../../script/MockERC20.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {CuOracle} from "../../src/Oracle/CuOracle.sol";
import {CuOracleAdapter} from "../../src/Oracle/CuOracleAdapter.sol";
import {CollateralVault} from "../../src/CollateralVault.sol";
import {MarketRegistry} from "../../src/MarketRegistry.sol";
import {ClearingHouse} from "../../src/ClearingHouse.sol";
import {ClearingHouseFunding} from "../../src/ClearingHouseFunding.sol";
import {ClearingHouseLogic} from "../../src/ClearingHouseLogic.sol";
import {vAMM} from "../../src/vAMM.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {InsuranceFund} from "../../src/InsuranceFund.sol";
import {IMarketRegistry} from "../../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../../src/Interfaces/ICollateralVault.sol";
import {IClearingHouse} from "../../src/Interfaces/IClearingHouse.sol";
import {IOracle} from "../../src/Interfaces/IOracle.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @title BaseTest
/// @notice Base test contract with common setup and helper functions
/// @dev All test contracts should inherit from this
abstract contract Issue1PlannedBase is Test {
    // Contracts
    MockERC20 public usdc;
    MockERC20 public weth;
    MockOracle public quoteOracle;
    CuOracle public cuA;
    CuOracleAdapter public oracle;
    CollateralVault public vault;
    MarketRegistry public marketRegistry;
    ClearingHouse public clearingHouse;
    vAMM public vamm;
    FeeRouter public feeRouter;
    InsuranceFund public insuranceFund;

    // Test accounts
    address public admin;
    address public treasury;
    address public alice;
    address public bob;
    address public liquidator;

    // Market configuration
    bytes32 public constant ETH_PERP = keccak256("ETH-PERP");
    uint256 public constant INITIAL_ETH_PRICE = 2000 * 1e18; // $2000
    uint256 public constant INITIAL_BASE_RESERVE = 1000 * 1e18; // 1000 ETH
    uint128 public constant LIQUIDITY_INDEX = 1e24;

    // Fee configuration
    uint16 public constant TRADE_FEE_BPS = 10; // 0.1% market fee, routed to FeeRouter
    uint16 public constant VAMM_FEE_BPS = 0; // vAMM swap fee is fixed at 0 (audit finding 16)
    uint256 public constant FUNDING_MAX_BPS_PER_HOUR = 100; // 1%
    uint256 public constant FUNDING_K = 1e18;
    uint16 public constant FEE_TO_INSURANCE_BPS = 5000; // 50%

    // Risk parameters
    uint256 public constant IMR_BPS = 1000; // 10%
    uint256 public constant MMR_BPS = 500; // 5%
    uint256 public constant LIQUIDATION_PENALTY_BPS = 200; // 2% (mmr - penalty = 3%)
    uint256 public constant PENALTY_CAP = 10000 * 1e18; // 10k quote value, expressed in x18 units
    uint256 public constant MAX_POSITION_SIZE = 0; // unlimited
    uint256 public constant MIN_POSITION_SIZE = 0; // no minimum

    // Helper constants
    uint256 public constant USDC_UNIT = 1e6; // Native quote units
    uint256 public constant ETH_UNIT = 1e18;
    uint256 public constant PRICE_PRECISION = 1e18;

    function setUp() public virtual {
        // Setup test accounts
        admin = makeAddr("admin");
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        liquidator = makeAddr("liquidator");

        vm.startPrank(admin);

        // 1. Deploy tokens and oracle
        usdc = new MockERC20("USD Coin", "USDC", 6); // Planned six-decimal USDC
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        quoteOracle = new MockOracle(1e18, 18);
        quoteOracle.setSymbolPrice("USDC", 1e18);
        cuA = new CuOracle(admin, 1);
        cuA.registerAsset(ETH_PERP);
        // the price paths here step up to 3% at a time (the default band is 1%)
        cuA.updateMaxPriceMoveBps(300);
        bytes32 initialNonce = bytes32(uint256(1));
        cuA.commitPrice(ETH_PERP, keccak256(abi.encodePacked(INITIAL_ETH_PRICE, initialNonce)));
        vm.warp(block.timestamp + 1);
        cuA.updatePrices(ETH_PERP, INITIAL_ETH_PRICE, initialNonce);
        oracle = new CuOracleAdapter(address(cuA), ETH_PERP, 0);

        // 2. Deploy core infrastructure
        vault = new CollateralVault();
        vault.setOracle(address(quoteOracle));

        marketRegistry = new MarketRegistry();
        cuA.setMarketRegistry(address(marketRegistry));

        // Deploy ClearingHouse with proxy
        ClearingHouseLogic chLogic = new ClearingHouseLogic();
        ClearingHouse clearingHouseImpl = new ClearingHouse(address(chLogic), address(new ClearingHouseFunding()));
        bytes memory clearingHouseInitData = abi.encodeWithSelector(
            ClearingHouse.initialize.selector,
            address(vault),
            address(marketRegistry),
            admin
        );
        ERC1967Proxy clearingHouseProxy = new ERC1967Proxy(
            address(clearingHouseImpl),
            clearingHouseInitData
        );
        clearingHouse = ClearingHouse(address(clearingHouseProxy));

        // 3. Deploy vAMM with proxy
        vAMM vammImpl = new vAMM();
        bytes memory vammInitData = abi.encodeWithSelector(
            vAMM.initialize.selector,
            address(clearingHouse),
            address(oracle),
            INITIAL_ETH_PRICE,
            INITIAL_BASE_RESERVE,
            LIQUIDITY_INDEX,
            VAMM_FEE_BPS,
            FUNDING_MAX_BPS_PER_HOUR,
            FUNDING_K
        );
        ERC1967Proxy vammProxy = new ERC1967Proxy(address(vammImpl), vammInitData);
        vamm = vAMM(address(vammProxy));

        // 4. Deploy fee infrastructure
        insuranceFund = new InsuranceFund(address(usdc), address(clearingHouse));

        feeRouter = new FeeRouter(
            address(usdc),
            address(insuranceFund),
            treasury,
            address(clearingHouse),
            FEE_TO_INSURANCE_BPS,
            3000
        );

        // 5. Wire contracts
        insuranceFund.setFeeRouter(address(feeRouter), true);
        insuranceFund.setAuthorized(address(clearingHouse), true);
        vault.setClearinghouse(address(clearingHouse));
        marketRegistry.setClearingHouse(address(clearingHouse));
        vamm.setRegistry(address(marketRegistry));

        // 6. Register collateral
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc),
                baseUnit: 1e6, // Planned six-decimal USDC
                haircutBps: 100,
                liqIncentiveBps: 500,
                cap: 10_000_000e6,
                accountCap: 1_000_000e6,
                enabled: true,
                depositPaused: false,
                withdrawPaused: false,
                oracleSymbol: "USDC"
            })
        );

        // 7. Register market
        marketRegistry.grantRole(marketRegistry.MARKET_ADMIN_ROLE(), admin);

        IMarketRegistry.AddMarketConfig memory marketConfig = IMarketRegistry.AddMarketConfig({
            marketId: ETH_PERP,
            vamm: address(vamm),
            oracle: address(oracle),
            baseAsset: address(weth),
            quoteToken: address(usdc),
            baseUnit: 1e18,
            feeBps: TRADE_FEE_BPS,
            feeRouter: address(feeRouter),
            insuranceFund: address(insuranceFund)
        });
        marketRegistry.addMarket(marketConfig);

        // 8. Set risk parameters
        clearingHouse.setRiskParams(
            ETH_PERP,
            IMR_BPS,
            MMR_BPS,
            LIQUIDATION_PENALTY_BPS,
            PENALTY_CAP,
            MAX_POSITION_SIZE,
            MIN_POSITION_SIZE
        );

        // 9. Setup liquidator
        clearingHouse.setWhitelistedLiquidator(liquidator, true);

        // 10. Fund insurance fund (use donate so _totalReceived is tracked)
        usdc.mint(admin, 100000 * USDC_UNIT);
        usdc.approve(address(insuranceFund), 100000 * USDC_UNIT);
        insuranceFund.donate(100000 * USDC_UNIT);

        vm.stopPrank();
    }

    // ============ Helper Functions ============

    /// @notice Fund a user with USDC
    function fundUser(address user, uint256 usdcAmount) public {
        usdc.mint(user, usdcAmount);
    }

    /// @notice Fund user and deposit into ClearingHouse
    function fundAndDeposit(address user, uint256 usdcAmount) public {
        fundUser(user, usdcAmount);

        vm.startPrank(user);
        usdc.approve(address(vault), usdcAmount);
        clearingHouse.deposit(address(usdc), usdcAmount);
        vm.stopPrank();
    }

    /// @notice Adds up to `amount` of the user's free collateral to its open position in `marketId`
    function _topUpMargin(address user, bytes32 marketId, uint256 amount) internal {
        if (clearingHouse.getPosition(user, marketId).size == 0) return;
        uint256 reserved = clearingHouse._totalReservedMargin(user);
        uint256 balance = getCollateralBalance(user);
        uint256 free = balance > reserved ? balance - reserved : 0;
        if (amount > free) amount = free;
        if (amount == 0) return;
        vm.prank(user);
        clearingHouse.addMargin(marketId, amount);
    }

    /// @notice Opens a position and adds up to `margin` of free collateral on top of the IMR it reserves
    /// @dev addMargin needs an open position. When the open alone would be immediately liquidatable
    ///      (price impact beyond the IMR buffer), a 0.1% slice is opened first, the margin is added
    ///      to it, and the rest of the size is opened on top
    function openWithMargin(
        address user,
        bytes32 marketId,
        bool isLong,
        uint128 size,
        uint256 amountLimit,
        uint256 margin
    ) public {
        vm.prank(user);
        try clearingHouse.openPosition(marketId, isLong, size, amountLimit, block.timestamp) {
            _topUpMargin(user, marketId, margin);
        } catch (bytes memory err) {
            if (margin == 0 || bytes4(err) != ClearingHouse.ImmediatelyLiquidatable.selector) {
                assembly { revert(add(err, 32), mload(err)) }
            }
            uint128 seed = size / 1000;
            if (seed == 0) seed = 1;
            vm.prank(user);
            clearingHouse.openPosition(marketId, isLong, seed, 0, block.timestamp);
            _topUpMargin(user, marketId, margin);
            vm.prank(user);
            clearingHouse.openPosition(marketId, isLong, size - seed, amountLimit, block.timestamp);
        }
    }

    /// @dev Margin the helpers add on top of the IMR: IMR + fees with a 10% buffer for price impact,
    ///      capped at the user's collateral when a test wants a risky position
    function _helperMargin(address user, uint128 size) internal view returns (uint256) {
        uint256 estimatedNotional = (uint256(size) * getMarkPrice()) / 1e18;
        uint256 requiredIMR = (estimatedNotional * IMR_BPS) / 10000;
        uint256 estimatedFees = (estimatedNotional * TRADE_FEE_BPS) / 10000;
        uint256 requiredMargin = ((requiredIMR + estimatedFees) * 110) / 100;
        uint256 availableCollateral = getCollateralBalance(user);
        return requiredMargin > availableCollateral ? availableCollateral : requiredMargin;
    }

    /// @notice Open a long position for a user
    function openLongPosition(
        address user,
        uint128 size,
        uint256 amountLimit
    ) public {
        openWithMargin(user, ETH_PERP, true, size, amountLimit, _helperMargin(user, size));
    }

    /// @notice Open a short position for a user
    function openShortPosition(
        address user,
        uint128 size,
        uint256 amountLimit
    ) public {
        openWithMargin(user, ETH_PERP, false, size, amountLimit, _helperMargin(user, size));
    }

    /// @notice Liquidates `user`'s position in `marketId` until it is closed or no longer
    ///         liquidatable, returning the number of liquidation calls
    /// @dev A liquidation fills at most the size that keeps its average price within
    ///      mmrBps - liquidationPenaltyBps of the index (findings 1 + 4), so between calls `restorer`
    ///      trades the vAMM mark back to the index, as an arbitrageur would. The restoring trades run
    ///      with the market fee at 0, so they move no tokens and leave fee and insurance balances as
    ///      they were
    function liquidateFully(address user, bytes32 marketId, address restorer) public returns (uint256 calls) {
        IMarketRegistry.Market memory m = marketRegistry.getMarket(marketId);
        for (; calls < 100; ) {
            int256 s = clearingHouse.getPosition(user, marketId).size;
            if (s == 0 || (calls > 0 && !clearingHouse.isLiquidatable(user, marketId))) return calls;
            vm.prank(liquidator);
            clearingHouse.liquidate(user, marketId, uint128(uint256(s > 0 ? s : -s)), 0);
            calls++;
            if (clearingHouse.getPosition(user, marketId).size == 0) return calls;
            (uint256 x, uint256 y) = vAMM(m.vamm).getReserves();
            uint256 xTarget = _sqrtBase((x * y / IOracle(m.oracle).getPrice()) * 1e18);
            if (xTarget == x) continue;
            _setMarketFee(marketId, m, 0);
            vm.prank(restorer);
            clearingHouse.openPosition(marketId, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0, block.timestamp);
            _setMarketFee(marketId, m, m.feeBps);
        }
        revert("liquidateFully: not closed");
    }

    function _setMarketFee(bytes32 marketId, IMarketRegistry.Market memory m, uint16 feeBps) internal {
        if (m.feeBps == 0) return;
        vm.startPrank(admin);
        marketRegistry.grantRole(marketRegistry.PARAM_ADMIN_ROLE(), admin);
        marketRegistry.setMarketParams(marketId, feeBps, m.feeRouter, m.insuranceFund);
        vm.stopPrank();
    }

    function _sqrtBase(uint256 a) internal pure returns (uint256 r) {
        if (a == 0) return 0;
        r = a;
        uint256 k = a / 2 + 1;
        while (k < r) {
            r = k;
            k = (a / k + k) / 2;
        }
    }

    /// @notice Close a position for a user
    function closePosition(
        address user,
        uint128 size,
        uint256 amountLimit
    ) public {
        vm.prank(user);
        clearingHouse.closePosition(ETH_PERP, size, amountLimit, block.timestamp);
    }

    /// @notice Update oracle price
    function setOraclePrice(uint256 newPrice) public {
        bytes32 nonce = bytes32(uint256(newPrice));
        vm.prank(admin);
        cuA.commitPrice(ETH_PERP, keccak256(abi.encodePacked(newPrice, nonce)));
        vm.warp(block.timestamp + 1);
        vm.prank(admin);
        cuA.updatePrices(ETH_PERP, newPrice, nonce);
    }

    /// @notice Sets the vAMM reserve floors directly in storage
    /// @dev setMinReserves only accepts floors up to vAMM.MAX_FLOOR_BPS of the live reserve (finding 27);
    ///      tests of the floor clamp itself need a floor just under the reserve, so they write it here
    function forceMinReserves(uint256 minBase, uint256 minQuote) public {
        vm.store(address(vamm), bytes32(uint256(8)), bytes32(minBase)); // vAMM.minReserveBase
        vm.store(address(vamm), bytes32(uint256(9)), bytes32(minQuote)); // vAMM.minReserveQuote
        require(vamm.minReserveBase() == minBase && vamm.minReserveQuote() == minQuote, "vAMM floor slots moved");
    }

    /// @notice Get user's position
    function getPosition(address user) public view returns (IClearingHouse.PositionView memory) {
        return clearingHouse.getPosition(user, ETH_PERP);
    }

    /// @notice Get user's collateral balance
    function getCollateralBalance(address user) public view returns (uint256) {
        return vault.balanceOf(user, address(usdc));
    }

    /// @notice Get user's margin for a market
    function getMargin(address user) public view returns (uint256) {
        IClearingHouse.PositionView memory pos = getPosition(user);
        return pos.margin;
    }

    /// @notice Get mark price from vAMM
    function getMarkPrice() public view returns (uint256) {
        return vamm.getMarkPrice();
    }

    /// @notice Get notional value of position
    function getNotional(address user) public view returns (uint256) {
        return clearingHouse.getNotional(user, ETH_PERP);
    }

    /// @notice Get margin ratio
    function getMarginRatio(address user) public view returns (uint256) {
        return clearingHouse.getMarginRatio(user, ETH_PERP);
    }

    /// @notice Check if position is liquidatable
    function isLiquidatable(address user) public view returns (bool) {
        return clearingHouse.isLiquidatable(user, ETH_PERP);
    }

    /// @notice Calculate required initial margin
    function calculateInitialMargin(uint256 notional) public pure returns (uint256) {
        return (notional * IMR_BPS) / 10000;
    }

    /// @notice Calculate required maintenance margin
    function calculateMaintenanceMargin(uint256 notional) public pure returns (uint256) {
        return (notional * MMR_BPS) / 10000;
    }

    /// @notice Settle funding for a user
    function settleFunding(address user) public {
        clearingHouse.settleFunding(ETH_PERP, user);
    }

    /// @notice Skip time forward
    function skipTime(uint256 seconds_) public {
        vm.warp(block.timestamp + seconds_);
    }

    /// @notice Skip blocks forward
    function skipBlocks(uint256 blocks_) public {
        vm.roll(block.number + blocks_);
    }

    /// @notice Helper to express position sizes in whole ETH units
    /// @dev Multiplies the desired ETH amount by 1e18 and casts to uint128 with overflow protection
    function ethQty(uint256 amount) internal pure returns (uint128) {
        if (amount == 0) {
            return 0;
        }

        uint256 value = amount * ETH_UNIT;
        require(value / amount == ETH_UNIT, "ethQty overflow");
        require(value <= type(uint128).max, "ethQty too large");
        return uint128(value);
    }

    /// @notice Get vAMM reserves
    function getReserves() public view returns (uint256 baseReserve, uint256 quoteReserve) {
        return vamm.getReserves();
    }

    /// @notice Get cumulative funding pay index (long side)
    function getCumulativeFunding() public view returns (uint256) {
        return vamm.cumulativeLongPayPerUnitX18();
    }

    /// @notice Assert position size
    function assertPositionSize(address user, int256 expectedSize) public {
        IClearingHouse.PositionView memory pos = getPosition(user);
        assertEq(pos.size, expectedSize, "Position size mismatch");
    }

    /// @notice Assert position is approximately equal (within 1%)
    function assertApproxEqRelPosition(address user, int256 expectedSize, uint256 maxPercentDelta) public {
        IClearingHouse.PositionView memory pos = getPosition(user);
        assertApproxEqRel(
            uint256(pos.size > 0 ? pos.size : -pos.size),
            uint256(expectedSize > 0 ? expectedSize : -expectedSize),
            maxPercentDelta,
            "Position size not within tolerance"
        );
    }

    /// @notice Log position info (useful for debugging)
    function logPosition(address user, string memory label) public view {
        IClearingHouse.PositionView memory pos = getPosition(user);
        console.log("=== Position:", label, "===");
        console.log("User:", user);
        console.logInt(pos.size);
        console.log("Margin:", pos.margin);
        console.log("Entry Price:", pos.entryPriceX18);
        console.log("LastFundingPayIndex:", pos.lastFundingPayIndex);
        console.log("LastFundingReceiveIndex:", pos.lastFundingReceiveIndex);
        console.logInt(pos.realizedPnL);
        console.log("Notional:", getNotional(user));
        console.log("Margin Ratio:", getMarginRatio(user));
        console.log("===================");
    }
}

contract Issue1PlannedCrossMarginTest is Issue1PlannedBase {
    address internal charlie;
    struct Result {
        uint256 fundPaid;
        uint256 fundBalance;
        uint256 aliceFinal;
        uint256 deficit;
        uint256 badDebt;
        uint256 keeperWallet;
        uint256 keeperVault;
        uint256 routerVault;
        uint256 routerWallet;
        uint256 bobVault;
        uint256 charlieVault;
        uint256 surplus;
        int256 bobSizeA;
        int256 bobSizeB;
        int256 realizedA;
        int256 realizedB;
    }
    bytes32 internal constant MARKET_B = keccak256("H100-PERP");
    bytes32 internal constant ASSET_B = keccak256("H100");
    uint128 internal constant SIZE_A = 1e18;
    uint128 internal constant SIZE_B = 800e18;
    uint128 internal constant SIZE_C = 3_000e18;
    uint256 internal constant LOW_A = 1_000e18;
    uint256 internal constant HIGH_B = 43466e14;
    uint256 internal constant INITIAL_B_PRICE = 422e16;

    CuOracle internal cuB;
    CuOracleAdapter internal oracleB;
    MockERC20 internal gpu;
    address internal publisher;
    vAMM internal vammB;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        publisher = makeAddr("publisher");
        gpu = new MockERC20("H100 GPU", "H100", 18);
        cuB = new CuOracle(admin, 1);
        cuB.registerAsset(ASSET_B);
        cuB.updateMaxPriceMoveBps(300);
        cuB.setMarketRegistry(address(marketRegistry));
        cuB.grantRole(publisher);
        bytes32 initialNonce = bytes32(uint256(1));
        cuB.commitPrice(ASSET_B, keccak256(abi.encodePacked(INITIAL_B_PRICE, initialNonce)));
        vm.warp(block.timestamp + 1);
        cuB.updatePrices(ASSET_B, INITIAL_B_PRICE, initialNonce);
        oracleB = new CuOracleAdapter(address(cuB), ASSET_B, 12 hours);
        bytes memory init = abi.encodeCall(
            vAMM.initialize,
            (
                address(clearingHouse), address(oracleB), INITIAL_B_PRICE, 10_000e18,
                LIQUIDITY_INDEX, VAMM_FEE_BPS, FUNDING_MAX_BPS_PER_HOUR, FUNDING_K
            )
        );
        vammB = vAMM(address(new ERC1967Proxy(address(new vAMM()), init)));
        vammB.setRegistry(address(marketRegistry));
        marketRegistry.addMarket(IMarketRegistry.AddMarketConfig({
            marketId: MARKET_B, vamm: address(vammB), oracle: address(oracleB),
            baseAsset: address(gpu), quoteToken: address(usdc), baseUnit: 1e18,
            feeBps: 20, feeRouter: address(feeRouter),
            insuranceFund: address(insuranceFund)
        }));
        clearingHouse.setRiskParams(
            MARKET_B, IMR_BPS, MMR_BPS, LIQUIDATION_PENALTY_BPS,
            PENALTY_CAP, MAX_POSITION_SIZE, MIN_POSITION_SIZE
        );
        vm.stopPrank();

        fundAndDeposit(alice, 600e6);
        fundAndDeposit(bob, 900_000e6);
        charlie = makeAddr("charlie");
        fundAndDeposit(charlie, 200_000e6);
        vm.prank(charlie);
        clearingHouse.openPosition(MARKET_B, false, SIZE_C, 0, block.timestamp);
        vm.startPrank(alice);
        clearingHouse.openPosition(ETH_PERP, true, SIZE_A, 0, block.timestamp);
        clearingHouse.openPosition(MARKET_B, true, SIZE_B, 0, block.timestamp);
        vm.stopPrank();

        bytes32 publisherNonce = bytes32(uint256(2));
        vm.prank(publisher);
        cuB.commitPrice(ASSET_B, keccak256(abi.encodePacked(HIGH_B, publisherNonce)));
        vm.warp(block.timestamp + 1);
        vm.prank(publisher);
        cuB.updatePrices(ASSET_B, HIGH_B, publisherNonce);
        assertEq(cuB.getLatestPrice(ASSET_B).price, HIGH_B, "publisher reveal");
        _moveMark(MARKET_B, HIGH_B);
        assertFalse(clearingHouse.isLiquidatable(alice, ETH_PERP), "A already liquidatable");
        assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B liquidatable");
    }

    function _moveMark(bytes32 marketId, uint256 target) internal {
        vAMM amm = marketId == ETH_PERP ? vamm : vammB;
        (uint256 x, uint256 y) = amm.getReserves();
        uint256 xTarget = _sqrtBase((x * y / target) * 1e18);
        if (xTarget == x) return;
        vm.prank(bob);
        clearingHouse.openPosition(marketId, xTarget < x, uint128(xTarget < x ? x - xTarget : xTarget - x), 0, block.timestamp);
    }

    function _liquidateNoAdmin() internal returns (uint256 calls) {
        for (; calls < 100; ++calls) {
            int256 size = clearingHouse.getPosition(alice, ETH_PERP).size;
            if (size == 0 || (calls > 0 && !clearingHouse.isLiquidatable(alice, ETH_PERP))) return calls;
            vm.prank(liquidator);
            clearingHouse.liquidate(alice, ETH_PERP, uint128(uint256(size > 0 ? size : -size)), 0);
            if (clearingHouse.getPosition(alice, ETH_PERP).size == 0) return calls + 1;
            _moveMark(ETH_PERP, LOW_A);
        }
        revert("not closed");
    }

    function _logBalances(string memory phase) internal {
        emit log_string(phase);
        emit log_named_decimal_uint("alice wallet", usdc.balanceOf(alice), 6);
        emit log_named_decimal_uint("alice vault", getCollateralBalance(alice), 6);
        emit log_named_decimal_uint("bob wallet", usdc.balanceOf(bob), 6);
        emit log_named_decimal_uint("bob vault", getCollateralBalance(bob), 6);
        emit log_named_decimal_uint("charlie vault", getCollateralBalance(charlie), 6);
        emit log_named_decimal_uint("keeper wallet", usdc.balanceOf(liquidator), 6);
        emit log_named_decimal_uint("keeper vault", getCollateralBalance(liquidator), 6);
        emit log_named_decimal_uint("treasury wallet", usdc.balanceOf(treasury), 6);
        emit log_named_decimal_uint("router wallet", usdc.balanceOf(address(feeRouter)), 6);
        emit log_named_decimal_uint("router vault", getCollateralBalance(address(feeRouter)), 6);
        emit log_named_decimal_uint("fund tokens", usdc.balanceOf(address(insuranceFund)), 6);
        emit log_named_decimal_uint("fund totalReceived", insuranceFund.totalReceived(), 6);
        emit log_named_decimal_uint("fund totalPaid", insuranceFund.totalPaid(), 6);
        emit log_named_decimal_uint("vault tokens", usdc.balanceOf(address(vault)), 6);
        emit log_named_decimal_uint("bad debt", clearingHouse.totalBadDebt(), 6);
    }

    function _settleCharlie() internal {
        vm.prank(charlie);
        clearingHouse.closePosition(MARKET_B, SIZE_C, 0, block.timestamp);
    }

    function _finish(bool profitFirst) internal returns (Result memory r) {
        uint256 paidBefore = insuranceFund.totalPaid();
        _logBalances(profitFirst ? "baseline start" : "attack start");
        if (profitFirst) {
            // Feasible baseline: close B before A's independent index falls. The B fill
            // and the later A liquidation are identical to the losing-first branch
            vm.prank(alice);
            clearingHouse.closePosition(MARKET_B, SIZE_B, 0, block.timestamp);
            _logBalances("after early B close");
        }
        // The CuOracle owner is permitted to publish an honestly observed gap in one reveal
        setOraclePrice(LOW_A);
        _moveMark(ETH_PERP, LOW_A);
        assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "A not liquidatable");
        if (!profitFirst) {
            vm.prank(alice);
            vm.expectRevert(ClearingHouse.HasLiquidatablePosition.selector);
            clearingHouse.closePosition(MARKET_B, SIZE_B, 0, block.timestamp);
        }

        _logBalances("before A liquidation");
        _liquidateNoAdmin();
        _logBalances("after A liquidation");
        assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A remains");
        if (!profitFirst) {
            assertFalse(clearingHouse.isLiquidatable(alice, MARKET_B), "B became liquidatable");
            vm.prank(alice);
            clearingHouse.closePosition(MARKET_B, SIZE_B, 0, block.timestamp);
            _logBalances("after late B close");
        }
        _settleCharlie();
        _logBalances("after Charlie settlement");
        r.fundPaid = insuranceFund.totalPaid() - paidBefore;
        r.fundBalance = usdc.balanceOf(address(insuranceFund));
        r.aliceFinal = getCollateralBalance(alice);
        r.badDebt = clearingHouse.totalBadDebt();
        r.keeperWallet = usdc.balanceOf(liquidator);
        r.keeperVault = getCollateralBalance(liquidator);
        r.routerVault = getCollateralBalance(address(feeRouter));
        r.routerWallet = usdc.balanceOf(address(feeRouter));
        r.bobVault = getCollateralBalance(bob);
        r.charlieVault = getCollateralBalance(charlie);
        r.bobSizeA = clearingHouse.getPosition(bob, ETH_PERP).size;
        r.bobSizeB = clearingHouse.getPosition(bob, MARKET_B).size;
        r.realizedA = clearingHouse.getPosition(alice, ETH_PERP).realizedPnL;
        r.realizedB = clearingHouse.getPosition(alice, MARKET_B).realizedPnL;
        uint256 vaultBal = usdc.balanceOf(address(vault));
        uint256 balances = getCollateralBalance(alice) + getCollateralBalance(bob) + getCollateralBalance(charlie)
            + getCollateralBalance(liquidator) + getCollateralBalance(address(feeRouter))
            + getCollateralBalance(address(clearingHouse));
        r.deficit = balances > vaultBal ? balances - vaultBal : 0;
        r.surplus = vaultBal > balances ? vaultBal - balances : 0;
        if (r.aliceFinal > 0) {
            vm.prank(alice);
            clearingHouse.withdraw(address(usdc), r.aliceFinal);
        }
        _logBalances("after Alice withdrawal");
        assertEq(usdc.balanceOf(alice), r.aliceFinal, "withdraw amount");
    }

    function _stats() internal view returns (uint256 ins, uint256 soc, uint256 unc) {
        (ins,, soc, unc,) = clearingHouse.shortfallStats(address(usdc));
    }

    /// @notice Replay 5 / defect 5 (PlannedCrossMarginInsurance): the loss-first liquidation of A
    ///         succeeds; no debt exists afterwards (there is no debt state); Alice closes B freely; the
    ///         fund pays exactly A's shortfall beyond Alice's whole balance, never a keeper; the vault
    ///         stays fully backed. The extra value Alice keeps versus closing B first is the accepted
    ///         outcome of the design (consult section 2, defect 5), bounded by the fund's payment.
    function test_Case05_Defect05_LossFirstLiquidationAccepted() public {
        uint256 snapshot = vm.snapshotState();
        Result memory attack = _finish(false);
        (uint256 ins, uint256 soc, uint256 unc) = _stats();
        assertGt(attack.fundPaid, 0, "A left no shortfall");
        assertEq(attack.fundPaid, ins, "fund paid beyond the shortfall (e.g. a keeper)");
        assertEq(soc + unc, 0, "shortfall passed to depositors with a funded fund");
        assertEq(attack.badDebt, 0, "bad debt with a funded fund");
        assertEq(attack.deficit, 0, "attack vault underbacked");
        assertEq(clearingHouse.getPosition(alice, MARKET_B).size, 0, "B not closed");

        vm.revertToState(snapshot);
        Result memory baseline = _finish(true);
        assertEq(baseline.deficit, 0, "baseline vault underbacked");
        assertEq(attack.realizedA, baseline.realizedA, "A fill changed");
        assertEq(attack.realizedB, baseline.realizedB, "B fill changed");
        emit log_named_uint("attack fund paid", attack.fundPaid);
        emit log_named_uint("baseline fund paid", baseline.fundPaid);
        emit log_named_uint("attack alice withdraw", attack.aliceFinal);
        emit log_named_uint("baseline alice withdraw", baseline.aliceFinal);
        // the order-dependent gain is the fund's payment plus the penalty Alice no longer had to pay
        uint256 basePenalties = baseline.keeperVault + baseline.keeperWallet + baseline.routerVault + baseline.routerWallet;
        assertLe(attack.aliceFinal, baseline.aliceFinal + attack.fundPaid + basePenalties, "gain beyond the fund's payment");
    }

    /// @notice Replay 16: the quote token at 0.80 and at 1.20 (six decimals) during a liquidation with
    ///         a shortfall: the shortfall is covered in token units, the vault stays backed.
    function test_Case16_QuotePriceDuringShortfall() public {
        uint256[2] memory prices = [uint256(0.8e18), uint256(1.2e18)];
        for (uint256 k; k < 2; k++) {
            uint256 snap = vm.snapshotState();
            quoteOracle.setSymbolPrice("USDC", prices[k]);
            uint256 paidBefore = insuranceFund.totalPaid();
            setOraclePrice(LOW_A);
            _moveMark(ETH_PERP, LOW_A);
            assertTrue(clearingHouse.isLiquidatable(alice, ETH_PERP), "A not liquidatable");
            _liquidateNoAdmin();
            assertEq(clearingHouse.getPosition(alice, ETH_PERP).size, 0, "A remains");
            (uint256 ins, uint256 soc, uint256 unc) = _stats();
            assertEq(insuranceFund.totalPaid() - paidBefore, ins, "fund paid beyond the shortfall");
            assertGt(ins + soc + unc, 0, "no shortfall");
            assertEq(unc, 0, "uncovered");
            if (clearingHouse.isLiquidatable(alice, MARKET_B)) {
                for (uint256 i; i < 20 && clearingHouse.getPosition(alice, MARKET_B).size != 0; i++) {
                    uint128 s = uint128(uint256(clearingHouse.getPosition(alice, MARKET_B).size));
                    vm.prank(liquidator);
                    clearingHouse.liquidate(alice, MARKET_B, s, 0);
                    if (clearingHouse.getPosition(alice, MARKET_B).size != 0) _moveMark(MARKET_B, HIGH_B);
                }
            } else {
                vm.prank(alice);
                clearingHouse.closePosition(MARKET_B, SIZE_B, 0, block.timestamp);
            }
            _settleCharlie();
            uint256 vaultBal = usdc.balanceOf(address(vault));
            uint256 balances = vault.totalBalances(address(usdc));
            uint256 owed = balances + clearingHouse.fundingPot(ETH_PERP) + clearingHouse.fundingPot(MARKET_B)
                + clearingHouse.fundingSurplus(ETH_PERP) + clearingHouse.fundingSurplus(MARKET_B);
            emit log_named_uint("quote price", prices[k]);
            emit log_named_int("tokens - owed", int256(vaultBal) - int256(owed));
            assertGe(vaultBal + 10, owed, "vault underbacked");
            vm.revertToState(snap);
        }
    }
}
