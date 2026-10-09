// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {IAdapterRegistry} from "./IAdapterRegistry.sol";

/// @notice Execution boundary called by Router and implemented by Engine.
interface IRouterEngine {
    function ROUTER() external view returns (address);
    function REGISTRY() external view returns (IAdapterRegistry);
    function FORMAT_VERSION() external view returns (uint8);
    function INTERFACE_VERSION() external view returns (uint32);
    function executionRevision() external view returns (uint64);
    function execute(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata route)
        external
        returns (uint256 grossAmountOut);
}
