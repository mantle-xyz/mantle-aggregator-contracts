# Deployment-to-settlement end-to-end tests

`task CheckE2E` starts its own loopback-only Anvil fork of Mantle block 101698859,
verifies the chain and block hash, and runs all scenarios in `scenarios.json`.
It uses Python 3.9+ standard-library modules, Foundry 1.8.5, task, yq v4, jq and Git.
The pinned solc 0.8.28 must already be installed. A read-only archive RPC is needed:

```bash
task CheckE2E
MANTLE_RPC_URL=https://rpc.mantle.xyz task CheckE2E
task CheckE2E -- --list
task CheckE2E -- --scenario split-merge
```

The runner never accepts a transaction RPC endpoint. All transaction submissions
use the newly started Anvil child on an allocated `127.0.0.1` port, and reject a
missing/exited child or any different endpoint. The archive URL is only used to
verify/read historical state and configure the fork. JSON-RPC redirects are refused.
The test uses public Anvil development accounts; no production signer is accepted.

## Lifecycle

1. Reject a project `.env`, validate scenario selection, and check the committed
   gas evidence against current sources and release budgets.
2. Copy current source files and official deployment tooling into a temporary
   workspace, share the pinned dependency directory, and build with the production
   compiler profile. No production code is patched and no main-checkout manifests
   or deployment profiles are overwritten.
3. Start the local fork and deploy two test-only 2-of-2 role wallets.
4. Run `DeployGovernance`, `VerifyGovernance`, `DeployAdapterRegistry`,
   `DeployAdapters`, `DeployRouter`, `PrepareBootstrapBatch` and
   `VerifyRouterDeployment` through their existing Taskfile entrypoints.
5. Schedule the exact generated bootstrap batch through the governance wallet.
   Mine an early execution attempt and check the Timelock error and unchanged
   registry. Advance only the local clock, recheck the saved plan, execute it,
   verify mined deployment evidence, then activate through the operator wallet.
6. Wrap real WMNT and acquire USDC/USDT through real pool swaps. Seed Router/Engine
   token dust using actual transfers. No external pool code/storage/balances are
   patched. Native funding is synthetic on the local fork, including the competing
   account's funding in the price-movement scenario.
7. For each scenario, snapshot the deployed baseline, submit separate approvals,
   prepare via `eth_call`, send transactions over RPC, validate mined results,
   and restore the snapshot. Multi-user and recovery sequences keep their state
   across all transactions within that scenario.
8. Save reports on success or failure, terminate the owned node, and remove the
   temporary workspace. Recheck source fingerprints and gas evidence before a pass.

The Engine limits and per-adapter quote budgets are read from
`deploy-config/mantle-mainnet/default.yaml`. Canonical Factory/payload bindings and
snapshot identity are the public fixtures in `mantle.json`; placeholder production
identities are replaced only in the temporary test profile. Adapter revision hashes
are explicitly test revisions, not production IntegrationRevision attestations.

## Scenario catalog

See [the detailed test-case catalog](TEST_CASES.md) for each scenario's risk,
prerequisites, procedure, expected assertions and evidence locations. It also
separates live execution from harness unit coverage and lists additional
acceptance cases that are not yet implemented as RPC E2E scenarios.

