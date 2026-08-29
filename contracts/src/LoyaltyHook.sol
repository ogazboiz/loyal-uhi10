// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "openzeppelin-uniswap-hooks/base/BaseHook.sol";
import {CurrencySettler} from "openzeppelin-uniswap-hooks/utils/CurrencySettler.sol";
import {IHookEvents} from "openzeppelin-uniswap-hooks/interfaces/IHookEvents.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IERC6909Claims} from "@uniswap/v4-core/src/interfaces/external/IERC6909Claims.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {TenureMath} from "./libraries/TenureMath.sol";

/// @title LoyaltyHook
/// @notice Uniswap v4 hook that turns LP tenure into a fee-share multiplier,
///         with REAL fee custody. The hook skims a flat hook fee from every
///         swap's unspecified currency (taken as ERC-6909 claims), distributes
///         it tenure-weighted (1.00x at deposit ramping to 3.00x over 30 days),
///         and makes accrued fees claimable. Early exits forfeit up to 100% of
///         the withdrawn share of unclaimed fees into a loyalty pool that only
///         tenured positions share. See SPEC.md v0.4.
///
/// @dev Design decisions:
///
///      1. All liquidity-side state transitions live in the BEFORE hooks;
///         the after-liquidity hooks are documented no-ops kept only for the
///         permission surface.
///
///      2. weightedLiquidity uses SNAPSHOT weights (liquidity * multiplier at
///         last touch). Weights refresh on add, remove, claim, or the
///         permissionless syncPosition poke. Fee settlement uses the same
///         snapshot weight that sat in the denominator, keeping solvency
///         exact. Until poked, a maturing position under-earns but never
///         over-earns.
///
///      3. Partial exits keep depositBlock for the remaining liquidity; only
///         a full exit clears the slot (proportional treatment; no 1-wei
///         griefing reset).
///
///      4. FEES FORGIVE, EXITS DON'T. The fee multiplier uses the blended
///         depositBlock, normalized to the 30-day cliff before blending so
///         banked tenure cannot be spent diluting fresh capital. The exit
///         forfeiture uses a RECENT BUCKET: all liquidity added within the
///         last BOOST window forfeits on the newest add's schedule; only the
///         matured core exits with its fees intact.
///
///      5. REAL CUSTODY. _afterSwap takes HOOK_FEE_PIPS of the unspecified
///         currency as ERC-6909 claims on the PoolManager (BaseHookFee
///         pattern). Accounting runs per currency. claimFees transfers claim
///         tokens to the position owner; full exits auto-claim. The pool's
///         own LP fee (key.fee) is untouched and outside this hook's scope.
///
///      6. Forfeited fees are the loyalty pool. Early exit forfeits
///         forfeitBps (100% at t=0, 0% at full tenure) of the withdrawn
///         share of unclaimed fees. Proceeds distribute through a second
///         accumulator over EXCESS units (weight above 1.00x), so fresh 1x
///         capital gets nothing and the pool parks until someone has tenure.
///
///      7. Position keys are pool-scoped:
///         keccak256(poolId, owner, tickLower, tickUpper, salt).
///
///      8. LoyaltyMilestone emits once per crossed threshold (50%, 100%) at
///         settlement touchpoints.
contract LoyaltyHook is BaseHook, IHookEvents, ReentrancyGuard {
    using PoolIdLibrary for PoolKey;
    using SafeCast for uint256;
    using CurrencySettler for Currency;

    // --------------------------------------------------------------------
    // Immutable config
    // --------------------------------------------------------------------

    /// @notice Blocks for a position to fully mature (Unichain: 30d at 2s).
    uint256 public immutable BOOST_PERIOD_BLOCKS;

    /// @notice Hook fee skimmed from every swap's unspecified currency, in
    ///         hundredths of a bip (1e6 = 100%). Independent of key.fee.
    uint24 public immutable HOOK_FEE_PIPS;

    /// @notice 1e18 scale for the growth accumulators.
    uint256 public constant SCALE = 1e18;

    /// @notice Upper bound sanity for HOOK_FEE_PIPS (1% max).
    uint24 public constant MAX_HOOK_FEE_PIPS = 10_000;

    // --------------------------------------------------------------------
    // Types
    // --------------------------------------------------------------------

    /// @notice Per-position state.
    struct Position {
        uint64 depositBlock;        // Blended tenure block (drives the FEE multiplier)
        uint128 liquidity;          // Current liquidity held
        uint256 feeGrowth0Entry;    // currency0 accumulator snapshot at last touch
        uint256 feeGrowth1Entry;    // currency1 accumulator snapshot at last touch
        uint128 pendingFees0;       // Claimable currency0 (ERC-6909 claim units)
        uint128 pendingFees1;       // Claimable currency1
        uint256 weightedUnitsLast;  // Snapshot weight in the pool denominator
        uint32 lastMilestoneBps;    // Highest tenure milestone emitted (0, 5000, 10000)
        uint128 recentLiquidity;    // Liquidity added within the last BOOST window (drives forfeiture)
        uint64 recentAddBlock;      // Clock of the newest add in the recent bucket
        uint256 bonusGrowth0Entry;  // bonus accumulator snapshots at last touch
        uint256 bonusGrowth1Entry;
        uint256 excessUnitsLast;    // Snapshot of (weightedUnitsLast - liquidity)
    }

    /// @notice Per-pool aggregate state.
    struct PoolState {
        uint256 weightedLiquidity;            // sum(liquidity * multiplier) at snapshot
        uint256 feeGrowth0PerWeightedUnit;    // hook-fee accumulators (1e18-scaled)
        uint256 feeGrowth1PerWeightedUnit;
        uint256 loyaltyPool0;                 // forfeited fees awaiting tenured distribution
        uint256 loyaltyPool1;
        uint256 excessLiquidity;              // sum(weightedUnitsLast - liquidity)
        uint256 bonusGrowth0PerExcessUnit;    // loyalty-pool accumulators (1e18-scaled)
        uint256 bonusGrowth1PerExcessUnit;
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
    event PositionClosed(bytes32 indexed positionKey, uint256 forfeit0, uint256 forfeit1, uint256 forfeitBps);
    event FeesClaimed(bytes32 indexed positionKey, address indexed to, uint256 amount0, uint256 amount1);
    event FeesAccrued(PoolId indexed poolId, uint256 amount0, uint256 amount1, uint256 weightedLiquidity);
    event LoyaltyDistributed(PoolId indexed poolId, uint256 amount0, uint256 amount1);
    event LoyaltyMilestone(address indexed lp, PoolId indexed poolId, uint256 multiplierBps);

    // --------------------------------------------------------------------
    // Errors
    // --------------------------------------------------------------------

    error BoostPeriodZero();
    error HookFeeTooLarge();

    // --------------------------------------------------------------------
    // Constructor
    // --------------------------------------------------------------------

    constructor(IPoolManager _poolManager, uint256 _boostPeriodBlocks, uint24 _hookFeePips) BaseHook(_poolManager) {
        if (_boostPeriodBlocks == 0) revert BoostPeriodZero();
        if (_hookFeePips > MAX_HOOK_FEE_PIPS) revert HookFeeTooLarge();
        BOOST_PERIOD_BLOCKS = _boostPeriodBlocks;
        HOOK_FEE_PIPS = _hookFeePips;
    }

    // --------------------------------------------------------------------
    // Hook permissions
    // --------------------------------------------------------------------

    /// @dev v4 requires hook address bits to encode the permissions below.
    ///      Deploy via HookMiner CREATE2 salt search. afterSwapReturnDelta is
    ///      what lets the hook actually take its fee (custody edition).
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
            afterSwapReturnDelta: true,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // --------------------------------------------------------------------
    // Views
    // --------------------------------------------------------------------

    /// @notice Compute the position key exactly as the hooks do. Pool-scoped.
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

    /// @notice Settled plus unsettled claimable fees for a position, both
    ///         currencies, covering the swap-fee and tenure-bonus streams.
    function pendingFeesOf(PoolId poolId, bytes32 positionKey) public view returns (uint256 fees0, uint256 fees1) {
        Position memory p = positions[positionKey];
        PoolState memory pool = pools[poolId];
        fees0 = uint256(p.pendingFees0)
            + ((pool.feeGrowth0PerWeightedUnit - p.feeGrowth0Entry) * p.weightedUnitsLast) / SCALE
            + ((pool.bonusGrowth0PerExcessUnit - p.bonusGrowth0Entry) * p.excessUnitsLast) / SCALE;
        fees1 = uint256(p.pendingFees1)
            + ((pool.feeGrowth1PerWeightedUnit - p.feeGrowth1Entry) * p.weightedUnitsLast) / SCALE
            + ((pool.bonusGrowth1PerExcessUnit - p.bonusGrowth1Entry) * p.excessUnitsLast) / SCALE;
    }

    /// @notice Exact fee forfeiture a withdrawal of `removeLiq` would pay
    ///         right now, split across the recent bucket (newest-add clock)
    ///         and the matured core (blended clock). Mirrors
    ///         _beforeRemoveLiquidity.
    function previewForfeit(PoolId poolId, bytes32 positionKey, uint256 removeLiq)
        external
        view
        returns (uint256 forfeit0, uint256 forfeit1)
    {
        Position memory p = positions[positionKey];
        if (p.depositBlock == 0 || p.liquidity == 0) return (0, 0);
        if (removeLiq > p.liquidity) removeLiq = p.liquidity;
        (uint256 fees0, uint256 fees1) = pendingFeesOf(poolId, positionKey);
        uint256 share0 = (fees0 * removeLiq) / p.liquidity;
        uint256 share1 = (fees1 * removeLiq) / p.liquidity;
        uint256 fBps = _blendedForfeitBps(p, removeLiq);
        forfeit0 = (share0 * fBps) / 10_000;
        forfeit1 = (share1 * fBps) / 10_000;
    }

    // --------------------------------------------------------------------
    // Claims
    // --------------------------------------------------------------------

    /// @notice Claim all settled and unsettled fees for the caller's position.
    ///         Fees pay out as ERC-6909 claim tokens on the PoolManager,
    ///         redeemable 1:1 for the underlying at any time. Ownership is
    ///         enforced by key derivation: only msg.sender's key matches.
    function claimFees(PoolKey calldata key, int24 tickLower, int24 tickUpper, bytes32 salt)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        PoolId poolId = key.toId();
        bytes32 positionKey = positionKeyOf(poolId, msg.sender, tickLower, tickUpper, salt);
        Position storage p = positions[positionKey];
        if (p.depositBlock == 0) return (0, 0);
        PoolState storage pool = pools[poolId];

        _settle(pool, p);
        _refreshWeight(pool, p);
        _checkMilestone(msg.sender, poolId, p);

        amount0 = p.pendingFees0;
        amount1 = p.pendingFees1;
        p.pendingFees0 = 0;
        p.pendingFees1 = 0;
        _payout(key, msg.sender, amount0, amount1);
        emit FeesClaimed(positionKey, msg.sender, amount0, amount1);
    }

    // --------------------------------------------------------------------
    // Public maintenance
    // --------------------------------------------------------------------

    /// @notice Settle a position's pending fees and refresh its snapshot
    ///         weight to the current tenure multiplier. Callable by anyone
    ///         (a "poke"); all inputs are hashed into the position key so
    ///         nothing can be forged. Passive LPs (or keepers, or the demo
    ///         frontend) use this so a maturing position's 3x weight actually
    ///         enters the pool denominator without an add/remove.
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
    // Hook lifecycle
    // --------------------------------------------------------------------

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
            p.feeGrowth0Entry = pool.feeGrowth0PerWeightedUnit;
            p.feeGrowth1Entry = pool.feeGrowth1PerWeightedUnit;
            p.bonusGrowth0Entry = pool.bonusGrowth0PerExcessUnit;
            p.bonusGrowth1Entry = pool.bonusGrowth1PerExcessUnit;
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
                // capital's tenure.
                uint64 baseBlock = p.depositBlock;
                if (block.number > BOOST_PERIOD_BLOCKS) {
                    uint64 floorBlock = uint64(block.number - BOOST_PERIOD_BLOCKS);
                    if (baseBlock < floorBlock) baseBlock = floorBlock;
                }
                // Liquidity-weighted average of the deposit block: FEE tenure
                // dilutes in proportion to the incoming capital.
                uint256 oldLiq = p.liquidity;
                uint256 newTotal = oldLiq + addLiq;
                // casting to uint64 is safe: the average of two block numbers
                // is itself a valid block number and block numbers fit uint64
                // forge-lint: disable-next-line(unsafe-typecast)
                uint64 newDepositBlock =
                    uint64((oldLiq * uint256(baseBlock) + uint256(addLiq) * block.number) / newTotal);
                p.depositBlock = newDepositBlock;
                p.liquidity = newTotal.toUint128();
                // FORFEITURE clock: everything added within the last BOOST
                // window shares the newest add's schedule. Conservative by
                // design; the matured core is unaffected.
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

    /// @dev No-op. State updated in _beforeAddLiquidity (design decision 1).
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

    function _beforeRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata /* hookData */
    ) internal override nonReentrant returns (bytes4) {
        PoolId poolId = key.toId();
        bytes32 positionKey = positionKeyOf(poolId, sender, params.tickLower, params.tickUpper, params.salt);
        Position storage p = positions[positionKey];
        if (p.depositBlock == 0) return this.beforeRemoveLiquidity.selector; // untracked

        PoolState storage pool = pools[poolId];

        // 1. Settle pending fees at the snapshot weight that earned them.
        _settle(pool, p);
        _checkMilestone(sender, poolId, p);

        // 2. Forfeit. Early exits forfeit up to 100% of the withdrawn share
        //    of unclaimed fees; the recent bucket pays the newest add's
        //    schedule, the matured core pays the blended schedule (usually 0).
        uint256 removeLiq = params.liquidityDelta < 0 ? uint256(-params.liquidityDelta) : 0;
        if (removeLiq > p.liquidity) removeLiq = p.liquidity;
        _matureRecentBucket(p);
        uint256 fBps = _blendedForfeitBps(p, removeLiq);
        uint256 share0 = (uint256(p.pendingFees0) * removeLiq) / p.liquidity;
        uint256 share1 = (uint256(p.pendingFees1) * removeLiq) / p.liquidity;
        uint256 forfeit0 = (share0 * fBps) / 10_000;
        uint256 forfeit1 = (share1 * fBps) / 10_000;
        if (forfeit0 > 0) {
            p.pendingFees0 -= forfeit0.toUint128();
            pool.loyaltyPool0 += forfeit0;
        }
        if (forfeit1 > 0) {
            p.pendingFees1 -= forfeit1.toUint128();
            pool.loyaltyPool1 += forfeit1;
        }
        uint256 fromRecent = removeLiq < p.recentLiquidity ? removeLiq : p.recentLiquidity;
        p.recentLiquidity -= fromRecent.toUint128();
        emit PositionClosed(positionKey, forfeit0, forfeit1, fBps);

        // 3. Full exit auto-claims the surviving fees and clears the slot;
        //    partial exit keeps depositBlock for the remaining liquidity.
        if (removeLiq == p.liquidity) {
            pool.weightedLiquidity -= p.weightedUnitsLast;
            pool.excessLiquidity -= p.excessUnitsLast;
            uint256 out0 = p.pendingFees0;
            uint256 out1 = p.pendingFees1;
            delete positions[positionKey];
            _payout(key, sender, out0, out1);
            emit FeesClaimed(positionKey, sender, out0, out1);
        } else {
            p.liquidity -= removeLiq.toUint128();
            _refreshWeight(pool, p);
        }

        return this.beforeRemoveLiquidity.selector;
    }

    /// @dev No-op. State updated in _beforeRemoveLiquidity (design decision 1).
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

    /// @dev REAL fee custody (BaseHookFee pattern): skim HOOK_FEE_PIPS of the
    ///      swap's unspecified currency, take it as ERC-6909 claims, credit
    ///      the per-currency weighted accumulator, and fold any parked
    ///      loyalty pool into the tenure-gated bonus accumulator.
    function _afterSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata /* hookData */
    ) internal override nonReentrant returns (bytes4, int128) {
        PoolId poolId = key.toId();
        PoolState storage pool = pools[poolId];

        int128 hookDelta = 0;
        if (pool.weightedLiquidity > 0 && HOOK_FEE_PIPS > 0) {
            hookDelta = _skimHookFee(sender, key, params, delta, poolId, pool);
        }

        // Forfeited fees distribute ONLY over excess-above-base units, so
        // 1.00x mercenary capital gets nothing from the loyalty pool. If
        // nobody has tenure yet, the pool parks.
        if (pool.excessLiquidity > 0 && (pool.loyaltyPool0 > 0 || pool.loyaltyPool1 > 0)) {
            uint256 l0 = pool.loyaltyPool0;
            uint256 l1 = pool.loyaltyPool1;
            pool.loyaltyPool0 = 0;
            pool.loyaltyPool1 = 0;
            if (l0 > 0) pool.bonusGrowth0PerExcessUnit += (l0 * SCALE) / pool.excessLiquidity;
            if (l1 > 0) pool.bonusGrowth1PerExcessUnit += (l1 * SCALE) / pool.excessLiquidity;
            emit LoyaltyDistributed(poolId, l0, l1);
        }

        return (this.afterSwap.selector, hookDelta);
    }

    // --------------------------------------------------------------------
    // Internal accounting
    // --------------------------------------------------------------------

    /// @dev Skim HOOK_FEE_PIPS of the swap's unspecified currency as ERC-6909
    ///      claims and credit the matching per-currency accumulator. Returns
    ///      the delta the hook reports back to the PoolManager.
    function _skimHookFee(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        PoolId poolId,
        PoolState storage pool
    ) internal returns (int128) {
        (Currency unspecified, int128 unspecifiedAmount) = (params.amountSpecified < 0 == params.zeroForOne)
            ? (key.currency1, delta.amount1())
            : (key.currency0, delta.amount0());
        if (unspecifiedAmount < 0) unspecifiedAmount = -unspecifiedAmount;
        if (unspecifiedAmount == 0) return 0;

        uint256 feeAmount = FullMath.mulDiv(uint256(uint128(unspecifiedAmount)), HOOK_FEE_PIPS, 1_000_000);
        if (feeAmount == 0) return 0;

        // Take the fee to the hook as ERC-6909 claims.
        unspecified.take(poolManager, address(this), feeAmount, true);
        if (unspecified == key.currency0) {
            pool.feeGrowth0PerWeightedUnit += (feeAmount * SCALE) / pool.weightedLiquidity;
            emit HookFee(PoolId.unwrap(poolId), sender, feeAmount.toUint128(), 0);
            emit FeesAccrued(poolId, feeAmount, 0, pool.weightedLiquidity);
        } else {
            pool.feeGrowth1PerWeightedUnit += (feeAmount * SCALE) / pool.weightedLiquidity;
            emit HookFee(PoolId.unwrap(poolId), sender, 0, feeAmount.toUint128());
            emit FeesAccrued(poolId, 0, feeAmount, pool.weightedLiquidity);
        }
        return int128(uint128(feeAmount));
    }

    /// @dev Credit accrued fees to the position at its SNAPSHOT weights, then
    ///      re-anchor all four entry snapshots.
    function _settle(PoolState storage pool, Position storage p) internal {
        uint256 w = p.weightedUnitsLast;
        if (w > 0) {
            uint256 d0 = pool.feeGrowth0PerWeightedUnit - p.feeGrowth0Entry;
            uint256 d1 = pool.feeGrowth1PerWeightedUnit - p.feeGrowth1Entry;
            if (d0 > 0) p.pendingFees0 += ((d0 * w) / SCALE).toUint128();
            if (d1 > 0) p.pendingFees1 += ((d1 * w) / SCALE).toUint128();
        }
        p.feeGrowth0Entry = pool.feeGrowth0PerWeightedUnit;
        p.feeGrowth1Entry = pool.feeGrowth1PerWeightedUnit;

        uint256 e = p.excessUnitsLast;
        if (e > 0) {
            uint256 b0 = pool.bonusGrowth0PerExcessUnit - p.bonusGrowth0Entry;
            uint256 b1 = pool.bonusGrowth1PerExcessUnit - p.bonusGrowth1Entry;
            if (b0 > 0) p.pendingFees0 += ((b0 * e) / SCALE).toUint128();
            if (b1 > 0) p.pendingFees1 += ((b1 * e) / SCALE).toUint128();
        }
        p.bonusGrowth0Entry = pool.bonusGrowth0PerExcessUnit;
        p.bonusGrowth1Entry = pool.bonusGrowth1PerExcessUnit;
    }

    /// @dev Swap the position's old snapshot weights for its current-multiplier
    ///      weights in both pool denominators.
    function _refreshWeight(PoolState storage pool, Position storage p) internal {
        uint256 mult = TenureMath.multiplierBps(p.depositBlock, block.number, BOOST_PERIOD_BLOCKS);
        uint256 newUnits = TenureMath.weightedUnits(p.liquidity, mult);
        uint256 newExcess = newUnits - p.liquidity; // mult >= 1.00x
        pool.weightedLiquidity = pool.weightedLiquidity - p.weightedUnitsLast + newUnits;
        pool.excessLiquidity = pool.excessLiquidity - p.excessUnitsLast + newExcess;
        p.weightedUnitsLast = newUnits;
        p.excessUnitsLast = newExcess;
    }

    /// @dev Fold away the recent bucket once it has fully matured.
    function _matureRecentBucket(Position storage p) internal {
        if (p.recentLiquidity > 0 && block.number - p.recentAddBlock >= BOOST_PERIOD_BLOCKS) {
            p.recentLiquidity = 0;
        }
    }

    /// @dev Liquidity-weighted forfeiture bps across the recent bucket and
    ///      the matured core for a withdrawal of `removeLiq`.
    function _blendedForfeitBps(Position memory p, uint256 removeLiq) internal view returns (uint256) {
        if (removeLiq == 0) return 0;
        uint256 recent = p.recentLiquidity;
        if (recent > 0 && block.number - p.recentAddBlock >= BOOST_PERIOD_BLOCKS) recent = 0;
        uint256 fromRecent = removeLiq < recent ? removeLiq : recent;
        uint256 fromCore = removeLiq - fromRecent;
        uint256 fRecent = TenureMath.forfeitBps(p.recentAddBlock, block.number, BOOST_PERIOD_BLOCKS);
        uint256 fCore = TenureMath.forfeitBps(p.depositBlock, block.number, BOOST_PERIOD_BLOCKS);
        return (fromRecent * fRecent + fromCore * fCore) / removeLiq;
    }

    /// @dev Pay out ERC-6909 claim tokens held by the hook to `to`.
    function _payout(PoolKey calldata key, address to, uint256 amount0, uint256 amount1) internal {
        if (amount0 > 0) {
            IERC6909Claims(address(poolManager)).transfer(to, key.currency0.toId(), amount0);
        }
        if (amount1 > 0) {
            IERC6909Claims(address(poolManager)).transfer(to, key.currency1.toId(), amount1);
        }
    }

    /// @dev Emit LoyaltyMilestone when the position crosses 50% or 100% tenure.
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
