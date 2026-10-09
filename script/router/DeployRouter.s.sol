// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {ScriptBroadcast} from "../libraries/ScriptBroadcast.sol";
import {Script, console2} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {RouterFees} from "../../src/router/RouterFees.sol";
import {RouterEngine} from "../../src/router/RouterEngine.sol";
import {IAdapterRegistry} from "../../src/router/interfaces/IAdapterRegistry.sol";
import {FeePolicy, FeeProduct} from "../../src/router/interfaces/RouterTypes.sol";

/// @notice Deploys Router only. Registry and protocol implementations must already exist.
/// @dev Leaves swap paused. Initial configuration still requires the 48h timelock.
contract DeployRouter is Script {
    function run() external returns (AggregatorRouter router, RouterEngine engine, TimelockController timelock) {
        ScriptBroadcast.Signer memory signer = ScriptBroadcast.resolveUnbound(vm, "DEPLOYER_PRIVATE_KEY");
        address multisig = vm.envAddress("GOVERNANCE_MULTISIG");
        address operator_ = vm.envAddress("OPERATOR_MULTISIG");
        address guardian_ = vm.envAddress("GUARDIAN");
        address registry = vm.envAddress("ADAPTER_REGISTRY");
        address wrapped = vm.envAddress("WRAPPED_NATIVE");
        address treasury = vm.envAddress("FEE_RECIPIENT");
        require(multisig.code.length > 0 && operator_.code.length > 0, "multisigs must be deployed contracts");
        require(guardian_ != address(0) && treasury != address(0), "missing role/treasury");
        require(treasury != multisig && treasury != operator_ && treasury != guardian_, "separate treasury from roles");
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
        address[] memory roles = new address[](1);
        roles[0] = multisig;
        ScriptBroadcast.start(vm, signer);
        timelock = new TimelockController(48 hours, roles, roles, address(0));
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
        _writeConfiguration(router, engine, timelock, treasury, address(impl), address(engineImpl));
    }

    function _writeConfiguration(
        AggregatorRouter router,
        RouterEngine engine,
        TimelockController timelock,
        address treasury,
        address routerImplementation,
        address engineImplementation
    ) private {
        FeePolicy memory spot = FeePolicy(FeeProduct.SPOT, 0, treasury);
        bytes32 spotHash = router.hashFeePolicy(spot);
        address[] memory targets = new address[](3);
        uint256[] memory values = new uint256[](3);
        bytes[] memory payloads = new bytes[](3);
        for (uint256 i; i < 3; ++i) {
            targets[i] = address(router);
        }
        payloads[0] = abi.encodeCall(router.setEngine, (address(engine)));
        payloads[1] = abi.encodeCall(RouterFees.registerFeePolicy, (spot));
        payloads[2] = abi.encodeCall(RouterFees.setCurrentFeePolicy, (FeeProduct.SPOT, spotHash));
        bytes32 salt =
            keccak256(abi.encode("ROUTER_INITIAL_CONFIGURATION", block.chainid, address(router), address(engine)));
        bytes memory schedule =
            abi.encodeCall(TimelockController.scheduleBatch, (targets, values, payloads, bytes32(0), salt, 48 hours));
        bytes memory execute =
            abi.encodeCall(TimelockController.executeBatch, (targets, values, payloads, bytes32(0), salt));
        string memory object = "router";
        vm.serializeUint(object, "chainId", block.chainid);
        vm.serializeAddress(object, "router", address(router));
        vm.serializeAddress(object, "routerImplementation", routerImplementation);
        vm.serializeAddress(object, "engineImplementation", engineImplementation);
        vm.serializeBytes32(object, "routerImplementationCodehash", routerImplementation.codehash);
        vm.serializeBytes32(object, "engineImplementationCodehash", engineImplementation.codehash);
        vm.serializeAddress(object, "registry", router.registry());
        vm.serializeAddress(object, "wrappedNative", router.wrappedNative());
        vm.serializeUint(object, "routeFormatVersion", engine.FORMAT_VERSION());
        vm.serializeUint(object, "engineInterfaceVersion", engine.INTERFACE_VERSION());
        vm.serializeBytes32(object, "spotFeePolicy", spotHash);
        vm.serializeAddress(object, "engine", address(engine));
        vm.serializeAddress(object, "timelock", address(timelock));
        vm.serializeBytes(object, "scheduleCalldata", schedule);
        string memory json = vm.serializeBytes(object, "executeCalldata", execute);
        vm.writeJson(
            json,
            string.concat("deployments/router-", vm.toString(block.chainid), "-", vm.toString(address(router)), ".json")
        );
    }
}
