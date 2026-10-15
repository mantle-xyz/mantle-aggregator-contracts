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

    // keccak256(abi.encode(ROOT, field)) for fields 0..7, precomputed: solc does not fold abi.encode,
    // so computing the key at runtime cost a memory allocation plus a hash on every transient access.
    bytes32 private constant KEY0 = 0x0c61028d90ddce09af892fa401139920804fd6924395ec1e69f71dd7c417ff5c;
    bytes32 private constant KEY1 = 0x6bb86b4970a943e94020c00d285eff171ad1d7bd98dcc249e3296e405883d27e;
    bytes32 private constant KEY2 = 0x4218a09820486c2cef7be331c0e10289deb3b49105baed54f7cfe6099cbec4f9;
    bytes32 private constant KEY3 = 0x661ca146f14978c8af63b7e2cb86f255ce2a101e791c8ef8355d991aba817f5e;
    bytes32 private constant KEY4 = 0xfab309de04fee0543442da60afc454ec8e0538007c3ee305203d0f2184be582f;
    bytes32 private constant KEY5 = 0xf840cbb238dab05de681ec38f7c495b317b58c19255cab1aef02debb1b4a2b94;
    bytes32 private constant KEY6 = 0x9c5d298fdfc719747c5c4d5c5b0f43c98e6f09118766dfdefb8d6c0e3f8bcec5;
    bytes32 private constant KEY7 = 0x9cfa7b8788236ca557641a796d68c5535fa0a98215ed298be9bd104691a7b63e;

    function key(uint256 field) internal pure returns (bytes32) {
        if (field == 0) return KEY0;
        if (field == 1) return KEY1;
        if (field == 2) return KEY2;
        if (field == 3) return KEY3;
        if (field == 4) return KEY4;
        if (field == 5) return KEY5;
        if (field == 6) return KEY6;
        return KEY7;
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
        // approveExact is the only path that creates an allowance in a step and it requires a zero
        // allowance first, so without its flag there is nothing to clear or to check.
        if (load(6) != 0) {
            IERC20(tokenIn()).forceApprove(target, 0);
            if (IERC20(tokenIn()).allowance(address(this), target) != 0) revert ResidualApproval();
        }
        for (uint256 i; i < 8; ++i) {
            store(i, 0);
        }
    }
}
