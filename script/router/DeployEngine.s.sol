// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {ScriptBroadcast} from "../libraries/ScriptBroadcast.sol";
import {Script, console2} from "forge-std/Script.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";

/// @notice Deploys a replacement immutable Engine for an existing Router.
/// @dev The Engine is bound to the Router's own registry and is not activated: activation is a
///      timelock `Router.setEngine` while the Router is paused. Deploying one has no effect on
///      live swaps, so it can happen at any time before the switch is scheduled.
contract DeployEngine is Script {
    error InvalidInput(bytes32 field);
    error EngineBindingMismatch(address engine);

    function run() external returns (RouterEngine engine) {
        ScriptBroadcast.Signer memory signer = ScriptBroadcast.resolveUnbound(vm, "DEPLOYER_PRIVATE_KEY");
        AggregatorRouter router = AggregatorRouter(payable(vm.envAddress("ROUTER_ADDRESS")));
        if (address(router).code.length == 0) revert InvalidInput("ROUTER_ADDRESS");
        // Read from the Router rather than taking another input: setEngine accepts only an Engine whose
        // REGISTRY equals the Router's, so a separately supplied registry could only be wrong.
        address registry = router.registry();
        if (registry.code.length == 0) revert InvalidInput("ROUTER_ADDRESS");
        RouterEngine.Limits memory limits = RouterEngine.Limits(
            uint16(_resourceLimit("ROUTER_MAX_INSTRUCTIONS", 1, type(uint16).max)),
            uint8(_resourceLimit("ROUTER_MAX_JIT_CANDIDATES", 0, type(uint8).max)),
            uint8(_resourceLimit("ROUTER_MAX_MERGE_INPUTS", 2, type(uint8).max)),
            uint32(_resourceLimit("ROUTER_MAX_ROUTE_BYTES", 64, type(uint32).max)),
            uint32(_resourceLimit("ROUTER_MAX_QUOTE_GAS", 1, type(uint32).max)),
            uint32(_resourceLimit("ROUTER_QUOTE_GAS_RESERVE", 30_000, type(uint32).max))
        );
        address previousEngine = router.engine();
        ScriptBroadcast.start(vm, signer);
        engine = new RouterEngine(address(router), IAdapterRegistry(registry), limits);
        vm.stopBroadcast();
        if (
            engine.ROUTER() != address(router) || address(engine.REGISTRY()) != registry
                || engine.INTERFACE_VERSION() != 1 || address(engine) == previousEngine
        ) revert EngineBindingMismatch(address(engine));
        console2.log("Deployer", signer.account);
        console2.log("Router", address(router));
        console2.log("Current Engine", previousEngine);
        console2.log("Replacement Engine (not activated)", address(engine));
        _writeManifest(router, engine, signer.account, previousEngine, limits);
    }

    /// @dev Same bounds as DeployRouter; validated before the deployment transaction.
    function _resourceLimit(string memory field, uint256 minimum, uint256 maximum)
        private
        view
        returns (uint256 value)
    {
        value = vm.envUint(field);
        if (value < minimum || value > maximum) revert InvalidInput(bytes32(bytes(field)));
    }

    /// @dev Written during simulation; the address must be verified on chain after broadcast.
    function _writeManifest(
        AggregatorRouter router,
        RouterEngine engine,
        address deployer,
        address previousEngine,
        RouterEngine.Limits memory limits
    ) private {
        string memory object = "engine";
        vm.serializeUint(object, "chainId", block.chainid);
        vm.serializeAddress(object, "deployer", deployer);
        vm.serializeAddress(object, "router", address(router));
        vm.serializeAddress(object, "registry", address(engine.REGISTRY()));
        vm.serializeAddress(object, "previousEngine", previousEngine);
        vm.serializeBytes32(object, "routerExecutionVersionBefore", router.executionVersion());
        vm.serializeBool(object, "routerPausedAtDeployment", router.paused());
        vm.serializeBytes32(object, "engineCodehash", address(engine).codehash);
        vm.serializeBytes(object, "engineConstructorArguments", abi.encode(address(router), engine.REGISTRY(), limits));
        vm.serializeUint(object, "maxInstructions", limits.instructions);
        vm.serializeUint(object, "maxJitCandidates", limits.jitCandidates);
        vm.serializeUint(object, "maxMergeInputs", limits.mergeInputs);
        vm.serializeUint(object, "maxRouteBytes", limits.routeBytes);
        vm.serializeUint(object, "maxQuoteGas", limits.quoteGas);
        vm.serializeUint(object, "quoteGasReserve", limits.quoteGasReserve);
        vm.serializeUint(object, "routeFormatVersion", engine.FORMAT_VERSION());
        vm.serializeUint(object, "engineInterfaceVersion", engine.INTERFACE_VERSION());
        string memory json = vm.serializeAddress(object, "engine", address(engine));
        vm.writeJson(
            json,
            string.concat("deployments/engine-", vm.toString(block.chainid), "-", vm.toString(address(engine)), ".json")
        );
    }
}