| Scenario | What it exercises |
|---|---|
| native-input / erc20-input / native-output | Actual wallet funding and boundary asset handling |
| fluxion-fixed / oku-fixed / fusionx-fixed | Fixed execution coverage for the other V3 bindings; all six admitted sources execute real swaps in the full suite |
| lb-reverse / fluxion-reverse / oku-reverse / fusionx-reverse | Reverse direction coverage, including USDT input and a size within Oku's shallow WMNT-side depth |
| multihop / split-merge / roundtrip | Frozen input allocation, actual intermediate outputs and terminal accounting |
| jit-competition | Independent same-state quote comparison and winner selection |
| fee-native-output | Official governed fee batch, wrapped fee and native net payment |
| minimum-output / expired | Mined rejection, exact error selector and recovery |
| paused / adapter-disabled | Emergency action between preparation and execution; authorized recovery |
| fee-policy-changed / engine-changed | Stale prepared calls rejected after real delayed governance |
| price-moved | A competing real pool swap makes the prepared minimum unachievable |
| sequential-users | Three consecutive swaps by two different accounts |
| insufficient-allowance / insufficient-balance | Spend or revoke funding after preparation, validate the exact pinned USDC error, restore and execute again |
| native-value-mismatch / erc20-unexpected-value | Invalid RPC transaction value is mined and rejected without losing the transferred native value |
| fee-policy-disabled | Guardian disables the bound policy; delayed governance restores it |
| rejecting-native-recipient | Native payout rejection rolls back the prior real swap, wrapped fee payment and unwrap |
| malformed-route | Trailing bytes fail decoding after funding, with the exact original-route error offset |
| jit-baseline-unavailable | A tiny positive LB input fails at baseline quotation, even with a zero minimum |
| jit-optional-unavailable | Oku's partial-input quote is independently proven unavailable while Agni remains a valid baseline |
| shared-pool-split / shared-pool-split-reversed | Both split branches use the same real Agni pool in opposite amount orders before merging into LB |
| merge-then-split | Merge actual WMNT outputs, split that frozen base across two LB swaps, sum USDT terminals and charge a governed 25 bps fee once |
| jit-equal-quotes / jit-threshold-blocked / jit-threshold-met | Force an identical-source tie and witness better quotes below/above nonzero switching thresholds |
| fee-minimum-rate / fee-maximum-rate / fee-rounds-to-zero | Governed 1/9999 bps ERC20-output rates and a positive-gross trade whose nonzero-rate fee rounds to zero |
| minimum-exact-net / minimum-one-above-net | Exact net minimum and one-unit violation under 25 bps, with full revert arguments and recovery |
| deadline-equality / deadline-one-second-late | Submit into the exact target timestamp and verify the mined block, rejection and recovery |
| jit-two-hop-roundtrip / jit-three-hop-shared-pools / jit-two-hop-thresholds | Independent sequential fixed-route reference with actual intermediate outputs and evolving real pool state |
| jit-winner-execution-failure / jit-later-winner-execution-failure | Controlled selected-executor failure after a real pool swap, exact error, in-transaction quotes, no fallback, rollback and recovery |

The full fixture stack additionally registers a clearly marked test-only adapter
through delayed governance after the six production adapters are verified. Its
Classic pool/quoter are real; its executor is a controlled post-swap failure fixture.
It is not a seventh production integration. Tests never replace real pool code or storage.

Recipes contain token/slot tables and instruction fixtures. `tools/e2e/routes.py`
encodes the published packed format; the production Engine still decodes and
validates it. Adding a scenario normally changes JSON and its expectation, not a
new copy of the deployment harness. Unknown selections, empty/duplicate catalogs,
and unexpected mutations fail. `--scenario` reruns a named case from a fresh stack;
its report explicitly says `completeSuite: false`.

## Assertions and evidence

`deployments/e2e/<run-id>/report.json` records source hashes, release parameters,
deployment identities, scenario outcomes, transaction requests, mined receipts,
canonical receipt block checks, revert traces, and before/after balance/allowance
snapshots. `report.md` is the readable summary. `deployments/e2e/latest.json` points
to the current attempt and is marked running/failed rather than retaining a stale
success when preflight or a scenario fails. URLs and the public deployer key are
redacted from command logs. Source files and real production wallet configuration
are not uploaded by the runner.
SIGINT/SIGTERM stop the remaining scenarios, restore the active scenario snapshot
when possible, and clean up the owned node/workspace. The report and latest pointer
are marked `interrupted` with executed/passed counts and a nonzero process exit;
an interrupted run cannot satisfy the release acceptance criteria.

Successful swaps are checked against an independent slot ledger reconstructed from
hop events, actual user/treasury/Router/Engine/pool balances, allowances, immutable
request fields, fees and minimum output. Both test users are watched. Unused pools
must remain unchanged; JIT winner comparison is additionally checked for the
single-hop competition fixture. Events alone cannot establish a pass.

