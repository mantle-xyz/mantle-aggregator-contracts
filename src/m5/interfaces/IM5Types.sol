// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

enum FeeProduct {
    NONE,
    SPOT,
    STRATEGY
}

struct FeePolicy {
    FeeProduct product;
    uint16 feeBps;
    address feeRecipient;
}

struct FeeBinding {
    bytes32 policyHash;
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
}

/// @dev M6 authenticates the order and owns replay/progress protection. M5 echoes its identities.
struct ResolvedExecution {
    bytes32 orderHash;
    bytes32 executionKey;
    address tokenIn;
    address tokenOut;
    uint256 amountIn;
    uint256 minAmountOut;
    address recipient;
    uint256 deadline;
    FeeBinding fee;
}

struct ExecutionReceipt {
    bytes32 orderHash;
    bytes32 executionKey;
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
