// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

enum FeeProduct {
    NONE,
    SPOT
}

struct FeePolicy {
    FeeProduct product;
    uint16 feeBps;
    address feeRecipient;
}

struct SwapRequest {
    address tokenIn;
    address tokenOut;
    uint256 amountIn;
    uint256 minAmountOut;
    address recipient;
    uint256 deadline;
    bytes32 expectedFeePolicyHash;
    bytes32 expectedExecutionVersion;
}

/// @notice Single-swap cash movements. Amounts are raw token units.
struct ExecutionReceipt {
    bytes32 executionVersion;
    bytes32 routeHash;
    address payer;
    address recipient;
    address tokenIn;
    address tokenOut;
    uint256 amountIn;
    bytes32 feePolicyHash;
    address feeToken;
    uint256 grossAmountOut;
    uint256 feeAmount;
    uint256 netAmountOut;
}
