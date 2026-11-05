# Production-contract acceptance worklist

This is the staged worklist for completing contract acceptance. A stage is complete
only when its evidence is recorded; a planned case is never counted as passed.
Source coverage and acceptance coverage are separate measures.

| Stage | Deliverable | Completion rule | Status |
|---|---|---|---|
| 1. Coverage baseline | Reproducible source inventory, per-file line/statement/function/branch counts, uncovered locations, compiler caveats and test inventory | Every `src/**/*.sol` file accounted for; failed/incomplete runs cannot produce a passing report | Complete: 24 sources inventoried; 14 executable and 10 declaration-only sources (Mantle PropAMM adapter and interface added, empty `MantleAggregator.sol` placeholder removed) |
| 2. Contract gaps | Targeted boundary, authorization, callback, funding, fee and route tests; fuzz and state invariants | Behavior asserted under normal compilation and source coverage; remaining gaps explained without source exclusions | In progress: 50 tests added across four batches, then 18 more on 2026-10-30 (12 promoted review-evidence tests, 4 payer-as-recipient tests, 2 random route-graph property tests); BoundedCall, V3Adapter and AdapterRegistry have independent complete legacy attribution while canonical minimum-IR gaps remain |
| 3. E2E requirements | Implement and map the outstanding cases in `test/e2e/TEST_CASES.md` | Each applicable requirement has an executed case and retained evidence; unavailable components remain explicitly unaccepted | In progress: the current catalog of 103 scenarios passes (two delay-migration cases removed with `d0747a0`, `gas-adjacent-baseline` retired with `68943dc`); official SafeL2 1.5.0 post-bootstrap governance is covered at 60-second and 48-hour delays; linear multi-hop JIT has a sequential real-pool reference; selected-executor failure/no-fallback behavior is covered with an explicit test-only fixture; external integrations and other scenarios remain pending |
| 4. Assertion quality | Isolated production-contract mutation experiments | Intended semantic mutations are rejected by tests; survivors, timeouts and compilation failures are classified separately | Started: 17 sampled production mutants detected across three increments (12 added on 2026-10-30 for the uncapped baseline, Router settlement guards and route-graph accounting), with passing controls; broader mutation inventory pending |
| 5. Unified release gate | Local checks, pinned forks, E2E, coverage and requirement evidence | All required components pass against the same reviewed source identity; no missing, skipped or stale evidence | Pending |

## Fixed measurement scope

All repository-owned Solidity production sources under `src/` are included. No
production source is excluded to improve a percentage. Third-party dependencies,
script implementations, mocks and test contracts are outside the production-source
denominator; their functional acceptance remains separate. Interfaces, type-only
files and empty placeholders must be explicitly inventoried as having no executable
items, not described as 100% tested.

The target is 100% for each of lines, statements, functions and branches. A
non-executable or unmapped item must remain visible with its reason; it must not be
silently removed or relabeled as covered. EVM assembly/source-map limitations need
manual review and behavior tests even when a coverage tool reports 100%.

Foundry source coverage uses a different compilation configuration from the normal
optimized release build. A coverage pass cannot replace normal-profile tests,
production artifact/gas checks or real-pool E2E execution. Test omissions and
compiler limitations must be published alongside the measured denominator.

## Coverage commands and evidence

```bash
task Coverage       # Measure and report gaps; a measured baseline may be below 100%.
task CheckCoverage  # The same measurement, but fail unless all four metrics are 100%.
python3 -O test/tools/coverage.py
```

Both commands copy sources/tests into a temporary workspace and submit no RPC
transactions. The scope is fixed in `coverage-scope.json`. Deployment-script tests
cannot currently compile with Foundry minimum-IR coverage; normal-profile gas
ceiling tests cannot be meaningfully checked against instrumented execution cost.
These exact test-file omissions are listed in every report, alongside RPC fork
tests that are run separately. No `src/` file is removed.

Reports live in `deployments/coverage/<run-id>/`: `forge.log`, `lcov.info`,
`report.json` and `report.md`. `latest.json` records running, failed, interrupted,
measured or below-target status, never a stale pass. A `measured` result is a
successful measurement, not full release acceptance. `CheckCoverage` returns a
nonzero exit code for below-target coverage. It is intentionally a separate gate
while coverage gaps are being addressed; ordinary `Check` runs the reporter's
regressions without pretending the 100% target is already met.

