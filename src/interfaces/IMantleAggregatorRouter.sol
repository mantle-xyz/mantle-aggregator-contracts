// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice One protocol execution option supplied to the Router.
/// @param adapter Governance-enabled Adapter that understands the venue ABI.
/// @param venue Protocol-specific pool or venue validated by the Adapter.
struct Candidate {
    address adapter;
    address venue;
}

/// @notice Parameters shared by every Candidate in one exact-input route.
/// @param routingId Off-chain correlation identifier emitted in route events.
/// @param tokenIn ERC-20 token supplied by the payer.
/// @param tokenOut ERC-20 token expected by the recipient.
/// @param amountIn Exact input amount.
/// @param minAmountOut Global minimum recipient output for every attempt.
/// @param deadline Latest timestamp at which the route may execute.
/// @param recipient Address receiving `tokenOut` directly from the protocol.
struct SwapParams {
    bytes32 routingId;
    address tokenIn;
    address tokenOut;
    uint256 amountIn;
    uint256 minAmountOut;
    uint256 deadline;
    address recipient;
}

/// @title Mantle Aggregator Router interface
/// @notice Exposes direct, best-of, and bounded-fallback exact-input routes.
interface IMantleAggregatorRouter {
    /// @notice Reports execution-time quote results and the initially selected eligible Candidate.
    /// @dev Decode the selected index as `uint8(evaluationResult)`.
    /// Decode Candidate `i` as `uint8((evaluationResult >> (8 + i * 2)) & 3)`.
    /// Codes are 0 not evaluated, 1 Adapter disabled, 2 quote call failed, and 3 quote returned.
    /// @param routingId Off-chain correlation identifier supplied in the route parameters.
    /// @param quotes Quote value by calldata Candidate index; use `evaluationResult` when an entry is zero.
    /// @param evaluationResult Selected index in the low byte, followed by one two-bit code per Candidate.
    event CandidatesEvaluated(bytes32 indexed routingId, uint256[] quotes, uint256 evaluationResult);

    event RouteExecuted(
        bytes32 indexed routingId,
        address indexed payer,
        address indexed recipient,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 actualAmountOut,
        uint256 routeResult
    );

    event AdapterStatusUpdated(address indexed adapter, bool enabled);
    event AssetRescued(address indexed token, address indexed recipient, uint256 amount);

    error DeadlineExpired(uint256 deadline, uint256 currentTimestamp);
    error ZeroToken();
    error ZeroAmountIn();
    error ZeroMinAmountOut();
    error SameToken();
    error BadRecipient(address recipient);
    error EmptyCandidates();
    error TooManyCandidates(uint256 supplied, uint256 maximum);
    error InvalidMaxAttempts(uint256 supplied, uint256 candidateCount, uint256 maximum);
    error InvalidCandidate(uint8 candidateIndex, address adapter, address venue);
    error DuplicateCandidate(uint8 firstIndex, uint8 secondIndex);
    error CandidateUnavailable(uint8 candidateIndex);
    error NoEligibleCandidate();
    error AttemptsExhausted(uint256 failureState);
    error TokenCallFailed(address token, bytes4 selector);
    error BalanceReadFailed(address token, address account);
    error UnexpectedInputDelta(address account, uint256 expected, uint256 actual);
    error UnexpectedResidualInput(address account, uint256 expectedBalance, uint256 actualBalance);
    error OnlySelf();
    error FinalSettlementFailed();
    error InvalidAdapter(address adapter);
    error AdapterCodeMissing(address adapter);
    error AdapterRescueFailed(address adapter);
    error InvalidAuthority(address authority);

    /// @notice Executes one caller-selected Candidate without quoting it first.
    /// @param params Exact-input swap parameters.
    /// @param candidate Adapter and venue to execute.
    /// @return actualAmountOut Recipient balance increase produced by the swap.
    function swapViaCandidate(SwapParams calldata params, Candidate calldata candidate)
        external
        returns (uint256 actualAmountOut);

    /// @notice Executes a primary Candidate first, then quotes and ranks fallbacks only after it fails or is unavailable.
    /// @param params Exact-input swap parameters.
    /// @param primary Candidate attempted without a preceding quote.
    /// @param fallbacks Candidates quoted and ranked only if the primary fails recoverably or is unavailable.
    /// @param maxAttempts Maximum total execution attempts, including the primary.
    /// @return actualAmountOut Recipient balance increase produced by the successful attempt.
    function swapViaCandidateWithFallback(
        SwapParams calldata params,
        Candidate calldata primary,
        Candidate[] calldata fallbacks,
        uint8 maxAttempts
    ) external returns (uint256 actualAmountOut);

    /// @notice Quotes all Candidates at execution time and executes the highest-ranked eligible Candidate once.
    /// @param params Exact-input swap parameters.
    /// @param candidates Bounded Candidate set to quote and rank.
    /// @return actualAmountOut Recipient balance increase produced by the selected Candidate.
    function swapBestOf(SwapParams calldata params, Candidate[] calldata candidates)
        external
        returns (uint256 actualAmountOut);

    /// @notice Quotes and ranks all Candidates, then attempts them in order after failed attempts roll back.
    /// @param params Exact-input swap parameters.
    /// @param candidates Bounded Candidate set to quote, rank, and execute.
    /// @param maxAttempts Maximum number of ranked Candidates that may be attempted.
    /// @return actualAmountOut Recipient balance increase produced by the successful attempt.
    function swapBestOfWithFallback(SwapParams calldata params, Candidate[] calldata candidates, uint8 maxAttempts)
        external
        returns (uint256 actualAmountOut);
}
