# LOYAL

**Time-weighted LP fee multiplier hook for Uniswap v4.**

LOYAL turns LP tenure into yield. Every position earns a fee-share multiplier that scales from 1x at deposit to 3x after 30 days of continuous liquidity, resetting to 1x on any removal. Mercenary capital earns baseline. Loyal LPs earn triple. An early-exit slash routes a fraction of the departing position into the loyalty pool, turning mercenary behavior into a positive-sum event for LPs who stay.

> UHI10 Hookathon submission. Track: *Sustainable Liquidity and MEV Protection*. Sponsor track: *Reactive Network* (cross-chain LP reputation).
>
> **Live: https://loyal-uhi10.vercel.app** — the vessels simulation runs the deployed hook's exact math.

## Why LOYAL

Mercenary capital is the single largest chronic problem in AMM liquidity. LPs chase emissions, deposit briefly, withdraw when yield drops. Pools go shallow. Prices worsen. More LPs leave. The cycle destroys sustainable market depth on every pair that isn't a stablecoin.

Existing solutions are either off-chain (LP loyalty tokens, veTOKEN vote-locking) or on-chain but not at the hook layer (bonds, escrows, external contracts). No shipped v4 hook builds tenure directly into the fee accounting.

LOYAL fixes this at the hook level:
- Passive LPs earn baseline fees
- Loyal LPs earn 3x fees
- Early exits fund the very yield they walk away from
- Optional Reactive Smart Contract carries loyalty score across chains, so provisioning on Unichain unlocks the boost on Base or Arbitrum

## The mechanism in one paragraph

Each LP position gets a `depositBlock` recorded in `beforeAddLiquidity`. A tenure multiplier is computed as `1x + min(2x, blocksSinceDeposit / BOOST_PERIOD_BLOCKS)`. On every swap, the hook allocates the fee to positions weighted by `liquidity * multiplier`, using a standard fee-per-weighted-unit accumulator. On `beforeRemoveLiquidity`, an exit slash of `MAX_SLASH_BPS * (1 - tenureFraction)` is deducted from the withdrawn liquidity and redistributed to the loyalty pool. Fresh capital exits pay full slash. Fully-vested capital exits free.

## Repository layout

```
.
├── README.md         # this file
├── SPEC.md           # detailed hook mechanism, math, invariants
├── ROADMAP.md        # 17-day build plan Aug 17 -> Sep 3
├── contracts/        # Foundry project (LoyaltyHook.sol + tests + scripts)
└── frontend/         # Next.js 16 landing + vessels simulation (live)
```

Start with `SPEC.md` for the math and `ROADMAP.md` for the day-by-day plan.

## Status

**Contracts complete with REAL fee custody, adversarially audited, exercised end-to-end against the live v4 PoolManager, deployed and verified on Unichain Sepolia.**

The hook skims a 0.10% hook fee from every swap as ERC-6909 claims and distributes it tenure-weighted. Fees are claimable, not virtual. Early exits forfeit up to 100% of the withdrawn share of unclaimed fees into a loyalty pool only tenured LPs share. Leave early, leave your winnings behind.

| | |
|---|---|
| LoyaltyHook | [`0xBF76140A09717e84F51b664EF8f7A8E432404F44`](https://sepolia.uniscan.xyz/address/0xBF76140A09717e84F51b664EF8f7A8E432404F44#code) (custody edition, source-verified, CREATE2-mined permission bits) |
| PoolManager | `0x00B036B58a818B1BC34d502D3fE730Db729e62AC` (Uniswap v4, Unichain Sepolia) |
| Boost period | 1,296,000 blocks (30 days at 2s block time) |
| Tests | 63/63 passing: 16 math + 35 lifecycle/custody + 7 audit regressions + 5 REAL PoolManager end-to-end |
| Coverage | 99.5% lines · 95.6% statements · 100% functions on LoyaltyHook.sol |

The implementation went through a three-lens adversarial audit (state consistency, economic attack, spec conformance) that surfaced 2 high and 4 medium findings. All six are fixed with regression tests:

- Position keys are pool-scoped, killing a cross-pool collision that bricked multi-pool deployments.
- Exit slash uses a recent-liquidity bucket: capital added within the last 30 days always pays its own slash schedule, closing a JIT-merge bypass that let fresh capital exit slash-free through a mature position. Fees forgive, exits do not.
- Tenure normalizes at the 30-day cliff before blending, so banked tenure cannot be spent.
- Slash proceeds distribute through a tenure-gated accumulator: fresh 1x capital gets nothing from the loyalty pool.
- Dynamic-fee pools accrue no virtual fees (their fee field is a flag, not a tier).
- Full exits emit `FeesSettled`, making virtual payout-at-exit explicit.

Full audit narrative in the `182ee2c` commit message and SPEC.md v0.3.

Next per ROADMAP.md: the /compare frontend (two LPs, same deposit, ~3x fee divergence live) and the demo video.
