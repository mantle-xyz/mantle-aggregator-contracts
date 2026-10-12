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

/// @notice Deploys Router and Engine UUPS proxies bound to the existing shared governance timelock.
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
        if (registryGovernance != address(timelock)) {
            revert RegistryGovernanceMismatch(registry, address(timelock), registryGovernance);
        }
        if (wrapped.code.length == 0) revert InvalidInput("WRAPPED_NATIVE");
        uint256 instructionLimit = vm.envOr("ROUTER_MAX_INSTRUCTIONS", uint256(32));
        uint256 candidateLimit = vm.envOr("ROUTER_MAX_JIT_CANDIDATES", uint256(8));
        uint256 mergeLimit = vm.envOr("ROUTER_MAX_MERGE_INPUTS", uint256(4));
        uint256 routeLimit = vm.envOr("ROUTER_MAX_ROUTE_BYTES", uint256(65_536));
        uint256 quoteGas = vm.envOr("ROUTER_MAX_QUOTE_GAS", uint256(2_000_000));
        uint256 reserve = vm.envOr("ROUTER_QUOTE_GAS_RESERVE", uint256(50_000));
        require(
            instructionLimit <= type(uint16).max && candidateLimit <= type(uint8).max && mergeLimit <= type(uint8).max,
            "limit overflow"
        );
        require(
            routeLimit <= type(uint32).max && quoteGas <= type(uint32).max && reserve <= type(uint32).max,
            "limit overflow"
        );
        RouterEngine.Limits memory limits = RouterEngine.Limits(
            uint16(instructionLimit),
            uint8(candidateLimit),
            uint8(mergeLimit),
            uint32(routeLimit),
            uint32(quoteGas),
            uint32(reserve)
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
        RouterEngine engineImpl = new RouterEngine();
        engine = RouterEngine(
            address(
                new ERC1967Proxy(
                    address(engineImpl),
                    abi.encodeCall(RouterEngine.initialize, (address(router), IAdapterRegistry(registry), limits))
                )
            )
        );
        vm.stopBroadcast();
        console2.log("Deployer", signer.account);
        console2.log("Timelock", address(timelock));
        console2.log("Router implementation", address(impl));
        console2.log("Router proxy", address(router));
        console2.log("Engine implementation", address(engineImpl));
        console2.log("Engine proxy (not activated)", address(engine));
        _writeManifest(router, engine, signer.account, multisig, address(impl), address(engineImpl));
    }

    /// @dev Written during simulation; addresses must be verified on chain after broadcast.
    function _writeManifest(
        AggregatorRouter router,
        RouterEngine engine,
        address deployer,
        address multisig,
        address routerImplementation,
        address engineImplementation
    ) private {
        string memory object = "router";
        vm.serializeUint(object, "chainId", block.chainid);
        vm.serializeAddress(object, "deployer", deployer);
        vm.serializeAddress(object, "governanceMultisig", multisig);
        vm.serializeAddress(object, "operator", router.operator());
        vm.serializeAddress(object, "guardian", router.guardian());
        vm.serializeAddress(object, "router", address(router));
        vm.serializeAddress(object, "routerImplementation", routerImplementation);
        vm.serializeAddress(object, "engineImplementation", engineImplementation);
        vm.serializeBytes32(object, "routerImplementationCodehash", routerImplementation.codehash);
        vm.serializeBytes32(object, "engineImplementationCodehash", engineImplementation.codehash);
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
