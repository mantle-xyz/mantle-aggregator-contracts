// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {SwapRequest, ExecutionReceipt, FeePolicy, FeeProduct} from "../../src/interfaces/RouterTypes.sol";
import {ScriptBroadcast} from "../libraries/ScriptBroadcast.sol";

/// @notice Executes an explicitly reviewed swap request; never chooses a route or lowers minimum output.
/// @dev Forge simulates by default. Only the caller's explicit --broadcast sends transactions.
///      ERC20 approval and swap are separate transactions: a mined failed swap can leave the exact approval.
contract SwapSmoke is Script {
    using SafeERC20 for IERC20;

    struct Plan {
        uint256 chainId;
        AggregatorRouter router;
        address payer;
        bytes route;
        bytes32 routeHash;
        SwapRequest request;
    }

    error InvalidSmokeInput(bytes32 field);
    error SmokeReceiptMismatch();

    function run() external returns (ExecutionReceipt memory receipt) {
        Plan memory plan = _read(vm.readFile(vm.envString("SMOKE_FILE")));
        ScriptBroadcast.Signer memory signer = ScriptBroadcast.resolveBound(vm, "DEPLOYER_PRIVATE_KEY", plan.payer);
        FeePolicy memory policy = _check(plan);
        bool nativeIn = plan.request.tokenIn == plan.router.NATIVE();

        console2.log("Smoke payer", plan.payer);
        console2.log("Smoke Router", address(plan.router));
        console2.log("Reviewed minimum net output", plan.request.minAmountOut);
        console2.log("Reviewed route hash");
        console2.logBytes32(plan.routeHash);

        ScriptBroadcast.start(vm, signer);
        if (!nativeIn) {
            IERC20 input = IERC20(plan.request.tokenIn);
            // Remove any earlier allowance, then grant only this request's exact input.
            if (input.allowance(plan.payer, address(plan.router)) != 0) input.forceApprove(address(plan.router), 0);
            input.forceApprove(address(plan.router), plan.request.amountIn);
        }
        receipt = plan.router.swap{value: nativeIn ? plan.request.amountIn : 0}(plan.request, plan.route);
        if (!nativeIn) {
            IERC20 input = IERC20(plan.request.tokenIn);
            if (input.allowance(plan.payer, address(plan.router)) != 0) input.forceApprove(address(plan.router), 0);
        }
        vm.stopBroadcast();
        _checkReceipt(plan, policy, receipt);
        console2.log("Simulated gross output", receipt.grossAmountOut);
        console2.log("Simulated protocol fee", receipt.feeAmount);
        console2.log("Simulated net output", receipt.netAmountOut);
        console2.log("Inspect mined receipts separately after an explicitly requested broadcast.");
    }

    function _read(string memory json) private pure returns (Plan memory plan) {
        if (vm.parseJsonUint(json, ".schemaVersion") != 1) revert InvalidSmokeInput("schemaVersion");
        plan.chainId = vm.parseJsonUint(json, ".chainId");
        plan.router = AggregatorRouter(payable(vm.parseJsonAddress(json, ".router")));
        plan.payer = vm.parseJsonAddress(json, ".payer");
        plan.route = vm.parseJsonBytes(json, ".route");
        plan.routeHash = vm.parseJsonBytes32(json, ".routeHash");
        plan.request = SwapRequest({
            tokenIn: vm.parseJsonAddress(json, ".request.tokenIn"),
            tokenOut: vm.parseJsonAddress(json, ".request.tokenOut"),
            amountIn: vm.parseJsonUint(json, ".request.amountIn"),
            minAmountOut: vm.parseJsonUint(json, ".request.minAmountOut"),
            recipient: vm.parseJsonAddress(json, ".request.recipient"),
            deadline: vm.parseJsonUint(json, ".request.deadline"),
            expectedFeePolicyHash: vm.parseJsonBytes32(json, ".request.expectedFeePolicyHash"),
            expectedExecutionVersion: vm.parseJsonBytes32(json, ".request.expectedExecutionVersion")
        });
    }

    /// @dev All local preflight checks run before approvals or any broadcast transaction is recorded.
    function _check(Plan memory plan) private view returns (FeePolicy memory policy) {
        if (plan.chainId != block.chainid) revert InvalidSmokeInput("chainId");
        if (address(plan.router).code.length == 0) revert InvalidSmokeInput("router");
        if (plan.payer == address(0) || plan.payer == address(plan.router) || plan.payer == plan.router.engine()) {
            revert InvalidSmokeInput("payer");
        }
        if (plan.router.paused()) revert InvalidSmokeInput("paused");
        if (plan.route.length == 0 || keccak256(plan.route) != plan.routeHash) revert InvalidSmokeInput("routeHash");
        SwapRequest memory request = plan.request;
        if (request.amountIn == 0) revert InvalidSmokeInput("amountIn");
        if (request.deadline < block.timestamp) revert InvalidSmokeInput("deadline");
        bytes32 version = plan.router.executionVersion();
        if (version == bytes32(0) || request.expectedExecutionVersion != version) {
            revert InvalidSmokeInput("executionVersion");
        }
        if (plan.router.currentFeePolicy(FeeProduct.SPOT) != request.expectedFeePolicyHash) {
            revert InvalidSmokeInput("feePolicyHash");
        }
        bool enabled;
        (policy, enabled) = plan.router.getFeePolicy(request.expectedFeePolicyHash);
        if (!enabled || policy.product != FeeProduct.SPOT || policy.feeBps >= 10_000) {
            revert InvalidSmokeInput("feePolicy");
        }
        if (policy.feeRecipient == plan.payer || policy.feeRecipient == request.recipient) {
            revert InvalidSmokeInput("feeRecipient");
        }
        address native = plan.router.NATIVE();
        address wrapped = plan.router.wrappedNative();
        address input = request.tokenIn == native ? wrapped : request.tokenIn;
        address output = request.tokenOut == native ? wrapped : request.tokenOut;
        if (input.code.length == 0 || output.code.length == 0) revert InvalidSmokeInput("tokens");
        if (
            request.recipient == address(0) || request.recipient == address(plan.router)
                || request.recipient == plan.router.engine() || request.recipient == native
                || (request.tokenOut == native && request.recipient == wrapped)
        ) {
            revert InvalidSmokeInput("recipient");
        }
        if (request.tokenIn == native) {
            if (plan.payer.balance < request.amountIn) revert InvalidSmokeInput("nativeBalance");
        } else if (IERC20(input).balanceOf(plan.payer) < request.amountIn) {
            revert InvalidSmokeInput("tokenBalance");
        }
    }

    function _checkReceipt(Plan memory plan, FeePolicy memory policy, ExecutionReceipt memory receipt) private view {
        SwapRequest memory request = plan.request;
        address feeToken = request.tokenOut == plan.router.NATIVE() ? plan.router.wrappedNative() : request.tokenOut;
        uint256 fee = Math.mulDiv(receipt.grossAmountOut, policy.feeBps, 10_000);
        if (
            receipt.executionVersion != request.expectedExecutionVersion || receipt.routeHash != plan.routeHash
                || receipt.payer != plan.payer || receipt.recipient != request.recipient
                || receipt.tokenIn != request.tokenIn || receipt.tokenOut != request.tokenOut
                || receipt.amountIn != request.amountIn || receipt.feePolicyHash != request.expectedFeePolicyHash
                || receipt.feeToken != feeToken || receipt.feeAmount != fee
                || receipt.netAmountOut != receipt.grossAmountOut - fee || receipt.netAmountOut < request.minAmountOut
        ) {
            revert SmokeReceiptMismatch();
        }
        if (
            request.tokenIn != plan.router.NATIVE()
                && IERC20(request.tokenIn).allowance(plan.payer, address(plan.router)) != 0
        ) {
            revert InvalidSmokeInput("residualApproval");
        }
    }
}
