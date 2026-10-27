// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";
import {AdapterRegistrationPlanScript} from "../libraries/AdapterRegistrationPlanScript.sol";
import {ScriptBroadcast} from "../libraries/ScriptBroadcast.sol";

/// @notice Accepts a completed adapter registration against its frozen plan and canonical execution
///         receipt, and reports the assigned adapter id.
/// @dev The task runner fetches evidence and pins the snapshot, as for VerifyEngineSwitch. Direct
///      invocation trusts the supplied evidence file; neither mode proves Safe owners/threshold or finality.
contract VerifyAdapterRegistration is AdapterRegistrationPlanScript {
    bytes32 private constant CALL_EXECUTED = keccak256("CallExecuted(bytes32,uint256,address,uint256,bytes)");
    bytes32 private constant ADAPTER_REGISTERED =
        keccak256("AdapterRegistered(uint16,address,address,uint8,uint32,bytes32,bytes32,bytes32)");

    struct Report {
        bytes32 operationId;
        uint16 adapterId;
        address executor;
        address quoter;
        uint32 quoteGasLimit;
        bytes32 revision;
        bool enabled;
        bytes32 transactionHash;
        uint256 verificationBlock;
        uint256 executionBlock;
    }

    error InvalidRegistrationReceipt(bytes32 field);

    function run() external view returns (Report memory report) {
        ScriptBroadcast.requireReadOnly(vm);
        (Plan memory plan, Batch memory batch, uint16 adapterId) =
            _readSavedBatch(vm.readFile(vm.envString("ADAPTER_REGISTRATION_VERIFY_FILE")), Stage.COMPLETED);
        if (!TimelockController(payable(plan.timelock)).isOperationDone(batch.operationId)) {
            revert InvalidAdapterPlan("operationNotDone");
        }
        report.operationId = batch.operationId;
        report.adapterId = adapterId;
        report.executor = plan.executor;
        report.quoter = plan.quoter;
        report.quoteGasLimit = plan.quoteGasLimit;
        report.revision = plan.revision;
        report.enabled = IAdapterRegistry(plan.registry).getAdapter(adapterId).enabled;
        report.transactionHash = vm.envBytes32("ADAPTER_REGISTRATION_EXECUTION_TX");
        if (report.transactionHash == bytes32(0)) revert InvalidRegistrationReceipt("transactionHash");
        report.verificationBlock = block.number;
        (string memory receipt, string memory canonical) = _evidence();
        report.executionBlock = _checkReceipt(receipt, canonical, report.transactionHash);
        _checkCalls(receipt, plan.timelock, batch);
        _checkRegistration(receipt, plan, adapterId);
        console2.log("Registered adapter matches the frozen plan and completed Timelock operation");
        console2.log("Adapter id", report.adapterId);
        console2.log("Executor", report.executor);
        console2.log("Quoter", report.quoter);
        console2.log("Enabled", report.enabled);
        console2.log("Verification block", report.verificationBlock);
        console2.log("Execution block", report.executionBlock);
    }

    function _checkReceipt(string memory receipt, string memory canonical, bytes32 transactionHash)
        private
        view
        returns (uint256 number)
    {
        if (vm.parseJsonBytes32(receipt, ".transactionHash") != transactionHash) {
            revert InvalidRegistrationReceipt("transactionHash");
        }
        if (vm.parseJsonUint(receipt, ".status") != 1) revert InvalidRegistrationReceipt("status");
        number = vm.parseJsonUint(receipt, ".blockNumber");
        if (number > block.number) revert InvalidRegistrationReceipt("executionBlock");
        bytes32 hash = vm.parseJsonBytes32(receipt, ".blockHash");
        if (hash == bytes32(0)) revert InvalidRegistrationReceipt("blockHash");
        if (vm.parseJsonUint(canonical, ".number") != number || vm.parseJsonBytes32(canonical, ".hash") != hash) {
            revert InvalidRegistrationReceipt("canonicalBlock");
        }
        bytes32[] memory transactions = vm.parseJsonBytes32Array(canonical, ".transactions");
        uint256 index = vm.parseJsonUint(receipt, ".transactionIndex");
        if (index >= transactions.length || transactions[index] != transactionHash) {
            revert InvalidRegistrationReceipt("transactionIndex");
        }
    }

    function _checkLogMetadata(string memory receipt, string memory path) private view {
        if (
            vm.parseJsonBool(receipt, string.concat(path, ".removed"))
                || vm.parseJsonBytes32(receipt, string.concat(path, ".transactionHash"))
                    != vm.parseJsonBytes32(receipt, ".transactionHash")
                || vm.parseJsonBytes32(receipt, string.concat(path, ".blockHash"))
                    != vm.parseJsonBytes32(receipt, ".blockHash")
                || vm.parseJsonUint(receipt, string.concat(path, ".blockNumber"))
                    != vm.parseJsonUint(receipt, ".blockNumber")
                || vm.parseJsonUint(receipt, string.concat(path, ".transactionIndex"))
                    != vm.parseJsonUint(receipt, ".transactionIndex")
        ) revert InvalidRegistrationReceipt("logMetadata");
    }

    function _checkCalls(string memory receipt, address timelock, Batch memory batch) private view {
        uint256 count;
        for (uint256 i;; ++i) {
            string memory path = string.concat(".logs[", vm.toString(i), "]");
            if (!vm.keyExistsJson(receipt, path)) break;
            _checkLogMetadata(receipt, path);
            bytes32[] memory topics = vm.parseJsonBytes32Array(receipt, string.concat(path, ".topics"));
            if (
                vm.parseJsonAddress(receipt, string.concat(path, ".address")) != timelock || topics.length == 0
                    || topics[0] != CALL_EXECUTED
            ) continue;
            if (topics.length != 3) revert InvalidRegistrationReceipt("callTopics");
            if (topics[1] != batch.operationId) continue;
            uint256 index = uint256(topics[2]);
            if (index != count || index >= batch.calls.length) revert InvalidRegistrationReceipt("callIndex");
            bytes memory data = vm.parseJsonBytes(receipt, string.concat(path, ".data"));
            if (keccak256(data) != keccak256(abi.encode(batch.targets[index], batch.values[index], batch.calls[index])))
            {
                revert InvalidRegistrationReceipt("callData");
            }
            ++count;
        }
        if (count != batch.calls.length) revert InvalidRegistrationReceipt("eventCount");
    }

    /// @dev Exactly one AdapterRegistered from the Registry, for the planned pair, under the id that the
    ///      Registry now holds it at. This is what binds the id to this execution.
    function _checkRegistration(string memory receipt, Plan memory plan, uint16 adapterId) private view {
        uint256 count;
        for (uint256 i;; ++i) {
            string memory path = string.concat(".logs[", vm.toString(i), "]");
            if (!vm.keyExistsJson(receipt, path)) break;
            bytes32[] memory topics = vm.parseJsonBytes32Array(receipt, string.concat(path, ".topics"));
            if (
                vm.parseJsonAddress(receipt, string.concat(path, ".address")) != plan.registry || topics.length == 0
                    || topics[0] != ADAPTER_REGISTERED
            ) continue;
            if (
                topics.length != 4 || uint256(topics[1]) != adapterId
                    || address(uint160(uint256(topics[2]))) != plan.executor
                    || address(uint160(uint256(topics[3]))) != plan.quoter
                    || keccak256(vm.parseJsonBytes(receipt, string.concat(path, ".data")))
                        != keccak256(
                            abi.encode(
                                plan.quoteMode,
                                plan.quoteGasLimit,
                                plan.executorCodehash,
                                plan.quoterCodehash,
                                plan.revision
                            )
                        )
            ) revert InvalidRegistrationReceipt("registeredEvent");
            ++count;
        }
        if (count != 1) revert InvalidRegistrationReceipt("registeredEventCount");
    }

    function _evidence() internal view virtual returns (string memory receipt, string memory canonical) {
        string memory evidence = vm.readFile(vm.envString("ADAPTER_REGISTRATION_RPC_EVIDENCE_FILE"));
        if (vm.parseJsonUint(evidence, ".verificationBlock") != block.number) {
            revert InvalidRegistrationReceipt("verificationBlock");
        }
        return (vm.parseJsonString(evidence, ".receipt"), vm.parseJsonString(evidence, ".canonical"));
    }
}
