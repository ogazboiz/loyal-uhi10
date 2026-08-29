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

/// Unit suite for the custody edition. All swaps in this harness are
/// zeroForOne exact-input at a 1:1 price, so every hook fee lands in
/// currency1: fee ledgers below are single-currency by construction, and
/// pendingFees0 stays zero throughout.
contract LoyaltyHookTest is Test {
    using PoolIdLibrary for PoolKey;

    uint256 constant BOOST = 1_296_000;
    uint256 constant START_BLOCK = 1000;
    uint24 constant HOOK_FEE = 1000; // 0.10% in hundredths of a bip
    int24 constant TICK_LOWER = -600;
    int24 constant TICK_UPPER = 600;

    LoyaltyHook hook;
    MockPoolManager manager;
    PoolKey key;
    PoolId poolId;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    address trader = makeAddr("trader");

    /// Solvency ledger: every hook-fee unit skimmed (currency1).
    uint256 totalUnitsIn;
    /// Fees paid out on full exits and claims (currency1).
    uint256 settledOut;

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

        key = PoolKey({
            currency0: Currency.wrap(address(0x1111)),
            currency1: Currency.wrap(address(0x2222)),
            fee: 3000,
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
        vm.prank(address(manager));
        hook.beforeAddLiquidity(lp, key, p, "");
        vm.prank(address(manager));
        hook.afterAddLiquidity(lp, key, p, BalanceDelta.wrap(0), BalanceDelta.wrap(0), "");
    }

    function _remove(address lp, uint256 amount, bytes32 salt) internal {
        // Ledger what a full exit will pay out (fees survive the forfeit).
        bytes32 pk = hook.positionKeyOf(poolId, lp, TICK_LOWER, TICK_UPPER, salt);
        (, uint128 liq,,,,,,,,,,,) = hook.positions(pk);
        if (liq > 0 && amount >= liq) {
            (, uint256 fees1) = hook.pendingFeesOf(poolId, pk);
            (, uint256 forfeit1) = hook.previewForfeit(poolId, pk, amount);
            settledOut += fees1 - forfeit1;
        }

        ModifyLiquidityParams memory p = _params(-int256(amount), salt);
        vm.prank(address(manager));
        hook.beforeRemoveLiquidity(lp, key, p, "");
        vm.prank(address(manager));
        hook.afterRemoveLiquidity(lp, key, p, BalanceDelta.wrap(0), BalanceDelta.wrap(0), "");
    }

    /// zeroForOne exact-input at 1:1: swapper pays `amountIn` currency0 and
    /// receives `amountIn` currency1 pre-fee. The hook skims HOOK_FEE of the
    /// currency1 output.
    function _swap(uint256 amountIn) internal {
        (uint256 weighted,,,,,,,) = hook.pools(poolId);
        if (weighted > 0) {
            totalUnitsIn += (amountIn * HOOK_FEE) / 1_000_000;
        }
        vm.prank(address(manager));
        hook.afterSwap(
            trader,
            key,
            SwapParams({zeroForOne: true, amountSpecified: -int256(amountIn), sqrtPriceLimitX96: 0}),
            toBalanceDelta(-int128(int256(amountIn)), int128(int256(amountIn))),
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
        (, uint256 fees1) = hook.pendingFeesOf(poolId, _key(lp, salt));
        return fees1;
    }

    function _loyaltyPool() internal view returns (uint256) {
        (,,,, uint256 lp1,,,) = hook.pools(poolId);
        return lp1;
    }

    // --------------------------------------------------------------------
    // Lifecycle basics
    // --------------------------------------------------------------------

    function test_open_position_records_state() public {
        _add(alice, 1e18, 0);
        (uint64 depositBlock, uint128 liquidity,,,,, uint256 weightedUnitsLast,,,,,,) = hook.positions(_key(alice, 0));
        assertEq(depositBlock, START_BLOCK);
        assertEq(liquidity, 1e18);
        assertEq(weightedUnitsLast, 1e18); // 1.00x at open
        (uint256 weightedLiquidity,,,,,,,) = hook.pools(poolId);
        assertEq(weightedLiquidity, 1e18);
    }

    function test_zero_liquidity_add_opens_nothing() public {
        _add(alice, 0, 0);
        (uint64 depositBlock,,,,,,,,,,,,) = hook.positions(_key(alice, 0));
        assertEq(depositBlock, 0);
    }

    function test_remove_of_untracked_position_is_noop() public {
        _remove(alice, 1e18, 0); // must not revert
        assertEq(_loyaltyPool(), 0);
    }

    function test_weighted_average_deposit_block_on_add() public {
        _add(alice, 1e18, 0);
        vm.roll(START_BLOCK + 1000);
        _add(alice, 3e18, 0);
        (uint64 depositBlock, uint128 liquidity,,,,,,,,,,,) = hook.positions(_key(alice, 0));
        // (1e18 * 1000 + 3e18 * 2000) / 4e18 = 1750
        assertEq(depositBlock, START_BLOCK + 750);
        assertEq(liquidity, 4e18);
    }

    function test_partial_exit_keeps_deposit_block() public {
        _add(alice, 4e18, 0);
        vm.roll(START_BLOCK + 1000);
        _remove(alice, 1e18, 0);
        (uint64 depositBlock, uint128 liquidity,,,,,,,,,,,) = hook.positions(_key(alice, 0));
        assertEq(depositBlock, START_BLOCK); // tenure survives partial exit
        assertEq(liquidity, 3e18);
    }

    function test_full_exit_clears_slot() public {
        _add(alice, 1e18, 0);
        _remove(alice, 1e18, 0);
        (uint64 depositBlock,,,,,,,,,,,,) = hook.positions(_key(alice, 0));
        assertEq(depositBlock, 0);
        (uint256 weightedLiquidity,,,,,,,) = hook.pools(poolId);
        assertEq(weightedLiquidity, 0);
    }

    function test_hook_gate_rejects_non_manager() public {
        ModifyLiquidityParams memory p = _params(int256(1e18), 0);
        vm.expectRevert();
        hook.beforeAddLiquidity(alice, key, p, "");
    }

    // --------------------------------------------------------------------
    // Custody: skim, claims, payout
    // --------------------------------------------------------------------

    function test_swap_skims_hook_fee_as_claims() public {
        _add(alice, 1e18, 0);
        _swap(100e18);
        uint256 expectedFee = (100e18 * uint256(HOOK_FEE)) / 1_000_000;
        // Hook holds the skim as ERC-6909 claims on the manager.
        assertEq(manager.balanceOf(address(hook), Currency.unwrap(key.currency1).toUint()), expectedFee);
        assertEq(_pending(alice, 0), expectedFee);
    }

    function test_claim_transfers_claims_to_owner() public {
        _add(alice, 1e18, 0);
        _swap(100e18);
        uint256 expectedFee = (100e18 * uint256(HOOK_FEE)) / 1_000_000;

        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.claimFees(key, TICK_LOWER, TICK_UPPER, 0);
        assertEq(out0, 0);
        assertEq(out1, expectedFee);
        assertEq(manager.balanceOf(alice, Currency.unwrap(key.currency1).toUint()), expectedFee);
        assertEq(_pending(alice, 0), 0);
    }

    function test_claim_by_non_owner_gets_nothing() public {
        _add(alice, 1e18, 0);
        _swap(100e18);
        vm.prank(bob); // bob's derived key does not exist
        (uint256 out0, uint256 out1) = hook.claimFees(key, TICK_LOWER, TICK_UPPER, 0);
        assertEq(out0 + out1, 0);
    }

    function test_full_exit_auto_claims_surviving_fees() public {
        _add(alice, 1e18, 0);
        _swap(100e18);
        vm.roll(START_BLOCK + BOOST); // fully mature: zero forfeiture
        uint256 fees = _pending(alice, 0);
        _remove(alice, 1e18, 0);
        assertEq(manager.balanceOf(alice, Currency.unwrap(key.currency1).toUint()), fees);
        assertEq(_loyaltyPool(), 0);
    }

    function test_swap_with_no_liquidity_skims_nothing() public {
        _swap(100e18); // must not revert; nobody to credit, no skim
        (uint256 weightedLiquidity, uint256 feeGrowth0, uint256 feeGrowth1,,,,,) = hook.pools(poolId);
        assertEq(weightedLiquidity, 0);
        assertEq(feeGrowth0, 0);
        assertEq(feeGrowth1, 0);
        assertEq(manager.balanceOf(address(hook), Currency.unwrap(key.currency1).toUint()), 0);
    }

    // --------------------------------------------------------------------
    // Forfeiture (custody edition of the slash)
    // --------------------------------------------------------------------

    function test_same_block_exit_forfeits_all_fees() public {
        _add(alice, 1e18, 0);
        _swap(100e18);
        uint256 fees = _pending(alice, 0);
        assertGt(fees, 0);
        _remove(alice, 1e18, 0); // same block: 100% forfeit
        assertEq(_loyaltyPool(), fees);
        assertEq(manager.balanceOf(alice, Currency.unwrap(key.currency1).toUint()), 0);
    }

    function test_half_tenure_exit_forfeits_half() public {
        _add(alice, 1e18, 0);
        _swap(100e18);
        uint256 fees = _pending(alice, 0);
        vm.roll(START_BLOCK + BOOST / 2);
        _remove(alice, 1e18, 0);
        // Half tenure: forfeit 50% of unclaimed fees; the rest auto-claims.
        assertApproxEqAbs(_loyaltyPool(), fees / 2, 2);
        assertApproxEqAbs(manager.balanceOf(alice, Currency.unwrap(key.currency1).toUint()), fees / 2, 2);
    }

    function test_full_tenure_exit_forfeits_nothing() public {
        _add(alice, 1e18, 0);
        _swap(100e18);
        vm.roll(START_BLOCK + BOOST);
        _remove(alice, 1e18, 0);
        assertEq(_loyaltyPool(), 0);
    }

    function test_partial_exit_forfeits_only_withdrawn_share() public {
        _add(alice, 4e18, 0);
        _swap(100e18);
        uint256 fees = _pending(alice, 0);
        _remove(alice, 1e18, 0); // same block, 25% of liquidity: forfeit 100% of 25% of fees
        assertApproxEqAbs(_loyaltyPool(), fees / 4, 2);
        // Remaining 75% of fees still pending on the surviving position.
        assertApproxEqAbs(_pending(alice, 0), (fees * 3) / 4, 2);
    }

    function test_preview_forfeit_matches_actual() public {
        _add(alice, 1e18, 0);
        _swap(100e18);
        vm.roll(START_BLOCK + BOOST / 4);
        (, uint256 preview1) = hook.previewForfeit(poolId, _key(alice, 0), 1e18);
        _remove(alice, 1e18, 0);
        assertEq(_loyaltyPool(), preview1);
    }

    // --------------------------------------------------------------------
    // Loyalty pool: tenure-gated distribution
    // --------------------------------------------------------------------

    function test_loyalty_pool_distributes_to_tenured_only() public {
        _add(alice, 1e18, 0);
        vm.roll(START_BLOCK + BOOST);
        _sync(alice, 0); // alice mature: holds all excess units

        _add(bob, 1e18, bytes32(uint256(9)));
        _swap(100e18); // both earn swap fees
        uint256 bobFees = _pending(bob, bytes32(uint256(9)));
        _remove(bob, 1e18, bytes32(uint256(9))); // same-block-ish exit forfeits bob's fees

        uint256 aliceBefore = _pending(alice, 0);
        _swap(1e18); // distribution trigger
        uint256 aliceGain = _pending(alice, 0) - aliceBefore;
        // Alice captures bob's forfeited fees (plus her own tiny swap fee).
        assertGe(aliceGain, bobFees);
        assertEq(_loyaltyPool(), 0);
    }

    function test_loyalty_pool_parks_without_tenure() public {
        _add(alice, 1e18, 0);
        _swap(100e18);
        _remove(alice, 1e18, 0); // 100% forfeit funds the pool; pool now empty of LPs
        uint256 parked = _loyaltyPool();
        assertGt(parked, 0);

        _add(bob, 50e18, 0); // fresh 1x capital only
        _swap(10e18);
        assertEq(_loyaltyPool(), parked, "parks until someone has tenure");

        vm.roll(block.number + BOOST);
        _sync(bob, 0);
        _swap(1e18);
        assertEq(_loyaltyPool(), 0, "distributes once tenure exists");
    }

    // --------------------------------------------------------------------
    // SPEC §5 invariant 1: solvency (claims held >= claims owed)
    // --------------------------------------------------------------------

    function test_invariant1_solvency_through_mixed_activity() public {
        _add(alice, 5e18, 0);
        _add(bob, 3e18, 0);
        _swap(100e18);

        vm.roll(START_BLOCK + BOOST / 2);
        _add(carol, 2e18, 0);
        _swap(50e18);

        _remove(bob, 3e18, 0); // half-tenure exit: forfeits half its fee share
        _swap(200e18);

        vm.roll(START_BLOCK + BOOST + 10);
        _sync(alice, 0);
        _sync(carol, 0);
        _swap(75e18);
        _remove(alice, 5e18, 0); // free exit at full tenure

        uint256 owed = _pending(alice, 0) + _pending(bob, 0) + _pending(carol, 0) + _loyaltyPool();
        // Every skimmed unit is either owed to a position, parked in the
        // loyalty pool, or already paid out. Never over-committed.
        assertLe(owed + settledOut, totalUnitsIn);
        // Rounding is the only leak.
        assertGt(owed + settledOut, (totalUnitsIn * 99) / 100);
        // The manager's claim ledger agrees: hook holds what is owed.
        uint256 hookClaims = manager.balanceOf(address(hook), Currency.unwrap(key.currency1).toUint());
        assertGe(hookClaims, owed);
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
        _remove(carol, 8e18, 0); // carol's churn and forfeiture must not split alice/bob
        _swap(40e18);

        assertEq(_pending(alice, 0), _pending(bob, 0));
    }

    // --------------------------------------------------------------------
    // SPEC §5 invariant 6: monotonic accrual for a passive position
    // --------------------------------------------------------------------

    function test_invariant6_monotonic_accrual() public {
        _add(alice, 1e18, 0);
        uint256 last = 0;
        for (uint256 i = 1; i <= 5; i++) {
            vm.roll(START_BLOCK + i * (BOOST / 5));
            _swap(10e18);
            uint256 now_ = _pending(alice, 0);
            assertGe(now_, last);
            last = now_;
        }
        assertGt(last, 0);
    }

    // --------------------------------------------------------------------
    // The 3x headline
    // --------------------------------------------------------------------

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

    function test_weight_refresh_reaches_3x_at_full_tenure() public {
        _add(alice, 1e18, 0);
        vm.roll(START_BLOCK + BOOST);
        _sync(alice, 0);
        (uint256 weightedLiquidity,,,,,,,) = hook.pools(poolId);
        assertEq(weightedLiquidity, 3e18);
        assertEq(hook.currentMultiplierBps(_key(alice, 0)), TenureMath.MAX_MULT_BPS);
    }

    // --------------------------------------------------------------------
    // §7 attack: split positions gain nothing
    // --------------------------------------------------------------------

    function test_attack_split_positions_no_gain() public {
        _add(alice, 4e18, 0);
        // bob splits the same total across 4 salts
        for (uint256 i = 1; i <= 4; i++) {
            _add(bob, 1e18, bytes32(i));
        }
        _swap(100e18);
        uint256 bobTotal;
        for (uint256 i = 1; i <= 4; i++) {
            bobTotal += _pending(bob, bytes32(i));
        }
        assertApproxEqAbs(bobTotal, _pending(alice, 0), 4); // rounding dust only
    }

    // --------------------------------------------------------------------
    // Milestones + misc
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

    function test_milestone_does_not_double_emit() public {
        _add(alice, 1e18, 0);
        vm.roll(START_BLOCK + BOOST);
        _sync(alice, 0); // emits 100%
        vm.recordLogs();
        _sync(alice, 0); // must not emit again
        assertEq(vm.getRecordedLogs().length, 0);
    }

    function test_sync_of_unknown_position_is_noop() public {
        _sync(alice, bytes32(uint256(77))); // must not revert
    }

    function test_views_for_unknown_position() public view {
        bytes32 unknown = keccak256("nope");
        assertEq(hook.currentMultiplierBps(unknown), TenureMath.BASE_MULT_BPS);
        (uint256 f0, uint256 f1) = hook.pendingFeesOf(poolId, unknown);
        assertEq(f0 + f1, 0);
    }

    function test_constructor_rejects_bad_config() public {
        address anyAddr = address(uint160(0xB0) << 152);
        vm.expectRevert();
        deployCodeTo("LoyaltyHook.sol:LoyaltyHook", abi.encode(IPoolManager(address(manager)), 0, HOOK_FEE), anyAddr);
    }

    function test_constructor_rejects_oversized_fee() public {
        address anyAddr = address(uint160(0xB1) << 152);
        vm.expectRevert();
        deployCodeTo(
            "LoyaltyHook.sol:LoyaltyHook", abi.encode(IPoolManager(address(manager)), BOOST, uint24(20_000)), anyAddr
        );
    }

    // --------------------------------------------------------------------
    // currency0-side coverage: oneForZero swaps skim currency0
    // --------------------------------------------------------------------

    function test_one_for_zero_swap_skims_currency0() public {
        _add(alice, 1e18, 0);
        vm.prank(address(manager));
        hook.afterSwap(
            trader,
            key,
            SwapParams({zeroForOne: false, amountSpecified: -int256(100e18), sqrtPriceLimitX96: 0}),
            toBalanceDelta(int128(int256(100e18)), -int128(int256(100e18))),
            ""
        );
        uint256 expectedFee = (100e18 * uint256(HOOK_FEE)) / 1_000_000;
        assertEq(manager.balanceOf(address(hook), uint160(Currency.unwrap(key.currency0))), expectedFee);
        (uint256 f0,) = hook.pendingFeesOf(poolId, _key(alice, 0));
        assertEq(f0, expectedFee);
    }

    function test_currency0_forfeit_and_claim_paths() public {
        _add(alice, 1e18, 0);
        // Accrue currency0 fees via a oneForZero swap.
        vm.prank(address(manager));
        hook.afterSwap(
            trader,
            key,
            SwapParams({zeroForOne: false, amountSpecified: -int256(100e18), sqrtPriceLimitX96: 0}),
            toBalanceDelta(int128(int256(100e18)), -int128(int256(100e18))),
            ""
        );
        (uint256 f0,) = hook.pendingFeesOf(poolId, _key(alice, 0));
        assertGt(f0, 0);
        // Same-block exit forfeits the currency0 fees too.
        _remove(alice, 1e18, 0);
        (,,, uint256 loyaltyPool0,,,,) = hook.pools(poolId);
        assertEq(loyaltyPool0, f0);
    }

    function test_zero_amount_swap_is_noop() public {
        _add(alice, 1e18, 0);
        vm.prank(address(manager));
        hook.afterSwap(
            trader,
            key,
            SwapParams({zeroForOne: true, amountSpecified: 0, sqrtPriceLimitX96: 0}),
            toBalanceDelta(0, 0),
            ""
        );
        assertEq(_pending(alice, 0), 0);
    }
}

/// Small helper so Currency addresses can be used as ERC-6909 ids in asserts.
library CurrencyIdHelper {
    function toUint(address a) internal pure returns (uint256) {
        return uint160(a);
    }
}

using CurrencyIdHelper for address;
