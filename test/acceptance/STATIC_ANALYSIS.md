# Static analysis triage

Slither 0.11.6 with its 102 default detectors, run on `68943dc` over the production sources in
`src/` (66 contracts). `slither.config.json` at the repository root excludes `lib/`, `test/` and
`script/`, so a plain `slither .` reproduces the run. Slither runs `forge clean` and a forced
build first, so it rebuilds `out/` and `cache/`.

The run reports 76 results: 10 High, 14 Medium, 10 Low and 42 Informational. None is a confirmed
vulnerability. Each detector group is listed below with the reason it does not apply and the
existing check or test that covers the underlying concern. Aderyn has not been run.

| Detector | Impact / confidence | Count | Location | Triage |
| --- | --- | ---: | --- | --- |
| `arbitrary-send-eth` | High / Medium | 1 | `AggregatorRouter._executeAndSettle`: `deposit` to the wrapped token, native payout to `recipient` | Intended. The deposit target is the immutable wrapped-native address. The payout sends the caller's own net output to the recipient the caller signed; `recipient` cannot be zero, the Router, the Engine, the native sentinel or (for native output) the wrapped token. |
| `reentrancy-balance` | High / Medium | 9 | `AggregatorRouter._executeAndSettle`: `inputBase`, `outputBase`, `engineBase` read before `deposit`, `execute`, `withdraw` and the native payout | False positive. The snapshots are taken before the calls on purpose: every check measures an exact delta against them. `swap` holds the shared transient `nonReentrant` lock, which also guards `setEngine`, fee and role changes, so no Router state can change in between. A third party that donates tokens or MNT during a callback can only make the final `ResidualBalance` or `GrossMismatch` check revert its own transaction; `test/router/GuardBoundaries.t.sol` and the 10-14 review cover forced native transfers. |
| `incorrect-equality` | Medium / High | 2 | `MoeClassicBinding._amountOut`: `input == 0`, `out == 0` | False positive. These compare computed amounts, not balances an attacker can set; the zero checks reject swaps the pair would refuse. |
| `reentrancy-no-eth`, `reentrancy-benign` | Medium, Low / Medium | 2 | `V3Quoter.quoteExactIn` resets `activePool`, `activeZeroForOne`, `activeAmount` after `pool.swap` | False positive. The quote swap always reverts; the transient fields are reset in the `catch` path. `quoteExactIn` refuses to start while `activePool` is set, and the callback accepts only `activePool` with the configured selector, so a re-entered quote or a foreign callback reverts. Covered by `test/adapter/V3Adapters.t.sol`. |
| `uninitialized-local` | Medium / Medium | 5 | `ProgramValidator.validate` (`referencedTokens`, `terminalCount`), `RouterEngine._resolve` (`total`), `RouterEngine.execute` (`out`), `RouteDecoder.decode` (`ins`) | False positive. Each relies on the zero default by design (accumulators, a zero output for zero input, a fresh in-memory struct). |
| `unused-return` | Medium / Medium | 6 | Executor `swap` calls (Moe LB, V3, Mantle PropAMM); `V3Quoter` try-call; `MoeLBQuoter` fee word; `getReserves` timestamp | Intended. `IProtocolExecutor` specifies that return values are ignored: the Engine measures the exact input that left and the output that arrived. The quoters use only the fields they need. |
| `calls-loop` | Low / Medium | 7 | `RouterEngine`: `REGISTRY.getAdapter` and token `balanceOf` per instruction or token | Accepted. Loops are bounded by the constructor limits (`MAX_INSTRUCTIONS`, `MAX_JIT_CANDIDATES`, `MAX_MERGE_INPUTS`, `MAX_ROUTE_BYTES`); the Registry is governed and the tokens are chosen by the caller's own route, so a failing call only reverts that caller's route. Gas at the limits is measured in `test/engine/ResourceGas.t.sol`. |
| `shadowing-local` | Low / High | 1 | `IAdapterRegistryManagement.initialize(address, address guardian)` | Cosmetic. The parameter name shadows the `guardian()` getter only inside the interface declaration; the implementation uses `guardian_`. Renaming would change the published ABI JSON for no behavioural gain. |
| `timestamp` | Low / Medium | 1 | `block.timestamp > c.deadline` | Intended: this is the user's deadline. |
| `assembly` | Informational | 13 | ERC-7201 storage pointers, transient storage in `StepContext` and the unwrap flag, `BoundedCall`, `RouteDecoder.number`, `V3Quoter` revert decoding | Reviewed. `BoundedCall` branches are traced to dedicated tests in `BOUNDED_CALL_MATRIX.md`; storage locations are pinned by `tools/check-storage-layout.sh`. |
| `low-level-calls` | Informational | 1 | Native payout `recipient.call{value: net}("")` | Intended; the result is checked and failure reverts with `NativePaymentFailed`. |
| `missing-inheritance` | Informational | 1 | `AggregatorRouter` does not inherit `IAggregatorRouter` | Covered: `tools/check-interface-abi.sh` fails unless the Router implements the published interface. |
| `naming-convention` | Informational | 23 | Upper-case immutables and getters (`ROUTER`, `MAX_QUOTE_GAS`, `MIN_GOVERNANCE_DELAY()`, ...) | Intended: these names are part of the published ABI. |
| `cyclomatic-complexity` | Informational | 4 | `RouteDecoder.decode`, `ProgramValidator.validate`, `RouterEngine.execute`, `AggregatorRouter._executeAndSettle` | Accepted. Each is covered by dedicated decoder, validator, execution and settlement suites, including fuzz and invariant tests. |

## Rerunning

```bash
slither .
```

A new result that is not one of the groups above needs its own row before release.
