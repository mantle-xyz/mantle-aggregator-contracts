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

    uint8 public constant HARD_MAX_CANDIDATES = 8;
    uint8 public constant HARD_MAX_ATTEMPTS = 4;

    /// @custom:storage-location erc7201:mantle.storage.AggregatorRouter
    struct RouterStorage {
        mapping(address adapter => bool enabled) adapterEnabled;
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

    /// @dev ERC-7201 slot derived from `mantle.storage.AggregatorRouter`.
    bytes32 private constant ROUTER_STORAGE_LOCATION =
        0xbc0696282caf46275bbbb189a0167195a1c98935dfc256613f9403f5c1069000;

    error AttemptFailed();

    /// @dev Disables initialization on the implementation contract.
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes the Router Proxy with its AccessManager authority.
    /// @param initialAuthority Deployed authority contract governing configuration, pause, rescue, and upgrades.
    function initialize(address initialAuthority) external initializer {
        if (initialAuthority == address(0) || initialAuthority.code.length == 0) {
            revert InvalidAuthority(initialAuthority);
        }
        __UUPSUpgradeable_init();
        __AccessManaged_init(initialAuthority);
        __Pausable_init();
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
        override
        nonReentrant
        whenNotPaused
        returns (uint256 actualAmountOut)
    {
        Candidate[] memory candidates = new Candidate[](1);
        candidates[0] = candidate;
        SwapParams memory p = params;
        _validateStructure(p, candidates);

        bool[] memory availability = _cacheAvailability(candidates);
        if (!availability[0]) revert CandidateUnavailable(0);

        (uint256 routerInputBase, uint256 recipientOutputBase) = _recordBaselinesAndPull(p, msg.sender);
        AttemptOutcome memory outcome = _callAttempt(p, candidates[0], routerInputBase, recipientOutputBase);
        if (!outcome.ok) {
            uint256 failureState = RouteResultCodec.setFailureCode(0, 0, RouteResultCodec.ATTEMPT_FAILED);
            revert AttemptsExhausted(failureState);
        }
        return _finalize(p, msg.sender, 0, 0, routerInputBase, recipientOutputBase, outcome.actualAmountOut);
    }

    /// @inheritdoc IMantleAggregatorRouter
    function swapViaCandidateWithFallback(
        SwapParams calldata params,
        Candidate calldata primary,
        Candidate[] calldata fallbacks,
        uint8 maxAttempts
    ) external override nonReentrant whenNotPaused returns (uint256 actualAmountOut) {
        Candidate[] memory candidates = new Candidate[](fallbacks.length + 1);
        candidates[0] = primary;
        for (uint256 i = 0; i < fallbacks.length; ++i) {
            candidates[i + 1] = fallbacks[i];
        }
        SwapParams memory p = params;
        _validateStructure(p, candidates);
        _validateMaxAttempts(maxAttempts, candidates.length);
        bool[] memory availability = _cacheAvailability(candidates);

        uint256 routerInputBase;
        uint256 recipientOutputBase;
        uint256 failureState;
        bool inputPulled;

        if (availability[0]) {
            (routerInputBase, recipientOutputBase) = _recordBaselinesAndPull(p, msg.sender);
            inputPulled = true;
            AttemptOutcome memory primaryOutcome = _callAttempt(p, candidates[0], routerInputBase, recipientOutputBase);
            if (primaryOutcome.ok) {
                return
                    _finalize(p, msg.sender, 0, 0, routerInputBase, recipientOutputBase, primaryOutcome.actualAmountOut);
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
            (routerInputBase, recipientOutputBase) = _recordBaselinesAndPull(p, msg.sender);
        }
        return _attemptRanked(
            p, candidates, evaluation, maxAttempts - 1, msg.sender, routerInputBase, recipientOutputBase, failureState
        );
    }

    /// @inheritdoc IMantleAggregatorRouter
    function swapBestOf(SwapParams calldata params, Candidate[] calldata candidates)
        external
        override
        nonReentrant
        whenNotPaused
        returns (uint256 actualAmountOut)
    {
        SwapParams memory p = params;
        Candidate[] memory candidateList = candidates;
        _validateStructure(p, candidateList);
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

        (uint256 routerInputBase, uint256 recipientOutputBase) = _recordBaselinesAndPull(p, msg.sender);
        return _attemptRanked(p, candidateList, evaluation, 1, msg.sender, routerInputBase, recipientOutputBase, 0);
    }

    /// @inheritdoc IMantleAggregatorRouter
    function swapBestOfWithFallback(SwapParams calldata params, Candidate[] calldata candidates, uint8 maxAttempts)
        external
        override
        nonReentrant
        whenNotPaused
        returns (uint256 actualAmountOut)
    {
        SwapParams memory p = params;
        Candidate[] memory candidateList = candidates;
        _validateStructure(p, candidateList);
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

        (uint256 routerInputBase, uint256 recipientOutputBase) = _recordBaselinesAndPull(p, msg.sender);
        return
            _attemptRanked(
                p, candidateList, evaluation, maxAttempts, msg.sender, routerInputBase, recipientOutputBase, 0
            );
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
        Candidate[] memory candidates,
        Evaluation memory evaluation,
        uint8 attemptBudget,
        address payer,
        uint256 routerInputBase,
        uint256 recipientOutputBase,
        uint256 failureState
    ) private returns (uint256 actualAmountOut) {
        uint8 attempted;
        for (uint8 rank = 0; rank < evaluation.eligibleCount && attempted < attemptBudget; ++rank) {
            uint8 candidateIndex = evaluation.rankedEligible[rank];
            ++attempted;
            AttemptOutcome memory outcome =
                _callAttempt(p, candidates[candidateIndex], routerInputBase, recipientOutputBase);
            if (outcome.ok) {
                return _finalize(
                    p,
                    payer,
                    candidateIndex,
                    failureState,
                    routerInputBase,
                    recipientOutputBase,
                    outcome.actualAmountOut
                );
            }
            failureState =
                RouteResultCodec.setFailureCode(failureState, candidateIndex, RouteResultCodec.ATTEMPT_FAILED);
        }
        revert AttemptsExhausted(failureState);
    }

    /// @dev Executes one self-call rollback boundary without copying failure returndata.
    function _callAttempt(
        SwapParams memory p,
        Candidate memory candidate,
        uint256 routerInputBase,
        uint256 recipientOutputBase
    ) private returns (AttemptOutcome memory outcome) {
        try this.executeAttempt(p, candidate, routerInputBase, recipientOutputBase) returns (uint256 actualAmountOut) {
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

    /// @dev Records settlement baselines and pulls the exact input amount from the payer.
    function _recordBaselinesAndPull(SwapParams memory p, address payer)
        private
        returns (uint256 routerInputBase, uint256 recipientOutputBase)
    {
        recipientOutputBase = _balanceOrRevert(p.tokenOut, p.recipient);
        routerInputBase = _balanceOrRevert(p.tokenIn, address(this));
        if (!IERC20(p.tokenIn).trySafeTransferFrom(payer, address(this), p.amountIn)) {
            revert TokenCallFailed(p.tokenIn, IERC20.transferFrom.selector);
        }
        uint256 routerInputAfter = _balanceOrRevert(p.tokenIn, address(this));
        if (routerInputAfter < routerInputBase || routerInputAfter - routerInputBase != p.amountIn) {
            uint256 actual = routerInputAfter < routerInputBase ? 0 : routerInputAfter - routerInputBase;
            revert UnexpectedInputDelta(address(this), p.amountIn, actual);
        }
    }

    /// @dev Verifies final balances, emits the route result, and returns the settled output.
    function _finalize(
        SwapParams memory p,
        address payer,
        uint8 executedIndex,
        uint256 failureState,
        uint256 routerInputBase,
        uint256 recipientOutputBase,
        uint256 attemptedAmountOut
    ) private returns (uint256 actualAmountOut) {
        uint256 routerInputAfter = _balanceOrRevert(p.tokenIn, address(this));
        if (routerInputAfter != routerInputBase) {
            revert UnexpectedResidualInput(address(this), routerInputBase, routerInputAfter);
        }
        uint256 recipientOutputAfter = _balanceOrRevert(p.tokenOut, p.recipient);
        if (recipientOutputAfter < recipientOutputBase) revert FinalSettlementFailed();
        actualAmountOut = recipientOutputAfter - recipientOutputBase;
        if (actualAmountOut < p.minAmountOut || actualAmountOut != attemptedAmountOut) {
            revert FinalSettlementFailed();
        }

        uint256 routeResult = RouteResultCodec.encode(executedIndex, failureState);
        emit RouteExecuted(
            p.routingId, payer, p.recipient, p.tokenIn, p.tokenOut, p.amountIn, actualAmountOut, routeResult
        );
    }

    /// @dev Validates route parameters and Candidate uniqueness before external calls.
    function _validateStructure(SwapParams memory p, Candidate[] memory candidates) private view {
        if (block.timestamp > p.deadline) revert DeadlineExpired(p.deadline, block.timestamp);
        if (p.tokenIn == address(0) || p.tokenOut == address(0)) revert ZeroToken();
        if (p.tokenIn == p.tokenOut) revert SameToken();
        if (p.amountIn == 0) revert ZeroAmountIn();
        if (p.minAmountOut == 0) revert ZeroMinAmountOut();
        if (p.recipient == address(0) || p.recipient == address(this)) {
            revert BadRecipient(p.recipient);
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
            if (p.recipient == candidate.adapter || p.recipient == candidate.venue) {
                revert BadRecipient(p.recipient);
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
