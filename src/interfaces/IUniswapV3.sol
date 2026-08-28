// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title Uniswap V3 factory interface
/// @notice Resolves canonical pools for token pairs and fee tiers.
interface IUniswapV3Factory {
    /// @notice Returns the canonical pool for a token pair and fee tier.
    /// @param tokenA One token in the pair.
    /// @param tokenB The other token in the pair.
    /// @param fee The pool fee tier in hundredths of a basis point.
    /// @return pool The canonical pool, or the zero address when none exists.
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address pool);
}

/// @title Uniswap V3 pool fee interface
/// @notice Exposes the fee tier used to resolve a candidate through the canonical factory.
interface IUniswapV3Pool {
    /// @notice Returns the pool fee tier in hundredths of a basis point.
    /// @return The pool fee tier.
    function fee() external view returns (uint24);
}

/// @title Uniswap V3 periphery immutable state interface
/// @notice Exposes the canonical factory bound to a periphery deployment.
interface IUniswapV3PeripheryImmutableState {
    /// @notice Returns the Uniswap V3 factory used by the periphery contract.
    /// @return The canonical factory address.
    function factory() external view returns (address);
}

/// @title Uniswap V3 QuoterV2 interface
/// @notice Simulates exact-input swaps against a single V3 pool.
interface IQuoterV2 is IUniswapV3PeripheryImmutableState {
    /// @notice Parameters for a single-pool exact-input quote.
    struct QuoteExactInputSingleParams {
        /// @notice Token supplied by the caller.
        address tokenIn;
        /// @notice Token returned by the pool.
        address tokenOut;
        /// @notice Exact amount of tokenIn to quote.
        uint256 amountIn;
        /// @notice Pool fee tier in hundredths of a basis point.
        uint24 fee;
        /// @notice Optional price limit; zero selects the protocol default.
        uint160 sqrtPriceLimitX96;
    }

    /// @notice Simulates an exact-input swap through one V3 pool.
    /// @dev The canonical QuoterV2 implementation is not view and should be invoked with CALL.
    /// @param params Token pair, input amount, fee tier, and optional price limit.
    /// @return amountOut Expected output amount.
    /// @return sqrtPriceX96After Pool square-root price after the simulated swap.
    /// @return initializedTicksCrossed Number of initialized ticks crossed by the simulated swap.
    /// @return gasEstimate Gas consumed by the simulated pool swap.
    function quoteExactInputSingle(QuoteExactInputSingleParams memory params)
        external
        returns (uint256 amountOut, uint160 sqrtPriceX96After, uint32 initializedTicksCrossed, uint256 gasEstimate);
}

/// @title Uniswap V3 SwapRouter02 swap interface
/// @notice Executes exact-input swaps against a single V3 pool.
/// @dev SwapRouter02's `IV3SwapRouter`, not the legacy `SwapRouter`: dropping `deadline` moves the
/// selector from `0x414bf389` to `0x04e45aaf`, so a legacy fork needs its own Adapter rather than a
/// reconfigured one. Nothing is lost, since the Router rejects an expired deadline before quoting.
interface IV3SwapRouter is IUniswapV3PeripheryImmutableState {
    /// @notice Parameters for a single-pool exact-input swap.
    struct ExactInputSingleParams {
        /// @notice Token supplied by the caller.
        address tokenIn;
        /// @notice Token returned by the pool.
        address tokenOut;
        /// @notice Pool fee tier in hundredths of a basis point.
        uint24 fee;
        /// @notice Address receiving tokenOut.
        address recipient;
        /// @notice Exact amount of tokenIn to swap.
        uint256 amountIn;
        /// @notice Minimum acceptable tokenOut amount.
        uint256 amountOutMinimum;
        /// @notice Optional price limit; zero selects the protocol default.
        uint160 sqrtPriceLimitX96;
    }

    /// @notice Executes an exact-input swap through one V3 pool.
    /// @param params Token pair, recipient, amounts, fee tier, and optional price limit.
    /// @return amountOut Actual output amount produced by the swap.
    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}
