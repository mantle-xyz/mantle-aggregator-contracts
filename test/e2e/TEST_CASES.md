# Deployment-to-settlement E2E test cases

This catalog specifies executable acceptance cases and their evidence. All 105 current cases execute against real pools on an owned local Mantle fork. It also records unimplemented acceptance cases separately so a pass cannot be mistaken for complete production release acceptance.

## Test baseline and common prerequisites

- Chain ID: 5000. Fork block: 101698859. Block hash: `0x2035f8847d6ee5979f8bd9b282137a07ba4e4b2bda85bdbc97609188d0465d7f`.
- Use Foundry 1.8.5, locally installed Solidity 0.8.28, optimizer 200, via-IR, Prague EVM, Python 3.9+, Task, yq v4, jq and Git. Archive RPC access must resolve the pinned historical state. No project `.env` is accepted.
- Run the official governance, registry, adapter, Router deployment and verification tasks in an isolated temporary workspace. Test-only two-owner role wallets exercise approval and execution; they are not production Safe contracts.
- Schedule bootstrap, prove an early mined execution is rejected, advance local time, execute the same checked plan, verify deployment, then activate through the operator wallet.
- Real WMNT wraps and real funding swaps acquire tokens. Historical Router/Engine balances are seeded by real transfers (17/23 base units per token). External pool code, storage and balances are not patched. Local native funding and time advancement are synthetic.
- Each case starts from a snapshot AFTER deployment, bootstrap, funding trades and dust seeding. This is not the untouched historical state. Snapshot restoration isolates cases; recovery and multi-user steps within one case share state.
- Unless stated otherwise, fee is the bootstrap policy; native value is exactly amountIn for native input and zero for ERC20 input. ERC20 approval is exact; nonzero approval is cleared before regranting.
- Preparation simulates the whole swap, requires positive net output, sets minimum to max(1, floor(simulatedNet * 9900 / 10000)), and sets deadline seven days ahead. Saved requests are then submitted as separate mined transactions.
- MNT and WMNT use 18 decimals; USDC and USDT use 6. Base-unit values in fixtures and reports are authoritative.

## Shared pass/fail assertions

Every successful swap must satisfy all of the following, not only a successful receipt:

1. The mined sender, destination, calldata, native value, chain ID, nonce and transaction hash match the submitted request. Receipt identity/status and block metadata agree with the mined transaction. Its block contains the transaction at the recorded index; nonce advances once. This is a consistency check against the owned RPC, not an independent consensus proof.
2. Exactly one Router `SwapSettled` event exists. Indexed and encoded route hash, payer, recipient, boundary tokens, input, policy hash and execution version match the request.
3. `HopExecuted` events reconstruct a slot ledger: frozen allocation, remaining input, actual intermediate output, merge membership and selected adapters are checked. Final gross equals the terminal slot output.
4. Fee = floor(gross * policyBps / 10000), net = gross - fee, and net >= user minimum. Actual payer, recipient and treasury balances reconcile with those values. Native gas cost = receipt gasUsed * effectiveGasPrice is separately debited.
5. Router/Engine historical dust, the other user, unrelated token balances and observed allowances remain unchanged unless the ledger explicitly accounts for the movement. Engine-to-pool allowances return to their observed pre-swap values.
6. Used pools' token movements agree with hop input/output; unused pools' observed state remains unchanged. Pool snapshots cover token balances and reserves or V3 slot0, not every storage slot or tick.
7. For supported single-hop multi-candidate JIT fixtures, same-state independent candidate quotes determine the expected winner. This is independent of the Engine's selection, but uses the same production quoter implementations; common quoter defects can remain invisible.
8. Router `executionActive()` returns zero after the transaction.

Every expected failed swap must be mined with status 0, have the intended error, emit no retained logs, preserve all observed balances/allowances/pool state except payer transaction gas, and leave execution inactive. Native value rolls back; gas and nonce do not. Each rejection case also executes a successful recovery without resetting the scenario snapshot.

Error depth is explicit below: seven original rejection cases check selectors only (even when an error has arguments); eight later cases compare full expected revert data. A selector-only success is not proof that error arguments are correct.

## Running and locating evidence

```bash
task CheckE2E
task CheckE2E -- --list
task CheckE2E -- --scenario split-merge
```

Replace `split-merge` with any exact scenario ID below. A single-case report has `completeSuite: false` and cannot satisfy the full-suite gate. Each run writes `deployments/e2e/<run-id>/report.json` plus saved preparation, deployment and batch files. Select the evidence by scenario AND transaction hash: snapshot branches can reuse transaction hashes.

The `<id>-prepared.json` file records the original prepared request before the scenario mutation. The actual submitted request/route are in `report.swaps`; the actual transaction is in `report.transactions`. Never use the prepared file alone to infer the mutated submission or the recovery request.

## Executable cases

All cases inherit the prerequisites and shared assertions above. Each run's report records actual outcomes; dated local assessments may be retained under `docs/`.

### E2E-01: `native-input`

**Risk:** Native funding must be wrapped and spent once, with no use of historical Router or Engine dust.

**Procedure:** Prepare 1 MNT -> USDC through Moe Classic; submit the exact input as transaction value without ERC20 approval.

**Expected:** One successful swap. Payer MNT decreases by input plus transaction gas; recipient USDC increases by net; the pool receives WMNT. No retained native value or historical-token loss.

**Evidence:** `native-input-prepared.json`; `report.scenarios[id=native-input]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-02: `erc20-input`

**Risk:** ERC20 collection and allowance consumption must agree with the actual pool payment.

**Procedure:** Approve exactly 1 WMNT; prepare and execute WMNT -> USDC through Agni with zero transaction value.

**Expected:** One successful swap. Exactly 1 WMNT is debited; the exact input approval is exhausted; recipient receives net USDC. Engine-to-pool allowances and unrelated balances stay at their pre-swap values.

**Evidence:** `erc20-input-prepared.json`; `report.scenarios[id=erc20-input]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-03: `native-output`

**Risk:** Wrapping at the boundary must not change the user's chosen output asset.

**Procedure:** Approve 1 USDC; prepare USDC -> WMNT through Agni with native output enabled; execute to the distinct recipient.

**Expected:** One successful swap. Recipient gains native MNT, not WMNT. Pool WMNT debit equals gross; payer gas is accounted separately; Router and Engine retain no transaction proceeds.

**Evidence:** `native-output-prepared.json`; `report.scenarios[id=native-output]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-04: `multihop`

**Risk:** The next hop must consume actual intermediate proceeds, without substituting the original input or a quoted amount.

**Procedure:** Approve 1 USDC; execute Agni USDC -> WMNT followed by Moe LB WMNT -> USDT.

**Expected:** Two hop events in one successful swap. Hop 2 input equals hop 1 output; terminal gross is USDT; both pool token deltas match the hop ledger; intermediary dust remains unchanged.

**Evidence:** `multihop-prepared.json`; `report.scenarios[id=multihop]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-05: `split-merge`

**Risk:** Fractional allocation, rounding and merge accounting must not double-spend or strand inputs.

**Procedure:** Approve 1.000003 USDC (1000003 units). Allocate 3750 bps to Agni and the remainder to Moe Classic, both USDC -> WMNT. Merge both resulting WMNT slots and execute Moe LB -> USDT.

**Expected:** Three hop events. The frozen-base first input is floor(1000003 * 3750 / 10000) = 375001 units; remainder is 625002. Final-hop input equals the sum of actual branch outputs, not a quote or a repeated source balance. All three pool deltas and final settlement match.

**Evidence:** `split-merge-prepared.json`; `report.scenarios[id=split-merge]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-06: `jit-competition`

**Risk:** JIT selection must choose the best executable quoted candidate under the configured threshold.

**Procedure:** Approve 1 USDC. Independently quote Moe Classic, Agni, Fluxion and FusionX from the same pre-swap state, then execute one USDC -> WMNT JIT hop with threshold 0.

**Expected:** One successful hop. Its candidate index equals the independently computed winning index; its adapter ID belongs to that candidate. Only the selected pool changes. This fixture does not explicitly force equal quotes or a nonzero improvement threshold.

**Evidence:** `jit-competition-prepared.json`; `report.scenarios[id=jit-competition]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-07: `roundtrip`

**Risk:** Identical boundary tokens must not confuse input debits, terminal proceeds, or historical dust.

**Procedure:** Approve 1 USDC; execute Agni USDC -> WMNT then Moe Classic WMNT -> USDC to the distinct recipient.

**Expected:** Two hops and one settlement. Payer loses exactly the input USDC; recipient receives terminal USDC net; actual WMNT output feeds hop 2. Historical USDC in Router/Engine is not counted as output.

**Evidence:** `roundtrip-prepared.json`; `report.scenarios[id=roundtrip]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-08: `fee-native-output`

**Risk:** Fees and native payment must use the correct gross, fee asset and rounding.

**Procedure:** Use the official fee-policy preparation/verification flow to register and activate 25 bps through delayed governance. Approve 1 USDC and execute Agni -> native MNT.

**Expected:** Treasury WMNT increases by floor(gross * 25 / 10000); recipient MNT increases by gross minus fee. Settlement binds the active policy and WMNT fee token. Fee transfer and native payment both reconcile with actual balances.

**Evidence:** `fee-native-output-prepared.json`; `report.scenarios[id=fee-native-output]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-09: `minimum-output`

