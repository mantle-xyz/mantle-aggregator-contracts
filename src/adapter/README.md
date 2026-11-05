# Adapter registry and external protocol execution

This implementation uses the shared interfaces in `../interfaces/` and
`StepContext` transient ABI v1 without changing either. It implements admission,
protocol quotes, and swaps. Tracker, Simulator, Encoder, routing, order management,
JIT winner selection, and final settlement remain outside the adapters' on-chain code.

## Contracts and deployment bindings

| Contract | Configuration | Registry quote mode | Exact payload |
| --- | --- | --- | --- |
| `AdapterRegistry` | ERC1967Proxy, atomic `initialize(timelock, guardian)` | N/A | N/A |
| `MoeClassicExecutor` / `MoeClassicQuoter` | Moe classic factory | `STATIC` (1) | Empty |
| `MoeLBExecutor` / `MoeLBQuoter` | Moe LB factory | `STATIC` (1) | Packed `uint16 binStep`, 2 bytes |
| `V3Executor` / `V3Quoter` | Protocol factory, callback selector | `SANDBOX_CALL` (2) | Packed `uint24 fee`, 3 bytes |
| `MantlePropAmmExecutor` / `MantlePropAmmQuoter` | Fixed `MantlePropAmmVenue` | `STATIC` (1) | Empty |

Create separate V3 deployments for Agni, Fluxion, Oku, and FusionX. Share the
implementation source, not a mutable factory list. Agni uses `agniSwapCallback`,
Fluxion and Oku use `uniswapV3SwapCallback`, and FusionX uses
`fusionXV3SwapCallback`; all take `(int256,int256,bytes)`. Constructors reject other
selectors and factory addresses without code. Canonical V3 pools are resolved
with `factory.getPool`, including Agni's factory even though it has a separate
PoolDeployer. Token order and pool fee are checked before calling the pool.

Payloads use `abi.encodePacked`, not padded `abi.encode`. Extra or missing bytes
are rejected. No payload can choose a recipient, amount, payment target, price
limit, or asset. Mantle PropAMM is integrated through its fixed, non-proxy Venue, the protocol's aggregator-facing
entry point; see "Mantle PropAMM" under Execution and quote boundaries.

## Registry administration

`IAdapterRegistryManagement` extends the unchanged `IAdapterRegistry` read interface.

| Function | Authority | Effect |
| --- | --- | --- |
| `registerAdapter(executor, quoter, quoteMode, uint32 quoteGasLimit, bytes32 revision)` | Governance | Allocate and return the next `uint16` ID, initially enabled |
| `disableAdapter(uint16)` | Guardian or governance | Disable an existing entry |
| `enableAdapter(uint16)` | Governance | Restore an existing entry |
| `setGuardian(address)` | Governance | Replace the nonzero guardian |
| `upgradeToAndCall(address, bytes)` | Governance | Install a compatible UUPS implementation and optionally run a migration |
| `getAdapter(uint16)` | Anyone | Return the exact `IAdapterRegistry.AdapterEntry`; unknown IDs revert |
| `adapterCount()` | Anyone | Number of allocated IDs |

Governance is a TimelockController address stored during proxy initialization,
with no management setter. Its stored deployment-time minimum delay is checked at initialization
and on each governance action, including implementation upgrades. As in the router, the caller and
timelock configuration are trusted deployment inputs; checking `getMinDelay()`
cannot prove arbitrary supplied bytecode is an authentic timelock. Use the standard
OZ timelock with controlled multisig proposer/executor roles and no bypass admin.
Guardian rotation and governance disabling intentionally follow the router's emergency
authority pattern. Guardian cannot restore entries, change implementation data,
or upgrade the Registry.

