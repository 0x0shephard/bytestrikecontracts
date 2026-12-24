// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IVAMM} from "../src/Interfaces/IVAMM.sol";
import {IMarketRegistry} from "../src/Interfaces/IMarketRegistry.sol";
import {Calculations} from "../src/Libraries/Calculations.sol";
import {Vm} from "forge-std/Vm.sol";

/// @title SeedLimits
/// @notice Slippage limits for a market's seed trades, 10 bps (`SEED_SLIPPAGE_BPS`) around the
///         fee-adjusted fill expected at the vAMM's reserves when the script runs: ClearingHouse applies
///         a trade's limit to the quote plus the fee (buying base) or the quote less the fee (selling base).
/// @dev Batch seed scripts (`SeedMoreMarkets`, `CompleteSepoliaMarketsSeed`, `SeedB200ProviderMarkets`)
///      pause newly listed markets before seed trades (while their companion Phase A prep scripts
///      `CompleteSepoliaMarkets` and `DeployB200ProviderMarkets`, not `SeedMoreMarkets`, pause
///      already-existing unpaused markets) and unpause each paused market right before its seed
///      wallets trade; once unpaused (or on single-market listings left unpaused after price
///      revelation), the market is open to allowlisted traders once risk params are configured (or to
///      everyone when the allowlist is not enforced; existing holders retain the quote-token deposit
///      exception) while the seed wallets trade in separate transactions. Note that
///      `SeedB200ProviderMarkets` and `SeedSepoliaMarketFreshByIndex` derive seed wallet private keys
///      from `SEED_WALLET_SALT`, falling back to `NONCE_BASE` if `SEED_WALLET_SALT` is unset — so both
///      `SEED_WALLET_SALT` and `NONCE_BASE` must be kept secret.
///      A limit far from the fee-adjusted expected fill lets anyone who trades ahead of a seed trade
///      make it fill at that limit and take the difference. A preceding trade that moves the fee-adjusted
///      fill beyond the 10-bps tolerance causes the seed trade to revert; fills within tolerance remain
///      executable. Read the limit right before each seed trade (after the previous one), since every
///      trade moves the reserves.
library SeedLimits {
    /// @notice Room left between the expected fill and the limit (0.1%).
    uint256 internal constant SEED_SLIPPAGE_BPS = 10;
    uint256 internal constant BPS = 10_000;
    /// @notice Default for how long after the script reads its limits a trade may still execute;
    ///         the DEADLINE_SECONDS environment variable overrides it.
    uint256 internal constant SEED_DEADLINE_SECONDS = 5 minutes;
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @notice The vAMM of a registered market.
    function vammOf(address registry, bytes32 marketId) internal view returns (address vamm) {
        vamm = IMarketRegistry(registry).getMarket(marketId).vamm;
        require(vamm != address(0), "SeedLimits: market not found");
    }

    /// @notice Deadline for a script's trade (every ClearingHouse.openPosition and closePosition takes
    ///         one): a trade included later than DEADLINE_SECONDS (default SEED_DEADLINE_SECONDS)
    ///         after the script ran reverts instead of executing against an index its limits were not
    ///         read at. block.timestamp is read when the script simulates, and the broadcast carries the
    ///         resulting constant, so the deadline is fixed off-chain; a contract computing it from
    ///         block.timestamp on-chain would get a deadline that never expires.
    function deadline() internal view returns (uint256) {
        return block.timestamp + VM.envOr("DEADLINE_SECONDS", SEED_DEADLINE_SECONDS);
    }

    /// @notice The trade fee rate of a registered market, in bps.
    function feeBpsOf(address registry, bytes32 marketId) internal view returns (uint256) {
        return IMarketRegistry(registry).getMarket(marketId).feeBps;
    }

    /// @notice Quote a long of `size` base pays at the vAMM's current reserves (vAMM fee is 0).
    function expectedLongQuoteIn(address vamm, uint128 size) internal view returns (uint256) {
        (uint256 x, uint256 y) = IVAMM(vamm).getReserves();
        require(size < x, "SeedLimits: size >= base reserve");
        return Calculations.mulDivRoundingUp(size, y, x - size);
    }

    /// @notice Quote a short of `size` base receives at the vAMM's current reserves (vAMM fee is 0).
    function expectedShortQuoteOut(address vamm, uint128 size) internal view returns (uint256) {
        (uint256 x, uint256 y) = IVAMM(vamm).getReserves();
        return Calculations.mulDiv(y, size, x + size);
    }

    /// @notice maxQuoteIn for a seed long: the expected fill plus the trade fee at `feeBps` (rounded up,
    ///         as ClearingHouse charges it), plus SEED_SLIPPAGE_BPS.
    function longMaxQuoteIn(address vamm, uint128 size, uint256 feeBps) internal view returns (uint256) {
        uint256 quote = expectedLongQuoteIn(vamm, size);
        quote += Calculations.mulDivRoundingUp(quote, feeBps, BPS);
        return Calculations.mulDiv(quote, BPS + SEED_SLIPPAGE_BPS, BPS);
    }

    /// @notice minQuoteOut for a seed short: the expected fill less the trade fee at `feeBps` (rounded
    ///         up), minus SEED_SLIPPAGE_BPS.
    function shortMinQuoteOut(address vamm, uint128 size, uint256 feeBps) internal view returns (uint256) {
        uint256 quote = expectedShortQuoteOut(vamm, size);
        quote -= Calculations.mulDivRoundingUp(quote, feeBps, BPS);
        return Calculations.mulDivRoundingUp(quote, BPS - SEED_SLIPPAGE_BPS, BPS);
    }
}
