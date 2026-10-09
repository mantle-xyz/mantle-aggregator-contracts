# Mantle Aggregator Contracts

Standalone Foundry implementation of a bounded, execution-time JIT aggregator
for Mantle.

## New M5 development

The new Router/Engine implementation lives in [`src/m5`](src/m5/README.md), based
on the refactor architecture and M5 design. It includes its own unit/fuzz/invariant
tests in `test/m5` and a separate deployment script in `script/m5`.

AdapterRegistry, Quoter and Executor production implementations are outside this
work; only integration interfaces and test doubles are provided for them.
The existing demo below is retained unchanged and is not storage/ABI compatible
with the new M5 proxy. See the M5 README for interfaces, governance and validation.

## Toolchain

- Solidity `0.8.26`
- Cancun EVM target (required for EIP-1153 transient storage)
- OpenZeppelin Contracts and Contracts Upgradeable `v5.3.0`
- Foundry

## Demo bounds

`HARD_MAX_CANDIDATES = 8` and `HARD_MAX_ATTEMPTS = 4` are conservative Demo
constants. They must be re-confirmed against Mantle Prop AMM and canonical
Uniswap V3 single-tick, cross-tick, and fallback benchmarks before deployment.

## Native MNT

Pass `NATIVE_SENTINEL` (`0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE`) as `tokenIn`
or `tokenOut` to swap native MNT. All four swap entrypoints are `payable`.

- Native input: `msg.value` must equal `amountIn` exactly. No approval is needed.
- Non-native input: `msg.value` must be zero.
- Native output: the Router unwraps after settlement and sends MNT to `recipient`.

`recipient` may not be the zero address, the Router, `NATIVE_SENTINEL`, or any
Candidate's adapter or venue. Native output additionally rejects the wrapped
native token, which would otherwise re-wrap the payout and deliver nothing while
the transaction still reported success.

`RouteExecuted` reports `tokenIn`, `tokenOut`, and `recipient` as the caller
supplied them, so a native leg appears as the sentinel rather than as the wrapped
native address. Indexers aggregating by token must treat the two as one asset.

Wrapping and unwrapping are confined to the Funding & Settlement Edge documented
at the top of `MantleAggregatorRouter`; Adapters only ever see ERC-20. Pure wrap
or unwrap is not a swap and reverts with `SameToken`.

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
WRAPPED_NATIVE
PROP_VENUE
V3_FACTORY
V3_QUOTER_V2
V3_SWAP_ROUTER
MINIMUM_SETBACK_SECONDS   # optional; Demo default 600
```

`WRAPPED_NATIVE` is the canonical wrapped native token, `WMNT`
(`0x78c1b0C915c4FAA5FffA6CAbf0219DA63d7f4cb8`) on Mantle mainnet. Every native
swap wraps and unwraps through it. It is written once by `initialize` and has no
setter, so a wrong value is only correctable by redeploying the Proxy. The
script checks only that the address holds code: probing for `deposit` and
`withdraw` selectors would be a heuristic that neither proves WETH9 semantics
nor sees through a proxy, so the configured address is treated as trusted
operator input and must be pinned per chain.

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

### Adding a Prop Adapter to a live Router

`PropAMMAdapter.PROP_VENUE` is immutable, so a second Prop Venue needs a second
Adapter. `script/DeployPropAdapter.s.sol` binds one to an existing Router
without standing up a new deployment. It runs in two broadcasts because
`CONFIG_ROLE` carries an execution delay:

```sh
export ROUTER_PROXY=0x...        # existing Router proxy
export PROP_VENUE=0x...          # Venue the new Adapter is bound to
export RETIRE_ADAPTER=0x...      # optional: Adapter this one supersedes
forge script script/DeployPropAdapter.s.sol:DeployPropAdapter \
    --rpc-url "$RPC_URL" --broadcast

# Wait out the delay the first run prints, then (same RETIRE_ADAPTER):
export PROP_ADAPTER=0x...        # address the first run printed
forge script script/DeployPropAdapter.s.sol:DeployPropAdapter --sig "enable()" \
    --rpc-url "$RPC_URL" --broadcast
