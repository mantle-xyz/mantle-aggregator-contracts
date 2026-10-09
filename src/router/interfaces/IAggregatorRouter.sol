// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {SwapRequest, ExecutionReceipt, FeePolicy, FeeProduct} from "./RouterTypes.sol";

/// @notice Phase-one swap and prepare ABI. Strategy entrypoints are outside this release.
interface IAggregatorRouter {
    function swap(SwapRequest calldata request, bytes calldata route) external payable returns (ExecutionReceipt memory);
    function getFeePolicy(bytes32 policyHash) external view returns (FeePolicy memory terms, bool enabled);
    function currentFeePolicy(FeeProduct product) external view returns (bytes32);
    function executionVersion() external view returns (bytes32);
    function engine() external view returns (address);
    function registry() external view returns (address);
    function wrappedNative() external view returns (address);
    function governance() external view returns (address);
    function paused() external view returns (bool);
    function executionActive() external view returns (bool);
}
