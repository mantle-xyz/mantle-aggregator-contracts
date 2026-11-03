# Live API-to-chain acceptance

`run.py` drives the deployed aggregator API and the chain it serves through the whole swap path and
checks every hop against the next: quote → `prepare/swap` → wallet broadcast → Router `SwapSettled` →
API projection. It is the acceptance test for the off-chain service against a live deployment; the
Anvil-based `task CheckE2E` remains the deployment-to-settlement test for the contracts themselves.

```bash
python3 tools/live-e2e/run.py --mode dry             # quote, prepare, error paths, catalog checks; no transaction
python3 tools/live-e2e/run.py --mode full            # also broadcasts small swaps from the test signer
python3 tools/live-e2e/run.py --mode full --only agni-fixed --only err-floor-too-high
python3 tools/live-e2e/run.py --mode full --governance all   # plus pause / fee switch / adapter disable
python3 test/tools/live-e2e.py                        # offline unit tests of the codecs and the matrix
```

Inputs: `LIVE_E2E_API` (default: the Sepolia QA deployment), `LIVE_E2E_RPC`, `LIVE_E2E_PRIVATE_KEY`
(a Sepolia test signer; without it the deployer of `LIVE_E2E_PROFILE`, default
`deploy-config/mantle-sepolia/local-launch-v2.yaml`, is used). The signer must hold MNT; `full` mode
spends about 65 MNT per run, almost all of it on the two backend-JIT cases below, and well under 1 MNT on the rest. The API never sees the key, and `/v1/internal/*` is never called.

## What a run covers

The matrix is generated from what the API serves (`/v1/sources`, `/v1/tokens`), so it follows the
mirror as pools come and go. Per active source: a fixed route, the same with JIT allowed, three input
sizes (ten in `dry` mode, up to 10 MNT, quote only), the round trip back to native MNT funded by the
fixed case, and an ERC20→ERC20 pair; sizes and pairs the solver cannot route are accepted as `NO_ROUTE`.
A source without an MNT market, such as Mantle PropAMM (WETH/USDT on Sepolia), is tested from 0.1 USDT or
USDC instead: a fixed swap with JIT off and every other source excluded (the solver then uses it as an
ordinary pool), a JIT-allowed swap with no source excluded, a 100-unit JIT-allowed quote, and half of the
fixed output swapped back. A JIT leg needs a same-pair AMM baseline, and whether the solver emits one
depends on the maker's price and on its extra gas against the gain, so the JIT cases only assert that any
JIT leg names this source as its candidate. These run after the native cases, which leave the signer
holding the stablecoin. PropAMM legs carry an empty payload; while its price publication is stale its
quotes revert and it shows as `no-pair`.
Cross-source: best route, aggregated 2 MNT with JIT, `maxHops: 1`, ERC20 input with the API's approve
flow, native payout, a distinct recipient, preparing one quote twice, a forced two-hop pair (USDC→MOE).
Backend JIT: when the API serves a JIT-capable source (PropAMM), 50 MNT → WETH with JIT allowed, sized so the
solver itself usually builds a multi-hop route whose last hop is a PropAMM JIT instruction; it is prepared,
sent and projected like any swap, every JIT leg must name a JIT-capable source as its candidate, and the
`HopExecuted` winners (instruction, candidate, adapter) are recorded. Whether the JIT leg appears follows
the maker's price, so its presence is reported, not required. The single-hop form funds itself with 15 MNT of the JIT
source's stablecoin, then re-quotes that stablecoin into the source's other token every 10 seconds, up to 30 times,
until the route is exactly one JIT leg, and prepares and sends that quote; without one it settles the AMM route and
reports a `WARN`. Every settled swap records its `HopExecuted`
events under `hops`.
Error paths: no route, same asset, zero amount, unknown token, unknown quote, floor above the quote,
floor and slippage together, past deadline, deadline beyond the API's 20-minute cap, Router as recipient,
missing allowance, expired quote. `GET /v1/quote` must agree with `POST` and every public response must
carry `Cache-Control: no-store`.
Timing: a send after `preparedUntil` (must still settle) and after the on-chain deadline (must be
refused by `estimateGas`). Concurrency: three prepared swaps broadcast back to back with consecutive
nonces must all settle and all be projected.

The Engine's JIT selection is also exercised with a hand-encoded route, independent of the solver: the
runner quotes the same pair through every source alone, encodes a `JIT_SWAP` instruction by hand
(route format v1, the second-best source as baseline, the others as candidates), sends it straight to
the Router and reads `HopExecuted` to see which candidate the Engine chose and that its output is the
settled gross amount. In `dry` mode the route only has to pass `estimateGas`.

