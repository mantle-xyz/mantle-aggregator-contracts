// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {AdapterRegistry} from "../../src/adapter/AdapterRegistry.sol";
import {ScriptBroadcast} from "../libraries/ScriptBroadcast.sol";
import {TimelockChecks} from "../libraries/TimelockChecks.sol";

/// @notice Deploys the AdapterRegistry UUPS proxy bound to the shared governance timelock.
/// @dev Step 2 of the deployment order in script/README.md. TIMELOCK must be the timelock that the
///      governance step deployed. This script checks what is visible on chain (see TimelockChecks), not
///      where the timelock came from. The proxy runs `initialize` in its constructor, so no one else
///      can initialize it first. Adapters are registered later, by a timelock batch.
contract DeployAdapterRegistry is Script {
    /// @dev bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1)
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    error InvalidInput(bytes32 field);
    error DeploymentVerificationFailed(bytes32 field);

    function run() external returns (AdapterRegistry registry, AdapterRegistry implementation) {
        ScriptBroadcast.Signer memory signer = ScriptBroadcast.resolveUnbound(vm, "DEPLOYER_PRIVATE_KEY");
        address timelock = vm.envAddress("TIMELOCK");
        address multisig = vm.envAddress("GOVERNANCE_MULTISIG");
        address guardian = vm.envAddress("ADAPTER_REGISTRY_GUARDIAN");
        if (!TimelockChecks.isContractAccount(multisig) || multisig == timelock) {
            revert InvalidInput("GOVERNANCE_MULTISIG");
        }
        // The guardian disables adapters without the delay, so it must be an account of its own.
        if (guardian == address(0) || guardian == multisig || guardian == timelock) {
            revert InvalidInput("ADAPTER_REGISTRY_GUARDIAN");
        }
        address[] memory outsiders = new address[](2);
        outsiders[0] = signer.account;
        outsiders[1] = guardian;
        TimelockChecks.requireGovernanceTimelock(timelock, multisig, outsiders);

        uint64 nonce = vm.getNonce(signer.account);
        ScriptBroadcast.start(vm, signer);
        implementation = new AdapterRegistry();
        registry = AdapterRegistry(
            address(
                new ERC1967Proxy(
                    address(implementation), abi.encodeCall(AdapterRegistry.initialize, (timelock, guardian))
                )
            )
        );
        vm.stopBroadcast();

        _verifyDeployment(registry, implementation, signer.account, nonce, timelock, guardian);
        console2.log("Deployer", signer.account);
        console2.log("AdapterRegistry implementation", address(implementation));
        console2.log("AdapterRegistry proxy", address(registry));
        _writeManifest(registry, implementation, signer.account, timelock, multisig, guardian);
    }

    /// @notice Requires both contracts to be the signer's own CREATE outputs, wired and initialized as planned.
    function _verifyDeployment(
        AdapterRegistry registry,
        AdapterRegistry implementation,
        address deployer,
        uint64 nonce,
        address timelock,
        address guardian
    ) private view {
        if (address(implementation) != vm.computeCreateAddress(deployer, nonce)) {
            revert DeploymentVerificationFailed("implementation");
        }
        if (address(registry) != vm.computeCreateAddress(deployer, nonce + 1)) {
            revert DeploymentVerificationFailed("proxy");
        }
        if (address(registry).codehash != keccak256(type(ERC1967Proxy).runtimeCode)) {
            revert DeploymentVerificationFailed("proxyCode");
        }
        if (vm.load(address(registry), IMPLEMENTATION_SLOT) != bytes32(uint256(uint160(address(implementation))))) {
            revert DeploymentVerificationFailed("implementationSlot");
        }
        if (registry.governance() != timelock) revert DeploymentVerificationFailed("governance");
        if (registry.guardian() != guardian) revert DeploymentVerificationFailed("guardian");
        if (registry.adapterCount() != 0) revert DeploymentVerificationFailed("adapterCount");
    }

    /// @dev Forge writes this file while simulating, before any transaction lands, so a later step must
    ///      check every address on chain rather than trust the file.
    function _writeManifest(
        AdapterRegistry registry,
        AdapterRegistry implementation,
        address deployer,
        address timelock,
        address multisig,
        address guardian
    ) private {
        string memory object = "adapterRegistry";
        vm.serializeUint(object, "chainId", block.chainid);
        vm.serializeUint(object, "governanceDelaySeconds", TimelockChecks.configuredDelay());
        vm.serializeAddress(object, "deployer", deployer);
        vm.serializeAddress(object, "registry", address(registry));
        vm.serializeAddress(object, "registryImplementation", address(implementation));
        vm.serializeBytes32(object, "registryImplementationCodehash", address(implementation).codehash);
        vm.serializeAddress(object, "governance", timelock);
        vm.serializeAddress(object, "governanceMultisig", multisig);
        string memory json = vm.serializeAddress(object, "guardian", guardian);
        vm.writeJson(
            json,
            string.concat(
                "deployments/adapter-registry-",
                vm.toString(block.chainid),
                "-",
                vm.toString(address(registry)),
                ".json"
            )
        );
    }
}
