// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {IAdapter} from "../interfaces/IAdapter.sol";

/// @title Shared Adapter security controls
/// @notice Binds an Adapter to one Router and manages exact ERC-20 approvals.
abstract contract BaseAdapter is IAdapter, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    uint8 internal constant INTEGRITY_ALLOWANCE_READ = 1;
    uint8 internal constant INTEGRITY_ALLOWANCE_NOT_ZERO = 2;
    uint8 internal constant INTEGRITY_ALLOWANCE_AMOUNT_MISMATCH = 5;
    uint8 internal constant INTEGRITY_ALLOWANCE_CLEANUP_FAILED = 6;

    address public immutable ROUTER;

    event AssetRescued(address indexed token, address indexed recipient, uint256 amount);

    error InvalidRouter(address router);
    error OnlyRouter(address caller);
    error BadRescueRecipient(address recipient);
    error RescueFailed(address token, address recipient, uint256 amount);

    /// @notice Deploys an Adapter bound permanently to one Router Proxy.
    /// @dev The nonzero Router is trusted as a deployment invariant.
    /// @param router_ Router authorized to execute swaps and rescue stranded assets.
    constructor(address router_) {
        if (router_ == address(0)) revert InvalidRouter(router_);
        ROUTER = router_;
    }

    /// @dev Restricts the annotated function to the immutable Router.
    modifier onlyRouter() {
        _checkRouter();
        _;
    }

    /// @dev Reverts unless the caller is the immutable Router.
    function _checkRouter() private view {
        if (msg.sender != ROUTER) revert OnlyRouter(msg.sender);
    }

    /// @inheritdoc IAdapter
    function rescueAsset(address token, address recipient, uint256 amount) external onlyRouter nonReentrant {
        if (recipient == address(0)) revert BadRescueRecipient(recipient);
        if (token == address(0)) {
            Address.sendValue(payable(recipient), amount);
        } else if (!IERC20(token).trySafeTransfer(recipient, amount)) {
            revert RescueFailed(token, recipient, amount);
        }
        emit AssetRescued(token, recipient, amount);
    }

    /// @dev Sets an exact, non-incremental allowance for a validated protocol executor.
    /// @param tokenIn ERC-20 token consumed by the executor.
    /// @param executor Protocol contract authorized to spend `tokenIn`.
    /// @param amountIn Exact allowance required for the current swap.
    function _setExactApproval(address tokenIn, address executor, uint256 amountIn) internal {
        IERC20 token = IERC20(tokenIn);
        uint256 currentAllowance = _allowanceOrRevert(token, executor);
        if (currentAllowance != 0) revert AdapterIntegrity(INTEGRITY_ALLOWANCE_NOT_ZERO);

        token.forceApprove(executor, amountIn);

        currentAllowance = _allowanceOrRevert(token, executor);
        if (currentAllowance != amountIn) {
            revert AdapterIntegrity(INTEGRITY_ALLOWANCE_AMOUNT_MISMATCH);
        }
    }

    /// @dev Clears an executor allowance and verifies that no residual approval remains.
    /// @param tokenIn ERC-20 token previously approved to the executor.
    /// @param executor Protocol contract whose allowance must be cleared.
    function _clearApproval(address tokenIn, address executor) internal {
        IERC20 token = IERC20(tokenIn);
        token.forceApprove(executor, 0);
        if (_allowanceOrRevert(token, executor) != 0) {
            revert AdapterIntegrity(INTEGRITY_ALLOWANCE_CLEANUP_FAILED);
        }
    }

    /// @dev Reads the current Adapter allowance and normalizes ordinary token reverts.
    function _allowanceOrRevert(IERC20 token, address executor) private view returns (uint256 currentAllowance) {
        if (address(token).code.length == 0) revert AdapterIntegrity(INTEGRITY_ALLOWANCE_READ);
        try token.allowance(address(this), executor) returns (uint256 value) {
            return value;
        } catch {
            revert AdapterIntegrity(INTEGRITY_ALLOWANCE_READ);
        }
    }
}