ID 0 is invalid. IDs 1 through 65535 are allocated once; exhaustion reverts without
wrapping. Entry metadata cannot be edited or deleted. Registration requires code
at both addresses, a non-NONE quote mode, positive gas limit, and nonzero revision.
Neither address may be an EIP-7702 delegated account (code `0xef0100 || target`): its code hash
covers only the designator, while a call into it runs the target's code, which could change later
without changing the recorded hash.
Runtime code hashes are recorded directly from the deployed implementations.
Availability changes emit events even if the requested state already holds.

Revision is the opaque identifier of the off-chain AdapterRevision. Governance
must review its chain, protocol deployment, factory, executor/quoter addresses,
payload schema, payment kind and callback semantics. Backend model and tracker
versions are excluded; code hashes and gas caps are independent registry fields.
The contract cannot infer this compatibility, detect every proxy,
or prove that an implementation has the declared quote mode. New implementations
require fresh contracts and a new ID. Revision corrections and gas-cap changes
append a new ID for the existing pair; a gas-only change retains AdapterRevision.
An enabled registration
whose code hash no longer matches is still rejected by the Engine. These admission rules
apply to protocol Quoter/Executor contracts, which remain non-upgradeable even
though the Registry itself uses UUPS.

Registry does not register individual pools. Disabling one entry disables every
pool reachable through that deployment binding, including references as losing
JIT candidates. Per-pool selection remains off-chain; LB additionally respects its
factory's `ignoredForRouting` flag. Quote gas must fit the target Engine's
`MAX_QUOTE_GAS`; registry registration alone does not prove a budget is sufficient.

## Registry proxy deployment and upgrades

Deploy the implementation with no constructor arguments and initialize the proxy
atomically. Pass the **proxy address** to Router and Engine:

```solidity
AdapterRegistry implementation = new AdapterRegistry();
AdapterRegistry registry = AdapterRegistry(address(new ERC1967Proxy(
    address(implementation),
    abi.encodeCall(AdapterRegistry.initialize, (timelock, guardian))
)));
```

The implementation constructor disables initialization; the proxy initializer can
run only once. Do not deploy a proxy with empty initialization data. A previously
deployed standalone Registry has no upgrade entrypoint and cannot be converted
in place; any such deployment needs a separately reviewed migration and binding
plan. No live migration is part of this implementation change.

`script/adapter/DeployAdapterRegistry.s.sol` (task `DeployAdapterRegistry`) performs this
deployment after `script/libraries/TimelockChecks.sol` confirms that the timelock runs the
reviewed TimelockController code with the configured YAML delay, that the multisig holds the proposer,
executor, and canceller roles, and that neither the deployer nor the guardian holds any role.
These checks only see the accounts they are given; they cannot rule out another role holder or an
operation already scheduled. `script/adapter/DeployAdapters.s.sol` (task `DeployAdapters`)
deploys the six DEX pairs above with their fixed callbacks and records the quote mode each one needs;
it does not deploy the Mantle PropAMM pair, whose deployment and registration are a follow-up.
Neither script registers adapters; that is a separate timelock batch. The full deployment order is
in the [deployment scripts guide](../../script/README.md).

To upgrade, deploy a compatible new implementation, then have the governance
multisig schedule a TimelockController call to the Registry proxy containing
`upgradeToAndCall(newImplementation, migrationData)`. Execute only after the
timelock delay; use empty migrationData when no migration is needed. Registry also
rejects governance calls while the timelock's configured delay is below the stored floor (a batch that
restores the delay first is not blocked; see deploy-config/README.md).
The proxy address remains unchanged, so existing Engine bindings continue working.
A failed migration atomically rolls back the implementation switch and state.

Registry state uses ERC-7201 namespace `mantle.aggregator.adapter.registry`, rooted
at `0x17ef8dfa248f7b8897c6615b08de0af98a0b3dcdeb91fe43883ce891d7ba8b00`:

| Relative slot | Field |
| --- | --- |
| 0 | governance address |
| 1 | guardian address |
| 2 | adapterCount uint256 |
| 3 | mapping(uint16 => AdapterEntry) |

