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
- `src/adapters/PropAMMAdapter.sol`: stable Mantle Prop AMM Venue adapter.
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
PROP_VENUE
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

## Prop Venue integration gate

The Prop adapter expects the configured Venue to expose these stable entrypoints:

```solidity
quote(address tokenIn, address tokenOut, uint256 amountIn)
    returns (uint256 amountOut)

swap(
    address tokenIn,
    address tokenOut,
    uint256 amountIn,
    uint256 minAmountOut,
    address recipient,
    uint256 deadline
) returns (uint256 amountOut)

factory() returns (address factoryAddress)
```

Every Prop Candidate uses the immutable `PROP_VENUE` as its venue. The Adapter
approves that Venue for the exact input amount, while the Venue resolves and
validates the current Active Pool. Before broadcasting, the deployment script
validates the Venue code and its immutable Factory getter. The Adapter trusts
the configured Venue and does not call the Factory or a Pool in its quote or
execution path. Compare the selectors and parameter order against the canonical
Venue artifact. If they differ, update the typed interface, Adapter, mocks, and
deployment test together.

One `UniswapV3Adapter` represents one immutable `V3_FACTORY`, `V3_QUOTER_V2`,
and `V3_SWAP_ROUTER` deployment suite. Before broadcasting, the deployment
script validates their code and requires both periphery contracts to expose the
configured Factory through `factory()`. The Adapter trusts those immutable
dependencies. During every quote and execution, it still requires the Candidate
Pool to equal `V3_FACTORY.getPool(tokenIn, tokenOut, poolFee)`.
