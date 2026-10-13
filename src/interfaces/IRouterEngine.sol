// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {IAdapterRegistry} from "./IAdapterRegistry.sol";

/// @notice Execution boundary called by Router and implemented by Engine.
interface IRouterEngine {
    /// @notice Actual amounts for a completed instruction with nonzero input.
    /// @dev Indices are zero-based; candidate 0 is the fixed source or JIT baseline.
    event HopExecuted(
        uint16 instructionIndex, uint8 candidateIndex, uint16 adapterId, uint256 amountIn, uint256 amountOut
    );

    function ROUTER() external view returns (address);
    function REGISTRY() external view returns (IAdapterRegistry);
    function FORMAT_VERSION() external view returns (uint8);
    function INTERFACE_VERSION() external view returns (uint32);
    /// @notice Fixed at 1 for immutable Engines; replacement is identified by its new address.
    function executionRevision() external view returns (uint64);
    function execute(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata route)
        external
        returns (uint256 grossAmountOut);
}
