// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title Wrapped native token interface
/// @notice The WETH9 subset the Router needs to wrap and unwrap native currency.
/// @dev Deliberately minimal. The Router treats the wrapped native token as a
/// plain ERC-20 everywhere else and only reaches for these two entrypoints at the
/// funding and settlement edge.
interface IWrappedNative {
    /// @notice Wraps the attached native value into an equal amount of wrapped token.
    function deposit() external payable;

    /// @notice Burns wrapped token from the caller and returns the native currency.
    /// @param amount Exact wrapped amount to unwrap.
    function withdraw(uint256 amount) external;
}
