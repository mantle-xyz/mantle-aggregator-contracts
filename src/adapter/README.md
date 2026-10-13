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

Create separate V3 deployments for Agni, Fluxion, Oku, and FusionX. Share the
implementation source, not a mutable factory list. Agni uses `agniSwapCallback`,
Fluxion and Oku use `uniswapV3SwapCallback`, and FusionX uses
`fusionXV3SwapCallback`; all take `(int256,int256,bytes)`. Constructors reject other
selectors and factory addresses without code. Canonical V3 pools are resolved
with `factory.getPool`, including Agni's factory even though it has a separate
PoolDeployer. Token order and pool fee are checked before calling the pool.

Payloads use `abi.encodePacked`, not padded `abi.encode`. Extra or missing bytes
are rejected. No payload can choose a recipient, amount, payment target, price
limit, or asset. Mantle PropAMM is not implemented: its final algorithm/deployment
is not defined by the supplied design, and it is not one of the six external
sources implemented here.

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
with no management setter. Its minimum delay of 48 hours is checked at initialization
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
Runtime code hashes are recorded directly from the deployed implementations.
Availability changes emit events even if the requested state already holds.

Revision is the opaque identifier of the off-chain IntegrationRevision. Governance
must review that it binds compatible model, encoder, protocol deployment, and
adapter semantics. The contract cannot infer this compatibility, detect every proxy,
or prove that an implementation has the declared quote mode. New implementations
or configuration require fresh contracts and a new ID. An enabled registration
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
reviewed TimelockController code with exactly 48 hours, that the multisig holds the proposer,
executor, and canceller roles, and that neither the deployer nor the guardian holds any role.
These checks only see the accounts they are given; they cannot rule out another role holder or an
operation already scheduled. `script/adapter/DeployAdapters.s.sol` (task `DeployAdapters`)
deploys the six pairs above with their fixed callbacks and records the quote mode each one needs.
Neither script registers adapters; that is a separate timelock batch. The full deployment order is
in the [deployment scripts guide](../../script/README.md).

To upgrade, deploy a compatible new implementation, then have the governance
multisig schedule a TimelockController call to the Registry proxy containing
`upgradeToAndCall(newImplementation, migrationData)`. Execute only after the
timelock delay; use empty migrationData when no migration is needed. Registry also
rejects governance calls if the timelock's configured delay drops below 48 hours.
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
input. It pushes the input and calls `swap(bool,address)`, letting the protocol
execute bin/fee math. Token X/Y order is checked explicitly rather than inferred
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

V3 swap callbacks arrive at Engine, which checks phase and sender before forwarding
to the active Executor. The Executor checks its configured selector and positive
input-side/nonpositive output-side delta, then uses StepContext's cumulative budget.
Partial or excess payment fails either the payment budget or Engine's exact input
balance check. Engine performs cleanup and settlement. These guards do not isolate
malicious *admitted delegatecall code*; registration is a high-trust governance action.

## Verification

```sh
# Offline unit, script, and release checks:
task Check
# Read-only RPC, with all deployments and swaps inside the local fork EVM:
task CheckFork
```

`MANTLE_RPC_URL` optionally selects an archive-capable RPC. `task CheckFork` explicitly enables both
the adapter suite and the integrated swap suite, rejects skips, and records a local JSON report.
Direct runs require `ADAPTER_FORK=true` for this adapter suite and `SWAP_FORK=true` for
`test/integration/MantleSwapFork.t.sol`; `task Check` excludes both so normal acceptance stays offline. The fork is fixed at
Mantle block **101698859**, hash
`0x2035f8847d6ee5979f8bd9b282137a07ba4e4b2bda85bdbc97609188d0465d7f`.

The local tests cover governance delay/permissions/ID exhaustion, strict payloads,
canonical pool validation, both directions, dust, callback authentication and budget,
quote rollback, malformed/partial swaps, hooks failures, and real Registry plus Router and Engine
fixed/JIT execution. Fixtures model protocol ABI/payment behavior; they do not
replace native multi-tick or multi-bin implementations.

Fork cases run both directions through the real Router/Engine, with one fixed and
one JIT trade per direction, comparing quotes to actual recipient balances. They
also reject an empty LB pool and a V3 trade larger than the available depth.

| Source | Fork factory | Pair / payload |
| --- | --- | --- |
| Moe classic | `0x5bEf015CA9424A7C07B68490616a4C1F094BEdEc` | WMNT/USDC, empty |
| Moe LB | `0xa6630671775c4EA2743840F9A5016dCf2A104054` | WMNT/USDT, binStep 15 |
| Agni | `0x25780dc8Fc3cfBD75F33bFDAB65e969b603b2035` | WMNT/USDC, fee 500 |
| Fluxion | `0xF883162Ed9c7E8EF604214c964c678E40c9B737C` | WMNT/USDC, fee 3000 |
| Oku | `0x0d922Fb1Bc191F64970ac40376643808b4B74Df9` | WMNT/USDC, fee 3000 |
| FusionX V3 | `0x530d2766D1988CC1c000C8b7d00334c14B69AD71` | WMNT/USDC, fee 500 |

These are test bindings, not a production admission manifest. The Oku pool has
limited depth at this block; its successful samples use 0.001 WMNT and 0.001 USDC,
while the separate 1 WMNT case must reject incomplete input. Moe LB WMNT/USDC
binStep 25 has no executable output in the tested direction; the positive case
uses the independently queried WMNT/USDT pool. A pool existing in a factory does
not imply usable liquidity.

No deployment, governance scheduling, or broadcast is performed by this change.
Production admission still requires review of deployed protocol implementations,
asset behavior, matching off-chain IntegrationRevision, representative depth/gas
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
