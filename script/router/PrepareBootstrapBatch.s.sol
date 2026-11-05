// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {BootstrapPlanScript} from "../libraries/BootstrapPlanScript.sol";
import {ScriptBroadcast} from "../libraries/ScriptBroadcast.sol";

/// @notice Prepares one atomic bootstrap operation without signing or broadcasting transactions.
/// @dev Deployment manifests are reviewed inputs, not proof of deployment provenance. In particular,
///      matching adapter hashes and binding getters do not prove the canonical implementation.
contract PrepareBootstrapBatch is BootstrapPlanScript {
    error OperationNotReady(bytes32 operationId);

    function run() external returns (Batch memory batch) {
        ScriptBroadcast.requireReadOnly(vm);
        string memory checkFile = vm.envOr("BOOTSTRAP_CHECK_FILE", string(""));
        if (bytes(checkFile).length != 0) return _check(checkFile);
        Plan memory plan;
        plan.routerManifest = vm.readFile(vm.envString("ROUTER_MANIFEST"));
        plan.registryManifest = vm.readFile(vm.envString("REGISTRY_MANIFEST"));
        plan.adaptersManifest = vm.readFile(vm.envString("ADAPTERS_MANIFEST"));
        plan.feeRecipient = vm.envAddress("FEE_RECIPIENT");
        for (uint256 i; i < 6; ++i) {
            uint256 gasLimit = vm.envUint(string.concat(_inputPrefix(i), "_QUOTE_GAS"));
            if (gasLimit == 0 || gasLimit > type(uint32).max) revert InvalidAdapter(i, "quoteGas");
            plan.quoteGas[i] = uint32(gasLimit);
            plan.revisions[i] = vm.envBytes32(string.concat(_inputPrefix(i), "_REVISION"));
        }
        plan.engineStateHash = _engineState(RouterEngine(_address(plan.routerManifest, ".engine")));
        batch = _validatedBatch(plan, false);
        if (TimelockController(payable(batch.timelock)).isOperation(batch.operationId)) {
            revert InvalidPlan("operationAlreadyScheduled");
        }
        _write(plan, batch);
        console2.log("Timelock", batch.timelock);
        console2.log("Operation ID");
        console2.logBytes32(batch.operationId);
    }

    function _check(string memory path) private view returns (Batch memory batch) {
        (, batch) = _readSavedBatch(vm.readFile(path), false);
        if (!TimelockController(payable(batch.timelock)).isOperationReady(batch.operationId)) {
            revert OperationNotReady(batch.operationId);
        }
        console2.log("Bootstrap operation is ready and current state matches the saved plan");
    }

    function _write(Plan memory plan, Batch memory batch) private {
        string memory root = "bootstrap";
        vm.serializeUint(root, "chainId", block.chainid);
        vm.serializeAddress(root, "timelock", batch.timelock);
        vm.serializeAddress(root, "router", _address(plan.routerManifest, ".router"));
        vm.serializeAddress(root, "engine", _address(plan.routerManifest, ".engine"));
        vm.serializeAddress(root, "registry", _address(plan.registryManifest, ".registry"));
        vm.serializeAddress(root, "feeRecipient", plan.feeRecipient);
        vm.serializeBytes(root, "encodedPlan", abi.encode(plan));
        vm.serializeAddress(root, "targets", batch.targets);
        vm.serializeUint(root, "values", batch.values);
        vm.serializeBytes(root, "calls", batch.calls);
        vm.serializeBytes32(root, "predecessor", bytes32(0));
        vm.serializeBytes32(root, "salt", batch.salt);
        vm.serializeBytes32(root, "operationId", batch.operationId);
        vm.serializeBytes(root, "scheduleCalldata", batch.scheduleCalldata);
        string memory json = vm.serializeBytes(root, "executeCalldata", batch.executeCalldata);
        for (uint256 i; i < 6; ++i) {
            string memory key = string.concat("bootstrap.", _source(i));
            string memory path = string.concat(".", _source(i));
            vm.serializeUint(key, "expectedAdapterId", i + 1);
            vm.serializeAddress(key, "executor", _address(plan.adaptersManifest, string.concat(path, ".executor")));
            vm.serializeAddress(key, "quoter", _address(plan.adaptersManifest, string.concat(path, ".quoter")));
            vm.serializeUint(key, "quoteMode", i < 2 ? 1 : 2);
            vm.serializeUint(key, "quoteGasLimit", plan.quoteGas[i]);
            string memory entry = vm.serializeBytes32(key, "revision", plan.revisions[i]);
            json = vm.serializeString(root, _source(i), entry);
        }
        vm.writeJson(
            json,
            string.concat(
                "deployments/bootstrap-", vm.toString(block.chainid), "-", vm.toString(batch.operationId), ".json"
            )
        );
    }

    function _inputPrefix(uint256 i) private pure returns (string memory) {
        string[6] memory names = [
            "ADAPTER_MOE_CLASSIC", "ADAPTER_MOE_LB", "ADAPTER_AGNI", "ADAPTER_FLUXION", "ADAPTER_OKU", "ADAPTER_FUSIONX"
        ];
        return names[i];
    }
}
