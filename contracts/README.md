# LOYAL Contracts

Foundry project for the LOYAL Uniswap v4 hook.

## Layout

```
src/
  LoyaltyHook.sol           # main hook (custody edition: real ERC-6909 fee skim + claims + forfeiture)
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

- [x] TenureMath library: multiplier, slash, forfeit, weighted units (16 tests)
- [x] LoyaltyHook custody edition: real ERC-6909 fee skim via afterSwapReturnDelta, per-currency accounting, claimFees, fee forfeiture on early exit, tenure-gated loyalty pool, milestones, syncPosition poke
- [x] LoyaltyHook.t.sol: 35 unit tests (invariants 1, 5, 6, 7 + custody + currency0 paths)
- [x] AuditRegression.t.sol: 7 regressions from the adversarial audit
- [x] Integration.t.sol: 5 end-to-end tests against the REAL v4 PoolManager (real routers, real swaps, real claim balances)
- [x] Coverage on LoyaltyHook.sol (--ir-minimum): 99.5% lines, 95.6% statements, 73.9% branches, 100% functions
- [x] Deployed + verified on Unichain Sepolia: 0xBF76140A09717e84F51b664EF8f7A8E432404F44

See `../ROADMAP.md` for the full 17-day plan.
