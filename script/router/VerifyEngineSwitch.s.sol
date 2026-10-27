// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {EngineSwitchPlanScript} from "../libraries/EngineSwitchPlanScript.sol";
import {ScriptBroadcast} from "../libraries/ScriptBroadcast.sol";

/// @notice Accepts a completed Engine switch against its frozen plan and canonical execution receipt.
/// @dev The task runner fetches evidence and pins the snapshot, as for VerifyFeePolicy. Direct invocation
///      trusts the supplied evidence file; neither mode proves Safe owners/threshold or finality.
contract VerifyEngineSwitch is EngineSwitchPlanScript {
    bytes32 private constant CALL_EXECUTED = keccak256("CallExecuted(bytes32,uint256,address,uint256,bytes)");

    struct Report {
        bytes32 operationId;
        address previousEngine;
        address activeEngine;
        bytes32 previousExecutionVersion;
        bytes32 executionVersion;
        bool paused;
        bytes32 transactionHash;
        uint256 verificationBlock;
        uint256 executionBlock;
    }

    error InvalidEngineReceipt(bytes32 field);

    function run() external view returns (Report memory report) {
        ScriptBroadcast.requireReadOnly(vm);
        (Plan memory plan, Batch memory batch) =
            _readSavedBatch(vm.readFile(vm.envString("ENGINE_SWITCH_VERIFY_FILE")), Stage.COMPLETED);
        if (!TimelockController(payable(plan.timelock)).isOperationDone(batch.operationId)) {
            revert InvalidEnginePlan("operationNotDone");
        }
        AggregatorRouter router = AggregatorRouter(payable(plan.router));
        report.operationId = batch.operationId;
        report.previousEngine = plan.previousEngine;
        report.activeEngine = router.engine();
        report.previousExecutionVersion = plan.previousExecutionVersion;
        report.executionVersion = router.executionVersion();
        report.paused = router.paused();
        report.transactionHash = vm.envBytes32("ENGINE_SWITCH_EXECUTION_TX");
        if (report.transactionHash == bytes32(0)) revert InvalidEngineReceipt("transactionHash");
        report.verificationBlock = block.number;
        (string memory receipt, string memory canonical) = _evidence();
        report.executionBlock = _checkReceipt(receipt, canonical, report.transactionHash);
        _checkCalls(receipt, plan.timelock, batch);
        console2.log("Active Engine matches the frozen switch plan and completed Timelock operation");
        console2.log("Previous Engine", report.previousEngine);
        console2.log("Active Engine", report.activeEngine);
        console2.log("Router paused", report.paused);
        console2.log("Verification block", report.verificationBlock);
        console2.log("Execution block", report.executionBlock);
        console2.log("New execution version");
        console2.logBytes32(report.executionVersion);
    }

    function _checkReceipt(string memory receipt, string memory canonical, bytes32 transactionHash)
        private
        view
        returns (uint256 number)
    {
        if (vm.parseJsonBytes32(receipt, ".transactionHash") != transactionHash) {
            revert InvalidEngineReceipt("transactionHash");
        }
        if (vm.parseJsonUint(receipt, ".status") != 1) revert InvalidEngineReceipt("status");
        number = vm.parseJsonUint(receipt, ".blockNumber");
        if (number > block.number) revert InvalidEngineReceipt("executionBlock");
        bytes32 hash = vm.parseJsonBytes32(receipt, ".blockHash");
        if (hash == bytes32(0)) revert InvalidEngineReceipt("blockHash");
        if (vm.parseJsonUint(canonical, ".number") != number || vm.parseJsonBytes32(canonical, ".hash") != hash) {
            revert InvalidEngineReceipt("canonicalBlock");
        }
        bytes32[] memory transactions = vm.parseJsonBytes32Array(canonical, ".transactions");
        uint256 index = vm.parseJsonUint(receipt, ".transactionIndex");
        if (index >= transactions.length || transactions[index] != transactionHash) {
            revert InvalidEngineReceipt("transactionIndex");
        }
    }

    function _checkCalls(string memory receipt, address timelock, Batch memory batch) private view {
        uint256 count;
        for (uint256 i;; ++i) {
            string memory path = string.concat(".logs[", vm.toString(i), "]");
            if (!vm.keyExistsJson(receipt, path)) break;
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
            ) revert InvalidEngineReceipt("logMetadata");
            bytes32[] memory topics = vm.parseJsonBytes32Array(receipt, string.concat(path, ".topics"));
            if (
                vm.parseJsonAddress(receipt, string.concat(path, ".address")) != timelock || topics.length == 0
                    || topics[0] != CALL_EXECUTED
            ) continue;
            if (topics.length != 3) revert InvalidEngineReceipt("callTopics");
            if (topics[1] != batch.operationId) continue;
            uint256 index = uint256(topics[2]);
            if (index != count || index >= batch.calls.length) revert InvalidEngineReceipt("callIndex");
            bytes memory data = vm.parseJsonBytes(receipt, string.concat(path, ".data"));
            if (keccak256(data) != keccak256(abi.encode(batch.targets[index], batch.values[index], batch.calls[index])))
            {
                revert InvalidEngineReceipt("callData");
            }
            ++count;
        }
        if (count != batch.calls.length) revert InvalidEngineReceipt("eventCount");
    }

    function _evidence() internal view virtual returns (string memory receipt, string memory canonical) {
        string memory evidence = vm.readFile(vm.envString("ENGINE_SWITCH_RPC_EVIDENCE_FILE"));
        if (vm.parseJsonUint(evidence, ".verificationBlock") != block.number) {
            revert InvalidEngineReceipt("verificationBlock");
        }
        return (vm.parseJsonString(evidence, ".receipt"), vm.parseJsonString(evidence, ".canonical"));
    }
}
