# Mantle Aggregator V2

`v2-develop` is the development branch for Mantle Aggregator V2. Its project skeleton follows
[mantle-propamm-contracts `feature/v4-step-curve`](https://github.com/mantle-xyz/mantle-propamm-contracts/tree/feature/v4-step-curve):
the same compiler settings, dependency pins, Taskfile multi-wallet deployment runner, and release
gates. The V1 implementation lives on `develop`; this branch does not inherit its code.

The swap subsystem separates entry and settlement in `src/router/` from route execution in
`src/engine/`. Shared integration contracts live in `src/interfaces/`. Its scope, integration ABI,
and design baseline are in the [Router and Engine implementation guide](src/router/README.md).
The [swap integration contract](src/interfaces/README.md) records the accepted execution-version binding
and the M7 prepare / M8 event-projection adaptation checklist. The
[adapter subsystem](src/adapter/README.md) implements the Registry and production Quoter/Executor
pairs for six external DEX sources and the self-deployed Mantle PropAMM; Router and Engine use their shared integration interfaces. `src/MantleAggregator.sol` is an empty placeholder, independent
of the AggregatorRouter proxy.

## Toolchain

| Setting | Value |
|---|---|
| Compiler | Solidity `0.8.28`, Prague EVM, optimizer 200 runs, `via_ir = true` (the Router execution and settlement stack needs the IR pipeline) |
| Metadata | `bytecode_hash = "none"` and `cbor_metadata = false`: runtime code carries no metadata, so a source always compiles to the same bytes |
| Builds | `offline = true`: Forge never downloads a compiler, so solc 0.8.28 must already be installed |
| Release artifacts | The `production` profile writes `out-production/` with its own `cache-production/`; deployment scripts and release gates read only these |
| Dependencies | forge-std `v1.9.7`, OpenZeppelin Contracts and Contracts Upgradeable `v5.6.1`, at the same commits as PropAMM V4 and pinned in `foundry.lock` |

Local tools: Foundry 1.8.5 (`forge`, `cast`, `anvil`, and `chisel`), [go-task](https://taskfile.dev/), mikefarah `yq` v4,
`jq` 1.6 or later, Git 2.23 or later, and [ShellCheck](https://www.shellcheck.net/). All scripts
run on the macOS system bash 3.2.
Install the same Foundry release used by CI with `foundryup --install v1.8.5`.

## Layout

| Path | Contents |
|---|---|
| `src/router/` | `AggregatorRouter`, protocol fees, governance, caller funding, and final settlement |
| `src/engine/` | `RouterEngine` and execution libraries: route decoding/validation, JIT, quote sandbox, and step payment/callback context |
| `src/interfaces/` | Shared Router/Engine ABI and request/receipt types, plus Registry and protocol adapter integration interfaces |
| `src/adapter/` | Adapter registry (UUPS proxy) and the Moe classic, Moe LB, and V3 protocol Quoter/Executor pairs, with their own `interfaces/`; see the [adapter README](src/adapter/README.md) |
| `src/MantleAggregator.sol` | Empty V2 placeholder, independent of the AggregatorRouter proxy |
| `script/` | Forge deployment and verification scripts; `script/router/DeployRouter.s.sol` deploys the Router proxy and constructor-configured immutable Engine and writes a deployment manifest, `script/adapter/` deploys the adapter registry and the protocol pairs, `script/libraries/ScriptBroadcast.sol` resolves the Taskfile signer, and `script/libraries/TimelockChecks.sol` checks the shared governance timelock; the deployment order is in the [deployment scripts guide](script/README.md) |
| `test/` | `router/` covers Router settlement, governance, and proxy integration; `engine/` covers execution, JIT, and route validation; `adapter/` covers the adapters, their Registry and Engine integration, their deployment scripts, and the opt-in fork suites (smoke tests plus comparisons with each protocol's official periphery); `helpers/` holds shared fixtures and mocks; `unit/` and `integration/` cover the placeholder, deployment scripts, and full-swap Mantle fork suite; `tools/` holds the shell-tool regressions and `fixtures/` their inputs |
| `tools/` | Release gates; `tools/deploy/` is the runtime behind `Taskfile.yaml` |
| `deploy-config/<NETWORK>/<PROFILE>.yaml` | Network, wallets, and script inputs for one deployment profile |
| `deployments/` | Deployment records; JSON and log files are ignored by Git |
| `docs/` | Local design notes and implementation plans produced under `AGENTS.md`; ignored by Git and never committed |

## Build and verify

`task Check` runs the local acceptance suite: each discovered contract test in its own Forge process,
isolated wallet-script tests, release gates, and shell regression suites. It does not run RPC-backed
fork tests or broadcast transactions. Install the tools above and solc 0.8.28 first. The same command is wired into
`.github/workflows/contracts.yml` for pull requests and pushes to `v2-develop` / `main`; CI
installs tools before executing the offline checks. A local pass is not a recorded GitHub CI run.


```bash
git submodule update --init
task Check
```

For a targeted test, select its file, contract, and function explicitly:

```bash
forge test --offline --threads 1 --match-path test/router/Bootstrap.t.sol \
  --match-contract '^BootstrapTest$' --match-test '^testNineCallBatchExecutesAtomicallyAfterDelayAndStaysPaused\('
```

Deployment-script tests call `vm.setEnv`, which changes process-wide environment variables.
Foundry can interleave tests even with `--threads 1`, so that flag alone does not isolate their
inputs or shared fixture files. `task Check` discovers the complete local test inventory, excludes
the opt-in network fork suites (every `test/**/Mantle*Fork*.t.sol` file), and runs each test in its own process. It rejects empty discovery,
missing results, and unexpected skips. The two external-wallet tests skip in those runs;
`test/tools/script-broadcast.sh` runs them in dedicated processes.

`foundry.toml` explicitly sets `isolate = false` to preserve the existing shared-transaction test
semantics after upgrading Foundry. This keeps transient-storage cleanup and repeated calls in one
transaction covered and avoids adding artificial top-level transaction nonces to deployment-script
assertions. It changes the local test execution mode, not how live swaps are submitted or executed.

`forge build --offline --sizes --skip test --skip script` prints the size of every production
contract; the production size gate also explicitly covers the Router implementation and immutable Engine.

### Production-source coverage

`task Coverage` measures all owned `src/**/*.sol` files in an isolated local test
workspace and records uncovered lines, functions and branch paths under
`deployments/coverage/`. `task CheckCoverage` additionally requires all four
coverage metrics to reach 100%; it is separate from ordinary local acceptance
while gaps remain. Reports explicitly inventory interfaces, test omissions and
minimum-IR source-map limitations. See the [acceptance worklist](test/acceptance/README.md)
for scope, commands and the staged release-acceptance criteria.

### Real-pool swap verification

For deployment-to-settlement acceptance, run `task CheckE2E`. It starts an owned local
Anvil fork, executes the official deployment scripts and delayed governance bootstrap,
then submits separate wallet transactions against real historical pools. Release limits
and quote budgets come from the mainnet profile. The scenario catalog covers multi-hop,
split/merge, JIT, fees, stale preparations, adverse price movement and mined rollback.
Use `task CheckE2E -- --list` or `task CheckE2E -- --scenario split-merge` to inspect or
reproduce a case. Reports are written under `deployments/e2e/`; no transaction is sent
to the archive RPC. See the [E2E framework guide](test/e2e/README.md) for assertions,
the manual CI workflow, and the test-wallet/off-chain integration boundaries.

```bash
# Read-only archive RPC; deployments and swaps execute only in the local fork EVM.
task CheckFork
# Optional archive endpoint override (never commit credentials):
MANTLE_RPC_URL=https://rpc.mantle.xyz task CheckFork
```

This runs all three `test/adapter/MantleFork*.t.sol` suites (smoke tests and official-periphery
comparisons) plus `test/integration/MantleSwapFork.t.sol` against
Mantle mainnet block **101698859**, hash
`0x2035f8847d6ee5979f8bd9b282137a07ba4e4b2bda85bdbc97609188d0465d7f`.
The runner verifies the chain and block, requires all four suites to run without skips, and saves
`deployments/mantle-fork-report.json`. It needs no private key and has no broadcast mode.
`task Check` remains offline; it excludes these suites and tests the fork runner with mocked RPC.
Both tasks clear inherited `FOUNDRY_*`, `DAPP_*`, and `ETH_*` settings and refuse to start while a
project `.env` exists, so set `MANTLE_RPC_URL` in the shell or before the command, as shown above.

The existing suite covers all six source bindings in both directions. The integrated suite uses
production Router, Engine, Registry, and Adapters with real historical pools for multi-hop,
split/merge, JIT candidate competition, native MNT input/output, protocol fees, and atomic rollback.
It checks actual balance deltas, per-hop events, receipts, and preservation of historical dust.
Test accounts are locally funded; external pool balances, code, and storage are not overwritten.
Quotes provide deterministic expectations for the pinned, independent pools, not live price guarantees.
Routes are explicitly encoded fixtures: this validates the on-chain path, not an off-chain solver.
The fork uses this repository's Prague EVM configuration and is not a live-chain deployment or gas estimate.

Mantle PropAMM is not on mainnet, so its adapter has a separate opt-in suite against the Sepolia
deployment:

```bash
# Optional archive endpoint override (never commit credentials):
SEPOLIA_RPC_URL=https://rpc.sepolia.mantle.xyz task CheckSepoliaFork
```

This runs `test/adapter/MantleSepoliaPropAmmFork.t.sol` against Mantle Sepolia block **45733124**,
the block after the WETH/USDT pool opened, while its opening publication is still fresh. The suite
asserts the chain ID and block number and needs an RPC that still serves that block. `task Check`
and `task CheckFork` both exclude it; run directly with `forge test`, it skips unless
`PROPAMM_FORK=true` is set. Like `task CheckFork`, `task CheckSepoliaFork` clears inherited
Foundry, Dapptools and Ethereum tool settings and refuses a project `.env`, so the verified bytecode
is the release build; it fails unless all six suite tests succeed. Unlike `task CheckFork`, it does
not verify the block hash or write a report.

What each gate protects:

- `build-release-artifacts.sh` force-rebuilds `out-production/` and requires each production
  artifact to exist under its plain name, with no profile-suffixed sibling, and to record the
  reviewed pipeline: solc 0.8.28, optimizer 200, Prague, via-IR, and no metadata hash or CBOR.
  Drift caused by `FOUNDRY_*` environment overrides fails too. Its target list must be exactly the
  concrete contracts under `src/`, as declared in the compiler AST, so a new deployable contract
  fails the gate until it is listed.
- `check-contract-sizes.sh` checks exact production source/contract pairs and fails when runtime
  code reaches the EIP-170 limit (24,576 bytes) or initcode reaches the EIP-3860 limit
  (49,152 bytes). Test, script, and mock artifacts are excluded.
- `check-dependency-locks.sh` requires `.gitmodules`, gitlinks, submodule HEADs, tags, and
  `foundry.lock` to agree, and the dependency worktrees to be clean. The dependency set is fixed to
  the three pinned libraries, so an unpinned addition fails. `remappings.txt` must declare each
  locked remapping exactly once. The remappings Forge actually applies in the default and
  production profiles (`forge remappings`, which merges `remappings.txt`, `foundry.toml`,
  environment variables such as `FOUNDRY_REMAPPINGS`, and remappings auto-detected under `lib/`)
  may contain nothing else that equals, extends, or is a prefix of `forge-std/`,
  `@openzeppelin/contracts/`, or `@openzeppelin/contracts-upgradeable/`, with or without a context.
  In particular, `@openzeppelin/contracts/` may not point at the copy nested inside the upgradeable
  library. Run outside `task Check`, the gate reports what a build in the calling shell would use.
- `check-storage-layout.sh` compares compiled production layouts and Router/Registry ERC-7201 struct
  probes against fixtures in `test/fixtures/storage-layout/`, with hashes pinned in the script.
  Engine must have no persistent business storage. Namespace tests separately check actual proxy
  writes. Layout changes require fixture and hash review.
- `check-interface-abi.sh` preserves the reviewed Router and Engine implementation ABIs and their
  published `IAggregatorRouter` and `IRouterEngine` interfaces. It checks existing functions,
  return tuples, events, errors, receive/fallback entries, and compiled function selectors while
  allowing additive Router APIs. Engine's callable surface must exactly match its reviewed baseline,
  preventing unexpected initialization, configuration, or upgrade entrypoints. New entries become
  frozen only when deliberately added to the reviewed baseline. Fixtures live in `test/fixtures/interface-abi/`, with their hashes pinned in the gate;
  there is no automatic baseline update. The current published interfaces must
  also be implemented. See the [ABI compatibility boundary](src/router/README.md#abi-compatibility-boundary)
  for the exact checks and their limits.
- `test/tools/*.sh` are regression tests for the gates and the deployment runner. They run offline,
  using fake Forge and Cast binaries, prepared artifacts, or local `--shared` clones where needed,
  and show that each check fails closed on bad input.

The ABI gate force-builds production sources with compiler ASTs, excluding scripts and tests.
`INTERFACE_ABI_SKIP_BUILD=1 ./tools/check-interface-abi.sh` may reuse artifacts only after a fresh
production build with AST output, such as `build-release-artifacts.sh`. This option does not prove
freshness: stale artifacts can hide source changes. Use the default fresh build for release checks.

When a production contract is added, list it in `check-contract-sizes.sh`,
`build-release-artifacts.sh`, and `check-storage-layout.sh`. The artifact and size gates cover
`MantleAggregator`, `AggregatorRouter`, `RouterEngine`, `AdapterRegistry`, and the six DEX adapter
Executor and Quoter contracts, and the Mantle PropAMM Executor and Quoter. The storage-layout gate covers the first four, including the
namespaced structs of the Router and the registry and the Engine's explicitly empty storage layout;
the adapter contracts are deliberately left out of it. The nested submodules under
`lib/openzeppelin-contracts-upgradeable/lib` are not compiled, so `--recursive` is not needed. A
recursive checkout still passes `check-dependency-locks.sh`: Forge exposes the nested copies only
under other aliases and keeps serving the protected prefixes from the pinned libraries.

Gas budgets and measured resource costs are documented in [deploy-config/README.md](deploy-config/README.md).
`task CalibrateGas` reproduces the sampled budgets with read-only RPC; it never broadcasts or overwrites profiles.

## Deploy

`Taskfile.yaml` is the entry point. Each task reads `deploy-config/<NETWORK>/<PROFILE>.yaml`;
`PROFILE` defaults to `default`.

```bash
task --list
NETWORK=mantle-sepolia PROFILE=local-review task DeployGovernance
# Continue in the order documented in script/README.md. This command only simulates.
```

| Task | Signer | What it does |
|---|---|---|
| `DeployAggregator` | `deployer` | Deploys `MantleAggregator`, checks its CREATE address and runtime code, and prints the address |
| `VerifyAggregator` | none (read-only) | Requires the code at `envs.MANTLE_AGGREGATOR` to equal the compiled runtime exactly |
| `DeployAdapterRegistry` | `deployer` | Checks the shared governance timelock, deploys the AdapterRegistry proxy bound to it, and emits a manifest |
| `DeployAdapters` | `deployer` | Deploys the six DEX Executor/Quoter pairs (not Mantle PropAMM) and emits a manifest; registration is a separate timelock batch |
| `DeployPropAmmAdapter` | `deployer` | Deploys the Mantle PropAMM Executor/Quoter pair bound to `ADAPTER_MANTLE_PROPAMM_VENUE` and emits a manifest; registration is a separate timelock batch |
| `DeployGovernance` | `deployer` | Deploys the shared 48-hour Timelock with no temporary admin |
| `VerifyGovernance` | none (read-only) | Verifies creation provenance and known governance roles against canonical RPC evidence |
| `DeployRouter` | `deployer` | Checks the shared governance timelock and registry binding, deploys the paused Router proxy and an immutable Engine bound to it, and emits a deployment manifest |
| `DeployEngine` | `deployer` | Deploys a replacement immutable Engine bound to an existing Router and its registry without activating it, and emits an Engine manifest |
| `PrepareEngineSwitchBatch` | none (read-only) | Freezes or rechecks the timelock `setEngine` batch for a deployed replacement Engine; the recheck requires a ready operation and a paused Router |
| `VerifyEngineSwitch` | none (read-only) | Verifies a completed Engine switch against the frozen plan and the canonical execution receipt |
| `PrepareAdapterRegistrationBatch` | none (read-only) | Freezes or rechecks the timelock batch that registers one deployed Executor/Quoter pair on the live registry; the recheck requires a ready operation |
| `VerifyAdapterRegistration` | none (read-only) | Verifies a completed adapter registration against the frozen plan and the canonical execution receipt, and reports the assigned adapter id |
| `PrepareBootstrapBatch` | none (read-only) | Validates reviewed deployments and generates one atomic bootstrap batch, or rechecks the exact saved batch before execution |
| `VerifyRouterDeployment` | none (read-only) | Verifies the executed frozen bootstrap against its receipt and current Router/Engine configuration at a pinned chain snapshot |
| `PrepareFeePolicyBatch` | none (read-only) | Generates or rechecks an exact governed fee-change batch |
| `VerifyFeePolicy` | none (read-only) | Verifies a completed fee change, including nonzero active rates |
| `SwapSmoke` | `deployer` | Simulates an explicitly reviewed caller-funded request; only broadcasts with an explicit flag |
| `Check` | none | Runs local tests and release gates without network deployment |

The legacy `DeployAggregator` / `VerifyAggregator` tasks target only the empty placeholder.
Use the governance, adapter and Router sequence for the actual swap system. `DeployRouter` uses `script/router/DeployRouter.s.sol`; its required profile inputs and
separate timelock activation are documented in [the Router guide](src/router/README.md#deployment-and-verification).

The Router and adapter registry share one governance timelock. Engine is immutable and has no
governance or upgrade entrypoint; the timelock controls which Engine the Router uses through paused
`setEngine`. These bindings fix the order of the system deployment. The full sequence covers each step's inputs, checks, and manifest, which
steps are automated and which require governance review, and how to recover from a failed step. It is in the
[deployment scripts guide](script/README.md).

### Profiles

| Network | Chain ID | Profile |
|---|---:|---|
| `mantle-mainnet` | 5000 | The deployer key, its sender, the aggregator address, the governance inputs, and the adapter factories are `REPLACE_ME`; each task fails before contacting any network until its inputs are filled |
| `mantle-sepolia` | 5003 | Runnable development template that signs with public Anvil account 0; replace the wallet before a real deployment. The governance inputs and the adapter factories stay `REPLACE_ME`; the adapters target mainnet |

A wallet declares the expected `sender` and one of four types:

| Type | Fields | Check |
|---|---|---|
| `PRIVATE_KEY` | `privateKey` | The address is derived locally and must equal `sender` |
| `MNEMONIC` | `mnemonic` plus `mnemonicIndex` or `derivationPath` | The same local derivation |
| `LEDGER` | `mnemonicIndex` or `derivationPath` | The account is pinned explicitly |
| `AWS_KMS` | `awsKmsKeyId` | Only the key ID is exported; AWS credentials come from the environment (`AWS_PROFILE`, `AWS_REGION`, or `AWS_DEFAULT_REGION`) |

Keep profiles that hold personal signing material in `deploy-config/<NETWORK>/local-<name>.yaml`,
which Git ignores, and select them with `PROFILE=local-<name>`. A profile may omit
`network.rpcUrl` and take the endpoint from `DEPLOY_RPC_URL` at run time, so a token-bearing URL is
never committed; an `rpcUrl` in the profile still wins.

### Runner safeguards

- Before every run, the runner unsets `FOUNDRY_*`, `DAPP_*`, and `ETH_*` variables in any letter
  case, AWS KMS selections, and the script inputs of any previous run. The project does not use a
  `.env`, and Forge would load one from the project root automatically, so the runner refuses to
  start while anything exists at that path, whatever its content or file type. Keep deployment
  inputs in the profile, pass the RPC endpoint through `DEPLOY_RPC_URL`, and export any other tool
  setting, such as an explorer API key, in the shell.
- After `--`, only `--broadcast`, `--verify`, `--slow`, `--non-interactive`, and the verbosity
  flags are accepted, so wallet and RPC settings cannot be overridden on the command line.
  Read-only tasks also reject `--broadcast` and `--verify`.
- Profile `envs` may not set signing material, Foundry or shell control variables, or runner-owned
  `DEPLOY_*` names, and a required value of `REPLACE_ME` counts as missing.
- The profile and wallet are validated first. Only then does `cast chain-id` confirm that the RPC
  endpoint serves the profile's chain, so a placeholder profile never reaches the network.
- Scripts always compile with the `production` profile.

To add a deployment script, add its task to `Taskfile.yaml` and register its required `envs` in
`require_task_profile_envs` in `tools/deploy/config.sh`; the runner rejects unregistered scripts.
Add any new env key to `_profile_script_name` so it is scrubbed between runs. A new signer role
goes into `DEPLOY_WALLET_ROLES` in `tools/deploy/wallet.sh` and needs a matching wallet in every
profile. `test/tools/deployment-config.sh` checks that these stay in step.

## Development workflow

`AGENTS.md` is the authoritative workflow for this repository, and `CLAUDE.md` only points to it.
Smart-contract changes follow its Level 3 workflow, and all repository content is written in
English.

## Not ported from the PropAMM skeleton

- PropAMM protocol contracts (priority update registry, pricing target, factory, pool, and venue)
  and their tests, fixtures, and gas baselines.
- The provisional-to-finalized deployment manifest and receipt evidence chain, the Safe and
  Timelock governance bundles, and the activation, upgrade, and governance tasks.
- `monitor/` (the Go monitor and rebalancer), the vendored DODO code, and its Apache-2.0 license
  files.
- The qa6 and qa7 network profiles.

### Governance delay per deployment profile

`envs.GOVERNANCE_DELAY_SECONDS` is required: the committed mainnet profile uses
172800 seconds and Sepolia uses 60 seconds. Both networks compile the same source.
Timelock receives the configured value; Router and Registry capture it at
initialization and enforce it as a stored floor. Changing YAML does not alter an
existing deployment, and the floor has no setter or migration entry point.
See [deployment configuration](deploy-config/README.md) for validation.
