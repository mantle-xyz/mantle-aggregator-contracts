// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ScriptBroadcast} from "../libraries/ScriptBroadcast.sol";
import {TimelockChecks} from "../libraries/TimelockChecks.sol";

/// @notice Verifies a fresh timelock's creation provenance and visible governance configuration.
/// @dev Use the read-only task: it fetches RPC evidence and pins the Forge snapshot. Direct invocation
///      trusts the evidence file. This does not audit later role history, pending operations, Safe
///      owners/threshold or finality; those remain separate governance acceptance requirements.
contract VerifyGovernance is Script {
    struct Plan {
        address timelock;
        address deployer;
        address multisig;
        uint64 nonce;
        bytes32 initCodeHash;
    }

    struct Report {
        uint256 chainId;
        uint256 verificationBlock;
        uint256 deploymentBlock;
        bytes32 transactionHash;
        address timelock;
    }

    error InvalidManifest(bytes32 field);
    error InvalidEvidence(bytes32 field);

    function run() external view returns (Report memory report) {
        ScriptBroadcast.requireReadOnly(vm);
        Plan memory plan = _readPlan(vm.readFile(vm.envString("GOVERNANCE_MANIFEST")));
        report.chainId = block.chainid;
        report.verificationBlock = block.number;
        report.timelock = plan.timelock;
        report.transactionHash = vm.envBytes32("GOVERNANCE_DEPLOYMENT_TX");
        if (report.transactionHash == bytes32(0)) revert InvalidEvidence("transactionHash");
        string memory evidence = vm.readFile(vm.envString("GOVERNANCE_RPC_EVIDENCE_FILE"));
        if (vm.parseJsonUint(evidence, ".verificationBlock") != block.number) {
            revert InvalidEvidence("verificationBlock");
        }
        string memory receipt = vm.parseJsonString(evidence, ".receipt");
        string memory transaction = vm.parseJsonString(evidence, ".transaction");
        report.deploymentBlock =
            _checkReceipt(receipt, vm.parseJsonString(evidence, ".canonical"), plan, report.transactionHash);
        _checkTransaction(transaction, receipt, plan, report.transactionHash);

        address[] memory outsiders = new address[](1);
        outsiders[0] = plan.deployer;
        TimelockChecks.requireGovernanceTimelock(plan.timelock, plan.multisig, outsiders);
        console2.log("Governance creation and visible roles match the reviewed deployment plan");
        console2.log("Timelock", plan.timelock);
        console2.log("Chain ID", report.chainId);
        console2.log("Verification block", report.verificationBlock);
        console2.log("Deployment block", report.deploymentBlock);
        console2.log("Deployment transaction");
        console2.logBytes32(report.transactionHash);
        console2.log("Safe owners/threshold and subsequent Timelock history require separate review");
    }

    function _readPlan(string memory manifest) private view returns (Plan memory plan) {
        if (vm.parseJsonUint(manifest, ".schemaVersion") != 1) revert InvalidManifest("schemaVersion");
        if (vm.parseJsonUint(manifest, ".chainId") != block.chainid) revert InvalidManifest("chainId");
        plan.deployer = vm.parseJsonAddress(manifest, ".deployer");
        plan.multisig = vm.parseJsonAddress(manifest, ".governanceMultisig");
        plan.timelock = vm.parseJsonAddress(manifest, ".timelock");
        if (plan.deployer == address(0)) revert InvalidManifest("deployer");
        if (!TimelockChecks.isContractAccount(plan.multisig) || plan.multisig == plan.deployer) {
            revert InvalidManifest("governanceMultisig");
        }
        uint256 rawNonce = vm.parseJsonUint(manifest, ".creationNonce");
        if (rawNonce > type(uint64).max) revert InvalidManifest("creationNonce");
        plan.nonce = uint64(rawNonce);
        if (plan.timelock != vm.computeCreateAddress(plan.deployer, plan.nonce)) revert InvalidManifest("timelock");
        if (vm.parseJsonUint(manifest, ".minDelay") != TimelockChecks.configuredDelay()) {
            revert InvalidManifest("minDelay");
        }
        if (vm.parseJsonAddress(manifest, ".bootstrapAdmin") != address(0)) revert InvalidManifest("bootstrapAdmin");
        address[] memory roles = new address[](1);
        roles[0] = plan.multisig;
        bytes32 roleHash = keccak256(abi.encode(roles));
        if (
            keccak256(abi.encode(vm.parseJsonAddressArray(manifest, ".proposers"))) != roleHash
                || keccak256(abi.encode(vm.parseJsonAddressArray(manifest, ".executors"))) != roleHash
        ) revert InvalidManifest("roles");
        bytes memory arguments = abi.encode(TimelockChecks.configuredDelay(), roles, roles, address(0));
        if (keccak256(vm.parseJsonBytes(manifest, ".constructorArguments")) != keccak256(arguments)) {
            revert InvalidManifest("constructorArguments");
        }
        if (vm.parseJsonBytes32(manifest, ".creationCodeHash") != keccak256(type(TimelockController).creationCode)) {
            revert InvalidManifest("creationCodeHash");
        }
        plan.initCodeHash = keccak256(bytes.concat(type(TimelockController).creationCode, arguments));
        if (vm.parseJsonBytes32(manifest, ".initCodeHash") != plan.initCodeHash) {
            revert InvalidManifest("initCodeHash");
        }
        if (vm.parseJsonBytes32(manifest, ".runtimeCodeHash") != keccak256(type(TimelockController).runtimeCode)) {
            revert InvalidManifest("runtimeCodeHash");
        }
    }

    function _checkReceipt(string memory receipt, string memory canonical, Plan memory plan, bytes32 transactionHash)
        private
        view
        returns (uint256 number)
    {
        if (vm.parseJsonBytes32(receipt, ".transactionHash") != transactionHash) {
            revert InvalidEvidence("transactionHash");
        }
        if (vm.parseJsonUint(receipt, ".status") != 1) revert InvalidEvidence("status");
        if (vm.parseJsonAddress(receipt, ".contractAddress") != plan.timelock) {
            revert InvalidEvidence("contractAddress");
        }
        if (vm.parseJsonAddress(receipt, ".from") != plan.deployer) revert InvalidEvidence("receiptFrom");
        number = vm.parseJsonUint(receipt, ".blockNumber");
        if (number > block.number) revert InvalidEvidence("deploymentBlock");
        bytes32 hash = vm.parseJsonBytes32(receipt, ".blockHash");
        if (hash == bytes32(0)) revert InvalidEvidence("blockHash");
        if (vm.parseJsonUint(canonical, ".number") != number || vm.parseJsonBytes32(canonical, ".hash") != hash) {
            revert InvalidEvidence("canonicalBlock");
        }
        bytes32[] memory transactions = vm.parseJsonBytes32Array(canonical, ".transactions");
        uint256 index = vm.parseJsonUint(receipt, ".transactionIndex");
        if (index >= transactions.length || transactions[index] != transactionHash) {
            revert InvalidEvidence("transactionIndex");
        }
    }

    function _checkTransaction(string memory transaction, string memory receipt, Plan memory plan, bytes32 hash)
        private
        view
    {
        if (vm.parseJsonBytes32(transaction, ".hash") != hash) revert InvalidEvidence("transactionHash");
        if (vm.parseJsonAddress(transaction, ".from") != plan.deployer) revert InvalidEvidence("sender");
        if (vm.parseJsonUint(transaction, ".nonce") != plan.nonce) revert InvalidEvidence("nonce");
        if (vm.parseJsonUint(transaction, ".value") != 0) revert InvalidEvidence("value");
        // A successful CREATE receipt must identify the resulting contract. Foundry maps JSON null to
        // a zero word; the RPC runner also requires literal null for both destination fields.
        if (
            keccak256(vm.parseJson(transaction, ".to")) != keccak256(abi.encode(bytes32(0)))
                || keccak256(vm.parseJson(receipt, ".to")) != keccak256(abi.encode(bytes32(0)))
        ) revert InvalidEvidence("destination");
        if (keccak256(vm.parseJsonBytes(transaction, ".input")) != plan.initCodeHash) {
            revert InvalidEvidence("initCode");
        }
        if (vm.keyExistsJson(transaction, ".chainId") && vm.parseJsonUint(transaction, ".chainId") != block.chainid) {
            revert InvalidEvidence("chainId");
        }
        if (
            vm.parseJsonBytes32(transaction, ".blockHash") != vm.parseJsonBytes32(receipt, ".blockHash")
                || vm.parseJsonUint(transaction, ".blockNumber") != vm.parseJsonUint(receipt, ".blockNumber")
                || vm.parseJsonUint(transaction, ".transactionIndex") != vm.parseJsonUint(receipt, ".transactionIndex")
        ) revert InvalidEvidence("transactionBlock");
    }
}
