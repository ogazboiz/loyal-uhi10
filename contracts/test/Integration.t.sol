// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {LoyaltyHook} from "../src/LoyaltyHook.sol";

/// End-to-end tests against the REAL v4 PoolManager: pool initialized with
/// the hook, liquidity added and removed through the canonical
/// PoolModifyLiquidityTest router, swaps through PoolSwapTest. Proves the
/// hook works in its actual runtime, not just against a mock caller.
contract IntegrationTest is Test, Deployers {
    uint256 constant BOOST = 1_296_000;
    uint256 constant START_BLOCK = 1000;
    uint24 constant HOOK_FEE = 1000; // 0.10%
    int24 constant TICK_LOWER = -60;
    int24 constant TICK_UPPER = 60;

    LoyaltyHook hook;
    PoolId poolId;

    function setUp() public {
        vm.roll(START_BLOCK);
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        uint160 flags = uint160(
            Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );
        address hookAddr = address(uint160(0x4444 << 144) | flags);
        deployCodeTo("LoyaltyHook.sol:LoyaltyHook", abi.encode(manager, BOOST, HOOK_FEE), hookAddr);
        hook = LoyaltyHook(hookAddr);

        (key,) = initPool(currency0, currency1, IHooks(hookAddr), 3000, SQRT_PRICE_1_1);
        poolId = key.toId();
    }

    function _routerKey() internal view returns (bytes32) {
        return hook.positionKeyOf(poolId, address(modifyLiquidityRouter), TICK_LOWER, TICK_UPPER, 0);
    }

    function _addLiquidity(int256 amount) internal {
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: TICK_LOWER, tickUpper: TICK_UPPER, liquidityDelta: amount, salt: 0}),
            ""
        );
    }

    function _fees(bytes32 pk) internal view returns (uint256 f0, uint256 f1) {
        return hook.pendingFeesOf(poolId, pk);
    }

    /// The whole demo loop against the real manager: add liquidity, swap,
    /// fees accrue as real ERC-6909 claims, position tracked correctly.
    function test_e2e_add_swap_accrues_real_claims() public {
        _addLiquidity(1000e18);

        (uint64 depositBlock, uint128 liquidity,,,,,,,,,,,) = hook.positions(_routerKey());
        assertEq(depositBlock, START_BLOCK);
        assertEq(liquidity, 1000e18);

        // Real swap through the real router: exact-input 1e18 currency0.
        swap(key, true, -1e18, "");

        // The hook holds a real ERC-6909 claim balance on the real manager.
        uint256 hookClaims = manager.balanceOf(address(hook), currency1.toId());
        assertGt(hookClaims, 0, "hook skimmed a real claim balance");

        // And the position is owed that amount minus accumulator floor-
        // rounding dust. The hook must never owe MORE than it holds.
        (, uint256 f1) = _fees(_routerKey());
        assertLe(f1, hookClaims, "never over-committed");
        assertApproxEqAbs(f1, hookClaims, 1e4, "dust only");
    }

    /// Same-block exit forfeits 100% of accrued fees into the loyalty pool.
    function test_e2e_same_block_exit_forfeits() public {
        _addLiquidity(1000e18);
        swap(key, true, -1e18, "");
        (, uint256 feesBefore) = _fees(_routerKey());
        assertGt(feesBefore, 0);

        _addLiquidity(-1000e18); // full exit, same block

        (,,,, uint256 loyaltyPool1,,,) = hook.pools(poolId);
        assertEq(loyaltyPool1, feesBefore, "100% forfeit at zero tenure");
        (uint64 depositBlock,,,,,,,,,,,,) = hook.positions(_routerKey());
        assertEq(depositBlock, 0, "slot cleared");
    }

    /// Full-tenure exit pays out real claims to the position owner (the
    /// canonical liquidity router in this harness).
    function test_e2e_mature_exit_pays_real_claims() public {
        _addLiquidity(1000e18);
        swap(key, true, -1e18, "");
        (, uint256 fees1) = _fees(_routerKey());

        vm.roll(START_BLOCK + BOOST); // fully mature
        _addLiquidity(-1000e18); // full exit: zero forfeit, auto-claim

        uint256 routerClaims = manager.balanceOf(address(modifyLiquidityRouter), currency1.toId());
        assertEq(routerClaims, fees1, "matured exit auto-claims real ERC-6909 tokens");
        (,,,, uint256 loyaltyPool1,,,) = hook.pools(poolId);
        assertEq(loyaltyPool1, 0);
    }

    /// claimFees pays the caller-derived position; the tenure multiplier
    /// reaches 3x through the real flow.
    function test_e2e_claim_and_3x_weight() public {
        _addLiquidity(1000e18);
        swap(key, true, -1e18, "");

        vm.roll(START_BLOCK + BOOST);
        hook.syncPosition(key, address(modifyLiquidityRouter), TICK_LOWER, TICK_UPPER, 0);
        assertEq(hook.currentMultiplierBps(_routerKey()), 30_000, "3x at full tenure");

        (, uint256 owed) = _fees(_routerKey());
        vm.prank(address(modifyLiquidityRouter));
        (, uint256 claimed1) = hook.claimFees(key, TICK_LOWER, TICK_UPPER, 0);
        assertEq(claimed1, owed);
        assertEq(manager.balanceOf(address(modifyLiquidityRouter), currency1.toId()), owed);
    }

    /// Two-LP story through the real manager: mature LP earns 3x a fresh
    /// LP on the same swap volume. Uses two different salts to keep two
    /// separate positions under the shared router owner.
    function test_e2e_loyal_earns_3x_fresh() public {
        // LP A opens and matures.
        _addLiquidity(1000e18);
        vm.roll(START_BLOCK + BOOST);
        hook.syncPosition(key, address(modifyLiquidityRouter), TICK_LOWER, TICK_UPPER, 0);

        // LP B opens fresh under a different salt.
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: TICK_LOWER,
                tickUpper: TICK_UPPER,
                liquidityDelta: 1000e18,
                salt: bytes32(uint256(1))
            }),
            ""
        );

        (, uint256 aBefore) = _fees(_routerKey());
        swap(key, true, -1e18, "");
        (, uint256 aAfter) = _fees(_routerKey());
        bytes32 freshKey =
            hook.positionKeyOf(poolId, address(modifyLiquidityRouter), TICK_LOWER, TICK_UPPER, bytes32(uint256(1)));
        (, uint256 bFees) = hook.pendingFeesOf(poolId, freshKey);

        assertGt(bFees, 0);
        assertApproxEqAbs(aAfter - aBefore, 3 * bFees, 3, "mature LP earns 3x on real swaps");
    }
}
