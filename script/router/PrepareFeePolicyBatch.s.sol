// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {FeePolicy, FeeProduct} from "../../src/interfaces/RouterTypes.sol";
import {FeePolicyPlanScript} from "../libraries/FeePolicyPlanScript.sol";
import {ScriptBroadcast} from "../libraries/ScriptBroadcast.sol";

/// @notice Generates or rechecks a governed SPOT fee change without signing or broadcasting.
contract PrepareFeePolicyBatch is FeePolicyPlanScript {
    function run() external returns (Batch memory batch) {
        ScriptBroadcast.requireReadOnly(vm);
        string memory checkFile = vm.envOr("FEE_POLICY_CHECK_FILE", string(""));
        if (bytes(checkFile).length != 0) {
            (Plan memory saved, Batch memory checked) = _readSavedBatch(vm.readFile(checkFile), false);
            if (!TimelockController(payable(saved.timelock)).isOperationReady(checked.operationId)) {
                revert InvalidFeePlan("operationNotReady");
            }
            console2.log("Fee operation is ready; current state matches the saved plan");
            return checked;
        }
        uint256 feeBps = vm.envUint("FEE_BPS");
        if (feeBps >= 10_000) revert InvalidFeePlan("terms");
        AggregatorRouter router = AggregatorRouter(payable(vm.envAddress("ROUTER_ADDRESS")));
        Plan memory plan;
        plan.chainId = block.chainid;
        plan.router = address(router);
        plan.timelock = router.governance();
        plan.governanceMultisig = vm.envAddress("GOVERNANCE_MULTISIG");
        plan.terms = FeePolicy(FeeProduct.SPOT, uint16(feeBps), vm.envAddress("FEE_RECIPIENT"));
        plan.previousPolicy = router.currentFeePolicy(FeeProduct.SPOT);
        plan.previousState = _existingPolicyState(router, plan.previousPolicy);
        (plan.targetExists, plan.targetEnabled,) = _policyState(router, router.hashFeePolicy(plan.terms));
        plan.configurationHash = _configuration(router);
        plan.nonce = vm.envBytes32("FEE_POLICY_SALT");
        batch = _validatedBatch(plan, false);
        if (TimelockController(payable(plan.timelock)).isOperation(batch.operationId)) {
            revert InvalidFeePlan("operationAlreadyScheduled");
        }
        _write(plan, batch);
        console2.log("Fee basis points", feeBps);
        console2.log("Fee recipient", plan.terms.feeRecipient);
        console2.log("Operation ID");
        console2.logBytes32(batch.operationId);
    }

    function _write(Plan memory plan, Batch memory batch) private {
        string memory root = "feePolicy";
        vm.serializeUint(root, "chainId", plan.chainId);
        vm.serializeAddress(root, "router", plan.router);
        vm.serializeAddress(root, "timelock", plan.timelock);
        vm.serializeAddress(root, "governanceMultisig", plan.governanceMultisig);
        vm.serializeUint(root, "feeBps", plan.terms.feeBps);
        vm.serializeAddress(root, "feeRecipient", plan.terms.feeRecipient);
        vm.serializeBytes32(root, "previousPolicy", plan.previousPolicy);
        vm.serializeBool(root, "targetExists", plan.targetExists);
        vm.serializeBool(root, "targetEnabled", plan.targetEnabled);
        vm.serializeBytes32(root, "configurationHash", plan.configurationHash);
        vm.serializeBytes32(root, "policyHash", batch.policyHash);
        vm.serializeBytes(root, "encodedPlan", abi.encode(plan));
        vm.serializeAddress(root, "targets", batch.targets);
        vm.serializeUint(root, "values", batch.values);
        vm.serializeBytes(root, "calls", batch.calls);
        vm.serializeBytes32(root, "predecessor", bytes32(0));
        vm.serializeBytes32(root, "salt", batch.salt);
        vm.serializeBytes32(root, "operationId", batch.operationId);
        vm.serializeBytes(root, "scheduleCalldata", batch.scheduleCalldata);
        string memory json = vm.serializeBytes(root, "executeCalldata", batch.executeCalldata);
        vm.writeJson(
            json,
            string.concat(
                "deployments/fee-policy-", vm.toString(block.chainid), "-", vm.toString(batch.operationId), ".json"
            )
        );
    }
}
