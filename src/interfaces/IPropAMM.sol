// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title Mantle Prop AMM Venue interface
/// @notice Exposes the stable quote and swap entrypoints used by aggregators.
interface IMantlePropAmmVenue {
    /// @notice Quotes an exact-input swap through the current Active Pool.
    /// @param tokenIn Token supplied by the caller.
    /// @param tokenOut Token expected from the Active Pool.
    /// @param amountIn Exact input amount to quote.
    /// @return amountOut Expected output amount.
    function quote(address tokenIn, address tokenOut, uint256 amountIn) external view returns (uint256 amountOut);

    /// @notice Executes an exact-input swap through the current Active Pool.
    /// @param tokenIn Token pulled from the caller.
    /// @param tokenOut Token sent to the recipient.
    /// @param amountIn Exact input amount.
    /// @param minAmountOut Minimum acceptable output amount.
    /// @param recipient Address receiving the output token.
    /// @param deadline Latest timestamp at which the swap may execute.
    /// @return amountOut Actual output amount.
    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        uint256 deadline
    ) external returns (uint256 amountOut);

    /// @notice Returns the immutable Factory used for Active Pool discovery.
    /// @return factoryAddress Canonical Mantle Prop AMM Factory.
    function factory() external view returns (address factoryAddress);
}