The report cross-checks LCOV line/function/branch counts against the Foundry summary,
retains statement counts from the summary, lists uncovered locations, hashes the
source/test/tool inventory, and rejects a missing production source. Declaration-only
files have reviewed hashes so new behavior cannot silently inherit an exemption.
The fuzz seed is pinned to 1; repository fuzz/invariant run counts remain unchanged.
Assembly and minimum-IR source-map limitations are explicitly retained in the report.

## First measured increment (2026-10-16)

| Metric | Before | After first batch |
|---|---:|---:|
| Lines | 782/835 (93.65%) | 784/835 (93.89%) |
| Statements | 1169/1270 (92.05%) | 1184/1270 (93.23%) |
| Branch paths | 184/248 (74.19%) | 199/248 (80.24%) |
| Functions | 132/132 (100%) | 132/132 (100%) |

The 303 selected local coverage tests passed, including the new 12 tests. All
production-source hashes and coverage denominators are unchanged between the
before/after measurements. The baseline was reanalyzed from a successful 291-test
raw run after the reporter exposed a Foundry inconsistency: Router and Engine each
have one more positive LCOV `DA` record than their declared `LH` summary. The report
retains the lower declared counts and publishes both values; it does not label the
original failed reporting attempt successful. The final run uses the corrected
reporter directly. These two mapping discrepancies remain unresolved.

The first batch checks LB factory/payload rejection, Classic zero-rounded output
and donated-reserve overflow, and the real StepContext library's quote/swap/callback
lifecycle, venue identity, payment budget, exact approvals and failed cleanup
recovery. Moe Classic and Moe LB now have 100% across all four measured metrics;
StepContext has 100% branch coverage, with two assembly lines still unhit in the
tool's source map. These are tool-reported source results, not a security proof.

Next, prioritize Router/Engine entry and accounting guards, governance/fee emergency
paths and validator failure paths. Keep the 12 unhit BoundedCall assembly branch
paths and remaining defensive-runtime branches in the gap inventory until their
reachability and source mapping have been reviewed. Never remove such branches from
the denominator merely to reach the target. E2E completion and production-contract
mutation testing remain separate pending stages.

## Second measured increment (2026-10-16)

| Metric | After first batch | After second batch |
|---|---:|---:|
| Lines | 784/835 (93.89%) | 787/835 (94.25%) |
| Statements | 1184/1270 (93.23%) | 1203/1270 (94.72%) |
| Branch paths | 199/248 (80.24%) | 219/248 (88.31%) |
| Functions | 132/132 (100%) | 132/132 (100%) |

The second batch adds 22 tests for Router/Engine entry and accounting guards,
validator input/output/consumption boundaries, malformed native wrappers, forced
native donations during payout, and actual delayed-governance lifecycle operations.
The selected coverage suite passes 325 tests with zero failures/skips. Production
source hashes and all metric denominators remain unchanged. Engine's LCOV declared
line total still differs by one from its positive DA records; Router's previous
DA/LH discrepancy no longer appears in this run.

The remaining 29 raw branch paths are retained: 10 have structural reachability
arguments under current validation/control-flow invariants; one is a zero-hash
cryptographic defense; six have successful execution evidence but missing source
attribution; and 12 BoundedCall assembly paths require further correlation. See
[reachability and attribution notes](REACHABILITY.md). These categories are review
findings, not formal proofs or exclusions, and none makes the 100% gate pass.

Two isolated experiments remove the actual Router payer-debit guard and Engine
reserved-ID guard. Both unchanged controls pass; both mutants fail the matching
new test because an expected revert no longer occurs. This is initial production
mutation evidence, not a full mutation score. The earlier evidence-replay faults
and these production-code mutations are different forms of assessment.

## Third measured increment (2026-10-16)

Fourteen BoundedCall tests now cover exact return lengths, tagged sandbox reverts,
selector validation, static/mutable calls, child OOG, pre-call gas checks, memory
preservation, delegatecall rollback and a gas-limited 256 KiB returndata bomb.
The full minimum-IR coverage suite passes 339 tests. Its four source metrics remain
787/835 lines, 1203/1270 statements, 219/248 branches and 132/132 functions: the
assembly hits are still missing in that instrumentation mode.