Expected failures must be mined with status zero and the expected revert selector.
New funding/error cases validate complete revert data (including error arguments),
so a different `Error(string)` cannot satisfy an insufficient-funds assertion.
Separate input approvals are reset to zero before regranting an exact amount; this
also handles recovery with tokens that forbid direct nonzero allowance changes.
Token balances, observed venue state (reserves/slot0) and allowances must roll back. Sender nonce must still
increase and its native balance must pay actual transaction gas; a mined revert
cannot be treated as a no-cost `eth_call` failure. Each rejection is followed by a
fresh successful request after restoring the appropriate operational condition.
Optional JIT failure fixtures require the declared candidates to actually fail
independent quotation; a silently healthy candidate cannot count as failure coverage.
Quote comparisons and exact expected/actual reverts are included in `report.json`.

Snapshots remove scenario blocks from the final node history, so receipts and block
identities are saved before restore. Reports are historical evidence for each local
scenario, not claims that those hashes remain queryable after restore or node exit.

## Automation and boundaries

### Checking assertion effectiveness

After a successful full run, replay its saved evidence through the same
`Runner.send` and `Runner.swap` assertions, then deliberately corrupt individual
receipt, event, balance, allowance, quote and rollback fields:

```bash
python3 tools/e2e/effectiveness.py \
  --report deployments/e2e/<run-id>/report.json \
  --output deployments/e2e/<run-id>/effectiveness.json
```

This tool performs no RPC and sends no transactions; Cast is used only for offline
ABI/Keccak operations. It requires the report's runner, ledger and scenario hashes
to match current files. Every unmodified swap must replay successfully before the
faults are evaluated. A surviving fault, a rejection for an unrelated reason, or a
replay error makes the assessment fail. A failed assessment overwrites stale success
output, and the source evidence cannot be selected as its output destination.

The result measures sensitivity to the listed evidence faults. It is not Solidity
line/branch coverage, production-bytecode mutation testing, a proof of canonical
chain data, or evidence that all possible contract bugs will be detected. The replay
substitutes recorded observations for RPC results; it does not rerun pools or prove
the deployment/signer lifecycle. The live E2E suite covers those separate layers.

`task Check` includes the offline Python runner regressions and role-wallet Solidity
tests. `CheckFork` retains the existing focused protocol/contract tests.
The manual `E2E deployment and swaps` GitHub workflow runs the RPC framework and
uploads evidence even on failure. Ordinary PR acceptance remains RPC-independent.
A release E2E pass requires exit code 0, `status: success`, `completeSuite: true`,
and all expected scenarios present; a single-case debug pass is not a full pass.

This first layer covers deployment to mined settlement. The role wallets are test
contracts, not Safe implementations; production Safe owner/signature review is not
covered. Scenarios use explicit route fixtures and simulation to prepare their
minimums, not the off-chain Solver/Compiler/API. Hardware signing, reorg/finality,
latest-state compatibility, strategy orders and live production deployment remain
separate work. Gas measurements are local Prague EVM execution, not Mantle fee quotes.

## Sequential JIT reference and injected execution failure

Linear ALL-input ERC20 routes with zero fees can opt into `sequentialJit`. The
reference takes a separate snapshot branch, quotes the candidates at each current
state, independently selects the winner, and mines a fixed swap. Its actual output
becomes the next input. It then restores the base block hash, payer nonce and observed
state before the main transaction. Every main hop index, candidate, adapter, input
and output is compared exactly with that reference. Separate transactions can advance
time and alter account gas/approval history, so this oracle is scoped to the explicit
fixtures and is not a claim about arbitrary time-dependent protocol behavior.

`referenceBranches` retains the discarded branch's transactions and accounting
snapshots separately from the main `transactions` and `swaps` arrays. The offline
checker replays those fixed swaps too and binds each reference row to its receipt.
Only main swaps count toward `controlsPassed`; `referenceControlsPassed` is separate.

