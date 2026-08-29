// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {LoyaltyHook} from "../src/LoyaltyHook.sol";
import {TenureMath} from "../src/libraries/TenureMath.sol";
import {MockPoolManager} from "./utils/MockPoolManager.sol";

/// Regression tests for the adversarial-audit findings, ported to the custody
/// edition. Each test reproduces the original exploit path and proves the fix
/// holds under real fee forfeiture semantics.
contract AuditRegressionTest is Test {
    using PoolIdLibrary for PoolKey;

    uint256 constant BOOST = 1_296_000;
    uint256 constant START_BLOCK = 1000;
    uint24 constant HOOK_FEE = 1000; // 0.10%

    LoyaltyHook hook;
    MockPoolManager manager;
    PoolKey keyA;
    PoolKey keyB;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        vm.roll(START_BLOCK);
        manager = new MockPoolManager();
        uint160 flags = uint160(
            Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );
        address hookAddr = address(uint160(uint160(0xB0) << 152) | flags);
        deployCodeTo(
            "LoyaltyHook.sol:LoyaltyHook", abi.encode(IPoolManager(address(manager)), BOOST, HOOK_FEE), hookAddr
        );
        hook = LoyaltyHook(hookAddr);

        keyA = PoolKey(Currency.wrap(address(0x1111)), Currency.wrap(address(0x2222)), 3000, 60, IHooks(hookAddr));
        keyB = PoolKey(Currency.wrap(address(0x3333)), Currency.wrap(address(0x4444)), 3000, 60, IHooks(hookAddr));
    }

    function _add(PoolKey memory k, address lp, uint256 amount) internal {
        ModifyLiquidityParams memory p =
            ModifyLiquidityParams({tickLower: -600, tickUpper: 600, liquidityDelta: int256(amount), salt: 0});
        vm.prank(address(manager));
        hook.beforeAddLiquidity(lp, k, p, "");
    }

    function _remove(PoolKey memory k, address lp, uint256 amount) internal {
        ModifyLiquidityParams memory p =
            ModifyLiquidityParams({tickLower: -600, tickUpper: 600, liquidityDelta: -int256(amount), salt: 0});
        vm.prank(address(manager));
        hook.beforeRemoveLiquidity(lp, k, p, "");
    }

    function _swap(PoolKey memory k, uint256 amountIn) internal {
        vm.prank(address(manager));
        hook.afterSwap(
            alice,
            k,
            SwapParams({zeroForOne: true, amountSpecified: -int256(amountIn), sqrtPriceLimitX96: 0}),
            toBalanceDelta(-int128(int256(amountIn)), int128(int256(amountIn))),
            ""
        );
    }

    function _pk(PoolKey memory k, address lp) internal view returns (bytes32) {
        return hook.positionKeyOf(k.toId(), lp, -600, 600, 0);
    }

    function _fees1(PoolKey memory k, address lp) internal view returns (uint256) {
        (, uint256 f1) = hook.pendingFeesOf(k.toId(), _pk(k, lp));
        return f1;
    }

    function _loyalty1(PoolKey memory k) internal view returns (uint256) {
        (,,,, uint256 lp1,,,) = hook.pools(k.toId());
        return lp1;
    }

    // ---------------------------------------------------------------
    // Finding: cross-pool position collision (HIGH)
    // ---------------------------------------------------------------

    function test_regression_cross_pool_positions_independent() public {
        _add(keyA, alice, 1e18);
        _swap(keyA, 100e18); // accrue fees on pool A only

        // Pre-fix: reverted. Post-fix: opens a fresh position on pool B.
        _add(keyB, alice, 1e18);

        bytes32 pkA = _pk(keyA, alice);
        bytes32 pkB = _pk(keyB, alice);
        assertTrue(pkA != pkB, "keys must be pool-scoped");

        (, uint128 liqA,,,,,,,,,,,) = hook.positions(pkA);
        (, uint128 liqB,,,,,,,,,,,) = hook.positions(pkB);
        assertEq(liqA, 1e18);
        assertEq(liqB, 1e18);

        assertEq(_fees1(keyB, alice), 0, "pool B position must not inherit pool A fees");
        assertGt(_fees1(keyA, alice), 0, "pool A position accrues its own fees");

        (uint256 weightedA,,,,,,,) = hook.pools(keyA.toId());
        (uint256 weightedB,,,,,,,) = hook.pools(keyB.toId());
        assertEq(weightedA, 1e18);
        assertEq(weightedB, 1e18);
    }

    // ---------------------------------------------------------------
    // Finding: JIT merge bypass (HIGH) — custody edition
    // ---------------------------------------------------------------

    /// Merging fresh capital into an over-mature position must NOT let the
    /// fresh tranche capture-and-exit fee-free. The recent bucket forfeits
    /// 100% of the withdrawn share of fees earned by JIT capital.
    function test_regression_jit_merge_forfeits_fees() public {
        _add(keyA, alice, 1_000_000e18);
        vm.roll(START_BLOCK + 2 * BOOST); // over-mature core
        _add(keyA, alice, 5_000e18); // JIT tranche

        _swap(keyA, 1_000_000e18); // big swap right after the JIT add
        uint256 feesNow = _fees1(keyA, alice);
        assertGt(feesNow, 0);

        // Withdrawing the JIT tranche same-block forfeits 100% of its share.
        uint256 withdrawnShare = (feesNow * 5_000e18) / 1_005_000e18;
        (, uint256 preview1) = hook.previewForfeit(keyA.toId(), _pk(keyA, alice), 5_000e18);
        assertApproxEqAbs(preview1, withdrawnShare, 2, "recent bucket forfeits its full fee share");

        uint256 loyaltyBefore = _loyalty1(keyA);
        _remove(keyA, alice, 5_000e18);
        assertApproxEqAbs(_loyalty1(keyA) - loyaltyBefore, withdrawnShare, 2, "forfeit lands in the loyalty pool");
    }

    /// The matured core still exits with its fees intact after the JIT
    /// tranche is gone: loyal capital keeps its earned right.
    function test_regression_matured_core_still_exits_free() public {
        _add(keyA, alice, 1_000_000e18);
        vm.roll(START_BLOCK + 2 * BOOST);
        _add(keyA, alice, 5_000e18);
        _remove(keyA, alice, 5_000e18); // JIT tranche exits

        uint256 loyaltyBefore = _loyalty1(keyA);
        _remove(keyA, alice, 1_000_000e18); // matured core exits
        assertEq(_loyalty1(keyA), loyaltyBefore, "matured core forfeits nothing");
    }

    /// Banked tenure beyond the cliff cannot be spent diluting fresh capital.
    function test_regression_tenure_normalized_at_cliff() public {
        _add(keyA, alice, 1e18);
        vm.roll(START_BLOCK + 10 * BOOST); // hugely over-mature
        _add(keyA, alice, 1e18); // equal-size top-up

        (uint64 depositBlock,,,,,,,,,,,,) = hook.positions(_pk(keyA, alice));
        // Blend of (now - BOOST) and now at equal weight = now - BOOST/2.
        uint256 expected = (START_BLOCK + 10 * BOOST) - BOOST / 2;
        assertEq(uint256(depositBlock), expected, "blend uses cliff-normalized credit");
    }

    // ---------------------------------------------------------------
    // Finding: loyalty pool skimmable by 1x capital (MEDIUM)
    // ---------------------------------------------------------------

    function test_regression_loyalty_pool_gated_to_tenured() public {
        // Alice builds tenure.
        _add(keyA, alice, 1e18);
        vm.roll(START_BLOCK + BOOST);
        hook.syncPosition(keyA, alice, -600, 600, 0);

        // Bob earns then rage-quits, forfeiting his fees.
        _add(keyA, bob, 100e18);
        _swap(keyA, 1_000e18);
        uint256 bobFees = _fees1(keyA, bob);
        assertGt(bobFees, 0);
        _remove(keyA, bob, 100e18); // same block as his fee accrual: 100% forfeit
        uint256 pool1 = _loyalty1(keyA);
        assertApproxEqAbs(pool1, bobFees, 2);

        // A fresh whale (1.00x, zero excess units) jumps in before the swap.
        _add(keyA, bob, 1_000_000e18);

        uint256 aliceBefore = _fees1(keyA, alice);
        _swap(keyA, 1e18); // trigger distribution
        uint256 aliceGain = _fees1(keyA, alice) - aliceBefore;

        assertGe(aliceGain, pool1, "tenured LP captures the forfeited fees");
        // Bob's fresh position earned swap fees only: no loyalty share.
        uint256 swapFee = (1e18 * uint256(HOOK_FEE)) / 1_000_000;
        assertLe(_fees1(keyA, bob), swapFee, "1x whale gets no loyalty-pool share");
    }

    function test_regression_loyalty_pool_parks_without_tenure() public {
        _add(keyA, alice, 100e18);
        _swap(keyA, 1_000e18);
        _remove(keyA, alice, 100e18); // full forfeit funds the pool; pool empty
        uint256 parked = _loyalty1(keyA);
        assertGt(parked, 0);

        _add(keyA, bob, 50e18); // fresh 1x capital only
        _swap(keyA, 10e18);
        assertEq(_loyalty1(keyA), parked, "loyalty pool parks until someone has tenure");
    }

    // ---------------------------------------------------------------
    // Invariant 7 hardening: same-block add/remove forfeits everything
    // ---------------------------------------------------------------

    function test_regression_same_block_add_remove_forfeits_all() public {
        _add(keyA, alice, 1_000e18);
        _swap(keyA, 500e18);
        uint256 fees = _fees1(keyA, alice);
        assertGt(fees, 0);
        _remove(keyA, alice, 1_000e18);
        assertEq(_loyalty1(keyA), fees, "same-block exit forfeits 100% of fees");
        // Nothing paid out to the quitter.
        assertEq(manager.balanceOf(alice, uint160(Currency.unwrap(keyA.currency1))), 0);
    }
}