Preserve these types, order, mapping key and AdapterEntry packing in every upgrade.
Append compatible fields or use a new namespaced storage area for extensions.
`RegistryUpgrade.t.sol` pins raw slots and entry packing independently of getters,
and verifies roles, disabled entries, hashes, revisions and subsequent IDs across
an upgrade. UUPS UUID validation alone does not prove storage compatibility.

Governance can install arbitrary new implementation logic. Consequently, preserving
append-only identities and the governance policy across upgrades is a reviewed
governance commitment, not an immutable guarantee of the proxy. Changing an adapter
still requires a fresh immutable Quoter/Executor and a new adapterId under this design.

## Execution and quote boundaries

Executors are non-upgradeable stateless contracts, executed by Engine delegatecall.
They reject ordinary direct calls and check active executor, phase, tokens, and
remaining budget against the Engine's StepContext. They bind a canonical venue once and
pay only through StepContext. Output always returns to `address(this)`, the Engine,
never inherited `msg.sender`. No executor uses its own persistent storage.

Moe classic pushes exact input and computes output using the pair's actual input
balance minus reserve at the documented 997/1000 fee multiplier. Its STATIC quote
uses reserves and the requested amount. Existing donations in the *external pair*
can therefore increase execution output relative to the quote; they do not permit
spending Engine dust. Amounts that cannot fit the pair's uint112 reserves are
rejected, as are zero reserves and zero-output classic swaps.

Moe LB uses native `getSwapOut(uint128,bool)` for quotes and rejects nonzero leftover
input and zero output. Tiny inputs can be entirely consumed as fees even though the
pool rejects the corresponding zero-output swap. Fixed routes bypass quoting and
still rely on the pool's rejection and atomic rollback. The executor pushes the input
and calls `swap(bool,address)`, letting the protocol execute bin/fee math.
Token X/Y order is checked explicitly rather than inferred
from sorted addresses. Hooks are allowed; a quote does not run them, so a hook may
still make execution fail. Full Router simulation remains necessary.

V3 uses positive exact input and the protocol's extreme sqrt-price limits. Its
Quoter optimistically calls the canonical pool, authenticates the active pool and
configured callback selector, and reverts the callback with a typed result. Pool
effects roll back; the Quoter catches that result and normally returns one uint256
word. The Engine supplies the outer sandbox rollback. The Quoter uses transient state and
rejects reentrant quotes, nonempty callback data, invalid debt direction, partial
input, and unexpected normal pool return. It must not be registered as STATIC.

The quote envelope authenticates format and full input, not the provenance of every
revert through arbitrary external code. An admitted canonical pool could fabricate
a matching envelope; pool implementation and supported token behavior are trust
inputs. Engine independently measures actual execution balances and Router enforces
net output. Neither a quote nor an Executor return is an output guarantee.

A Quoter's result must not depend on the gas it receives. The JIT baseline quote is not capped,
so its forward grows with the transaction gas limit: with enough gas a Quoter must return the
same deterministic quote, and otherwise revert. It must not catch an inner failure and return a
fallback, or branch on `gasleft()`. The V3 Quoter re-raises every revert other than its own typed
result, including an out-of-gas pool call; the Moe and PropAMM Quoters make no guarded calls.
Review this property, including the venue's own quote path, before registering a new adapter.

V3 swap callbacks arrive at Engine, which checks phase and sender before forwarding
to the active Executor. The Executor checks its configured selector and positive
input-side/nonpositive output-side delta, then uses StepContext's cumulative budget.
Partial or excess payment fails either the payment budget or Engine's exact input
balance check. Engine performs cleanup and settlement. These guards do not isolate
malicious *admitted delegatecall code*; registration is a high-trust governance action.

