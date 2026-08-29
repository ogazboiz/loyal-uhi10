# LOYAL Contracts

Foundry project for the LOYAL Uniswap v4 hook.

## Layout

```
src/
  LoyaltyHook.sol           # main hook (implemented: full lifecycle + virtual fee accounting)
  libraries/
    TenureMath.sol          # pure math: multiplier, slash, weighted units
test/
  TenureMath.t.sol          # invariants 2, 3, 4 from SPEC.md §5
  LoyaltyHook.t.sol         # invariants 1, 5, 6, 7 + §7 attack cases
script/
  Deploy.s.sol              # CREATE2 deployment with HookMiner
foundry.toml                # solc 0.8.26, optimizer 200, cancun
```

## Install

```bash
forge install --no-git foundry-rs/forge-std \
  OpenZeppelin/openzeppelin-contracts \
  Uniswap/v4-core \
  Uniswap/v4-periphery \
  OpenZeppelin/uniswap-hooks \
  Reactive-Network/reactive-lib
```

Modern forge dropped `--no-commit`. Use `--no-git` to install as flat directories rather than submodules.

## Build

```bash
forge build
```

## Test

```bash
forge test -vv
forge coverage --report lcov
```

Coverage targets per SPEC §9: 90%+ line, 80%+ branch on LoyaltyHook.sol.

## Deploy

```bash
cp .env.example .env
# Fill in DEPLOYER_PRIVATE_KEY, POOL_MANAGER, BOOST_PERIOD_BLOCKS, RPC, API key

source .env
forge script script/Deploy.s.sol \
  --rpc-url $UNICHAIN_SEPOLIA_RPC \
  --broadcast \
  --verify \
  --etherscan-api-key $UNISCAN_API_KEY \
  --verifier-url "https://api.etherscan.io/v2/api?chainid=1301"
```

The Deploy script uses CREATE2 via HookMiner so the hook address encodes the permission bits declared in `LoyaltyHook.getHookPermissions()`.

## Status

- [x] TenureMath library with 16 unit tests (invariants 2, 3, 4)
- [x] LoyaltyHook full lifecycle: position tracking, weighted-average deposit block, slash to loyaltyPool, virtual fee accumulator (SPEC §3.6), milestones, `syncPosition` poke
- [x] LoyaltyHook.t.sol: 25 tests proving invariants 1, 5, 6, 7 plus the §7 attack cases
- [x] AuditRegression.t.sol: 8 regression tests from the adversarial audit (cross-pool collision, JIT-merge slash bypass, cliff normalization, dynamic-fee inflation, loyalty-pool gating)
- [x] Coverage on LoyaltyHook.sol: 98.2% lines, 96.2% statements, 83.9% branches, 100% functions (SPEC §9 targets: 90/80)
- [x] Deploy script with CREATE2 hook mining
- [x] Deployed + verified on Unichain Sepolia: 0x05b1577C4aD8034aFDE629670598ac40f97DCf40

See `../ROADMAP.md` for the full 17-day plan.
