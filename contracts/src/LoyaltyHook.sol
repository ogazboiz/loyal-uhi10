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

import {TenureMath} from "./libraries/TenureMath.sol";

/// @title LoyaltyHook
/// @notice Uniswap v4 hook that turns LP tenure into a fee-share multiplier.
///         See SPEC.md for the full mechanism, math, invariants, and attack model.
/// @dev Implementation status: STUB.
///      - Storage layout locked (SPEC §3.1)
///      - Constants locked (from TenureMath)
///      - Hook lifecycle wiring stubbed with TODO markers per SPEC §4
///      - Fee accumulator math delegated to TenureMath (already implemented + tested)
///      TODOs are the v4-specific calls that need to reference the deployed
///      PoolManager interface — fill in during Day 3 of ROADMAP.md.
contract LoyaltyHook is BaseHook, ReentrancyGuard {
    using PoolIdLibrary for PoolKey;

    // --------------------------------------------------------------------
    // Immutable config
    // --------------------------------------------------------------------

    /// @notice How many blocks it takes for a position to fully mature.
    ///         Set once at deploy. Unichain default: 30 days at 2s block time.
    uint256 public immutable BOOST_PERIOD_BLOCKS;

    // --------------------------------------------------------------------
    // Types
    // --------------------------------------------------------------------

    /// @notice Per-position state (SPEC §3.1).
    struct Position {
        uint64 depositBlock;      // Block of first (or post-reset) addLiquidity
        uint128 liquidity;        // Current liquidity held
        uint256 feeGrowthEntry;   // Cumulative fee-per-weighted-unit at last touch
        uint128 pendingFees;      // Accrued but unclaimed loyalty-weighted fees
    }

    /// @notice Per-pool aggregate state.
    struct PoolState {
        uint256 weightedLiquidity;          // sum(positionLiquidity * multiplier)
        uint256 feeGrowthPerWeightedUnit;   // cumulative fee / weightedLiquidity, ever (1e18-scaled)
        uint256 loyaltyPool;                // slashed liquidity awaiting distribution to stayers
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

    // --------------------------------------------------------------------
    // Hook lifecycle (SPEC §4)
    // --------------------------------------------------------------------

    /// @dev SPEC §4: on new position, record depositBlock. On existing position,
    ///      credit pending fees + weighted-average the new deposit block.
    function _beforeAddLiquidity(
        address, /* sender */
        PoolKey calldata, /* key */
        ModifyLiquidityParams calldata, /* params */
        bytes calldata /* hookData */
    ) internal override returns (bytes4) {
        // TODO Day 3:
        //   1. Compute positionKey = keccak256(sender, tickLower, tickUpper, salt)
        //   2. Load Position storage
        //   3. If depositBlock == 0: emit PositionOpened, set depositBlock = block.number
        //   4. If depositBlock != 0: credit pending fees to the position via
        //      accumulator delta, then weight-average the new depositBlock:
        //          newDepositBlock = (oldLiq * oldDeposit + newLiq * block.number) / totalLiq
        //   5. Update pool.weightedLiquidity for the new multiplier
        return this.beforeAddLiquidity.selector;
    }

    function _afterAddLiquidity(
        address, PoolKey calldata, ModifyLiquidityParams calldata, BalanceDelta, BalanceDelta, bytes calldata
    ) internal override returns (bytes4, BalanceDelta) {
        // TODO Day 3: refresh pool.weightedLiquidity from all positions
        //             (or incrementally with the delta from beforeAdd).
        return (this.afterAddLiquidity.selector, BalanceDelta.wrap(0));
    }

    /// @dev SPEC §4: credit pending fees, apply slash, redirect slashed amount
    ///      to loyaltyPool.
    function _beforeRemoveLiquidity(
        address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata
    ) internal override returns (bytes4) {
        // TODO Day 3:
        //   1. Compute positionKey
        //   2. Credit pending fees via accumulator delta
        //   3. Compute slashBps via TenureMath
        //   4. Apply slash: pool.loyaltyPool += slashedAmount; user receives (amount - slashedAmount)
        //   5. If liquidity goes to 0: clear the Position slot; else reset depositBlock (or keep? SPEC §3.5)
        //   6. Emit PositionClosed
        return this.beforeRemoveLiquidity.selector;
    }

    function _afterRemoveLiquidity(
        address, PoolKey calldata, ModifyLiquidityParams calldata, BalanceDelta, BalanceDelta, bytes calldata
    ) internal override returns (bytes4, BalanceDelta) {
        // TODO Day 3: update pool.weightedLiquidity.
        return (this.afterRemoveLiquidity.selector, BalanceDelta.wrap(0));
    }

    /// @dev SPEC §4: increment feeGrowthPerWeightedUnit by feeAmount /
    ///      weightedLiquidity, plus distribute any pending loyaltyPool.
    function _afterSwap(
        address, PoolKey calldata, SwapParams calldata, BalanceDelta, bytes calldata
    ) internal override returns (bytes4, int128) {
        // TODO Day 4:
        //   1. Read feeAmount from the swap delta (v4 provides amounts in the delta)
        //   2. pool.feeGrowthPerWeightedUnit += (feeAmount + pool.loyaltyPool) * 1e18 / pool.weightedLiquidity
        //   3. Zero out pool.loyaltyPool once distributed
        //   4. Emit FeesAccrued / LoyaltyDistributed as appropriate
        return (this.afterSwap.selector, 0);
    }
}
