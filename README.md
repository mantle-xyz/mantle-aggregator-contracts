# Mantle Aggregator Contracts

Standalone Foundry implementation of a bounded, execution-time JIT aggregator
for Mantle.

## Toolchain

- Solidity `0.8.26`
- Cancun EVM target (required for EIP-1153 transient storage)
- OpenZeppelin Contracts and Contracts Upgradeable `v5.3.0`
- Foundry

## Demo bounds

`HARD_MAX_CANDIDATES = 8` and `HARD_MAX_ATTEMPTS = 4` are conservative Demo
constants. They must be re-confirmed against Mantle Prop AMM and canonical
Uniswap V3 single-tick, cross-tick, and fallback benchmarks before deployment.

## Layout

- `src/MantleAggregatorRouter.sol`: protocol-agnostic UUPS Router with four typed execution entrypoints,
  bounded execution-time ranking, isolated attempts, and classified fallback.
- `src/adapters/PropAMMAdapter.sol`: canonical/current-Active Prop pool adapter.
- `src/adapters/UniswapV3Adapter.sol`: canonical V3 pool + QuoterV2 +
  SwapRouter adapter.
- `src/RouterAccessManager.sol`: selector-level role and delay authority.
- `src/libraries/`: the fixed Router self-call result helper and packed
  route-result helpers.
- `script/Deploy.s.sol`: deployment, role wiring, verification, and JSON
  manifest generation.
- `test/`: Router/adversarial-token/fallback/UUPS and protocol-adapter tests.

## Verification

```sh
forge fmt --check
forge build --offline
forge test --offline
forge build --sizes --offline
```

## Deployment

The deploy script expects:

```text
DEPLOYER_PRIVATE_KEY
ADMIN
UPGRADER
CONFIG
GUARDIAN
RESUMER
PROP_FACTORY
V3_FACTORY
V3_QUOTER_V2
V3_SWAP_ROUTER
MINIMUM_SETBACK_SECONDS   # optional; Demo default 600
```

Run a simulation before broadcasting:

```sh
forge script script/Deploy.s.sol:Deploy --rpc-url "$RPC_URL"
```

Then add `--broadcast` only after checking the simulation, immutable protocol
dependencies, role recipients, requested/observed delays, and real-path gas
benchmarks. The script writes `deployments/<chainId>-<routerProxy>.json`.

`RouterAccessManager` accepts a 10-minute minimum setback for repeatable QA4
testing. Production should use the upstream five-day value (`432000`) or a
separately reviewed production manager.

## Prop factory integration gate

The Prop adapter expects the canonical Factory to expose this discovery call:

```solidity
resolveActivePool(address tokenA, address tokenB)
    returns (address pool, bytes32 pairId)
```

Every quote and execution resolves the unordered token pair again and requires
the returned Active Pool to equal the candidate venue. Before deployment,
compare the generated selector and return encoding against the actual canonical
Factory artifact. If they differ, update the typed interface, adapter
validation, mocks, and deployment test together. Do not replace canonical
Factory discovery with a Router-managed venue allowlist.

`UniswapV3Adapter` reads the canonical V3 periphery `factory()` getter during
construction and rejects `V3_QUOTER_V2` or `V3_SWAP_ROUTER` when either one is
bound to a different `V3_FACTORY`. A fork whose periphery contracts do not
provide this getter requires a dedicated adapter rather than bypassing the
constructor check.