Mantle PropAMM binds one immutable `VENUE`. The Quoter is a STATIC read-only call to
`Venue.quote`; a stale or future-dated publication, a paused or inactive pool, insufficient depth,
caps or zero output revert, so a JIT candidate drops out and a failing baseline reverts the
route with `QuoteFailed`. The Executor binds the Venue as the step venue, approves exactly `amountIn` through
`StepContext.approveExact`, and calls `swap(tokenIn, tokenOut, amountIn, 0, address(this),
block.timestamp)`; the Router enforces the user's deadline and net minimum, and StepContext clears
and verifies the allowance when the step closes. The Venue pulls exactly the approved input and
checks every balance delta, so Engine dust is never exposed. A quote can succeed while the swap
reverts, for example when a token blocks the pool; once the winner is fixed there is no fallback
to the baseline, so the whole route reverts. PropAMM's upgradeable Factory (active-pool pointer)
and PricingTarget (publication freshness) are governed outside this repository: the user's minimum
output bounds the exposure, and GUARDIAN can disable the entry. The registered quote gas (300,000)
bounds its quote as an optional JIT candidate; as a baseline the quote is not capped.
On Sepolia the PricingTarget accepts a publication for only 4 seconds. A stale publication only
drops PropAMM as an optional JIT candidate, but a fixed PropAMM hop or a PropAMM baseline reverts
the whole route if no fresh publication lands before the transaction is included.

## Verification

```sh
# Offline unit, script, and release checks:
task Check
# Read-only RPC, with all deployments and swaps inside the local fork EVM:
task CheckFork
# Read-only Sepolia RPC for the Mantle PropAMM adapter:
task CheckSepoliaFork
```

`MANTLE_RPC_URL` optionally selects an archive-capable RPC; set it in the shell or before the
command, because `task CheckFork` refuses to start while a project `.env` exists. It explicitly enables all
three adapter suites (smoke, Moe oracle, and V3 oracle) plus the integrated swap suite, requires each
suite to report tests, rejects skips, and records a local JSON report. Direct runs require
`ADAPTER_FORK=true` for `test/adapter/MantleFork*.t.sol` and `SWAP_FORK=true` for
`test/integration/MantleSwapFork.t.sol`; `task Check` excludes all four so normal acceptance stays
offline. The fork is fixed at
Mantle block **101698859**, hash
`0x2035f8847d6ee5979f8bd9b282137a07ba4e4b2bda85bdbc97609188d0465d7f`.

The local tests cover governance delay/permissions/ID exhaustion, strict payloads,
canonical pool validation, both directions, dust, callback authentication and budget,
quote rollback, malformed/partial swaps, hooks failures, and real Registry plus Router and Engine
fixed/JIT execution. The Moe and V3 adapter tests pin the exact revert data of each rejection,
and their wrong-venue cases use funded fixtures, so the intended check rather than an empty pool
causes the revert. The LB fixture prices X to Y and Y to X differently, so a direction mix-up
changes the quote. Fixtures model protocol ABI/payment behavior as this repository understands
it; the oracle fork suites below provide native multi-tick and multi-bin coverage against the
protocols themselves.

`MantleFork.t.sol` runs both directions through the real Router/Engine, with one fixed and
one JIT trade per direction, comparing quotes to actual recipient balances. It also checks
that the quoters reject an empty LB pool and a V3 trade larger than the available depth.

The Mantle PropAMM adapter has fixture unit tests (both directions, quote parity, payload ordering,
paused/stale/depth/zero output, residual and excess allowance, callbacks, context checks), Router
integration (exact Venue call, split routes, JIT selection and exclusion, failure surfacing), and
`MantleSepoliaPropAmmFork.t.sol`, which runs only under `task CheckSepoliaFork` against the real
Sepolia Venue at block 45859048, after the PUR migration (a 4-second publication freshness window).
It also checks that a full-depth quote in either direction fits the registered 300,000 quote gas.
There is no mainnet PropAMM fork coverage.

