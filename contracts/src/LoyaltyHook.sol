// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "openzeppelin-uniswap-hooks/base/BaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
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
///         The position key is keccak256(poolId, sender, tickLower, tickUpper,
///         salt): pool-scoped, so identical tuples on two pools sharing this
///         hook stay independent (audit fix).
///
///      7. LoyaltyMilestone emits at settlement touchpoints when a position
///         crosses 50% and 100% tenure. Only the highest newly-crossed
///         milestone emits, tracked in `lastMilestoneBps` so nothing emits
///         twice. Anyone can trigger a check for a passive LP via
///         `syncPosition`, which also refreshes the snapshot weight.
///
///      8. FEES FORGIVE, EXITS DON'T. The fee multiplier uses the blended
///         depositBlock (generous: top-ups inherit diluted tenure, normalized
///         to the 30-day cliff so banked tenure cannot be spent). The exit
///         slash uses a RECENT BUCKET: all liquidity added within the last
///         BOOST window pays the newest add's slash schedule; only the
///         matured core exits free. This kills the JIT-merge slash bypass
///         while leaving loyal top-ups their earned core (audit fix).
///
///      9. Slash proceeds are gated to tenure. The loyalty pool distributes
///         through a second accumulator over EXCESS units (weight above
///         1.00x), so fresh 1x capital gets nothing from slashes and the
///         pool parks until someone has tenure (audit fix).
///
///     10. Dynamic-fee pools accrue no virtual swap fees: their key.fee is a
///         flag, not a tier (audit fix).
contract LoyaltyHook is BaseHook, ReentrancyGuard {
    using PoolIdLibrary for PoolKey;
    using SafeCast for uint256;
    using LPFeeLibrary for uint24;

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

    /// @notice Per-position state (SPEC §3.1, extended in v0.3).
    struct Position {
        uint64 depositBlock;        // Blended tenure block (drives the FEE multiplier)
        uint128 liquidity;          // Current liquidity held
        uint256 feeGrowthEntry;     // Cumulative fee-per-weighted-unit at last touch
        uint128 pendingFees;        // Accrued but unclaimed loyalty-weighted fees
        uint256 weightedUnitsLast;  // Snapshot weight currently in the pool denominator
        uint32 lastMilestoneBps;    // Highest tenure milestone emitted (0, 5000, 10000)
        uint128 recentLiquidity;    // Liquidity added within the last BOOST window (drives the SLASH)
        uint64 recentAddBlock;      // Clock of the newest add in the recent bucket
        uint256 bonusGrowthEntry;   // Snapshot of bonusGrowthPerExcessUnit at last touch
        uint256 excessUnitsLast;    // Snapshot of (weightedUnitsLast - liquidity) in the pool excess denominator
    }

    /// @notice Per-pool aggregate state.
    struct PoolState {
        uint256 weightedLiquidity;          // sum(positionLiquidity * multiplier) at snapshot
        uint256 feeGrowthPerWeightedUnit;   // cumulative fee / weightedLiquidity, ever (1e18-scaled)
        uint256 loyaltyPool;                // slashed units awaiting distribution to tenured stayers
        uint256 excessLiquidity;            // sum(weightedUnitsLast - liquidity): tenure-bonus denominator
        uint256 bonusGrowthPerExcessUnit;   // cumulative loyaltyPool distributions / excessLiquidity (1e18-scaled)
    }

    // --------------------------------------------------------------------
    // Storage
    // --------------------------------------------------------------------

    /// @notice positionKey => state.
    ///         positionKey = keccak256(poolId, owner, tickLower, tickUpper, salt).
    mapping(bytes32 => Position) public positions;

    /// @notice PoolId => aggregate state.
    mapping(PoolId => PoolState) public pools;

    // --------------------------------------------------------------------
    // Events
    // --------------------------------------------------------------------

    event PositionOpened(bytes32 indexed positionKey, PoolId indexed poolId, uint128 liquidity, uint64 depositBlock);
    event PositionResized(bytes32 indexed positionKey, uint128 newLiquidity, uint64 newDepositBlock);
    event PositionClosed(bytes32 indexed positionKey, uint128 slashedAmount, uint256 slashBps);
    event FeesSettled(bytes32 indexed positionKey, uint256 units);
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

    /// @notice Compute the position key exactly as the hooks do. Scoped by
    ///         pool so identical (owner, range, salt) tuples on two pools
    ///         sharing this hook stay independent (audit fix: cross-pool
    ///         collision).
    function positionKeyOf(PoolId poolId, address owner, int24 tickLower, int24 tickUpper, bytes32 salt)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(poolId, owner, tickLower, tickUpper, salt));
    }

    /// @notice Current tenure multiplier for a position, in bps.
    function currentMultiplierBps(bytes32 positionKey) external view returns (uint256) {
        Position memory p = positions[positionKey];
        if (p.depositBlock == 0) return TenureMath.BASE_MULT_BPS;
        return TenureMath.multiplierBps(p.depositBlock, block.number, BOOST_PERIOD_BLOCKS);
    }

    /// @notice Slash bps the position's CORE (matured-blend) tranche would pay
    ///         if it exited right now. The recent bucket pays its own schedule;
    ///         use previewSlash for the exact amount on a given withdrawal.
    function currentSlashBps(bytes32 positionKey) external view returns (uint256) {
        Position memory p = positions[positionKey];
        if (p.depositBlock == 0) return TenureMath.MAX_SLASH_BPS;
        return TenureMath.slashBps(p.depositBlock, block.number, BOOST_PERIOD_BLOCKS);
    }

    /// @notice Exact slash a withdrawal of `removeLiq` would pay right now,
    ///         split across the recent bucket (newest-add clock) and the core
    ///         (blended clock). Mirrors _beforeRemoveLiquidity (audit fix:
    ///         JIT merge slash bypass).
    function previewSlash(bytes32 positionKey, uint256 removeLiq) external view returns (uint256 slashAmount) {
        Position memory p = positions[positionKey];
        if (p.depositBlock == 0) {
            (, slashAmount) = TenureMath.applySlash(removeLiq, TenureMath.MAX_SLASH_BPS);
            return slashAmount;
        }
        if (removeLiq > p.liquidity) removeLiq = p.liquidity;
        uint256 recent = p.recentLiquidity;
        if (recent > 0 && block.number - p.recentAddBlock >= BOOST_PERIOD_BLOCKS) recent = 0;
        uint256 fromRecent = removeLiq < recent ? removeLiq : recent;
        uint256 fromCore = removeLiq - fromRecent;
        (, uint256 s1) =
            TenureMath.applySlash(fromRecent, TenureMath.slashBps(p.recentAddBlock, block.number, BOOST_PERIOD_BLOCKS));
        (, uint256 s2) =
            TenureMath.applySlash(fromCore, TenureMath.slashBps(p.depositBlock, block.number, BOOST_PERIOD_BLOCKS));
        return s1 + s2;
    }

    /// @notice Settled plus unsettled pending fees for a position, in
    ///         accounting units. Covers both streams: the swap-fee accumulator
    ///         (all weighted units) and the tenure-bonus accumulator (excess
    ///         units only, fed by slash proceeds).
    function pendingFeesOf(PoolId poolId, bytes32 positionKey) external view returns (uint256) {
        Position memory p = positions[positionKey];
        PoolState memory pool = pools[poolId];
        uint256 unsettled = ((pool.feeGrowthPerWeightedUnit - p.feeGrowthEntry) * p.weightedUnitsLast) / SCALE;
        uint256 bonusUnsettled = ((pool.bonusGrowthPerExcessUnit - p.bonusGrowthEntry) * p.excessUnitsLast) / SCALE;
        return uint256(p.pendingFees) + unsettled + bonusUnsettled;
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
        PoolId poolId = key.toId();
        bytes32 positionKey = positionKeyOf(poolId, owner, tickLower, tickUpper, salt);
        Position storage p = positions[positionKey];
        if (p.depositBlock == 0) return; // nothing to sync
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
        PoolId poolId = key.toId();
        bytes32 positionKey = positionKeyOf(poolId, sender, params.tickLower, params.tickUpper, params.salt);
        PoolState storage pool = pools[poolId];
        Position storage p = positions[positionKey];

        uint128 addLiq = params.liquidityDelta > 0 ? uint256(params.liquidityDelta).toUint128() : 0;

        if (p.depositBlock == 0) {
            // New position. A zero-liquidity add opens nothing.
            if (addLiq == 0) return this.beforeAddLiquidity.selector;
            p.depositBlock = uint64(block.number);
            p.liquidity = addLiq;
            p.feeGrowthEntry = pool.feeGrowthPerWeightedUnit;
            p.bonusGrowthEntry = pool.bonusGrowthPerExcessUnit;
            p.weightedUnitsLast = TenureMath.weightedUnits(addLiq, TenureMath.BASE_MULT_BPS);
            // Fresh liquidity opens with zero excess (1.00x) and a full recent bucket.
            p.recentLiquidity = addLiq;
            p.recentAddBlock = uint64(block.number);
            pool.weightedLiquidity += p.weightedUnitsLast;
            emit PositionOpened(positionKey, poolId, addLiq, uint64(block.number));
        } else {
            // Existing position: settle at the old snapshot weight first.
            _settle(pool, p);
            _checkMilestone(sender, poolId, p);
            if (addLiq > 0) {
                _matureRecentBucket(p);
                // Normalize banked tenure to the cliff before blending: tenure
                // beyond BOOST_PERIOD_BLOCKS is worth exactly the cliff, so an
                // over-mature position cannot spend the excess diluting fresh
                // capital's tenure (audit fix: JIT merge).
                uint64 baseBlock = p.depositBlock;
                if (block.number > BOOST_PERIOD_BLOCKS) {
                    uint64 floorBlock = uint64(block.number - BOOST_PERIOD_BLOCKS);
                    if (baseBlock < floorBlock) baseBlock = floorBlock;
                }
                // Liquidity-weighted average of the deposit block (SPEC §4):
                // FEE tenure dilutes in proportion to the incoming capital.
                uint256 oldLiq = p.liquidity;
                uint256 newTotal = oldLiq + addLiq;
                // casting to uint64 is safe: the average of two block numbers
                // is itself a valid block number and block numbers fit uint64
                // forge-lint: disable-next-line(unsafe-typecast)
                uint64 newDepositBlock =
                    uint64((oldLiq * uint256(baseBlock) + uint256(addLiq) * block.number) / newTotal);
                p.depositBlock = newDepositBlock;
                p.liquidity = newTotal.toUint128();
                // SLASH clock: everything added within the last BOOST window
                // shares the newest add's schedule. Conservative by design;
                // the matured core is unaffected (audit fix: JIT merge).
                uint256 newRecent = uint256(p.recentLiquidity) + addLiq;
                if (newRecent > newTotal) newRecent = newTotal;
                p.recentLiquidity = newRecent.toUint128();
                p.recentAddBlock = uint64(block.number);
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
        PoolId poolId = key.toId();
        bytes32 positionKey = positionKeyOf(poolId, sender, params.tickLower, params.tickUpper, params.salt);
        Position storage p = positions[positionKey];
        if (p.depositBlock == 0) return this.beforeRemoveLiquidity.selector; // untracked, nothing to do

        PoolState storage pool = pools[poolId];

        // 1. Settle pending fees at the snapshot weight that earned them.
        _settle(pool, p);
        _checkMilestone(sender, poolId, p);

        // 2. Slash the withdrawn portion. Recent bucket pays on the newest
        //    add's clock; only the matured core uses the blended clock
        //    (audit fix: JIT merge slash bypass).
        uint256 removeLiq = params.liquidityDelta < 0 ? uint256(-params.liquidityDelta) : 0;
        if (removeLiq > p.liquidity) removeLiq = p.liquidity;
        _matureRecentBucket(p);
        uint256 fromRecent = removeLiq < p.recentLiquidity ? removeLiq : p.recentLiquidity;
        uint256 fromCore = removeLiq - fromRecent;
        (, uint256 slashRecent) = TenureMath.applySlash(
            fromRecent, TenureMath.slashBps(p.recentAddBlock, block.number, BOOST_PERIOD_BLOCKS)
        );
        (, uint256 slashCore) = TenureMath.applySlash(
            fromCore, TenureMath.slashBps(p.depositBlock, block.number, BOOST_PERIOD_BLOCKS)
        );
        uint256 slashAmount = slashRecent + slashCore;
        if (slashAmount > 0) {
            pool.loyaltyPool += slashAmount;
        }
        p.recentLiquidity -= fromRecent.toUint128();
        uint256 effectiveBps = removeLiq > 0 ? (slashAmount * 10_000) / removeLiq : 0;
        emit PositionClosed(positionKey, slashAmount.toUint128(), effectiveBps);

        // 3. Full exit clears the slot; partial exit keeps depositBlock for the
        //    remaining liquidity (design decision 3: SPEC §3.5 proportional
        //    treatment wins over §3.2's blanket reset). In virtual accounting
        //    a full exit settles the position's ledger: FeesSettled makes the
        //    payout-at-exit explicit before the slot clears (audit fix).
        if (removeLiq == p.liquidity) {
            pool.weightedLiquidity -= p.weightedUnitsLast;
            pool.excessLiquidity -= p.excessUnitsLast;
            emit FeesSettled(positionKey, p.pendingFees);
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

        // Dynamic-fee pools carry a flag bit, not a fee tier; treating the
        // flag as a tier inflates virtual fees ~8389x (audit fix). Such pools
        // accrue no virtual swap fees in the MVP.
        uint256 feeTier = key.fee.isDynamicFee() ? 0 : key.fee;

        // Swap fees distribute over ALL weighted units.
        if (feeTier > 0 && pool.weightedLiquidity > 0) {
            // Notional swap size. amountSpecified is negative for exact-input.
            uint256 notional =
                params.amountSpecified < 0 ? uint256(-params.amountSpecified) : uint256(params.amountSpecified);
            uint256 feeAmount = (notional * feeTier) / 1_000_000; // fee tier is in hundredths of a bip
            if (feeAmount > 0) {
                pool.feeGrowthPerWeightedUnit += (feeAmount * SCALE) / pool.weightedLiquidity;
                emit FeesAccrued(poolId, feeAmount, pool.weightedLiquidity);
            }
        }

        // Slash proceeds distribute ONLY over excess-above-base units, so
        // 1.00x mercenary capital gets nothing from the loyalty pool
        // (audit fix: JIT skim). If nobody has tenure yet, the pool parks.
        uint256 loyaltyAmount = pool.loyaltyPool;
        if (loyaltyAmount > 0 && pool.excessLiquidity > 0) {
            pool.loyaltyPool = 0;
            pool.bonusGrowthPerExcessUnit += (loyaltyAmount * SCALE) / pool.excessLiquidity;
            emit LoyaltyDistributed(poolId, loyaltyAmount);
        }

        return (this.afterSwap.selector, 0);
    }

    // --------------------------------------------------------------------
    // Internal accounting
    // --------------------------------------------------------------------

    /// @dev Credit accrued fees to the position at its SNAPSHOT weights, which
    ///      are the weights that sat in the pool denominators while the fees
    ///      accrued (design decision 2). Then re-anchor both entry snapshots.
    function _settle(PoolState storage pool, Position storage p) internal {
        uint256 growthDelta = pool.feeGrowthPerWeightedUnit - p.feeGrowthEntry;
        if (growthDelta > 0 && p.weightedUnitsLast > 0) {
            p.pendingFees += ((growthDelta * p.weightedUnitsLast) / SCALE).toUint128();
        }
        p.feeGrowthEntry = pool.feeGrowthPerWeightedUnit;

        // Tenure-bonus stream: slash proceeds accrue only to excess units.
        uint256 bonusDelta = pool.bonusGrowthPerExcessUnit - p.bonusGrowthEntry;
        if (bonusDelta > 0 && p.excessUnitsLast > 0) {
            p.pendingFees += ((bonusDelta * p.excessUnitsLast) / SCALE).toUint128();
        }
        p.bonusGrowthEntry = pool.bonusGrowthPerExcessUnit;
    }

    /// @dev Swap the position's old snapshot weights for its current-multiplier
    ///      weights in both pool denominators.
    function _refreshWeight(PoolState storage pool, Position storage p) internal {
        uint256 mult = TenureMath.multiplierBps(p.depositBlock, block.number, BOOST_PERIOD_BLOCKS);
        uint256 newUnits = TenureMath.weightedUnits(p.liquidity, mult);
        uint256 newExcess = newUnits - p.liquidity; // mult >= 1.00x, so newUnits >= liquidity
        pool.weightedLiquidity = pool.weightedLiquidity - p.weightedUnitsLast + newUnits;
        pool.excessLiquidity = pool.excessLiquidity - p.excessUnitsLast + newExcess;
        p.weightedUnitsLast = newUnits;
        p.excessUnitsLast = newExcess;
    }

    /// @dev Fold away the recent bucket once it has fully matured: liquidity
    ///      added more than BOOST_PERIOD_BLOCKS ago exits on the core clock.
    function _matureRecentBucket(Position storage p) internal {
        if (p.recentLiquidity > 0 && block.number - p.recentAddBlock >= BOOST_PERIOD_BLOCKS) {
            p.recentLiquidity = 0;
        }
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