**Risk:** A route that executes pools but misses the user minimum must atomically revert.

**Procedure:** Prepare the 1 USDC multihop route. Replace minAmountOut with 2**256 - 1; mine the swap. Then prepare a fresh normal-minimum request and execute in the same scenario.

**Expected:** First swap status 0 with MinOutNotMet(uint256,uint256), checked by selector. All observed token/native/allowance/pool changes roll back except payer gas and nonce. Fresh request succeeds without restoring the scenario snapshot between the two swaps.

**Evidence:** `minimum-output-prepared.json`; `report.scenarios[id=minimum-output]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-10: `expired`

**Risk:** Time passing after preparation must invalidate the prepared deadline.

**Procedure:** Prepare 1 WMNT -> USDC through Agni; advance the local timestamp beyond the prepared seven-day deadline; mine the original request; prepare and execute a fresh request.

**Expected:** Original swap fails with DeadlineExpired() selector and rollback; the later request succeeds with a renewed deadline. Exact deadline equality is not exercised.

**Evidence:** `expired-prepared.json`; `report.scenarios[id=expired]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-11: `paused`

**Risk:** An emergency pause after simulation must stop entry, and authorized recovery must work.

**Procedure:** Prepare 1 WMNT -> USDC. Guardian pauses Router; submit the saved request; operator role wallet resumes Router; prepare and execute again.

**Expected:** Paused entry fails with EntryPaused() selector and rollback. The resumed request succeeds. This is an authorized pause/resume lifecycle, not a complete unauthorized-role attack matrix.

**Evidence:** `paused-prepared.json`; `report.scenarios[id=paused]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-12: `adapter-disabled`

**Risk:** A prepared route must not bypass an emergency adapter disable.

**Procedure:** Prepare Agni 1 WMNT -> USDC. Registry guardian disables adapter 3; submit the request; delayed governance re-enables it; prepare and execute again.

**Expected:** First swap fails with InvalidAdapter(uint16), selector-only. Restored adapter executes successfully. The failed transaction leaves approvals, user funds and observed pool state unchanged except gas/nonce.

**Evidence:** `adapter-disabled-prepared.json`; `report.scenarios[id=adapter-disabled]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-13: `fee-policy-changed`

**Risk:** An old prepared policy binding must not silently adopt newly activated fees.

**Procedure:** Prepare Agni 1 WMNT -> USDC under the original policy. Activate 25 bps through the governed fee batch; submit the old request; prepare and execute under the current policy.

**Expected:** Old request fails with FeePolicyMismatch() selector and rollback. Fresh request succeeds and pays the current policy fee to treasury.

**Evidence:** `fee-policy-changed-prepared.json`; `report.scenarios[id=fee-policy-changed]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-14: `engine-changed`

**Risk:** Execution version binding must invalidate requests prepared for an old Engine.

**Procedure:** Prepare Agni 1 WMNT -> USDC. Pause Router, deploy a new Engine with the release limits, schedule/execute the Engine change through governance, and resume via the operator. Submit the old request, then prepare a fresh one.

**Expected:** Old request fails with ExecutionVersionMismatch(bytes32,bytes32), selector-only. Fresh execution uses the new version; both old and new Engine balances/allowances are observed so historical old-Engine dust cannot be spent.

**Evidence:** `engine-changed-prepared.json`; `report.scenarios[id=engine-changed]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-15: `price-moved`

**Risk:** A successful simulation must not allow settlement below the saved minimum after real reserve movement.

**Procedure:** Prepare a 1 MNT Moe Classic request. Fund a second local test account and execute a competing same-direction trade sized at 20% of the Classic WMNT reserve. Submit the original request; then refresh the quote/minimum and execute.

**Expected:** Competitor succeeds; stale request fails with MinOutNotMet(uint256,uint256) selector; fresh request succeeds. The failed request rolls back to the already-moved market state, not to the pre-competitor state.

**Evidence:** `price-moved-prepared.json`; `report.scenarios[id=price-moved]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-16: `sequential-users`

**Risk:** Execution state, allowances and balances must remain isolated across multiple users and transactions.

**Procedure:** Keep one scenario state and perform three Agni 1 WMNT -> USDC swaps in order: user A, user B, user A. Each prepares against the current pool state and grants its own exact approval.

**Expected:** All three settle successfully. Both users are included in every accounting snapshot; only the current payer spends input/gas. executionActive() is zero after each swap. This tests sequential transactions, not mempool concurrency.

**Evidence:** `sequential-users-prepared.json`; `report.scenarios[id=sequential-users]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-17: `fluxion-fixed`

**Risk:** Fluxion must support actual execution with its canonical factory and payload.

**Procedure:** Approve 1 USDC; execute a fixed Fluxion USDC -> WMNT route.

**Expected:** One successful hop with adapter ID 4. User balances, pool token movement and settlement reconcile; unused pools stay unchanged.

**Evidence:** `fluxion-fixed-prepared.json`; `report.scenarios[id=fluxion-fixed]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-18: `oku-fixed`

**Risk:** Oku quotation and execution must agree for the selected direction and trade size.

**Procedure:** Approve 1 USDC; execute a fixed Oku USDC -> WMNT route.

**Expected:** One successful hop with adapter ID 5 and full input accounting. This establishes this size/direction at the pinned baseline, not arbitrary Oku liquidity depth.

**Evidence:** `oku-fixed-prepared.json`; `report.scenarios[id=oku-fixed]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-19: `fusionx-fixed`

**Risk:** FusionX must support actual execution with its canonical factory and payload.

**Procedure:** Approve 1 USDC; execute a fixed FusionX USDC -> WMNT route.

**Expected:** One successful hop with adapter ID 6; actual input/output pool changes and user settlement reconcile.

**Evidence:** `fusionx-fixed-prepared.json`; `report.scenarios[id=fusionx-fixed]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-20: `lb-reverse`

**Risk:** LB reverse direction must work with a real USDT allowance and balance.

**Procedure:** Approve 1 USDT (1000000 units); execute fixed Moe LB USDT -> WMNT.

**Expected:** One successful hop with adapter ID 2. Exact USDT input is spent, WMNT output is delivered, and no USDT or WMNT dust is borrowed from Router/Engine.

**Evidence:** `lb-reverse-prepared.json`; `report.scenarios[id=lb-reverse]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-21: `fluxion-reverse`

**Risk:** Fluxion must also handle the opposite token direction.

**Procedure:** Approve 0.001 WMNT (10**15 units); execute Fluxion WMNT -> USDC.

**Expected:** One successful adapter-4 hop; output is positive and meets the saved minimum; pool/input/output accounting reconciles.

**Evidence:** `fluxion-reverse-prepared.json`; `report.scenarios[id=fluxion-reverse]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-22: `oku-reverse`

**Risk:** Oku reverse execution must succeed within the pinned pool's shallow WMNT-side depth.

**Procedure:** Approve 0.001 WMNT (10**15 units); execute Oku WMNT -> USDC.

**Expected:** One successful adapter-5 hop with full input accounting. The separate optional-unavailable case uses 1 WMNT and exercises an unavailable quote; the small-size success must not be reported as large-size support.

**Evidence:** `oku-reverse-prepared.json`; `report.scenarios[id=oku-reverse]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-23: `fusionx-reverse`

**Risk:** FusionX must also handle the opposite token direction.

**Procedure:** Approve 0.001 WMNT (10**15 units); execute FusionX WMNT -> USDC.

**Expected:** One successful adapter-6 hop; positive minimum-compliant USDC output and exact WMNT debit are independently reconciled.

**Evidence:** `fusionx-reverse-prepared.json`; `report.scenarios[id=fusionx-reverse]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-24: `insufficient-allowance`

**Risk:** Revocation after preparation must fail specifically because of allowance, without consuming funds.

**Procedure:** Prepare Agni 1 USDC -> WMNT with sufficient balance. Reset and grant only 999999 units allowance; submit the original 1000000-unit request. Restore exact approval during fresh preparation and execute.

**Expected:** First swap fails with exact Error("ERC20: transfer amount exceeds allowance") bytes from the pinned USDC implementation. Approval and observed state remain at their immediately pre-swap values; recovery succeeds.

**Evidence:** `insufficient-allowance-prepared.json`; `report.scenarios[id=insufficient-allowance]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-25: `insufficient-balance`

**Risk:** Spending funds after preparation must fail specifically because of balance, even with full allowance.

**Procedure:** Prepare Agni 1 USDC -> WMNT. Transfer real USDC to user B until user A holds 999999 units, retaining 1000000-unit approval. Submit; transfer the moved funds back; reprepare and execute.

**Expected:** First swap fails with exact Error("ERC20: transfer amount exceeds balance") bytes. The prior transfer remains effective; only the failed swap rolls back. Restoring funds allows successful execution.

