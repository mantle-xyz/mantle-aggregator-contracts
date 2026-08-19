// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title Aggregator quote interface
/// @notice Returns an execution-time exact-input quote for one validated venue.
interface IQuoter {
    /// @notice Quotes an exact-input swap without leaving persistent protocol state changes.
    /// @param venue Protocol venue interpreted and validated by the Adapter.
    /// @param tokenIn Token supplied by the swap payer.
    /// @param tokenOut Token expected by the recipient.
    /// @param amountIn Exact input amount.
    /// @return amountOut Expected output amount at the current execution state.
    function quote(address venue, address tokenIn, address tokenOut, uint256 amountIn)
        external
        returns (uint256 amountOut);
}

/// @title Aggregator protocol Adapter
/// @notice Validates and executes swaps against one protocol family for the Router.
interface IAdapter is IQuoter {
    error AdapterExecutionFailed();
    error AdapterIntegrity(uint8 code);

    /// @notice Executes an exact-input swap through a validated venue.
    /// @param venue Protocol venue interpreted and validated by the Adapter.
    /// @param tokenIn Token already transferred to the Adapter by the Router.
    /// @param tokenOut Token expected by the recipient.
    /// @param amountIn Exact input amount available for this attempt.
    /// @param minAmountOut Minimum acceptable recipient output.
    /// @param deadline Latest timestamp at which execution may succeed.
    /// @param recipient Address receiving `tokenOut` directly from the protocol.
    function exec(
        address venue,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        uint256 deadline,
        address recipient
    ) external;

    /// @notice Transfers an explicitly specified stranded asset amount under Router governance.
    /// @param token ERC-20 token to rescue, or the zero address for native currency.
    /// @param recipient Address receiving the rescued asset.
    /// @param amount Exact amount to rescue.
    function rescueAsset(address token, address recipient, uint256 amount) external;
}
