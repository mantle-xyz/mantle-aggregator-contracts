# M4 Registry and Protocol Adapters Implementation Plan

> Execute against the user-approved local M5 interfaces and StepContext, using test-driven implementation and independent spec/code review. The existing checkout is isolated on `feat/m4-registry-adapters`.

**Goal:** Implement the append-only registry and exact-input protocol adapters for Merchant Moe classic, Merchant Moe LB 2.2, and Agni/Fluxion/Oku/FusionX V3.

**Architecture:** Preserve `IAdapterRegistry`, `IProtocolQuoter`, `IProtocolExecutor`, and StepContext v1. Registry owns admission, immutable entry identity, and emergency disable/governance restore. Stateless executors run by delegatecall in Engine; immutable protocol bindings determine canonical venues. Quoters use STATIC for Moe models and SANDBOX_CALL for V3. Native asset wrapping, slots, JIT selection, and settlement remain in M5.

**Tech Stack:** Solidity 0.8.28, Foundry, OpenZeppelin 5.6.1, EIP-1153.

## Design decisions and scope

The original ordinary-Registry deployment decision below is superseded by the
user-approved [UUPS upgrade plan](2026-10-09-registry-uups.md). Adapter deployment
and admission semantics remain unchanged.

- Registry constructor binds a TimelockController with minimum delay 48 hours and a nonzero guardian. Governance registers/restores entries and changes guardian; guardian (or governance) may disable. Management never overwrites entry identity. IDs 1..65535 match the existing uint16 route ABI; exhaustion explicitly reverts. Record runtime codehashes at registration. Reject missing code, NONE quote mode, zero gas/revision. The governance delay is checked on governance actions as in M5.
- Use a shared V3 implementation parameterized by immutable factory and allowed callback selector rather than four duplicated implementations. Each deployment is separately admitted. Factory getPool resolves the venue; pool token ordering/fee are verified. Only the configured callback selector is accepted. No price-limit payload; use the V3 extreme limits. Exact input must fit int256 and be positive.
- Quoter V3 calls pool.swap and recovers deltas from its authenticated callback revert, returning exactly one word to M5; the Engine sandbox remains the outer rollback boundary. Callback requires an active quote context and canonical pool, matching selector and debt direction; partial input and unexpected successful pool calls are rejected.
- Moe classic binds factory plus the documented 997/1000 multiplier. Empty payload. Canonical getPair and token/reserve checks precede funding. Push payment through StepContext, derive output from pair balance minus reserves, and return output to Engine.
- Moe LB binds factory and uses packed binStep (two bytes), getLBPairInformation, pair tokens, ignoredForRouting, getSwapOut and swap(swapForY, recipient). Reject partial quotes and uint128 overflow. Rewarder hooks are allowed; full execution can still revert.
- All executors reject ordinary direct calls by immutable self identity and verify the active StepContext executor/input/output/budget before venue binding. Payload length must match exactly. Constructor bindings must contain code.
- Mantle PropAMM remains explicitly deferred: the supplied design says its algorithm/deployment is pending; do not fabricate a production binding. External protocols named above are the implementation scope.
- No on-chain deployment, broadcast, mainnet admission, or publishing is requested. Add documentation for deployment configuration and readiness limits.

## Tasks

- [x] Registry: write governance/append-only/validation tests, observe missing implementation failure, implement registry and management interface, run focused tests.
- [x] Protocol sources: verify exact external ABIs against official source before defining narrow interfaces; record references.
- [x] Adapter tests: build protocol-faithful fixtures and an Engine-context harness; cover payload lengths, direction, canonical venues, direct-call rejection, quote and execution, partial input, callback authentication, cleanup and dust preservation.
- [x] Adapters: implement shared executor guard, Moe classic, Moe LB and configured V3 Quoter/Executor pairs in `src/`; run focused tests and fuzz relevant amount/direction boundaries.
- [x] Integration: use real Registry and adapters through AggregatorRouter/RouterEngine for fixed swaps and JIT; exercise disabling, sandbox rollback, callbacks and input completeness.
- [x] Readiness documentation: describe management ABI, immutable configuration, exact payload encoding, quote modes, protocol sources, and mock-versus-fork validation limits.
- [x] Review and verification: independent spec then code review, fix findings, run all Foundry tests, formatting, build and relevant existing tooling checks. Inspect final diff.

## Acceptance evidence

Run focused tests with `forge test --match-path 'test/m4/*' -vv`; full regression with `forge test`; formatting for touched Solidity files with `forge fmt --check`; build with `forge build`. Use opt-in RPC fork tests when verified deployment addresses and RPC access are available, never claim protocol admission from fixture tests alone. Existing M5 ABI and behavior must remain unchanged.

## Completed verification (2026-10-09)

- Full offline suite: 118 passed, 0 failed, 9 skipped (7 opt-in fork cases and 2 existing environment-dependent tests).
- Explicit fork suite: 7 passed, 0 failed; all six external sources, both directions, fixed and JIT paths at block 101698859.
- Initial fork failures established that LB WMNT/USDC binStep 25 had no output liquidity and Oku could not consume 1 WMNT. Retained these as negative cases, selected verified LB WMNT/USDT liquidity and smaller valid Oku amounts for successful execution. No production checks were weakened.
- Three local fuzz tests each ran 512 cases; existing M5 invariants remained green.
- Changed-file Solidity formatting, shellcheck, shell size-gate tests, production build and contract-size gate passed. New runtime sizes range from 1222 to 2906 bytes, below EIP-170.
- Independent Registry, Moe, V3/integration and final whole-change reviews found no unresolved actionable defects. Documented the canonical-pool trust boundary of the V3 quote envelope.
- No deployed addresses, governance operations, or live transactions were created.
