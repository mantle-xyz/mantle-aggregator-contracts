// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ScriptBroadcast} from "../libraries/ScriptBroadcast.sol";
import {TimelockChecks} from "../libraries/TimelockChecks.sol";

/// @notice Deploys a fresh shared timelock with the explicitly configured delay and no bootstrap administrator.
/// @dev The governance contract alone proposes, executes and cancels operations. The timelock
///      administers itself. A contract account check does not verify a multisig's owners or threshold.
contract DeployGovernance is Script {
    error InvalidGovernanceMultisig(address account);
    error DeploymentAddressMismatch(address expected, address actual);

    function run() external returns (TimelockController timelock) {
        ScriptBroadcast.Signer memory signer = ScriptBroadcast.resolveUnbound(vm, "DEPLOYER_PRIVATE_KEY");
        address multisig = vm.envAddress("GOVERNANCE_MULTISIG");
        if (!TimelockChecks.isContractAccount(multisig) || multisig == signer.account) {
            revert InvalidGovernanceMultisig(multisig);
        }
        address[] memory roles = new address[](1);
        roles[0] = multisig;
        uint64 nonce = vm.getNonce(signer.account);
        ScriptBroadcast.start(vm, signer);
        timelock = new TimelockController(TimelockChecks.configuredDelay(), roles, roles, address(0));
        vm.stopBroadcast();

        address expected = vm.computeCreateAddress(signer.account, nonce);
        if (address(timelock) != expected) revert DeploymentAddressMismatch(expected, address(timelock));
        address[] memory outsiders = new address[](1);
        outsiders[0] = signer.account;
        TimelockChecks.requireGovernanceTimelock(address(timelock), multisig, outsiders);
        console2.log("Deployer", signer.account);
        console2.log("Governance multisig", multisig);
        console2.log("Timelock", address(timelock));
        console2.log("Minimum delay (seconds)", TimelockChecks.configuredDelay());
        _writeManifest(timelock, signer.account, nonce, multisig, roles);
    }

    /// @dev This is a simulation plan, not proof of a mined deployment. Verify the successful creation
    ///      receipt, sender, nonce, init-code hash and runtime on chain before using this timelock.
    function _writeManifest(
        TimelockController timelock,
        address deployer,
        uint64 nonce,
        address multisig,
        address[] memory roles
    ) private {
        bytes memory arguments = abi.encode(TimelockChecks.configuredDelay(), roles, roles, address(0));
        bytes memory creationCode = type(TimelockController).creationCode;
        string memory object = "governance";
        vm.serializeUint(object, "schemaVersion", 1);
        vm.serializeString(object, "status", "simulated-not-verified");
        vm.serializeUint(object, "chainId", block.chainid);
        vm.serializeUint(object, "simulatedAtBlock", block.number);
        vm.serializeAddress(object, "deployer", deployer);
        vm.serializeUint(object, "creationNonce", nonce);
        vm.serializeAddress(object, "timelock", address(timelock));
        vm.serializeAddress(object, "governanceMultisig", multisig);
        vm.serializeUint(object, "minDelay", TimelockChecks.configuredDelay());
        vm.serializeAddress(object, "bootstrapAdmin", address(0));
        vm.serializeAddress(object, "proposers", roles);
        vm.serializeAddress(object, "executors", roles);
        vm.serializeBytes(object, "constructorArguments", arguments);
        vm.serializeBytes32(object, "creationCodeHash", keccak256(creationCode));
        vm.serializeBytes32(object, "initCodeHash", keccak256(bytes.concat(creationCode, arguments)));
        string memory json = vm.serializeBytes32(object, "runtimeCodeHash", address(timelock).codehash);
        vm.writeJson(
            json,
            string.concat(
                "deployments/governance-", vm.toString(block.chainid), "-", vm.toString(address(timelock)), ".json"
            )
        );
    }
}
