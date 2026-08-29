// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title TenureMath
/// @notice Pure math for LOYAL's tenure-weighted fee multiplier and early-exit slash.
/// @dev Every function is `pure` and bounded — no external calls, no storage reads.
///      Callers must supply the current block, the deposit block, and the
///      configured boost period. The library never assumes any specific chain.
///      SPEC.md §3.2 and §3.4 are the canonical reference.
library TenureMath {
    /// @notice Basis-points multiplier applied to a position with zero tenure.
    uint256 internal constant BASE_MULT_BPS = 10_000;

    /// @notice Basis-points multiplier applied to a fully-vested position.
    uint256 internal constant MAX_MULT_BPS = 30_000;

    /// @notice Maximum slash on an exit at zero tenure. In bps of withdrawn liquidity.
    uint256 internal constant MAX_SLASH_BPS = 200;

    /// @notice 1.0 in 1e18 fixed-point.
    uint256 internal constant WAD = 1e18;

    /// @notice Compute the tenure-weighted fee multiplier for a position, in bps.
    /// @param depositBlock The block number at which the position (or its most
    ///        recent post-reset segment) opened.
    /// @param currentBlock The current block number.
    /// @param boostPeriodBlocks The number of blocks over which the multiplier
    ///        ramps linearly from BASE_MULT_BPS to MAX_MULT_BPS.
    /// @return multiplierBps Value in [BASE_MULT_BPS, MAX_MULT_BPS].
    function multiplierBps(uint256 depositBlock, uint256 currentBlock, uint256 boostPeriodBlocks)
        internal
        pure
        returns (uint256)
    {
        if (currentBlock <= depositBlock || boostPeriodBlocks == 0) return BASE_MULT_BPS;
        uint256 elapsed = currentBlock - depositBlock;
        uint256 capped = elapsed >= boostPeriodBlocks ? boostPeriodBlocks : elapsed;
        // linear ramp from BASE_MULT_BPS to MAX_MULT_BPS across boostPeriodBlocks
        uint256 gain = (capped * (MAX_MULT_BPS - BASE_MULT_BPS)) / boostPeriodBlocks;
        return BASE_MULT_BPS + gain;
    }

    /// @notice Compute the early-exit slash on a position, in bps of withdrawn
    ///         liquidity. Zero at or after full tenure. MAX_SLASH_BPS at zero
    ///         tenure. Linear in between.
    function slashBps(uint256 depositBlock, uint256 currentBlock, uint256 boostPeriodBlocks)
        internal
        pure
        returns (uint256)
    {
        if (currentBlock <= depositBlock) return MAX_SLASH_BPS;
        if (boostPeriodBlocks == 0) return 0;
        uint256 elapsed = currentBlock - depositBlock;
        if (elapsed >= boostPeriodBlocks) return 0;
        // slash scales down linearly from MAX_SLASH_BPS at t=0 to 0 at t=boost
        uint256 remaining = boostPeriodBlocks - elapsed;
        return (MAX_SLASH_BPS * remaining) / boostPeriodBlocks;
    }

    /// @notice Fee-forfeiture fraction for an early exit, in bps of the
    ///         withdrawn share of unclaimed fees. 10_000 (100%) at zero
    ///         tenure, linearly down to 0 at full tenure. Custody edition of
    ///         the slash: exits forfeit earnings, not principal.
    function forfeitBps(uint256 depositBlock, uint256 currentBlock, uint256 boostPeriodBlocks)
        internal
        pure
        returns (uint256)
    {
        if (currentBlock <= depositBlock) return 10_000;
        if (boostPeriodBlocks == 0) return 0;
        uint256 elapsed = currentBlock - depositBlock;
        if (elapsed >= boostPeriodBlocks) return 0;
        return (10_000 * (boostPeriodBlocks - elapsed)) / boostPeriodBlocks;
    }

    /// @notice Convenience: given a raw liquidity amount and a slash bps,
    ///         return (userAmount, slashAmount) where user + slash == amount.
    function applySlash(uint256 amount, uint256 slashBpsValue) internal pure returns (uint256 userAmount, uint256 slashAmount) {
        slashAmount = (amount * slashBpsValue) / 10_000;
        userAmount = amount - slashAmount;
    }

    /// @notice Weighted units contributed by a position to the pool's global
    ///         `weightedLiquidity` denominator. This is what the fee accumulator
    ///         divides by.
    function weightedUnits(uint256 liquidity, uint256 multiplierBpsValue) internal pure returns (uint256) {
        return (liquidity * multiplierBpsValue) / BASE_MULT_BPS;
    }
}
