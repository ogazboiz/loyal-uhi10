# LOYAL Contracts

Foundry project for the LOYAL Uniswap v4 hook.

## Layout

```
src/
  LoyaltyHook.sol           # main hook (skeleton, TODOs to fill on Day 3)
  libraries/
    TenureMath.sol          # pure math: multiplier, slash, weighted units
test/
  TenureMath.t.sol          # invariants 2, 3, 4 from SPEC.md §5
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

- [x] TenureMath library with 14 unit tests (invariants 2, 3, 4)
- [x] LoyaltyHook skeleton with locked storage layout + hook lifecycle stubs
- [x] Deploy script with CREATE2 hook mining
- [ ] Day 3: fill in v4-specific calls inside `_beforeAddLiquidity` etc
- [ ] Day 4: fee accumulator wiring inside `_afterSwap`
- [ ] Day 5: attack tests from SPEC §7
- [ ] Days 6-7: deploy + verify on Unichain Sepolia

See `../ROADMAP.md` for the full 17-day plan.
