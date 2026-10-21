// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {ScriptBroadcast} from "../libraries/ScriptBroadcast.sol";
import {TimelockChecks} from "../libraries/TimelockChecks.sol";
import {Script, console2} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";
import {IAdapterRegistryManagement} from "../../src/adapter/interfaces/IAdapterRegistryManagement.sol";

/// @notice Deploys a Router UUPS proxy and its immutable Engine under the existing governance timelock.
/// @dev Leaves swaps paused and Engine unbound. The shared bootstrap batch configures them later.
///      TimelockChecks verifies visible governance state, not deployment provenance or unknown role holders.
contract DeployRouter is Script {
    error InvalidInput(bytes32 field);
    error RegistryGovernanceMismatch(address registry, address expected, address actual);

    function run() external returns (AggregatorRouter router, RouterEngine engine, TimelockController timelock) {
        ScriptBroadcast.Signer memory signer = ScriptBroadcast.resolveUnbound(vm, "DEPLOYER_PRIVATE_KEY");
        timelock = TimelockController(payable(vm.envAddress("TIMELOCK")));
        address multisig = vm.envAddress("GOVERNANCE_MULTISIG");
        address operator_ = vm.envAddress("OPERATOR_MULTISIG");
        address guardian_ = vm.envAddress("GUARDIAN");
        address registry = vm.envAddress("ADAPTER_REGISTRY");
        address wrapped = vm.envAddress("WRAPPED_NATIVE");
        if (!TimelockChecks.isContractAccount(multisig) || multisig == address(timelock)) {
            revert InvalidInput("GOVERNANCE_MULTISIG");
        }
        if (!TimelockChecks.isContractAccount(operator_) || operator_ == address(timelock)) {
            revert InvalidInput("OPERATOR_MULTISIG");
        }
        if (guardian_ == address(0) || guardian_ == address(timelock)) revert InvalidInput("GUARDIAN");
        address[] memory outsiders = new address[](3);
        outsiders[0] = signer.account;
        outsiders[1] = operator_;
        outsiders[2] = guardian_;
        TimelockChecks.requireGovernanceTimelock(address(timelock), multisig, outsiders);
        if (registry.code.length == 0) revert InvalidInput("ADAPTER_REGISTRY");
        address registryGovernance = IAdapterRegistryManagement(registry).governance();
        if (IAdapterRegistryManagement(registry).MIN_GOVERNANCE_DELAY() != TimelockChecks.configuredDelay()) {
            revert InvalidInput("GOVERNANCE_DELAY_SECONDS");
        }
        if (registryGovernance != address(timelock)) {
            revert RegistryGovernanceMismatch(registry, address(timelock), registryGovernance);
        }
        if (wrapped.code.length == 0) revert InvalidInput("WRAPPED_NATIVE");
        RouterEngine.Limits memory limits = RouterEngine.Limits(
            uint16(_resourceLimit("ROUTER_MAX_INSTRUCTIONS", 1, type(uint16).max)),
            uint8(_resourceLimit("ROUTER_MAX_JIT_CANDIDATES", 0, type(uint8).max)),
            uint8(_resourceLimit("ROUTER_MAX_MERGE_INPUTS", 2, type(uint8).max)),
            uint32(_resourceLimit("ROUTER_MAX_ROUTE_BYTES", 64, type(uint32).max)),
            uint32(_resourceLimit("ROUTER_MAX_QUOTE_GAS", 1, type(uint32).max)),
            uint32(_resourceLimit("ROUTER_QUOTE_GAS_RESERVE", 30_000, type(uint32).max))
        );
        ScriptBroadcast.start(vm, signer);
        AggregatorRouter impl = new AggregatorRouter();
        router = AggregatorRouter(
            payable(address(
                    new ERC1967Proxy(
                        address(impl),
                        abi.encodeCall(
                            AggregatorRouter.initialize, (address(timelock), operator_, guardian_, wrapped, registry)
                        )
                    )
                ))
        );
        engine = new RouterEngine(address(router), IAdapterRegistry(registry), limits);
        vm.stopBroadcast();
        console2.log("Deployer", signer.account);
        console2.log("Timelock", address(timelock));
        console2.log("Router implementation", address(impl));
        console2.log("Router proxy", address(router));
        console2.log("Immutable Engine (not activated)", address(engine));
        _writeManifest(router, engine, signer.account, multisig, address(impl), limits);
    }

    /// @dev Validate every immutable limit before starting the first deployment transaction.
    function _resourceLimit(string memory field, uint256 minimum, uint256 maximum)
        private
        view
        returns (uint256 value)
    {
        value = vm.envUint(field);
        if (value < minimum || value > maximum) revert InvalidInput(bytes32(bytes(field)));
    }

    /// @dev Written during simulation; addresses must be verified on chain after broadcast.
    function _writeManifest(
        AggregatorRouter router,
        RouterEngine engine,
        address deployer,
        address multisig,
        address routerImplementation,
        RouterEngine.Limits memory limits
    ) private {
        string memory object = "router";
        vm.serializeUint(object, "chainId", block.chainid);
        vm.serializeUint(object, "governanceDelaySeconds", TimelockChecks.configuredDelay());
        vm.serializeAddress(object, "deployer", deployer);
        vm.serializeAddress(object, "governanceMultisig", multisig);
        vm.serializeAddress(object, "operator", router.operator());
        vm.serializeAddress(object, "guardian", router.guardian());
        vm.serializeAddress(object, "router", address(router));
        vm.serializeAddress(object, "routerImplementation", routerImplementation);
        vm.serializeBytes32(object, "routerImplementationCodehash", routerImplementation.codehash);
        vm.serializeBytes32(object, "engineCodehash", address(engine).codehash);
        vm.serializeBytes(object, "engineConstructorArguments", abi.encode(address(router), engine.REGISTRY(), limits));
        vm.serializeAddress(object, "registry", router.registry());
        vm.serializeAddress(object, "wrappedNative", router.wrappedNative());
        vm.serializeUint(object, "routeFormatVersion", engine.FORMAT_VERSION());
        vm.serializeUint(object, "engineInterfaceVersion", engine.INTERFACE_VERSION());
        vm.serializeAddress(object, "engine", address(engine));
        string memory json = vm.serializeAddress(object, "timelock", router.governance());
        vm.writeJson(
            json,
            string.concat("deployments/router-", vm.toString(block.chainid), "-", vm.toString(address(router)), ".json")
        );
    }
}
