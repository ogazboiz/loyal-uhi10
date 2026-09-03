# LOYAL

**Stay longer, earn more. A Uniswap v4 hook that pays LPs by loyalty.**

Live demo: **https://loyal-uhi10.vercel.app**

> UHI10 Hookathon · Sustainable Liquidity track
>
> **Partner integrations: none.** LOYAL is built directly on Uniswap v4 core and the OpenZeppelin hooks library. No sponsor SDKs or partner protocols are integrated.

## The idea in four rules

1. **Deposit.** Your fee share starts at 1x, same as everyone.
2. **Stay.** Your share climbs to 3x over 30 days.
3. **Quit early, lose your winnings.** Exit before 30 days and you forfeit up to 100% of your unclaimed fees.
4. **Forfeits pay the patient.** Everything quitters leave behind goes to the LPs who stayed.

That's it. No token emissions, no lockups, no governance.

## Why it matters

Mercenary capital is the biggest problem in AMM liquidity: LPs chase yield, deposit for days, and leave. Pools go shallow and everyone gets worse prices. LOYAL makes staying more profitable than leaving, using only the fees the pool already generates. Bots that jump in and out same-block earn exactly zero.

## It's real, not virtual

The hook takes a 0.10% fee from every swap and holds it as real tokens (ERC-6909 claims). Fees are claimable. Forfeits move real value. Everything is on-chain.

| | |
|---|---|
| Contract (verified) | [`0xBF76140A09717e84F51b664EF8f7A8E432404F44`](https://sepolia.uniscan.xyz/address/0xBF76140A09717e84F51b664EF8f7A8E432404F44#code) on Unichain Sepolia |
| Tests | 63/63 passing, including 5 end-to-end runs on the real Uniswap v4 PoolManager |
| Coverage | 99.5% of lines |
| Security | Attacked by a 3-lens adversarial review before submission. 6 findings, all fixed with regression tests. |

## Try it in 2 minutes

**See it:** open https://loyal-uhi10.vercel.app. Two vessels, same pool, same volume. One LP stays, one keeps quitting. Watch the quitter's fees flow into the loyal vessel.

**Test it:**

```bash
git clone https://github.com/HACK3R-CRYPTO/loyal-uhi10
cd loyal-uhi10/contracts
forge install --no-git foundry-rs/forge-std OpenZeppelin/openzeppelin-contracts \
  Uniswap/v4-core Uniswap/v4-periphery OpenZeppelin/uniswap-hooks Reactive-Network/reactive-lib
forge test
```

Expected: `63 tests passed, 0 failed`.

**Check the deployment is real:**

```bash
cast call 0xBF76140A09717e84F51b664EF8f7A8E432404F44 "HOOK_FEE_PIPS()(uint24)" \
  --rpc-url https://unichain-sepolia-rpc.publicnode.com
```

Expected: `1000` (that's the 0.10% hook fee, read from the live chain).

## Go deeper

| Doc | What's in it |
|---|---|
| [SPEC.md](./SPEC.md) | The full mechanism, math, invariants, and attack model |
| [contracts/README.md](./contracts/README.md) | Build, test, and deploy instructions |
| [ROADMAP.md](./ROADMAP.md) | The build plan |

## License

MIT
