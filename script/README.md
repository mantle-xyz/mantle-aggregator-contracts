# Deployment scripts

This directory holds the Forge deployment and verification scripts. Run them through the
`Taskfile.yaml` tasks rather than calling Forge directly. The runner selects the signer, checks the
profile and RPC chain, and compiles with the `production` profile. Profiles, wallet types, and runner
safeguards are described in the [root README](../README.md#deploy).

| Path | Purpose |
|---|---|
| `governance/DeployGovernance.s.sol`, `governance/VerifyGovernance.s.sol` | Deploy and verify creation provenance of the shared timelock |
| `router/PrepareFeePolicyBatch.s.sol`, `router/VerifyFeePolicy.s.sol` | Prepare, recheck and verify governed SPOT fee changes |
| `router/SwapSmoke.s.sol` | Simulate an explicitly reviewed, caller-funded swap |
| `router/DeployRouter.s.sol` | Router UUPS proxy and immutable Engine |
| `router/DeployEngine.s.sol` | Replacement immutable Engine for an existing Router, not activated |
| `router/PrepareEngineSwitchBatch.s.sol`, `router/VerifyEngineSwitch.s.sol` | Prepare, recheck and verify the timelock `setEngine` switch to a replacement Engine |
| `libraries/EngineSwitchPlanScript.sol` | Frozen Engine switch plan shared by the two scripts |
| `router/PrepareBootstrapBatch.s.sol` | Read-only bootstrap preparation and pre-execution checks |
| `router/VerifyRouterDeployment.s.sol` | Read-only post-bootstrap Router/Engine configuration verification |
| `adapter/DeployAdapterRegistry.s.sol` | AdapterRegistry proxy |
| `adapter/DeployAdapters.s.sol` | The six protocol Executor/Quoter pairs |
| `adapter/DeployPropAmmAdapter.s.sol` | The Mantle PropAMM Executor/Quoter pair bound to one Venue |
| `adapter/PrepareAdapterRegistrationBatch.s.sol`, `adapter/VerifyAdapterRegistration.s.sol` | Prepare, recheck and verify the timelock registration of one pair on a live registry |
| `libraries/AdapterRegistrationPlanScript.sol` | Frozen adapter registration plan shared by the two scripts |
| `libraries/ScriptBroadcast.sol` | Resolves the signer the runner selected |
| `libraries/TimelockChecks.sol` | On-chain checks of the shared governance timelock |
| `libraries/EngineChecks.sol` | Exact compiled Engine runtime checks with immutable references |

## Shared governance

One OpenZeppelin TimelockController governs the Router and the AdapterRegistry, including the Router's selection of an immutable Engine. It has:

- A delay from the required YAML `GOVERNANCE_DELAY_SECONDS` (mainnet default 172800; Sepolia 60).
- The governance multisig as its only proposer, executor, and canceller.
- No admin other than itself.

The Router and registry record governance once, in `initialize`, and have no governance setter.
The timelock therefore has to exist before the registry, and deployment must reuse that address.
`AggregatorRouter.initialize` only requires the registry to have code; `DeployRouter` additionally
checks that the Router and registry share governance.

The Router uses a UUPS proxy. The Engine is deployed directly with immutable Router, registry, and
six execution limits; it has no initializer, governance role, proxy, or upgrade entry point.
Changing Engine code or limits requires deploying a replacement and scheduling `Router.setEngine`
through the timelock. The replacement can be deployed while swaps are active, but activation and
Router upgrades require the Router to be paused. The Engine's `executionRevision()` getter is fixed at 1
for execution-version compatibility.

`task DeployEngine` deploys the replacement. It takes `ROUTER_ADDRESS` and the six `ROUTER_*` limits,
reads the registry from the Router itself (`setEngine` accepts only an Engine bound to the Router's
registry), leaves the current binding untouched and writes `deployments/engine-<chainId>-<engine>.json`
with the previous Engine, the execution version at deployment time and the constructor arguments.
Activation is a reviewed timelock call, prepared and checked like a fee change:

1. `task PrepareEngineSwitchBatch` with `ENGINE_MANIFEST` (the DeployEngine output), `GOVERNANCE_MULTISIG`
   and `ENGINE_SWITCH_SALT` freezes the plan in `deployments/engine-switch-<chainId>-<operationId>.json`:
   the Router identity, the current Engine and execution version, and the replacement's runtime code,
   code hash and constructor arguments. It refuses a manifest whose recorded previous Engine is no
   longer active. The governance Safe schedules `scheduleCalldata`.
2. After the delay, pause the Router and wait until every transaction prepared for the old execution
   version is past its deadline. Rerun the task with `ENGINE_SWITCH_CHECK_FILE` set to the plan: it
   requires the operation to be ready, the Router to be paused and every frozen field to still match.
3. The governance Safe executes `executeCalldata`. `task VerifyEngineSwitch` with
   `ENGINE_SWITCH_VERIFY_FILE` and `ENGINE_SWITCH_EXECUTION_TX` checks the active Engine, the changed
   execution version and the canonical receipt's `CallExecuted` event. The operator then unpauses.

The switch changes `executionVersion()`, so any older prepared call reverts with
`ExecutionVersionMismatch` instead of executing on the new Engine.

## Registering an adapter on a live registry

The bootstrap batch registers the six initial pairs. A later pair, such as the Mantle PropAMM pair or a
replacement for a wrong binding, is registered alone through its own timelock call,
`registerAdapter(executor, quoter, quoteMode, quoteGasLimit, revision)`. Registration appends a new id,
leaves every existing entry and the Router's execution version unchanged, and needs no pause.

1. `task PrepareAdapterRegistrationBatch` freezes the plan in
   `deployments/adapter-registration-<chainId>-<operationId>.json`. Inputs:
   - `ADAPTER_REGISTRATION_MANIFEST` and `ADAPTER_REGISTRATION_SOURCE`: a deployment manifest and the
     source key in it (`mantlePropAmm` for DeployPropAmmAdapter, or one of the DeployAdapters keys);
   - `ADAPTER_REGISTRATION_QUOTE_GAS` (measured) and `ADAPTER_REGISTRATION_REVISION` (from
     `tools/adapter-revision.py` on the same manifest, confirmed with the backend);
   - `ROUTER_ADDRESS`, `GOVERNANCE_MULTISIG` and `ADAPTER_REGISTRATION_SALT`.

   It reads the registry and timelock from the Router, checks the shared timelock and its delay, the
   executor and quoter code hashes against the manifest, a `STATIC` or `SANDBOX_CALL` quote mode, a
   nonzero revision and a quote gas limit within the active Engine's `MAX_QUOTE_GAS`, and refuses a
   pair whose executor or quoter is already registered. The plan freezes the registry proxy,
   implementation and roles. The governance Safe schedules `scheduleCalldata`.
2. After the delay, rerun the task with `ADAPTER_REGISTRATION_CHECK_FILE` set to the plan: it requires
   the operation to be ready and every frozen field to still match.
3. The governance Safe executes `executeCalldata`. `task VerifyAdapterRegistration` with
   `ADAPTER_REGISTRATION_VERIFY_FILE` and `ADAPTER_REGISTRATION_EXECUTION_TX` checks the registry entry,
   the canonical receipt's `CallExecuted` and `AdapterRegistered` events, and reports the assigned id.

The id is not frozen: if another registration lands first, the pair receives the next free id, and
the verifier reports the id from the execution receipt. The off-chain catalog must use that id.

## Deployment order

| Step | What | Script or task | Status |
|---|---|---|---|
| 0 | Collect and review the inputs | Manual | Required before any step |
| 1 | Deploy and verify the governance timelock | `DeployGovernance`, `VerifyGovernance` | Implemented; verification uses the mined creation transaction |
| 2 | Deploy the adapter registry | `DeployAdapterRegistry` | Implemented |
| 3 | Deploy the protocol adapters | `DeployAdapters` | Implemented |
| 4 | Deploy the Router and the Engine | `DeployRouter` | Implemented |
| 5 | Generate the bootstrap batch | `PrepareBootstrapBatch` | Implemented |
| 6 | Schedule and execute the batch | Governance multisig | Manual |
| 7 | Verify Router/Engine configuration and review governance | `VerifyRouterDeployment` plus separate governance review | Configuration checks implemented; full governance audit pending |
| 8 | Unpause swaps | Operator multisig | Manual |

Step 3 depends on nothing else and can run at any point before step 5.

### 0. Inputs

Collect and review these before any step:

- **Factory addresses.** One per protocol, each with a link to its official source. The committed
  profiles leave them as `REPLACE_ME`. The fork suites (`test/adapter/MantleFork*.t.sol`, Mantle
  block 101698859) exercise these Mantle mainnet factories, which still need their source links:

  | Input | Factory |
  |---|---|
  | `ADAPTER_MOE_CLASSIC_FACTORY` | `0x5bEf015CA9424A7C07B68490616a4C1F094BEdEc` |
  | `ADAPTER_MOE_LB_FACTORY` | `0xa6630671775c4EA2743840F9A5016dCf2A104054` |
  | `ADAPTER_AGNI_FACTORY` | `0x25780dc8Fc3cfBD75F33bFDAB65e969b603b2035` |
  | `ADAPTER_FLUXION_FACTORY` | `0xF883162Ed9c7E8EF604214c964c678E40c9B737C` |
  | `ADAPTER_OKU_FACTORY` | `0x0d922Fb1Bc191F64970ac40376643808b4B74Df9` |
  | `ADAPTER_FUSIONX_FACTORY` | `0x530d2766D1988CC1c000C8b7d00334c14B69AD71` |

  The oracle suites also check that each factory is the one its protocol's official router uses,
  and for the four V3 forks the one its official QuoterV2 uses (`factory()`, or `getFactory()` for
  the LB router, plus `deployer()` against the factory's pool deployer for Agni and FusionX). This
  supports the review but does not replace an official source.

- **Safe configuration.** The owners and threshold of `GOVERNANCE_MULTISIG` and `OPERATOR_MULTISIG`.
- **Quote gas.** Each adapter's quote gas limit and `ROUTER_MAX_QUOTE_GAS`, both measured on a fork.
  - The Engine rejects any route that uses an adapter whose limit exceeds `MAX_QUOTE_GAS`, even a
    single-candidate step.
  - Registry entries cannot be edited, so a wrong limit means registering the pair again under a new
    ID.
  - Use the reproducible [gas calibration profile](../deploy-config/README.md) for snapshot-bound
    limits. `task CalibrateGas` records exact snapshots, pools, amounts,
    failures and bounded Engine JIT verification. All six Engine limits are required explicitly;
    the deployment script no longer silently defaults to 2M.
- **Revision IDs.** One per adapter, from the off-chain AdapterRevision records.

### 1. Governance timelock

`DeployGovernance` deploys
`TimelockController(GOVERNANCE_DELAY_SECONDS, [GOVERNANCE_MULTISIG], [GOVERNANCE_MULTISIG], address(0))`.
The governance account must be a contract, not an EOA or EIP-7702 delegated account. The deployer
receives no roles; the timelock is its own sole initial admin. Contract code alone does not prove
that the governance account is the intended Safe or has the reviewed owners and threshold.

```bash
NETWORK=mantle-sepolia PROFILE=local-review task DeployGovernance
# Add -- --broadcast only when deployment is explicitly intended.
```

The simulation writes `deployments/governance-<chainId>-<address>.json` containing the sender,
creation nonce, roles, constructor arguments and creation/init/runtime code hashes. Its status
is `simulated-not-verified`. The file does not claim that a transaction was mined.

After an actual deployment, set these profile inputs and run `VerifyGovernance`:

| Input | Value |
|---|---|
| `GOVERNANCE_MANIFEST` | Reviewed deployment manifest under `deployments/` |
| `GOVERNANCE_DEPLOYMENT_TX` | Actual nonzero CREATE transaction hash |

The task independently fetches the successful receipt, creation transaction and canonical block,
pins its state snapshot, and checks sender, nonce, exact compiled init-code, contract address,
chain identity, runtime and visible governance roles. Profile-supplied evidence and broadcast flags
are rejected. Direct Forge invocation trusts its evidence file and is not independent RPC verification.
This proves the reviewed creation and known current roles, not finality or complete later history.
Record the verified address as `TIMELOCK` for subsequent deployment tasks.

### 2. Adapter registry

`task DeployAdapterRegistry` reads three inputs:

- `TIMELOCK`.
- `GOVERNANCE_MULTISIG`. It must be a contract other than the timelock, not an EIP-7702 delegated
  account, which still has a single key.
- `ADAPTER_REGISTRY_GUARDIAN`. It must be non-zero and differ from the multisig and the timelock,
  because the guardian disables adapters without the delay.

Before deploying, `TimelockChecks.requireGovernanceTimelock` requires that:

- The timelock's runtime code equals the compiled `TimelockController`. The contract has no
  immutables and is compiled without metadata, so a contract that only answers the getters correctly
  is rejected.
- `getMinDelay()` matches the explicit `GOVERNANCE_DELAY_SECONDS` profile input.
- The multisig holds `PROPOSER_ROLE`, `EXECUTOR_ROLE`, and `CANCELLER_ROLE`, but not
  `DEFAULT_ADMIN_ROLE`.
- `address(0)` holds none of the proposer, executor, and canceller roles. `EXECUTOR_ROLE` on
  `address(0)` would let anyone execute ready operations.
- The timelock holds `DEFAULT_ADMIN_ROLE`.
- Neither the deployer nor the guardian holds any of the four roles.

These checks cannot rule out every role holder or pending operation. AccessControl keeps no list, so
only the accounts above are tested, and the code hash proves nothing about storage written at
creation. Ruling those out takes the provenance check from step 1 plus the event audit in step 7.

The script then:

1. Deploys the implementation, then an `ERC1967Proxy` whose constructor calls
   `initialize(TIMELOCK, ADAPTER_REGISTRY_GUARDIAN)`, so no one else can initialize the proxy first.
2. Verifies the deployment:
   - Both addresses are the signer's own CREATE outputs.
   - The proxy code and its implementation slot are as expected.
   - The registry reports the expected governance and guardian, and `adapterCount()` is 0.
3. Writes `deployments/adapter-registry-<chainId>-<proxy>.json`.

### 3. Protocol adapters

`task DeployAdapters` reads only the six factory addresses. It rejects a factory without code and
any factory that appears twice, for example a Fluxion address pasted for Oku, which shares Fluxion's
callback. It deploys one Executor and one Quoter per source:

| Source | Input | Contracts | Callback | Registry quote mode |
|---|---|---|---|---|
| `moeClassic` | `ADAPTER_MOE_CLASSIC_FACTORY` | `MoeClassicExecutor`, `MoeClassicQuoter` | None | `STATIC` (1) |
| `moeLB` | `ADAPTER_MOE_LB_FACTORY` | `MoeLBExecutor`, `MoeLBQuoter` | None | `STATIC` (1) |
| `agni` | `ADAPTER_AGNI_FACTORY` | `V3Executor`, `V3Quoter` | `agniSwapCallback` | `SANDBOX_CALL` (2) |
| `fluxion` | `ADAPTER_FLUXION_FACTORY` | `V3Executor`, `V3Quoter` | `uniswapV3SwapCallback` | `SANDBOX_CALL` (2) |
| `oku` | `ADAPTER_OKU_FACTORY` | `V3Executor`, `V3Quoter` | `uniswapV3SwapCallback` | `SANDBOX_CALL` (2) |
| `fusionX` | `ADAPTER_FUSIONX_FACTORY` | `V3Executor`, `V3Quoter` | `fusionXV3SwapCallback` | `SANDBOX_CALL` (2) |

Notes:

- It registers nothing. Registration is part of the batch in step 5.
- Each pair is an immutable binding, so a wrong binding is corrected by deploying a new pair.
- Every run deploys all six pairs. Replacing a single pair or adding a seventh source later needs a
  separate per-source path. After a re-run, register only the pairs you mean to use.
- The deployment targets Mantle mainnet, where the six protocols were tested.
- It does not deploy the Mantle PropAMM pair (`src/adapter/MantlePropAmmAdapter.sol`); see
  [Mantle PropAMM pair](#mantle-propamm-pair) below.
- Output: `deployments/adapters-<chainId>-<first executor>.json`.
  - `sources` lists the source keys in deployment order.
  - One object per source holds the factory, the executor and quoter addresses with their contract
    names and code hashes, the quote mode, and, for V3 sources only, the callback selector.

#### Mantle PropAMM pair

PropAMM runs only where it has been deployed (Mantle Sepolia so far, not mainnet), so its pair has a
separate task, `task DeployPropAmmAdapter`, that can run against a Registry that is already live.

- Input: `ADAPTER_MANTLE_PROPAMM_VENUE`, the PropAMM Venue. The script requires code at the Venue,
  reads its immutable `factory()` and requires code there too, so a pool or another contract pasted in
  place of the Venue fails before any transaction.
- It deploys `MantlePropAmmExecutor` then `MantlePropAmmQuoter`, both bound to that Venue, checks that
  they are the signer's next two CREATE addresses and that both report the Venue.
- It registers nothing. The pair is registered with quote mode `STATIC`, no callback, through its own
  timelock batch; see [Registering an adapter on a live registry](#registering-an-adapter-on-a-live-registry).
- Output: `deployments/propamm-adapter-<chainId>-<executor>.json`, shaped like one DeployAdapters
  source under `sources: ["mantlePropAmm"]`: the Venue, its factory, the executor and quoter addresses
  with contract names and code hashes, and the quote mode. Forge writes it during simulation, so check
  every address on chain after broadcast.

### 4. Router and Engine

`task DeployRouter` is documented in the
[Router guide](../src/router/README.md#deployment-and-verification).

The profile must provide `TIMELOCK`, `GOVERNANCE_MULTISIG`, `OPERATOR_MULTISIG`, `GUARDIAN`,
`ADAPTER_REGISTRY`, `WRAPPED_NATIVE`, and all six `ROUTER_*` resource inputs listed in the
[configuration guide](../deploy-config/README.md). It reuses the existing timelock; it does not create one.
`FEE_RECIPIENT` is not a deployment input. Fee configuration belongs to the shared bootstrap batch
in step 5.

Before deploying, the script:

- Requires the governance multisig to pass `TimelockChecks.isContractAccount`.
- Reuses the timelock code, configured delay, multisig role, closed-role, and self-admin checks described
  in step 2, with the deployer, operator, and guardian required to hold no timelock role.
- Requires `ADAPTER_REGISTRY`'s `governance()` to equal `TIMELOCK`.
- Validates the configured Engine limits before narrowing their integer widths.

It deploys the Router implementation, its atomically initialized UUPS proxy, and a direct Engine
using `constructor(address router, IAdapterRegistry registry, Limits limits)`. The Router stays
paused, without an Engine binding or an active fee policy. The Engine permanently binds to that
Router and registry.

It writes `deployments/router-<chainId>-<router>.json` with the deployment identities and dependencies.
The manifest preserves `routerImplementation` and `routerImplementationCodehash`, and records the
Engine as `engine`, `engineCodehash`, and `engineConstructorArguments`. The constructor arguments
are the ABI encoding of the Router address, registry address, and `Limits` tuple in this order:
`instructions`, `jitCandidates`, `mergeInputs`, `routeBytes`, `quoteGas`,
`quoteGasReserve`. There are no Engine implementation-address or implementation-codehash fields.
The manifest also includes `routeFormatVersion` and `engineInterfaceVersion`; it emits no schedule
or execute calldata. Bootstrap and operator activation remain separate steps.
The timelock checks have the same provenance and role-enumeration limits described in step 2.

### 5. Bootstrap batch

`task PrepareBootstrapBatch NETWORK=<network> PROFILE=<profile>` is read-only. It selects no
wallet and rejects broadcast flags. It generates one atomic timelock batch containing exactly:

1. Six `registerAdapter` calls in the deployment manifest's fixed source order.
2. `setEngine`.
3. `registerFeePolicy(SPOT, 0, FEE_RECIPIENT)`.
4. `setCurrentFeePolicy` for that policy.

The Engine binding precedes fee registration so the Router can reject the Engine as a fee recipient.
The batch does not unpause swaps. Any failed call reverts all nine calls.

Zero is the initial fee setting. After bootstrap, governance can configure a different SPOT rate
(`0 <= feeBps < 10_000`) through the existing 48-hour Timelock: register a new immutable policy,
then select its hash with `setCurrentFeePolicy`. These two calls can share one atomic batch.
Changing an already registered policy is not supported; switching back to an existing enabled
zero-fee policy requires only the selection call. No Router upgrade or Engine replacement is required.
Prepare must bind the selected hash; requests carrying an old hash revert before funding.

Bootstrap generation and saved-plan checks use `isFeeRecipient` to reject Engine addresses ever
registered as fee recipients, at any rate and even after disabling the policy. Post-bootstrap
verification checks the original zero-fee bootstrap configuration; a later governed policy change
will intentionally differ from that baseline. It is not a general service health check.

Generation inputs come from the selected profile:

| Input | Meaning |
|---|---|
| `ROUTER_MANIFEST` | Reviewed output of `DeployRouter`, under `deployments/` |
| `REGISTRY_MANIFEST` | Reviewed output of `DeployAdapterRegistry`, under `deployments/` |
| `ADAPTERS_MANIFEST` | Reviewed output of `DeployAdapters`, under `deployments/` |
| `FEE_RECIPIENT` | Dedicated nonzero treasury; required even for the initial zero-fee policy |
| `ADAPTER_<SOURCE>_QUOTE_GAS` | Positive measured quote gas limit, at most the Engine's configured cap |
| `ADAPTER_<SOURCE>_REVISION` | Nonzero bytes32 identifier matching the off-chain AdapterRevision |

`<SOURCE>` is `MOE_CLASSIC`, `MOE_LB`, `AGNI`, `FLUXION`, `OKU`, or `FUSIONX`. No gas limit or
revision is invented or defaulted. All these inputs are scrubbed between task runs. The committed
profiles leave them as `REPLACE_ME`, which fails before the first RPC request.

AdapterRevision v1 is `keccak256(abi.encode(tagHash, chainId, deploymentKeyHash,
factory, executor, quoter, quoteMode, payloadSchemaHash, paymentKind, callbackSelector))`.
The tag is `mantle-aggregator.adapter-revision.v1`; string fields are hashed as UTF-8
bytes; integer types are uint256 / uint8 / uint8; the selector is bytes4 (right-padded
in its ABI word). Adapter IDs, quote gas caps, code hashes and backend model/tracker
versions are not part of this revision. Code hashes and caps remain independently
validated registry fields.

After deploying adapters, compute the six revision values from the public manifest:

```bash
python3 tools/adapter-revision.py \
  --manifest deployments/adapters-<chainId>-<firstExecutor>.json \
  --output deployments/adapter-revisions-<chainId>.json
```

The output includes exact ABI bytes, formula inputs and the six `envs` values to
copy into the deployment YAML. Cross-check with the backend's
`protocol inspect revision` using the actual chain/factory/executor/quoter before
`PrepareBootstrapBatch`. Do not reuse Sepolia values on mainnet. The calculator
is offline and does not attest live bytecode; the existing bootstrap checks still
validate code, immutable factory/callback bindings and nonzero revision inputs.
Use `--check-env <public-json>` to reject mismatched exported `envs` values before
preparing a batch. Never provide a private signer profile to this calculator.

A source added after bootstrap has a single-source manifest and the same calculator. For the Mantle
PropAMM pair, pass the DeployPropAmmAdapter manifest; the output holds one value,
`ADAPTER_MANTLE_PROPAMM_REVISION`, to use as `ADAPTER_REGISTRATION_REVISION`:

```bash
python3 tools/adapter-revision.py \
  --manifest deployments/propamm-adapter-<chainId>-<executor>.json \
  --output deployments/adapter-revisions-<chainId>-mantlePropAmm.json
```

PropAMM uses deployment key `mantle-propamm-v4`, payload schema `propamm.empty.v1`, payment kind 2
(allowance pull), no callback, and the Venue's `factory()` as its factory binding. A public handoff that
lists the six bootstrap sources plus added ones yields all of their values.

Existing registry entries are immutable. A revision correction appends a new entry;
a gas-cap change appends an entry with the same AdapterRevision. Update backend
IDs after verifying mined AdapterRegistered events and getAdapter results. Disable
old entries only after consumers confirm their switch. Backend quote-model/tracker
updates alone require no registration.

Before generating, the script checks chain IDs, the Router and registry proxy implementation slots
and code hashes, and the direct Engine runtime against the reviewed manifests. `EngineChecks` also
compares the Engine to the locally compiled artifact: only compiler-declared immutable words may
differ, every reference to the same immutable must contain the same value, and all words must
match the canonical constructor values without masked upper bits. The binding and
limit getters must match the manifest's exact constructor arguments. Artifact reads are allowed
from `out/` and `out-production/`; use the reviewed source and selected build profile.

It also checks shared Router/registry governance and cross-contract bindings; role and wrapped-native
identities; all six Engine limits; Router paused/unbound state; an empty registry; and fee terms and
adapter admission parameters. The delay and quote gas cap are read from chain. Adapter factory and
callback bindings are checked as well.

Matching a manifest's code hash does not prove that the manifest or implementation was reviewed.
The manifests are explicit review inputs, not independent certificates of bytecode authenticity or
deployment provenance. The Timelock uses the existing exact-runtime and role checks, with the
provenance limitations described in step 2. Post-bootstrap configuration checks and the separate
governance review are described in step 7.

The generated file contains the frozen plan, the nine target/value/calldata entries, the operation
ID, and the schedule/execute calldata. Its filename includes the operation ID so a changed plan
cannot replace a previously reviewed batch. Adapter IDs 1 to 6 are only expected; the real IDs
must be checked from `AdapterRegistered` events in step 7.

Immediately before execution, set `envs.BOOTSTRAP_CHECK_FILE` in a selected local profile to the
exact generated file and run the same task. In this mode only that file is required: the script
reads its frozen plan, validates its operation ID and calldata, repeats the on-chain checks, and
requires the original scheduled operation to be ready. It does not regenerate or rewrite the
batch, and ignores generation inputs. Removing `BOOTSTRAP_CHECK_FILE` selects generation again.
A changed Router/registry implementation, Engine runtime or immutable configuration, binding,
admission state, or payload must fail the check.

This is a point-in-time check, not an on-chain lock against changes before execution. Governance
must execute the exact reviewed operation. Successful execution leaves the Router paused for step 7.

### 6. Schedule and execute

1. The governance multisig submits `scheduleBatch` to `TIMELOCK`. Before signing, confirm the chain,
   the target address, and that the operation ID matches the generated one.
2. Confirm the `CallScheduled` and `CallSalt` events for that ID.
3. Once `block.timestamp` reaches `getTimestamp(id)`, re-run the step 5 checks, then execute.

A reverted execution leaves the operation ready, so fix the cause and execute the same operation
again. One example is a Router that was unpaused early, which makes `setEngine` revert. Never
schedule a second operation for calls that already executed: the registrations would be duplicated
and `registerFeePolicy` would revert.

### 7. Post-bootstrap verification

Run `task VerifyRouterDeployment NETWORK=<network> PROFILE=<profile>` after the governance batch
has executed and before the operator activates swaps. The task is read-only: it selects no signer,
rejects broadcast flags, and writes no deployment manifests. It requires only these two inputs from
the selected local profile; inherited shell values cannot fill them in:

| Input | Meaning |
|---|---|
| `BOOTSTRAP_VERIFY_FILE` | Exact frozen bootstrap JSON reviewed in step 5 |
| `BOOTSTRAP_EXECUTION_TX` | Bytes32 hash of the successful transaction that executed that batch |

For example, use a local profile with its normal network section and:

```yaml
envs:
  BOOTSTRAP_VERIFY_FILE: deployments/bootstrap-<chainId>-<operationId>.json
  BOOTSTRAP_EXECUTION_TX: "REPLACE_ME"
```

Replace the file path and transaction hash with the real reviewed values. No `wallets` section is
needed. The runner reads the latest block number, receipt, and canonical execution block from the
configured RPC, then pins the Forge fork to that snapshot. The bootstrap execution must be no newer
than the snapshot; otherwise retry the task. User-supplied fork block overrides are rejected.

The runner temporarily saves the raw RPC evidence under `deployments/.router-verify.*.json` and
passes its path through the runner-owned `BOOTSTRAP_RPC_EVIDENCE_FILE`. That variable cannot be set
in a profile, inherited values are cleared, and the runner refuses to start while a project `.env`
exists. The temporary file is removed when
the script exits, including failure. The Solidity script validates this evidence against the frozen
plan and pinned chain state; it does not fetch independent RPC evidence when run directly. Always use
the Task entry point. Neither a local receipt nor current generation inputs replace the reviewed plan.

The script verifies the frozen plan and the completed bootstrap operation, then checks the current
chain snapshot against that plan:

- Router and registry proxy implementation addresses, slots, and code hashes.
- The direct Engine code hash, compiled runtime identity, and exact immutable constructor arguments.
- Router/Engine/Registry bindings and the shared Router/registry governance timelock.
- The operator, both guardians, and the wrapped native token.
- Engine format/interface versions and all six immutable limits.
- The current enabled fee policy with exact terms `SPOT`, 0 bps, and the reviewed fee recipient.
- The original operation is done, with nine matching `CallExecuted` events in the supplied
  successful execution receipt.
- The six `AdapterRegistered` events and the corresponding current registry entries. Actual IDs are
  read from those events and compared with the frozen expected IDs. The plan was generated for an
  empty registry, so it expects IDs 1 through 6; a different registration sequence fails verification.
- The Router remains paused, ready for the separate operator activation step.

Output identifies the snapshot block, execution transaction, operation ID, and actual adapter IDs.
A successful result means **Router/Engine configuration matches the reviewed bootstrap plan** at that
snapshot. It is not a complete security audit, proof of manifest authenticity, or confirmation that
all production readiness checks have passed. Registry and adapter contracts are read as dependencies;
this task does not change them.

The following governance checks remain separate and are not implemented by this task:

- Confirming both Safes' owners and thresholds against the reviewed configuration.
- Running the separate `VerifyGovernance` creation-provenance check described in step 1.
- Enumerating all role changes and scheduled, cancelled, executed, or still-pending operations from
  creation through a finalized block. Getter checks cover known addresses, not every possible role
  holder or operation.

The planned full off-chain audit will inspect the Timelock history. For a fresh bootstrap with no
other governance activity, the expected events are its four constructor `RoleGranted` events,
`MinDelayChange(0, GOVERNANCE_DELAY_SECONDS)`, and this operation's `CallScheduled`, `CallSalt`, and `CallExecuted` events.
Unexpected events require review. A creation transaction can emit any events it likes, so this
history check proves only what happened after a creation whose provenance has been confirmed.

### 8. Activation

The operator unpauses swaps only after the step 7 configuration checks and the separate governance
review are complete. The contracts cannot enforce this. An early
unpause fails closed: swaps revert without an Engine or adapters, and the bootstrap batch reverts
until the Router is paused again.

## Manifests and recovery

- Forge writes each manifest while it simulates, before any transaction lands. A manifest therefore
  exists even when the broadcast fails. Treat it as provisional, and check every address on chain
  before a later step uses it. The broadcast receipts are under `broadcast/<script>/<chainId>/`.
- Recovery depends on where a step failed:
  - **Mid-way through a step:** re-run the whole step. The runner does not accept `--resume`.
    Contracts from the failed run stay unused: implementations cannot be initialized, unregistered
    adapters do nothing, and an orphaned registry proxy is bound to nothing.
  - **During governance:** check `isOperationDone` and `getTimestamp` before scheduling anything
    again.

## Pending decisions

- **Delay floor.** Governance can lower the timelock's delay through a 48-hour operation. The
  stored floor does not stop a later zero-delay batch that restores the delay and then calls the
  Router or Registry in the same block (see deploy-config/README.md). The adopted default is to
  accept this and require monitoring of every scheduled call that targets the timelock itself;
  such a call is the 48-hour warning. The alternative is a timelock subclass that cannot go below
  its configured floor.
- **Guardians.** Whether the Router and the registry share one guardian. The proposed default is
  yes, with both rotated in one batch.
- **Sepolia.** Whether to deploy adapters there. The proposed default is no, because the adapters
  target mainnet.

## Governed SPOT fee changes

The initial fee is zero. To prepare a later change, configure the following in a local profile:

| Input | Value |
|---|---|
| `ROUTER_ADDRESS` | Existing Router proxy |
| `GOVERNANCE_MULTISIG` | Existing governance contract |
| `FEE_BPS` | Integer from 0 through 9999; 25 means 0.25% |
| `FEE_RECIPIENT` | Reviewed nonzero recipient, distinct from Router and Engine |
| `FEE_POLICY_SALT` | Fresh nonzero bytes32 plan nonce |

`PrepareFeePolicyBatch` generates `deployments/fee-policy-<chainId>-<operationId>.json` without
signing or changing contracts. It registers new terms, re-enables an existing disabled policy when
needed, or selects an already enabled policy; registration and selection execute in one Timelock
batch. The file contains human-readable terms, exact schedule/execute calldata and the operation ID.
An unchanged active policy is rejected as a no-op. Both returning to zero and enabling nonzero fees
use the same workflow; no Router upgrade is required.

After the governance multisig schedules the reviewed batch and the 48-hour delay elapses, set
`FEE_POLICY_CHECK_FILE` to the saved file and rerun `PrepareFeePolicyBatch`. This requires the exact
operation to be ready and rejects prior-policy, code, binding, role, limit or pause-state drift.
Engine identity uses the compiled immutable runtime and direct address/code hash; Router proxy
implementation checks remain in force.
Do not regenerate the batch after review. The preflight is a snapshot check, not an on-chain lock;
governance must review intervening activity and execute the exact frozen batch.

After execution, set `FEE_POLICY_VERIFY_FILE` and `FEE_POLICY_EXECUTION_TX`, then run
`VerifyFeePolicy`. It checks the active terms, completed operation and all expected `CallExecuted`
events against independently fetched canonical receipt evidence. Unlike the bootstrap verifier,
it accepts the newly selected nonzero fee. Keep the recorded pause state unchanged through this
verification; unrelated configuration changes require separate review. Unknown historical roles,
Safe ownership and chain finality remain outside these checks.

## Reviewed swap smoke script

`SwapSmoke` uses the profile's `deployer` wallet as the explicitly funded test payer, not an operator
or governance impersonation. Use a separate local profile for a test payer. Its only required input
is `SMOKE_FILE`, pointing to a reviewed JSON file under `deployments/`:

```json
{
  "schemaVersion": 1,
  "chainId": 5003,
  "router": "<Router proxy address>",
  "payer": "<selected wallet address>",
  "route": "<encoded route bytes>",
  "routeHash": "<keccak256 of route>",
  "request": {
    "tokenIn": "<input token or Router NATIVE sentinel>",
    "tokenOut": "<output token or Router NATIVE sentinel>",
    "amountIn": "<input amount in token base units>",
    "minAmountOut": "<reviewed minimum net output in base units>",
    "recipient": "<output recipient>",
    "deadline": "<Unix timestamp in seconds>",
    "expectedFeePolicyHash": "<current SPOT policy hash>",
    "expectedExecutionVersion": "<current execution version>"
  }
}
```

Replace every placeholder with reviewed inputs. The script does not plan routes, mint tokens,
choose a minimum, extend deadlines, or refresh a stale quote to make a failing test pass.
It checks payer, chain, Router status, policy, execution version, funding and route hash before
recording approvals. It grants only the exact ERC20 input allowance, executes the request unchanged,
and checks the resulting receipt and remaining allowance. Native input/output and fees follow the
production Router. Zero minimum is supported when explicitly present in the reviewed request.

Without `--broadcast`, Forge only simulates the transactions. The reported receipt is the simulated
result, not evidence of mining. ERC20 approvals and swap are separate transactions when broadcast;
a mined failed swap can leave the exact approval in place and requires explicit cleanup. The script
never broadcasts as part of `task Check` or CI.

## Local acceptance coverage

`task CheckE2E` also exercises these deployment and verification tasks against an
owned local Anvil fork, followed by real-pool wallet transactions. Governance uses
a test-only 2-of-2 role wallet with actual schedule/delay/execute transactions; it
does not impersonate the Timelock. See [the E2E guide](../test/e2e/README.md). This
test wallet does not validate the production Safe implementation or owners.

Run `task Check` with the pinned compiler and documented tools installed. It runs serial unit,
fuzz/invariant and script tests, the isolated wallet-mode regressions, release gates and shell
runner regressions. It does not enable network fork tests or broadcast transactions. The unit tests
exercise Timelock deployment and the 48-hour schedule/execute/cancel lifecycle, frozen bootstrap and
fee-plan acceptance, malformed/tampered/orphaned receipt evidence, signer isolation, ERC20/native
smoke settlement and rejection of stale requests. Governance time advances only in the test VM.

The GitHub workflow runs this same entry point after installing its toolchain. A workflow file or
local pass does not mean a GitHub run has already completed. Actual Safe owner/threshold review,
complete governance-history audit and network deployment acceptance are separate from this local
contract/script validation.

## Governance delay migration

The required YAML key is `envs.GOVERNANCE_DELAY_SECONDS`; new deployments use the
same source on every chain. Router and Registry preserve the observed configured
delay in appended namespaced slots, and the scripts compare those stored values
with the YAML. Their initialization and `MIN_GOVERNANCE_DELAY()` ABIs are unchanged.
The floor has no setter or migration entry point: a proxy without a stored floor
fails closed for governance and is redeployed, not upgraded. See
deploy-config/README.md for validation semantics.
