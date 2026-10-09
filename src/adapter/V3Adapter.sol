// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AdapterBase, ExecutorBase} from "./AdapterBase.sol";
import {IV3Factory, IV3Pool} from "./interfaces/IV3.sol";
import {IProtocolQuoter, IProtocolExecutor} from "../router/interfaces/IProtocolAdapter.sol";
import {StepContext} from "../router/libraries/StepContext.sol";

abstract contract V3Binding is AdapterBase {
    address public immutable FACTORY;
    bytes4 public immutable CALLBACK_SELECTOR;
    bytes4 internal constant UNI = bytes4(keccak256("uniswapV3SwapCallback(int256,int256,bytes)"));
    bytes4 internal constant AGNI = bytes4(keccak256("agniSwapCallback(int256,int256,bytes)"));
    bytes4 internal constant FUSION = bytes4(keccak256("fusionXV3SwapCallback(int256,int256,bytes)"));
    error InvalidCallback();

    constructor(address factory, bytes4 callbackSelector) {
        if (
            factory.code.length == 0
                || (callbackSelector != UNI && callbackSelector != AGNI && callbackSelector != FUSION)
        ) {
            revert InvalidConfiguration();
        }
        FACTORY = factory;
        CALLBACK_SELECTOR = callbackSelector;
    }

    function _resolve(address input, address output, uint256 amount, bytes calldata data)
        internal
        view
        returns (IV3Pool pool, bool zeroForOne)
    {
        _validateInput(input, output, amount);
        if (amount > uint256(type(int256).max)) revert InvalidAmount();
        if (data.length != 3) revert InvalidPayload();
        uint24 fee = uint24(bytes3(data));
        pool = IV3Pool(IV3Factory(FACTORY).getPool(input, output, fee));
        if (address(pool).code.length == 0) revert InvalidVenue();
        zeroForOne = input < output;
        (address token0, address token1) = zeroForOne ? (input, output) : (output, input);
        if (pool.token0() != token0 || pool.token1() != token1 || pool.fee() != fee) revert InvalidVenue();
    }

    function _limit(bool zeroForOne) internal pure returns (uint160) {
        return zeroForOne ? uint160(4295128740) : uint160(1461446703485210103287273052203988822378723970341);
    }

    function _deltas(bool zeroForOne, int256 amount0, int256 amount1)
        internal
        pure
        returns (uint256 debt, uint256 output)
    {
        (int256 inputDelta, int256 outputDelta) = zeroForOne ? (amount0, amount1) : (amount1, amount0);
        if (inputDelta <= 0 || outputDelta > 0) revert InvalidCallback();
        debt = uint256(inputDelta);
        // This form also represents the magnitude of type(int256).min safely.
        output = outputDelta == 0 ? 0 : uint256(-(outputDelta + 1)) + 1;
    }
}

/// @notice Standalone CALL quoter; the optimistic swap always rolls back in its authenticated callback.
/// @dev Registry mode must be SANDBOX_CALL. Each protocol uses a separate immutable deployment binding.
contract V3Quoter is V3Binding, IProtocolQuoter {
    address private immutable SELF = address(this);
    address private transient activePool;
    bool private transient activeZeroForOne;
    uint256 private transient activeAmount;
    error QuoteResult(uint256 amountIn, uint256 amountOut);
    error UnexpectedSwapSuccess();

    constructor(address factory, bytes4 callbackSelector) V3Binding(factory, callbackSelector) {}

    function quoteExactIn(address input, address output, uint256 amount, bytes calldata data)
        external
        returns (uint256 amountOut)
    {
        if (address(this) != SELF || activePool != address(0)) revert InvalidExecutionContext();
        (IV3Pool pool, bool zeroForOne) = _resolve(input, output, amount, data);
        activePool = address(pool);
        activeZeroForOne = zeroForOne;
        activeAmount = amount;
        try pool.swap(address(this), zeroForOne, int256(amount), _limit(zeroForOne), "") returns (int256, int256) {
            revert UnexpectedSwapSuccess();
        } catch (bytes memory reason) {
            activePool = address(0);
            activeZeroForOne = false;
            activeAmount = 0;
            if (reason.length != 68 || bytes4(reason) != QuoteResult.selector) {
                assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
            }
            uint256 paid;
            assembly ("memory-safe") {
                paid := mload(add(reason, 36))
                amountOut := mload(add(reason, 68))
            }
            if (paid != amount) revert IncompleteInput();
        }
    }

    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata data) external view {
        _callback(amount0, amount1, data);
    }

    function agniSwapCallback(int256 amount0, int256 amount1, bytes calldata data) external view {
        _callback(amount0, amount1, data);
    }

    function fusionXV3SwapCallback(int256 amount0, int256 amount1, bytes calldata data) external view {
        _callback(amount0, amount1, data);
    }

    function _callback(int256 amount0, int256 amount1, bytes calldata data) private view {
        if (
            address(this) != SELF || activePool == address(0) || msg.sender != activePool
                || msg.sig != CALLBACK_SELECTOR || data.length != 0
        ) {
            revert InvalidCallback();
        }
        (uint256 debt, uint256 output) = _deltas(activeZeroForOne, amount0, amount1);
        if (debt != activeAmount) revert IncompleteInput();
        revert QuoteResult(debt, output);
    }
}

contract V3Executor is V3Binding, ExecutorBase, IProtocolExecutor {
    constructor(address factory, bytes4 callbackSelector) V3Binding(factory, callbackSelector) {}

    function swap(address input, address output, uint256 amount, bytes calldata data) external {
        _requireExecution(input, output, amount);
        (IV3Pool pool, bool zeroForOne) = _resolve(input, output, amount, data);
        StepContext.bindVenue(address(pool));
        pool.swap(address(this), zeroForOne, int256(amount), _limit(zeroForOne), "");
    }

    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata data) external {
        _callback(amount0, amount1, data);
    }

    function agniSwapCallback(int256 amount0, int256 amount1, bytes calldata data) external {
        _callback(amount0, amount1, data);
    }

    function fusionXV3SwapCallback(int256 amount0, int256 amount1, bytes calldata data) external {
        _callback(amount0, amount1, data);
    }

    function _callback(int256 amount0, int256 amount1, bytes calldata data) private {
        _requireCallback();
        if (msg.sig != CALLBACK_SELECTOR || data.length != 0) revert InvalidCallback();
        address input = StepContext.tokenIn();
        (uint256 debt,) = _deltas(input < StepContext.tokenOut(), amount0, amount1);
        StepContext.pay(input, StepContext.venue(), debt);
    }
}
