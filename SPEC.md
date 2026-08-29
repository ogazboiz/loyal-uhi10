# LOYAL Spec

Version 0.4. Locked before code. Any deviation must update this file first.

Changes in 0.2: added sections 3.5 implementation notes and 3.6 (virtual fee custody). Per-position storage gains two implementation fields beyond the 3.1 table: `weightedUnitsLast` (snapshot weight in the pool denominator) and `lastMilestoneBps` (highest tenure milestone emitted).

Changes in 0.4 (custody edition): the hook takes REAL custody. `afterSwap` skims a flat hook fee (`HOOK_FEE_PIPS`, deployed at 10 bps) from every swap's unspecified currency as ERC-6909 claims via `afterSwapReturnDelta` (the pool's own LP fee is untouched and out of scope). Accounting runs per currency (two fee accumulators, two bonus accumulators). The exit slash becomes FEE FORFEITURE: early exits forfeit `forfeitBps` (100% at t=0, linearly to 0% at full tenure, recent-bucket rules unchanged) of the withdrawn share of unclaimed fees; forfeits fund the loyalty pool in real claims. `claimFees` pays the position owner in ERC-6909 claim tokens redeemable 1:1 at the PoolManager; full exits auto-claim. Dynamic-fee pools need no special-casing anymore since `key.fee` is no longer used for accounting. Verified end-to-end against the real v4 PoolManager in test/Integration.t.sol.

Changes in 0.3 (post-audit): position keys are pool-scoped (section 3.1). Exit slash uses a recent-liquidity bucket and tenure normalizes at the cliff before blending (section 3.4b), closing the JIT-merge slash bypass. Slash proceeds distribute through a tenure-gated bonus accumulator (section 3.4c), closing the JIT skim of the loyalty pool. Dynamic-fee pools accrue no virtual fees (section 3.6). Full exits emit `FeesSettled` making virtual payout-at-exit explicit. Storage gains `recentLiquidity`, `recentAddBlock`, `bonusGrowthEntry`, `excessUnitsLast` per position and `excessLiquidity`, `bonusGrowthPerExcessUnit` per pool.

## 1. Problem

LP fees on Uniswap pools are shared pro-rata by active liquidity. This treats a position deposited five minutes ago and a position deposited three months ago as equivalent for fee accounting. Mercenary LPs exploit this: they deposit only when yield spikes, capture fees for hours or days, and withdraw. Long-term LPs — the LPs who actually provide depth across market cycles — earn the same rate as the tourists.

Consequences observed in Uniswap v3 / v4 data:
- Mercenary rotation destroys pool depth on volatile pairs when incentives dry up
- Long-tail assets lose LPs first, worsening slippage and driving volume to CEXes
- No LP has a real economic reason to stay through a drawdown

## 2. Non-goals

- LOYAL is not an IL insurance hook. It does not compensate for price divergence.
- LOYAL is not a fee-tier hook. Pool fee tier stays whatever the pool creator picked.
- LOYAL does not require an oracle. Everything is computable from block numbers and pool state.
- LOYAL does not fight MEV directly. Sustainable Liquidity is the theme match; MEV protection is out of scope for v1.

## 3. Core mechanism

### 3.1 Per-position state

Every LP position, keyed by `keccak256(poolId, owner, tickLower, tickUpper, salt)` (pool-scoped so identical tuples on two pools sharing the hook stay independent), tracks:

| Field | Type | Meaning |
|---|---|---|
| `depositBlock` | uint64 | Block number of the first (or most recent post-reset) `addLiquidity` |
| `liquidity` | uint128 | Current liquidity held by this position |
| `feeGrowthEntry` | uint256 | Cumulative fee-per-weighted-unit at deposit time (accumulator snapshot) |
| `pendingFees` | uint128 | Accrued but unclaimed loyalty-weighted fees |

### 3.2 Tenure multiplier

```
BOOST_PERIOD_BLOCKS = 30 days worth of L2 blocks (Unichain: ~1_296_000 at 2s block time)
MAX_MULT_BPS       = 30_000   // 3.00x
BASE_MULT_BPS      = 10_000   // 1.00x

blocksSince = currentBlock - depositBlock
tenureBps   = min(BOOST_PERIOD_BLOCKS, blocksSince) * (MAX_MULT_BPS - BASE_MULT_BPS) / BOOST_PERIOD_BLOCKS
multiplierBps = BASE_MULT_BPS + tenureBps   // in [10_000, 30_000]
```

Multiplier at deposit: 1.00x. Multiplier after 15 days: 2.00x. Multiplier at 30 days and after: 3.00x. Multiplier resets to 1.00x on any partial or full removal.

### 3.3 Fee accumulator (weighted)

Standard fee-per-share pattern, but the "share" is `liquidity * multiplier` rather than raw liquidity.

Global state per pool:
- `weightedLiquidity` — sum of `positionLiquidity * currentMultiplier` across all positions
- `feeGrowthPerWeightedUnit` — cumulative fee amount divided by `weightedLiquidity`, ever

