# M5 Router execution and settlement

This is the M5 implementation on `v2-develop`, migrated from commit
`035b5e54266825b7706d747322760759e2f88b71` on `codex/contracts-dev`. It uses the V2
skeleton's Solidity 0.8.28 / Prague / OpenZeppelin 5.6.1 toolchain, with `via_ir`
enabled for the M5 execution/settlement stack depth. OpenZeppelin 5.6.1 uses the
stateless UUPS implementation and no longer has a UUPS initializer. The existing
`src/MantleAggregator.sol` placeholder remains independent. **Do not upgrade an
old demo proxy to `AggregatorRouter`: its storage and ABI are not compatible.**
Deploy a new M5 proxy.

Design baseline: `mantle-aggregator-server`, `refactor`, commit
[`e35e181bc4a2aa706eb8a543966a6c394f983f52`](https://github.com/mantle-xyz/mantle-aggregator-server/tree/e35e181bc4a2aa706eb8a543966a6c394f983f52).
Read [architecture](https://github.com/mantle-xyz/mantle-aggregator-server/blob/e35e181bc4a2aa706eb8a543966a6c394f983f52/docs/architecture.md),
[M5](https://github.com/mantle-xyz/mantle-aggregator-server/blob/e35e181bc4a2aa706eb8a543966a6c394f983f52/docs/modules/router-and-settlement.md), and
[M3 byte format](https://github.com/mantle-xyz/mantle-aggregator-server/blob/e35e181bc4a2aa706eb8a543966a6c394f983f52/docs/modules/plan-and-compilation.md).
The documents describe semantic contracts and explicitly do not freeze the
Solidity ABI. The interfaces below are this implementation's proposed integration
ABI; M4/M6/M7 implementations must use the same types and selectors.

## Scope

| Component | Responsibility |
| --- | --- |
| `AggregatorRouter` | Stable UUPS proxy; caller authorization, exact funding, native MNT, independent gross check, fee/net settlement, receipts/events |
| `RouterFees` | Immutable fee-policy terms, product pointers, enable/disable, signed STRATEGY binding and current SPOT binding |
| `RouterGovernance` | Namespaced storage, 48-hour Timelock authority, separate guardian/operator powers and entry pauses |
| `RouterEngine` | Immutable execution kernel, whole-program validation, memory slots, quote selection, protocol dispatch, callback guard, terminal handback |
| `RouteDecoder` / `ProgramValidator` | M3 v1 decoding and producer/consumer/terminal derivation, including split/merge exclusivity |
| `StepContext` | Shared transient M4/M5 payment and callback context |
| `BoundedCall` | Fixed-size quote return handling and delegate dispatch without unbounded returndata copies |

**Not implemented here:** AdapterRegistry, protocol Quoters, protocol Executors,
OrderManager, signatures, order cancellation/progress, keeper, solver or compiler.
`interfaces/` only declares the external boundaries. Implementations under
`test/m5/Mocks.sol` are deliberately permissive test doubles, not deployable M4
adapters. The legacy demo on `develop` uses a different Adapter ABI.
Adjacent pool-to-pool delivery is not part of phase one: every hop returns funds
to Engine. There is no swap fallback, partial fill, persistent user vault, token
rescue, or administrative approval of user funds.

## Entry and receipt ABI

`swap(SwapRequest, bytes route)` is payable. Payer is always `msg.sender`;
`expectedFeePolicyHash` must equal the current enabled SPOT policy. SPOT policies
are constrained to zero bps in this implementation.

`executeOrder(ResolvedExecution, bytes route)` is nonpayable and callable only by
an admitted OrderManager. Payer is that manager, never an arbitrary owner. M6
verifies the signature, progress and conditions before calling; M5 verifies the
STRATEGY `FeeBinding` against its policy record. An old enabled STRATEGY policy
remains valid after the current pointer changes. `orderHash` and `executionKey`
are nonzero opaque identities echoed in the receipt; M5 does not implement replay
protection that belongs to M6.

M6/M7 can import the minimal `interfaces/IAggregatorRouter.sol` ABI.

Both return `ExecutionReceipt` from `interfaces/IM5Types.sol` and emit
`ExecutionSettled(orderHash, executionKey, routeHash, receipt)`. Receipts include
original input/output asset identities (native sentinel if used), payer,
recipient, amountIn, policy hash, ERC20 feeToken, gross, fee and net. Engine
identity is intentionally absent. Consumers observe `EngineSet` and invalidate
prepared executions when it changes.

Native sentinel: `0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE`. Native input is only
allowed for `swap`, with `msg.value == amountIn`. ERC20 input requires zero value.
Programs use wrapped native ERC20, never the sentinel. Native output pays fees
in wrapped native, unwraps only net and requires the native payment call to
succeed. The recipient may forward native funds during its receive function;
its final balance is not used as an incorrect ERC20-style delivery check.

Source and final assets must differ after native normalization; each hop must
also have different input/output assets. Fee-on-transfer/rebase tokens are not
supported. Deadline is inclusive (`block.timestamp <= deadline`).

## M3 format and accounting

All integers in packed route bytes are big-endian. Header:
`version u8 | tokenCount u8 | slotCount u8 | instructionCount u16`, followed by
20-byte token addresses, one token index per slot and instructions. The decoder
checks exact nested lengths and rejects truncation, unknown enums and trailing
bytes. See the M3 source for instruction and candidate layout. The test suite
includes its exact 182-byte example, with test token addresses substituted.

`ALL=0`, `BPS_OF_PARENT=1`, `REMAINDER=2`; `SINGLE=0`, `MERGE_INTO=1`;
`SWAP=0`, `JIT_SWAP=1`. Every BPS group must end in exactly one REMAINDER, including
when the BPS sum is 10000. A standalone REMAINDER without a preceding BPS is
rejected; use ALL for a single consumer. MERGE_INTO produces a fresh bookkeeping
slot, never a terminal, and requires sorted distinct exclusive members.

Slots are memory objects, not Solidity storage. Their base is frozen on credit,
consumption is reserved before protocol calls, and zero amounts still produce
ready slots. Engine records pre-existing token balances **after funding minus
amountIn for the input token**; subtracting that input is essential. It reconciles
all TokenTable balances against baseline plus live slots after every hop, then
requires all balances to return to baseline after handing back terminal gross.
Router independently measures gross received, calculates the fee once with full
precision, checks net and verifies exact ERC20 delivery. Historical balances are
preserved by both contracts.

## M4 ABI to integrate

- `IAdapterRegistry.getAdapter(uint16) -> AdapterEntry`: ID 0 is invalid. Entry
  order/types are executor/address, quoter/address, quoteMode/uint8,
  quoteGasLimit/uint32, enabled/bool, executorCodehash/bytes32,
  quoterCodehash/bytes32, revision/bytes32. Unknown IDs revert or return a disabled
  entry. M4 must make identity/configuration append-only. Engine validates every
  referenced entry, including losing JIT candidates, before the first swap.
- `IProtocolQuoter.quoteExactIn(address tokenIn, address tokenOut, uint256 amountIn,
  bytes data) -> uint256`: exactly 32 return bytes. QuoteMode is NONE=0, STATIC=1,
  SANDBOX_CALL=2. Input asset/direction comes from Engine; protocol payload must
  not override it. Engine uses one unchanged actual input for all candidates.
- `IProtocolExecutor.swap(address tokenIn, address tokenOut, uint256 amountIn,
  bytes data)`: delegatecall, no return value consumed. Executor validates its
  narrow payload and canonical venue, binds venue once and uses StepContext.
  Recipient is `address(this)` (Engine), never inherited `msg.sender` (Router).
  The Executor must not depend on its own storage or initialize Engine storage.
- Explicit callback selectors are `uniswapV3SwapCallback`, `agniSwapCallback`,
  `fusionXV3SwapCallback`, all `(int256,int256,bytes)`. Engine forwards the original
  calldata by delegatecall only to the active executor. M4 must independently
  validate the expected selector, immutable factory/canonical venue, tokens and
  positive debt direction. These checks are not replaced by Engine's guard.

A Quoter's malformed return, revert or gas exhaustion fails that quote. A failed
baseline aborts; a failed candidate is skipped. A sandbox quote uses a restricted
self-call, runs the Quoter with CALL, then deliberately reverts the child frame.
Only a successful inner call returning exactly one word can generate QuoteResult;
a Quoter cannot spoof success by reverting with that selector. Engine copies at
most 32 bytes for a quote or 36 bytes for its sandbox envelope. JIT improvement
uses a full-precision comparison against the original baseline, ties are stable,
and a selected swap executes exactly once. Actual output may be below the quote
provided final net still meets the user's minimum.

### StepContext transient ABI v1

Slots are `keccak256(abi.encode(keccak256("mantle.aggregator.m5.step.v1"), uint256(field)))`.
All fields occupy one EIP-1153 word in **Engine's** context:

| Field | Meaning |
| --- | --- |
| 0 | Phase: IDLE=0, QUOTE=1, SWAP=2, CALLBACK=3, CLEANUP=4 |
| 1 | Active executor address |
| 2 / 3 | Input / output token address |
| 4 | Remaining input payment budget |
| 5 | Bound canonical venue |
| 6 | Exact-approval flag |
| 7 | Router address, excluded from venue binding |

M4 uses the checked internal helpers `bindVenue`, `pay`, `approveExact`, `tokenIn`,
`tokenOut`, `remaining`, and `venue`. Budget is deducted before external transfer
or approval. Approval is exact, only once per step, with no pre-existing allowance;
Engine revokes/checks it at step end. Multiple sequential callback debts can spend
one cumulative budget; nested callbacks are rejected. Quote and cleanup phases
cannot pay. All fields are cleared at the instruction boundary. Slot balances
remain in Engine memory and are not shared with delegatecalled code.

Executor is trusted high-privilege code: these helpers are an integration contract,
not isolation from a malicious delegatecall implementation. Registry governance,
codehash verification and protocol code review are still required. User approvals
remain on Router/OrderManager, and net protection remains independently in Router.

## Governance and deployment

Storage uses ERC-7201 namespaces `mantle.aggregator.m5.router`, `.fees`, and
`.governance`. Only a configured Timelock with delay >=48h may register policies,
switch Engine, admit managers, restore disabled objects, change roles or upgrade
Router. Guardian may pause either entry, disable fee policies or revoke managers;
operator may only unpause. Registry emergency controls belong to M4.

`script/m5/DeployM5.s.sol` deploys a standard OZ TimelockController, implementation,
initialized proxy and immutable Engine. It does **not** deploy Registry/Quoter/
Executor and leaves both entrypoints paused. Required environment addresses:

```
GOVERNANCE_MULTISIG OPERATOR_MULTISIG GUARDIAN ADAPTER_REGISTRY WRAPPED_NATIVE FEE_RECIPIENT
```

Use Foundry's normal keystore/hardware-wallet/account options; the script does not
read private keys. Without `--broadcast`, `forge script script/m5/DeployM5.s.sol:DeployM5
--rpc-url <rpc>` is simulation only. Review the JSON written to
`deployments/m5-<chainId>-<router>.json`. It contains Timelock scheduleBatch and
executeBatch calldata to set Engine and register/select two zero-fee policies.
The governance multisig schedules it, waits 48h and executes it; operator unpauses
after integration checks. Real strategy pricing is a separate governance action.
Governance proposer/executor rights are assigned only to the supplied multisig;
there is no temporary EOA admin or public execution role.

Current deployment defaults (constructor immutables): 32 instructions, 8 JIT
candidates per instruction (baseline additional), merge fan-in 4, 65536 route
bytes, 2,000,000 maximum per-Quoter gas and 50,000 caller quote reserve. Sandbox
adds a 40,000-gas child-frame allowance. These are development limits, **not
Mantle fork-benchmarked production settings**; all are exposed on Engine and must
match the compiler. They can be set through the script's `M5_*` environment
variables. Replacing limits requires a new Engine and a governed pointer switch.

## Validation

### Delivery status and incremental acceptance

M5 is a development draft, not a production-approved release. Passing the local
suite is evidence for its tested cases, not an audit or a substitute for M3/M4/M6
integration. The first hardening increment focuses on the single-hop funding and
settlement boundary from M5 sections 1.1, 3.2, 6.1 and 10. It does not freeze the
proposed integration ABI or approve the execution limits.

| Design obligation | Evidence in `test/m5/FundingAndSettlement.t.sol` |
| --- | --- |
| Debit the actual caller and credit Engine by exactly the requested amount | Asymmetric-transfer fuzz tests reject a payer surcharge, short credit and extra credit on both entrypoints; successful orders debit only the manager |
| Preserve old balances and grant no lasting Engine spending rights | Successful single-hop fuzz tests reconcile payer, venue, recipient and treasury deltas, Router/Engine dust, finite payer allowance and cleared venue allowance |
| Reject invalid programs atomically after funding | A truncated program restores transferred input and finite allowance; a subsequent valid swap succeeds |
| Check net output and charge once in the output asset | Non-unit venue rates, different token decimals, net-minimum rejection, zero-fee transfer skipping and a fee numerator larger than uint256 |
| Roll back even after the fee was transferred | Faults scoped to the final recipient transfer restore balances, token supply, allowances and venue state; faults on the treasury edge are also rejected |
| Keep native handling at Router's boundary | Exact `msg.value`, wrapped/native dust preservation, failed native payout rolling back the wrapped fee and unwrap, and rejected reentry into both Router entrypoints during payout |
| Emit the same result that was actually settled | Successful single-hop fuzz tests compare every receipt field and the single Router settlement event with independently calculated cash movements |

`SettlementMocks.sol` injects faults only on a selected sender/recipient edge.
This allows the tests to reach the final payout instead of failing earlier during
funding or Engine handback. Rollback snapshots include both token supplies, the
affected actors' balances, finite allowances and venue mutations. The native
failure case also checks wrapped supply and its native backing balance.

A local mutation check independently removed the payer-debit check, removed the
recipient-credit check, and compared the minimum against gross instead of net.
The corresponding acceptance tests failed for each mutation; the Router source
was restored before the final regression run. This increment adds tests and acceptance evidence
without changing contract behavior, storage or interfaces.

These checks assume truthful ERC20 balance reporting and a trusted wrapped-native
contract. They demonstrate rejection of the modeled non-exact transfers, not
support for arbitrary fee-on-transfer, rebasing or malicious tokens. The venue,
Executor, Registry and OrderManager are test doubles; signatures, real protocol
pricing, production admission and OrderManager progress remain outside this
increment.

Remaining acceptance stages are whole-program/slot accounting; JIT and bounded
quote execution; callback/payment capabilities; governance and upgrade storage;
then actual M3/M4/M6 integration and Mantle fork measurements. The repository's
current release/storage/size gate tables still target the V2 placeholder and do
not constitute release approval for M5. Each stage needs its own design mapping,
adversarial evidence and unresolved integration decisions before sign-off.

### Commands and existing coverage

```
git submodule update --init --recursive
forge fmt --check src/m5 test/m5 script/m5
forge test --match-path 'test/m5/*.t.sol' --threads 1 -vv
forge test --threads 1 -vv
forge build --sizes
```

The suite covers exact funding and output, old balance preservation, split dust,
zero branches, merge/split/multihop graphs, malformed programs, append-only
capability checks, JIT failure/ties/thresholds, hostile quote returndata, sandbox
rollback, push/pull/callback budgets, independent Router settlement, native payment
and rejection, separate roles/pauses, fee binding/rounding and actual timelock UUPS
upgrade. Stateful invariants exercise repeated successful and reverting trades.

Tests currently use local protocol doubles. Live M4 integration, M6 integration,
Mantle fork gas measurements and deployment verification have not been performed.
No existing QA contract is upgraded by this change.
