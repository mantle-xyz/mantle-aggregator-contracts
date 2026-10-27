// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {EngineSwitchPlanScript} from "../libraries/EngineSwitchPlanScript.sol";
import {ScriptBroadcast} from "../libraries/ScriptBroadcast.sol";

/// @notice Generates or rechecks the timelock batch that activates a replacement Engine, without
///         signing or broadcasting.
/// @dev Generation reads the DeployEngine manifest and requires its recorded previous Engine to still be
///      the active one. Recheck mode (ENGINE_SWITCH_CHECK_FILE) additionally requires the operation to be
///      ready and the Router to be paused; it cannot see transactions still in flight, so governance must
///      wait until every call prepared for the previous execution version is past its deadline.
contract PrepareEngineSwitchBatch is EngineSwitchPlanScript {
    function run() external returns (Batch memory batch) {
        ScriptBroadcast.requireReadOnly(vm);
        string memory checkFile = vm.envOr("ENGINE_SWITCH_CHECK_FILE", string(""));
        if (bytes(checkFile).length != 0) {
            (Plan memory saved, Batch memory checked) = _readSavedBatch(vm.readFile(checkFile), Stage.READY);
            if (!TimelockController(payable(saved.timelock)).isOperationReady(checked.operationId)) {
                revert InvalidEnginePlan("operationNotReady");
            }
            console2.log("Engine switch is ready; Router is paused and current state matches the saved plan");
            console2.log("Execute only after every transaction prepared for the previous version is past its deadline");
            return checked;
        }
        string memory manifest = vm.readFile(vm.envString("ENGINE_MANIFEST"));
        if (vm.parseJsonUint(manifest, ".chainId") != block.chainid) revert InvalidEnginePlan("chainId");
        AggregatorRouter router = AggregatorRouter(payable(vm.parseJsonAddress(manifest, ".router")));
        if (address(router).code.length == 0) revert InvalidEnginePlan("router");
        Plan memory plan;
        plan.chainId = block.chainid;
        plan.router = address(router);
        plan.timelock = router.governance();
        plan.governanceMultisig = vm.envAddress("GOVERNANCE_MULTISIG");
        plan.previousEngine = router.engine();
        // A manifest written against another binding (an earlier switch, or another Router) is stale.
        if (vm.parseJsonAddress(manifest, ".previousEngine") != plan.previousEngine) {
            revert InvalidEnginePlan("staleManifest");
        }
        plan.previousExecutionVersion = router.executionVersion();
        plan.nextEngine = vm.parseJsonAddress(manifest, ".engine");
        plan.nextEngineCodehash = vm.parseJsonBytes32(manifest, ".engineCodehash");
        plan.nextConstructorArguments = vm.parseJsonBytes(manifest, ".engineConstructorArguments");
        plan.routerIdentity = _routerIdentity(router);
        plan.nonce = vm.envBytes32("ENGINE_SWITCH_SALT");
        batch = _validatedBatch(plan, Stage.PREPARE);
        if (TimelockController(payable(plan.timelock)).isOperation(batch.operationId)) {
            revert InvalidEnginePlan("operationAlreadyScheduled");
        }
        _write(plan, batch);
        console2.log("Current Engine", plan.previousEngine);
        console2.log("Replacement Engine", plan.nextEngine);
        console2.log("Operation ID");
        console2.logBytes32(batch.operationId);
    }

    function _write(Plan memory plan, Batch memory batch) private {
        string memory root = "engineSwitch";
        vm.serializeUint(root, "chainId", plan.chainId);
        vm.serializeAddress(root, "router", plan.router);
        vm.serializeAddress(root, "timelock", plan.timelock);
        vm.serializeAddress(root, "governanceMultisig", plan.governanceMultisig);
        vm.serializeAddress(root, "previousEngine", plan.previousEngine);
        vm.serializeBytes32(root, "previousExecutionVersion", plan.previousExecutionVersion);
        vm.serializeAddress(root, "nextEngine", plan.nextEngine);
        vm.serializeBytes32(root, "nextEngineCodehash", plan.nextEngineCodehash);
        vm.serializeBytes(root, "nextConstructorArguments", plan.nextConstructorArguments);
        vm.serializeBytes32(root, "routerIdentity", plan.routerIdentity);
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
                "deployments/engine-switch-", vm.toString(block.chainid), "-", vm.toString(batch.operationId), ".json"
            )
        );
    }
}