Per-position:
- On any interaction that would change the position, snapshot `feeGrowthPerWeightedUnit`, credit `pendingFees += (currentSnapshot - feeGrowthEntry) * liquidity * multiplier / SCALE`, then update `feeGrowthEntry` to current.

### 3.4 Exit slash

```
MAX_SLASH_BPS = 200   // 2.00%
tenureFraction = min(1e18, blocksSince * 1e18 / BOOST_PERIOD_BLOCKS)
slashBps       = MAX_SLASH_BPS * (1e18 - tenureFraction) / 1e18
```

Slash examples:
- Exit at day 0: 2.00% slashed
- Exit at day 15: 1.00% slashed
- Exit at day 30 or later: 0.00% slashed (free exit)

Slashed liquidity is redirected into the pool's `loyaltyPool` bucket, which distributes on the next swap through the tenure-gated bonus accumulator (section 3.4c).

### 3.4b Recent-liquidity bucket (v0.3)

Fees forgive, exits do not. The FEE multiplier uses the blended `depositBlock`. The EXIT SLASH uses a recent bucket:

- Every add places its liquidity in the position's recent bucket and resets the bucket clock (`recentAddBlock`) to the current block. All liquidity added within the last `BOOST_PERIOD_BLOCKS` shares the newest add's slash schedule.
- Once `BOOST_PERIOD_BLOCKS` pass without an add, the bucket matures and folds into the core.
- On removal, the withdrawn amount draws from the recent bucket first (slash on the bucket clock), then from the matured core (slash on the blended clock, normally 0).

Blending is normalized at the cliff: before averaging, tenure credit beyond `BOOST_PERIOD_BLOCKS` counts as exactly the cliff, so an over-mature position cannot spend banked tenure diluting fresh capital.

Closed exploit: merging JIT capital into an over-mature position previously inherited a blended `depositBlock` still past the cliff, exiting slash-free at 3x. Now the JIT tranche always pays its own full schedule; the matured core still exits free.

Accepted, quantified residual: a top-up inherits the blended FEE multiplier, so capital X added to mature capital M earns close to 3x on fees immediately. The boost is bounded by dilution (overall multiplier = 1 + 2·M/(M+X) at the cliff): to boost X you must already hold mature capital well above X, which is exactly the loyalty being rewarded. The slash side is not inheritable.

### 3.4c Tenure-gated bonus accumulator (v0.3)

