// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "openzeppelin-uniswap-hooks/base/BaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {TenureMath} from "./libraries/TenureMath.sol";

/// @title LoyaltyHook
/// @notice Uniswap v4 hook that turns LP tenure into a fee-share multiplier.
///         See SPEC.md for the full mechanism, math, invariants, and attack model.
/// @dev Design decisions where SPEC §3-§4 left room:
///
///      1. All state transitions happen in the BEFORE hooks. The before-hooks
///         receive the full ModifyLiquidityParams, so the position key, the
///         liquidity delta, and the tenure math are all computable there in one
///         place. The after-hooks are no-ops kept for the SPEC §4 permission
///         surface (the mined hook address encodes them; dropping them would
///         change the deploy flags). Keeping accounting in a single hook per
///         action removes any before/after consistency window.
///
///      2. weightedLiquidity uses SNAPSHOT weights. A position contributes
///         `liquidity * multiplier(at last touch)` to the pool denominator,
///         stored in `weightedUnitsLast`. Recomputing every position's live
///         multiplier per block is impossible without iteration, so weights
///         refresh whenever the position is touched (add, remove, or the
///         public `syncPosition` poke). Fee settlement uses the SAME snapshot
///         weight that sat in the denominator, which keeps invariant §5.1
///         exact: fees credited never exceed fees accrued.
///
///      3. SPEC §3.2 ("multiplier resets on any removal") conflicts with
///         SPEC §3.5 ("partial moves are treated proportionally"). §3.5 wins:
///         a PARTIAL exit keeps depositBlock for the remaining liquidity and
///         only the withdrawn portion pays the slash. A FULL exit clears the
///         slot, so re-entry starts back at 1.00x. This is the proportional
///         treatment §3.5 asks for and it removes the griefing vector where a
///         1-wei withdrawal nukes a mature position's tenure.
///
///      4. Adding to an existing position weighted-averages depositBlock by
///         liquidity (SPEC §4), which dilutes tenure proportionally to the
///         new capital. Pending fees settle first at the old weight.
///
///      5. Fee custody is VIRTUAL for the MVP (SPEC §3.6). _afterSwap computes
///         the notional fee from |amountSpecified| * key.fee / 1e6 and tracks
///         accounting units only. The hook holds no tokens. Slash amounts are
///         the same accounting units; loyaltyPool folds into the accumulator
///         on the next swap.
///
///      6. `sender` in the liquidity hooks is the PoolManager caller (usually
///         a position router), matching how v4 periphery salts positions.
///         The position key is keccak256(sender, tickLower, tickUpper, salt)
///         per SPEC §3.1. Keys are global, not per-pool; one router position
///         per (range, salt) is assumed for the MVP.
///
///      7. LoyaltyMilestone emits at settlement touchpoints when a position
///         crosses 50% and 100% tenure. Only the highest newly-crossed
///         milestone emits, tracked in `lastMilestoneBps` so nothing emits
///         twice. Anyone can trigger a check for a passive LP via
///         `syncPosition`, which also refreshes the snapshot weight.
contract LoyaltyHook is BaseHook, ReentrancyGuard {
    using PoolIdLibrary for PoolKey;
    using SafeCast for uint256;

    // --------------------------------------------------------------------
    // Immutable config
    // --------------------------------------------------------------------

    /// @notice How many blocks it takes for a position to fully mature.
    ///         Set once at deploy. Unichain default: 30 days at 2s block time.
    uint256 public immutable BOOST_PERIOD_BLOCKS;

    /// @notice 1e18 scale for feeGrowthPerWeightedUnit.
    uint256 public constant SCALE = 1e18;

    // --------------------------------------------------------------------
    // Types
    // --------------------------------------------------------------------

    /// @notice Per-position state (SPEC §3.1).
    struct Position {
        uint64 depositBlock;        // Block of first (or post-reset) addLiquidity
        uint128 liquidity;          // Current liquidity held
        uint256 feeGrowthEntry;     // Cumulative fee-per-weighted-unit at last touch
        uint128 pendingFees;        // Accrued but unclaimed loyalty-weighted fees
        uint256 weightedUnitsLast;  // Snapshot weight currently in the pool denominator
        uint32 lastMilestoneBps;    // Highest tenure milestone emitted (0, 5000, 10000)
    }

    /// @notice Per-pool aggregate state.
    struct PoolState {
        uint256 weightedLiquidity;          // sum(positionLiquidity * multiplier) at snapshot
        uint256 feeGrowthPerWeightedUnit;   // cumulative fee / weightedLiquidity, ever (1e18-scaled)
        uint256 loyaltyPool;                // slashed units awaiting distribution to stayers
    }

    // --------------------------------------------------------------------
    // Storage
    // --------------------------------------------------------------------

    /// @notice positionKey => state.
    ///         positionKey = keccak256(owner, tickLower, tickUpper, salt).
    mapping(bytes32 => Position) public positions;

    /// @notice PoolId => aggregate state.
    mapping(PoolId => PoolState) public pools;

    // --------------------------------------------------------------------
    // Events
    // --------------------------------------------------------------------

    event PositionOpened(bytes32 indexed positionKey, PoolId indexed poolId, uint128 liquidity, uint64 depositBlock);
    event PositionResized(bytes32 indexed positionKey, uint128 newLiquidity, uint64 newDepositBlock);
    event PositionClosed(bytes32 indexed positionKey, uint128 slashedAmount, uint256 slashBps);
    event FeesAccrued(PoolId indexed poolId, uint256 amount, uint256 weightedLiquidity);
    event LoyaltyDistributed(PoolId indexed poolId, uint256 amount);
    event LoyaltyMilestone(address indexed lp, PoolId indexed poolId, uint256 multiplierBps);

    // --------------------------------------------------------------------
    // Errors
    // --------------------------------------------------------------------

    error BoostPeriodZero();

    // --------------------------------------------------------------------
    // Constructor
    // --------------------------------------------------------------------

    constructor(IPoolManager _poolManager, uint256 _boostPeriodBlocks) BaseHook(_poolManager) {
        if (_boostPeriodBlocks == 0) revert BoostPeriodZero();
        BOOST_PERIOD_BLOCKS = _boostPeriodBlocks;
    }

    // --------------------------------------------------------------------
    // Hook permissions
    // --------------------------------------------------------------------

    /// @dev v4 requires hook address bits to encode the permissions below.
    ///      Deploy via HookMiner CREATE2 salt search.
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: false,
            beforeAddLiquidity: true,
            afterAddLiquidity: true,
            beforeRemoveLiquidity: true,
            afterRemoveLiquidity: true,
            beforeSwap: false,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // --------------------------------------------------------------------
    // Views
    // --------------------------------------------------------------------

    /// @notice Compute the position key exactly as the hooks do.
    function positionKeyOf(address owner, int24 tickLower, int24 tickUpper, bytes32 salt)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(owner, tickLower, tickUpper, salt));
    }

    /// @notice Current tenure multiplier for a position, in bps.
    function currentMultiplierBps(bytes32 positionKey) external view returns (uint256) {
        Position memory p = positions[positionKey];
        if (p.depositBlock == 0) return TenureMath.BASE_MULT_BPS;
        return TenureMath.multiplierBps(p.depositBlock, block.number, BOOST_PERIOD_BLOCKS);
    }

    /// @notice Slash bps a position would pay if it exited right now.
    function currentSlashBps(bytes32 positionKey) external view returns (uint256) {
        Position memory p = positions[positionKey];
        if (p.depositBlock == 0) return TenureMath.MAX_SLASH_BPS;
        return TenureMath.slashBps(p.depositBlock, block.number, BOOST_PERIOD_BLOCKS);
    }

    /// @notice Settled plus unsettled pending fees for a position, in accounting units.
    function pendingFeesOf(PoolId poolId, bytes32 positionKey) external view returns (uint256) {
        Position memory p = positions[positionKey];
        PoolState memory pool = pools[poolId];
        uint256 unsettled = ((pool.feeGrowthPerWeightedUnit - p.feeGrowthEntry) * p.weightedUnitsLast) / SCALE;
        return uint256(p.pendingFees) + unsettled;
    }

    // --------------------------------------------------------------------
    // Public maintenance
    // --------------------------------------------------------------------

    /// @notice Settle a position's pending fees and refresh its snapshot weight
    ///         to the current tenure multiplier. Callable by anyone (a "poke");
    ///         all inputs are hashed into the position key so nothing can be
    ///         forged. Passive LPs (or keepers, or the demo frontend) use this
    ///         so a maturing position's 3x weight actually enters the pool
    ///         denominator without an add/remove.
    function syncPosition(PoolKey calldata key, address owner, int24 tickLower, int24 tickUpper, bytes32 salt)
        external
        nonReentrant
    {
        bytes32 positionKey = positionKeyOf(owner, tickLower, tickUpper, salt);
        Position storage p = positions[positionKey];
        if (p.depositBlock == 0) return; // nothing to sync
        PoolId poolId = key.toId();
        PoolState storage pool = pools[poolId];
        _settle(pool, p);
        _refreshWeight(pool, p);
        _checkMilestone(owner, poolId, p);
    }

    // --------------------------------------------------------------------
    // Hook lifecycle (SPEC §4)
    // --------------------------------------------------------------------

    /// @dev SPEC §4: on new position, record depositBlock. On existing position,
    ///      credit pending fees + weighted-average the new deposit block.
    ///      All add-side state transitions live here (design decision 1).
    function _beforeAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata /* hookData */
    ) internal override nonReentrant returns (bytes4) {
        bytes32 positionKey = positionKeyOf(sender, params.tickLower, params.tickUpper, params.salt);
        PoolId poolId = key.toId();
        PoolState storage pool = pools[poolId];
        Position storage p = positions[positionKey];

        uint128 addLiq = params.liquidityDelta > 0 ? uint256(params.liquidityDelta).toUint128() : 0;

        if (p.depositBlock == 0) {
            // New position. A zero-liquidity add opens nothing.
            if (addLiq == 0) return this.beforeAddLiquidity.selector;
            p.depositBlock = uint64(block.number);
            p.liquidity = addLiq;
            p.feeGrowthEntry = pool.feeGrowthPerWeightedUnit;
            p.weightedUnitsLast = TenureMath.weightedUnits(addLiq, TenureMath.BASE_MULT_BPS);
            pool.weightedLiquidity += p.weightedUnitsLast;
            emit PositionOpened(positionKey, poolId, addLiq, uint64(block.number));
        } else {
            // Existing position: settle at the old snapshot weight first.
            _settle(pool, p);
            _checkMilestone(sender, poolId, p);
            if (addLiq > 0) {
                // Liquidity-weighted average of the deposit block (SPEC §4):
                // tenure dilutes in proportion to the incoming capital.
                uint256 oldLiq = p.liquidity;
                uint256 newTotal = oldLiq + addLiq;
                // casting to uint64 is safe: the average of two block numbers
                // is itself a valid block number and block numbers fit uint64
                // forge-lint: disable-next-line(unsafe-typecast)
                uint64 newDepositBlock =
                    uint64((oldLiq * uint256(p.depositBlock) + uint256(addLiq) * block.number) / newTotal);
                p.depositBlock = newDepositBlock;
                p.liquidity = newTotal.toUint128();
                emit PositionResized(positionKey, p.liquidity, newDepositBlock);
            }
            _refreshWeight(pool, p);
        }

        return this.beforeAddLiquidity.selector;
    }

    /// @dev No-op. weightedLiquidity is already consistent: _beforeAddLiquidity
    ///      updated it incrementally (design decision 1).
    function _afterAddLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) internal override returns (bytes4, BalanceDelta) {
        return (this.afterAddLiquidity.selector, BalanceDelta.wrap(0));
    }

    /// @dev SPEC §4: credit pending fees, apply slash, redirect slashed amount
    ///      to loyaltyPool. All remove-side state transitions live here.
    function _beforeRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata /* hookData */
    ) internal override nonReentrant returns (bytes4) {
        bytes32 positionKey = positionKeyOf(sender, params.tickLower, params.tickUpper, params.salt);
        Position storage p = positions[positionKey];
        if (p.depositBlock == 0) return this.beforeRemoveLiquidity.selector; // untracked, nothing to do

        PoolId poolId = key.toId();
        PoolState storage pool = pools[poolId];

        // 1. Settle pending fees at the snapshot weight that earned them.
        _settle(pool, p);
        _checkMilestone(sender, poolId, p);

        // 2. Slash the withdrawn portion based on tenure.
        uint256 removeLiq = params.liquidityDelta < 0 ? uint256(-params.liquidityDelta) : 0;
        if (removeLiq > p.liquidity) removeLiq = p.liquidity;
        uint256 slashBpsNow = TenureMath.slashBps(p.depositBlock, block.number, BOOST_PERIOD_BLOCKS);
        (, uint256 slashAmount) = TenureMath.applySlash(removeLiq, slashBpsNow);
        if (slashAmount > 0) {
            pool.loyaltyPool += slashAmount;
        }
        emit PositionClosed(positionKey, slashAmount.toUint128(), slashBpsNow);

        // 3. Full exit clears the slot; partial exit keeps depositBlock for the
        //    remaining liquidity (design decision 3: SPEC §3.5 proportional
        //    treatment wins over §3.2's blanket reset).
        if (removeLiq == p.liquidity) {
            pool.weightedLiquidity -= p.weightedUnitsLast;
            delete positions[positionKey];
        } else {
            p.liquidity -= removeLiq.toUint128();
            _refreshWeight(pool, p);
        }

        return this.beforeRemoveLiquidity.selector;
    }

    /// @dev No-op. weightedLiquidity is already consistent: _beforeRemoveLiquidity
    ///      updated it incrementally (design decision 1).
    function _afterRemoveLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) internal override returns (bytes4, BalanceDelta) {
        return (this.afterRemoveLiquidity.selector, BalanceDelta.wrap(0));
    }

    /// @dev SPEC §4 + §3.6: VIRTUAL fee accounting. Compute the notional fee
    ///      from the swap size and the pool's fee tier, fold in any pending
    ///      loyaltyPool, and bump the 1e18-scaled accumulator. No tokens are
    ///      held by the hook in the MVP; see SPEC §3.6.
    function _afterSwap(
        address,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta,
        bytes calldata
    ) internal override nonReentrant returns (bytes4, int128) {
        PoolId poolId = key.toId();
        PoolState storage pool = pools[poolId];

        // Guard: with no weighted liquidity there is nobody to credit. Skip
        // accrual entirely and keep loyaltyPool intact for future LPs.
        if (pool.weightedLiquidity == 0) {
            return (this.afterSwap.selector, 0);
        }

        // Notional swap size. amountSpecified is negative for exact-input.
        uint256 notional =
            params.amountSpecified < 0 ? uint256(-params.amountSpecified) : uint256(params.amountSpecified);
        uint256 feeAmount = (notional * key.fee) / 1_000_000; // fee tier is in hundredths of a bip

        uint256 distribution = feeAmount;
        uint256 loyaltyAmount = pool.loyaltyPool;
        if (loyaltyAmount > 0) {
            distribution += loyaltyAmount;
            pool.loyaltyPool = 0;
        }

        if (distribution > 0) {
            pool.feeGrowthPerWeightedUnit += (distribution * SCALE) / pool.weightedLiquidity;
            emit FeesAccrued(poolId, feeAmount, pool.weightedLiquidity);
            if (loyaltyAmount > 0) {
                emit LoyaltyDistributed(poolId, loyaltyAmount);
            }
        }

        return (this.afterSwap.selector, 0);
    }

    // --------------------------------------------------------------------
    // Internal accounting
    // --------------------------------------------------------------------

    /// @dev Credit accrued fees to the position at its SNAPSHOT weight, which
    ///      is the weight that sat in the pool denominator while the fees
    ///      accrued (design decision 2). Then re-anchor the entry snapshot.
    function _settle(PoolState storage pool, Position storage p) internal {
        uint256 growthDelta = pool.feeGrowthPerWeightedUnit - p.feeGrowthEntry;
        if (growthDelta > 0 && p.weightedUnitsLast > 0) {
            p.pendingFees += ((growthDelta * p.weightedUnitsLast) / SCALE).toUint128();
        }
        p.feeGrowthEntry = pool.feeGrowthPerWeightedUnit;
    }

    /// @dev Swap the position's old snapshot weight for its current-multiplier
    ///      weight in the pool denominator.
    function _refreshWeight(PoolState storage pool, Position storage p) internal {
        uint256 mult = TenureMath.multiplierBps(p.depositBlock, block.number, BOOST_PERIOD_BLOCKS);
        uint256 newUnits = TenureMath.weightedUnits(p.liquidity, mult);
        pool.weightedLiquidity = pool.weightedLiquidity - p.weightedUnitsLast + newUnits;
        p.weightedUnitsLast = newUnits;
    }

    /// @dev Emit LoyaltyMilestone when the position crosses 50% or 100% tenure.
    ///      Only the highest newly-crossed milestone emits (design decision 7).
    function _checkMilestone(address lp, PoolId poolId, Position storage p) internal {
        uint256 elapsed = block.number > p.depositBlock ? block.number - p.depositBlock : 0;
        if (elapsed > BOOST_PERIOD_BLOCKS) elapsed = BOOST_PERIOD_BLOCKS;
        uint256 tenureBps = (elapsed * 10_000) / BOOST_PERIOD_BLOCKS;

        uint32 milestone;
        if (tenureBps >= 10_000) milestone = 10_000;
        else if (tenureBps >= 5_000) milestone = 5_000;
        else return;

        if (milestone > p.lastMilestoneBps) {
            p.lastMilestoneBps = milestone;
            emit LoyaltyMilestone(lp, poolId, TenureMath.multiplierBps(p.depositBlock, block.number, BOOST_PERIOD_BLOCKS));
        }
    }
}