Catalog consistency: every adapter id in the Registry is compared with `/v1/sources` (enabled flag
against `state`, executor and quoter addresses when served, executor code present); `/v1/tokens`
decimals against the token contracts (symbols as a soft check); `/v1/system/info` against the Router's
addresses and paused flag when it exposes them; `/v1/swaps` paging and `finalizedOnly`.

Checks per swap: quote fee policy equals the Router's SPOT policy; for single-leg quotes the solver's
leg output equals the registered on-chain Quoter at the snapshot block (reported as `WARN` on mismatch,
not a failure); prepared `to`, `routeHash`, `executionVersion`, `engine`, `value` and selector; receipt
status and the decoded `SwapSettled` (route, version, policy, payer, recipient, exact input, floor,
`gross = fee + net`, fee formula); projection fields equal to the receipt within seven minutes. Realized
versus quoted net output is recorded in basis points, and the delay until the API sees a fresh approval
is recorded because a prepare issued before that is refused with `AUTHORIZATION_MISSING`.

## Governance scenarios

`--governance pause|fee|adapter|all` (full mode only) changes live state through the Timelock, with the
governance Safe scheduling and executing each batch and the operator Safe lifting the pause, and
restores it in a `finally` block. They run only when the signer is the sole owner of both 1/1 Safes
(the Sepolia QA layout); elsewhere they are reported as `SKIP`. Each scenario first prepares a
transaction under the old state and later checks that the node refuses it with the expected custom
error, then watches how the API reacts and how fast:

- `pause`: `setPaused(true)` through the Timelock. The pre-pause transaction reverts with
  `EntryPaused`; any transaction the API still prepares while paused must be refused by `estimateGas`,
  and the API is expected (as `WARN`) to refuse quote or prepare within two minutes and `GET /v1/status`
  to report `paused: true, swapAvailable: false`. Unpause through the operator Safe; `/v1/status` must
  recover and a swap must settle again.
- `fee`: register (or re-enable) a 5 bps SPOT policy with the current recipient and make it current.
  The pre-switch transaction reverts with `FeePolicyMismatch`, preparing the pre-switch quote must be
  refused, a swap under the new policy pays `gross * 5 / 10000` to the recipient (balance checked) and
  the projection carries the fee. The zero-fee policy is restored and the test policy disabled.
- `adapter`: `disableAdapter` for the first source with a routable pair (agni on Sepolia). The route
  through it reverts with `InvalidAdapter`, `/v1/sources` must drop it, a single-source quote must become
  `NO_ROUTE` and the best route must avoid it. `enableAdapter` restores it and a swap through it settles.

Each Timelock round trip takes the configured delay plus two Safe transactions (about three minutes on
Sepolia); `--governance all` adds roughly twenty minutes. Because the scenarios change the shared QA
environment, run them when nobody else depends on it, and never against mainnet. Do not interrupt a
governance run: the restore lives in a `finally` block that a second Ctrl+C skips. If that happens,
`python3 tools/live-e2e/run.py --mode full --restore` unpauses, puts the zero-fee policy back and
re-enables every adapter the API lists as active, then exits. Engine replacement is not automated: it
needs a new Engine deployment and belongs to the release runbook.

Reports go to `deployments/live-e2e/report-<mode>-<time>.json` (git-ignored) with every quote,
prepared transaction, receipt, projection, governance transaction and check.

API calls retry transport errors (TLS EOF, reset) and 429/502/503/504 with backoff. Every retry is printed
as a `RETRY` line and kept under `apiRetries` with its reason, attempt, delay since the first send, the
`X-Request-ID` of the failed attempt and any `req-cost-time` / `x-envoy-upstream-service-time` header, so a
delay can be located on the API side. A prepare that retries hold past its quote's expiry gets a 409/404
from the API by design; the case is then re-quoted once, and a second such delay is reported as `ERROR`,
not as an API failure. The exit status is
non-zero on any `FAIL` or `ERROR`; `WARN`, `SKIP` and accepted `NO_ROUTE` do not fail the run.

## Automation

`.github/workflows/live-e2e.yml` runs `dry` every two hours and `full` once a day, and can be
dispatched with a mode, a case list and a governance selection (never scheduled). It needs the
repository secret `LIVE_E2E_PRIVATE_KEY` (Sepolia test signer only), optionally the variables
`LIVE_E2E_API` / `LIVE_E2E_RPC`, and `LIVE_E2E_GOVERNANCE_SAFE` for governance runs, since the deploy
profile is not checked in. The report is uploaded as a workflow artifact.