An independent legacy-codegen probe of the **same library and test sources** passes
all 14 tests and reports BoundedCall at 27/27 lines, 33/33 statements, 13/13 branches
and 5/5 functions. This establishes separate attribution evidence; it is not merged
into the canonical full-project percentages. See the [BoundedCall behavior matrix](BOUNDED_CALL_MATRIX.md).

Six new RPC E2E cases bring the live suite to 38 passing scenarios. They exercise
shared Agni-pool split orders, merge-then-split with two USDT terminals and a governed
25 bps fee, an identical-source quote tie, and nonzero thresholds that block/allow
a better Classic quote. JIT cases require the named market condition to be witnessed
by independent quotes before submission. Exact integer threshold equality and
cross-pool ties are still pending RPC cases.

The complete run records 214 transactions and 58 swaps (43 successes and 15 expected
reverts). Replay accepts all 58 original controls and rejects all 49 defined evidence
faults for their expected reasons. Separately, three isolated BoundedCall production
mutations (oversized response acceptance, wrong sandbox selector acceptance and
unbounded returndata copying) are detected by the intended assertions or MemoryOOG
failure. These sampled mutation results do not constitute a complete mutation score.

## Fourth measured increment (2026-10-16)

Two explicit governance-path tests bring the canonical suite to 341 passing tests.
The canonical source metrics remain 787/835 lines, 1203/1270 statements, 219/248
branches and 132/132 functions. Independent legacy-codegen runs using unchanged
production sources and their existing direct tests measure V3Adapter at 74/74 lines,
95/95 statements, 22/22 branches and 16/16 functions, and AdapterRegistry at 61/61,
70/70, 15/15 and 14/14 respectively. Registry measurement includes its upgrade tests.
These separate component measurements are not merged into the canonical report.

Seven new RPC E2E cases bring the complete suite to 45 passes: 1 bps and 9999 bps
fees, nonzero-rate fee rounding to zero, exact net minimum and one-unit excess under
25 bps, and deadline equality/one-second lateness. The runner verifies actual fee
policy terms and actual mined-block timestamps, not only receipt status. Negative
boundary cases verify exact revert data and successful same-case recovery.

The full run contains 264 transaction records and 67 swaps (50 successes and 17
expected reverts). All 67 saved swap controls replay successfully and all 54 defined
evidence faults are rejected by their intended checks. Solidity sources and coverage
denominators remain unchanged.

The direct official archive connection was unreliable during this increment. The
successful run used a temporary loopback read-only relay to the same official RPC,
with bounded transport retries and a cache of successful account-state reads pinned
to the verified fork block. It rejected transaction methods, and all test transactions
used the separate owned Anvil node. Failed direct/relay attempts remain failures;
no test result was reconstructed from them. The relay was stopped after completion.
This transport workaround is retained with the dated evidence, not made the default
E2E runner behavior. The full local gate passed on the Solidity changes; the final
Python boundary changes were additionally verified by 25 framework regressions,
the local-entrypoint regression and the complete live suite.

## Multi-hop JIT and failed-dispatch increment (2026-10-16)

The previous complete RPC suite passed 50 cases. The current resource/gas batch extends it to 64 cases, including three new cases that compare two/three-hop JIT
against independent sequential fixed-route execution, including reused pools and
nonzero thresholds. Every later quote uses the prior real output and current prefix
pool state. The reference branch is then reverted, checking the base block hash,
payer nonce and observed state, before executing the full route atomically.

Two new cases deliberately fail the selected optional Classic test executor after
its real pool swap, at the first or a later instruction. A separately governed,
clearly labeled adapter uses the production Classic quoter and pool. Traces confirm
the exact quote inputs/results, prefix dispatches, successful selected pool swap,
injected error and absence of fallback swap dispatch. Exact ExecutorFailed arguments,
observed rollback and same-case disarmed recovery are required. Legitimate V3 callback
delegates are separated from swap dispatches by selector.

The successful run records 292 main transaction entries and 74 main swaps (55 success,
19 expected revert), plus 33 separately archived reference transactions containing
13 fixed reference swaps. All 74 main and 13 reference swaps pass assertion replay;
all 62 defined evidence faults are detected for the intended reason. The full local
gate and 28 Python framework regressions pass. Canonical source coverage was not
rerun for this increment; no new full-project percentage is claimed.

