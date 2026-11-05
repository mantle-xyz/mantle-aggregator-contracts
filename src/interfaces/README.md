# Swap integration: prepare and settlement projection

This is the phase-one integration contract for the Router/Engine implementation, with adaptation
checklists for M7 (quote and prepare) and M8 (transaction and event projection). Execution-version
binding is an accepted design extension, retained after Engine became immutable. This document
records the contract-side agreement; it does not claim that server documentation, SDKs or services
have already been updated. Phase one implements exact-input swap only, without strategy orders.

## Accepted design amendment

The [design baseline](../router/README.md#scope-and-design-baseline) records Engine identity off-chain
and invalidates prepared results after `EngineSet`. Retain that tracking and add the following rule
to the shared execution/settlement specification, particularly its prepare and replacement sections:

> Each prepared swap commits to the Router's execution version. The Router checks
> `SwapRequest.expectedExecutionVersion` before token funding and rejects a mismatch with
> `ExecutionVersionMismatch(expected, actual)`. Successful Router upgrades and Engine rebinding
> invalidate earlier prepares. Engine itself is immutable and is replaced by deployment plus governed
> Router rebinding. Settlement receipts and `SwapSettled` include the execution version, with no
> explicit Engine address field. Off-chain services continue recording Engine identity and canonical
> chain context, and invalidate prepares on both Engine rebinding and Router upgrades.

This prevents an old prepared call from silently executing under a different Router revision or
Engine binding. It does not lock liquidity, quotes, Registry availability, or the transaction's
inclusion time, and it does not replace the deadline or minimum-net-output checks. Rejected on-chain
transactions can still consume gas. A simulation is not a promise of future execution success.

## Version and invalidation rules

The [exact hash encoding and independent test vector](../router/README.md#router-upgrades-engine-replacement-and-version-binding)
are authoritative: `keccak256(abi.encode(domain, chainId, routerProxy, routerRevision, engine, engineRevision))`.
The types are `(string,uint256,address,uint64,address,uint64)`, in that order. The domain is the
literal string `mantle.aggregator.execution.v1`, encoded as a dynamic ABI string, not a pre-hashed
`bytes32`. No function selector is included. `abi.encodePacked` is incorrect.

The current immutable Engine returns the pure constant `1` from `executionRevision()`.
Router still calls that getter externally to preserve the existing version-hash format. It does
not imply an Engine upgrade path. Prefer Router's `executionVersion()` getter to maintaining a
local Router-revision counter; Router does not publish a separate revision getter.

| Change | Execution version | Prepare behavior |
| --- | --- | --- |
| Successful Router upgrade | Router revision increments; hash changes when an Engine is bound | Invalidate previous prepares, even if Engine is unchanged |
| Successful `setEngine` | Changes; Router revision increments | Invalidate, including same-address rebinding and switching back to an earlier Engine |
| Deploy an unbound Engine | Unchanged | Does not invalidate the active binding |
| Reverted upgrade or rebinding | Unchanged | No committed revision bump or event; existing prepares still need normal validity checks |
| Current fee policy changes or bound policy is disabled | Unchanged | Check `expectedFeePolicyHash` separately; a stale or disabled policy cannot execute |
| Pause, role changes, Registry changes or market movement | Unchanged by these operations alone | Re-evaluate availability and execution; unchanged version is not sufficient |

Router starts with revision `1`; its initial Engine binding increments the revision. With no Engine
bound, `executionVersion()` returns zero; this is not a usable prepare version. The two callable
version getters `FORMAT_VERSION()` and `INTERFACE_VERSION()` serve different purposes: route-wire
format and Router/Engine call compatibility. Neither replaces execution-version binding.

Invalidation follows canonical chain state. A rollback to an older implementation or Engine by a
new governance transaction does not revive earlier prepares because the revision advances. This is
specific to the execution revision: switching a fee policy back, re-enabling it, or resuming Router
can make old calldata usable again if all current checks and the deadline still hold. A chain
reorganization can undo the governance transaction itself; services must roll back orphaned state
and rebuild against the surviving chain rather than treat revision changes as irreversible across forks.

## ABI sources and request layout

Use artifacts built from the same reviewed contract release as the target deployment. Extract the
`.abi` array from these compiler artifacts, rather than treating the whole artifact as an ABI:

| Consumer | Source | Production artifact |
| --- | --- | --- |
| Prepare calls and swap return decoding | [IAggregatorRouter.sol](IAggregatorRouter.sol), [RouterTypes.sol](RouterTypes.sol) | `out-production/IAggregatorRouter.sol/IAggregatorRouter.json` |
| Router events and custom errors | [AggregatorRouter.sol](../router/AggregatorRouter.sol) | `out-production/AggregatorRouter.sol/AggregatorRouter.json` |
| Engine hop events | [IRouterEngine.sol](IRouterEngine.sol) | `out-production/IRouterEngine.sol/IRouterEngine.json` |
| Execution failure decoding | [RouterEngine.sol](../engine/RouterEngine.sol), [failure positions](../engine/README.md#failure-positions) | `out-production/RouterEngine.sol/RouterEngine.json` |

`IAggregatorRouter` does not declare Router settlement events or custom errors. Its ABI alone is
insufficient for M8. Reviewed normalized snapshots are committed under
[test/fixtures/interface-abi](../../test/fixtures/interface-abi/); they contain an `abi` array as well.
`task Check` checks implementation/interface compatibility against those snapshots.

The payable entrypoint is `swap(SwapRequest request, bytes route)`. The request tuple order is:

| Position | Type | Field |
| --- | --- | --- |
| 0 | `address` | `tokenIn` |
| 1 | `address` | `tokenOut` |
| 2 | `uint256` | `amountIn` |
| 3 | `uint256` | `minAmountOut` |
| 4 | `address` | `recipient` |
| 5 | `uint256` | `deadline` |
| 6 | `bytes32` | `expectedFeePolicyHash` |
| 7 | `bytes32` | `expectedExecutionVersion` |

Canonical selector input:

```text
swap((address,address,uint256,uint256,address,uint256,bytes32,bytes32),bytes)
```

Adding the execution-version field changes the selector relative to a request without it. It cannot
be omitted or filled with zero as a compatibility shortcut. The route remains the separate second
argument; its [wire format](../engine/README.md) is unchanged. The payer is `msg.sender`, not a request
field. Native input uses the [native sentinel and value rules](../router/README.md#swap-and-prepare-abi),
not the zero address. Transaction signing covers the entire encoded call, including both hashes and
route bytes; this version mechanism does not introduce an EIP-712 order signature.

## M7 prepare adaptation

1. Pin a canonical simulation block, recording both its number and hash. At that same chain state,
   read the Router proxy's `executionVersion()`, `engine()`, current SPOT fee policy and enabled terms,
   pause state, and the bound Engine's compatibility and resource limits. `FeeProduct.SPOT` has ABI
   value `1`. Reject an unbound/zero-version or unavailable configuration. Use a block-hash selector
   where supported; if using a block number, recheck its canonical hash and discard on a reorganization.
2. Encode the eight-field request above. Keep the selected route, amount, recipient, minimum and
   deadline bound to the user's intent; a configuration change is not permission to silently change
   the chosen route or relax protections. Approve Router for ERC20 input, not Engine. Native input
   requires exactly `value = amountIn`; ERC20 input requires `value = 0`.
3. Simulate the complete Router proxy call at the pinned block using the actual sender, calldata,
   value and realistic gas budget. Do not simulate Engine directly. Decode the returned
   `ExecutionReceipt`; check the version, policy, route hash and request identities against the
   prepared call. The final on-chain amounts can differ from simulation while still satisfying the minimum.
4. Persist the chain ID, Router proxy, simulation block number/hash, observed Engine address,
   execution version, fee-policy hash, route bytes/hash, sender, recipient, amounts, deadline, exact
   transaction `to/data/value` and simulation outcome. These are prepare metadata, not extra on-chain
   request fields. Cache reuse must account for the entire prepared context, not only the route hash.
5. Observe `EngineSet` and `Upgraded` from the Router proxy and invalidate affected earlier prepares.
   Monitor fee-policy and availability changes independently. Recheck the canonical state and
   protections before returning or reusing a prepare; missed event notifications must not make an
   obsolete cached result authoritative. Once signed, calldata cannot be patched without a new signature.
6. Decode `ExecutionVersionMismatch(bytes32 expected, bytes32 actual)` as a stale execution context.
   Discard that prepare and rebuild/resimulate under the current context, preserving the user's
   intent. Do not merely substitute the latest hash into old calldata or repeatedly rebroadcast it.
   A paused Router can return `EntryPaused` before version checking; Engine compatibility is checked
   before mismatch detection too. Error handling must not assume every stale prepare returns the
   same error. Funds revert on failure, but gas does not.

A Router upgrade requires both invalidating prepares and checking the deployed implementation's
supported ABI/behavior. Reading a new hash alone is not acceptance of an unknown implementation.

## M8 event projection

Decode the actual Router event, emitted from the Router proxy only after successful settlement:

```solidity
event SwapSettled(
    bytes32 indexed routeHash,
    address indexed payer,
    address indexed recipient,
    ExecutionReceipt receipt
);
```

The tuple in log data has this exact order; all amounts are raw integer token units:

| Position | Type | Field |
| --- | --- | --- |
| 0 | `bytes32` | `executionVersion` |
| 1 | `bytes32` | `routeHash` |
| 2 | `address` | `payer` |
| 3 | `address` | `recipient` |
| 4 | `address` | `tokenIn` |
| 5 | `address` | `tokenOut` |
| 6 | `uint256` | `amountIn` |
| 7 | `bytes32` | `feePolicyHash` |
| 8 | `address` | `feeToken` |
| 9 | `uint256` | `grossAmountOut` |
| 10 | `uint256` | `feeAmount` |
| 11 | `uint256` | `netAmountOut` |

Canonical event topic input:

```text
SwapSettled(bytes32,address,address,(bytes32,bytes32,address,address,address,address,uint256,bytes32,address,uint256,uint256,uint256))
```

Topic 0 is the keccak256 of that signature; topics 1-3 are route hash, payer and recipient. The data
contains the complete static receipt tuple, including duplicates of those indexed fields. Decode
using the ABI and verify those duplicates agree. `executionVersion` is not an indexed topic.
There is no `ExecutionSettled` event in this implementation. The provided original design does not
freeze that name, so this is the explicit event contract, not a claimed rename of a mandated event.

M8 must:

- Filter by chain and deployed Router proxy, decode the correct ABI, and persist the full receipt
  plus block number/hash, transaction hash, transaction/log positions, and observed/finalized state.
  Use a canonical log identity such as `(chainId, blockHash, transactionHash, logIndex)` and reverse
  orphaned projections on reorganization. Neither `routeHash` nor `executionVersion` uniquely
  identifies an execution; identical routes and versions can occur repeatedly in one transaction.
- Use the event's execution version for the historical record. Do not label an old swap using a
  current `executionVersion()` call. A hash cannot be decoded to recover Engine identity. If an
  Engine address is needed, retain verified prepare metadata and reconstruct the historical binding
  from the initial deployment and ordered `EngineSet` logs. Process configuration changes in chain
  order, including within a block or transaction; an end-of-block getter can describe a later binding.
- Project `EngineSet(previousEngine,newEngine)` and `Upgraded(implementation)` from the Router proxy
  as configuration history and invalidation signals. Do not watch an Engine proxy: it no longer exists.
  Keep this history separate from swap receipts; a configuration event is not a successful swap.
- Treat `routeHash` as `keccak256(route)` over the raw route bytes, not all calldata. `tokenIn` and
  `tokenOut` preserve the request's native sentinel where used. `feeToken` is the normalized output
  ERC20, including wrapped MNT for native output. Gross, fee and net share that output asset's units;
  `grossAmountOut = feeAmount + netAmountOut`. Net output is not trading profit, especially for
  same-asset round trips. Zero net output is permitted when the minimum allows it; do not require a
  positive output or transfer event to recognize settlement. Join fee terms by the recorded
  `feePolicyHash`, not today's current policy. No order hash, execution key, strategy fill ID or explicit
  Engine field is present.
- Obtain route bytes from the corresponding call input or verified prepare metadata and check the
  route hash. A contract wallet may call Router internally: the top-level transaction input need not
  be `swap`, and the transaction sender need not equal the receipt's payer. The payer is Router's
  immediate caller. Route bytes provide hop tokens, slots and payloads that logs alone cannot recover.
- If projecting `HopExecuted`, follow the [per-hop rules](../engine/README.md#per-hop-execution-events).
  Logs come from the bound immutable Engine, precede their Router settlement, and contain no route
  hash or execution version. Associate them with the correct call/settlement boundary, not only
  a transaction hash or instruction index; multiple swaps can occur in one transaction. Zero-input
  instructions emit no hop log. Failed swaps leave no committed hop or settlement logs, so a trace
  or a simulated return is not proof of an on-chain fill.

An RPC transaction receipt contains status and logs, not the Solidity return tuple. Index the
`SwapSettled` log's receipt for mined swaps; a tuple decoded from `eth_call` is only a simulation result.

## Shared documentation and acceptance checklist

| Owner / document | Required update |
| --- | --- |
| Execution and settlement design, prepare/replacement sections | Adopt the amendment above; retain immutable Engine replacement and add the request, receipt, hash and invalidation contract |
| M7 `quote-and-prepare.md` and client bindings | Add coherent-block reads, the eight-field tuple, prepare metadata, invalidation and mismatch recovery; update callable ABI |
| M8 `order-and-transaction-operations.md` and indexer bindings | Add the swap event/receipt projection, configuration history, call boundaries and reorg rollback; do not introduce strategy fields into phase-one swaps |
| Shared API examples and SDK fixtures | Publish matching calldata, return decoding, event and error fixtures from the same contract release |

Contract-side evidence already exists; service-side items below remain acceptance requirements,
not claims that M7/M8 have passed integration tests:

| Check | Existing contract evidence | Service acceptance |
| --- | --- | --- |
| Standard ABI hash and getter match | [ExecutionVersionEncoding.t.sol](../../test/router/ExecutionVersionEncoding.t.sol) | Match the published vector; wrong packed/string encoding must be detected |
| Upgrade/replacement invalidates before funding; switching back does not revive old calls; failed governance changes roll back | [Upgrade.t.sol](../../test/router/Upgrade.t.sol) | Invalidate on both signals, handle same-address rebinding, rebuild and resimulate; preserve balances/allowance on reverted calls |
| Fee-policy changes are independent of execution version | [GovernanceAndFees.t.sol](../../test/router/GovernanceAndFees.t.sol) | Reject stale/disabled policies even when execution version is unchanged |
| Full request/receipt/event ABI and exact settlement amounts | [FundingAndSettlement.t.sol](../../test/router/FundingAndSettlement.t.sol), [ABI fixtures](../../test/fixtures/interface-abi/) | Decode ERC20 and native fixtures, duplicate indexed identities and raw units correctly |
| Multiple executions, skipped instructions and hop boundaries | [HopEvents.t.sol](../../test/engine/HopEvents.t.sol) | Do not merge repeated routes; distinguish simulation from mined settlement |
| Atomic settlement rollback and canonical-chain projection | [FundingAndSettlement.t.sol](../../test/router/FundingAndSettlement.t.sol) covers funds rollback; reorg handling is service-side | Roll back orphaned fills and configuration history; do not index caught failed calls as swaps |

The contract ABI and implementation are unchanged by this documentation amendment. M7/M8 code,
upstream server documents, network deployment and end-to-end service verification are separate
integration work; no server update is implied by a local documentation commit.
