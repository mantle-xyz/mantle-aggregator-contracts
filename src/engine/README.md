# Engine execution and route encoding

`RouterEngine` executes a compiled, exact-input swap program. The compiler chooses the fund graph
and instruction order off chain. The Engine validates the complete program's structural invariants
and Registry admission before calling a protocol; it does not discover routes on chain.
`JIT_SWAP` can select among the instruction's registered
candidates for the same resolved input amount and output asset.

See [Router responsibilities, funding and settlement](../router/README.md). Router uses a UUPS proxy;
Engine is directly deployed with immutable Router, Registry, and resource limits. This document describes the implemented swap format, not a
production-readiness claim or a strategy-order interface.
The [Router conformance table](../router/README.md#design-conformance-and-integration-clarifications)
records agreed changes and wording that must also be reflected in shared integration documents.

## Packed route version 1

All numbers are unsigned and big endian. There is no ABI padding inside the route. The outer
`swap(SwapRequest,bytes)` call still uses standard Solidity ABI encoding.

| Part | Encoding |
| --- | --- |
| Header | `version:u8, tokenCount:u8, slotCount:u8, instructionCount:u16` |
| Token table | `address[tokenCount]`, 20 bytes per address |
| Slot descriptions | `tokenIndex:u8[slotCount]` |
| Instruction prefix | `opcode:u8, inputMode:u8, outputSlot:u8, payloadLength:u16` |
| SINGLE input | `inputSlot:u8, amountMode:u8, bps:u16` |
| MERGE_INTO input | `mergedSlot:u8, amountMode:u8, bps:u16, memberCount:u8, members:u8[]` |
| Candidate | `adapterId:u16, dataLength:u16, protocolData:bytes` |
| SWAP payload | one Candidate |
| JIT_SWAP payload | baseline Candidate, `candidateCount:u8`, Candidates, `minImprovementBps:u16` |

- Opcodes: `SWAP=0`, `JIT_SWAP=1`.
- Input modes: `SINGLE=0`, `MERGE_INTO=1`.
- Amount modes: `ALL=0`, `BPS_OF_PARENT=1` (the internal constant is `T.BPS`), `REMAINDER=2`.
- `payloadLength` counts only the payload; it excludes the five-byte prefix and the entire InputSpec.
- `candidateCount` excludes the baseline. Zero additional candidates is valid for JIT.
- Every read is bounded by its enclosing range. Every payload and the complete route must be fully
  consumed. Unknown enums, invalid indices, truncated fields and trailing bytes are rejected.
- Runtime slot balances and registry entries are not encoded. Protocol data is opaque to the
  generic decoder; its interpretation belongs to the registered protocol adapter.

The decoder reads directly from calldata. Only Candidate protocol data is copied into the in-memory
program; there is no preliminary copy of the entire route or each instruction payload.
`RouterEngine.FORMAT_VERSION()` and the decoder use the same constant.
This wire-format version is distinct from the Router/Engine call `INTERFACE_VERSION()` and the
prepare's `executionVersion()`. See the [version binding contract](../router/README.md#router-upgrades-engine-replacement-and-version-binding)
for the exact execution-version hash and validation order.

`MalformedRoute(offset)` reports a zero-based byte offset in the **original route**, excluding the
outer ABI wrapper. Invalid values report their field's start; failed reads report the attempted read
start; unconsumed bytes report the first leftover byte. Unsupported versions and resource limits
have separate errors. Zero token, slot, or instruction counts report `MalformedRoute` at header
field offsets 1, 2, and 3 respectively. Merge counts below two report `MalformedRoute` at the count
field; counts above the configured limit report `ResourceLimit`. Zero additional JIT candidates
remain valid. An offset does not indicate that any earlier instruction executed.

Token and slot tables each contain 1 to 255 entries. The wire's instruction count is 16 bits, but the
compiler must also respect the configured `MAX_INSTRUCTIONS`, `MAX_JIT_CANDIDATES`,
`MAX_MERGE_INPUTS` and `MAX_ROUTE_BYTES` getters on the target Engine. The Engine enforces the total
route-byte limit before decoding. The candidate limit excludes the baseline; a merge requires at
least two members. Every token-table entry must be referenced by at least one slot; unused entries
are rejected with `InvalidTokenTable` before adapter validation or Engine balance queries. Multiple
slots may reference the same token-table entry.

The Engine constructor accepts merge limits from 2 through 255, the range of its `uint8` field.
Deployment profiles retain the measured default of 4; a higher cap requires its own resource
qualification. The cap is fixed for an Engine deployment, so changing it requires deploying a new
Engine and governed rebinding, but not changing the route format or constructor source. Slot,
instruction and fund-graph constraints still apply: a configured ceiling of 255 does not promise
that a 255-member merge can be encoded in a valid program. Wire representability alone does not
make a route executable.

## Fund graph and runtime amounts

Slot 0 contains only the current swap's funded input. Every other slot has one producer. A produced
slot contains the actual balance-delta output, never a quoted or compiler-estimated amount.

- `ALL` is the only consumption of its source slot and closes it.
- `BPS_OF_PARENT` uses the slot's frozen initial amount: `floor(baseAmount * bps / 10_000)`.
  Each bps value is between 1 and 10,000 and a slot's sum cannot exceed 10,000.
- A split ends with `REMAINDER`, which consumes everything left, including rounding dust, and
  closes the slot. Percentages are not applied to the decreasing balance.
- Merge members must be sorted, distinct, previously produced, unconsumed and of the same token.
  All members close before the fresh merged slot is credited. The merged amount becomes a new
  frozen parent. A merge may immediately consume ALL or BPS, but not REMAINDER.
- A zero resolved amount still consumes/initializes slots structurally and produces a ready zero
  output. Only the external quote and swap are skipped.
- Terminal slots must be swap outputs in the requested output token. Every other slot must close.
  Each hop returns its output to Engine; the phase-one flow has no direct hop-to-hop delivery.
- Every hop exchanges distinct tokens, but the overall route may return to its input asset, such as
  `A -> B -> A`. Fresh output slots keep the dependency graph acyclic even when token addresses
  recur. Zero-instruction programs and a direct same-token swap remain invalid.

When the final asset equals the funded input, Engine's baseline excludes this call's input once,
so the final balance increase above historical dust equals gross terminal output, not output minus
the initial funding. Router independently verifies the amount returned. The terminal amount is not
a profit calculation; the payer's input spending and the recipient's output are separate movements.

The complete format and graph are checked before any protocol quote or Executor dispatch. Router
has already funded Engine at that point, but a failure reverts the entire transaction, including
ERC20 transfers/allowances and native wrapping. After execution, Router verifies total gross output,
charges the configured fee once on the aggregate, checks the net minimum and pays the recipient.
Positive funded input is required, while a zero net minimum is valid. Actual zero output can settle
under that minimum; Router skips the zero-value payout and native unwrap rather than calling a
recipient with no funds.

Whole-program validation does not preflight every protocol payload. The generic decoder keeps
protocol data opaque, and admission checks bind Registry entries to their code and quote limits.
The corresponding Quoter/Executor validates protocol-specific pool, direction, payment and callback
details when it runs. Optional JIT quote failures follow candidate-skip rules; a selected execution
failure rolls back every earlier hop. Zero-input instructions do not perform protocol calls or a
separate protocol-payload validation call.

## Immutable configuration and Executor trust

Engine's constructor fixes `ROUTER`, `REGISTRY`, `MAX_INSTRUCTIONS`, `MAX_JIT_CANDIDATES`,
`MAX_MERGE_INPUTS`, `MAX_ROUTE_BYTES`, `MAX_QUOTE_GAS`, and `QUOTE_GAS_RESERVE` in runtime code.
`executionRevision()` returns the pure constant `1`. Engine has no initializer, upgrade function,
governance role, persistent business storage, or before/after proxy configuration digest.
Deploy a replacement to change code or limits, then switch Router's binding through its timelock
while Router is paused. Deployment itself is allowed while the current Router remains active.

Executors still run by trusted delegatecall in Engine's context. Immutables prevent persistent slot
writes from changing the bindings, but do not sandbox admitted code: it shares Engine's balances,
storage address space and transient context. Protocol admission, immutable Executor code identity
and review of the shared StepContext ABI remain part of the trust boundary. Swap funding and all
protocol effects still roll back when execution or settlement fails.

## Failure positions

`QuoteFailed(instructionIndex, adapterId)` identifies the JIT instruction whose baseline quote
failed. The baseline is always candidate 0, so this error does not repeat its candidate index.
`ExecutorFailed(instructionIndex, candidateIndex, adapterId)` identifies the selected Executor
call that reverted. Both indices are zero-based positions in the original route, matching
`HopExecuted`; skipped zero-input instructions and failed optional quotes never renumber them.
Candidate 0 denotes the fixed source or JIT baseline. Candidate index distinguishes different
sources using the same Adapter ID.

These errors identify the failure location, not the underlying protocol reason. Executor callback
rejections can surface as `ExecutorFailed`; raw revert data is not copied or bubbled. Other Engine
validation and accounting errors keep their existing types. Optional candidate quote failures are
still skipped, and baseline quote or selected execution failure still reverts without swap fallback.
Success logs also roll back, so they cannot locate a failed transaction on their own.

Error decoders must use the new two-field `QuoteFailed` and three-field `ExecutorFailed` signatures;
the earlier one-field selectors no longer apply. Call signatures, route encoding, quote sandbox
boundaries and the shared transient storage layout are unchanged by positional error reporting.

## JIT quote gas budgets

A JIT instruction quotes its baseline (candidate 0) first and its optional candidates after it.
The two are budgeted differently because their failures have different consequences.

**Baseline: not capped.** A failed baseline quote always reverts the whole transaction, so a gas
cap cannot change which route executes; it can only make the transaction need more gas than the
quote uses. The baseline quote therefore forwards all remaining gas except `QUOTE_GAS_RESERVE`
and the call overhead (EIP-150 may keep 1/64 more). In SANDBOX_CALL mode the sandbox forwards
its own remaining gas to the Quoter the same way. A baseline that reverts quickly or returns
malformed data reverts with `QuoteFailed`. A baseline that consumes its whole forward ran out
of transaction gas and reverts with `InsufficientQuoteGas()`: Engine compares the gas left after
the call with what remains when a child uses everything it was given, and the sandbox reports
the same condition through its exact four-byte error. An `INVALID` opcode consumes all gas and
is reported the same way. The baseline's registered `quoteGasLimit` is still validated at use
(nonzero and at most `MAX_QUOTE_GAS`) but does not bound its quote.

**Optional candidates: capped.** The Registry's `quoteGasLimit` caps gas forwarded to the Quoter
itself in both STATIC and SANDBOX_CALL modes. Sandbox framing does not consume that allowance.
Engine calls its sandbox directly, then the sandbox calls the Quoter. The gas formula accounts
for the inner Quoter call's EIP-150 cap, payload-sized memory/copy cost, and fixed framing
overhead. The outer self-call separately checks its EIP-150 cap and retains `QUOTE_GAS_RESERVE`.
These allowances reserve gas; unused gas returns to the caller, rather than being charged as a fee.

Each capped quote call checks available gas **after** calldata encoding. Insufficient transaction
gas reverts with `InsufficientQuoteGas()` instead of silently skipping a viable candidate. The
sandbox checks again before calling the Quoter and propagates its own budget error. A candidate
Quoter that actually reverts, exhausts its configured cap or returns malformed data is skipped.
Quoter revert data cannot spoof the Engine's budget error or the sandbox result. All sandbox
state changes still roll back. This distinguishes the design's Section 8.1 candidate "over gas"
case from a transaction that cannot provide the registered evaluation budget; the latter must
not silently exclude a candidate.

The exhaustion check is diagnostic and recognizes only a Quoter that consumes its forward in its
own frame (or in the sandbox's). If a pool called by the Quoter runs out of gas and the Quoter
bubbles that revert, the Quoter frame returns its EIP-150 share and the failure reports as
`QuoteFailed`. Conversely a Quoter that halts exceptionally (`INVALID`, a state write under
STATICCALL) consumes all gas at every limit and always reports `InsufficientQuoteGas`. Both
errors revert; off-chain callers should re-simulate at the block gas limit to tell them apart.

**Admission requirement.** Because the baseline's forward now grows with the transaction gas
limit, a baseline Quoter's result must not depend on the gas it receives: with enough gas it
returns the deterministic quote, otherwise it reverts. A Quoter that catches an inner failure
and returns a fallback, or that branches on `gasleft()`, would let whoever sets the gas limit
change the baseline and therefore the winner. The current Quoters satisfy this: V3 re-raises
every revert other than its own `QuoteResult`, and the others make no guarded calls. New
adapters must be reviewed for it before registration (see the adapter README).

Together these keep the outcome independent of the transaction gas limit: below the gas a route
needs, it reverts; at or above it, the same candidates are compared. A gas estimate found by
binary search therefore never lands on a cheaper, degraded execution, and it is driven by the
gas the baseline actually uses, not by its registered cap.

The framing allowance targets the direct Engine sandbox ABI and Prague compiler pipeline.
Changes to that path require rechecking its gas bounds. `test/engine/QuoteGas.t.sol` exercises
direct Engine calls near the 2,000,000-gas configured maximum, the largest allowed route payload,
uncapped and exhausted baselines, underfunded transactions, over-budget Quoters and spoofed
budget errors.

## Per-hop execution events

`HopExecuted(instructionIndex, candidateIndex, adapterId, amountIn, amountOut)` is emitted by the
Engine once for each executed instruction. Both indices are zero-based. Candidate 0 means
the fixed source for SWAP or the baseline for JIT; additional JIT candidates start at 1. Candidate
index distinguishes sources that share an Adapter ID. Indices keep their positions in the route
when earlier zero-input instructions are skipped.

Amounts are raw token units: input is the resolved amount whose exact consumption was verified,
and output is the actual Engine balance increase. Output does not report the selected quote or
subtract Router fees. Nonzero input with zero output still emits; zero input, quote attempts and
unselected candidates do not. Tokens, slots and candidate payloads remain in the route bytes.
The event uses one signature topic and five ABI words, with no indexed fields or new storage.

Each call starts a fresh instruction sequence. Hop events precede that call's final Router
settlement event; repeated routes in one transaction remain separate executions. Neither the
instruction index nor the route hash is a unique execution ID. Later execution or settlement
failure reverts all logs from that swap along with its funds.
The event and positional errors are part of the published interface ABI. Off-chain decoders must
use the `AggregatorRouter` implementation ABI for settlement events and custom errors, and
`IRouterEngine` for `HopExecuted`, including argument types and event indexing.
`IAggregatorRouter` publishes callable functions but does not declare `SwapSettled` or Router errors.
The [M7/M8 integration guide](../interfaces/README.md) specifies the artifact paths and projection rules;
do not infer selectors from the design's abbreviated names.

## Conformance coverage

`test/engine/RouteDecoder.t.sol` includes independent literal byte vectors from the design:

| Vector | Size | Instructions | Instruction byte ranges (end exclusive) |
| --- | --- | --- | --- |
| Split, multi-hop, JIT and merge | 182 bytes | 5 | `[92,114), [114,128), [128,142), [142,156), [156,182)` |
| Merge followed by split | 130 bytes | 4 | `[71,85), [85,99), [99,116), [116,130)` |

Tests assert decoded fields, candidates and terminal slots; reject every truncated prefix, invalid
nested lengths and trailing bytes; and exercise resource boundaries and opaque protocol data.
The one-byte adapter data in these design vectors is illustrative, not executable adapter calldata.

`test/engine/Execution.t.sol` exercises actual resolved amounts, including `101 + 199 = 300` merged
funds split into `180 + 120`, zero branches, frozen-parent rounding and aggregate fee settlement.
`test/router/FundingAndSettlement.t.sol` verifies that an invalid later instruction cannot trigger
earlier protocol calls, and that both ERC20 and native funding roll back. Existing
`test/adapter/RouterIntegration.t.sol` covers the shared ABI with the repository's Registry and
protocol adapter implementations using local protocol fixtures.

`test/engine/MergeJIT.t.sol` combines split, merge, JIT and remainder settlement in a bounded
four-instruction template. An independent arithmetic model varies upstream execution rates,
quote and execution rates, both split proportions, and quote modes. It checks every candidate's
exact quote arguments, actual venue inputs and outputs, the receipt, finite payer allowance, and
historical balances for all three assets. Explicit zero/rounding cases complement fuzzing. Late
quote, selected execution, last-hop and minimum-output failures must restore the complete funds
snapshot; an immediate successful swap then checks recovery within the same test transaction.

`test/engine/HopEvents.t.sol` checks the event ABI and Engine emitter, fixed and JIT sources,
actual split/merge amounts, zero branches, and repeated-call settlement boundaries. Late-failure
atomicity is covered by the settlement tests; Foundry's log recorder is not used to claim mined
receipt behavior for reverted calls.

`test/engine/ErrorPositions.t.sol` checks error positions after executed and skipped instructions,
failed baseline quotes in both quote modes, same-Adapter JIT candidates, and callback rejection.
Exact call expectations verify no fallback attempts even when the entire execution reverts;
rolled-back protocol counters alone would not establish that property.
