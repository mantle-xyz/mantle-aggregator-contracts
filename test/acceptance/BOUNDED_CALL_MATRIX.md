# BoundedCall behavior and source-attribution matrix

The third increment adds 14 direct tests of the unchanged production library.
Three fuzz tests retain 512 runs each. This matrix records behavior evidence for
all 12 inline-assembly branch paths that were unhit in the full minimum-IR source
report; it does not rewrite that report or alter its denominator.

## Behavioral paths

| Assembly decision | True-path evidence | False-path evidence |
|---|---|---|
| `word`: `if ok` | `testFuzzWordPreservesEveryBitInStaticAndMutableModes` accepts exactly 32 successful bytes and preserves all bits | Non-word length, reverted word, attempted static mutation and child-OOG tests return false with value zero |
| `sandbox`: `if iszero(success)` | Exact tagged-revert test accepts the value and verifies reverted child state | `testSuccessfulTaggedReturnIsNotASandboxQuote` rejects even a correctly tagged successful return |
| `sandbox`: return size equals 4 | Exact gas-error and unrelated four-byte selector cases exercise this path | Tagged 36-byte response, empty data and oversized revert cases exercise other sizes |
| `sandbox`: four-byte selector is the gas error | Exact gas error bubbles as InsufficientQuoteGas | An unrelated four-byte selector is unavailable, not a transaction-gas error |
| `sandbox`: return size equals 36 | Valid and wrong-selector 36-byte reverts exercise this path | Sizes 0, 4, 32, 35, 37 and 262144 are rejected |
| `sandbox`: recognized quote selector | Fuzzed 256-bit values and explicit zero are accepted | A 36-byte revert with another selector is rejected |

The suite also checks STATICCALL versus CALL mutation behavior, delegatecall storage
context and failed-write rollback, the integer ceiling in EIP-150 headroom, and the
parent gas guard firing before the child is called.

The returndata-bomb fixture first expands a 256 KiB buffer and then burns almost
all of its 500000-gas child budget. The wrapper receives only 620000 gas. The
bounded implementation returns normally; an isolated mutation that copies the
entire return buffer fails with MemoryOOG. Merely returning a large cheap buffer
with an unlimited parent would not establish this property.

Successful sandbox returns and arbitrary response selectors are library-boundary
fixtures. The production Engine sandbox intentionally reverts to return a quote;
these fixtures are not claims that every such outcome is reachable through the
production Router. BoundedCall.sandbox trusts its target; the fixture's four-byte
gas error does not establish that an arbitrary untrusted quoter may impersonate
the Engine's gas error.

## Independent measurement

Both measurements use Solidity 0.8.28 and exactly the same BoundedCall and direct-test
source hashes. The independent probe compiles only this library and its test
harness with legacy code generation; it cannot compile or replace the full
production Router/Engine release build.

| BoundedCall metric | Full-project minimum-IR measurement | Independent legacy-codegen probe |
|---|---:|---:|
| Lines | 11/27 | 27/27 |
| Statements | 13/33 | 33/33 |
| Branch paths | 1/13 | 13/13 |
| Functions | 5/5 | 5/5 |

The probe provides evidence that missing hits depend on instrumentation/codegen.
It is not merged into the full-project baseline. Whole-project branch coverage
remains 219/248 (88.31%), with the same raw 29 unhit paths. The 12 BoundedCall paths
now have direct behavior tests and separate complete source attribution, while
remaining unhit in the canonical minimum-IR report.

## Targeted production mutations

Each experiment requires one passing unmodified control and one selected test that
fails for the intended reason in an isolated copy:

- Relax exact 32-byte successful return validation to accept oversized data: the
  non-word-length test rejects the resulting `ok=true` through `assertFalse(true)`.
- Ignore the selector of a 36-byte sandbox revert: the wrong-selector test rejects
  the resulting accepted quote through `assertFalse(true)`.
- Copy all word-call returndata: the gas-limited bomb test fails with MemoryOOG
  inside the wrapper. Compilation succeeds and the original control returns safely.

These are three sampled mutations, not an exhaustive score. An initial removal of
the size check caused OutOfOffset on a zero-length response; that exploratory run
was not counted as the intended oversized-acceptance assertion. Likewise, the
runner initially distinguished the tool's MemoryOOG label from a generic OutOfGas
label; the final experiment validates the specific observed failure. Raw exploratory
and final evidence are retained separately in the dated report directory.
