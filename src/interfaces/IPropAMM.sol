// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IMantlePropAmmFactory {
    /// @notice Resolves the registered direction and current Active Pool for an unordered token pair.
    /// @param tokenA One token in the market.
    /// @param tokenB The other token in the market.
    /// @return pool Current Active Pool, or the zero address when none is available.
    /// @return pairId Registered directional Base/Quote identifier, or zero when the market is unknown.
    function resolveActivePool(address tokenA, address tokenB) external view returns (address pool, bytes32 pairId);
}

interface IMantlePropAmmPool {
    /// @notice Returns the directional Base/Quote identifier fixed at deployment.
    function pairId() external view returns (bytes32);

    /// @notice Returns the Pool's Base token.
    function baseToken() external view returns (address);

    /// @notice Returns the Pool's Quote token.
    function quoteToken() external view returns (address);

    /// @notice Quotes an exact-input swap from the latest validated PUR state without changing Pool state.
    /// @param tokenIn Base or Quote token supplied by the caller.
    /// @param amountIn Exact amount of `tokenIn` to quote.
    /// @return amountOut Estimated output after the LP fee.
    /// @return updateTimestamp PUR update timestamp used by the quote.
    /// @return stateHash Hash of the PUR state used by the quote.
    function quoteExactInput(address tokenIn, uint256 amountIn)
        external
        view
        returns (uint256 amountOut, uint32 updateTimestamp, bytes32 stateHash);

    /// @notice Executes an exact-input swap after re-reading and validating the latest PUR state.
    /// @param tokenIn Base or Quote token pulled from the caller.
    /// @param amountIn Exact input amount.
    /// @param minAmountOut Minimum acceptable output.
    /// @param deadline Latest executable timestamp; equality remains valid.
    /// @param recipient Address receiving the output token.
    /// @return amountOut Actual output reported by the Pool.
    function swapExactInput(
        address tokenIn,
        uint256 amountIn,
        uint256 minAmountOut,
        uint256 deadline,
        address recipient
    ) external returns (uint256 amountOut);
}