The test-only Classic executor uses an immutable external control. When armed it
performs the real pool swap and then reverts. Failure cases require independent
selection of that optional candidate, and the failed transaction's trace must confirm
candidate quote inputs/results, successful prefix swap calls, successful selected
pool call, exact injected error and absence of fallback swap dispatch. Callback
DELEGATECALLs are filtered by selector, not mistaken for another swap. The complete
observed accounting state must revert and disarmed recovery must succeed.

## Resource and parent-gas boundaries

Resource fixtures compare counts decoded independently from the submitted bytes with
live Engine limits: 32 instructions, eight optional candidates, four merge members,
and 65,536 route bytes. Exact maximum routes settle through real pools; maximum plus
one is mined with exact ResourceLimit(), full observed rollback and successful recovery.
Zero instruction and zero/one merge-member counts require exact MalformedRoute offsets.
All nine quote calls in the maximum JIT fixture are confirmed in the actual trace.

The maximum-byte fixture uses a zero-sized 1 bps branch to carry opaque padding and a
nonzero remainder for real settlement. Its first branch must not emit a hop. This is
not an adapter large-data capability or combined worst-case gas qualification.

A one-million-gas transaction proves InsufficientQuoteGas at optional candidate
admission: it requires a completed Classic baseline quote, no Agni quote, and no swap
dispatch. Recovery uses the normal transaction budget. A second one-million-gas
transaction settles an Agni-only JIT route although Agni's registered quote budget is
20,000,000: the baseline quote is not capped, and its trace must show a successful
quote forwarded less than that budget.
Mined transaction gas is bound to the requested gas limit. Child-quoter OOG and adjacent parent admission are covered below; a universal
settlement reserve threshold remains separate work. Evidence replay checks the packed boundary,
quote trace and gas witness and injects corresponding missing/incorrect observations.

## Child OOG and adjacent parent-gas acceptance

Test-only adapters 8 and 9 share the production Classic executor and independently
deployed controllable quoters. When disarmed they forward to the real Classic quoter.
When armed they consume all forwarded gas: exactly the registered 100,000 as an optional
candidate, and the uncapped remainder of the transaction as a baseline, which then
reverts with exact InsufficientQuoteGas. They are admitted via the actual delayed
governance path in STATIC and SANDBOX_CALL modes. Trace assertions distinguish child
OOG from an ordinary revert or an underfunded parent, and verify optional skip,
baseline rejection and disarmed recovery.

One additional case searches the parent-budget boundary for a Classic baseline with
optional Agni. Probes accept only a complete successful receipt result or
exact InsufficientQuoteGas. Two consecutive mined transactions then prove failure
and success with identical calldata and gas limits differing by exactly one.
Every probe is retained; their state is checked unchanged. These are local EVM
admission boundaries, not a universal settlement reserve or Mantle fee estimate.

## Malformed routes and authorization boundaries

Fourteen corruptions cover empty/version-only input, unsupported version, token/slot
index bounds, BPS bounds, duplicate tokens/output slots, consumed inputs, duplicate
merge members, incomplete split consumption and nested payload length boundaries.
Every error includes exact arguments. Each same-case recovery reuses the original
prepared request and approval after the failed mined transaction.

Four authorization scenarios contain 19 rejected transactions, archived separately
in `authorizationChecks`. They cover outsider Router/Registry calls, emergency
one-way permissions and replacement of Router operator/guardian and registry guardian.
A failed call must preserve the enumerated governance and business observations,
consume only sender gas/nonce, emit no retained logs and return exact Unauthorized().
Successful role-specific transitions are checked live, and each case ends with real
swap settlement. The replay reports `authorizationControlsPassed` separately and
injects wrong-caller/error, changed-governance, fund-leak, nonce and log faults.

The authorization cases above use test wallets; dedicated Safe and UUPS cases
are described below. Observed snapshots are not a full storage-state proof.

## Compatible UUPS lifecycle acceptance

Five upgrade cases deploy test-only Router/Registry V2 extensions and execute actual
Timelock-delayed upgradeToAndCall operations. They check successful replacement,
25 bps settlement, preserved historical fee/adapter/role data and observed balances,
Router revision invalidation, Registry prepare continuity, initializer rollback,
and recovery of an unpaused Router rejection using the same matured operation.
V2 initializers write isolated extension slots and can deliberately revert. These
fixtures exercise upgrade mechanics, not a proposed production version or migration.

