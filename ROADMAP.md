# 17-Day Build Plan

Aug 17 (idea locked) → Sep 3 (final submission).

Solo builder. Reuses Atlas infrastructure patterns (Foundry setup, viem, RainbowKit, Vercel deploy, design system) without copying Atlas code.

## Week 1 — Contracts skeleton and math (Aug 17-23)

**Aug 17 (Mon)** — Scaffold day.
- `forge init contracts && forge install foundry-rs/forge-std OpenZeppelin/openzeppelin-contracts Uniswap/v4-core Uniswap/v4-periphery OpenZeppelin/uniswap-hooks Reactive-Network/reactive-lib`
- `foundry.toml` with solc 0.8.26, optimizer 200 runs, evm_version cancun
- Stub `LoyaltyHook.sol` extending `BaseHook`; define constants from SPEC.md §3
- Stub `LoyaltyRegistry.sol` for per-position state
- First commit: "Scaffold contracts, define constants"

**Aug 18 (Tue)** — State + math.
- Implement per-position storage (SPEC §3.1)
- Implement tenure multiplier pure function (SPEC §3.2) + Foundry test proving invariants 2, 3, 4
- Implement weighted fee accumulator math (SPEC §3.3) as pure library
- Push.

**Aug 19 (Wed)** — Hook lifecycle wiring.
- `beforeAddLiquidity` + `afterAddLiquidity` (SPEC §4)
- `beforeRemoveLiquidity` + `afterRemoveLiquidity` (SPEC §4)
- Reject any interaction that would leave state inconsistent
- Push.

**Aug 20 (Thu)** — Fee capture.
- `afterSwap` implementation
- Loyalty pool bucket + distribution on next swap
- Foundry test: proves invariant 5 (identical positions earn identical fees)
- Push.

**Aug 21 (Fri)** — Test suite deepening.
- Cover all 7 invariants in SPEC §5
- Attack tests from SPEC §7 (split, add-remove-reentry, sandwich)
- Coverage target: 90% lines, 80% branches
- Push.

**Aug 22-23 (Sat-Sun)** — Deploy + verify.
- `Deploy.s.sol` with HookMiner CREATE2 for the correct permission bits
- Deploy to Unichain Sepolia
- Verify on Uniscan via etherscan v2 endpoint (`chainid=1301`)
- Save addresses to `deployments/1301.json`
- Push.

**FIRST PROGRESS UPDATE DUE AUG 24 — you have deployed verified contracts and a passing test suite.**

## Week 2 — Frontend + live demo (Aug 24-30)

**Aug 24 (Mon)** — Frontend scaffold.
- `npx create-next-app frontend --typescript --tailwind --app`
- `bun add wagmi viem @rainbow-me/rainbowkit @tanstack/react-query lightweight-charts`
- Copy design tokens from Atlas globals.css (amber primary, off-black surface, glass cards)
- Copy Shell / PageFrame / StatCard / PrimaryButton / Chip primitives from Atlas components/Shell.tsx
- Landing page with headline + one-liner + placeholder demo image
- Push.

**Aug 25 (Tue)** — /compare page.
- Two LP position cards side by side
- Live read of each position's multiplier, tenure, cumulative fees
- Chart: fee accrual over time for both positions
- Cursor on either card highlights that LP's fee counter
- Push.

**Aug 26 (Wed)** — Live testnet integration.
- Wallet connection, network check for Unichain Sepolia
- Mock v4 PositionManager wrapper if needed to simulate LP adds/removes without full v4 tooling
- Test the full LP flow end-to-end from the UI
- Push.

**Aug 27 (Thu)** — Automated trader script.
- `scripts/trader.ts` that periodically triggers swaps via the pool
- Deployed as a cron on Vercel or run locally, so the demo has live fees flowing
- Push.

**Aug 28 (Fri)** — Landing page polish.
- Hero with interactive component that visualizes tenure → multiplier growth
- Steal the HedgedMercury pattern from Atlas: canvas visualization where two blobs represent two LPs, one grows over time (loyal), one stays small (mercenary)
- Verified contracts grid
- Push.

**Aug 29-30 (Sat-Sun)** — First video pass.
- Record scratch demo video, watch it back, note every rough edge
- Fix the top 5 rough edges
- Push.

**SECOND PROGRESS UPDATE DUE AUG 31 — you have a live frontend, working demo flow, and a first draft video.**

## Week 3 — Cross-chain, video, submit (Aug 31 - Sep 3)

**Aug 31 (Sun)** — Cross-chain decision point.
- Look at where you are. If the single-chain flow is polished and video-ready, ship the Reactive cross-chain layer (SPEC §6). If not, cut cross-chain from scope entirely and lean harder on single-chain polish.

**Sep 1 (Mon)** — Cross-chain OR polish.
- If cross-chain: deploy Reactive contract on Lasna, subscribe to LoyaltyMilestone events, add reputation reader to LoyaltyHook, extend UI to show reputation transfer
- If polish: rewrite copy, tighten animations, second video pass

**Sep 2 (Tue)** — Final video + docs.
- Record final 60-second demo video (use the AI TTS + Loom pattern that worked for UHI9)
- Upload YouTube unlisted
- Wire the URL into a /demovideo redirect page (reuse the Atlas pattern)
- README polish, docs/ai-notes if you add an AI component

**Sep 3 (Wed)** — Submit.
- Test every page, every button, every wallet flow one last time
- Submit final form with the correct Project ID from the idea submission

## Cut-line rules

If anything falls behind by more than 1 day, cut in this order:

1. Cross-chain reputation (stretch, cut first)
2. Automated trader script (replace with hand-triggered swaps in the video)
3. Interactive canvas visualization on landing (replace with static image + gif)
4. Frontend polish beyond MVP

**Never cut**:
- Contract test coverage below 80%
- Deployed verified contracts on testnet
- Working /compare page showing live fee difference between loyal and mercenary LP
- Demo video with narration

## Reference: what worked in UHI9

Atlas scored 4.5 on Functionality and 4.5 on Presentation. Reuse those patterns:
- Amber-forward single-accent palette
- Glass card design system
- Number tickers on live stats
- Canvas-based interactive hero
- 60-second demo video with TTS voiceover
- /demovideo redirect page for the submission form

Atlas scored 3.5 on Original Idea and 3.5 on Impact. Fix those this time:
- Novel angle (cross-chain LP reputation) up front on the landing
- Impact stat in the video: "3x fee delta between loyal and mercenary LP"
- Landing headline should name the problem (mercenary capital) then the solution (LOYAL)
