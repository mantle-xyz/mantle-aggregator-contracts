// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {BootstrapPlanScript} from "../libraries/BootstrapPlanScript.sol";
import {ScriptBroadcast} from "../libraries/ScriptBroadcast.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";

/// @notice Read-only acceptance of the frozen Router/Engine bootstrap configuration.
/// @dev The read-only task fetches RPC evidence and pins the Forge snapshot. Direct invocation
///      trusts the supplied evidence file and is not an independent RPC check. This is not
///      a Safe configuration audit, a complete Timelock history audit, or a finality guarantee.
contract VerifyRouterDeployment is BootstrapPlanScript {
    bytes32 private constant CALL_EXECUTED = keccak256("CallExecuted(bytes32,uint256,address,uint256,bytes)");
    bytes32 private constant ADAPTER_REGISTERED =
        keccak256("AdapterRegistered(uint16,address,address,uint8,uint32,bytes32,bytes32,bytes32)");

    struct Report {
        uint256 chainId;
        uint256 verificationBlock;
        uint256 executionBlock;
        bytes32 transactionHash;
        bytes32 operationId;
        uint16[6] adapterIds;
    }

    error InvalidReceipt(bytes32 field);

    function run() external view returns (Report memory report) {
        ScriptBroadcast.requireReadOnly(vm);
        (Plan memory plan, Batch memory batch) =
            _readSavedBatch(vm.readFile(vm.envString("BOOTSTRAP_VERIFY_FILE")), true);
        if (!TimelockController(payable(batch.timelock)).isOperationDone(batch.operationId)) {
            revert InvalidPlan("operationNotDone");
        }
        report.chainId = block.chainid;
        report.verificationBlock = block.number;
        report.operationId = batch.operationId;
        report.transactionHash = vm.envBytes32("BOOTSTRAP_EXECUTION_TX");
        if (report.transactionHash == bytes32(0)) revert InvalidReceipt("transactionHash");
        (string memory receipt, string memory canonical) = _evidence();
        report.executionBlock = _checkReceipt(receipt, canonical, report.transactionHash);
        report.adapterIds = _checkLogs(receipt, plan, batch);
        console2.log("Router / Engine configuration matches the frozen bootstrap plan; Router remains paused");
        console2.log("Chain ID", report.chainId);
        console2.log("Verification block", report.verificationBlock);
        console2.log("Execution block", report.executionBlock);
        console2.log("Execution transaction");
        console2.logBytes32(report.transactionHash);
        console2.log("Operation ID");
        console2.logBytes32(report.operationId);
        for (uint256 i; i < 6; ++i) {
            console2.log(_source(i), uint256(report.adapterIds[i]));
        }
        console2.log("Safe owners/threshold and complete Timelock provenance/history require separate review");
    }

    function _checkReceipt(string memory receipt, string memory canonical, bytes32 transactionHash)
        private
        view
        returns (uint256 number)
    {
        // Missing, pending and malformed receipts fail closed, including null RPC responses.
        if (vm.parseJsonBytes32(receipt, ".transactionHash") != transactionHash) {
            revert InvalidReceipt("transactionHash");
        }
        if (vm.parseJsonUint(receipt, ".status") != 1) revert InvalidReceipt("status");
        number = vm.parseJsonUint(receipt, ".blockNumber");
        if (number > block.number) revert InvalidReceipt("executionBlock");
        bytes32 hash = vm.parseJsonBytes32(receipt, ".blockHash");
        if (hash == bytes32(0)) revert InvalidReceipt("blockHash");
        // The task queries by number, not hash: an orphaned block can remain retrievable by hash.
        if (vm.parseJsonUint(canonical, ".number") != number || vm.parseJsonBytes32(canonical, ".hash") != hash) {
            revert InvalidReceipt("canonicalBlock");
        }
        bytes32[] memory transactions = vm.parseJsonBytes32Array(canonical, ".transactions");
        uint256 index = vm.parseJsonUint(receipt, ".transactionIndex");
        if (index >= transactions.length || transactions[index] != transactionHash) {
            revert InvalidReceipt("transactionIndex");
        }
    }

    function _checkLogs(string memory receipt, Plan memory plan, Batch memory batch)
        private
        view
        returns (uint16[6] memory ids)
    {
        address registry = _address(plan.registryManifest, ".registry");
        uint256 callCount;
        uint256 registrationCount;
        for (uint256 i;; ++i) {
            string memory path = string.concat(".logs[", vm.toString(i), "]");
            if (!vm.keyExistsJson(receipt, path)) break;
            address emitter = _address(receipt, string.concat(path, ".address"));
            _checkLogMetadata(receipt, path);
            bytes32[] memory topics = vm.parseJsonBytes32Array(receipt, string.concat(path, ".topics"));
            if (topics.length == 0) continue;
            bytes memory data = vm.parseJsonBytes(receipt, string.concat(path, ".data"));
            if (emitter == batch.timelock && topics[0] == CALL_EXECUTED) {
                if (topics.length != 3) revert InvalidReceipt("callTopics");
                if (topics[1] != batch.operationId) continue;
                uint256 index = uint256(topics[2]);
                if (index != callCount || index >= batch.calls.length) revert InvalidReceipt("callIndex");
                if (
                    keccak256(data)
                        != keccak256(abi.encode(batch.targets[index], batch.values[index], batch.calls[index]))
                ) revert InvalidReceipt("callData");
                ++callCount;
            } else if (emitter == registry && topics[0] == ADAPTER_REGISTERED) {
                if (topics.length != 4 || registrationCount >= 6) revert InvalidReceipt("registrationTopics");
                // Registration i must occur within batch call i, before its CallExecuted event.
                if (callCount != registrationCount) revert InvalidReceipt("registrationOrder");
                ids[registrationCount] = _checkRegistration(plan, registry, registrationCount, topics, data);
                ++registrationCount;
            }
        }
        if (callCount != 9 || registrationCount != 6) revert InvalidReceipt("eventCount");
    }

    function _checkLogMetadata(string memory receipt, string memory path) private pure {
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
        ) revert InvalidReceipt("logMetadata");
    }

    function _checkRegistration(
        Plan memory plan,
        address registry,
        uint256 source,
        bytes32[] memory topics,
        bytes memory data
    ) private view returns (uint16 id) {
        uint256 rawId = uint256(topics[1]);
        // Resolve the actual emitted ID before comparing it with the reviewed empty-registry plan.
        if (rawId == 0 || rawId > type(uint16).max || rawId != source + 1) {
            revert InvalidReceipt("adapterId");
        }
        id = uint16(rawId);
        string memory path = string.concat(".", _source(source));
        address executor = _address(plan.adaptersManifest, string.concat(path, ".executor"));
        address quoter = _address(plan.adaptersManifest, string.concat(path, ".quoter"));
        if (topics[2] != bytes32(uint256(uint160(executor))) || topics[3] != bytes32(uint256(uint160(quoter)))) {
            revert InvalidReceipt("adapterAddresses");
        }
        IAdapterRegistry.AdapterEntry memory expected = IAdapterRegistry.AdapterEntry({
            executor: executor,
            quoter: quoter,
            quoteMode: source < 2 ? IAdapterRegistry.QuoteMode.STATIC : IAdapterRegistry.QuoteMode.SANDBOX_CALL,
            quoteGasLimit: plan.quoteGas[source],
            enabled: true,
            executorCodehash: executor.codehash,
            quoterCodehash: quoter.codehash,
            revision: plan.revisions[source]
        });
        if (
            keccak256(data)
                != keccak256(
                    abi.encode(
                        expected.quoteMode,
                        expected.quoteGasLimit,
                        expected.executorCodehash,
                        expected.quoterCodehash,
                        expected.revision
                    )
                )
        ) revert InvalidReceipt("adapterData");
        if (keccak256(abi.encode(IAdapterRegistry(registry).getAdapter(id))) != keccak256(abi.encode(expected))) {
            revert InvalidPlan("adapterEntry");
        }
    }

    /// @dev The runner owns this temporary file; no profile input may replace it.
    function _evidence() internal view virtual returns (string memory receipt, string memory canonical) {
        string memory evidence = vm.readFile(vm.envString("BOOTSTRAP_RPC_EVIDENCE_FILE"));
        if (vm.parseJsonUint(evidence, ".verificationBlock") != block.number) {
            revert InvalidReceipt("verificationBlock");
        }
        return (vm.parseJsonString(evidence, ".receipt"), vm.parseJsonString(evidence, ".canonical"));
    }
}
