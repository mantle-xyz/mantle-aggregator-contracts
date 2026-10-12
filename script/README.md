# Deployment scripts

This directory holds the Forge deployment and verification scripts. Run them through the
`Taskfile.yaml` tasks rather than calling Forge directly. The runner selects the signer, checks the
profile and RPC chain, and compiles with the `production` profile. Profiles, wallet types, and runner
safeguards are described in the [root README](../README.md#deploy).

| Path | Purpose |
|---|---|
| `DeployAggregator.s.sol`, `VerifyAggregator.s.sol` | Deploy and verify the empty `MantleAggregator` placeholder |
| `router/DeployRouter.s.sol` | Router and Engine proxies |
| `adapter/DeployAdapterRegistry.s.sol` | AdapterRegistry proxy |
| `adapter/DeployAdapters.s.sol` | The six protocol Executor/Quoter pairs |
| `libraries/ScriptBroadcast.sol` | Resolves the signer the runner selected |
| `libraries/TimelockChecks.sol` | On-chain checks of the shared governance timelock |

## Shared governance

One OpenZeppelin TimelockController governs the Router, the Engine, and the AdapterRegistry. It has:

- A delay of 48 hours.
- The governance multisig as its only proposer, executor, and canceller.
- No admin other than itself.

Each of the three contracts records its governance once, in `initialize`, and has no setter. The
timelock therefore has to exist before the registry, and every later step has to receive the same
address. Nothing on chain checks that the Router and the registry share it:

- `AggregatorRouter.initialize` only requires the registry to have code.
- `RouterEngine.initialize` copies the Router's governance.

`DeployRouter` enforces the shared Router/registry binding before deployment. The Engine then
inherits that governance from the Router. Both Router and Engine use UUPS proxies; upgrades are
authorized through the shared timelock while the Router is paused.

## Deployment order

| Step | What | Script or task | Status |
|---|---|---|---|
| 0 | Collect and review the inputs | Manual | Required before any step |
| 1 | Deploy the governance timelock | `DeployGovernance` | Planned |
| 2 | Deploy the adapter registry | `DeployAdapterRegistry` | Implemented |
| 3 | Deploy the protocol adapters | `DeployAdapters` | Implemented |
| 4 | Deploy the Router and the Engine | `DeployRouter` | Implemented |
| 5 | Generate the bootstrap batch | `PrepareBootstrapBatch` | Planned |
| 6 | Schedule and execute the batch | Governance multisig | Manual |
| 7 | Verify the deployment | `VerifyDeployment` | Planned |
| 8 | Unpause swaps | Operator multisig | Manual |

Step 3 depends on nothing else and can run at any point before step 5.

### 0. Inputs

Collect and review these before any step:

- **Factory addresses.** One per protocol, each with a link to its official source. The committed
  profiles leave them as `REPLACE_ME`. The fork suite (`test/adapter/MantleFork.t.sol`, Mantle block
  101698859) exercises these Mantle mainnet factories, which still need their source links:

  | Input | Factory |
  |---|---|
  | `ADAPTER_MOE_CLASSIC_FACTORY` | `0x5bEf015CA9424A7C07B68490616a4C1F094BEdEc` |
  | `ADAPTER_MOE_LB_FACTORY` | `0xa6630671775c4EA2743840F9A5016dCf2A104054` |
  | `ADAPTER_AGNI_FACTORY` | `0x25780dc8Fc3cfBD75F33bFDAB65e969b603b2035` |
  | `ADAPTER_FLUXION_FACTORY` | `0xF883162Ed9c7E8EF604214c964c678E40c9B737C` |
  | `ADAPTER_OKU_FACTORY` | `0x0d922Fb1Bc191F64970ac40376643808b4B74Df9` |
  | `ADAPTER_FUSIONX_FACTORY` | `0x530d2766D1988CC1c000C8b7d00334c14B69AD71` |

- **Safe configuration.** The owners and threshold of `GOVERNANCE_MULTISIG` and `OPERATOR_MULTISIG`.
- **Quote gas.** Each adapter's quote gas limit and `ROUTER_MAX_QUOTE_GAS`, both measured on a fork.
  - The Engine rejects any route that uses an adapter whose limit exceeds `MAX_QUOTE_GAS`, even a
    single-candidate step.
  - Registry entries cannot be edited, so a wrong limit means registering the pair again under a new
    ID.
  - Deep V3 quotes on shallow pools have measured about 8M gas, against a 2M default.
- **Revision IDs.** One per adapter, from the off-chain IntegrationRevision records.

### 1. Governance timelock (planned)

`DeployGovernance` will deploy
`TimelockController(48 hours, [GOVERNANCE_MULTISIG], [GOVERNANCE_MULTISIG], address(0))`. It will
record the creation transaction, so later steps can check where the timelock came from:

- The creation transaction was sent by the expected deployer.
- Its init code is the `TimelockController` creation code with exactly these arguments.
- The receipt's contract address is `TIMELOCK`.

This provenance check matters because a matching runtime code hash says nothing about storage. A
creation transaction can write extra role grants or ready operations, and emit any events, before it
returns the exact `TimelockController` runtime.

Until `DeployGovernance` exists, this repository has no supported way to create the shared timelock.
`DeployAdapterRegistry` rejects a timelock whose runtime code differs from the `TimelockController`
compiled with this repository's settings.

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
- `getMinDelay()` is exactly 48 hours.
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
- Output: `deployments/adapters-<chainId>-<first executor>.json`.
  - `sources` lists the source keys in deployment order.
  - One object per source holds the factory, the executor and quoter addresses with their contract
    names and code hashes, the quote mode, and, for V3 sources only, the callback selector.

### 4. Router and Engine

`task DeployRouter` is documented in the
[Router guide](../src/router/README.md#deployment-and-verification).

The profile must provide `TIMELOCK`, `GOVERNANCE_MULTISIG`, `OPERATOR_MULTISIG`, `GUARDIAN`,
`ADAPTER_REGISTRY`, and `WRAPPED_NATIVE`. It reuses the existing timelock; it does not create one.
`FEE_RECIPIENT` is not a deployment input. Fee configuration belongs to the shared bootstrap batch
in step 5.

Before deploying, the script:

- Requires the governance multisig to pass `TimelockChecks.isContractAccount`.
- Reuses the timelock code, 48-hour delay, multisig role, closed-role, and self-admin checks described
  in step 2, with the deployer, operator, and guardian required to hold no timelock role.
- Requires `ADAPTER_REGISTRY`'s `governance()` to equal `TIMELOCK`.
- Validates the configured Engine limits before narrowing their integer widths.

It deploys both implementations and atomically initialized UUPS proxies. The Router stays paused,
without an Engine binding or an active fee policy. The Engine binds to that Router and registry.
It writes `deployments/router-<chainId>-<router>.json` with the deployment identities and dependencies;
it emits no schedule or execute calldata. Bootstrap and operator activation remain separate steps.
The timelock checks have the same provenance and role-enumeration limits described in step 2.

### 5. Bootstrap batch (planned)

`PrepareBootstrapBatch` will be read-only. It will generate one atomic timelock batch containing:

- `registerAdapter` for each of the six pairs.
- `setEngine`.
- `registerFeePolicy(SPOT, 0, FEE_RECIPIENT)`.
- `setCurrentFeePolicy`.

It will read `Engine.MAX_QUOTE_GAS()` and `TIMELOCK.getMinDelay()` from chain rather than taking
them as inputs. Before generating, it will check:

- Every target's code and implementation slot.
- That all three governance bindings equal `TIMELOCK`.
- That the Router and the Engine both point at the registry.
- That the Router is paused and has no Engine.
- That the registry is empty.
- That every quote gas limit is at most `MAX_QUOTE_GAS`.

Its per-adapter quote gas and revision inputs must be added to the runner's scrub list in
`tools/deploy/config.sh`; only `ADAPTER_*_FACTORY` names match there today.

Adapter IDs 1 to 6 are only expected; the real ones are read from `AdapterRegistered` events in step
7. A `--check` mode will repeat the checks just before execution.

One batch means the Router configuration and the registration take effect together or not at all.

### 6. Schedule and execute

1. The governance multisig submits `scheduleBatch` to `TIMELOCK`. Before signing, confirm the chain,
   the target address, and that the operation ID matches the generated one.
2. Confirm the `CallScheduled` and `CallSalt` events for that ID.
3. Once `block.timestamp` reaches `getTimestamp(id)`, re-run the step 5 checks, then execute.

A reverted execution leaves the operation ready, so fix the cause and execute the same operation
again. One example is a Router that was unpaused early, which makes `setEngine` revert. Never
schedule a second operation for calls that already executed: the registrations would be duplicated
and `registerFeePolicy` would revert.

### 7. Verification (planned)

`VerifyDeployment` will be read-only and will check the following on chain:

- The ERC1967 implementation slots of all three proxies.
- Every binding.
- The operator, both guardians, and the wrapped native token.
- All six Engine limits.
- The exact fee terms: `SPOT`, 0 bps, `FEE_RECIPIENT`, enabled.
- Every registry entry against its plan, using the IDs from the `AdapterRegistered` events.
- The Safes' owners and thresholds.

An off-chain audit will run `cast logs` over the timelock from its creation block to a finalized
block. It requires exactly these events and nothing else:

- The four constructor `RoleGranted` events and `MinDelayChange(0, 172800)`.
- The bootstrap operation's `CallScheduled`, `CallSalt`, and `CallExecuted` events.

A creation transaction can emit any events it likes. The audit therefore proves only what happened
after a creation whose provenance step 1 has confirmed.

### 8. Activation

The operator unpauses swaps only after step 7 passes. The contracts cannot enforce this. An early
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
  proposed default is to accept this and monitor for any scheduled call that targets the timelock
  itself. The alternative is a timelock subclass that cannot go below 48 hours.
- **Batch shape.** One bootstrap batch (the proposed default) or two separate batches.
- **Guardians.** Whether the Router and the registry share one guardian. The proposed default is
  yes, with both rotated in one batch.
- **Sepolia.** Whether to deploy adapters there. The proposed default is no, because the adapters
  target mainnet.
