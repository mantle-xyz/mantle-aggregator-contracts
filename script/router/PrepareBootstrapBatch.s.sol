// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {RouterFees} from "../../src/router/RouterFees.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {IAdapterRegistryManagement} from "../../src/adapter/interfaces/IAdapterRegistryManagement.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";
import {FeePolicy, FeeProduct} from "../../src/interfaces/RouterTypes.sol";
import {ScriptBroadcast} from "../libraries/ScriptBroadcast.sol";
import {TimelockChecks} from "../libraries/TimelockChecks.sol";

interface IAdapterBinding {
    function FACTORY() external view returns (address);
    function CALLBACK_SELECTOR() external view returns (bytes4);
}

/// @notice Prepares one atomic bootstrap operation without signing or broadcasting transactions.
/// @dev Deployment manifests are reviewed inputs, not proof of deployment provenance. In particular,
///      matching adapter hashes and binding getters do not prove the canonical implementation.
contract PrepareBootstrapBatch is Script {
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    struct Plan {
        string routerManifest;
        string registryManifest;
        string adaptersManifest;
        address feeRecipient;
        uint32[6] quoteGas;
        bytes32[6] revisions;
        bytes32 engineStateHash;
    }

    struct Batch {
        address timelock;
        address[] targets;
        uint256[] values;
        bytes[] calls;
        bytes32 salt;
        bytes32 operationId;
        bytes scheduleCalldata;
        bytes executeCalldata;
    }

    error InvalidPlan(bytes32 field);
    error InvalidAdapter(uint256 index, bytes32 field);
    error OperationNotReady(bytes32 operationId);

    function run() external returns (Batch memory batch) {
        ScriptBroadcast.requireReadOnly(vm);
        string memory checkFile = vm.envOr("BOOTSTRAP_CHECK_FILE", string(""));
        if (bytes(checkFile).length != 0) return _check(checkFile);
        Plan memory plan;
        plan.routerManifest = vm.readFile(vm.envString("ROUTER_MANIFEST"));
        plan.registryManifest = vm.readFile(vm.envString("REGISTRY_MANIFEST"));
        plan.adaptersManifest = vm.readFile(vm.envString("ADAPTERS_MANIFEST"));
        plan.feeRecipient = vm.envAddress("FEE_RECIPIENT");
        for (uint256 i; i < 6; ++i) {
            uint256 gasLimit = vm.envUint(string.concat(_inputPrefix(i), "_QUOTE_GAS"));
            if (gasLimit == 0 || gasLimit > type(uint32).max) revert InvalidAdapter(i, "quoteGas");
            plan.quoteGas[i] = uint32(gasLimit);
            plan.revisions[i] = vm.envBytes32(string.concat(_inputPrefix(i), "_REVISION"));
        }
        plan.engineStateHash = _engineState(RouterEngine(_address(plan.routerManifest, ".engine")));
        batch = _validatedBatch(plan);
        if (TimelockController(payable(batch.timelock)).isOperation(batch.operationId)) {
            revert InvalidPlan("operationAlreadyScheduled");
        }
        _write(plan, batch);
        console2.log("Timelock", batch.timelock);
        console2.log("Operation ID");
        console2.logBytes32(batch.operationId);
    }

    function _check(string memory path) private view returns (Batch memory batch) {
        string memory json = vm.readFile(path);
        Plan memory plan = abi.decode(vm.parseJsonBytes(json, ".encodedPlan"), (Plan));
        batch = _validatedBatch(plan);
        if (
            vm.parseJsonUint(json, ".chainId") != block.chainid || _address(json, ".timelock") != batch.timelock
                || _address(json, ".router") != _address(plan.routerManifest, ".router")
                || _address(json, ".engine") != _address(plan.routerManifest, ".engine")
                || _address(json, ".registry") != _address(plan.registryManifest, ".registry")
                || _address(json, ".feeRecipient") != plan.feeRecipient
                || keccak256(abi.encode(vm.parseJsonAddressArray(json, ".targets")))
                    != keccak256(abi.encode(batch.targets))
                || keccak256(abi.encode(vm.parseJsonUintArray(json, ".values"))) != keccak256(abi.encode(batch.values))
                || keccak256(abi.encode(vm.parseJsonBytesArray(json, ".calls"))) != keccak256(abi.encode(batch.calls))
                || vm.parseJsonBytes32(json, ".predecessor") != bytes32(0)
                || vm.parseJsonBytes32(json, ".salt") != batch.salt
                || vm.parseJsonBytes32(json, ".operationId") != batch.operationId
                || keccak256(vm.parseJsonBytes(json, ".scheduleCalldata")) != keccak256(batch.scheduleCalldata)
                || keccak256(vm.parseJsonBytes(json, ".executeCalldata")) != keccak256(batch.executeCalldata)
        ) revert InvalidPlan("savedBatch");
        for (uint256 i; i < 6; ++i) {
            string memory entry = string.concat(".", _source(i));
            if (
                vm.parseJsonUint(json, string.concat(entry, ".expectedAdapterId")) != i + 1
                    || _address(json, string.concat(entry, ".executor"))
                        != _address(plan.adaptersManifest, string.concat(entry, ".executor"))
                    || _address(json, string.concat(entry, ".quoter"))
                        != _address(plan.adaptersManifest, string.concat(entry, ".quoter"))
                    || vm.parseJsonUint(json, string.concat(entry, ".quoteMode")) != (i < 2 ? 1 : 2)
                    || vm.parseJsonUint(json, string.concat(entry, ".quoteGasLimit")) != plan.quoteGas[i]
                    || vm.parseJsonBytes32(json, string.concat(entry, ".revision")) != plan.revisions[i]
            ) revert InvalidPlan("savedRegistration");
        }
        if (!TimelockController(payable(batch.timelock)).isOperationReady(batch.operationId)) {
            revert OperationNotReady(batch.operationId);
        }
        console2.log("Bootstrap operation is ready and current state matches the saved plan");
    }

    function _validatedBatch(Plan memory plan) private view returns (Batch memory batch) {
        _validateDeployments(plan);
        AggregatorRouter router = AggregatorRouter(payable(_address(plan.routerManifest, ".router")));
        RouterEngine engine = RouterEngine(_address(plan.routerManifest, ".engine"));
        batch.timelock = router.governance();
        batch.targets = new address[](9);
        batch.values = new uint256[](9);
        batch.calls = new bytes[](9);
        string[] memory sources = vm.parseJsonStringArray(plan.adaptersManifest, ".sources");
        if (sources.length != 6) revert InvalidPlan("sources");
        for (uint256 i; i < 6; ++i) {
            if (keccak256(bytes(sources[i])) != keccak256(bytes(_source(i)))) revert InvalidAdapter(i, "source");
            batch.targets[i] = router.registry();
            batch.calls[i] = _adapterCall(plan, i, engine.MAX_QUOTE_GAS());
        }
        FeePolicy memory policy = FeePolicy(FeeProduct.SPOT, 0, plan.feeRecipient);
        bytes32 policyHash = router.hashFeePolicy(policy);
        (bool exists,) = address(router).staticcall(abi.encodeCall(RouterFees.getFeePolicy, (policyHash)));
        if (exists || router.currentFeePolicy(FeeProduct.SPOT) != bytes32(0)) revert InvalidPlan("feePolicyExists");
        // Even a disabled policy permanently marks its recipient, which prevents Engine binding.
        // Phase one admits only the zero-fee SPOT policy, so this is the sole possible collision.
        bytes32 enginePolicy = router.hashFeePolicy(FeePolicy(FeeProduct.SPOT, 0, address(engine)));
        (bool engineIsRecipient,) = address(router).staticcall(abi.encodeCall(RouterFees.getFeePolicy, (enginePolicy)));
        if (engineIsRecipient) revert InvalidPlan("engineFeeRecipient");
        for (uint256 i = 6; i < 9; ++i) {
            batch.targets[i] = address(router);
        }
        batch.calls[6] = abi.encodeCall(AggregatorRouter.setEngine, (address(engine)));
        batch.calls[7] = abi.encodeCall(RouterFees.registerFeePolicy, (policy));
        batch.calls[8] = abi.encodeCall(RouterFees.setCurrentFeePolicy, (FeeProduct.SPOT, policyHash));
        batch.salt = keccak256(abi.encode("aggregator-bootstrap-v1", block.chainid, plan));
        TimelockController timelock = TimelockController(payable(batch.timelock));
        batch.operationId =
            timelock.hashOperationBatch(batch.targets, batch.values, batch.calls, bytes32(0), batch.salt);
        batch.scheduleCalldata = abi.encodeCall(
            TimelockController.scheduleBatch,
            (batch.targets, batch.values, batch.calls, bytes32(0), batch.salt, timelock.getMinDelay())
        );
        batch.executeCalldata = abi.encodeCall(
            TimelockController.executeBatch, (batch.targets, batch.values, batch.calls, bytes32(0), batch.salt)
        );
    }

    function _validateDeployments(Plan memory plan) private view {
        string memory r = plan.routerManifest;
        string memory a = plan.registryManifest;
        if (
            vm.parseJsonUint(r, ".chainId") != block.chainid || vm.parseJsonUint(a, ".chainId") != block.chainid
                || vm.parseJsonUint(plan.adaptersManifest, ".chainId") != block.chainid
        ) revert InvalidPlan("chainId");
        address routerAddress = _address(r, ".router");
        address engineAddress = _address(r, ".engine");
        address registryAddress = _address(a, ".registry");
        _proxy(r, ".router", ".routerImplementation", ".routerImplementationCodehash");
        _proxy(r, ".engine", ".engineImplementation", ".engineImplementationCodehash");
        _proxy(a, ".registry", ".registryImplementation", ".registryImplementationCodehash");
        AggregatorRouter router = AggregatorRouter(payable(routerAddress));
        RouterEngine engine = RouterEngine(engineAddress);
        IAdapterRegistryManagement registry = IAdapterRegistryManagement(registryAddress);
        address timelock = _address(r, ".timelock");
        address multisig = _address(r, ".governanceMultisig");
        address operator = _address(r, ".operator");
        address guardian = _address(r, ".guardian");
        address registryGuardian = _address(a, ".guardian");
        if (
            timelock != _address(a, ".governance") || multisig != _address(a, ".governanceMultisig")
                || router.governance() != timelock || engine.governance() != timelock
                || registry.governance() != timelock
        ) revert InvalidPlan("governance");
        if (!TimelockChecks.isContractAccount(multisig) || !TimelockChecks.isContractAccount(operator)) {
            revert InvalidPlan("multisig");
        }
        address[] memory outsiders = new address[](6);
        outsiders[0] = _address(r, ".deployer");
        outsiders[1] = _address(a, ".deployer");
        outsiders[2] = _address(plan.adaptersManifest, ".deployer");
        outsiders[3] = operator;
        outsiders[4] = guardian;
        outsiders[5] = registryGuardian;
        TimelockChecks.requireGovernanceTimelock(timelock, multisig, outsiders);
        if (
            router.operator() != operator || router.guardian() != guardian || registry.guardian() != registryGuardian
                || guardian == address(0) || registryGuardian == address(0)
        ) revert InvalidPlan("roles");
        if (
            router.registry() != registryAddress || _address(r, ".registry") != registryAddress
                || address(engine.REGISTRY()) != registryAddress || engine.ROUTER() != routerAddress
        ) revert InvalidPlan("bindings");
        if (router.wrappedNative() != _address(r, ".wrappedNative") || router.wrappedNative().code.length == 0) {
            revert InvalidPlan("wrappedNative");
        }
        if (!router.paused() || router.engine() != address(0) || registry.adapterCount() != 0) {
            revert InvalidPlan("bootstrapState");
        }
        if (
            engine.FORMAT_VERSION() != vm.parseJsonUint(r, ".routeFormatVersion")
                || engine.INTERFACE_VERSION() != vm.parseJsonUint(r, ".engineInterfaceVersion")
                || engine.INTERFACE_VERSION() != 1 || engine.executionRevision() == 0
                || _engineState(engine) != plan.engineStateHash
        ) revert InvalidPlan("engineState");
        address treasury = plan.feeRecipient;
        if (
            treasury == address(0) || treasury == routerAddress || treasury == engineAddress
                || treasury == registryAddress || treasury == timelock || treasury == multisig || treasury == operator
                || treasury == guardian || treasury == registryGuardian
        ) revert InvalidPlan("feeRecipient");
    }

    function _proxy(string memory json, string memory key, string memory implementationKey, string memory hashKey)
        private
        view
    {
        address proxy = _address(json, key);
        address implementation = _address(json, implementationKey);
        if (
            proxy.codehash != keccak256(type(ERC1967Proxy).runtimeCode) || implementation.code.length == 0
                || implementation.codehash != vm.parseJsonBytes32(json, hashKey)
                || vm.load(proxy, IMPLEMENTATION_SLOT) != bytes32(uint256(uint160(implementation)))
        ) revert InvalidPlan("proxyIdentity");
    }

    function _adapterCall(Plan memory plan, uint256 i, uint32 maximumGas) private view returns (bytes memory) {
        string memory path = string.concat(".", _source(i));
        string memory json = plan.adaptersManifest;
        address executor = _address(json, string.concat(path, ".executor"));
        address quoter = _address(json, string.concat(path, ".quoter"));
        address factory = _address(json, string.concat(path, ".factory"));
        if (
            executor.code.length == 0 || quoter.code.length == 0 || factory.code.length == 0 || executor == quoter
                || executor.codehash != vm.parseJsonBytes32(json, string.concat(path, ".executorCodehash"))
                || quoter.codehash != vm.parseJsonBytes32(json, string.concat(path, ".quoterCodehash"))
        ) revert InvalidAdapter(i, "code");
        if (IAdapterBinding(executor).FACTORY() != factory || IAdapterBinding(quoter).FACTORY() != factory) {
            revert InvalidAdapter(i, "factory");
        }
        for (uint256 j; j < i; ++j) {
            string memory previous = string.concat(".", _source(j));
            address previousExecutor = _address(json, string.concat(previous, ".executor"));
            address previousQuoter = _address(json, string.concat(previous, ".quoter"));
            if (
                factory == _address(json, string.concat(previous, ".factory")) || executor == previousExecutor
                    || executor == previousQuoter || quoter == previousExecutor || quoter == previousQuoter
            ) revert InvalidAdapter(i, "duplicateBinding");
        }
        IAdapterRegistry.QuoteMode mode =
            i < 2 ? IAdapterRegistry.QuoteMode.STATIC : IAdapterRegistry.QuoteMode.SANDBOX_CALL;
        if (vm.parseJsonUint(json, string.concat(path, ".quoteMode")) != uint256(mode)) {
            revert InvalidAdapter(i, "quoteMode");
        }
        if (i >= 2) {
            bytes4 callback = i == 2
                ? bytes4(keccak256("agniSwapCallback(int256,int256,bytes)"))
                : i == 5
                    ? bytes4(keccak256("fusionXV3SwapCallback(int256,int256,bytes)"))
                    : bytes4(keccak256("uniswapV3SwapCallback(int256,int256,bytes)"));
            if (
                keccak256(vm.parseJsonBytes(json, string.concat(path, ".callbackSelector")))
                        != keccak256(abi.encodePacked(callback))
                    || IAdapterBinding(executor).CALLBACK_SELECTOR() != callback
                    || IAdapterBinding(quoter).CALLBACK_SELECTOR() != callback
            ) revert InvalidAdapter(i, "callback");
        }
        if (plan.quoteGas[i] == 0 || plan.quoteGas[i] > maximumGas) revert InvalidAdapter(i, "quoteGas");
        if (plan.revisions[i] == bytes32(0)) revert InvalidAdapter(i, "revision");
        return abi.encodeCall(
            IAdapterRegistryManagement.registerAdapter, (executor, quoter, mode, plan.quoteGas[i], plan.revisions[i])
        );
    }

    function _engineState(RouterEngine engine) private view returns (bytes32) {
        return keccak256(
            abi.encode(
                engine.MAX_INSTRUCTIONS(),
                engine.MAX_JIT_CANDIDATES(),
                engine.MAX_MERGE_INPUTS(),
                engine.MAX_ROUTE_BYTES(),
                engine.MAX_QUOTE_GAS(),
                engine.QUOTE_GAS_RESERVE(),
                engine.executionRevision()
            )
        );
    }

    function _write(Plan memory plan, Batch memory batch) private {
        string memory root = "bootstrap";
        vm.serializeUint(root, "chainId", block.chainid);
        vm.serializeAddress(root, "timelock", batch.timelock);
        vm.serializeAddress(root, "router", _address(plan.routerManifest, ".router"));
        vm.serializeAddress(root, "engine", _address(plan.routerManifest, ".engine"));
        vm.serializeAddress(root, "registry", _address(plan.registryManifest, ".registry"));
        vm.serializeAddress(root, "feeRecipient", plan.feeRecipient);
        vm.serializeBytes(root, "encodedPlan", abi.encode(plan));
        vm.serializeAddress(root, "targets", batch.targets);
        vm.serializeUint(root, "values", batch.values);
        vm.serializeBytes(root, "calls", batch.calls);
        vm.serializeBytes32(root, "predecessor", bytes32(0));
        vm.serializeBytes32(root, "salt", batch.salt);
        vm.serializeBytes32(root, "operationId", batch.operationId);
        vm.serializeBytes(root, "scheduleCalldata", batch.scheduleCalldata);
        string memory json = vm.serializeBytes(root, "executeCalldata", batch.executeCalldata);
        for (uint256 i; i < 6; ++i) {
            string memory key = string.concat("bootstrap.", _source(i));
            string memory path = string.concat(".", _source(i));
            vm.serializeUint(key, "expectedAdapterId", i + 1);
            vm.serializeAddress(key, "executor", _address(plan.adaptersManifest, string.concat(path, ".executor")));
            vm.serializeAddress(key, "quoter", _address(plan.adaptersManifest, string.concat(path, ".quoter")));
            vm.serializeUint(key, "quoteMode", i < 2 ? 1 : 2);
            vm.serializeUint(key, "quoteGasLimit", plan.quoteGas[i]);
            string memory entry = vm.serializeBytes32(key, "revision", plan.revisions[i]);
            json = vm.serializeString(root, _source(i), entry);
        }
        vm.writeJson(
            json,
            string.concat(
                "deployments/bootstrap-", vm.toString(block.chainid), "-", vm.toString(batch.operationId), ".json"
            )
        );
    }

    function _address(string memory json, string memory key) private pure returns (address) {
        return vm.parseJsonAddress(json, key);
    }

    function _source(uint256 i) private pure returns (string memory) {
        string[6] memory names = ["moeClassic", "moeLB", "agni", "fluxion", "oku", "fusionX"];
        return names[i];
    }

    function _inputPrefix(uint256 i) private pure returns (string memory) {
        string[6] memory names = [
            "ADAPTER_MOE_CLASSIC", "ADAPTER_MOE_LB", "ADAPTER_AGNI", "ADAPTER_FLUXION", "ADAPTER_OKU", "ADAPTER_FUSIONX"
        ];
        return names[i];
    }
}
