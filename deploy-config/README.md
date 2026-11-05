# Configured governance policy

Set `envs.GOVERNANCE_DELAY_SECONDS` explicitly in every profile used for governance,
Router/Registry deployment, bootstrap or fee-policy verification. It is a positive
decimal integer in `1..4294967295`; zero, missing values, placeholders and malformed
numbers are rejected before RPC/signing. Mainnet defaults to `172800` (48 hours)
and Sepolia to `60` (one minute). No source rewriting or chain-specific build is
needed for new deployments.

DeployGovernance passes this value to TimelockController. Router and Registry
initializers capture that Timelock's current delay in their own namespaced storage.
Deployment and operational scripts require it to match the selected profile and
check both captured floors. `MIN_GOVERNANCE_DELAY()` retains its existing ABI.
A later Timelock delay reduction below the stored floor blocks governance actions;
the floor does not silently follow the weakened live value. The check reads the
Timelock's delay when a call executes, not the delay its operation was scheduled
with: once the delay is lowered, a zero-delay batch that first restores the delay
and then calls the Router or Registry executes in one block and passes. The floor
therefore holds only while the delay stays reduced; lowering the delay is itself a
full-delay Timelock operation, so monitoring for scheduled calls that target the
Timelock itself is required, not optional. Increasing Timelock
delay does not lower the saved floor. Profiles are deployment/check inputs, not
remote-control configuration: editing YAML never changes live contracts.

The floor is written once, by `initialize`, and has no setter or migration entry
point. A proxy whose storage holds no floor (one initialized by an implementation
that predates the stored floor) fails closed for every governance action and must
be redeployed rather than upgraded; the mainnet deployment starts from this source,
so no such proxy exists there. Router upgrades still require pause and invalidate
prepared execution versions. Review the implementation and storage compatibility
before upgrading an existing deployment.

The previously deployed Sepolia 60-second variant remains unchanged; its historical
build and public handoff are retained locally. This source change does not upgrade,
rebind or redeploy those live addresses.

# Gas and resource configuration

`<network>/<profile>.yaml` is the deployment input. All six immutable Engine limits are explicit
`ROUTER_*` entries under `envs`, written as decimal integers. Missing values, placeholders and
invalid ranges fail before a deployment task contacts RPC; the Solidity script also validates
limits before the first broadcast. There is no implicit 2M quote-gas default.

The Mantle mainnet profile is tied to the adjacent `gas-calibration.json`. It contains the sampled
block hashes, factory/pool addresses, directions, raw input amounts, success/rejection results,
measured gas, and source/dependency fingerprints. These are sampled deployment budgets, not a
worst-case proof for every pool or future liquidity state. Sepolia quote-gas placeholders remain
intentional: mainnet measurements do not qualify different testnet deployments.

## Quote budgets

The operating ceiling is **20,000,000 gas per quote**. Below that ceiling, each of the six
`ADAPTER_<SOURCE>_QUOTE_GAS` values uses the larger observed successful or semantic-rejection cost,
with **25% plus 50,000 gas headroom**, rounded upward to 50,000. The recommendation is capped at the
operating ceiling. A venue with a diagnostic gas-exhaustion sample uses the full ceiling; that
sample is not treated as a measured complete execution. The final profile takes the maximum
recommendation across the two sampled blocks. `ROUTER_MAX_QUOTE_GAS` is at least the largest
registered cap and must not exceed the operating ceiling.

The reviewed mainnet profile uses these budgets (EVM gas units):

| Adapter | Registered quote budget |
|---|---:|
| Moe Classic | 100,000 |
| Moe LB | 19,700,000 |
| Agni | 20,000,000 |
| Fluxion | 400,000 |
| Oku | 1,000,000 |
| FusionX | 20,000,000 |

`ROUTER_MAX_QUOTE_GAS` is 20,000,000 and `ROUTER_QUOTE_GAS_RESERVE` is 50,000.
These caps apply to the sampled source bindings; they are not a universal venue gas guarantee.

Quotes that cannot complete within their registered budget are unavailable. This intentionally
does not promise support for every amount or pool. The report separately records diagnostic
results, availability at the selected cap, and Engine verification of both successful swaps and
baseline quote failures. A 20M cap is permission to forward up to 20M, not a claim that every quote
consumes that much gas.

The matrix tests both directions for WMNT against USDC (Classic, Agni, Fluxion, Oku, FusionX) or
USDT (LB), plus a second FusionX WMNT/USDT pool with LM hooks. Each direction uses eight sizes:
0.0001 through 1,000,000 WMNT; 0.001 through 1,000,000 stablecoin units. Inspect exact amounts and
pool fee/bin-step bindings in the report and test. A 2M probe is retried with 30M on failure;
an empty failure consuming at least 95% of that budget is recorded as gas-limited, with no
usable quote. Other ambiguous failures fail calibration. Discovery calls record
touched accounts, state is restored, and existing pool/factory/dependency accounts and storage are
cooled before measuring. A freshly deployed local Quoter may remain warm in Foundry; the fixed
50k margin includes a 2,600-gas target-access allowance. Gas includes call overhead and return copying. Every sample is measured again at the selected
cap, then checked through the real Router/Engine JIT baseline with a 50k frame reserve. A cap-limited
baseline must revert with `QuoteFailed` and roll back input funding.

The FusionX WMNT/USDT LM pool at block 101698859 is a concrete boundary: a 10,000 USDT input
exhausted the 30M diagnostic budget after 1,052 LM tick-cross calls. It is explicitly unavailable
under the 20M operating ceiling. Raising the cap indefinitely would also raise the minimum gas
that every JIT call through that adapter must have available; it is not the chosen deployment policy.

