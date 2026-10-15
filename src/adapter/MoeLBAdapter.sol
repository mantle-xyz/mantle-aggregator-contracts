// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AdapterBase, ExecutorBase} from "./AdapterBase.sol";
import {IMoeLBFactory, IMoeLBPair} from "./interfaces/IMoe.sol";
import {IProtocolQuoter, IProtocolExecutor} from "../interfaces/IProtocolAdapter.sol";
import {StepContext} from "../engine/libraries/StepContext.sol";

abstract contract MoeLBBinding is AdapterBase {
    address public immutable FACTORY;

    constructor(address factory) {
        if (factory.code.length == 0) revert InvalidConfiguration();
        FACTORY = factory;
    }

    function _resolve(address input, address output, uint256 amount, bytes calldata data)
        internal
        view
        returns (IMoeLBPair pair, bool swapForY)
    {
        _validateInput(input, output, amount);
        if (amount > type(uint128).max) revert InvalidAmount();
        if (data.length != 2) revert InvalidPayload();
        uint16 binStep = uint16(bytes2(data));
        if (binStep == 0) revert InvalidPayload();
        IMoeLBFactory.LBPairInformation memory info =
            IMoeLBFactory(FACTORY).getLBPairInformation(input, output, uint256(binStep));
        if (info.LBPair.code.length == 0 || info.ignoredForRouting || info.binStep != binStep) revert InvalidVenue();
        pair = IMoeLBPair(info.LBPair);
        address x = pair.getTokenX();
        address y = pair.getTokenY();
        if (pair.getBinStep() != binStep) revert InvalidVenue();
        if (input == x && output == y) swapForY = true;
        else if (input != y || output != x) revert InvalidTokens();
    }
}

/// @notice STATIC quote using LB 2.2's native bin/fee calculation.
contract MoeLBQuoter is MoeLBBinding, IProtocolQuoter {
    constructor(address factory) MoeLBBinding(factory) {}

    function quoteExactIn(address input, address output, uint256 amount, bytes calldata data)
        external
        view
        returns (uint256)
    {
        (IMoeLBPair pair, bool swapForY) = _resolve(input, output, amount, data);
        (uint128 left, uint128 out,) = pair.getSwapOut(uint128(amount), swapForY);
        if (left != 0) revert IncompleteInput();
        // Fees can consume the whole input, but the pool rejects a swap with no output.
        if (out == 0) revert InvalidAmount();
        return out;
    }
}

contract MoeLBExecutor is MoeLBBinding, ExecutorBase, IProtocolExecutor {
    constructor(address factory) MoeLBBinding(factory) {}

    function swap(address input, address output, uint256 amount, bytes calldata data) external {
        _requireExecution(input, output, amount);
        (IMoeLBPair pair, bool swapForY) = _resolve(input, output, amount, data);
        StepContext.bindVenue(address(pair));
        StepContext.pay(input, address(pair), amount);
        pair.swap(swapForY, address(this));
    }
}