| Source | Fork factory | Pair / payload |
| --- | --- | --- |
| Moe classic | `0x5bEf015CA9424A7C07B68490616a4C1F094BEdEc` | WMNT/USDC, empty |
| Moe LB | `0xa6630671775c4EA2743840F9A5016dCf2A104054` | WMNT/USDT, binStep 15 |
| Agni | `0x25780dc8Fc3cfBD75F33bFDAB65e969b603b2035` | WMNT/USDC, fee 500 |
| Fluxion | `0xF883162Ed9c7E8EF604214c964c678E40c9B737C` | WMNT/USDC, fee 3000 |
| Oku | `0x0d922Fb1Bc191F64970ac40376643808b4B74Df9` | WMNT/USDC, fee 3000 |
| FusionX V3 | `0x530d2766D1988CC1c000C8b7d00334c14B69AD71` | WMNT/USDC, fee 500 |

These are test bindings, not a production admission manifest. The Oku pool has
limited depth at this block; its successful smoke samples use 0.001 WMNT and 0.001 USDC,
while the separate 1 WMNT case must reject incomplete input. Moe LB WMNT/USDC binStep 25 has no
executable output in the tested direction; the smoke suite's positive LB case uses the
independently queried WMNT/USDT pool. A pool existing in a factory does not imply usable
liquidity.

`MantleForkMoeOracle.t.sol` and `MantleForkV3Oracle.t.sol` compare the adapters with each
protocol's official periphery rather than with the adapters' own quoters. Every leg of a case
starts from the same snapshot, and every test first checks that its reference contracts are
bound to the adapter's factory (`factory()`, or `getFactory()` for the LB router, plus
`deployer()` against the factory's pool deployer for Agni and FusionX).

- **Moe classic:** the quote equals `MoeRouter.getAmountsOut`, and both the fixed Router route and
  the official `swapExactTokensForTokens` pay it, at a small size and at 1%, 10%, and 50% of the
  input reserve. The raw pair accepts exactly the quote and its K check rejects one more unit,
  which pins the 0.3% fee. An input of `type(uint112).max - reserveIn` is accepted; one more is
  rejected with `InvalidAmount`, matching the pair's `Moe: OVERFLOW`.
- **Moe LB:** the quote is the pair's own `getSwapOut`, so execution is the oracle. The Router route
  and the official LBRouter pay the same amount and leave the pair with the same active id and
  reserves, for a size inside the active bin and one that crosses at least 10 bins. Beyond the
  pair's depth the quoter rejects with `IncompleteInput`, the executor fails with
  `LBPair__OutOfLiquidity()`, and the Router reverts instead of under-filling.
- **V3:** the quote equals each deployment's QuoterV2 with `sqrtPriceLimitX96 = 0`, and both the
  fixed Router route and the official router pay it while the pool receives exactly the input,
  including sizes that cross dozens of initialized ticks. On the FusionX pool with a live LM pool,
  the suite also counts the `crossLmTick` and `accumulateReward` calls made during the Router swap.
  On Oku, the USDC to WMNT limit is 238400755 USDC units (about 238.4 USDC): one more unit is
  rejected by the V3Quoter and by the fixed and JIT routes, while the official QuoterV2 returns
  the output of a partial fill. In the WMNT to USDC direction, 0.17 WMNT fills and the quoter
  rejects 0.18 WMNT. On Agni, a JIT route through a V3Quoter registered as STATIC fails closed
  with `QuoteFailed`, while the same Quoter/Executor registered as SANDBOX_CALL pays the official
  QuoterV2 quote.

