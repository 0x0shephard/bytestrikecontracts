//SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/**
 * @title Calculations Library
 * @author Sheep
 * @notice A library for fixed-point arithmetic with 18 decimals of precision.
 * It helps prevent overflow/underflow and maintains precision for financial calculations.
 * All numbers are expected to be scaled by 10**18 (WAD).
 */
library Calculations {
    // The scaling factor for 18 decimal places (10^18).
    uint256 private constant WAD = 1e18;
    // The maximum value for a uint256.
    uint256 private constant MAX_UINT256 = type(uint256).max;

    /**
     * @notice Multiplies two WAD-precision numbers.
     * @dev Calculates (a * b) / 1e18.
     * @param a The first number, scaled by 1e18.
     * @param b The second number, scaled by 1e18.
     * @return The result, scaled by 1e18.
     */
    function mul(uint256 a, uint256 b) internal pure returns (uint256) {
        if (a == 0 || b == 0) {
            return 0;
        }
        // Check for overflow before multiplication.
        require(a <= MAX_UINT256 / b, "Calculations: mul overflow");
        return (a * b) / WAD;
    }

    /**
     * @notice Divides two WAD-precision numbers.
     * @dev Calculates (a * 1e18) / b.
     * @param a The numerator, scaled by 1e18.
     * @param b The denominator, scaled by 1e18.
     * @return The result, scaled by 1e18.
     */
    function div(uint256 a, uint256 b) internal pure returns (uint256) {
        require(b > 0, "Calculations: division by zero");
        // Check for overflow before scaling the numerator.
        require(a <= MAX_UINT256 / WAD, "Calculations: div overflow");
        return (a * WAD) / b;
    }

    /**
     * @notice Converts a standard integer to its WAD-precision representation.
     * @param a The integer to convert.
     * @return The WAD-precision number.
     */
    function toWad(uint256 a) internal pure returns (uint256) {
        require(a <= MAX_UINT256 / WAD, "Calculations: toWad overflow");
        return a * WAD;
    }

    /**
     * @notice Converts a WAD-precision number back to a standard integer.
     * @dev This will truncate any fractional part.
     * @param a The WAD-precision number to convert.
     * @return The standard integer.
     */
    function fromWad(uint256 a) internal pure returns (uint256) {
        return a / WAD;
    }

    /**
     * @notice Full precision multiply and divide: floor(a * b / denominator).
     * @dev Uses 512-bit intermediate representation to avoid overflow.
     */
    function mulDiv(
        uint256 a,
        uint256 b,
        uint256 denominator
    ) internal pure returns (uint256 result) {
        unchecked {
            uint256 prod0; // Least significant 256 bits of the product
            uint256 prod1; // Most significant 256 bits of the product
            assembly {
                let mm := mulmod(a, b, not(0))
                prod0 := mul(a, b)
                prod1 := sub(sub(mm, prod0), lt(mm, prod0))
            }
            if (prod1 == 0) {
                require(denominator > 0, "Calculations: div0");
                return prod0 / denominator;
            }
            require(denominator > prod1, "Calculations: overflow");
            uint256 remainder;
            assembly {
                remainder := mulmod(a, b, denominator)
            }
            return _div512(prod0, prod1, denominator, remainder);
        }
    }

    function _div512(uint256 prod0, uint256 prod1, uint256 denominator, uint256 remainder)
        private
        pure
        returns (uint256 result)
    {
        unchecked {
            assembly {
                prod1 := sub(prod1, gt(remainder, prod0))
                prod0 := sub(prod0, remainder)
            }
            uint256 twos = denominator & (~denominator + 1);
            assembly {
                denominator := div(denominator, twos)
                prod0 := div(prod0, twos)
                twos := add(div(sub(0, twos), twos), 1)
            }
            prod0 |= prod1 * twos;
            uint256 inv = (3 * denominator) ^ 2;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            return prod0 * inv;
        }
    }

    /**
     * @notice Full precision mulDiv with rounding up when there is a remainder.
     */
    function mulDivRoundingUp(
        uint256 a,
        uint256 b,
        uint256 denominator
    ) internal pure returns (uint256 result) {
        result = mulDiv(a, b, denominator);
        unchecked {
            if (mulmod(a, b, denominator) != 0) {
                require(result < type(uint256).max, "Calculations: overflow");
                result++;
            }
        }
    }

    /**
     * @notice The largest debit of at most `units` token units whose balance drop stays within
     *         `room`, and that drop, for a holder of `sh` shares at share index `idx` (1e27 = RAY).
     * @dev Mirrors CollateralVault._debit and _balanceOf: shares burned rounded up (at most all of
     *      them) and the balance read rounded down, so below RAY a debit of u units can lower the
     *      balance by u + 1. The drop of u - 1 units is at most u, so one step down always fits.
     */
    function fitDebit(uint256 sh, uint256 idx, uint256 units, uint256 room)
        internal
        pure
        returns (uint256 u, uint256 drop)
    {
        u = units < room ? units : room;
        if (u == 0) return (0, 0);
        uint256 bal = mulDiv(sh, idx, 1e27);
        drop = bal - _balanceAfterBurn(sh, idx, u);
        if (drop > room) drop = bal - _balanceAfterBurn(sh, idx, --u);
    }

    function _balanceAfterBurn(uint256 sh, uint256 idx, uint256 units) private pure returns (uint256) {
        uint256 burn = mulDivRoundingUp(units, 1e27, idx);
        return burn < sh ? mulDiv(sh - burn, idx, 1e27) : 0;
    }

    /**
     * @notice Signed PnL in 1e18 quote units for `qty` base units between `entryX18` and `pxX18`,
     *         computed via unsigned full-precision mulDiv with overflow check into int256.
     */
    function pnlX18(uint256 entryX18, uint256 pxX18, uint256 qty, bool isLong) internal pure returns (int256) {
        if (qty == 0) return 0;
        bool pos = isLong ? pxX18 >= entryX18 : entryX18 >= pxX18;
        uint256 diff = pxX18 >= entryX18 ? pxX18 - entryX18 : entryX18 - pxX18;
        uint256 mag = mulDiv(diff, qty, WAD);
        require(mag <= uint256(type(int256).max), "Calculations: pnl overflow");
        return pos ? int256(mag) : -int256(mag);
    }

    /**
     * @notice Integer square root via Newton-Raphson, rounds down.
     */
    function sqrt(uint256 x) internal pure returns (uint256 r) {
        if (x == 0) return 0;
        uint256 xx = x;
        uint256 x0 = 1;
        if (xx >= 0x100000000000000000000000000000000) { xx >>= 128; x0 <<= 64; }
        if (xx >= 0x10000000000000000) { xx >>= 64; x0 <<= 32; }
        if (xx >= 0x100000000) { xx >>= 32; x0 <<= 16; }
        if (xx >= 0x10000) { xx >>= 16; x0 <<= 8; }
        if (xx >= 0x100) { xx >>= 8; x0 <<= 4; }
        if (xx >= 0x10) { xx >>= 4; x0 <<= 2; }
        if (xx >= 0x8) { x0 <<= 1; }
        r = (x0 + x / x0) >> 1;
        r = (r + x / r) >> 1;
        r = (r + x / r) >> 1;
        r = (r + x / r) >> 1;
        r = (r + x / r) >> 1;
        r = (r + x / r) >> 1;
        r = (r + x / r) >> 1;
        uint256 r1 = x / r;
        return (r < r1) ? r : r1;
    }

    /**
     * @notice Overflow-safe square root of `a * b / d`, rounded up when `roundUp` (else down).
     * @dev Uses exact 512-bit mulDiv when `a * b / d < 2^256`; otherwise shifts the 512-bit product
     *      right by `2 * s` bits until `hi < d`, divides by `d`, takes sqrt, and shifts left by `s`.
     */
    function sqrtRatio(uint256 a, uint256 b, uint256 d, bool roundUp) internal pure returns (uint256) {
        require(d > 0, "Calculations: div0");
        if (a == 0 || b == 0) return 0;
        uint256 prod0;
        uint256 prod1;
        assembly {
            let mm := mulmod(a, b, not(0))
            prod0 := mul(a, b)
            prod1 := sub(sub(mm, prod0), lt(mm, prod0))
        }
        if (prod1 < d) {
            uint256 q = roundUp ? mulDivRoundingUp(a, b, d) : mulDiv(a, b, d);
            uint256 r = sqrt(q);
            if (roundUp && r * r < q) {
                unchecked { r += 1; }
            }
            return r;
        }
        uint256 s;
        bool hadRem;
        unchecked {
            while (prod1 >= d) {
                if ((prod0 & 3) != 0) hadRem = true;
                prod0 = (prod0 >> 2) | (prod1 << 254);
                prod1 >>= 2;
                s += 1;
            }
            uint256 remainder;
            assembly {
                // 512-by-256 division of [prod1, prod0] by d, since prod1 < d
                remainder := addmod(mulmod(prod1, not(0), d), addmod(prod1, prod0, d), d)
            }
            uint256 q = _div512(prod0, prod1, d, remainder);
            uint256 r = sqrt(q);
            if (roundUp && (r * r < q || remainder != 0 || hadRem)) {
                uint256 maxR = type(uint256).max >> s;
                return r < maxR ? (r + 1) << s : type(uint256).max;
            }
            return r << s;
        }
    }
}