```

`RETIRE_ADAPTER` is for the case a Venue is itself replaced, which leaves its
Adapter enabled on the Router pointing at an address nobody quotes any more.
Both operations are scheduled in the first broadcast and executed in the
second, so they share one delay window instead of serialising two.

### Explorer verification

Every contract deployed to qa6 so far shows as verified on Blockscout without
anyone having asked for it: the explorer's `eth_bytecode_db` matches compiled
bytecode against sources it already holds and propagates them, re-deriving the
constructor arguments from each deployment's own creation data. Convenient, and
not something to rely on — it only fires when the bytecode is already known, so
the first deployment of any changed source can silently land unverified.

Pass the verifier explicitly instead. It is a no-op when the bytecode database
got there first, so it costs nothing to always include:

```sh
forge script script/DeployPropAdapter.s.sol:DeployPropAdapter \
    --rpc-url "$RPC_URL" --broadcast \
    --verify --verifier blockscout \
    --verifier-url "https://explorer-sepolia-qa6.s7.gomantle.org/api/"
```

To check or repair one address after the fact:

```sh
forge verify-contract <address> src/adapters/PropAMMAdapter.sol:PropAMMAdapter \
    --chain-id 56004806 --verifier blockscout \
    --verifier-url "https://explorer-sepolia-qa6.s7.gomantle.org/api/" \
    --constructor-args $(cast abi-encode "constructor(address,address)" <router> <venue>)
```

Constructor arguments matter more here than the source does. Two Adapters
compiled from one file differ only in the Venue they are pinned to, so an
explorer entry carrying the wrong arguments would name the wrong Venue while
still reading as verified.

The first run deploys and schedules `setAdapterEnabled`; `enable()` calls the
Router directly, which consumes the scheduled operation on the way through the
`restricted` modifier. Neither run touches
`deployments/<chainId>-<routerProxy>.json` — that manifest is written per
Router by the full deployment, and rewriting all of its fields from a script
that only knows about one Adapter is how fields get silently dropped. Copy the
printed `propAdapter` / `propVenue` / `propFactory` into it by hand.

qa6 currently runs two Prop Adapters this way, one per Venue generation; both
are `adapterEnabled` on the same Router and quote side by side.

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
```

Prop AMM no longer has a Factory integration boundary. Every Prop Candidate
uses the immutable `PROP_VENUE` as its venue, and the Adapter treats that Venue
as its only Prop protocol dependency. The Adapter approves the Venue for the
exact input amount and calls its `quote` and `swap` entrypoints directly. Pool
selection, if any, is an internal Venue implementation detail; the aggregator
does not discover or validate Prop pools through a Factory.

Before broadcasting, verify that `PROP_VENUE` has code and compare the selectors
and parameter order against the canonical Venue artifact. If they differ,
update the typed interface, Adapter, mocks, deployment script, and deployment
tests together.

> **Repository alignment note:** `src/interfaces/IPropAMM.sol`,
> `script/Deploy.s.sol`, and their tests still contain the legacy Prop
> `factory()` getter and validation. Until those files are updated together,
> the current deployment script is incompatible with a Venue artifact that no
> longer exposes `factory()`.

## Uniswap V3 integration gate

One `UniswapV3Adapter` represents one immutable `V3_FACTORY`, `V3_QUOTER_V2`,
and `V3_SWAP_ROUTER` deployment suite. Before broadcasting, the deployment
script validates their code and requires both periphery contracts to expose the
configured Factory through `factory()`. The Adapter trusts those immutable
dependencies. During every quote and execution, it still requires the Candidate
Pool to equal `V3_FACTORY.getPool(tokenIn, tokenOut, poolFee)`.

`V3_SWAP_ROUTER` must be a **SwapRouter02**. The Adapter encodes
`IV3SwapRouter.ExactInputSingleParams` (`0x04e45aaf`); the legacy `SwapRouter` carries an
extra `deadline` field and answers to `0x414bf389`. The deployment script cannot tell them
apart, because `factory()` is identical and `exactInputSingle` is state-changing, so a
mismatch stays silent until the first Route, where every quote succeeds and every Candidate
ends in `AttemptsExhausted`. Check the selector against the configured router's verified ABI
before broadcasting, and give a legacy-`SwapRouter` fork its own Adapter.