| Source | Oracle pairs | Reference periphery |
| --- | --- | --- |
| Moe classic | WMNT/USDC, USDT/WMNT, WMNT/mETH | MoeRouter `0xeaEE7EE68874218c3558b40063c42B82D3E7232a` |
| Moe LB | WMNT/USDT binStep 15, WMNT/WETH binStep 10; USDC/USDT binStep 1 for the depth case | LBRouter v2.2 `0x013e138EF6008ae5FDFDE29700e3f2Bc61d21E3a` |
| Agni | USDC/WMNT, fee 500 | QuoterV2 `0xc4aaDc921E1cdb66c5300Bc158a313292923C0cb`, SwapRouter `0x319B69888b0d11cEC22caA5034e25FfFBDc88421` |
| Fluxion | USDC/WMNT, fee 3000 | QuoterV2 `0x3E4eE18Ac7280813236a1EB850679Da5322E14CE`, SwapRouter `0x5628a59dF0ECAC3f3171f877A94bEb26BA6DFAa0` |
| Oku | USDC/WMNT, fee 3000 | QuoterV2 `0xdD489C75be1039ec7d843A6aC2Fd658350B067Cf`, SwapRouter02 `0x738fD6d10bCc05c230388B4027CAd37f82fe2AF2` |
| FusionX V3 | USDC/WMNT, fee 500; USDT/WMNT, fee 500 (live LM pool) | QuoterV2 `0x90f72244294E7c5028aFd6a96E18CC2c1E913995`, SwapRouter `0x5989FB161568b9F133eDf5Cf6787f5597762797F` |

With a warm RPC cache the three fork suites run in about 15 seconds, plus compilation. A cold run
against the public RPC takes about 5 minutes, mostly in the FusionX cases, and the public RPC
occasionally fails a storage read; rerun, or set `MANTLE_RPC_URL` to an archive-capable endpoint.
The heaviest oracle test uses about 62M gas across all of its legs, so keep Forge's default
per-test gas limit.

No deployment, governance scheduling, or broadcast is performed by this change.
Production admission still requires review of deployed protocol implementations,
asset behavior, matching off-chain AdapterRevision, representative depth/gas
measurements, and the configured governance roles. The router deployment script
(`script/router/DeployRouter.s.sol`) reuses the supplied `TIMELOCK` and requires it to match
the registry's governance address. It deploys a paused, unbound Router proxy and a direct immutable
Engine bound to that Router and Registry; adapter registration and Router configuration belong to
the separate shared bootstrap batch.
See the [deployment scripts guide](../../script/README.md) for the remaining steps.

## Sources

- Project [protocol integration design](https://github.com/mantle-xyz/mantle-aggregator-server/blob/refactor/docs/modules/protocol-integration.md), particularly sections 2.3, 3.3, 4.3, and 7–10; [router integration ABI](../router/README.md#trusted-executor-boundary).
- [Moe classic pair](https://github.com/merchant-moe/moe-core/blob/f567b2cdee5b1a5024b185462599498fdafa591e/src/dex/MoePair.sol): reserve, fee, and push-payment semantics.
- [Moe LB factory ABI](https://github.com/merchant-moe/joe-v2/blob/1297c3822f0605e643155c35948959c0a0d05e17/src/interfaces/ILBFactory.sol) and [pair ABI](https://github.com/merchant-moe/joe-v2/blob/1297c3822f0605e643155c35948959c0a0d05e17/src/interfaces/ILBPair.sol).
- [Uniswap V3 Quoter](https://github.com/Uniswap/v3-periphery/blob/0682387198a24c7cd63566a2c58398533860a5d1/contracts/lens/Quoter.sol): reference for optimistic swap/reverting callback mechanics; this implementation adds explicit active context and exact-input enforcement.
- [Agni SDK deployments](https://github.com/agni-protocol/agni-sdk#contract-addresses), [Uniswap recognized Mantle deployment](https://gov.uniswap.org/t/official-uniswap-v3-deployments-list/24323), and [FusionX V3 deployments](https://docs.fusionx.finance/developers/smart-contracts-mantle-mainnet/v3-smart-contracts).
- [Mantle protocol router list](https://github.com/mantle-xyz/mantle-agent-scaffold): Moe classic/LB and Fluxion factories were verified through the listed routers' on-chain `factory()` / `getFactory()` getters, then canonical pool lookups at the fork block.
- [Mantle PropAMM V4](https://github.com/mantle-xyz/mantle-propamm-contracts/tree/feature/v4-step-curve) at `0501655`: `MantlePropAmmVenue` quote/swap and allowance-pull settlement, `MantlePropAmmPool` evaluation and fences.
