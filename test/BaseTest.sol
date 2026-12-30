// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console} from "forge-std/Test.sol";
import {MockERC20} from "../script/MockERC20.sol";
import {MockOracle} from "./mocks/MockOracle.sol";
import {CollateralVault} from "../src/CollateralVault.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {ClearingHouse} from "../src/ClearingHouse.sol";
import {ClearingHouseFunding} from "../src/ClearingHouseFunding.sol";
import {ClearingHouseLogic} from "../src/ClearingHouseLogic.sol";
import {vAMM} from "../src/vAMM.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {ICollateralVault} from "../src/Interfaces/ICollateralVault.sol";
import {IClearingHouse} from "../src/Interfaces/IClearingHouse.sol";
import {IOracle} from "../src/Interfaces/IOracle.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @title BaseTest
/// @notice Base test contract with common setup and helper functions
/// @dev All test contracts should inherit from this
abstract contract BaseTest is Test {
    // Contracts
    MockERC20 public usdc;
    MockERC20 public weth;
    MockOracle public oracle;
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
    uint256 public constant IMR_BPS = 500; // 5%
    uint256 public constant MMR_BPS = 250; // 2.5%
    uint256 public constant LIQUIDATION_PENALTY_BPS = 150; // 1.5% (mmr - penalty >= MIN_LIQUIDATION_BAND_BPS)
    uint256 public constant PENALTY_CAP = 10000 * 1e18; // 10k USDC
    uint256 public constant MAX_POSITION_SIZE = 0; // unlimited
    uint256 public constant MIN_POSITION_SIZE = 0; // no minimum

    // Helper constants
    uint256 public constant USDC_UNIT = 1e18; // Using 18 decimals for test USDC to match vAMM precision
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
        usdc = new MockERC20("USD Coin", "USDC", 18); // Using 18 decimals to match vAMM precision
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        oracle = new MockOracle(INITIAL_ETH_PRICE, 18);
        oracle.setSymbol("ETH");
        oracle.setSymbolPrice("USDC", 1e18);

        // 2. Deploy core infrastructure
        vault = new CollateralVault();
        vault.setOracle(address(oracle));

        marketRegistry = new MarketRegistry();
        // Index publishes notify the registry first, as the production oracles do
        oracle.setMarketRegistry(address(marketRegistry));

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
            FEE_TO_INSURANCE_BPS
        );

        // 5. Wire contracts
        insuranceFund.setFeeRouter(address(feeRouter), true);
        insuranceFund.setAuthorized(address(clearingHouse), true);
        vault.setClearinghouse(address(clearingHouse));
        vamm.setRegistry(address(marketRegistry));
        marketRegistry.setClearingHouse(address(clearingHouse));

        // 6. Register collateral
        vault.registerCollateral(
            ICollateralVault.CollateralConfig({
                token: address(usdc),
                baseUnit: 1e18, // Match 18-decimal test USDC
                haircutBps: 0,
                liqIncentiveBps: uint16(LIQUIDATION_PENALTY_BPS),
                cap: type(uint256).max,
                accountCap: type(uint256).max,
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

    /// @notice Sets what one USDC backs as margin to `priceX18`. Margin is valued at par less the
    ///         collateral haircut, whatever the quote price (audit finding 7), so a value below par
    ///         is set as the equivalent haircut, 1 - priceX18, with the price at par; a value at or
    ///         above par sets that price and clears the haircut. 0 sets the price to 0 (an outage)
    ///         and leaves the haircut.
    function setQuoteMarginValue(uint256 priceX18) public {
        if (priceX18 == 0) {
            oracle.setSymbolPrice("USDC", 0);
            return;
        }
        oracle.setSymbolPrice("USDC", priceX18 < 1e18 ? 1e18 : priceX18);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        cfg.haircutBps = priceX18 < 1e18 ? uint16((1e18 - priceX18) * 10_000 / 1e18) : 0;
        vm.prank(admin);
        vault.setCollateralParams(address(usdc), cfg);
    }

    /// @notice `margin` (a USDC position margin of `account`) as depositMargin leaves it before adding
    ///         the top-up: when the account's balance before the deposit, valued at par less the
    ///         haircut, is below its reserved margin, ClearingHouseLiquidation._rebaseMargins scales
    ///         every margin in the token down by that value over the reserved margin.
    function rebasedMargin(address account, uint256 margin, uint256 balanceBefore) public view returns (uint256) {
        uint256 reserved = clearingHouse._totalReservedMargin(account);
        ICollateralVault.CollateralConfig memory cfg = vault.getConfig(address(usdc));
        uint256 parValue = balanceBefore * 1e18 / cfg.baseUnit * (10_000 - cfg.haircutBps) / 10_000;
        return reserved == 0 || parValue >= reserved ? margin : margin * parValue / reserved;
    }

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

    /// @notice Adds up to `amount` of the user's free collateral to its open position in `marketId`.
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

    /// @notice Opens a position and adds up to `margin` of free collateral on top of the IMR it reserves.
    /// @dev addMargin needs an open position. When the open alone would be immediately liquidatable
    ///      (price impact beyond the IMR buffer), a 0.1% slice is opened first, the margin is added
    ///      to it, and the rest of the size is opened on top.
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
    ///      capped at the user's collateral when a test wants a risky position.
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
    ///         liquidatable, returning the number of liquidation calls.
    /// @dev A liquidation fills at most the size that keeps its average price within
    ///      mmrBps - liquidationPenaltyBps of the index (findings 1 + 4), so between calls `restorer`
    ///      trades the vAMM mark back to the index, as an arbitrageur would. The restoring trades run
    ///      with the market fee at 0, so they move no tokens and leave fee and insurance balances as
    ///      they were.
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
            vm.roll(vm.getBlockNumber() + 1);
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
        oracle.setPrice(newPrice);
    }

    /// @notice Sets the vAMM reserve floors directly in storage.
    /// @dev setMinReserves only accepts floors up to vAMM.MAX_FLOOR_BPS of the live reserve (finding 27);
    ///      tests of the floor clamp itself need a floor just under the reserve, so they write it here.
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

    /// @notice Helper to express position sizes in whole ETH units.
    /// @dev Multiplies the desired ETH amount by 1e18 and casts to uint128 with overflow protection.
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
