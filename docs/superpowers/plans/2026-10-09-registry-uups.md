# AdapterRegistry UUPS Upgrade Plan

## Approved design

Keep the Registry address stable with an ERC1967Proxy and OpenZeppelin UUPS implementation. Protocol Quoters and Executors remain immutable ordinary contracts. The existing `getAdapter(uint16)` ABI, AdapterEntry layout, sequential IDs, and admission rules remain unchanged.

An atomic proxy-construction call to `initialize(timelock, guardian)` replaces constructor configuration. The implementation constructor disables initializers. Governance is stored in the proxy's ERC-7201 namespace `mantle.aggregator.adapter.registry` and has no setter. `_authorizeUpgrade` uses the existing governance caller and minimum 48-hour Timelock checks. Guardian has no upgrade authority.

The namespace contains governance, guardian, adapterCount, and the adapter mapping, in that order. Future compatible versions append fields without reordering or changing existing types. Preserve registration identities and disabled states across upgrades. UUPS validates the implementation UUID; it does not verify arbitrary storage layouts or prevent governance from installing malicious logic. Append-only entry semantics therefore remain a governance commitment across upgrades.

This creates the first proxy-based Registry version. A previously deployed standalone Registry cannot be upgraded in place or have its storage automatically migrated. No live deployment or migration is authorized or performed in this task.

## Execution

- [x] Add tests for proxy initialization, implementation locking, repeated initialization, forbidden upgrades, real 48-hour schedule/execute, reduced-delay rejection, incompatible implementation rejection, failed migration rollback, and state/ID continuity.
- [x] Implement ERC-7201 Registry storage, initializer, getters and UUPS authorization, preserving protocol-facing ABI and management behavior.
- [x] Update local and fork Router fixtures to use an atomically initialized Registry proxy; verify an existing Engine can trade after Registry upgrade without rebinding.
- [x] Document proxy deployment/upgrade calls, namespace layout, trust boundary and standalone migration limitation. Update prior plan to identify this approved superseding decision.
- [x] Run focused tests, independent review, full regression, pinned mainnet forks, formatting/build and production size checks. Commit locally on `feat/m4-registry-adapters`.

## Acceptance

Authorized delayed upgrade changes implementation but not the proxy address, roles, entries, code hashes, revisions, enabled flags or next adapter ID. Unauthorized, early, invalid and failed-migration upgrades leave implementation and state unchanged. Registry callers continue to use IAdapterRegistry and protocol Adapter code is untouched.

## Verification evidence (2026-10-09)

- Before implementation, the UUPS compatibility assertion failed on the ordinary Registry as expected.
- Registry upgrade suite: 10 passed, including 512 randomized upgrade-preservation cases.
- Entire local suite: 129 passed, 0 failed; 9 opt-in/environment-dependent cases skipped.
- Explicit pinned Mantle fork suite: 7 passed, 0 failed, covering all six external protocol sources through the Registry proxy.
- Formatting and diff checks passed; production build and size gate passed (Registry implementation runtime 3863 bytes).
- Independent spec and code review found no unresolved actionable defects. Protocol adapter contracts and M5 interfaces/implementation were not changed.
- No on-chain deployment or governance operation was sent.
