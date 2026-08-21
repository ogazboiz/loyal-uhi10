# LOYAL

**Time-weighted LP fee multiplier hook for Uniswap v4.**

LOYAL turns LP tenure into yield. Every position earns a fee-share multiplier that scales from 1x at deposit to 3x after 30 days of continuous liquidity, resetting to 1x on any removal. Mercenary capital earns baseline. Loyal LPs earn triple. An early-exit slash routes a fraction of the departing position into the loyalty pool, turning mercenary behavior into a positive-sum event for LPs who stay.

> UHI10 Hookathon submission. Track: *Sustainable Liquidity and MEV Protection*. Sponsor track: *Reactive Network* (cross-chain LP reputation).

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
└── frontend/         # Next.js 16 dashboard (planned)
```

Start with `SPEC.md` for the math and `ROADMAP.md` for the day-by-day plan.

## Status

Idea locked. Scaffolding phase. Detailed spec and 17-day roadmap live in this repo. Contracts and frontend land in the first sprint.