This oracle is limited to linear ALL-input, zero-fee ERC20 fixtures with pricing that
is unaffected by the reference's separate approval/block timestamps. It uses production
quoters, not a second AMM pricing implementation or the external Solver/Compiler/API.
The seventh adapter is a controlled test-only failure component, not a production
integration or a spontaneously reproduced venue defect.

## Child-quoter OOG and adjacent parent-budget batch (2026-10-19)

Six new E2E scenarios pass, bringing the full suite to 70/70. Test-only adapters 8/9
exercise STATIC and SANDBOX_CALL child exhaustion with the registered 100,000 gas
budget. Failed baselines return exact QuoteFailed errors without execution. Optional
failures retain the healthy Classic baseline and settle through a real pool. All
four fixtures recover after disarming. Trace checks require OOG, empty output,
forwarded gas equal to gas consumed equal to the registered budget, exact quote
inputs, expected call mode and dispatch behavior.

Two production-quoter scenarios bracket parent admission with 27 read-only probes
each, then mine consecutive transactions with identical calldata. Baseline fails at
21,535,706 gas and succeeds at 21,535,707; Classic plus optional Agni fails at
21,577,420 and succeeds at 21,577,421. These values describe the pinned fixture and
local Prague EVM, not a portable recommended transaction gas or a proof of a minimum
settlement reserve for every route.

Evidence: `deployments/e2e/20261019T022547Z-34d7a298/report.json` and
`docs/e2e-quote-gas-batch-2026-10-19/effectiveness.json`. The full run retains 394 main
transactions, 109 swaps (77 successes, 32 expected reverts), and 13 separately
replayed reference swaps. All 109 main controls, 13 reference controls and 83 evidence
faults pass. Python framework regressions pass 35 tests. Production sources are
unchanged; canonical coverage was not rerun and no coverage increase is claimed.

The earlier resource-batch local-check log ended at an interrupted production
compile; that batch's E2E success must not be read as a full local-gate pass. The
current batch completed `task Check` with exit 0; its full output is retained in
`docs/e2e-quote-gas-batch-2026-10-19/local-check.log`.

## Malformed-route and authorization batch (2026-10-19)

The full RPC suite passes 88/88 scenarios. Fourteen new corruptions verify complete
error payloads for empty/version-only routes, unsupported version, token/slot index
bounds, zero/over-limit BPS, duplicate tokens/output slots, consumed slots, duplicate
merge members, incomplete split consumption, nested payload junk and truncation.
Every rejected swap reuses the original request and approval for same-case recovery.

Four new authorization cases include 19 exact Unauthorized rejections: outsider
Router/Registry operations, emergency one-way permissions, and replacement of the
Router operator/guardian and registry guardian. Old operator wallet execution is
rejected despite both owner approvals. New role actions succeed. Failed calls retain
observed governance/business state except sender gas/nonce; each case ends in a real
swap. This does not replace real Safe signature acceptance or successful UUPS
implementation-replacement E2E tests.

Live evidence: `deployments/e2e/20261019T024453Z-12b698c2/report.json` (532 main
transactions, 141 swaps: 95 successes and 46 expected reverts). Replay evidence:
`docs/e2e-route-auth-batch-2026-10-19/effectiveness.json`; all 141 main, 13 reference
and 19 authorization controls pass, and 94/94 evidence faults are detected.
`task Check` passed. After that gate, the offline checker normalized Cast decimal
uint strings into integers and passed its final 39 Python regressions plus the full
evidence replay. Live runtime/config/fixture hashes are unchanged by that edit.
The earlier incompatible replay result is preserved separately as failed evidence.
Production contracts are unchanged; canonical source coverage was not rerun.

## Compatible UUPS and cross-role batch (2026-10-19)

Eight new scenarios pass, bringing the full suite to 96/96. Five UUPS lifecycles
exercise compatible test-only Router/Registry V2 targets, including successful
upgradeToAndCall, failed initialization rollback and successful retry after an
unpaused Router rejection. Every operation uses actual delayed Timelock governance.
The two initialization failures roll back implementation, extension/initialization
storage, observed funds and configuration; recovery schedules a distinct valid
operation. The pause failure retries the same matured operation and wallet approval.