**Evidence:** `insufficient-balance-prepared.json`; `report.scenarios[id=insufficient-balance]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-26: `native-value-mismatch`

**Risk:** An excess native transaction value must be rejected and refunded by reversion.

**Procedure:** Prepare Moe Classic 1 MNT -> USDC; submit amountIn + 1 wei as value; then prepare and execute with the correct value.

**Expected:** First swap fails with exact InvalidNativeValue() data; full transferred value is reverted, while gas and nonce are consumed. Correct-value recovery succeeds. Underpayment is not explicitly exercised here.

**Evidence:** `native-value-mismatch-prepared.json`; `report.scenarios[id=native-value-mismatch]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-27: `erc20-unexpected-value`

**Risk:** An ERC20-funded request must reject unexpected native payment.

**Procedure:** Prepare Agni 1 USDC -> WMNT with exact allowance. Submit 1 wei native value instead of zero; then prepare and execute with zero.

**Expected:** First swap fails with exact InvalidNativeValue() data. Native value and ERC20 business state roll back; payer still pays gas. Zero-value recovery succeeds.

**Evidence:** `erc20-unexpected-value-prepared.json`; `report.scenarios[id=erc20-unexpected-value]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-28: `fee-policy-disabled`

**Risk:** A bound policy disabled after preparation must become unusable immediately.

**Procedure:** Prepare Agni 1 WMNT -> USDC. Guardian disables the bound fee policy; submit; delayed governance re-enables the policy; prepare and execute again.

**Expected:** Exact FeePolicyUnavailable(boundPolicyHash) bytes are required. Failed swap has no observed business-state effects; authorized restoration allows recovery.

**Evidence:** `fee-policy-disabled-prepared.json`; `report.scenarios[id=fee-policy-disabled]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-29: `rejecting-native-recipient`

**Risk:** Rejection at final native payment must revert earlier swap, wrapped fee transfer and unwrap together.

**Procedure:** Activate 25 bps by delayed governance; prepare Agni 1 USDC -> native MNT. Replace recipient with E2ERejectNative and submit. Then prepare a fresh request to the normal recipient and execute.

**Expected:** First swap fails with exact NativePaymentFailed() bytes. Treasury fee, recipient value, input allowance, token balances and observed pool state all roll back; only gas/nonce persist. Normal-recipient recovery succeeds and pays the fee.

**Evidence:** `rejecting-native-recipient-prepared.json`; `report.scenarios[id=rejecting-native-recipient]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-30: `malformed-route`

**Risk:** Decoder rejection must not leave input funding or allowance consumption behind.

**Procedure:** Prepare Agni 1 WMNT -> USDC and append one zero byte to the packed route; submit. Prepare an unmodified route and execute again.

**Expected:** Exact MalformedRoute(originalRouteByteLength) is required (63 for this fixture). The failed swap restores observed business state; valid-route recovery succeeds. This fixture covers trailing bytes, not every malformed field.

**Evidence:** `malformed-route-prepared.json`; `report.scenarios[id=malformed-route]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-31: `jit-baseline-unavailable`

**Risk:** A failed mandatory baseline quote must revert even if the user accepts a zero minimum.

**Procedure:** Prepare a native-funded Moe LB JIT route at 1 MNT. Change amountIn to 1 wei and minAmountOut to zero; submit. Prepare the original-size request again and execute.

**Expected:** Exact QuoteFailed(0,2) is required: instruction 0, LB adapter 2. Failed input value is reverted; normal-size recovery succeeds. This is not a successful zero-output test.

