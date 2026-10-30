# Remaining guard reachability and coverage attribution

This document records reasoning for difficult coverage items. It does not remove
items from the production denominator or mark them covered. Claims below concern
the current code and ordinary public execution after decoding and validation, not
arbitrary memory injection, a rewritten Engine or a formal proof of all behavior.

## Reachable checks added in the second batch

The guard suites exercise the real Router/Engine and their public entrypoints.
Fixtures supply a faulty token or an intentionally admitted faulty executor where
necessary. Test-only registry entries isolate a particular Engine check; they are
not claims that production registry governance can register reserved ID zero.

| Area | Trigger | Required result |
|---|---|---|
| Engine resource entry | Zero input or route longer than the configured byte limit | ResourceLimit before decoding/funding; normal follow-up succeeds |
| Engine funding | Actual balance one unit below requested input | InexactInput before dispatch; funding the missing unit allows execution |
| Engine historical input | Fund requested input plus existing dust | Only requested input spent; actual output returned; dust preserved |
| Reserved adapter ID | ID zero with an otherwise valid test registry entry | InvalidAdapter(0), preventing other invalid-entry checks from masking a missing ID guard |
| JIT quoter identity | Missing quoter code or changed expected code hash | InvalidAdapter before quoting; fixed routes still execute without consulting a quoter |
| Output balance | Faulty admitted executor burns existing output while paying exact input | BalanceMismatch(output), input and output changes rolled back; restored executor succeeds |
| Intermediate ledger | Faulty admitted executor credits another token that appears later in the route | BalanceMismatch on that token, with atomic rollback; the case checks the error and state, not an independent trace of every reverted call |
| Route boundaries | Route source/terminal token differs from request | Exact InvalidSlot index, no retained funding/pool changes; valid route succeeds |
| Consumption modes | ALL after BPS, or REMAINDER before a prior split | Exact InvalidConsumption index; no partial execution |
| Zero BPS encoding | Zero-BPS instruction followed by a remainder | Decoder MalformedRoute at the BPS field, before ProgramValidator consumption checks |
| Router deployment | Wrapper/registry without bytecode; Engine not yet bound | InvalidRequest or InvalidEngine; unbound executionVersion is zero |
| Boundary assets | Nonzero no-code input/output address | InvalidRequest before funding |
| Native wrapping | Wrapper mints less than the received native input | InexactTransfer(wrapper), including rollback of deposited value |
| Native unwrapping | Wrapper pays less than the owed net output | InexactTransfer(wrapper), including rollback of prior pool swap and wrapped fee |
| Payer debit | Token credits Engine exactly but increases payer balance | InexactTransfer(input); supply, allowance and balances revert |
| Final native balance | Recipient creates/destroys a helper to force one wei back into Router during payout | ResidualBalance; fee, swap and receiver payment all roll back |
| Unsolicited native transfer | External account or wrapper calls receive outside active unwrap | InvalidNativeValue and no Router balance change |
| Timelock authority | Actual scheduled pause/disable/enable/resume and registry disable/enable | Operation completion, preserved identity and successful restored swap |
| Weakened governance delay | Actual timelock operation reduces delay below the floor the Router and Registry captured at initialization (48 hours on mainnet, 60 seconds on Sepolia) | Governance actions reject with InvalidGovernance, failed operations remain ready, guardian stops remain available; restoring delay permits retry |

## Defensive guards downstream of validated state

These are candidate non-triggerable failure paths under the stated preconditions.
They remain reported as unhit. Test fixtures must not bypass the validator or edit
private memory merely to color these lines green.