Router upgrades increment the packed execution revision and invalidate the old
prepare; Registry-only upgrades preserve Router execution version and allow the
original request/approval to settle. Historical/current fee policy, known adapter
entries including disabled Oku, roles, Engine bindings and observed balances remain
intact. Post-upgrade Classic swaps charge the configured 25 bps fee.

Three additional role scenarios reject operator administrative escalation, guardian
cross-subsystem actions and governance-wallet direct actions that bypass Timelock.
Both wallet owners approve each wallet attempt; the correct permitted recovery
then succeeds. These are test wallets, not production Safe signatures.

Evidence: `deployments/e2e/20261019T030714Z-ebd4ee21/report.json` and
`docs/e2e-upgrade-batch-2026-10-19/assessment.md`. The full run retains 709 main
transactions and 152 swaps (103 success, 49 expected reverts). All 152 main,
13 reference, 29 authorization and eight upgrade controls replay successfully.
All 104 evidence faults are detected; Python regressions pass 43/43 and `task Check`
exits 0. Every recorded source/configuration/fixture fingerprint matches the current
files. Production source is unchanged and canonical coverage was not rerun.

The upgrade targets add an isolated test extension. Acceptance of an actual future
production implementation or storage migration remains a separate release task.


## Real Safe governance increment (2026-10-19)

The current RPC catalog has 106 cases. Fresh complete runs at both configured
60-second and 172800-second delays passed, with 164 swaps and 32 real Safe
transaction checks per run. Offline replay detected all 128 injected evidence
faults. Local acceptance passed with 54 framework tests.

Four Safe cases cover real 1/1 and 2/2 EOA typed signatures, domain/nonce replay,
role separation, fee/Registry/Engine operations and receipt-success/inner-failure
recovery. Official 1.5.0 bytecode and source are pinned under test/e2e/vendor.
The initial baseline bootstrap still uses test wallets; real Safe authority is
installed through a recorded subsequent handoff. Fresh Safe bootstrap, owner
rotation, modules/guards, ERC-1271, full historical state migration and external
service integration remain unaccepted. This increment changes no production
contract sources and does not update the Solidity coverage measurement.

## Review evidence, actor overlap, random graphs and mutants (2026-10-30)

Canonical coverage on `68943dc` (run `20261030T061500Z-a3b59048`): 835/883 lines (94.56%),
1266/1333 statements (94.97%), 233/262 branch paths (88.93%) and 142/142 functions. Every
remaining item is one of the categories above: an assembly or inlined-guard line that minimum-IR
does not credit, or a defensive check downstream of validation (see
[reachability notes](REACHABILITY.md), whose line references were updated for `68943dc`). The
uncapped-baseline change added no uncovered line.

Twelve tests that previously existed only as local review evidence now run in the suite:
token hooks that try to use guardian authority or reenter during funding and every settlement
transfer, a forced native donation during funding, the full 255-candidate index range and its
configured limit, a split fuzz up to `type(uint256).max / 16`, a quoter whose result depends on
gas in the baseline and optional slots, a zero governance floor that locks Router and Registry
governance while emergency roles stay usable, and a Mantle PropAMM Venue that inflates its quote
or pulls less than it was approved.

`test/router/ActorOverlap.t.sol` settles ERC20, same-asset round-trip, native-output and native
round-trip swaps back to the payer under a 25 bps fee; the payer's balance moves by exactly one
combined delta and only the treasury receives the fee. `test/engine/RandomRouteGraphs.t.sol`
generates single swaps, 2-3 way BPS/REMAINDER splits and two-member merges with fixed or JIT hops,
both quote modes and all payment modes; every valid graph must deliver exactly its input through
1:1 venues, and the same graph without its last instruction must revert with no balance change.

Twelve isolated production mutants, each run against unchanged passing controls, were all
detected: restoring the baseline cap, uncapping optional candidates, never or always reporting
exhaustion, dropping the unbounded-forward reserve, dropping sandbox exhaustion reporting,
keeping the outer sandbox cap for the baseline, removing the payer debit check, removing the
residual balance check, dropping a merge member, shortening a remainder by one unit and crediting
skipped zero-amount hops. These remain sampled mutants, not a mutation score.