Across the two snapshots, all 224 cases passed Router/Engine verification: 188 completed swaps
and 36 reverted at the baseline as expected. Of those 36, 26 were semantic quote rejections,
6 exhausted the 30M diagnostic budget, and 4 quoted at 30M but could not quote within the selected
20M cap. These unavailable cases are retained in the report rather than dropped from the sample.

A deep quote can also reject because the pool cannot consume all input. More gas does not create
liquidity. A failed optional candidate is skipped; a failed baseline reverts the swap. Insufficient
transaction gas for the registered call budget reverts instead of silently eliminating a candidate.

The registry cap is forwarded to the Quoter. Sandbox frames, EIP-150 forwarding headroom, route
execution and settlement require additional gas. `ROUTER_QUOTE_GAS_RESERVE` is the retained gas
around one quote call; it is not a budget for `_checkBalances` or all remaining instructions.

## Engine resource evidence

The retained structural limits are 32 instructions, 8 *additional* candidates per JIT instruction,
4 merge inputs, and 65,536 route bytes. A baseline plus 8 candidates means 9 quotes per instruction,
or up to 288 quote attempts structurally. These limits do not promise that their most expensive
combination fits a transaction. M7 must still simulate/estimate the complete compiled route.

The constructor and deployment input support merge caps from 2 through 255; the profiles and
measurements here retain 4. A larger value is a separate configuration requiring gas qualification,
not a reason to modify the Engine source. All slot/instruction and graph constraints still apply.

Offline tests invoke the production Engine with synthetic tokens and venues. They include
32-hop paths using 33 referenced tokens, a 48-slot split/merge tree, maximum
route bytes, STATIC/SANDBOX quotes and expensive quote fixtures. Their gas excludes Router funding
and settlement, transaction intrinsic/calldata charges and real DEX tick/bin traversal. Mock
accounts modified by cheatcodes remain warm; these are reproducible fixture costs, not cold
transaction upper bounds. Token-table entries without any slot reference are now rejected before
Engine balance queries; the former 255-token/33-slot successful execution is no longer accepted
and is retained only as a rejection regression.

`_checkBalances` runs after every instruction and once after settlement. A separate harness uses
its identical function body, with an automated source-drift check. It measures cold **storage**
versus warm storage with warm mock-token accounts. Compiler inlining, memory state and actual
ERC20 implementations can change the production function cost.

| Token count / slots | Cold-storage harness gas | Warm-storage harness gas |
|---|---:|---:|
| 2 / 2 | 8,399 | 4,399 |
| 33 / 33 | 123,150 | 57,150 |
| 2 / 48 | 26,921 | 22,921 |

The 2-token / 48-slot case is the split/merge tree immediately after all seventeen split outputs
are produced, with merge slots not yet ready. These are valid referenced token tables.

Representative Engine calls: 32 fixed hops / 33 tokens used 4,579,195 gas;
the combined 32 JIT / 33 tokens / 65,536-byte fixture used 10,573,221,
with cheap mock quotes. Nine quotes burning about 1.98M each used
18,111,198. See the report for all cases. A per-quote budget cannot
substitute for a whole-route gas estimate.

## Reproduce and review

```bash
task CalibrateGas
# Optional additional snapshot, always a local fork using read-only RPC:
GAS_FORK_BLOCK=<block-number> MANTLE_RPC_URL=<archive-endpoint> task CalibrateGas
python3 tools/gas-report.py check
```

The default calibration runs blocks 101698859 and 101873868, verifies chain ID 5000 and their
hashes, and rechecks canonical hashes after execution. It uses Foundry 1.8.5 and the production
compiler profile (Solidity 0.8.28, viaIR, optimizer 200, Prague). Source/dependency fingerprints
must stay unchanged throughout the run. Each venue test has a 10-billion-gas cumulative harness
budget because it repeats discovery, cold measurements and Router swaps for the whole matrix.
Each sample uses a separate memory frame so recorder arrays do not accumulate across samples.
Transient RPC read failures are retried at most twice at the identical pinned block; Solidity
assertion failures do not qualify for that retry.
This does not relax the 2M/30M individual probes or the registered per-call cap, and is not a
transaction gas recommendation. No transaction is broadcast and no signer is selected.

A successful run writes `deployments/gas-calibration.json`; failed runs do not publish a successful
aggregate. The task never overwrites reviewed profiles. Review the report and new budgets together,
then copy the report into this directory and update the profile. The offline gas-config check
rejects stale source evidence, missing samples and caps below measured recommendations or above the
Engine cap. Once deployment Factory addresses are filled, they must match the sampled factories;
`REPLACE_ME` remains explicitly reported as unbound. This check is part of local acceptance;
deployment identity placeholders still need operator review. It does not grant production approval
or verify liquidity in every current pool.

Changing a Registry quote cap requires a new adapter ID. Changing any Engine limit requires a new
immutable Engine and a governed `setEngine`. Editing YAML does not change already deployed contracts.

## AdapterRevision interoperability

`ADAPTER_<SOURCE>_REVISION` uses the backend AdapterRevision v1 identity, not its
quote-model or tracker version. Compute it after `DeployAdapters`, because actual
executor/quoter addresses are inputs. See [the deployment procedure](../script/README.md)
and `python3 tools/adapter-revision.py --help`. The public output contains `envs`
values for the YAML profile and exact ABI-encoded inputs for cross-language review.
Adapter IDs, quote gas limits and code hashes do not enter this hash; those registry
fields still require separate verification. A backend-only model/tracker release
does not require a new registry entry.
