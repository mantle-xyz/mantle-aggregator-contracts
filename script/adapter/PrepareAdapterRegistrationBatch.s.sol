// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {IAdapterRegistryManagement} from "../../src/adapter/interfaces/IAdapterRegistryManagement.sol";
import {AdapterRegistrationPlanScript} from "../libraries/AdapterRegistrationPlanScript.sol";
import {ScriptBroadcast} from "../libraries/ScriptBroadcast.sol";

/// @notice Generates or rechecks the timelock batch that registers one deployed Executor/Quoter pair on
///         the live AdapterRegistry, without signing or broadcasting.
/// @dev Generation reads one source from a deployment manifest (DeployPropAmmAdapter, or DeployAdapters
///      for a replacement pair) and takes the quote gas limit and revision as reviewed inputs. Recheck mode
///      (ADAPTER_REGISTRATION_CHECK_FILE) revalidates the saved batch and requires the operation to be ready.
contract PrepareAdapterRegistrationBatch is AdapterRegistrationPlanScript {
    function run() external returns (Batch memory batch) {
        ScriptBroadcast.requireReadOnly(vm);
        string memory checkFile = vm.envOr("ADAPTER_REGISTRATION_CHECK_FILE", string(""));
        if (bytes(checkFile).length != 0) {
            (Plan memory saved, Batch memory checked,) = _readSavedBatch(vm.readFile(checkFile), Stage.READY);
            if (!TimelockController(payable(saved.timelock)).isOperationReady(checked.operationId)) {
                revert InvalidAdapterPlan("operationNotReady");
            }
            console2.log("Adapter registration is ready; current state matches the saved plan");
            return checked;
        }
        Plan memory plan = _plan();
        (batch,) = _validatedBatch(plan, Stage.PREPARE);
        if (TimelockController(payable(plan.timelock)).isOperation(batch.operationId)) {
            revert InvalidAdapterPlan("operationAlreadyScheduled");
        }
        _write(plan, batch);
        console2.log("Registry", plan.registry);
        console2.log("Executor", plan.executor);
        console2.log("Quoter", plan.quoter);
        console2.log("Quote gas limit", plan.quoteGasLimit);
        console2.log(
            "Expected adapter id if no other registration lands first",
            IAdapterRegistryManagement(plan.registry).adapterCount() + 1
        );
        console2.log("Operation ID");
        console2.logBytes32(batch.operationId);
    }

    function _plan() private view returns (Plan memory plan) {
        string memory manifest = vm.readFile(vm.envString("ADAPTER_REGISTRATION_MANIFEST"));
        if (vm.parseJsonUint(manifest, ".chainId") != block.chainid) revert InvalidAdapterPlan("chainId");
        string memory entry = string.concat(".", vm.envString("ADAPTER_REGISTRATION_SOURCE"));
        if (!vm.keyExistsJson(manifest, string.concat(entry, ".executor"))) revert InvalidAdapterPlan("source");
        AggregatorRouter router = AggregatorRouter(payable(vm.envAddress("ROUTER_ADDRESS")));
        if (address(router).code.length == 0) revert InvalidAdapterPlan("router");
        plan.chainId = block.chainid;
        plan.router = address(router);
        plan.registry = router.registry();
        plan.timelock = router.governance();
        plan.governanceMultisig = vm.envAddress("GOVERNANCE_MULTISIG");
        plan.executor = vm.parseJsonAddress(manifest, string.concat(entry, ".executor"));
        plan.quoter = vm.parseJsonAddress(manifest, string.concat(entry, ".quoter"));
        plan.executorCodehash = vm.parseJsonBytes32(manifest, string.concat(entry, ".executorCodehash"));
        plan.quoterCodehash = vm.parseJsonBytes32(manifest, string.concat(entry, ".quoterCodehash"));
        uint256 mode = vm.parseJsonUint(manifest, string.concat(entry, ".quoteMode"));
        if (mode > type(uint8).max) revert InvalidAdapterPlan("quoteMode");
        plan.quoteMode = uint8(mode);
        uint256 quoteGas = vm.envUint("ADAPTER_REGISTRATION_QUOTE_GAS");
        if (quoteGas == 0 || quoteGas > type(uint32).max) revert InvalidAdapterPlan("quoteGas");
        plan.quoteGasLimit = uint32(quoteGas);
        plan.revision = vm.envBytes32("ADAPTER_REGISTRATION_REVISION");
        plan.registryIdentity = _registryIdentity(plan.registry);
        plan.nonce = vm.envBytes32("ADAPTER_REGISTRATION_SALT");
    }

    function _write(Plan memory plan, Batch memory batch) private {
        string memory root = "adapterRegistration";
        vm.serializeUint(root, "chainId", plan.chainId);
        vm.serializeAddress(root, "router", plan.router);
        vm.serializeAddress(root, "registry", plan.registry);
        vm.serializeAddress(root, "timelock", plan.timelock);
        vm.serializeAddress(root, "governanceMultisig", plan.governanceMultisig);
        vm.serializeString(root, "source", vm.envString("ADAPTER_REGISTRATION_SOURCE"));
        vm.serializeAddress(root, "executor", plan.executor);
        vm.serializeAddress(root, "quoter", plan.quoter);
        vm.serializeBytes32(root, "executorCodehash", plan.executorCodehash);
        vm.serializeBytes32(root, "quoterCodehash", plan.quoterCodehash);
        vm.serializeUint(root, "quoteMode", plan.quoteMode);
        vm.serializeUint(root, "quoteGasLimit", plan.quoteGasLimit);
        vm.serializeBytes32(root, "revision", plan.revision);
        vm.serializeBytes32(root, "registryIdentity", plan.registryIdentity);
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
                "deployments/adapter-registration-",
                vm.toString(block.chainid),
                "-",
                vm.toString(batch.operationId),
                ".json"
            )
        );
    }
}