Slash proceeds distribute only to tenured positions. The pool tracks `excessLiquidity` (the sum of each position's snapshot weight above its raw liquidity, i.e. the tenure bonus portion) and a second accumulator `bonusGrowthPerExcessUnit`. On each swap, the pending `loyaltyPool` folds into this bonus accumulator; positions accrue from it in proportion to their excess units.

A fresh 1.00x position has zero excess units and receives nothing from slashes. If no position has tenure, the loyalty pool parks until someone does.

### 3.5 Rebalancing between ranges

If an LP moves liquidity between tick ranges, the previous position closes (triggering slash if under-tenure) and a new position opens with a fresh `depositBlock`. Concentrated LPs are penalized less by making sure that partial moves are treated proportionally, not as a full close.

Implementation notes (v0.2):

- `weightedLiquidity` uses snapshot weights: a position contributes `liquidity * multiplier(at last touch)` to the denominator, refreshed whenever the position is touched (add, remove, or the permissionless `syncPosition` poke). Fee settlement uses the same snapshot weight that sat in the denominator, which keeps invariant 5.1 exact.
- Partial exits keep `depositBlock` for the remaining liquidity (the proportional rule above wins over the blanket reset wording in section 3.2). Only a full exit clears the slot and resets tenure.

### 3.6 Fee custody (MVP note)

The MVP does not take custody of swap fees. In v4, a hook only observes swap deltas; taking a cut requires the `afterSwapReturnDelta` permission (skimming) or a donate flow. LOYAL v1 declares neither.

Instead, `afterSwap` runs VIRTUAL fee accounting:

- The notional fee is computed from the swap size and the pool's fee tier: `fee = |amountSpecified| * poolKey.fee / 1_000_000`.
- That amount, plus any pending `loyaltyPool` balance, is folded into `feeGrowthPerWeightedUnit` (1e18-scaled) as accounting units.
- Positions accrue `pendingFees` in these units. No tokens sit in the hook, and `pendingFees` is not claimable as tokens in v1.

Slash amounts are the same accounting units: the slash is recorded against the withdrawn liquidity and credited to `loyaltyPool`, but no liquidity is actually confiscated on-chain in the MVP.

What the virtual ledger proves: the tenure-weighted distribution math, the slash-to-loyalty-pool flow, and every invariant in section 5. What it defers: actual settlement. Future work is to add `afterSwapReturnDelta` and skim the fee share into the hook, at which point `pendingFees` becomes claimable and the slash is withheld from the exit delta. The accounting layer does not change; only the custody layer does.

Additional v0.3 notes:

- Dynamic-fee pools: `key.fee` carries a flag, not a tier, on such pools. They accrue no virtual swap fees (the flag would otherwise inflate fees ~8389x). Slash and loyalty accounting still work.
- Full exits emit `FeesSettled(positionKey, units)` before the slot clears: in virtual accounting, a full exit is the payout event for that position's accrued units. `pendingFeesOf` counts both the swap-fee stream and the tenure-bonus stream.
- Snapshot staleness: a maturing position's 3x weight enters the denominators only when touched. `syncPosition` is permissionless; the frontend and any keeper can poke passive positions. Until poked, a mature position earns below 3x, which under-pays but never over-pays (solvency-safe direction).

## 4. Hook lifecycle

| Hook | Action |
|---|---|
| `beforeInitialize` | Sanity-check pool config, register pool state |
| `beforeAddLiquidity` | If new position: record `depositBlock`. If existing: credit pending fees, apply weighted-average of new deposit block |
| `afterAddLiquidity` | Update pool `weightedLiquidity` |
| `beforeRemoveLiquidity` | Credit pending fees, apply slash, transfer slashed amount to `loyaltyPool` |
| `afterRemoveLiquidity` | Update pool `weightedLiquidity` |
| `afterSwap` | Increment `feeGrowthPerWeightedUnit` by (`feeAmount` / `weightedLiquidity`), plus any pending `loyaltyPool` distributions |

`beforeSwap` and `afterInitialize` are unused in v1.

## 5. Invariants

The Foundry test suite must prove:

1. `sum(positionPendingFees) + loyaltyPool <= totalFeesEarned` at all times
2. Multiplier for any position is in `[10_000, 30_000]` bps
3. Slash for a position exiting at `t >= BOOST_PERIOD_BLOCKS` is exactly 0
4. Slash for a position exiting at `t = 0` is exactly `MAX_SLASH_BPS`
5. Two positions with identical liquidity and depositBlock earn identical fees regardless of interleaved swaps
6. A position that never removes accrues fees monotonically
7. `beforeAddLiquidity` on a new position and then immediate `beforeRemoveLiquidity` in the same block still charges full slash (no gaming)

## 6. Cross-chain reputation (stretch, week 3 only)

A Reactive Smart Contract on Reactive Lasna subscribes to a `LoyaltyMilestone(address lp, uint256 tenureBps)` event emitted by LoyaltyHook when a position crosses tenure thresholds (10%, 50%, 100%). The RSC maintains a global reputation registry keyed by LP address. Sibling `LoyaltyHook` deployments on Base and Arbitrum optionally read this registry via a `getReputationBoost(address lp)` external call, granting a starting multiplier of up to 1.5x instead of 1.0x for high-reputation LPs. Cross-chain LP reputation as a primitive is genuinely new.

Cross-chain is scoped as a stretch feature. Ship single-chain first. Add cross-chain only if the core is fully tested and demo-recorded by end of week 2.

## 7. Attack model

Attacks the hook must defend against:

| Attack | Defense |
|---|---|
| Split large position into many small positions to game the multiplier average | Multiplier is per-position; splitting does not help |
| Deposit + immediate withdraw to farm the slash pool via reentry | `nonReentrant` on every state-changing hook; slash goes to pool bucket not caller |
| Sandwich-add-around-a-swap to boost weighted denominator briefly | Multiplier starts at 1x for the new liquidity; contribution to `weightedLiquidity` is minimal until tenure accrues |
| Front-running a slash claim | `loyaltyPool` distributes on the next swap, not on demand; no arbitrary trigger to front-run |
| Multiplier overflow via long-duration positions | Multiplier is capped at 30_000 bps in the formula |

## 8. Demo

60-second video, on `/compare`:
- Two LPs, side by side, same $10k deposit
- LP A deposits and holds for 30 days (simulated by advancing time on testnet)
- LP B deposits and withdraws every 3 days
- Same pool, same swap volume applied via a scripted trader
- Live counter: fee earned per LP per day
- End state: LP A total fees vs LP B total fees, ratio ~3x

Then click into cross-chain view:
- LP A's loyalty score visible on Unichain
- Sync animation: score appears on Base within 15 seconds
- LP A opens a new position on Base and gets a starting 1.5x multiplier

## 9. Metrics of success

The final submission needs numbers judges can quote:

- Coverage: 90%+ line, 80%+ branch on LoyaltyHook.sol
- Tests: 40+ unit tests covering all invariants in section 5
- Deployment: verified on Unichain Sepolia (and Base Sepolia if cross-chain ships)
- Live demo: two LPs on testnet, real fee accrual visible in real time
- Reactive: hook.lastMilestone increments observable end-to-end on Lasna if stretch feature ships

## 10. Out of scope for v1

- Governance over parameters (BOOST_PERIOD_BLOCKS, MAX_MULT_BPS, MAX_SLASH_BPS are constants, set once at deploy)
- Multi-token fee accounting (assumes symmetric fee accounting; extension in v2)
- Front-end for LP tenure ranking (planned but not blocking submission)
- Integration with existing LP position NFTs (compatibility layer future work)
