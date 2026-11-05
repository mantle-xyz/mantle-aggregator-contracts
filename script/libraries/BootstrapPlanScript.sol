// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {RouterFees} from "../../src/router/RouterFees.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {IAdapterRegistryManagement} from "../../src/adapter/interfaces/IAdapterRegistryManagement.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";
import {FeePolicy, FeeProduct} from "../../src/interfaces/RouterTypes.sol";
import {TimelockChecks} from "./TimelockChecks.sol";
import {EngineChecks} from "./EngineChecks.sol";

interface IAdapterBinding {
    function FACTORY() external view returns (address);
    function CALLBACK_SELECTOR() external view returns (bytes4);
}

/// @notice Shared checks for the exact frozen bootstrap plan before and after execution.
/// @dev Manifests remain reviewed inputs, not independent deployment provenance proofs.
abstract contract BootstrapPlanScript is Script {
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

    function _readSavedBatch(string memory json, bool completed)
        internal
        view
        returns (Plan memory plan, Batch memory batch)
    {
        plan = abi.decode(vm.parseJsonBytes(json, ".encodedPlan"), (Plan));
        batch = _validatedBatch(plan, completed);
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
    }

    function _validatedBatch(Plan memory plan, bool completed) internal view returns (Batch memory batch) {
        _validateDeployments(plan, completed);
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
        (bool exists, bytes memory encodedPolicy) =
            address(router).staticcall(abi.encodeCall(RouterFees.getFeePolicy, (policyHash)));
        if (completed) {
            if (!exists) revert InvalidPlan("feePolicy");
            (FeePolicy memory terms, bool enabled) = abi.decode(encodedPolicy, (FeePolicy, bool));
            if (
                !enabled || terms.product != FeeProduct.SPOT || terms.feeBps != 0
                    || terms.feeRecipient != plan.feeRecipient || router.currentFeePolicy(FeeProduct.SPOT) != policyHash
            ) revert InvalidPlan("feePolicy");
        } else {
            if (exists || router.currentFeePolicy(FeeProduct.SPOT) != bytes32(0)) {
                revert InvalidPlan("feePolicyExists");
            }
            // Every registered rate marks its recipient permanently, including disabled policies.
            if (router.isFeeRecipient(address(engine))) revert InvalidPlan("engineFeeRecipient");
        }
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

    function _validateDeployments(Plan memory plan, bool completed) private view {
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
        if (
            engineAddress.codehash != vm.parseJsonBytes32(r, ".engineCodehash")
                || !EngineChecks.matchesRuntime(vm, engineAddress)
        ) {
            revert InvalidPlan("engineIdentity");
        }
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
                || router.governance() != timelock || registry.governance() != timelock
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
            router.MIN_GOVERNANCE_DELAY() != TimelockChecks.configuredDelay()
                || registry.MIN_GOVERNANCE_DELAY() != TimelockChecks.configuredDelay()
                || vm.parseJsonUint(r, ".governanceDelaySeconds") != TimelockChecks.configuredDelay()
                || vm.parseJsonUint(a, ".governanceDelaySeconds") != TimelockChecks.configuredDelay()
        ) revert InvalidPlan("governanceDelay");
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
        if (
            !router.paused() || router.engine() != (completed ? engineAddress : address(0))
                || registry.adapterCount() != (completed ? 6 : 0)
        ) revert InvalidPlan("bootstrapState");
        if (
            engine.FORMAT_VERSION() != vm.parseJsonUint(r, ".routeFormatVersion")
                || engine.INTERFACE_VERSION() != vm.parseJsonUint(r, ".engineInterfaceVersion")
                || engine.INTERFACE_VERSION() != 1 || _engineState(engine) != plan.engineStateHash
                || keccak256(vm.parseJsonBytes(r, ".engineConstructorArguments"))
                    != keccak256(abi.encode(routerAddress, engine.REGISTRY(), _engineLimits(engine)))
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

    function _engineState(RouterEngine engine) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                engine.MAX_INSTRUCTIONS(),
                engine.MAX_JIT_CANDIDATES(),
                engine.MAX_MERGE_INPUTS(),
                engine.MAX_ROUTE_BYTES(),
                engine.MAX_QUOTE_GAS(),
                engine.QUOTE_GAS_RESERVE()
            )
        );
    }

    function _engineLimits(RouterEngine engine) private view returns (RouterEngine.Limits memory) {
        return RouterEngine.Limits(
            engine.MAX_INSTRUCTIONS(),
            engine.MAX_JIT_CANDIDATES(),
            engine.MAX_MERGE_INPUTS(),
            engine.MAX_ROUTE_BYTES(),
            engine.MAX_QUOTE_GAS(),
            engine.QUOTE_GAS_RESERVE()
        );
    }

    function _address(string memory json, string memory key) internal pure returns (address) {
        return vm.parseJsonAddress(json, key);
    }

    function _source(uint256 i) internal pure returns (string memory) {
        string[6] memory names = ["moeClassic", "moeLB", "agni", "fluxion", "oku", "fusionX"];
        return names[i];
    }
}
