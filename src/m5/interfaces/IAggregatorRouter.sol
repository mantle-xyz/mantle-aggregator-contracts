// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {SwapRequest, ResolvedExecution, ExecutionReceipt, FeePolicy, FeeProduct} from "./IM5Types.sol";

/// @notice Minimal M6/M7-facing ABI, independent of the Router implementation and its governance base classes.
interface IAggregatorRouter {
    function swap(SwapRequest calldata request, bytes calldata route) external payable returns (ExecutionReceipt memory);
    function executeOrder(ResolvedExecution calldata request, bytes calldata route)
        external
        returns (ExecutionReceipt memory);
    function getFeePolicy(bytes32 policyHash) external view returns (FeePolicy memory terms, bool enabled);
    function currentFeePolicy(FeeProduct product) external view returns (bytes32);
    function engine() external view returns (address);
    function registry() external view returns (address);
    function wrappedNative() external view returns (address);
    function orderManagerAllowed(address manager) external view returns (bool);
    function entryPaused(bool orderEntry) external view returns (bool);
}
