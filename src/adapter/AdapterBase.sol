// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {StepContext} from "../router/libraries/StepContext.sol";

/// @notice Common validation only; protocol identities remain immutable deployment bindings.
abstract contract AdapterBase {
    error InvalidConfiguration();
    error InvalidPayload();
    error InvalidTokens();
    error InvalidAmount();
    error InvalidVenue();
    error IncompleteInput();
    error InvalidExecutionContext();

    function _validateInput(address input, address output, uint256 amount) internal pure {
        if (input == address(0) || output == address(0) || input == output) revert InvalidTokens();
        if (amount == 0) revert InvalidAmount();
    }
}

/// @dev Not an authorization sandbox: admitted delegatecalled code is trusted by the router Engine.
abstract contract ExecutorBase is AdapterBase {
    address private immutable SELF = address(this);

    function _requireExecution(address input, address output, uint256 amount) internal view {
        if (
            address(this) == SELF || StepContext.phase() != StepContext.SWAP || StepContext.executor() != SELF
                || StepContext.tokenIn() != input || StepContext.tokenOut() != output
                || StepContext.remaining() != amount
        ) revert InvalidExecutionContext();
        _validateInput(input, output, amount);
    }

    function _requireCallback() internal view {
        if (
            address(this) == SELF || StepContext.phase() != StepContext.CALLBACK || StepContext.executor() != SELF
                || msg.sender != StepContext.venue()
        ) revert InvalidExecutionContext();
    }
}
