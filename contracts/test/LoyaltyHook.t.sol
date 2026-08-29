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

import {LoyaltyHook} from "../src/LoyaltyHook.sol";
import {TenureMath} from "../src/libraries/TenureMath.sol";

/// Proves SPEC.md §5 invariants 1, 5, 6, 7 and the §7 attack cases at the
/// hook level. The hook is deployed with deployCodeTo at an address whose low
/// bits encode its permissions, and every entrypoint is called through the
/// external hook surface with the mock PoolManager pranked as sender, exactly
/// as the real PoolManager would call it.
contract LoyaltyHookTest is Test {
    using PoolIdLibrary for PoolKey;

    uint256 constant BOOST = 1_296_000; // 30 days of 2s blocks
    uint24 constant FEE = 3000; // 0.30% pool fee tier
    int24 constant TICK_LOWER = -600;
    int24 constant TICK_UPPER = 600;
    uint256 constant START_BLOCK = 1000;

    LoyaltyHook hook;
    address poolManager;
    PoolKey key;
    PoolId poolId;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    address trader = makeAddr("trader");

    // Test-side ledger for the solvency invariant.
    uint256 totalUnitsIn; // swap fees + slashed amounts, in accounting units
    uint256 settledOnExit; // pendingFees virtually paid out when a full exit cleared its slot

    function setUp() public {
        vm.roll(START_BLOCK);
        poolManager = makeAddr("poolManager");

        uint160 flags = uint160(
            Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_SWAP_FLAG
        );
        address hookAddr = address(uint160(uint160(0xA0) << 152) | flags);
        deployCodeTo("LoyaltyHook.sol:LoyaltyHook", abi.encode(IPoolManager(poolManager), BOOST), hookAddr);
        hook = LoyaltyHook(hookAddr);

        key = PoolKey({
            currency0: Currency.wrap(address(0x1111)),
            currency1: Currency.wrap(address(0x2222)),
            fee: FEE,
            tickSpacing: 60,
            hooks: IHooks(hookAddr)
        });
        poolId = key.toId();
    }

    // --------------------------------------------------------------------
    // Helpers that mimic the PoolManager call pattern
    // --------------------------------------------------------------------

    function _params(int256 liquidityDelta, bytes32 salt) internal pure returns (ModifyLiquidityParams memory) {
        return ModifyLiquidityParams({
            tickLower: TICK_LOWER,
            tickUpper: TICK_UPPER,
            liquidityDelta: liquidityDelta,
            salt: salt
        });
    }

    function _add(address lp, uint256 amount, bytes32 salt) internal {
        ModifyLiquidityParams memory p = _params(int256(amount), salt);
        vm.prank(poolManager);
        hook.beforeAddLiquidity(lp, key, p, "");
        vm.prank(poolManager);
        hook.afterAddLiquidity(lp, key, p, BalanceDelta.wrap(0), BalanceDelta.wrap(0), "");
    }

    function _remove(address lp, uint256 amount, bytes32 salt) internal {
        // Record the slash the hook will charge, for the solvency ledger.
        bytes32 pk = hook.positionKeyOf(poolId, lp, TICK_LOWER, TICK_UPPER, salt);
        (, uint128 liq,,,,,,,,) = hook.positions(pk);
        if (liq > 0) {
            totalUnitsIn += hook.previewSlash(pk, amount);
            if (amount >= liq) {
                // Full exit deletes the slot; its pending fees are treated as
                // virtually paid out at exit. Count them for the solvency check.
                settledOnExit += hook.pendingFeesOf(poolId, pk);
            }
        }

        ModifyLiquidityParams memory p = _params(-int256(amount), salt);
        vm.prank(poolManager);
        hook.beforeRemoveLiquidity(lp, key, p, "");
        vm.prank(poolManager);
        hook.afterRemoveLiquidity(lp, key, p, BalanceDelta.wrap(0), BalanceDelta.wrap(0), "");
    }

    function _swap(uint256 amountIn) internal {
        (uint256 weighted,,,,) = hook.pools(poolId);
        if (weighted > 0) {
            totalUnitsIn += (amountIn * FEE) / 1_000_000;
        }
        vm.prank(poolManager);
        hook.afterSwap(
            trader,
            key,
            SwapParams({zeroForOne: true, amountSpecified: -int256(amountIn), sqrtPriceLimitX96: 0}),
            BalanceDelta.wrap(0),
            ""
        );
    }

    function _sync(address lp, bytes32 salt) internal {
        hook.syncPosition(key, lp, TICK_LOWER, TICK_UPPER, salt);
    }

    function _key(address lp, bytes32 salt) internal view returns (bytes32) {
        return hook.positionKeyOf(poolId, lp, TICK_LOWER, TICK_UPPER, salt);
    }

    function _pending(address lp, bytes32 salt) internal view returns (uint256) {
        return hook.pendingFeesOf(poolId, _key(lp, salt));
    }

    // --------------------------------------------------------------------
    // Position lifecycle basics
    // --------------------------------------------------------------------

    function test_open_position_records_state() public {
        vm.expectEmit(true, true, false, true);
        emit LoyaltyHook.PositionOpened(_key(alice, 0), poolId, 1e18, uint64(START_BLOCK));
        _add(alice, 1e18, 0);

        (uint64 depositBlock, uint128 liquidity,,, uint256 weightedUnitsLast,,,,,) = hook.positions(_key(alice, 0));
        assertEq(depositBlock, START_BLOCK);
        assertEq(liquidity, 1e18);
        assertEq(weightedUnitsLast, 1e18); // 1.00x at deposit

        (uint256 weightedLiquidity,,,,) = hook.pools(poolId);
        assertEq(weightedLiquidity, 1e18);
    }

    function test_zero_liquidity_add_opens_nothing() public {
        _add(alice, 0, 0);
        (uint64 depositBlock,,,,,,,,,) = hook.positions(_key(alice, 0));
        assertEq(depositBlock, 0);
    }

    function test_remove_of_untracked_position_is_noop() public {
        _remove(alice, 1e18, 0); // never added; must not revert or credit anything
        (,, uint256 loyaltyPool,,) = hook.pools(poolId);
        assertEq(loyaltyPool, 0);
    }

    function test_weighted_average_deposit_block_on_add() public {
        _add(alice, 1e18, 0);
        vm.roll(START_BLOCK + 100);
        _add(alice, 1e18, 0); // equal add: average lands exactly in the middle

        (uint64 depositBlock, uint128 liquidity,,,,,,,,) = hook.positions(_key(alice, 0));
        assertEq(depositBlock, START_BLOCK + 50);
        assertEq(liquidity, 2e18);
    }

    function test_partial_exit_keeps_deposit_block() public {
        _add(alice, 2e18, 0);
        vm.roll(START_BLOCK + BOOST / 2);
        _remove(alice, 1e18, 0);

        (uint64 depositBlock, uint128 liquidity,,,,,,,,) = hook.positions(_key(alice, 0));
        assertEq(depositBlock, START_BLOCK); // §3.5 proportional treatment: tenure survives
        assertEq(liquidity, 1e18);

        // Only the withdrawn half paid the (half-tenure) slash.
        (,, uint256 loyaltyPool,,) = hook.pools(poolId);
        assertEq(loyaltyPool, (1e18 * 100) / 10_000); // 1.00% of the withdrawn amount
    }

    function test_full_exit_clears_slot_and_denominator() public {
        _add(alice, 1e18, 0);
        vm.roll(START_BLOCK + BOOST); // full tenure: no slash
        _remove(alice, 1e18, 0);

        (uint64 depositBlock,,,,,,,,,) = hook.positions(_key(alice, 0));
        assertEq(depositBlock, 0);
        (uint256 weightedLiquidity,, uint256 loyaltyPool,,) = hook.pools(poolId);
        assertEq(weightedLiquidity, 0);
        assertEq(loyaltyPool, 0); // slash at full tenure is exactly 0 (SPEC §5.3)
    }

    function test_slash_at_half_tenure_is_half_max() public {
        _add(alice, 1e18, 0);
        vm.roll(START_BLOCK + BOOST / 2);

        vm.expectEmit(true, false, false, true);
        emit LoyaltyHook.PositionClosed(_key(alice, 0), uint128((1e18 * 100) / 10_000), 100);
        _remove(alice, 1e18, 0);

        (,, uint256 loyaltyPool,,) = hook.pools(poolId);
        assertEq(loyaltyPool, (1e18 * 100) / 10_000);
    }

    function test_weight_refresh_reaches_3x_at_full_tenure() public {
        _add(alice, 1e18, 0);
        vm.roll(START_BLOCK + BOOST);
        _sync(alice, 0);

        (uint256 weightedLiquidity,,,,) = hook.pools(poolId);
        assertEq(weightedLiquidity, 3e18);
        assertEq(hook.currentMultiplierBps(_key(alice, 0)), TenureMath.MAX_MULT_BPS);
    }

    // --------------------------------------------------------------------
    // SPEC §5 invariant 1: solvency
    // sum(pendingFees) + loyaltyPool <= fees accrued + slashes collected
    // --------------------------------------------------------------------

    function test_invariant1_solvency_through_mixed_activity() public {
        _add(alice, 5e18, 0);
        _add(bob, 3e18, 0);
        _swap(100e18);

        vm.roll(START_BLOCK + BOOST / 2);
        _add(carol, 2e18, 0);
        _swap(50e18);

        _remove(bob, 3e18, 0); // half-tenure exit: pays slash into loyaltyPool
        _swap(200e18); // distributes the loyalty pool

        vm.roll(START_BLOCK + BOOST + 10);
        _sync(alice, 0);
        _sync(carol, 0);
        _swap(75e18);
        _remove(alice, 5e18, 0); // free exit at full tenure

        uint256 credited = _pending(alice, 0) + _pending(bob, 0) + _pending(carol, 0) + settledOnExit;
        (,, uint256 loyaltyPool,,) = hook.pools(poolId);
        assertLe(credited + loyaltyPool, totalUnitsIn);
        // Accumulator rounding is the only leak: everything distributed while
        // weightedLiquidity was nonzero must be nearly fully credited.
        assertGt(credited, (totalUnitsIn * 99) / 100);
    }

    // --------------------------------------------------------------------
    // SPEC §5 invariant 5: identical positions earn identical fees
    // --------------------------------------------------------------------

    function test_invariant5_identical_positions_earn_identical_fees() public {
        _add(alice, 4e18, 0);
        _add(bob, 4e18, 0);

        _swap(10e18);
        vm.roll(START_BLOCK + 1000);
        _swap(30e18);
        vm.roll(START_BLOCK + BOOST / 2);
        _sync(alice, 0);
        _sync(bob, 0);
        _swap(90e18);
        vm.roll(START_BLOCK + BOOST);
        _swap(5e18);

        assertEq(_pending(alice, 0), _pending(bob, 0));
        assertGt(_pending(alice, 0), 0);
    }

    function test_invariant5_holds_with_third_party_churn() public {
        _add(alice, 4e18, 0);
        _add(bob, 4e18, 0);

        _swap(10e18);
        _add(carol, 8e18, 0);
        _swap(20e18);
        vm.roll(START_BLOCK + 500);
        _remove(carol, 8e18, 0); // carol's churn (and her slash) must not split alice/bob
        _swap(40e18);

        assertEq(_pending(alice, 0), _pending(bob, 0));
    }

    // --------------------------------------------------------------------
    // SPEC §5 invariant 6: monotonic accrual for a holder
    // --------------------------------------------------------------------

    function test_invariant6_fees_accrue_monotonically() public {
        _add(alice, 1e18, 0);

        uint256 last = 0;
        for (uint256 i = 1; i <= 12; i++) {
            vm.roll(START_BLOCK + (i * BOOST) / 10);
            _sync(alice, 0); // periodic weight refresh must never reduce credited fees
            _swap(10e18);
            uint256 current = _pending(alice, 0);
            assertGe(current, last);
            assertGt(current, 0);
            last = current;
        }
    }

    // --------------------------------------------------------------------
    // SPEC §5 invariant 7 + §7 attack: same-block add-remove pays full slash
    // --------------------------------------------------------------------

    function test_invariant7_same_block_add_remove_full_slash() public {
        _add(alice, 1e18, 0);

        vm.expectEmit(true, false, false, true);
        emit LoyaltyHook.PositionClosed(_key(alice, 0), uint128((1e18 * 200) / 10_000), TenureMath.MAX_SLASH_BPS);
        _remove(alice, 1e18, 0);

        (,, uint256 loyaltyPool,,) = hook.pools(poolId);
        assertEq(loyaltyPool, (1e18 * TenureMath.MAX_SLASH_BPS) / 10_000); // exactly 2.00%
        (uint64 depositBlock,,,,,,,,,) = hook.positions(_key(alice, 0));
        assertEq(depositBlock, 0); // slot cleared: re-entry restarts at 1.00x
    }

    // --------------------------------------------------------------------
    // §7 attack: splitting a position gains nothing
    // --------------------------------------------------------------------

    function test_attack_split_position_no_gain() public {
        _add(alice, 4e18, 0); // one big position
        _add(bob, 1e18, bytes32(uint256(1))); // same total, split four ways
        _add(bob, 1e18, bytes32(uint256(2)));
        _add(bob, 1e18, bytes32(uint256(3)));
        _add(bob, 1e18, bytes32(uint256(4)));

        _swap(100e18);
        vm.roll(START_BLOCK + BOOST / 2);
        _sync(alice, 0);
        for (uint256 i = 1; i <= 4; i++) {
            _sync(bob, bytes32(i));
        }
        _swap(100e18);
        vm.roll(START_BLOCK + BOOST);
        _swap(100e18);

        uint256 bobTotal;
        for (uint256 i = 1; i <= 4; i++) {
            bobTotal += _pending(bob, bytes32(i));
        }
        uint256 aliceTotal = _pending(alice, 0);

        // Multiplier is per-position, so four quarter-positions earn the same
        // as one whole position, modulo per-position rounding dust.
        assertLe(bobTotal, aliceTotal);
        assertApproxEqAbs(bobTotal, aliceTotal, 8);
    }

    // --------------------------------------------------------------------
    // §7 attack: zero-weightedLiquidity swap safety
    // --------------------------------------------------------------------

    function test_swap_with_no_liquidity_is_safe() public {
        _swap(100e18); // must not revert or divide by zero
        (uint256 weightedLiquidity, uint256 feeGrowth,,,) = hook.pools(poolId);
        assertEq(weightedLiquidity, 0);
        assertEq(feeGrowth, 0);
    }

    function test_swap_with_no_liquidity_preserves_loyalty_pool() public {
        _add(alice, 1e18, 0);
        _remove(alice, 1e18, 0); // same block: 2% into loyaltyPool, pool now empty

        _swap(100e18); // nobody to credit: loyaltyPool must survive
        (,, uint256 loyaltyPool,,) = hook.pools(poolId);
        assertEq(loyaltyPool, (1e18 * 200) / 10_000);

        // Fresh 1x capital arriving does NOT unlock the pool: slash proceeds
        // are gated to tenured (excess-unit) positions.
        _add(bob, 1e18, 0);
        _swap(100e18);
        (,, loyaltyPool,,) = hook.pools(poolId);
        assertEq(loyaltyPool, (1e18 * 200) / 10_000, "parks until someone has tenure");

        // Once bob matures and syncs, the pool distributes to him.
        vm.roll(block.number + BOOST);
        _sync(bob, 0);
        _swap(100e18);
        (,, loyaltyPool,,) = hook.pools(poolId);
        assertEq(loyaltyPool, 0);
        assertGe(_pending(bob, 0), (1e18 * 200) / 10_000); // slash + swap fees, minus dust
    }

    // --------------------------------------------------------------------
    // Loyalty pool distribution and the 3x headline
    // --------------------------------------------------------------------

    function test_loyalty_pool_folds_into_next_swap() public {
        _add(alice, 1e18, 0);
        vm.roll(START_BLOCK + BOOST);
        _sync(alice, 0); // alice mature: holds all excess units

        _add(bob, 1e18, bytes32(uint256(9)));
        _remove(bob, 1e18, bytes32(uint256(9))); // same-block exit: 2% slash

        uint256 slashed = (1e18 * 200) / 10_000;
        vm.expectEmit(true, false, false, true);
        emit LoyaltyHook.LoyaltyDistributed(poolId, slashed);
        _swap(100e18);

        (,, uint256 loyaltyPool,,) = hook.pools(poolId);
        assertEq(loyaltyPool, 0);
        // Alice is the only tenured LP: she gets the swap fee and the whole slash.
        assertApproxEqAbs(_pending(alice, 0), (100e18 * uint256(FEE)) / 1_000_000 + slashed, 2);
    }

    function test_loyal_lp_earns_3x_fresh_lp() public {
        _add(alice, 1e18, 0);
        vm.roll(START_BLOCK + BOOST);
        _sync(alice, 0); // alice now weighs 3x
        _add(bob, 1e18, 0); // bob arrives fresh at 1x

        uint256 aliceBefore = _pending(alice, 0);
        _swap(100e18);

        uint256 aliceEarned = _pending(alice, 0) - aliceBefore;
        uint256 bobEarned = _pending(bob, 0);
        assertApproxEqAbs(aliceEarned, 3 * bobEarned, 3);
        assertGt(bobEarned, 0);
    }

    // --------------------------------------------------------------------
    // Milestones
    // --------------------------------------------------------------------

    function test_milestone_emits_at_half_and_full_tenure() public {
        _add(alice, 1e18, 0);

        vm.roll(START_BLOCK + BOOST / 2);
        vm.expectEmit(true, true, false, true);
        emit LoyaltyHook.LoyaltyMilestone(alice, poolId, 20_000);
        _sync(alice, 0);

        vm.roll(START_BLOCK + BOOST);
        vm.expectEmit(true, true, false, true);
        emit LoyaltyHook.LoyaltyMilestone(alice, poolId, 30_000);
        _sync(alice, 0);
    }

    function test_milestone_never_emits_twice() public {
        _add(alice, 1e18, 0);
        vm.roll(START_BLOCK + BOOST);
        _sync(alice, 0); // emits the 100% milestone

        vm.recordLogs();
        _sync(alice, 0);
        vm.roll(START_BLOCK + BOOST * 2);
        _sync(alice, 0);
        assertEq(vm.getRecordedLogs().length, 0);
    }

    function test_sync_of_unknown_position_is_noop() public {
        _sync(alice, 0); // no position: must not revert or create state
        (uint256 weightedLiquidity,,,,) = hook.pools(poolId);
        assertEq(weightedLiquidity, 0);
    }

    // --------------------------------------------------------------------
    // Access control and views
    // --------------------------------------------------------------------

    function test_hooks_reject_non_pool_manager() public {
        ModifyLiquidityParams memory p = _params(1e18, 0);
        vm.expectRevert();
        hook.beforeAddLiquidity(alice, key, p, "");

        vm.expectRevert();
        hook.beforeRemoveLiquidity(alice, key, _params(-1e18, 0), "");

        vm.expectRevert();
        hook.afterSwap(
            trader,
            key,
            SwapParams({zeroForOne: true, amountSpecified: -1e18, sqrtPriceLimitX96: 0}),
            BalanceDelta.wrap(0),
            ""
        );
    }

    function test_views_for_unknown_position() public view {
        bytes32 ghost = keccak256("ghost");
        assertEq(hook.currentMultiplierBps(ghost), TenureMath.BASE_MULT_BPS);
        assertEq(hook.currentSlashBps(ghost), TenureMath.MAX_SLASH_BPS);
        assertEq(hook.pendingFeesOf(poolId, ghost), 0);
    }

    function test_constructor_rejects_bad_deploy() public {
        // A plain deploy lands at an address without the permission bits, so
        // BaseHook's address validation rejects it before anything else runs.
        vm.expectRevert();
        new LoyaltyHook(IPoolManager(poolManager), BOOST);
    }

    function test_exact_output_swap_also_accrues() public {
        _add(alice, 1e18, 0);
        vm.prank(poolManager);
        hook.afterSwap(
            trader,
            key,
            SwapParams({zeroForOne: false, amountSpecified: int256(50e18), sqrtPriceLimitX96: 0}),
            BalanceDelta.wrap(0),
            ""
        );
        assertEq(_pending(alice, 0), (50e18 * uint256(FEE)) / 1_000_000);
    }
}
