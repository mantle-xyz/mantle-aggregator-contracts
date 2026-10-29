# Router and Engine: phase-one swap execution and settlement

The router subsystem is the on-chain execution boundary for the aggregator. Phase one implements exact-input
`swap` only. `AggregatorRouter` uses a UUPS implementation behind an ERC1967 proxy.
`RouterEngine` is a directly deployed immutable contract. The Router retains protocol-fee policy management,
fee accounting, and final net-output protection. SPOT fees are governance-configurable; the initial
bootstrap policy uses zero fees.

This is development work, not a production-readiness or audit claim. Production adapter implementations
and pinned Mantle fork tests now live in this repository. Shared off-chain ABI agreement, deployed
configuration review, and production acceptance remain release dependencies.

## Scope and design baseline

The baseline is the server `refactor` design at
`e35e181bc4a2aa706eb8a543966a6c394f983f52`:

- [Architecture](https://github.com/mantle-xyz/mantle-aggregator-server/blob/e35e181bc4a2aa706eb8a543966a6c394f983f52/docs/architecture.md)
- [Route compilation and encoding](https://github.com/mantle-xyz/mantle-aggregator-server/blob/e35e181bc4a2aa706eb8a543966a6c394f983f52/docs/modules/plan-and-compilation.md)
- [Protocol integration](https://github.com/mantle-xyz/mantle-aggregator-server/blob/e35e181bc4a2aa706eb8a543966a6c394f983f52/docs/modules/protocol-integration.md)
- [Router execution and settlement](https://github.com/mantle-xyz/mantle-aggregator-server/blob/e35e181bc4a2aa706eb8a543966a6c394f983f52/docs/modules/router-and-settlement.md)

Engine follows the baseline: its code and configuration are immutable; changes deploy a replacement
Engine and use governed Router rebinding.

Agreed phase-one decisions and extensions to that baseline:

1. Retain that immutable Engine model; only Router uses a UUPS proxy.
2. Phase one has no strategy entrypoint, admission management, order identities, signature logic,
   cancellation/progress state, or strategy fee product. Future extension is an architecture
   constraint, not dormant order functionality in this implementation.
3. Every prepared swap binds an execution version. Router upgrades and Engine rebinding invalidate old prepares.
   This is an explicitly accepted extension to the baseline's off-chain Engine tracking, retained after
   removing the Engine proxy. It is part of the phase-one integration contract, not an optional client field.
4. One Router pause flag guards the phase-one swap flow; separate strategy pause controls are not
   implemented before a strategy entrypoint exists.
5. Historical fee-recipient addresses remain permanently excluded from Engine binding, including
   after their policies are disabled. This deliberate address-role restriction is retained.

AdapterRegistry, protocol Quoters, and protocol Executors are implemented separately in
[`src/adapter/`](../adapter/README.md). Payload encoders, solver, compiler, OrderManager, and off-chain
services remain outside the Router implementation. Unit tests use mock protocols; `task CheckFork`
exercises production adapters and real historical pools through Router and Engine.
The published route format and protocol payload/payment rules remain the integration contract.
Solidity selectors and the shared StepContext transient ABI must match protocol implementations
before release.

### Design conformance and integration clarifications

The following table records the local contract boundary against the design baseline above and the
provided design copies. It does not claim that the server documents or clients have been updated.
Section numbers refer to **Router execution and settlement**, except where noted.

| Area | Design reference | Implemented boundary |
| --- | --- | --- |
| Upgrade and phase-one scope | Sections 1.1, 11.3 | Router remains UUPS and Engine follows the immutable deployment/replacement model. Execution-version binding extends the prepare rules; phase one omits strategy entrypoints. |
| Request and graph acceptance | Sections 5.2-5.4, 10 | Positive input is required; `minAmountOut = 0` and multi-hop routes returning to the input asset are accepted. Every hop must exchange distinct assets. |
| Validation order | Sections 3, 5, 6; compilation Sections 7.4, 9.2 | Funding precedes Engine structural validation; all failures roll back funding. "Before external calls" means before protocol quote/execution, not before token funding calls. Protocol-specific payload checks occur in the corresponding Quoter/Executor. |
| Adapter admission at use | Sections 6, 8 | Every referenced adapter must be enabled with a well-formed quote mode and gas limit, and its Executor runtime must match the registered code hash. The Quoter runtime is checked only for JIT instructions, which are the only ones that call it; a fixed hop does not depend on its Quoter. Executor bindings keep temporary allowances cleared at every instruction boundary: the cleanup and residual-allowance check run when the step granted one. |
| Candidate gas failure | Section 8.1 | An optional candidate exhausting its registered cap is a failed quote and is skipped. Insufficient transaction gas to evaluate a candidate causes `InsufficientQuoteGas`, not silent candidate omission. The JIT baseline quote is not capped: its failure always reverts, so it forwards the remaining gas and reports exhaustion as `InsufficientQuoteGas`. |
| SPOT fee configuration | Section 10.1; updated product requirement | Zero is the bootstrap default. Governance may register and select nonzero rates below 10,000 bps without upgrading; prepared calls bind the policy hash. |
| Fee address roles | Section 10.1 | The selected policy's recipient cannot equal this call's payer or recipient, including zero-fee policies. Historical fee-recipient addresses remain excluded from Engine binding. |
| Prepare and route versions | Sections 5.2, 11.3 | `executionVersion`, `INTERFACE_VERSION` and `FORMAT_VERSION` have distinct responsibilities; exact hash encoding is specified below. |
| Logs and error decoding | Sections 9.2, 10, 11.1 | Use the published `SwapSettled`, `HopExecuted` and positional error ABI; see the Engine guide for indexing and rollback rules. |

The candidate-gas distinction, hash encoding, positional logs/errors and historical-address
constraint are integration details to carry into the shared server specification. The
[swap integration contract](../interfaces/README.md) provides the version-binding design amendment,
exact request/receipt/event boundary, M7/M8 adaptation responsibilities, and acceptance checklist.
Recording that agreement here does not establish that the server implementation has adopted it.
Protocol adapters remain responsible for their protocol-specific validation and the shared payment/callback ABI.

## Source boundaries

- `src/router/`: Router entrypoint, funding, governance, protocol fees, and final settlement.
- `src/engine/`: Engine implementation and execution-only libraries, including decoding, validation,
  JIT, quote sandboxing, and step payment/callback context. See the
  [Engine encoding guide](../engine/README.md) for wire fields, amount rules and conformance tests.
- `src/interfaces/`: shared integration ABI. `IRouterEngine.sol` defines the Router-to-Engine
  boundary independently of `IProtocolAdapter.sol`. The two implementations communicate through
  interfaces rather than importing each other. Protocol Executors share
  `src/engine/libraries/StepContext.sol` for the transient payment/callback ABI.

`script/router/DeployRouter.s.sol` deploys the Router implementation/proxy and a directly bound Engine.
Directory organization does not change ABI selectors, route encoding, storage namespaces, or
transient-context/version domains.

## Responsibilities and money flow

| Component | Responsibility |
| --- | --- |
| AggregatorRouter | Caller funding, request protection, native MNT wrapping, fee policy, actual gross verification, fee payment, minimum net output, recipient payment, swap receipt/event |
| RouterEngine | Independent decoder/whole-program validator, call-local slots, JIT, quote sandbox, trusted Executor dispatch, bounded callbacks/payments, actual token accounting |
| RouterFees | Immutable policy terms and hash, current SPOT binding, governed enable/disable, fee-rate admission rule |
| RouterGovernance | YAML-configured timelock authority, guardian pause, operator resume, execution guard |
| Protocol integration | Registry and protocol-specific quoting, canonical venue validation, execution and callback interpretation |

ERC20 input moves directly from `msg.sender` to Engine through Router `transferFrom`.
Native input is wrapped by Router and transferred to Engine. Each hop outputs to Engine; terminal
outputs return to Router. Router independently verifies gross, deducts fees once, and pays the
recipient. Any failed check reverts funding, protocol state, fees and payout together. Network gas
is not refunded by this atomicity guarantee.

## Swap and prepare ABI

`swap(SwapRequest request, bytes route)` is payable and always funds from `msg.sender`.
There is no caller-selected payer, arbitrary call target, or delegated order entrypoint.
The entrypoint binds this payer and the validated fee policy in a call-local context. Shared
funding and settlement use that same payer and return an `ExecutionReceipt`; `swap` emits
`SwapSettled` only after settlement completes. A future entrypoint can reuse this internal
flow with its own authorization and result event, without adding order semantics to Engine.

`SwapRequest` contains:

- `tokenIn`, `tokenOut`, `amountIn`, `minAmountOut`, `recipient`, `deadline`;
- `expectedFeePolicyHash`, equal to the enabled current SPOT policy;
- `expectedExecutionVersion`, equal to Router `executionVersion()`.

The native sentinel is `0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE`.
Native input requires exactly `msg.value == amountIn`; ERC20 input requires zero value.
Native input/output normalize to the configured wrapped token internally. `amountIn` must be
positive; `minAmountOut` may be zero. A zero minimum permits successful settlement with zero
output if the executed program consumes the full input. Invalid recipients, expired requests and
inexact input transfers are rejected.

The normalized input and output assets may match for a multi-hop route such as `A -> B -> A`.
Each hop must still exchange distinct tokens, consume its own source slots and produce fresh output
slots. A repeated asset is not a cycle in the slot-dependency graph. Empty programs, self-swaps and
zero-hop native/wrapped-token conversions are not supported. For a round trip, receipt `gross`
is the full terminal output, not profit after deducting `amountIn`; fees and the minimum apply to
that output in the same way as any other swap.

The prepare service must read both policy and execution version from a coherent chain context, bind them into the
calldata, and simulate the actual Router proxy call with the real sender/value. A simulation
success is not an execution guarantee. Ordinary user transaction signing covers the entire calldata,
including the compiled route, recipient and protections.

`ExecutionReceipt` and `SwapSettled` report execution version, route hash, payer, recipient,
assets, amountIn, fee-policy hash, fee token, gross, fee and net. They contain no order fields.
The event indexes route hash, payer and recipient and includes the complete receipt.
Neither the receipt nor this settlement event contains an Engine address field; `executionVersion`
indirectly binds the selected Engine. See the [M8 projection contract](../interfaces/README.md#m8-event-projection)
for the event ABI source, historical identity, and reorganization handling.

## ABI compatibility boundary

`tools/check-interface-abi.sh` checks `AggregatorRouter`, `RouterEngine`, `IAggregatorRouter`, and
`IRouterEngine` against reviewed normalized ABI fixtures in `test/fixtures/interface-abi/`. Each
fixture records the exact source, contract, and ABI; its canonical JSON hash is pinned in the gate.
Existing entries must remain unchanged, including recursive tuple component names/types/order,
inputs, outputs, mutability, event indexing and anonymity, and error arguments. Receive and fallback
entries are included. Constructors are excluded because they are deployment inputs; Router proxy
initialization remains part of its protected callable ABI. Engine constructor arguments and deployed
immutable values are checked by the deployment verification scripts.

Function selectors are checked against the compiler's method identifiers. Event topics and error
selectors are derived from canonical signatures, so signature changes cannot escape the existing
entry checks. The gate also requires each current published interface entry to exist in its
implementation, including newly added entries. That cross-check ignores parameter names and permits
a `nonpayable` interface function to be implemented as `view` or `pure`, and a `view` function as
`pure`; each contract's own baseline still preserves its reviewed names and mutability.

Router functions, events and errors may be added without replacing existing entries. Additions
become frozen only when deliberately included in the reviewed baseline. Engine's callable surface
must exactly match its baseline, rejecting added initializers, setters, proxy-upgrade methods,
receive or fallback entries until an explicit architecture and baseline review. Future Router
strategy entrypoints can preserve `swap` and its request/receipt structures, with any new state in
their own reviewed namespace. No strategy functionality is introduced by this gate.
Changes to a baseline require an explicit fixture and hash review; the tool never rewrites them.

This is a compatibility check, not evidence that runtime behavior is unchanged or that an interface
has been accepted by the off-chain team. Route-byte encoding, enum ordinals, transient StepContext
semantics, and storage layout need their separate tests and review. Production integration still
requires agreement on those contracts and the published ABI.

Run `./tools/check-interface-abi.sh` for a fresh production-source build with AST output. Only after
such a build may `INTERFACE_ABI_SKIP_BUILD=1` reuse artifacts; that option cannot detect stale build
output. `bash test/tools/interface-abi.sh` exercises the gate with isolated compiler fixtures.

## Fees

Fee-policy terms bind `(chainId, routerProxy, product, feeBps, feeRecipient)` and are immutable.
Policy management cannot silently modify registered terms. A different policy hash must be
registered and selected. Disabling the current policy blocks swaps; there is no free fallback.
Phase one defines only `NONE` (invalid) and `SPOT`; enum numbers and hash encoding are stable.

```
gross = sum of actual terminal outputs
fee   = floor(gross * feeBps / 10_000)
net   = gross - fee
net >= minAmountOut
```

`Math.mulDiv` avoids intermediate multiplication overflow. Fees are collected once after all
branches are aggregated, not once per hop or branch. Native output pays the fee in wrapped MNT
before unwrapping only the recipient's net amount. ERC20 payouts verify sender debit and recipient
credit. A native receiver may forward its payment; a successful exact-value call, not its final
wallet balance, establishes payment.

When `net == 0`, settlement performs no recipient token transfer, native unwrap or native receiver
call. The zero-output receipt is still emitted after the remaining balance checks pass. Historical
Router/Engine balances are never used to satisfy the minimum, including same-asset round trips.

SPOT rates are configurable from 0 through 9,999 integer bps (`feeBps < 10_000`). Bootstrap registers
and selects a zero-fee policy; zero is the initial setting, not a permanent contract restriction.
To change the rate or treasury, governance registers a new immutable policy and selects its hash
through the existing configured Timelock. Both calls can execute in one atomic batch. Registration alone
does not select the policy. No implementation upgrade or pause is required for a policy change.
Governance can also select a previously registered, enabled zero-fee policy to return to free swaps.

A policy change leaves `executionVersion()` unchanged but invalidates prepares carrying the previous
`expectedFeePolicyHash`. The Router rejects those calls before funding and never silently charges
the new rate. Nonzero fee, native payout, rounding, split aggregation and rollback tests run against
the production Router implementation, without a fee-admission override.

The current selected policy's `feeRecipient` cannot be this execution's payer or recipient, even
when the fee rate is zero, matching Section 10.1's per-execution role check. This is not a permanent
swap ban on a treasury: selecting a policy with another fee recipient removes that conflict.
Separately, registering any policy permanently records its fee-recipient address as ineligible for
Engine binding. Disabling a policy does not remove that historical role constraint. The read-only
`isFeeRecipient(address)` getter exposes that history across all rates for deployment checks.

## Route program and execution invariants

Route compiler `formatVersion = 1` remains unchanged. Big-endian header:
`version:u8 | tokenCount:u8 | slotCount:u8 | instructionCount:u16`, followed by packed token
addresses, slot-token indices and instructions. Opcodes are SWAP and JIT_SWAP; inputs are SINGLE
or MERGE_INTO; amounts are ALL, frozen-parent BPS or REMAINDER. Decoder must consume all bytes.

The complete program's structural invariants and all referenced Registry entries are validated
before protocol execution, after Router funding. Registry validation checks admission, code identity
and quote configuration; it does not decode opaque protocol payloads. Pool identity, protocol token
direction, venue/payment details and callback semantics are checked by the corresponding Quoter or
Executor when invoked. A malformed optional JIT quote can therefore be skipped; selected execution
failure rolls back the whole swap. Zero-input steps invoke neither protocol component.
Slots have one producer, cannot read future output, cannot be consumed twice, and must close
correctly. MERGE_INTO closes distinct same-token members and establishes a new frozen balance;
it does not create a token transfer or additional income. Terminal outputs must all be tokenOut.
Every nonzero hop spends exactly its resolved input and credits measured output once. Router and
Engine historical balances cannot subsidize the current request. Partial fills and transfer-tax or
rebasing assets are unsupported. Zero-input steps still perform their required bookkeeping.

JIT compares all candidates at the same actual input, against the original baseline threshold;
ties are stable. Baseline quote failure reverts, optional candidate quote failure can be skipped,
and a selected winner's execution failure reverts without executing another candidate. Static and
reverting-sandbox quote modes bound gas and return data. Engine calls its sandbox directly,
then the sandbox calls the Quoter; no Engine proxy hop is involved.
Insufficient transaction gas to evaluate the registered quote budget reverts the whole swap;
exhausting that budget inside an optional Quoter skips only that candidate. See the
[quote gas rules](../engine/README.md#jit-quote-gas-budgets),
[failure positions](../engine/README.md#failure-positions) and
[hop events](../engine/README.md#per-hop-execution-events) for the shared integration contract.

## Router upgrades, Engine replacement and version binding

The Router implementation constructor disables initializers, and its proxy is initialized atomically.
Engine is deployed with `constructor(address router, IAdapterRegistry registry, Limits memory limits)`.
`ROUTER`, `REGISTRY`, and the six resource-limit getters expose constructor-bound immutable values.
Engine has no proxy, initializer, UUPS implementation slot, governance role, configuration setter,
or persistent business storage. Swap balances remain in memory; step/callback state remains transient.

Only the Router's configured timelock, with a minimum delay at least its stored deployment-time floor, can upgrade the Router or
call `setEngine`. Both operations require Router to be paused and outside execution. Guardian may
pause; operator may resume; neither may upgrade or bind an Engine. Router upgrades retain its proxy
address. An Engine code or configuration change requires a new deployment and governed `setEngine`.
The replacement can be deployed and checked while Router remains active; only switching the binding
requires the paused governance operation. Engine's constructor validates its Router and Registry
bindings without requiring Router to be paused.

Initialization and governed `setRoles` share the same account checks. Operator must be an already
deployed contract account; zero addresses, EOAs and EIP-7702 delegated EOAs are rejected. Guardian
may be an EOA or a contract, but cannot be zero. Neither role may be the Router proxy itself or its
Timelock. Operator and Guardian may share an account; assigning both combines their permissions.
Role rotation replaces both addresses atomically through the existing Timelock and emits `RolesSet`;
it does not change the pause state or require a separate acceptance transaction. These checks run
only at initialization and role assignment, not on the swap path.

This is protection against address misconfiguration, not multisig certification. The Operator's
wallet implementation, owners and threshold must still be reviewed at deployment and each rotation.
`test/router/RoleRotation.t.sol` covers initialization, rotation, forbidden accounts and authority
transfer, including rollback when either proposed role is invalid.

Router maintains a monotonically increasing execution revision. Immutable Engine's
`executionRevision()` is a pure constant `1`. The existing execution-version hash shape and domain
are preserved; Router `executionVersion()` uses the following exact encoding:

```solidity
keccak256(abi.encode(
    "mantle.aggregator.execution.v1", // string
    block.chainid,                   // uint256
    address(this),                   // address: Router proxy
    routerExecutionRevision,        // uint64
    engine,                         // address: immutable Engine
    engineExecutionRevision         // uint64: 1 for RouterEngine
))
```

The domain is an ABI-encoded dynamic `string`, including its offset and length; it is not a
pre-hashed `bytes32`. `abi.encodePacked` produces a different value. Off-chain clients should
prefer the `executionVersion()` getter and read it with the fee policy and Engine configuration at
one coherent block. Any local recomputation must preserve the types, field order, domain and
addresses above. The getter returns zero when no Engine is bound.

Integration test vector:

```text
types:  (string, uint256, address, uint64, address, uint64)
values: ("mantle.aggregator.execution.v1", 5000,
         0x1111111111111111111111111111111111111111, 3,
         0x2222222222222222222222222222222222222222, 1)
ABI payload length: 256 bytes
keccak256: 0x8fb29b6144843ca157f148d98e30c76ee18bf054b82c20eaeb100c72b9c226bf
```

Router upgrades and every Engine rebinding increment the Router revision. Failed operations roll
back the revision bump. Rebinding to a previous Engine or returning to an older Router implementation
does not revive prepared calls from before the intervening change. A newly deployed Engine does not
change the active execution version until governance binds it. Even rebinding the same Engine address
increments the Router revision. This hash is not a digest of all mutable protocol state: fee policies
are bound independently, while pause state, Registry admission and market state must still pass
simulation and execution checks. See the [invalidation table](../interfaces/README.md#version-and-invalidation-rules).

`INTERFACE_VERSION` identifies the Router/Engine call contract. `FORMAT_VERSION` identifies route
bytes; these are separate concepts. Router checks Engine interface compatibility both on binding
and before swaps, so a mismatched Engine binding fails before funding even with a fresh prepare.
`setEngine` does not impose a wire-format version. The compiler reads the target Engine's
`FORMAT_VERSION()` and limits; Engine rejects unsupported route versions during decoding, before
protocol calls, with all earlier funding reverted. A compatible call interface does not imply that
arbitrary route-byte formats are supported.

A change affecting both components deploys the new Engine first, then uses a scheduled batch to
pause, upgrade Router with any governed migration, and bind the checked Engine. Resume explicitly
after verification. A failed batch reverts all its changes. Router reinitializer access must be
governed; Engine has no initialization or migration call. Version counters are compatibility
mechanisms, not protection against malicious governance/code.

This is a new phase-one deployment baseline, not an in-place migration from the earlier
swap-plus-order prototype. That prototype's ABI and storage assumptions are not preserved by this
scope change. The functional naming cleanup also establishes new `mantle.aggregator.*` namespaces
and matching transient-context/version domains before the first deployment. Earlier development
snapshots require fresh deployment; they must not be upgraded in place to this baseline. Executors
must compile against the shared StepContext in this baseline. Future releases must preserve these
identifiers or explicitly define a migration.

## Trusted Executor boundary

Only admitted immutable Executors may execute in Engine's context. Executors are highly trusted:
delegatecall shares the Engine's balances, persistent storage address space and transient context.
Immutable constructor bindings live in runtime code, so persistent slot writes cannot change them,
and Engine has no implementation or initialization slot used by its execution logic. The former
proxy configuration digest is removed; there is no persistent configuration to guard.
Payment-budget helpers and immutable bindings do not sandbox malicious admitted delegatecall code.
Review must still cover arbitrary storage writes, transient context manipulation, transfers and
external calls. Protocol Executor/Quoter replacement uses a fresh immutable contract and Registry ID;
Engine replacement uses a new immutable Engine and governed Router binding.

Callback dispatch verifies active execution and the bound venue; the Executor validates the protocol selector,
canonical venue and debt direction. Payment uses the current input token and budget, deductions
precede external calls, and temporary allowances are cleared. User allowances remain on Router,
which never delegates to protocol code and independently protects minimum net output.

The adapter registry and the Moe classic, Moe LB, and configured V3 protocol adapters in
[`src/adapter/`](../adapter/README.md) implement these interfaces.

## Future extension boundary

A future entry module can validate its own authorization and derive a single-execution context,
then reuse internal `_executeAndSettle`. It must use the same whole-call reentrancy protection,
caller-bound funding, version and fee checks, and independent recipient/net protection. Engine
need not understand order types. Future module state belongs in its own reviewed namespace.

No unused order types, reserved order slots or nonfunctional order entrypoints ship in phase one.
New APIs/events can be added without changing the published swap request or receipt. Long-term
order identity must not be tied to a transient prepare version; that policy belongs to a future design.

## Deployment and verification

`task DeployRouter NETWORK=<network> PROFILE=<profile>` uses the existing multi-wallet deployer runner.
The profile must supply `TIMELOCK`, `GOVERNANCE_MULTISIG`, `OPERATOR_MULTISIG`, `GUARDIAN`,
`ADAPTER_REGISTRY` and `WRAPPED_NATIVE`. Required, explicit resource inputs are `ROUTER_MAX_INSTRUCTIONS`,
`ROUTER_MAX_JIT_CANDIDATES`, `ROUTER_MAX_MERGE_INPUTS`, `ROUTER_MAX_ROUTE_BYTES`,
`ROUTER_MAX_QUOTE_GAS` and `ROUTER_QUOTE_GAS_RESERVE`. Missing limits fail before broadcasting; there is no implicit 2M quote budget. See the [gas calibration profile](../../deploy-config/README.md). No production addresses are guessed.
Direct Forge use follows ScriptBroadcast's EXTERNAL or LEGACY_PRIVATE_KEY mode.

The script reuses the supplied TimelockController with the profile delay. Before deploying, it checks its runtime
code and governance roles through `TimelockChecks` and requires the registry's governance to match.
It deploys the Router implementation and atomically initialized UUPS proxy, then a direct immutable
Engine bound to that proxy. Router remains paused/unbound. The deployment-only manifest records
Router implementation identity, Engine address/runtime code hash/constructor arguments, and dependencies. It does not
generate schedule/execute calldata or require `FEE_RECIPIENT`. Engine binding and the initial zero-fee SPOT policy
configuration belong to `PrepareBootstrapBatch`, which prepares one atomic batch and can recheck
the exact saved operation before execution. Activation remains a separate operator action. See the [deployment scripts guide](../../script/README.md) for the inputs, checks, and remaining
bootstrap steps.

Run `task Check` for isolated offline tests, the release/size/dependency/storage/ABI gates, and
shell-tool regressions. Deployment tests cover shared governance bindings, pre-deployment rejection
of invalid inputs, and the deployment-only manifest. Upgrade/replacement tests cover Router
initializer locks, authorization, preserved configuration/allowances, stale prepares, failed operations,
new isolated Router storage, Engine constructor bindings, and the absence of Engine proxy entrypoints.
The storage gate requires Engine's empty persistent layout and checks ordinary Router/Registry layouts
and compiler-materialized namespaces; namespace tests verify actual proxy writes at ERC-7201 locations.

Mocks exercise push, pull, callbacks and reverting quotes but do not certify production protocol payloads
or DEX mathematics. Stateful tests cover repeated two-branch swaps and alternating direct and
split/merge/JIT templates. They do not generate arbitrary graphs. Real protocol integration, Mantle
gas/resource limits, frozen shared adapter ABI, and independent security review remain required
before a production release.

`test/router/SequenceInvariants.t.sol` reuses the same Router proxy, Engine, balances and venues throughout each
sequence. Every action must reach an explicitly identified protocol/quote/minimum-output failure,
restore the complete funds snapshot, and immediately complete a valid swap in that same handler
call. Failures from unrelated causes cannot count as the injected failure. The handler grants a
finite input allowance per action and checks the remaining allowance, all temporary approvals,
Router execution lock, historical balances, cumulative payer spending and independently modeled
recipient receipts. Each asset's total balance across participants must also remain constant.
The ordinary 256-run, 64-depth invariant profile exercises these bounded templates; a deterministic
direct/merged/direct sequence covers all three payment modes and both quote modes. Zero-input
boundaries and exact candidate call arguments are covered separately by the Engine merge/JIT tests.

The floor is captured from the YAML-configured Timelock during initialization. It is stored independently of later Timelock changes and has no setter or migration entry point; see deploy-config/README.md.
