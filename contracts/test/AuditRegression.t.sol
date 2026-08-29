// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";

import {LoyaltyHook} from "../src/LoyaltyHook.sol";
import {TenureMath} from "../src/libraries/TenureMath.sol";

/// Regression tests for the audit findings. Each test reproduces the original
/// exploit path and proves the fix holds. The pre-fix PoCs these grew from
/// demonstrated: cross-pool position collision, JIT-merge slash bypass,
/// dynamic-fee virtual-fee inflation, and loyalty-pool skim by 1x capital.
contract AuditRegressionTest is Test {
    using PoolIdLibrary for PoolKey;

    uint256 constant BOOST = 1_296_000;
    uint256 constant START_BLOCK = 1000;

    LoyaltyHook hook;
    address poolManager;
    PoolKey keyA;
    PoolKey keyB;
    PoolKey keyDyn;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        vm.roll(START_BLOCK);
        poolManager = makeAddr("poolManager");
        uint160 flags = uint160(
            Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_SWAP_FLAG
        );
        address hookAddr = address(uint160(uint160(0xB0) << 152) | flags);
        deployCodeTo("LoyaltyHook.sol:LoyaltyHook", abi.encode(IPoolManager(poolManager), BOOST), hookAddr);
        hook = LoyaltyHook(hookAddr);

        keyA = PoolKey(Currency.wrap(address(0x1111)), Currency.wrap(address(0x2222)), 3000, 60, IHooks(hookAddr));
        keyB = PoolKey(Currency.wrap(address(0x3333)), Currency.wrap(address(0x4444)), 3000, 60, IHooks(hookAddr));
        keyDyn = PoolKey(
            Currency.wrap(address(0x5555)),
            Currency.wrap(address(0x6666)),
            LPFeeLibrary.DYNAMIC_FEE_FLAG,
            60,
            IHooks(hookAddr)
        );
    }

    function _add(PoolKey memory k, address lp, uint256 amount) internal {
        ModifyLiquidityParams memory p =
            ModifyLiquidityParams({tickLower: -600, tickUpper: 600, liquidityDelta: int256(amount), salt: 0});
        vm.prank(poolManager);
        hook.beforeAddLiquidity(lp, k, p, "");
    }

    function _remove(PoolKey memory k, address lp, uint256 amount) internal {
        ModifyLiquidityParams memory p =
            ModifyLiquidityParams({tickLower: -600, tickUpper: 600, liquidityDelta: -int256(amount), salt: 0});
        vm.prank(poolManager);
        hook.beforeRemoveLiquidity(lp, k, p, "");
    }

    function _swap(PoolKey memory k, uint256 amountIn) internal {
        vm.prank(poolManager);
        hook.afterSwap(
            alice,
            k,
            SwapParams({zeroForOne: true, amountSpecified: -int256(amountIn), sqrtPriceLimitX96: 0}),
            BalanceDelta.wrap(0),
            ""
        );
    }

    function _pk(PoolKey memory k, address lp) internal view returns (bytes32) {
        return hook.positionKeyOf(k.toId(), lp, -600, 600, 0);
    }

    // ---------------------------------------------------------------
    // Finding: cross-pool position collision (HIGH)
    // ---------------------------------------------------------------

    /// Same (owner, range, salt) on two pools must be two independent
    /// positions. Pre-fix this reverted (settled pool B against pool A's
    /// accumulator entry) and corrupted weightedLiquidity.
    function test_regression_cross_pool_positions_independent() public {
        _add(keyA, alice, 1e18);
        _swap(keyA, 100e18); // accrue fees on pool A only

        // Pre-fix: reverted. Post-fix: opens a fresh position on pool B.
        _add(keyB, alice, 1e18);

        bytes32 pkA = _pk(keyA, alice);
        bytes32 pkB = _pk(keyB, alice);
        assertTrue(pkA != pkB, "keys must be pool-scoped");

        (, uint128 liqA,,,,,,,,) = hook.positions(pkA);
        (, uint128 liqB,,,,,,,,) = hook.positions(pkB);
        assertEq(liqA, 1e18);
        assertEq(liqB, 1e18);

        // Pool B has no fees; pool A's accrual belongs to pool A's position.
        assertEq(hook.pendingFeesOf(keyB.toId(), pkB), 0, "pool B position must not inherit pool A fees");
        assertGt(hook.pendingFeesOf(keyA.toId(), pkA), 0, "pool A position accrues its own fees");

        // Each pool's denominator counts only its own position.
        (uint256 weightedA,,,,) = hook.pools(keyA.toId());
        (uint256 weightedB,,,,) = hook.pools(keyB.toId());
        assertEq(weightedA, 1e18);
        assertEq(weightedB, 1e18);
    }

    // ---------------------------------------------------------------
    // Finding: JIT merge slash bypass (HIGH)
    // ---------------------------------------------------------------

    /// Merging fresh capital into an over-mature position must NOT let the
    /// fresh tranche exit slash-free. Pre-fix: blended depositBlock stayed
    /// past the cliff, slash = 0. Post-fix: the recent bucket pays the full
    /// fresh-capital schedule.
    function test_regression_jit_merge_pays_full_slash() public {
        _add(keyA, alice, 1_000_000e18);
        vm.roll(START_BLOCK + 2 * BOOST); // over-mature core
        _add(keyA, alice, 5_000e18); // JIT tranche

        bytes32 pk = _pk(keyA, alice);

        // The exact slash a 5k withdrawal pays right now: full MAX_SLASH_BPS
        // on the whole 5k, because it all sits in the recent bucket.
        uint256 expectedSlash = (5_000e18 * TenureMath.MAX_SLASH_BPS) / 10_000;
        assertEq(hook.previewSlash(pk, 5_000e18), expectedSlash, "preview must charge the recent bucket");

        (,, uint256 loyaltyBefore,,) = hook.pools(keyA.toId());
        _remove(keyA, alice, 5_000e18);
        (,, uint256 loyaltyAfter,,) = hook.pools(keyA.toId());
        assertEq(loyaltyAfter - loyaltyBefore, expectedSlash, "JIT tranche pays full slash on exit");
    }

    /// The matured core still exits free after the JIT tranche is gone:
    /// loyal capital keeps its earned right.
    function test_regression_matured_core_still_exits_free() public {
        _add(keyA, alice, 1_000_000e18);
        vm.roll(START_BLOCK + 2 * BOOST);
        _add(keyA, alice, 5_000e18);
        _remove(keyA, alice, 5_000e18); // JIT tranche exits, pays slash

        (,, uint256 loyaltyBefore,,) = hook.pools(keyA.toId());
        _remove(keyA, alice, 1_000_000e18); // matured core exits
        (,, uint256 loyaltyAfter,,) = hook.pools(keyA.toId());
        assertEq(loyaltyAfter, loyaltyBefore, "matured core pays zero slash");
    }

    /// Banked tenure beyond the cliff cannot be spent diluting fresh capital:
    /// the blend normalizes the core to at most BOOST of credit.
    function test_regression_tenure_normalized_at_cliff() public {
        _add(keyA, alice, 1e18);
        vm.roll(START_BLOCK + 10 * BOOST); // hugely over-mature
        _add(keyA, alice, 1e18); // equal-size top-up

        bytes32 pk = _pk(keyA, alice);
        (uint64 depositBlock,,,,,,,,,) = hook.positions(pk);
        // Blend of (now - BOOST) and now at equal weight = now - BOOST/2.
        uint256 expected = (START_BLOCK + 10 * BOOST) - BOOST / 2;
        assertEq(uint256(depositBlock), expected, "blend uses cliff-normalized credit, not 10x banked tenure");
    }

    // ---------------------------------------------------------------
    // Finding: dynamic-fee pools inflate virtual fees (MEDIUM)
    // ---------------------------------------------------------------

    /// A dynamic-fee pool's key.fee is a flag, not a tier. Pre-fix the flag
    /// value (0x800000) entered the fee formula and inflated virtual fees
    /// ~8389x. Post-fix such pools accrue no virtual fees.
    function test_regression_dynamic_fee_pool_accrues_nothing() public {
        _add(keyDyn, alice, 1e18);
        _swap(keyDyn, 1_000_000e18);

        (, uint256 feeGrowth,,,) = hook.pools(keyDyn.toId());
        assertEq(feeGrowth, 0, "dynamic-fee pool must not accrue virtual fees");
        assertEq(hook.pendingFeesOf(keyDyn.toId(), _pk(keyDyn, alice)), 0);
    }

    // ---------------------------------------------------------------
    // Finding: loyalty pool skimmable by 1x JIT capital (MEDIUM)
    // ---------------------------------------------------------------

    /// Slash proceeds must flow only to tenured positions. A fresh 1.00x
    /// whale entering right before the distribution gets nothing.
    function test_regression_loyalty_pool_gated_to_tenured() public {
        // Alice builds tenure.
        _add(keyA, alice, 1e18);
        vm.roll(START_BLOCK + BOOST); // alice fully mature
        hook.syncPosition(keyA, alice, -600, 600, 0); // weight + excess refresh to 3x

        // Bob rage-quits a fresh position, funding the loyalty pool.
        _add(keyA, bob, 100e18);
        _remove(keyA, bob, 100e18); // pays MAX slash
        (,, uint256 loyaltyPool,,) = hook.pools(keyA.toId());
        assertGt(loyaltyPool, 0, "slash funded the pool");

        // A fresh whale (1.00x, zero excess units) jumps in before the swap.
        _add(keyA, bob, 1_000_000e18);

        uint256 aliceBefore = hook.pendingFeesOf(keyA.toId(), _pk(keyA, alice));
        _swap(keyA, 1e18); // tiny swap triggers the distribution
        uint256 aliceAfter = hook.pendingFeesOf(keyA.toId(), _pk(keyA, alice));
        uint256 bobPending = hook.pendingFeesOf(keyA.toId(), _pk(keyA, bob));

        // Alice (only holder of excess units) captures the entire loyalty pool.
        assertGe(aliceAfter - aliceBefore, loyaltyPool, "tenured LP receives the slash proceeds");
        // Bob's cut is swap fees only, no share of the loyalty pool.
        uint256 swapFee = (1e18 * 3000) / 1_000_000;
        assertLe(bobPending, swapFee, "1x whale gets no loyalty-pool share");
    }

    /// With no tenured excess units at all, the loyalty pool parks instead of
    /// leaking to 1x capital.
    function test_regression_loyalty_pool_parks_without_tenure() public {
        _add(keyA, alice, 100e18);
        _remove(keyA, alice, 100e18); // funds the pool, then pool has no LPs
        _add(keyA, bob, 50e18); // fresh 1x capital only
        (,, uint256 before,,) = hook.pools(keyA.toId());
        _swap(keyA, 10e18);
        (,, uint256 afterPool,,) = hook.pools(keyA.toId());
        assertEq(afterPool, before, "loyalty pool parks until someone has tenure");
    }

    // ---------------------------------------------------------------
    // Invariant 7 hardening: same-block add/remove on a fresh position
    // ---------------------------------------------------------------

    function test_regression_same_block_add_remove_full_slash() public {
        _add(keyA, alice, 1_000e18);
        (,, uint256 before,,) = hook.pools(keyA.toId());
        _remove(keyA, alice, 1_000e18);
        (,, uint256 afterPool,,) = hook.pools(keyA.toId());
        assertEq(afterPool - before, (1_000e18 * TenureMath.MAX_SLASH_BPS) / 10_000);
    }
}
