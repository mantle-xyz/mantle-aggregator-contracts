// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Subset of IMantlePropAmmVenue used by the Mantle PropAMM adapter and its tests.
/// @dev Mirrors mantle-propamm-contracts feature/v4-step-curve @ 0501655,
///      src/interfaces/IMantlePropAmmVenue.sol.
interface IMantlePropAmmVenue {
    function factory() external view returns (address factoryAddress);

    function quote(address tokenIn, address tokenOut, uint256 amountIn) external view returns (uint256 amountOut);

    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        uint256 deadline
    ) external returns (uint256 amountOut);
}