| Location | Argument / assumptions |
|---|---|
| ProgramValidator.sol:78, zero terminals | Decoder requires at least one instruction. Each instruction produces a fresh output slot. The last instruction's output cannot have a later consumer, and cannot equal its earlier input because freshness rejects an existing producer. If all earlier checks pass, the last output is a terminal. A zero-terminal outcome therefore contradicts the validated graph. |
| ProgramValidator.sol:96, zero accumulated BPS with prior consumers | Decoder rejects BPS=0. The only non-closing consumption mode is BPS, so prior consumption on an open slot has a positive BPS sum. A remainder without any prior consumer is reachable and tested; the second OR condition is guarded by decoder/graph invariants. |
| RouterEngine.sol:120, invalid terminal runtime slot | Every terminal has an earlier unique producer. `_credit` runs even when its amount/output is zero and sets ready. A terminal has no consumers, so it cannot already be closed. |
| RouterEngine.sol:125, nonterminal left open | Validator requires each consumed source to be structurally closed. Runtime ALL/REMAINDER closes the source; merge closes each member. Every successful instruction is executed in that validated order. |
| RouterEngine.sol:164, unavailable/consumed merge member | Validator requires each member to have a prior producer, no prior consumer and no closure. Runtime production marks it ready; no operation can have consumed it yet. This also applies to the original input slot. |
| RouterEngine.sol:175, unavailable source | Source is the initial input, a previously produced slot, or the merge slot just created in `_resolve`; validator rejects future/closed sources. |
| RouterEngine.sol:180, ALL after prior consumption | Validator rejects ALL whenever the source has prior consumers. Runtime consumed amount is initially zero and only changes upon consumption. |
| RouterEngine.sol:187, allocation exceeds available | ALL/REMAINDER use the remaining amount. For BPS, cumulative validated BPS <= 10000, and the sum of individually floored fractions cannot exceed the base. Math.mulDiv preserves the specified floor without an intermediate overflow. |
| RouterEngine.sol:192, duplicate runtime credit | Graph freshness permits one producer per slot and excludes input slot zero as a fresh output. Runtime credits each output once in instruction order. |
| RouterEngine.sol:130, active context at return | Each nonzero dispatch calls `StepContext.close`, which clears the context before returning. Zero-amount instructions do not open context. Subsequent balance queries are static calls. This reasoning assumes the current Engine/library control flow and its trusted executor boundary. |
| AggregatorRouter.sol:158, Engine disappears before funding | `swap` has already required a bound Engine. The intervening Engine identity/version reads are static, the policy read is local, and the entry is reentrancy guarded. No state-changing operation can clear the Router binding before `_executeAndSettle` reads it again. |
| AggregatorRouter.sol:130, zero version hash | With a bound Engine the getter returns a keccak256 digest. Obtaining the all-zero digest is not a practical test-input construction; it is not mathematically impossible. Retain this cryptographic defense as unhit, not as a proved unreachable branch. |

These arguments are review notes, not permission to delete checks. Future decoder,
validator, slot-accounting, token interaction or upgrade changes can invalidate
them. Review them again whenever those assumptions change.

## Source-map attribution requiring further investigation

- RouterEngine's terminal loop has a false branch for the initial input slot on
  every successful single-hop route. A zero hit for that branch despite successful
  single-hop accounting is a source-attribution discrepancy, not evidence that only
  terminal slots were iterated.
- ERC20 funding exercises the false branch of Router's `nativeIn` conditional.
  Keep any zero coverage for that arm visible and correlate it with the passing
  ERC20 tests rather than inventing an untested execution mode.
- BoundedCall uses inline assembly for calls and return-data validation. The initial
  reports did not credit 12 assembly branch paths. Existing quote/gas tests exercise
  several of these behaviors, but that is not a claim that all 12 paths are covered.
  Each path needs separate correlation, including whether successful sandbox return
  is possible for the trusted Engine target that always returns quotes by reverting.
- Minimum-IR also leaves some assembly storage/transient access, inlined guard and
  callback wrapper lines uncredited. Preserve raw reports and tool warnings. Use
  separate behavior evidence or an independently reviewed instrumentation method;
  do not change production code just to suit coverage attribution.

## Initial production-mutation checks

Two experiments deliberately remove one production check in a temporary copy:
Router's payer-debit check and Engine's reserved-ID check. Each is preceded by a
passing unmodified control. The matching new test must fail specifically because
an expected revert did not occur; compiler failure, unrelated test failure and a
surviving mutant do not count as detection. The sampled experiments are separate
from the 43 earlier evidence-fault injections, and do not establish an exhaustive
production mutation score.

## Third-increment update: BoundedCall attribution

The 12 unhit BoundedCall assembly paths now have direct behavior cases and an
independent complete legacy-codegen measurement using identical source hashes.
See [the path matrix](BOUNDED_CALL_MATRIX.md). They remain unhit in the canonical
minimum-IR full-project report; no branch is excluded or relabeled there. The
six other successful-execution attribution discrepancies and the structural/
cryptographic defense arguments above retain their previous status.

## Fourth-increment update: V3 and Registry attribution

The unchanged V3Adapter source measures 74/74 lines, 95/95 statements, 22/22 branches
and 16/16 functions in the independent legacy-codegen probe using its 18 existing
direct tests. AdapterRegistry measures 61/61, 70/70, 15/15 and 14/14 using 28 registry
and upgrade tests. The initial Registry-only subset was correctly incomplete because
it did not execute upgrade authorization; the final probe includes those existing
upgrade tests. These are separate component results. The canonical Registry
emergency-branch marker remains unhit in minimum-IR coverage and is not relabeled.
