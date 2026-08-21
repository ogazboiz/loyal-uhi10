// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TenureMath} from "../src/libraries/TenureMath.sol";

/// Proves SPEC.md §5 invariants 2, 3, 4 at the math-library level.
contract TenureMathTest is Test {
    /// 30 days worth of Unichain (2s block time) blocks.
    uint256 constant BOOST = 1_296_000;

    // ---------- multiplierBps ----------

    /// SPEC §5.2 — multiplier is always in [10_000, 30_000] bps.
    function test_multiplier_at_deposit_is_base() public pure {
        uint256 m = TenureMath.multiplierBps(1000, 1000, BOOST);
        assertEq(m, TenureMath.BASE_MULT_BPS);
    }

    function test_multiplier_at_full_tenure_is_max() public pure {
        uint256 m = TenureMath.multiplierBps(1000, 1000 + BOOST, BOOST);
        assertEq(m, TenureMath.MAX_MULT_BPS);
    }

    function test_multiplier_past_full_tenure_stays_max() public pure {
        uint256 m = TenureMath.multiplierBps(1000, 1000 + BOOST + 10_000, BOOST);
        assertEq(m, TenureMath.MAX_MULT_BPS);
    }

    function test_multiplier_at_half_tenure_is_2x() public pure {
        uint256 m = TenureMath.multiplierBps(1000, 1000 + BOOST / 2, BOOST);
        assertEq(m, 20_000);
    }

    function testFuzz_multiplier_bounded(uint256 depositBlock, uint256 currentBlock, uint256 boost) public pure {
        boost = bound(boost, 1, 10_000_000);
        depositBlock = bound(depositBlock, 0, type(uint256).max / 2);
        currentBlock = bound(currentBlock, depositBlock, type(uint256).max / 2);
        uint256 m = TenureMath.multiplierBps(depositBlock, currentBlock, boost);
        assertGe(m, TenureMath.BASE_MULT_BPS);
        assertLe(m, TenureMath.MAX_MULT_BPS);
    }

    function test_multiplier_zero_boost_returns_base() public pure {
        // Guard against divide-by-zero when someone deploys with a 0 boost period.
        uint256 m = TenureMath.multiplierBps(1000, 5000, 0);
        assertEq(m, TenureMath.BASE_MULT_BPS);
    }

    function test_multiplier_current_before_deposit_returns_base() public pure {
        // Chain reorg / bad input safety.
        uint256 m = TenureMath.multiplierBps(5000, 1000, BOOST);
        assertEq(m, TenureMath.BASE_MULT_BPS);
    }

    // ---------- slashBps ----------

    /// SPEC §5.3 — slash for a position exiting at t >= BOOST is exactly 0.
    function test_slash_at_full_tenure_is_zero() public pure {
        uint256 s = TenureMath.slashBps(1000, 1000 + BOOST, BOOST);
        assertEq(s, 0);
    }

    function test_slash_past_full_tenure_stays_zero() public pure {
        uint256 s = TenureMath.slashBps(1000, 1000 + BOOST + 5000, BOOST);
        assertEq(s, 0);
    }

    /// SPEC §5.4 — slash for a position exiting at t = 0 is exactly MAX_SLASH_BPS.
    function test_slash_at_zero_tenure_is_max() public pure {
        uint256 s = TenureMath.slashBps(1000, 1000, BOOST);
        assertEq(s, TenureMath.MAX_SLASH_BPS);
    }

    function test_slash_at_half_tenure_is_half_max() public pure {
        uint256 s = TenureMath.slashBps(1000, 1000 + BOOST / 2, BOOST);
        assertEq(s, TenureMath.MAX_SLASH_BPS / 2);
    }

    function testFuzz_slash_bounded(uint256 depositBlock, uint256 currentBlock, uint256 boost) public pure {
        boost = bound(boost, 1, 10_000_000);
        depositBlock = bound(depositBlock, 0, type(uint256).max / 2);
        currentBlock = bound(currentBlock, depositBlock, type(uint256).max / 2);
        uint256 s = TenureMath.slashBps(depositBlock, currentBlock, boost);
        assertLe(s, TenureMath.MAX_SLASH_BPS);
    }

    // ---------- applySlash ----------

    function test_apply_slash_conservation() public pure {
        (uint256 userAmount, uint256 slashAmount) = TenureMath.applySlash(1_000_000, 200);
        assertEq(userAmount + slashAmount, 1_000_000);
        assertEq(slashAmount, 20_000);
    }

    function testFuzz_apply_slash_conservation(uint256 amount, uint256 slash) public pure {
        amount = bound(amount, 0, type(uint128).max);
        slash = bound(slash, 0, 10_000);
        (uint256 u, uint256 s) = TenureMath.applySlash(amount, slash);
        assertEq(u + s, amount);
    }

    // ---------- weightedUnits ----------

    function test_weighted_units_base_multiplier() public pure {
        assertEq(TenureMath.weightedUnits(1_000_000, TenureMath.BASE_MULT_BPS), 1_000_000);
    }

    function test_weighted_units_max_multiplier() public pure {
        assertEq(TenureMath.weightedUnits(1_000_000, TenureMath.MAX_MULT_BPS), 3_000_000);
    }
}
