// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice ABI proposed for protocol adapter integration. No production Quoter/Executor is implemented here.
interface IProtocolQuoter {
    /// @dev Return exactly one ABI word. STATIC or sandboxed CALL is selected by the registry.
    function quoteExactIn(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data)
        external
        returns (uint256 amountOut);
}

interface IProtocolExecutor {
    /// @dev Delegatecalled by Engine. Use StepContext; output recipient is address(this).
    ///      Return values are ignored; Engine measures balances itself.
    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external;
    // Callback selectors are forwarded verbatim to the active executor, which verifies
    // its immutable protocol factory, expected selector, canonical venue and debt direction.
}
