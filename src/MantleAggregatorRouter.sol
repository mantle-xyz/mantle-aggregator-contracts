// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {
    AccessManagedUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/manager/AccessManagedUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";

import {IAdapter} from "./interfaces/IAdapter.sol";
import {IMantleAggregatorRouter, Candidate, SwapParams} from "./interfaces/IMantleAggregatorRouter.sol";
import {IWrappedNative} from "./interfaces/IWrappedNative.sol";
import {EvaluationResultCodec} from "./libraries/EvaluationResultCodec.sol";
import {RouteResultCodec} from "./libraries/RouteResultCodec.sol";

/// @title Mantle Aggregator Router
/// @notice Executes direct or execution-time-ranked exact-input swaps through governance-enabled Adapters.
/// @dev Candidate attempts are isolated through an external self-call so any failed attempt rolls back atomically.
contract MantleAggregatorRouter is
    IMantleAggregatorRouter,
    UUPSUpgradeable,
    AccessManagedUpgradeable,
    PausableUpgradeable,
    ReentrancyGuardTransient
{
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------------
    // Funding & Settlement Edge
    //
    // Funding normalisation is a separable concern from routing. It is allowed
    // to live in this contract only while it stays confined to the boundary
    // described here. Read this before adding native, Permit2, permit, fee or
    // positive-slippage handling: each of those is a funding-edge concern and
    // will argue for core placement using the same reasoning.
    //
    // The layer occupies exactly four positions:
    //
    //   1. `_resolveNative`                       sentinel resolution, msg.value
    //   2. `_recordBaselinesAndPull` funding branch  deposit vs transferFrom
    //   3. `_validateStructure`                   resolution and recipient invariants
    //   4. `_finalize` emit + `_settleNativeOutput`  user-view restore, unwrap, payout
    //
    // The layer MUST NOT touch `_quoteAndRank`, `_callAttempt`, `executeAttempt`,
    // `IAdapter` or any Adapter, or the settlement arithmetic inside `_finalize`.
    // `NativeContext` never crosses the self-call boundary; only `Baselines` does.
    // That split is the type-level enforcement of this rule, so a change that
    // violates it cannot compile without first changing a signature.
    //
    // Hard thresholds -- when any of these trips, stop extending this layer:
    //
    //   a. More than three funding branches in `_recordBaselinesAndPull`.
    //      Extract a funding contract or envelope instead of adding a fourth.
    //   b. Any logic here needing to read or write route state (`adapterEnabled`,
    //      `Evaluation`, `failureState`). That means it is not an edge concern.
    //   c. More than four positions in the list above. Re-evaluate a separate
    //      periphery contract.
    //
    // See docs/native-mnt-support-design.md section 3.3.
    // ---------------------------------------------------------------------

    uint8 public constant HARD_MAX_CANDIDATES = 8;
    uint8 public constant HARD_MAX_ATTEMPTS = 4;

    /// @notice Address supplied as `tokenIn` or `tokenOut` to signal native currency.
    /// @dev Codeless on Mantle, so the `code.length` guards in `_tryBalanceOf` and in the
    /// Adapters double as a backstop should this value ever escape resolution. That is
    /// defence in depth only; `_validateStructure` asserts resolution explicitly.
    address public constant NATIVE_SENTINEL = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    /// @custom:storage-location erc7201:mantle.storage.AggregatorRouter
    struct RouterStorage {
        mapping(address adapter => bool enabled) adapterEnabled;
        address wrappedNative;
    }

    struct Evaluation {
        uint256[] quotes;
        uint256 evaluationState;
        uint8[] rankedEligible;
        uint8 eligibleCount;
    }

    struct AttemptOutcome {
        bool ok;
        uint256 actualAmountOut;
    }

    /// @dev Settlement baselines snapshotted before the payer input is pulled.
    /// Treated as read-only after construction: it is passed by memory reference,
    /// so a write by any callee would silently propagate back to the caller.
    struct Baselines {
        uint256 routerInput;
        uint256 recipientOutput;
    }

    /// @dev Outcome of native resolution. Never crosses the `executeAttempt` self-call
    /// boundary, which is what keeps native semantics out of the attempt machinery.
    /// `wrappedNative` caches the single storage read performed by `_resolveNative` and
    /// stays zero on pure ERC-20 routes, which never touch native support at all.
    /// Treated as read-only after construction, like `Baselines`.
    struct NativeContext {
        bool inputIsNative;
        bool outputIsNative;
        address finalRecipient;
        address wrappedNative;
    }

    /// @dev ERC-7201 slot derived from `mantle.storage.AggregatorRouter`.
    bytes32 private constant ROUTER_STORAGE_LOCATION =
        0xbc0696282caf46275bbbb189a0167195a1c98935dfc256613f9403f5c1069000;

    error AttemptFailed();

    /// @dev Disables initialization on the implementation contract.
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes the Router Proxy with its AccessManager authority and wrapped native token.
    /// @dev `wrappedNative_` lives in Proxy storage rather than an implementation immutable so a
    /// routine upgrade cannot silently change it: `_authorizeUpgrade` does not inspect the incoming
    /// implementation, so an immutable would have to be re-supplied correctly on every upgrade.
    /// There is deliberately no setter; changing it would change the meaning of every native route.
    /// @param initialAuthority Deployed authority contract governing configuration, pause, rescue, and upgrades.
    /// @param wrappedNative_ Canonical wrapped native token used for every wrap and unwrap.
    function initialize(address initialAuthority, address wrappedNative_) external initializer {
        if (initialAuthority == address(0) || initialAuthority.code.length == 0) {
            revert InvalidAuthority(initialAuthority);
        }
        if (wrappedNative_ == address(0) || wrappedNative_.code.length == 0) {
            revert InvalidWrappedNative(wrappedNative_);
        }
        __UUPSUpgradeable_init();
        __AccessManaged_init(initialAuthority);
        __Pausable_init();
        _getRouterStorage().wrappedNative = wrappedNative_;
    }

    /// @notice Returns the canonical wrapped native token bound at initialization.
    /// @dev Named for the Mantle wrapped native token to match how integrators refer to it.
    /// @return Wrapped native token address.
    // forge-lint: disable-next-line(mixed-case-function)
    function WMNT() public view returns (address) {
        return _getRouterStorage().wrappedNative;
    }

    /// @notice Returns whether an Adapter is currently eligible for routing.
    /// @param adapter Adapter address to query.
    /// @return True when the Adapter is enabled.
    function adapterEnabled(address adapter) external view returns (bool) {
        return _getRouterStorage().adapterEnabled[adapter];
    }

    /// @notice Enables or disables an Adapter under restricted governance.
    /// @param adapter Adapter whose routing status is updated.
    /// @param enabled New enabled status.
    function setAdapterEnabled(address adapter, bool enabled) external restricted {
        if (enabled) {
            if (adapter == address(0)) revert InvalidAdapter(adapter);
            if (adapter.code.length == 0) revert AdapterCodeMissing(adapter);
        }
        _getRouterStorage().adapterEnabled[adapter] = enabled;
        emit AdapterStatusUpdated(adapter, enabled);
    }

    /// @notice Pauses all public swap entrypoints under restricted governance.
    function pause() external restricted {
        _pause();
    }

    /// @notice Resumes public swap entrypoints under restricted governance.
    function unpause() external restricted {
        _unpause();
    }

    /// @notice Rescues an explicit asset amount held by the Router under restricted governance.
    /// @param token ERC-20 token to rescue, or the zero address for native currency.
    /// @param recipient Address receiving the rescued asset.
    /// @param amount Exact amount to rescue.
    function rescueRouterAsset(address token, address recipient, uint256 amount) external restricted nonReentrant {
        if (recipient == address(0)) revert BadRecipient(recipient);
        if (token == address(0)) {
            Address.sendValue(payable(recipient), amount);
        } else if (!IERC20(token).trySafeTransfer(recipient, amount)) {
            revert TokenCallFailed(token, IERC20.transfer.selector);
        }
        emit AssetRescued(token, recipient, amount);
    }

    /// @notice Rescues an explicit asset amount held by an Adapter under Router governance.
    /// @dev The Adapter is an ABI-typed governance dependency; failures are normalized to `AdapterRescueFailed`.
    /// @param adapter Adapter holding the stranded asset.
    /// @param token ERC-20 token to rescue, or the zero address for native currency.
    /// @param recipient Address receiving the rescued asset.
    /// @param amount Exact amount to rescue.
    function rescueAdapterAsset(address adapter, address token, address recipient, uint256 amount)
        external
        restricted
        nonReentrant
    {
        if (recipient == address(0)) revert BadRecipient(recipient);
        if (adapter.code.length == 0) revert AdapterCodeMissing(adapter);
        try IAdapter(adapter).rescueAsset(token, recipient, amount) {}
        catch {
            revert AdapterRescueFailed(adapter);
        }
    }

    /// @inheritdoc IMantleAggregatorRouter
    function swapViaCandidate(SwapParams calldata params, Candidate calldata candidate)
        external
        payable
        override
        nonReentrant
        whenNotPaused
        returns (uint256 actualAmountOut)
    {
        Candidate[] memory candidates = new Candidate[](1);
        candidates[0] = candidate;
        (SwapParams memory p, NativeContext memory ctx) = _resolveNative(params);
        _validateStructure(p, ctx, candidates);

        bool[] memory availability = _cacheAvailability(candidates);
        if (!availability[0]) revert CandidateUnavailable(0);

        Baselines memory baselines = _recordBaselinesAndPull(p, ctx);
        AttemptOutcome memory outcome = _callAttempt(p, candidates[0], baselines);
        if (!outcome.ok) {
            uint256 failureState = RouteResultCodec.setFailureCode(0, 0, RouteResultCodec.ATTEMPT_FAILED);
            revert AttemptsExhausted(failureState);
        }
        actualAmountOut = _finalize(p, ctx, baselines, 0, 0, outcome.actualAmountOut);
        return _settleNativeOutput(ctx, actualAmountOut);
    }

    /// @inheritdoc IMantleAggregatorRouter
    function swapViaCandidateWithFallback(
        SwapParams calldata params,
        Candidate calldata primary,
        Candidate[] calldata fallbacks,
        uint8 maxAttempts
    ) external payable override nonReentrant whenNotPaused returns (uint256 actualAmountOut) {
        Candidate[] memory candidates = new Candidate[](fallbacks.length + 1);
        candidates[0] = primary;
        for (uint256 i = 0; i < fallbacks.length; ++i) {
            candidates[i + 1] = fallbacks[i];
        }
        (SwapParams memory p, NativeContext memory ctx) = _resolveNative(params);
        _validateStructure(p, ctx, candidates);
        _validateMaxAttempts(maxAttempts, candidates.length);
        bool[] memory availability = _cacheAvailability(candidates);

        Baselines memory baselines;
        uint256 failureState;
        bool inputPulled;

        if (availability[0]) {
            baselines = _recordBaselinesAndPull(p, ctx);
            inputPulled = true;
            AttemptOutcome memory primaryOutcome = _callAttempt(p, candidates[0], baselines);
            if (primaryOutcome.ok) {
                return _settleNativeOutput(ctx, _finalize(p, ctx, baselines, 0, 0, primaryOutcome.actualAmountOut));
            }
            failureState = RouteResultCodec.setFailureCode(0, 0, RouteResultCodec.ATTEMPT_FAILED);
        }

        Evaluation memory evaluation = _quoteAndRank(p, candidates, availability, 1);
        if (evaluation.eligibleCount == 0) {
            if (inputPulled) revert AttemptsExhausted(failureState);
            revert NoEligibleCandidate();
        }
        emit CandidatesEvaluated(
            p.routingId,
            evaluation.quotes,
            EvaluationResultCodec.encode(evaluation.rankedEligible[0], evaluation.evaluationState)
        );

        if (!inputPulled) {
            baselines = _recordBaselinesAndPull(p, ctx);
        }
        actualAmountOut = _attemptRanked(p, ctx, candidates, evaluation, baselines, maxAttempts - 1, failureState);
        return _settleNativeOutput(ctx, actualAmountOut);
    }

    /// @inheritdoc IMantleAggregatorRouter
    function swapBestOf(SwapParams calldata params, Candidate[] calldata candidates)
        external
        payable
        override
        nonReentrant
        whenNotPaused
        returns (uint256 actualAmountOut)
    {
        (SwapParams memory p, NativeContext memory ctx) = _resolveNative(params);
        Candidate[] memory candidateList = candidates;
        _validateStructure(p, ctx, candidateList);
        bool[] memory availability = _cacheAvailability(candidateList);
        Evaluation memory evaluation = _quoteAndRank(p, candidateList, availability, 0);
        if (evaluation.eligibleCount == 0) {
            revert NoEligibleCandidate();
        }
        emit CandidatesEvaluated(
            p.routingId,
            evaluation.quotes,
            EvaluationResultCodec.encode(evaluation.rankedEligible[0], evaluation.evaluationState)
        );

        Baselines memory baselines = _recordBaselinesAndPull(p, ctx);
        actualAmountOut = _attemptRanked(p, ctx, candidateList, evaluation, baselines, 1, 0);
        return _settleNativeOutput(ctx, actualAmountOut);
    }

    /// @inheritdoc IMantleAggregatorRouter
    function swapBestOfWithFallback(SwapParams calldata params, Candidate[] calldata candidates, uint8 maxAttempts)
        external
        payable
        override
        nonReentrant
        whenNotPaused
        returns (uint256 actualAmountOut)
    {
        (SwapParams memory p, NativeContext memory ctx) = _resolveNative(params);
        Candidate[] memory candidateList = candidates;
        _validateStructure(p, ctx, candidateList);
        _validateMaxAttempts(maxAttempts, candidateList.length);
        bool[] memory availability = _cacheAvailability(candidateList);
        Evaluation memory evaluation = _quoteAndRank(p, candidateList, availability, 0);
        if (evaluation.eligibleCount == 0) {
            revert NoEligibleCandidate();
        }
        emit CandidatesEvaluated(
            p.routingId,
            evaluation.quotes,
            EvaluationResultCodec.encode(evaluation.rankedEligible[0], evaluation.evaluationState)
        );

        Baselines memory baselines = _recordBaselinesAndPull(p, ctx);
        actualAmountOut = _attemptRanked(p, ctx, candidateList, evaluation, baselines, maxAttempts, 0);
        return _settleNativeOutput(ctx, actualAmountOut);
    }

    /// @notice Executes one isolated Candidate attempt on behalf of the Router itself.
    /// @dev The external self-call is the rollback boundary. Direct callers are rejected by `OnlySelf`.
    /// @param params Swap parameters shared by all Candidates in the route.
    /// @param candidate Adapter and venue selected for this attempt.
    /// @param routerInputBase Router input-token balance before the user input was pulled.
    /// @param recipientOutputBase Recipient output-token balance before any attempt.
    /// @return actualAmountOut Recipient balance increase produced by this attempt.
    function executeAttempt(
        SwapParams calldata params,
        Candidate calldata candidate,
        uint256 routerInputBase,
        uint256 recipientOutputBase
    ) external returns (uint256 actualAmountOut) {
        if (msg.sender != address(this)) revert OnlySelf();

        uint256 recipientBefore = _balanceOrRevert(params.tokenOut, params.recipient);
        if (recipientBefore != recipientOutputBase) revert AttemptFailed();

        uint256 adapterInputBase = _balanceOrRevert(params.tokenIn, candidate.adapter);
        if (!IERC20(params.tokenIn).trySafeTransfer(candidate.adapter, params.amountIn)) {
            revert TokenCallFailed(params.tokenIn, IERC20.transfer.selector);
        }
        uint256 adapterAfterTransfer = _balanceOrRevert(params.tokenIn, candidate.adapter);
        if (adapterAfterTransfer < adapterInputBase || adapterAfterTransfer - adapterInputBase != params.amountIn) {
            uint256 actual = adapterAfterTransfer < adapterInputBase ? 0 : adapterAfterTransfer - adapterInputBase;
            revert UnexpectedInputDelta(candidate.adapter, params.amountIn, actual);
        }

        try IAdapter(candidate.adapter)
            .exec(
                candidate.venue,
                params.tokenIn,
                params.tokenOut,
                params.amountIn,
                params.minAmountOut,
                params.deadline,
                params.recipient
            ) {}
        catch {
            // Normalize Adapter failures before they cross the proxy and self-call boundaries.
            revert AttemptFailed();
        }

        uint256 adapterInputAfter = _balanceOrRevert(params.tokenIn, candidate.adapter);
        if (adapterInputAfter != adapterInputBase) {
            revert UnexpectedResidualInput(candidate.adapter, adapterInputBase, adapterInputAfter);
        }

        uint256 routerInputAfter = _balanceOrRevert(params.tokenIn, address(this));
        if (routerInputAfter != routerInputBase) {
            revert UnexpectedResidualInput(address(this), routerInputBase, routerInputAfter);
        }

        uint256 recipientAfter = _balanceOrRevert(params.tokenOut, params.recipient);
        if (recipientAfter < recipientOutputBase) revert AttemptFailed();
        actualAmountOut = recipientAfter - recipientOutputBase;
        if (actualAmountOut < params.minAmountOut) revert AttemptFailed();
    }

    /// @notice Decodes the executed Candidate and one Candidate's failure code from a packed route result.
    /// @param routeResult Packed value emitted by `RouteExecuted`.
    /// @param candidateIndex Candidate whose two-bit failure code should be read.
    /// @return executedIndex Index of the Candidate that completed the route.
    /// @return failureCode Failure code recorded for `candidateIndex`.
    function decodeRouteResult(uint256 routeResult, uint8 candidateIndex)
        external
        pure
        returns (uint8 executedIndex, uint8 failureCode)
    {
        return (RouteResultCodec.executedIndex(routeResult), RouteResultCodec.failureCode(routeResult, candidateIndex));
    }

    /// @dev Attempts ranked Candidates until one settles or the attempt budget is exhausted.
    function _attemptRanked(
        SwapParams memory p,
        NativeContext memory ctx,
        Candidate[] memory candidates,
        Evaluation memory evaluation,
        Baselines memory baselines,
        uint8 attemptBudget,
        uint256 failureState
    ) private returns (uint256 actualAmountOut) {
        uint8 attempted;
        for (uint8 rank = 0; rank < evaluation.eligibleCount && attempted < attemptBudget; ++rank) {
            uint8 candidateIndex = evaluation.rankedEligible[rank];
            ++attempted;
            AttemptOutcome memory outcome = _callAttempt(p, candidates[candidateIndex], baselines);
            if (outcome.ok) {
                return _finalize(p, ctx, baselines, candidateIndex, failureState, outcome.actualAmountOut);
            }
            failureState =
                RouteResultCodec.setFailureCode(failureState, candidateIndex, RouteResultCodec.ATTEMPT_FAILED);
        }
        revert AttemptsExhausted(failureState);
    }

    /// @dev Executes one self-call rollback boundary without copying failure returndata.
    /// @dev `executeAttempt` keeps its flat baseline parameters so its pinned selector
    /// stays stable; only the two scalars cross the boundary, never any route context.
    function _callAttempt(SwapParams memory p, Candidate memory candidate, Baselines memory baselines)
        private
        returns (AttemptOutcome memory outcome)
    {
        try this.executeAttempt(
            p, candidate, baselines.routerInput, baselines.recipientOutput
        ) returns (uint256 actualAmountOut) {
            outcome.ok = true;
            outcome.actualAmountOut = actualAmountOut;
        } catch {
            // Do not capture revert data; the caller only needs the failed-attempt classification.
        }
    }

    /// @dev Records quote outcomes and ranks eligible results by output amount and input order.
    function _quoteAndRank(
        SwapParams memory p,
        Candidate[] memory candidates,
        bool[] memory availability,
        uint256 startIndex
    ) private returns (Evaluation memory evaluation) {
        evaluation.quotes = new uint256[](candidates.length);
        evaluation.rankedEligible = new uint8[](candidates.length);

        for (uint256 i = 0; i < candidates.length; ++i) {
            // candidates.length is bounded by HARD_MAX_CANDIDATES (8).
            // forge-lint: disable-next-line(unsafe-typecast)
            uint8 candidateIndex = uint8(i);
            if (!availability[i]) {
                evaluation.evaluationState = EvaluationResultCodec.setCode(
                    evaluation.evaluationState, candidateIndex, EvaluationResultCodec.ADAPTER_DISABLED
                );
                continue;
            }
            if (i < startIndex) continue;

            uint256 quotedAmount;
            try IAdapter(candidates[i].adapter)
                .quote(candidates[i].venue, p.tokenIn, p.tokenOut, p.amountIn) returns (uint256 amountOut) {
                quotedAmount = amountOut;
            } catch {
                evaluation.evaluationState = EvaluationResultCodec.setCode(
                    evaluation.evaluationState, candidateIndex, EvaluationResultCodec.QUOTE_CALL_FAILED
                );
                continue;
            }
            evaluation.quotes[i] = quotedAmount;
            evaluation.evaluationState = EvaluationResultCodec.setCode(
                evaluation.evaluationState, candidateIndex, EvaluationResultCodec.QUOTE_RETURNED
            );
            if (quotedAmount < p.minAmountOut) continue;

            uint8 position = evaluation.eligibleCount;
            while (position > 0) {
                uint8 previousIndex = evaluation.rankedEligible[position - 1];
                uint256 previousQuote = evaluation.quotes[previousIndex];
                bool shouldMove =
                    quotedAmount > previousQuote || (quotedAmount == previousQuote && candidateIndex < previousIndex);
                if (!shouldMove) break;
                evaluation.rankedEligible[position] = previousIndex;
                --position;
            }
            evaluation.rankedEligible[position] = candidateIndex;
            ++evaluation.eligibleCount;
        }
    }

    /// @dev Resolves the native sentinel to the wrapped native token and validates
    /// `msg.value` exactly once, for every entrypoint. The returned parameters carry no
    /// sentinel, so every downstream helper and every Adapter stays purely ERC-20.
    /// @dev This is the only place `msg.value` is inspected. Routing it through a single
    /// funnel with one `else` branch is what makes "a non-native path forgot to reject
    /// attached value" unrepresentable, rather than a per-entrypoint checklist item.
    /// @param params Caller-supplied parameters, possibly naming native currency.
    /// @return p Resolved parameters with wrapped native substituted for the sentinel.
    /// @return ctx Native resolution outcome, never passed across the self-call boundary.
    function _resolveNative(SwapParams calldata params)
        private
        view
        returns (SwapParams memory p, NativeContext memory ctx)
    {
        p = params;
        ctx.finalRecipient = p.recipient;

        // The only wrapped native storage read on the route, and only when the route
        // actually names native currency: a pure ERC-20 swap pays nothing for this feature.
        if (p.tokenIn == NATIVE_SENTINEL || p.tokenOut == NATIVE_SENTINEL) {
            ctx.wrappedNative = _getRouterStorage().wrappedNative;
        }

        if (p.tokenIn == NATIVE_SENTINEL) {
            if (msg.value != p.amountIn) revert InvalidNativeValue(p.amountIn, msg.value);
            ctx.inputIsNative = true;
            p.tokenIn = ctx.wrappedNative;
        } else {
            if (msg.value != 0) revert InvalidNativeValue(0, msg.value);
        }

        if (p.tokenOut == NATIVE_SENTINEL) {
            ctx.outputIsNative = true;
            p.tokenOut = ctx.wrappedNative;
            // The end recipient is preserved in `ctx.finalRecipient` and validated there by
            // `_validateStructure`; the Router stands in so settlement keeps measuring an
            // ERC-20 balance delta exactly as it does on any other route.
            p.recipient = address(this);
        }
    }

    /// @dev Unwraps the settled output and forwards it when `tokenOut` named native currency.
    /// @dev Runs strictly after `_finalize`, so every balance invariant has already been
    /// asserted before value leaves the contract, and the reentrancy guard held by the
    /// entrypoint still covers the transfer.
    /// @param ctx Native resolution outcome for this route.
    /// @param actualAmountOut Settled output already verified by `_finalize`.
    /// @return The same settled amount, so entrypoints can return it directly.
    function _settleNativeOutput(NativeContext memory ctx, uint256 actualAmountOut) private returns (uint256) {
        if (!ctx.outputIsNative) return actualAmountOut;

        // Exact delta on the unwrap, mirroring the ERC-20 discipline used everywhere else.
        // The pre-balance is not assumed to be zero: forced transfers can strand native
        // currency on the Router without passing through `receive`.
        uint256 nativeBefore = address(this).balance;
        IWrappedNative(ctx.wrappedNative).withdraw(actualAmountOut);
        if (address(this).balance - nativeBefore != actualAmountOut) {
            revert UnexpectedNativeDelta(actualAmountOut);
        }
        Address.sendValue(payable(ctx.finalRecipient), actualAmountOut);
        return actualAmountOut;
    }

    /// @notice Accepts native currency only as the proceeds of a wrapped native unwrap.
    /// @dev Deliberately not `nonReentrant`. `withdraw` calls back while the entrypoint
    /// still holds the transient reentrancy lock, so guarding this would deadlock every
    /// native-out route. It is safe because the body holds no state and does no work.
    /// @dev Forced transfers (selfdestruct, block rewards) bypass this entirely, which is
    /// why `rescueRouterAsset(address(0), ...)` remains necessary.
    receive() external payable {
        if (msg.sender != WMNT()) revert UnexpectedNativeSender(msg.sender);
    }

    /// @dev Records settlement baselines and funds the Router with the exact input amount.
    /// @dev The payer is always `msg.sender`: internal calls preserve the message context,
    /// so it is read here rather than threaded through every caller.
    /// @dev Both baselines are snapshotted before funding, so the residual assertion in
    /// `_finalize` keeps its meaning for the native branch without any special case: the
    /// deposit takes the place of the pull and must produce the same exact delta.
    /// The two baselines can never name the same (token, account) pair. On non-native routes
    /// `_validateStructure` forbids `recipient == address(this)`. On native-out routes the
    /// recipient is the Router but `tokenOut` is the wrapped native and `tokenIn` cannot be,
    /// since both being wrapped native is rejected earlier by `SameToken`.
    function _recordBaselinesAndPull(SwapParams memory p, NativeContext memory ctx)
        private
        returns (Baselines memory baselines)
    {
        baselines.recipientOutput = _balanceOrRevert(p.tokenOut, p.recipient);
        baselines.routerInput = _balanceOrRevert(p.tokenIn, address(this));
        if (ctx.inputIsNative) {
            // `p.tokenIn` is already the resolved wrapped native, so this needs neither a
            // storage read nor `ctx.wrappedNative`. The wrapped native token is set once at
            // initialization and has no setter, so a deposit failure must bubble rather than
            // be classified as a Candidate-level failure. `msg.value == p.amountIn` was
            // asserted in `_resolveNative`.
            IWrappedNative(p.tokenIn).deposit{value: p.amountIn}();
        } else if (!IERC20(p.tokenIn).trySafeTransferFrom(msg.sender, address(this), p.amountIn)) {
            revert TokenCallFailed(p.tokenIn, IERC20.transferFrom.selector);
        }
        uint256 routerInputAfter = _balanceOrRevert(p.tokenIn, address(this));
        if (routerInputAfter < baselines.routerInput || routerInputAfter - baselines.routerInput != p.amountIn) {
            uint256 actual = routerInputAfter < baselines.routerInput ? 0 : routerInputAfter - baselines.routerInput;
            revert UnexpectedInputDelta(address(this), p.amountIn, actual);
        }
    }

    /// @dev Verifies final balances, emits the route result, and returns the settled output.
    function _finalize(
        SwapParams memory p,
        NativeContext memory ctx,
        Baselines memory baselines,
        uint8 executedIndex,
        uint256 failureState,
        uint256 attemptedAmountOut
    ) private returns (uint256 actualAmountOut) {
        uint256 routerInputAfter = _balanceOrRevert(p.tokenIn, address(this));
        if (routerInputAfter != baselines.routerInput) {
            revert UnexpectedResidualInput(address(this), baselines.routerInput, routerInputAfter);
        }
        uint256 recipientOutputAfter = _balanceOrRevert(p.tokenOut, p.recipient);
        if (recipientOutputAfter < baselines.recipientOutput) revert FinalSettlementFailed();
        actualAmountOut = recipientOutputAfter - baselines.recipientOutput;
        if (actualAmountOut < p.minAmountOut || actualAmountOut != attemptedAmountOut) {
            revert FinalSettlementFailed();
        }

        // Report the route as the caller expressed it, not as it was resolved: a native leg
        // is emitted as the sentinel and the recipient as the end recipient rather than the
        // Router. Keeping the user view here is why native support does not need a separate
        // periphery contract, which would lose the real recipient across a call boundary.
        uint256 routeResult = RouteResultCodec.encode(executedIndex, failureState);
        emit RouteExecuted(
            p.routingId,
            msg.sender,
            ctx.outputIsNative ? ctx.finalRecipient : p.recipient,
            ctx.inputIsNative ? NATIVE_SENTINEL : p.tokenIn,
            ctx.outputIsNative ? NATIVE_SENTINEL : p.tokenOut,
            p.amountIn,
            actualAmountOut,
            routeResult
        );
    }

    /// @dev Validates route parameters and Candidate uniqueness before external calls.
    /// @dev Runs on resolved parameters on every path, which is what makes the sentinel
    /// assertion below a real backstop against a future entrypoint that skips resolution.
    /// Recipient rules are applied to `effectiveRecipient` rather than `p.recipient`: on a
    /// native-out route `p.recipient` has been overwritten with the Router, so checking it
    /// would silently exempt native routes from every recipient protection.
    function _validateStructure(SwapParams memory p, NativeContext memory ctx, Candidate[] memory candidates)
        private
        view
    {
        if (block.timestamp > p.deadline) revert DeadlineExpired(p.deadline, block.timestamp);
        if (p.tokenIn == address(0) || p.tokenOut == address(0)) revert ZeroToken();
        if (p.tokenIn == NATIVE_SENTINEL || p.tokenOut == NATIVE_SENTINEL) {
            revert UnresolvedNativeSentinel();
        }
        // Also rejects the three degenerate native combinations, which all resolve to
        // wrapped native on both sides: sentinel to sentinel, sentinel to wrapped native,
        // and wrapped native to sentinel. A pure wrap or unwrap is not a swap.
        if (p.tokenIn == p.tokenOut) revert SameToken();
        if (p.amountIn == 0) revert ZeroAmountIn();
        if (p.minAmountOut == 0) revert ZeroMinAmountOut();

        if (ctx.outputIsNative && p.recipient != address(this)) revert BadRecipient(p.recipient);
        address effectiveRecipient = ctx.outputIsNative ? ctx.finalRecipient : p.recipient;
        if (effectiveRecipient == address(0) || effectiveRecipient == address(this)) {
            revert BadRecipient(effectiveRecipient);
        }
        // The sentinel is never a legitimate destination: it is a protocol marker this
        // contract introduced, and it is codeless, so paying it burns the output.
        if (effectiveRecipient == NATIVE_SENTINEL) revert BadRecipient(effectiveRecipient);
        // WETH9-style wrapped natives accept plain value transfers and re-wrap them, so
        // paying the wrapped native would succeed while delivering nothing. Every balance
        // assertion would already have passed by then, making the loss silent.
        if (ctx.outputIsNative && effectiveRecipient == ctx.wrappedNative) {
            revert BadRecipient(effectiveRecipient);
        }

        if (candidates.length == 0) revert EmptyCandidates();
        if (candidates.length > HARD_MAX_CANDIDATES) {
            revert TooManyCandidates(candidates.length, HARD_MAX_CANDIDATES);
        }

        for (uint256 i = 0; i < candidates.length; ++i) {
            Candidate memory candidate = candidates[i];
            if (candidate.adapter == address(0) || candidate.venue == address(0)) {
                // candidates.length is bounded by HARD_MAX_CANDIDATES (8).
                // forge-lint: disable-next-line(unsafe-typecast)
                revert InvalidCandidate(uint8(i), candidate.adapter, candidate.venue);
            }
            if (effectiveRecipient == candidate.adapter || effectiveRecipient == candidate.venue) {
                revert BadRecipient(effectiveRecipient);
            }
            for (uint256 j = 0; j < i; ++j) {
                if (candidates[j].adapter == candidate.adapter && candidates[j].venue == candidate.venue) {
                    // Both indices are below HARD_MAX_CANDIDATES (8).
                    // forge-lint: disable-next-line(unsafe-typecast)
                    uint8 firstIndex = uint8(j);
                    // forge-lint: disable-next-line(unsafe-typecast)
                    uint8 secondIndex = uint8(i);
                    revert DuplicateCandidate(firstIndex, secondIndex);
                }
            }
        }
    }

    /// @dev Validates the attempt budget against route and protocol bounds.
    function _validateMaxAttempts(uint8 maxAttempts, uint256 candidateCount) private pure {
        if (
            maxAttempts < 2 || maxAttempts > candidateCount || maxAttempts > HARD_MAX_ATTEMPTS
                || maxAttempts > HARD_MAX_CANDIDATES
        ) revert InvalidMaxAttempts(maxAttempts, candidateCount, HARD_MAX_ATTEMPTS);
    }

    /// @dev Snapshots Adapter availability for one route execution.
    function _cacheAvailability(Candidate[] memory candidates) private view returns (bool[] memory availability) {
        RouterStorage storage $ = _getRouterStorage();
        availability = new bool[](candidates.length);
        for (uint256 i = 0; i < candidates.length; ++i) {
            availability[i] = $.adapterEnabled[candidates[i].adapter];
        }
    }

    /// @dev Reads an ERC-20 balance and normalizes failures.
    function _balanceOrRevert(address token, address account) private view returns (uint256 balance) {
        (bool ok, uint256 result) = _tryBalanceOf(token, account);
        if (!ok) revert BalanceReadFailed(token, account);
        return result;
    }

    /// @dev Attempts an ABI-typed ERC-20 balance read without bubbling ordinary token reverts.
    function _tryBalanceOf(address token, address account) private view returns (bool ok, uint256 balance) {
        if (token.code.length == 0) return (false, 0);
        try IERC20(token).balanceOf(account) returns (uint256 value) {
            return (true, value);
        } catch {
            return (false, 0);
        }
    }

    /// @dev Restricts UUPS implementation upgrades through the configured AccessManager.
    function _authorizeUpgrade(address) internal override restricted {}

    /// @dev Returns the ERC-7201 Router storage namespace.
    function _getRouterStorage() private pure returns (RouterStorage storage $) {
        assembly ("memory-safe") {
            $.slot := ROUTER_STORAGE_LOCATION
        }
    }
}