**Evidence:** `jit-baseline-unavailable-prepared.json`; `report.scenarios[id=jit-baseline-unavailable]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-32: `jit-optional-unavailable`

**Risk:** An unavailable optional quote must not prevent a valid baseline from executing.

**Procedure:** Approve 1 WMNT; independently quote Agni baseline and Oku optional candidate for WMNT -> USDC with threshold 0, then execute the JIT route.

**Expected:** Independently observed unavailable-candidate set must be exactly {oku}; Agni baseline remains available and wins. Swap succeeds, Oku pool remains unchanged. The optional quote check requires an execution revert but does not validate its precise revert bytes.

**Evidence:** `jit-optional-unavailable-prepared.json`; `report.scenarios[id=jit-optional-unavailable]`; corresponding `swaps` and `transactions` entries, including receipts, before/after state, quote comparisons or failure trace as applicable.

### E2E-33: `shared-pool-split`

**Risk:** Separate branches using the same pool must reconcile as two real stateful swaps, not independent executions against a reset market.

**Procedure:** Approve 1 USDC. Spend 375000 units through Agni, then the 625000-unit remainder through the same canonical Agni pool. Merge both actual WMNT outputs and swap through Moe LB to USDT.

**Expected:** Three hops settle once. Both Agni movements are retained in the independent ledger and accumulated against the same pool balance; the LB input equals their actual output sum. Unused pools and historical dust remain unchanged. No snapshot restoration occurs between the branches. The test checks actual balances/events, not an independent V3 pricing implementation.

**Evidence:** `shared-pool-split-prepared.json`; matching scenario, swap, receipt and before/after observations in `report.json`.

### E2E-34: `shared-pool-split-reversed`

**Risk:** Shared-pool correctness must not depend on which branch amount executes first.

**Procedure:** Repeat the preceding topology from a fresh scenario baseline, with 625000 USDC units first and the remaining 375000 second. Both branches use Agni, followed by merged Moe LB execution.

**Expected:** The independent ledger checks this changed order and exact allocation. Both real swaps and their combined pool deltas reconcile. No assumption requires the final output to equal the opposite order; fees and rounding can change it.

**Evidence:** `shared-pool-split-reversed-prepared.json`; corresponding three hop events and balance snapshots.

### E2E-35: `merge-then-split`

**Risk:** Splitting a merged slot must use its frozen actual base; multiple terminal outputs must be summed before applying fees once.

**Procedure:** Activate 25 bps through the governed fee-policy batch. Split 1.000003 USDC into 375001 units via Agni and 625002 via Moe Classic. Merge their WMNT outputs into slot 3. Spend floor(mergedBase * 4000 / 10000) through Moe LB, then spend the remainder through the same LB pool, producing two terminal USDT slots.

**Expected:** Four hops. The second LB input is mergedBase minus the first allocation. Terminal gross equals the sum of both actual USDT outputs; fee equals floor(totalGross * 25 / 10000), charged once, and recipient net equals gross minus fee. Router/Engine dust and allowances reconcile.

**Evidence:** `merge-then-split-prepared.json`, `merge-then-split-fee-policy.json`, four hop events, settlement and all observed balances.

### E2E-36: `jit-equal-quotes`

**Risk:** An equal quote must retain the baseline candidate index.

**Procedure:** Approve 1 USDC for a one-hop USDC -> WMNT JIT route containing Agni twice, with threshold 0. Independently quote both entries before submission.

**Expected:** Both quotes must actually be equal and available; candidate index 0 must execute. Identical canonical source entries intentionally force a tie. This does not prove tie behavior across two distinct pools that happen to return equal values.

**Evidence:** `expectedJitCondition: tie`, both independent quotes, recorded `jitCondition`, selected HopExecuted candidate index and settlement accounting.

### E2E-37: `jit-threshold-blocked`

**Risk:** A better optional quote must not trigger a switch below the required improvement threshold.

**Procedure:** Use Agni as baseline and Moe Classic as optional candidate for 1 USDC -> WMNT, with threshold 2000 bps.

**Expected:** Independent quotes must show a strictly better optional quote that is still below the threshold. If that market condition is absent, the scenario fails rather than silently passing. Candidate 0 executes and only the baseline pool changes.

**Evidence:** `expectedJitCondition: threshold-blocked`, the quote comparison, route threshold, chosen index and pool snapshots.

### E2E-38: `jit-threshold-met`

**Risk:** A candidate that clears a nonzero improvement threshold should be selected.

**Procedure:** Repeat the same baseline/candidate pair and input with threshold 500 bps from the isolated scenario baseline.

**Expected:** The optional quote must be strictly better and satisfy the threshold; candidate 1 executes. The winner is independently recomputed, and actual balances reconcile with the selected pool. Exact one-unit threshold equality remains a separate RPC E2E case, although the Python and Solidity boundary logic have unit tests.

**Evidence:** `expectedJitCondition: threshold-met`, independent quotes, route threshold, candidate index and receipt/accounting evidence.

### E2E-39: `fee-minimum-rate`

**Procedure:** Activate 1 bps with the official delayed fee batch; approve 1 WMNT and execute Agni WMNT -> USDC.

**Expected:** The active rate must be exactly 1 bps and fee must be positive. Treasury receives floor(gross / 10000); recipient receives net. A zero-fee trade cannot satisfy this case.

**Evidence:** `fee-minimum-rate-prepared.json`, the actual submitted request, `expectations`, `minedTimestamp`, settlement or exact revert data, and before/after accounting in `report.json`. Governed cases also retain their fee-policy batch.

### E2E-40: `fee-maximum-rate`

**Procedure:** Activate 9999 bps through governance; approve 1 WMNT and execute Agni WMNT -> USDC.

**Expected:** The active rate must be exactly 9999 bps, fee must be positive, and the remaining net must be positive and meet the prepared minimum. The complete gross, fee and net reconcile.

**Evidence:** `fee-maximum-rate-prepared.json`, the actual submitted request, `expectations`, `minedTimestamp`, settlement or exact revert data, and before/after accounting in `report.json`. Governed cases also retain their fee-policy batch.

### E2E-41: `fee-rounds-to-zero`

**Procedure:** Activate 1 bps; trade 0.0001 WMNT (10**14 units) through Agni to USDC.

**Expected:** The fee rate and gross must both be positive, but floor(gross / 10000) must be zero. Treasury receives no USDC and recipient receives the entire gross. A zero-rate policy cannot satisfy this witness.

**Evidence:** `fee-rounds-to-zero-prepared.json`, the actual submitted request, `expectations`, `minedTimestamp`, settlement or exact revert data, and before/after accounting in `report.json`. Governed cases also retain their fee-policy batch.

### E2E-42: `minimum-exact-net`

**Procedure:** Activate 25 bps, prepare 1 WMNT -> USDC, then set minAmountOut to the exact simulated net rather than the usual 99% minimum.

**Expected:** The transaction succeeds and actual net equals the submitted minimum exactly. Fees and all balances reconcile. The case fails if it merely executes above a looser minimum.

**Evidence:** `minimum-exact-net-prepared.json`, the actual submitted request, `expectations`, `minedTimestamp`, settlement or exact revert data, and before/after accounting in `report.json`. Governed cases also retain their fee-policy batch.

### E2E-43: `minimum-one-above-net`

**Procedure:** Activate 25 bps and prepare the same route; set minAmountOut to simulatedNet + 1, submit, then prepare a fresh normal-minimum request without resetting the case snapshot.

**Expected:** The first transaction reverts with the complete MinOutNotMet(simulatedNet, simulatedNet + 1) payload, preserving observed business state except gas. The recovery succeeds under the same fee policy.

**Evidence:** `minimum-one-above-net-prepared.json`, the actual submitted request, `expectations`, `minedTimestamp`, settlement or exact revert data, and before/after accounting in `report.json`. Governed cases also retain their fee-policy batch.

### E2E-44: `deadline-equality`

**Procedure:** Prepare 1 WMNT -> USDC; set the next local block timestamp to the request deadline, then submit directly without mining an intermediate block.

**Expected:** The actual receipt block timestamp must equal the deadline and the transaction must succeed. An earlier mined transaction is not accepted as boundary coverage.

**Evidence:** `deadline-equality-prepared.json`, the actual submitted request, `expectations`, `minedTimestamp`, settlement or exact revert data, and before/after accounting in `report.json`. Governed cases also retain their fee-policy batch.

### E2E-45: `deadline-one-second-late`

**Procedure:** Prepare 1 WMNT -> USDC; set the next block timestamp to deadline + 1 and submit directly. Then prepare and execute a fresh request.

**Expected:** The actual receipt block timestamp must be exactly deadline + 1. The first transaction returns exact DeadlineExpired() data with rollback; the fresh-deadline request succeeds.

**Evidence:** `deadline-one-second-late-prepared.json`, the actual submitted request, `expectations`, `minedTimestamp`, settlement or exact revert data, and before/after accounting in `report.json`. Governed cases also retain their fee-policy batch.

### E2E-46: `jit-two-hop-roundtrip`

**Procedure:** Prepare 1 USDC -> WMNT -> USDC with JIT at both hops. Candidates are Agni/Classic/FusionX on the first hop, Classic/Agni/FusionX on the second, with zero improvement thresholds. On a separate snapshot branch, independently quote each candidate, select a winner, mine that fixed swap to the payer, and use its actual output for the next hop. Restore the base block, nonce and observed state before submitting the complete JIT transaction.

**Expected:** Every hop's candidate index/adapter ID, exact input and output match the sequential reference; the second hop sees the market state after the first real swap. The original input must not be reused as the later quote amount. Full terminal accounting and dust/allowance checks pass.

**Evidence:** Main swap `sequentialOracle`, matching `referenceBranches` with real receipts and their individual accounting assertions, restored-state flag, and main receipt hop events. Reference transactions are counted separately.

### E2E-47: `jit-three-hop-shared-pools`

**Procedure:** Execute USDC -> WMNT -> USDC -> WMNT with three JIT hops, each considering Agni, Classic and FusionX in the fixture order. Thresholds are 0/0/500 bps. All hops use canonical pools for the same token pair, so previously touched liquidity is revisited.

**Expected:** The third hop uses the second hop's actual output and the latest prefix pool state. All three winners and amounts match sequential fixed execution from the same base snapshot. This is a linear ERC20, zero-fee fixture, not arbitrary graph or multi-hop fee-oracle support.

**Evidence:** Three independently quoted reference rows and mined fixed swaps; three matching main hop events and consolidated accounting.

### E2E-48: `jit-two-hop-thresholds`

**Procedure:** Repeat the two-hop roundtrip with 2000 bps and 500 bps thresholds. Recompute every winner independently at its own input amount and state.

**Expected:** Per-hop selection applies each threshold to its own baseline, preserving tie order. Exact outputs and pool movements match the sequential reference. This test computes the expected winner rather than asserting a hard-coded venue; broad quote conditions are already separately witnessed by E2E-37/38.

**Evidence:** Thresholds in the fixture, independent per-hop quotes, winner indices, reference receipts and main execution receipts.

### E2E-49: `jit-winner-execution-failure`

**Procedure:** After the normal six-adapter bootstrap, register test-only adapter 7 through actual delayed governance. It shares the real Classic quoter and pool, while its test executor can revert after a successful pool swap. Prepare a USDC -> WMNT route with Agni baseline and the test Classic candidate. With the fixture disarmed, independently quote and execute the winning fixed reference. Restore state, arm the separate control, then submit the JIT route. Disarm and reprepare/reexecute in the same scenario after failure.

**Expected:** The optional test candidate must independently win. The transaction must return exact `ExecutorFailed(0,1,7)` and roll back all observed business state except gas/nonce. Its trace must show the expected quotes returning the independently observed values, the selected executor completing a real pool swap before throwing `InjectedExecutionFailure()`, and no alternative swap dispatch. Normal V3 callbacks are distinguished by selector and are not treated as fallback swaps. Recovery succeeds.

**Evidence:** Test-adapter governance registration, control transactions, reference branch, exact revert bytes, full call trace, observed rollback and recovery receipt. This is controlled post-swap fault injection, not a reproduced spontaneous production-pool failure.

### E2E-50: `jit-later-winner-execution-failure`

**Procedure:** Prepare 1 WMNT -> USDC through fixed Agni, followed by JIT USDC -> WMNT with Agni baseline and the test Classic candidate. Independently execute/quote the prefix and winning second hop on a restored reference branch, then arm and submit. Disarm and recover without resetting the case snapshot.

**Expected:** Exact `ExecutorFailed(1,1,7)`. The trace must show the first executor completed, second-hop quotes used the first actual USDC output, and the selected test executor's real pool swap completed before the injected failure. No fallback dispatch is allowed. The first pool swap, second pool swap, user funding and approval consumption all roll back. Recovery executes both hops successfully.

**Evidence:** Two reference rows and fixed receipts, actual failed-transaction quote/executor call sequence, exact error, state snapshots and successful recovery.

## E2E-51 — Zero instruction count (`resource-instructions-zero`)

**Procedure and expected result:** The table ends after tokens/slots with count zero. Exact MalformedRoute(3), rollback and recovery.

**Evidence:** Mined transaction identity and gas limit, exact submitted bytes, pre/post accounting, complete error data for rejection, and same-case successful recovery where applicable. Resource counts are independently read from packed bytes and checked against the live Engine getter. Gas cases retain the failed call trace and expected quote prefix.

## E2E-52 — 32 instructions (`resource-instructions-max`)

**Procedure and expected result:** 32 nonzero split swaps use the real Classic pool. The independent ledger checks every frozen-base allocation, final remainder and summed WMNT output.

**Evidence:** Mined transaction identity and gas limit, exact submitted bytes, pre/post accounting, complete error data for rejection, and same-case successful recovery where applicable. Resource counts are independently read from packed bytes and checked against the live Engine getter. Gas cases retain the failed call trace and expected quote prefix.

## E2E-53 — 33 instructions (`resource-instructions-over`)

**Procedure and expected result:** A complete encoded 33-swap recipe exceeds the live limit of 32. Exact ResourceLimit(), rollback and recovery with 32 instructions.

**Evidence:** Mined transaction identity and gas limit, exact submitted bytes, pre/post accounting, complete error data for rejection, and same-case successful recovery where applicable. Resource counts are independently read from packed bytes and checked against the live Engine getter. Gas cases retain the failed call trace and expected quote prefix.

## E2E-54 — Zero optional candidates (`resource-candidates-zero`)

**Procedure and expected result:** One JIT baseline and no optional candidate is legal. The trace must contain the successful baseline quote and settlement must reconcile.

**Evidence:** Mined transaction identity and gas limit, exact submitted bytes, pre/post accounting, complete error data for rejection, and same-case successful recovery where applicable. Resource counts are independently read from packed bytes and checked against the live Engine getter. Gas cases retain the failed call trace and expected quote prefix.

## E2E-55 — 8 optional candidates (`resource-candidates-max`)

**Procedure and expected result:** Nine identical Classic sources force a tie and candidate zero wins. All nine successful quote calls must occur in order with the exact input; no silently omitted candidate can pass.

**Evidence:** Mined transaction identity and gas limit, exact submitted bytes, pre/post accounting, complete error data for rejection, and same-case successful recovery where applicable. Resource counts are independently read from packed bytes and checked against the live Engine getter. Gas cases retain the failed call trace and expected quote prefix.

## E2E-56 — 9 optional candidates (`resource-candidates-over`)

**Procedure and expected result:** A complete JIT payload with baseline plus nine optional candidates exceeds the live limit of eight. Exact ResourceLimit(), rollback and eight-candidate recovery.

**Evidence:** Mined transaction identity and gas limit, exact submitted bytes, pre/post accounting, complete error data for rejection, and same-case successful recovery where applicable. Resource counts are independently read from packed bytes and checked against the live Engine getter. Gas cases retain the failed call trace and expected quote prefix.

## E2E-57 — Zero merge members (`resource-merge-zero`)

**Procedure and expected result:** Remove all members from a complete four-branch fixture. Exact MalformedRoute at the encoded merge-count byte; rollback and four-member recovery.

**Evidence:** Mined transaction identity and gas limit, exact submitted bytes, pre/post accounting, complete error data for rejection, and same-case successful recovery where applicable. Resource counts are independently read from packed bytes and checked against the live Engine getter. Gas cases retain the failed call trace and expected quote prefix.

## E2E-58 — One merge member (`resource-merge-one`)

**Procedure and expected result:** Retain just one member in the encoded merge. Exact MalformedRoute at the count byte; rollback and four-member recovery.

**Evidence:** Mined transaction identity and gas limit, exact submitted bytes, pre/post accounting, complete error data for rejection, and same-case successful recovery where applicable. Resource counts are independently read from packed bytes and checked against the live Engine getter. Gas cases retain the failed call trace and expected quote prefix.

## E2E-59 — 4 merge members (`resource-merge-max`)

**Procedure and expected result:** Four real USDC-to-WMNT splits feed a four-member merge and real WMNT-to-USDC swap. Actual prior outputs determine the merged input and roundtrip settlement.

**Evidence:** Mined transaction identity and gas limit, exact submitted bytes, pre/post accounting, complete error data for rejection, and same-case successful recovery where applicable. Resource counts are independently read from packed bytes and checked against the live Engine getter. Gas cases retain the failed call trace and expected quote prefix.

## E2E-60 — 5 merge members (`resource-merge-over`)

**Procedure and expected result:** Five real-swap branches are encoded before a five-member merge. The decoder rejects before execution with exact ResourceLimit(); rollback and four-member recovery.

**Evidence:** Mined transaction identity and gas limit, exact submitted bytes, pre/post accounting, complete error data for rejection, and same-case successful recovery where applicable. Resource counts are independently read from packed bytes and checked against the live Engine getter. Gas cases retain the failed call trace and expected quote prefix.

## E2E-61 — 65,536 route bytes (`resource-route-bytes-max`)

**Procedure and expected result:** An amount of 1,000 USDC base units makes the first 1 bps branch resolve to zero. That branch carries 65,462 opaque zero bytes and has no dispatch; the remainder performs a real Classic swap. Exact encoded size, instruction index 1, positive settlement and preserved dust are required.

**Evidence:** Mined transaction identity and gas limit, exact submitted bytes, pre/post accounting, complete error data for rejection, and same-case successful recovery where applicable. Resource counts are independently read from packed bytes and checked against the live Engine getter. Gas cases retain the failed call trace and expected quote prefix.

## E2E-62 — 65,537 route bytes (`resource-route-bytes-over`)

**Procedure and expected result:** Append one byte to the legal maximum fixture. Exact ResourceLimit() must precede any decoder trailing-byte error; rollback and maximum-size recovery.

**Evidence:** Mined transaction identity and gas limit, exact submitted bytes, pre/post accounting, complete error data for rejection, and same-case successful recovery where applicable. Resource counts are independently read from packed bytes and checked against the live Engine getter. Gas cases retain the failed call trace and expected quote prefix.

## E2E-63 — Uncapped baseline evaluation budget (`gas-baseline-budget`)

**Procedure and expected result:** Submit a real Agni-only JIT route with 1,000,000 transaction gas against Agni's registered 20,000,000 quote budget, read from the live Registry. The baseline quote is not capped, so the route must settle. The trace must show exactly one successful Agni quote that was forwarded less than the registered budget. (Before the uncapped baseline, this case required exact InsufficientQuoteGas().)

**Evidence:** Mined transaction identity and gas limit, exact submitted bytes, pre/post accounting, complete error data for rejection, and same-case successful recovery where applicable. Resource counts are independently read from packed bytes and checked against the live Engine getter. Gas cases retain the failed call trace and expected quote prefix.

## E2E-64 — Insufficient optional evaluation budget (`gas-optional-budget`)

**Procedure and expected result:** A Classic baseline precedes optional Agni. At 1,000,000 transaction gas the trace must show the successful exact Classic quote but no Agni quote or swap dispatch. Exact InsufficientQuoteGas(), rollback and normal-budget recovery prove the optional candidate was not silently skipped.

**Evidence:** Mined transaction identity and gas limit, exact submitted bytes, pre/post accounting, complete error data for rejection, and same-case successful recovery where applicable. Resource counts are independently read from packed bytes and checked against the live Engine getter. Gas cases retain the failed call trace and expected quote prefix.

## Child quote gas and adjacent parent budgets

### E2E-65: `child-oog-static-baseline`

**Procedure and expected result:** As the uncapped baseline, a test-only quoter exhausts all gas forwarded by STATICCALL, more than its registered 100,000. Exact InsufficientQuoteGas(), no swap dispatch, full observed rollback, and disarmed real-pool recovery are required.

**Evidence:** Exact mined request/receipt, observed token/native/allowance/pool state, guard reset, complete error data, and call traces where applicable. Child OOG requires gas == gasUsed (the registered budget for an optional candidate, more than it for an uncapped baseline) and the expected CALL/STATICCALL mode; an ordinary revert cannot pass. Adjacent cases retain all bounded search probes, bind them to the unchanged calldata, and require both mined endpoints.

### E2E-66: `child-oog-static-optional`

**Procedure and expected result:** A real Classic baseline quote succeeds before the test quoter exhausts its 100,000 gas STATICCALL budget. The Router must settle through candidate zero, with full accounting. A second disarmed transaction proves the fixture recovers.

**Evidence:** Exact mined request/receipt, observed token/native/allowance/pool state, guard reset, complete error data, and call traces where applicable. Child OOG requires gas == gasUsed (the registered budget for an optional candidate, more than it for an uncapped baseline) and the expected CALL/STATICCALL mode; an ordinary revert cannot pass. Adjacent cases retain all bounded search probes, bind them to the unchanged calldata, and require both mined endpoints.

### E2E-67: `child-oog-mutable-baseline`

**Procedure and expected result:** As the uncapped baseline, the Engine sandbox CALL forwards its remaining gas, more than the registered 100,000, to test adapter 9. Child OOG becomes exact InsufficientQuoteGas() reported by the sandbox, with no dispatch and full rollback. Disarmed recovery quotes and executes the real Classic pool.

**Evidence:** Exact mined request/receipt, observed token/native/allowance/pool state, guard reset, complete error data, and call traces where applicable. Child OOG requires gas == gasUsed (the registered budget for an optional candidate, more than it for an uncapped baseline) and the expected CALL/STATICCALL mode; an ordinary revert cannot pass. Adjacent cases retain all bounded search probes, bind them to the unchanged calldata, and require both mined endpoints.

### E2E-68: `child-oog-mutable-optional`

**Procedure and expected result:** A real Classic baseline precedes the sandbox-mode test candidate. The inner CALL must consume its entire registered budget with an out-of-gas trace error. The optional failure is skipped, baseline settlement succeeds, and the disarmed fixture recovers.

**Evidence:** Exact mined request/receipt, observed token/native/allowance/pool state, guard reset, complete error data, and call traces where applicable. Child OOG requires gas == gasUsed (the registered budget for an optional candidate, more than it for an uncapped baseline) and the expected CALL/STATICCALL mode; an ordinary revert cannot pass. Adjacent cases retain all bounded search probes, bind them to the unchanged calldata, and require both mined endpoints.

### E2E-69: `gas-adjacent-baseline` (retired)

Retired with the uncapped baseline quote. There is no baseline admission threshold left to bracket: below the gas a baseline-only route needs, the transaction may fail inside the quote (InsufficientQuoteGas) or later in execution (plain out of gas), and both revert. The number is kept so later case numbers stay stable.

### E2E-70: `gas-adjacent-optional`

**Procedure and expected result:** Search the same adjacent endpoints for Classic baseline plus optional Agni. The failed mined trace must show the completed Classic quote, no Agni quote and no swap dispatch. The next nonce uses identical calldata and one more gas, and settles with independent winner/accounting checks.

**Evidence:** Exact mined request/receipt, observed token/native/allowance/pool state, guard reset, complete error data, and call traces where applicable. Child OOG requires gas == gasUsed (the registered budget for an optional candidate, more than it for an uncapped baseline) and the expected CALL/STATICCALL mode; an ordinary revert cannot pass. Adjacent cases retain all bounded search probes, bind them to the unchanged calldata, and require both mined endpoints.


## Malformed route and authorization RPC cases

### E2E-71: `route-empty`

**Procedure and expected result:** Submit zero route bytes; expect MalformedRoute(0). The complete revert payload must match. Token/native balances, allowances and observed pool state roll back except payer gas and nonce. The same prepared request and approval then execute the original route successfully, without resetting the scenario snapshot.

### E2E-72: `route-version-only`

**Procedure and expected result:** Submit just version byte 1; expect MalformedRoute(1). The complete revert payload must match. Token/native balances, allowances and observed pool state roll back except payer gas and nonce. The same prepared request and approval then execute the original route successfully, without resetting the scenario snapshot.

### E2E-73: `route-version`

**Procedure and expected result:** Change version to 2; expect UnsupportedFormat(2). The complete revert payload must match. Token/native balances, allowances and observed pool state roll back except payer gas and nonce. The same prepared request and approval then execute the original route successfully, without resetting the scenario snapshot.

### E2E-74: `route-token-index`

**Procedure and expected result:** Set the source token index equal to the token count; expect MalformedRoute(45). The complete revert payload must match. Token/native balances, allowances and observed pool state roll back except payer gas and nonce. The same prepared request and approval then execute the original route successfully, without resetting the scenario snapshot.

### E2E-75: `route-slot-index`

**Procedure and expected result:** Set the first output slot equal to the slot count; expect MalformedRoute(49). The complete revert payload must match. Token/native balances, allowances and observed pool state roll back except payer gas and nonce. The same prepared request and approval then execute the original route successfully, without resetting the scenario snapshot.

### E2E-76: `route-zero-bps`

**Procedure and expected result:** Set BPS amount mode with zero bps; expect MalformedRoute(54). The complete revert payload must match. Token/native balances, allowances and observed pool state roll back except payer gas and nonce. The same prepared request and approval then execute the original route successfully, without resetting the scenario snapshot.

### E2E-77: `route-over-bps`

**Procedure and expected result:** Set BPS amount mode with 10,001 bps; expect MalformedRoute(54). The complete revert payload must match. Token/native balances, allowances and observed pool state roll back except payer gas and nonce. The same prepared request and approval then execute the original route successfully, without resetting the scenario snapshot.

### E2E-78: `route-duplicate-token`

**Procedure and expected result:** Duplicate the input token address in the second token entry; expect InvalidTokenTable(). The complete revert payload must match. Token/native balances, allowances and observed pool state roll back except payer gas and nonce. The same prepared request and approval then execute the original route successfully, without resetting the scenario snapshot.

### E2E-79: `route-duplicate-output`

**Procedure and expected result:** Produce an already-produced slot in the second roundtrip hop; expect InvalidSlot(1). The complete revert payload must match. Token/native balances, allowances and observed pool state roll back except payer gas and nonce. The same prepared request and approval then execute the original route successfully, without resetting the scenario snapshot.

### E2E-80: `route-consumed-slot`

**Procedure and expected result:** Consume slot zero again after the first ALL-input hop closed it; expect InvalidConsumption(0). The complete revert payload must match. Token/native balances, allowances and observed pool state roll back except payer gas and nonce. The same prepared request and approval then execute the original route successfully, without resetting the scenario snapshot.

### E2E-81: `route-duplicate-merge`

**Procedure and expected result:** Duplicate a member in the final merge payload; expect InvalidMerge(). The complete revert payload must match. Token/native balances, allowances and observed pool state roll back except payer gas and nonce. The same prepared request and approval then execute the original route successfully, without resetting the scenario snapshot.

### E2E-82: `route-unclosed-split`

**Procedure and expected result:** Replace the one-hop ALL input with 5,000 bps and leave its remainder unconsumed; expect InvalidConsumption(0). The complete revert payload must match. Token/native balances, allowances and observed pool state roll back except payer gas and nonce. The same prepared request and approval then execute the original route successfully, without resetting the scenario snapshot.

### E2E-83: `route-payload-junk`

**Procedure and expected result:** Extend a one-hop candidate payload with one unused byte and adjust its declared size; expect MalformedRoute(63). This tests a nested payload boundary, not an outer trailing byte. The complete revert payload must match. Token/native balances, allowances and observed pool state roll back except payer gas and nonce. The same prepared request and approval then execute the original route successfully, without resetting the scenario snapshot.

### E2E-84: `route-truncated-payload`

**Procedure and expected result:** Remove the final data byte without changing the declared payload length; expect MalformedRoute(56), where the outer reader starts the missing payload. The complete revert payload must match. Token/native balances, allowances and observed pool state roll back except payer gas and nonce. The same prepared request and approval then execute the original route successfully, without resetting the scenario snapshot.

### E2E-85: `auth-router-outsider`

**Procedure and expected result:** The user attempts pause, resume, role rotation, Engine binding, fee registration, current-fee selection, and fee disable/enable. All eight calls must return exact Unauthorized(). A guardian pause, operator resume and delayed fee change then succeed, followed by a real swap.

**Evidence:** Each rejection retains its exact caller/target/calldata, mined identity, complete error, consumed nonce and gas. Before/after snapshots compare observed funds and allowances, all known adapter records, role/Engine/version/pause/fee getters, both proxy implementation slots and observed role-wallet nonces. Reverted calls retain no logs and leave execution inactive. Authorized state transitions are asserted live; a final swap provides recovery evidence.

### E2E-86: `auth-registry-outsider`

**Procedure and expected result:** The user attempts adapter disable, enable, registration, guardian rotation and UUPS upgrade to the current implementation. All five calls must return exact Unauthorized(). The registry guardian then disables an adapter, delayed governance restores it, and a real swap settles. Authorized implementation replacement remains separate future E2E work.

**Evidence:** Each rejection retains its exact caller/target/calldata, mined identity, complete error, consumed nonce and gas. Before/after snapshots compare observed funds and allowances, all known adapter records, role/Engine/version/pause/fee getters, both proxy implementation slots and observed role-wallet nonces. Reverted calls retain no logs and leave execution inactive. Authorized state transitions are asserted live; a final swap provides recovery evidence.

### E2E-87: `auth-guardian-one-way`

**Procedure and expected result:** The Router guardian can pause but cannot resume; can disable a fee policy but cannot enable it. The registry guardian can disable an adapter but cannot enable it. Three exact Unauthorized() rejections retain the disabled/paused state. The operator and delayed governance perform the permitted recovery and a real swap settles.

**Evidence:** Each rejection retains its exact caller/target/calldata, mined identity, complete error, consumed nonce and gas. Before/after snapshots compare observed funds and allowances, all known adapter records, role/Engine/version/pause/fee getters, both proxy implementation slots and observed role-wallet nonces. Reverted calls retain no logs and leave execution inactive. Authorized state transitions are asserted live; a final swap provides recovery evidence.

### E2E-88: `auth-role-rotation`

**Procedure and expected result:** Delayed governance installs a new test operator wallet and Router guardian. The old guardian cannot pause; the new guardian can. The old operator wallet obtains both owner approvals but its Router resume still returns Unauthorized(); the new operator resumes successfully. Governance rotates the registry guardian; the old guardian cannot disable while the new guardian can. Governance restores the adapter and a real swap settles.

**Evidence:** Each rejection retains its exact caller/target/calldata, mined identity, complete error, consumed nonce and gas. Before/after snapshots compare observed funds and allowances, all known adapter records, role/Engine/version/pause/fee getters, both proxy implementation slots and observed role-wallet nonces. Reverted calls retain no logs and leave execution inactive. Authorized state transitions are asserted live; a final swap provides recovery evidence.


## Compatible UUPS upgrades and cross-role permissions

### E2E-89: `upgrade-router`

**Procedure and expected result:** Pause Router, deploy a compatible test V2, schedule and execute upgradeToAndCall through delayed governance. Verify implementation replacement, V2 initialization/marker, Router revision increment, changed execution version and preserved fee history/roles/Engine/balances. Resume; the old prepared swap must return exact ExecutionVersionMismatch(old,new); a fresh 25 bps Classic swap succeeds.

**Evidence:** Mined identities, exact errors, state snapshots and recovery swaps. Upgrade records separately bind the wallet-to-Timelock-to-proxy call chain, initializer dispatch, Upgraded/Initialized events, raw initialization/extension/packed Router storage, historical policy and known adapter records. Failed calls retain no logs or observed business changes except caller gas/nonce.

### E2E-90: `upgrade-registry`

**Procedure and expected result:** Upgrade Registry to compatible test V2 while Router remains active. Preserve all known adapter identities and the deliberately disabled Oku entry, roles, both fee records and Router execution version. The original prepared request and allowance must still execute a real Classic swap through the upgraded Registry.

**Evidence:** Mined identities, exact errors, state snapshots and recovery swaps. Upgrade records separately bind the wallet-to-Timelock-to-proxy call chain, initializer dispatch, Upgraded/Initialized events, raw initialization/extension/packed Router storage, historical policy and known adapter records. Failed calls retain no logs or observed business changes except caller gas/nonce.

### E2E-91: `upgrade-router-init-revert`

**Procedure and expected result:** Initialize V2 with a controlled failure after writing extension storage. Exact E2EInitializationRejected must atomically restore the implementation, initialization version, extension, Router revision/version and observed business state. The matured timelock operation remains ready and the wallet nonce is unchanged. Schedule a valid recovery upgrade, then reject the stale prepared swap and settle a fresh one.

**Evidence:** Mined identities, exact errors, state snapshots and recovery swaps. Upgrade records separately bind the wallet-to-Timelock-to-proxy call chain, initializer dispatch, Upgraded/Initialized events, raw initialization/extension/packed Router storage, historical policy and known adapter records. Failed calls retain no logs or observed business changes except caller gas/nonce.

### E2E-92: `upgrade-registry-init-revert`

**Procedure and expected result:** A failed Registry V2 initializer rolls back implementation, extension and initialization version plus all observed adapter/configuration state. The failed operation stays ready. A newly scheduled valid upgrade succeeds; the original prepared swap still settles because Registry-only upgrades do not change Router execution version.

**Evidence:** Mined identities, exact errors, state snapshots and recovery swaps. Upgrade records separately bind the wallet-to-Timelock-to-proxy call chain, initializer dispatch, Upgraded/Initialized events, raw initialization/extension/packed Router storage, historical policy and known adapter records. Failed calls retain no logs or observed business changes except caller gas/nonce.

### E2E-93: `upgrade-router-requires-pause`

**Procedure and expected result:** Execute a matured Router upgrade while unpaused: exact UpgradeRequiresPause, no initializer dispatch, no retained state or logs, and no consumed timelock operation/wallet nonce. Guardian pauses; retry the same matured operation with the same wallet approvals. The upgrade succeeds, old prepare is rejected after resume and a fresh fee-paying swap settles.

**Evidence:** Mined identities, exact errors, state snapshots and recovery swaps. Upgrade records separately bind the wallet-to-Timelock-to-proxy call chain, initializer dispatch, Upgraded/Initialized events, raw initialization/extension/packed Router storage, historical policy and known adapter records. Failed calls retain no logs or observed business changes except caller gas/nonce.

### E2E-94: `auth-operator-boundary`

**Procedure and expected result:** The operator wallet receives both owner approvals for six attempts: emergency pause, role replacement, Engine binding, fee selection, adapter registration and Router upgrade. Every attempt returns exact Unauthorized. The legitimate guardian pauses and that operator successfully resumes before a real Classic swap.

**Evidence:** Mined identities, exact errors, state snapshots and recovery swaps. Upgrade records separately bind the wallet-to-Timelock-to-proxy call chain, initializer dispatch, Upgraded/Initialized events, raw initialization/extension/packed Router storage, historical policy and known adapter records. Failed calls retain no logs or observed business changes except caller gas/nonce.

### E2E-95: `auth-guardian-separation`

**Procedure and expected result:** Router guardian cannot disable a Registry adapter; Registry guardian cannot pause Router. Correct guardians can perform their own emergency action, delayed governance restores the Classic adapter and the operator resumes. The restored Classic path executes the final swap.

**Evidence:** Mined identities, exact errors, state snapshots and recovery swaps. Upgrade records separately bind the wallet-to-Timelock-to-proxy call chain, initializer dispatch, Upgraded/Initialized events, raw initialization/extension/packed Router storage, historical policy and known adapter records. Failed calls retain no logs or observed business changes except caller gas/nonce.

### E2E-96: `auth-governance-wallet-boundary`

**Procedure and expected result:** Even with both owner approvals, the governance wallet cannot directly replace Router roles or register an adapter. Both calls return Unauthorized because the authorized governance caller is Timelock. The same wallet schedules/executes a delayed role change successfully; final Classic settlement succeeds.

**Evidence:** Mined identities, exact errors, state snapshots and recovery swaps. Upgrade records separately bind the wallet-to-Timelock-to-proxy call chain, initializer dispatch, Upgraded/Initialized events, raw initialization/extension/packed Router storage, historical policy and known adapter records. Failed calls retain no logs or observed business changes except caller gas/nonce.


## Deployment and harness coverage

These are not additional entries in the 96-scenario count.

| Check | Concrete acceptance criterion | Evidence layer |
|---|---|---|
| Bootstrap timelock | Early mined execution has TimelockUnexpectedOperationState selector and registry count 0; after delay the same checked plan executes, six adapters exist and activation succeeds | Live setup transactions and verifier logs |
| Official artifact verification | Governance, Router/bootstrap and changed fee policy artifacts pass their official verification tasks | Live task logs and copied manifests |
| Historical identity | Archive and local fork chain/block/hash match the fixture; resolved canonical pools have bytecode | Live setup; not latest-state/reorg coverage |
| Release parameters | Load configured limits and adapter quote budgets; gas evidence matches current source before/after run | Live preflight and final gas-profile logs; E2E-51..62 compare packed boundaries to live immutable limits; not exhaustive combinations |
| Source identity | Hash copied source/config files and reject any hashed file changing during a run | Live completion check; dependency directory is shared, not independently copied by this harness |
| Endpoint and signing guard | Reject remote, replaced or dead child endpoints; inherited tool overrides cannot redirect signer/RPC | Offline unit tests; live run uses only owned loopback Anvil |
| Catalog validity | Reject empty/duplicate IDs, unknown selections/mutations and invalid optional-failure declarations | Offline unit tests |
| Route accounting | Known packed encoding, invalid fields, split rounding, zero-size branch and valid JIT candidate binding | Offline unit tests and E2E-61/62 zero-size branches |
| Mined metadata | Valid call and contract creation accepted; fourteen malformed identity/receipt variants rejected | Offline unit tests plus evidence fault replay |
| Approval/error handling | Zero-reset tokens, explicit zero value, input bounds and full revert argument comparison | Offline unit tests plus relevant live scenarios |
| Failure/interruption reports | Failed preflight replaces stale latest success; modeled interruption stops subsequent cases and marks report/latest non-success | Offline unit tests; no live process-kill chaos run claimed |
| Replay validity | Refuse stale oracle/config, output overwriting input, and stale successful output on assessment failure | Offline unit tests |
| Local gate integration | Local acceptance orchestration invokes the E2E Python regressions and propagates failures | Stubbed orchestration regression; not a rerun of all release tests |

## Additional acceptance cases to implement

Items marked implemented have executable cases above. Remaining and partial items are NOT counted as completed RPC E2E coverage. Some related behavior may already have Solidity unit/fork tests. Priorities describe test-development order, not confirmed vulnerability severity. Expected behavior must match the published contract specification before implementation.

| ID / priority | Preconditions and action | Acceptance evidence required |
|---|---|---|
| NEXT-01 / high (partial: E2E-103..106, post-bootstrap handoff) | Use actual deployment Safe bytecode, production-equivalent owners/threshold and typed signatures; run deploy/bootstrap/fee/Engine operations | Valid approvals execute once; insufficient, duplicate, wrong-owner, stale-nonce and wrong-domain signatures fail without changing state |
| NEXT-02 / high | Generate routes through the real Solver/Compiler/API instead of fixture encoding; submit its complete prepared response | Compiler bytes decode and execute; policy/version/deadline/minimum bindings survive transport; invalid API payloads are rejected |
| NEXT-03 / high (implemented for linear zero-fee ERC20 routes: E2E-46/47/48) | Two/three JIT hops with actual-output and evolving-pool-state reference | Per-hop independent selection and amounts match; general graph/native/fee variants remain future scope |
| NEXT-04 / high (partial: E2E-36/37/38) | Add exact integer threshold equality and distinct-pool ties beyond the implemented identical-source tie and broad nonzero threshold cases | Winner matches threshold/tie rules at exact rounding boundaries |
| NEXT-05 / high (implemented via explicit test fixture: E2E-49/50) | First/later selected candidate reverts after real pool execution | In-transaction quotes, exact ExecutorFailed data, no fallback, observed atomic rollback and recovery |
| NEXT-06 / high (implemented: E2E-33/34) | Two branches use the same Agni pool in both amount orders, then merge | Real sequential swaps and shared-pool deltas reconcile; broader shared-pool topologies remain future work |
| NEXT-07 / high (implemented: E2E-35) | Merge two WMNT outputs, split the merged slot at 4000 bps plus remainder, settle two USDT terminals with a 25 bps policy | Frozen merged base, remainders, repeated LB pool deltas, terminal sum and one final fee reconcile |
| NEXT-08 / high (partial: E2E-51..62) | Submit zero/one/max/max+1 instruction, candidate, merge-member, route-byte and quote-gas limits | Legal boundaries execute; illegal limits fail at the intended validation boundary with exact errors and rollback |
| NEXT-09 / high (partial: E2E-71..84) | Exercise malformed token indices, overlapping/consumed slots, invalid bps, missing terminal output and noncanonical payloads | Intended decoder/semantic error per corruption; funds and allowances revert; valid follow-up succeeds |
| NEXT-10 / high (partial: E2E-63..70 child OOG and parent-budget boundaries; E2E-69 retired) | Force quote gas exhaustion/reserve boundary for baseline and optional candidates | Baseline failure and optional skip follow spec; settlement reserve remains sufficient; no successful pass caused by unexercised failure |
| NEXT-11 / high (partial: E2E-85..96) | Exercise authorized and unauthorized entrypoints for governance, operator, guardian and registry guardian | Unauthorized role/state changes fail; authorized lifecycle remains usable; permissions verified across replacement operations |
| NEXT-12 / high (implemented: E2E-42/43/44/45) | Deadline equality/+1 second and net-minimum equality/+1 unit under a 25 bps policy | Exact mined timestamps, exact revert arguments, rollback and same-case recovery |
| NEXT-13 / medium | Submit native underpayment, zero value for native input, and account balance below input+gas | Contract-level failures distinguished from RPC pre-mining rejection; unmined request consumes no nonce/state |
| NEXT-14 / medium (partial: E2E-08/39/40/41) | ERC20 output now covers 1/9999 bps and rounding to zero; extend native-output rate boundaries and invalid policy rates | Exact configured rates and witnessed rounding, policy validation, fee asset and net minimum |
| NEXT-15 / medium (contract level: test/router/ActorOverlap.t.sol; RPC case pending) | Exercise payer=recipient, recipient=treasury and other explicitly supported actor overlaps | One combined balance delta equals all roles' contributions; no double-accounting in the test oracle |
| NEXT-16 / medium | Force dust-only/zero-rounded output with min=0 where permitted | Exact specified success/revert behavior; no accidental use of preexisting dust to fabricate positive output |
| NEXT-17 / high | Test adversarial callback/reentrant recipient and nonstandard-token behavior for explicitly supported assets | Entry guards, allowance cleanup and observed state hold; unsupported token behavior is explicitly rejected or documented |
| NEXT-18 / high | Repeat representative full routes at several pinned recent blocks and across high/low liquidity states | Each report records distinct source/block identity; execution compatibility and liquidity sensitivity are not inferred from one old block |
| NEXT-19 / medium | Reorg, delayed mining, dropped/replaced transactions and temporary RPC faults in a controlled node | Report never equates simulation/submission with canonical completion; timeout/retry behavior avoids duplicate unintended execution |
| NEXT-20 / high | Connect strategy order authorization, trigger, fill, cancellation, expiry and replay prevention through the real external components | End-user order lifecycle reaches mined settlement; replay/cancelled/expired orders cannot fill; absent components remain explicitly out of scope |
| NEXT-21 / medium (contract level: test/engine/RandomRouteGraphs.t.sol, Foundry fuzz with shrinking) | Randomly generate valid/invalid route graphs and amounts, then shrink failures | Invariants hold across many shapes and sizes; seed and minimal reproducer are retained; separate from fixed case counts |
| NEXT-22 / medium (partial: 17 sampled mutants, see test/acceptance/README.md) | Mutate production contract behavior (fee, input allocation, authorization, payout) in isolated builds | Tests fail for the intended semantic defect; surviving contract mutations analyzed independently of evidence-fault detection |

## Full-suite acceptance rule

Require exit code 0, `status: success`, `completeSuite: true`, all expected scenario IDs exactly once, all stages passed, all recorded swap assertions passed, and source/config identity matching the reviewed code. Keep reports from failed or interrupted attempts as failures. The offline effectiveness check additionally requires every original control to pass and every injected fault to fail for its expected reason.

Passing this catalog supports deployment-to-settlement compatibility at the stated fork baseline. A production release decision also needs the independent local/fork suites, security review, actual signer/governance checks and applicable external-system acceptance. Do not equate a full catalog pass with all planned cases or full production approval.

## Resource and gas scope limits

The maximum-byte route proves decoder admission and successful real settlement with a zero-sized opaque-data branch. It does not prove that an adapter accepts 65 KiB of nonzero-call protocol data, or that maximum counts, payloads and quote costs can all execute together. The one-instruction and two-member merge success paths also appear in earlier cases. One optional candidate has earlier JIT tie/threshold cases. Zero/one-byte route truncations and general settlement-reserve qualification remain future RPC work; child-quoter OOG and adjacent parent admission are covered by E2E-65..70. E2E-64 tests clearly insufficient parent gas for an optional candidate, and E2E-63 shows an uncapped baseline settling with less transaction gas than its registered budget, both with real production quoters; they do not artificially exhaust the child quote call or locate the minimum executable transaction gas.

The child-OOG fixtures (adapters 8/9) are explicitly test-only and admitted through delayed governance after normal production bootstrap. Healthy reads forward to the real Classic quoter and executions use the production Classic executor. They do not demonstrate spontaneous OOG at a real venue. The adjacent gas thresholds qualify only the pinned request, state, bytecode, EVM and gas schedule. They are not portable production gas recommendations or a proof of minimum settlement reserve under every route.

Authorization checks observe the enumerated getters, implementation slots, known adapter records, wallet nonces and business balances; they are not a comparison of every storage slot. Wallets remain test-only two-owner contracts, not Safe signature acceptance. Authorized upgrades, cross-role combinations, every malformed byte offset and arbitrary graph fuzz remain separate work.

E2E-89..93 use compatible test-only V2 extensions of current production contracts, not reviewed future release implementations. They qualify the mechanism and enumerated state preservation, not arbitrary storage migrations. E2E-94..96 extend cross-role checks with test wallets; production Safe signatures remain separate. Upgrade traces and observations are archived in `upgradeChecks` and independently replayed; they are not complete storage proofs.


## Configurable delay cases (E2E-97 through E2E-102)

All six cases end with successful real Classic settlement on the baseline
production Router/Registry. Run the full catalog once per governance profile to
exercise both the 172,800-second and 60-second YAML settings.

| Case | Governed acceptance and recovery |
|---|---|
| `delay-router-boundary` | Role update at readyAt - 1 reverts with exact Timelock error; identical operation at readyAt succeeds; fresh floor cannot be reset. |
| `delay-router-floor` | Reduce live delay to floor - 1; matured role update rejects with InvalidGovernance; raise delay to floor + 1 and retry the original operation successfully. |
| `delay-router-legacy` | Wrong atomic migration rolls back implementation/storage; upgrade without migration fails closed; wrong standalone migration rejects; correct migration restores original pending role update; replay rejects; separate proxy proves atomic correct migration. |
| `delay-registry-boundary` | Same exact timestamp and immutable floor checks for guardian update. |
| `delay-registry-floor` | Same reduced-floor rejection and raised-delay recovery for Registry governance. |
| `delay-registry-legacy` | Same atomic/non-atomic migration lifecycle; prefix adapter count and initializer version remain unchanged. |

The legacy fixture is a minimal old-layout prefix plus upgrade gate. It does not
contain the full old Engine, fee state or adapter mapping implementation. Do not
interpret its migration pass or the separate baseline recovery swap as a full
historical live deployment migration acceptance. These cases add 30 `delayChecks`
records and twelve deliberate evidence faults to offline replay. Mainnet forks
remain local; no live deployment is changed.


## Official Safe governance cases (E2E-103 through E2E-106)

| Case | Acceptance |
|---|---|
| `safe-signatures` | Actual 2/2 SafeL2 rejects insufficient, duplicate, reversed, outsider, wrong-chain, wrong-wallet and altered-data signatures. Valid scheduling succeeds once. Nonce replay rejects. Early execution reverts without consuming nonce; the identical signed execution succeeds after maturity. |
| `safe-lifecycle` | Governance Safe cannot bypass Timelock; operator Safe cannot perform Registry governance. Operator resumes after guardian pause. Governance restores a disabled adapter, registers/selects a 25 bps fee and replaces Engine. Stale fee/version requests reject; fresh real Classic settlement succeeds. |
| `safe-failure-recovery` | Explicit Safe transaction gas allows target failure without outer revert. Receipt status 1 plus ExecutionFailure/false return consumes Safe nonce but preserves the pending Timelock operation. Replaying signatures rejects; fresh signatures execute the original operation after maturity. |
| `safe-single-owner` | Actual 1/1 governance and operator Safes match the current testnet threshold pattern using local test keys. Empty signatures and operator replay reject; governed roles, resume and real settlement succeed. |

The official SafeL2 1.5.0 runtime and proxy factory hashes are bound to pinned
artifacts with source included. EIP-712 signatures are checked independently
against an ABI/Keccak digest and compared with Safe's on-chain hash. `safeChecks`
contains 32 attempts, separate from the legacy test-wallet records. Twelve new
faults cover nonce/state leakage, wrong domain, missing dispatch/events, false
success, threshold evidence and signature bytes. Baseline deployment/bootstrap
still uses test wallets; real Safe authority is installed by a recorded local
post-bootstrap handoff. This is not fresh-deployment Safe acceptance, live-wallet
operation, a Safe module/guard audit or ERC-1271 signature coverage.