`upgradeChecks` archives each successful or rejected execution separately. Replay
checks its call chain, events, implementation/initializer/extension storage, packed
Router revision, wallet nonce, Timelock readiness/completion and observed funds.
`upgradeControlsPassed` is reported independently from swap/authorization controls.
Three additional authorization cases cover operator/governance separation, separate
guardians and the requirement that governance wallets act through the Timelock.

## Configurable governance delay and migration

Six cases cover both Router and Registry: exact configured-delay minus one/exact
maturity, lowering the live Timelock below the pinned floor and raising it again,
and legacy-prefix upgrade/migration lifecycles. The same rejected operation is
retried after recovery. Fresh floors and migrated floors reject reinitialization.
The legacy fixture deliberately contains only old namespace prefixes and the old
upgrade gate. It proves prefix preservation, atomic failure, missing-migration
fail-closed behavior and recovery; it is not the historical deployed bytecode and
cannot prove a funded historical proxy's full migration compatibility.

Use either YAML governance delay with the same real mainnet pool fixtures:

```bash
task CheckE2E -- --governance-profile mantle-mainnet
task CheckE2E -- --governance-profile mantle-sepolia
```

The second command selects only `GOVERNANCE_DELAY_SECONDS` from the Sepolia YAML.
It still runs on an owned chain-5000 fork, not the live Sepolia deployment. Both
commands deploy through the official scripts. `governanceBinding` compares YAML,
all three manifests and actual Timelock/Router/Registry values. `delayChecks`
archives 30 governed attempts, including schedule receipts/events, exact block
timestamps, calldata/call chains, observed storage, operation states, wallet
nonces and observed funds. Legacy cases finish with a real swap on the production
baseline proxies; those swaps do not traverse the minimal legacy fixture.

Replay reports `delayControlsPassed` and injects twelve additional evidence faults.
These checks measure assertion sensitivity, not production-bytecode mutation or
Solidity coverage. The role wallets remain test-only 2-of-2 wallets.

## Real SafeL2 governance scenarios

Four explicit `safe-*` cases use the official SafeL2 1.5.0 singleton and proxy
factory artifacts, verified against the published deployment code hashes. The
pinned package archive under `vendor/safe-1.5.0` contains corresponding source,
license and build artifacts. Tests never install or execute package scripts.
The recorded active Sepolia Safes use the same published singleton/version and
1/1 configuration; local tests use public Anvil identities with both 1/1 and 2/2
configurations. They do not sign for or change the real deployed wallets.

After ordinary baseline bootstrap, each isolated Safe scenario grants Timelock
roles to a fresh real governance Safe, installs a separate real operator Safe,
and atomically revokes the previous test wallet's proposer/executor/canceller
roles. Subsequent operations use EIP-712 EOA owner signatures, submitted by a
separate relayer. No prevalidated owner-as-caller signatures are used.

Coverage includes insufficient/duplicate/reversed/non-owner signatures, wrong
chain and wallet domains, altered signed calldata and nonce replay. Lifecycle
cases cover Safe/Timelock role separation, pause/resume, Registry re-enable, fee
registration/selection and Engine replacement with stale-request rejection and
fresh real-pool settlement. Another case proves that a failed target call can
produce a successful outer receipt with `ExecutionFailure`, a false return and a
consumed Safe nonce; the same Timelock operation then recovers using fresh Safe
signatures. Ordinary reverted execution preserves the nonce and can reuse its
original signatures after maturity.

`safeChecks` retains 32 mined attempts. Replay validates signature cryptography,
EIP-712 domains, transaction/receipt identity, Safe version-specific indexed
execution events, return values, configuration, nonce continuity, Timelock state,
governed call traces and observed business state. Twelve additional evidence
faults test those assertions. These cases do not yet cover fresh deployment and
bootstrap with Safe as the original proposer, owner/threshold rotation, modules,
guards, ERC-1271 owners or reimbursement-token paths.
