// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @notice Shared executor/engine transient ABI v1. Delegatecalled executors use these helpers.
/// @dev Trusted code boundary, NOT a sandbox for malicious delegatecall code.
library StepContext {
    using SafeERC20 for IERC20;
    uint256 internal constant IDLE = 0;
    uint256 internal constant QUOTE = 1;
    uint256 internal constant SWAP = 2;
    uint256 internal constant CALLBACK = 3;
    uint256 internal constant CLEANUP = 4;
    bytes32 internal constant ROOT = keccak256("mantle.aggregator.step.v1");
    // Slot = keccak256(abi.encode(ROOT, field)): 0 phase, 1 executor, 2 tokenIn,
    // 3 tokenOut, 4 remaining, 5 venue, 6 approval flag, 7 router.
    error BadStepContext();
    error PaymentBudgetExceeded();
    error ResidualApproval();

    function key(uint256 field) private pure returns (bytes32) {
        return keccak256(abi.encode(ROOT, field));
    }

    function load(uint256 field) internal view returns (uint256 value) {
        bytes32 slot = key(field);
        assembly ("memory-safe") { value := tload(slot) }
    }

    function store(uint256 field, uint256 value) private {
        bytes32 slot = key(field);
        assembly ("memory-safe") { tstore(slot, value) }
    }

    function phase() internal view returns (uint256) {
        return load(0);
    }

    function executor() internal view returns (address) {
        return address(uint160(load(1)));
    }

    function venue() internal view returns (address) {
        return address(uint160(load(5)));
    }

    function tokenIn() internal view returns (address) {
        return address(uint160(load(2)));
    }

    function tokenOut() internal view returns (address) {
        return address(uint160(load(3)));
    }

    function remaining() internal view returns (uint256) {
        return load(4);
    }

    function beginQuote() internal {
        if (phase() != IDLE) revert BadStepContext();
        store(0, QUOTE);
    }

    function endQuote() internal {
        if (phase() != QUOTE) revert BadStepContext();
        store(0, IDLE);
    }

    function open(address implementation, address input, address output, uint256 amount, address router) internal {
        if (phase() != IDLE) revert BadStepContext();
        store(1, uint160(implementation));
        store(2, uint160(input));
        store(3, uint160(output));
        store(4, amount);
        store(7, uint160(router));
        store(0, SWAP);
    }

    /// @dev The executor derives the canonical venue from immutable protocol configuration.
    function bindVenue(address target) internal {
        if (
            phase() != SWAP || venue() != address(0) || target.code.length == 0 || target == address(this)
                || target == address(uint160(load(7))) || target == tokenIn() || target == tokenOut()
        ) revert BadStepContext();
        store(5, uint160(target));
    }

    function spend(address token, address recipient, uint256 amount) private {
        uint256 p = phase();
        if (
            (p != SWAP && p != CALLBACK) || token != tokenIn() || recipient == address(0) || recipient != venue()
                || amount == 0
        ) revert BadStepContext();
        uint256 budget = remaining();
        if (amount > budget) revert PaymentBudgetExceeded();
        store(4, budget - amount); // checks-effects-interactions, including token callbacks
    }

    function pay(address token, address recipient, uint256 amount) internal {
        spend(token, recipient, amount);
        IERC20(token).safeTransfer(recipient, amount);
    }

    function approveExact(address token, address spender, uint256 amount) internal {
        if (phase() != SWAP || load(6) != 0) revert BadStepContext();
        if (IERC20(token).allowance(address(this), spender) != 0) revert ResidualApproval();
        spend(token, spender, amount);
        store(6, 1);
        IERC20(token).forceApprove(spender, amount);
    }

    function enterCallback(address sender) internal returns (address activeExecutor) {
        if (phase() != SWAP || sender != venue() || sender == address(0)) revert BadStepContext();
        activeExecutor = executor();
        store(0, CALLBACK); // nested callbacks, including token reentrancy, are forbidden
    }

    function leaveCallback() internal {
        if (phase() != CALLBACK) revert BadStepContext();
        store(0, SWAP);
    }

    function close() internal {
        if (phase() != SWAP) revert BadStepContext();
        store(0, CLEANUP);
        address target = venue();
        if (load(6) != 0) IERC20(tokenIn()).forceApprove(target, 0);
        if (target != address(0) && IERC20(tokenIn()).allowance(address(this), target) != 0) {
            revert ResidualApproval();
        }
        for (uint256 i; i < 8; ++i) {
            store(i, 0);
        }
    }
}
