// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {TimelockChecks} from "./TimelockChecks.sol";
import {EngineChecks} from "./EngineChecks.sol";

/// @notice Frozen, read-only plans for replacing the Router's immutable Engine.
/// @dev The switch is one timelock call, `Router.setEngine(next)`, which the Router accepts only
///      while paused. Preflight checks add no on-chain lock: governance rechecks the saved plan
///      immediately before execution, after pausing and after every transaction prepared for the
///      previous execution version is past its deadline. Code identities are reviewed inputs.
abstract contract EngineSwitchPlanScript is Script {
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    enum Stage {
        PREPARE,
        READY,
        COMPLETED
    }

    struct Plan {
        uint256 chainId;
        address router;
        address timelock;
        address governanceMultisig;
        address previousEngine;
        bytes32 previousExecutionVersion;
        address nextEngine;
        bytes32 nextEngineCodehash;
        bytes nextConstructorArguments;
        bytes32 routerIdentity;
        bytes32 nonce;
    }

    struct Batch {
        address[] targets;
        uint256[] values;
        bytes[] calls;
        bytes32 salt;
        bytes32 operationId;
        bytes scheduleCalldata;
        bytes executeCalldata;
    }

    error InvalidEnginePlan(bytes32 field);

    function _validatedBatch(Plan memory plan, Stage stage) internal view returns (Batch memory batch) {
        if (plan.chainId != block.chainid) revert InvalidEnginePlan("chainId");
        if (plan.nonce == bytes32(0)) revert InvalidEnginePlan("salt");
        if (plan.router.code.length == 0) revert InvalidEnginePlan("router");
        AggregatorRouter router = AggregatorRouter(payable(plan.router));
        if (router.governance() != plan.timelock) revert InvalidEnginePlan("governance");
        if (!TimelockChecks.isContractAccount(plan.governanceMultisig)) revert InvalidEnginePlan("multisig");
        address[] memory outsiders = new address[](2);
        outsiders[0] = router.operator();
        outsiders[1] = router.guardian();
        TimelockChecks.requireGovernanceTimelock(plan.timelock, plan.governanceMultisig, outsiders);
        if (router.MIN_GOVERNANCE_DELAY() != TimelockChecks.configuredDelay()) {
            revert InvalidEnginePlan("governanceDelay");
        }
        if (_routerIdentity(router) != plan.routerIdentity) revert InvalidEnginePlan("routerIdentity");
        if (plan.previousEngine == address(0) || plan.previousExecutionVersion == bytes32(0)) {
            revert InvalidEnginePlan("previousEngine");
        }
        _checkNextEngine(router, plan);
        bytes32 version = router.executionVersion();
        if (stage == Stage.COMPLETED) {
            if (router.engine() != plan.nextEngine) revert InvalidEnginePlan("activeEngine");
            if (version == bytes32(0) || version == plan.previousExecutionVersion) {
                revert InvalidEnginePlan("executionVersion");
            }
        } else {
            if (router.engine() != plan.previousEngine || version != plan.previousExecutionVersion) {
                revert InvalidEnginePlan("previousEngine");
            }
            // setEngine reverts unless paused; refuse to call a plan ready before the pause.
            if (stage == Stage.READY && !router.paused()) revert InvalidEnginePlan("routerNotPaused");
        }
        batch.targets = new address[](1);
        batch.values = new uint256[](1);
        batch.calls = new bytes[](1);
        batch.targets[0] = plan.router;
        batch.calls[0] = abi.encodeCall(AggregatorRouter.setEngine, (plan.nextEngine));
        batch.salt = keccak256(abi.encode("aggregator-engine-switch-v1", plan));
        TimelockController timelock = TimelockController(payable(plan.timelock));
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

    /// @dev The replacement must be the compiled Engine, bound to this Router and its registry, with the
    ///      reviewed constructor arguments, and acceptable to setEngine.
    function _checkNextEngine(AggregatorRouter router, Plan memory plan) private view {
        address next = plan.nextEngine;
        if (next == plan.previousEngine || next.code.length == 0) revert InvalidEnginePlan("nextEngine");
        if (!EngineChecks.matchesRuntime(vm, next)) revert InvalidEnginePlan("engineIdentity");
        if (next.codehash != plan.nextEngineCodehash) revert InvalidEnginePlan("engineCodehash");
        RouterEngine engine = RouterEngine(next);
        RouterEngine.Limits memory limits = RouterEngine.Limits(
            engine.MAX_INSTRUCTIONS(),
            engine.MAX_JIT_CANDIDATES(),
            engine.MAX_MERGE_INPUTS(),
            engine.MAX_ROUTE_BYTES(),
            engine.MAX_QUOTE_GAS(),
            engine.QUOTE_GAS_RESERVE()
        );
        if (
            keccak256(abi.encode(engine.ROUTER(), engine.REGISTRY(), limits))
                != keccak256(plan.nextConstructorArguments)
        ) revert InvalidEnginePlan("constructorArguments");
        if (
            engine.ROUTER() != plan.router || address(engine.REGISTRY()) != router.registry()
                || engine.INTERFACE_VERSION() != 1 || engine.executionRevision() == 0 || router.isFeeRecipient(next)
        ) revert InvalidEnginePlan("bindings");
    }

    function _readSavedBatch(string memory json, Stage stage)
        internal
        view
        returns (Plan memory plan, Batch memory batch)
    {
        plan = abi.decode(vm.parseJsonBytes(json, ".encodedPlan"), (Plan));
        batch = _validatedBatch(plan, stage);
        if (
            vm.parseJsonUint(json, ".chainId") != plan.chainId || vm.parseJsonAddress(json, ".router") != plan.router
                || vm.parseJsonAddress(json, ".timelock") != plan.timelock
                || vm.parseJsonAddress(json, ".governanceMultisig") != plan.governanceMultisig
                || vm.parseJsonAddress(json, ".previousEngine") != plan.previousEngine
                || vm.parseJsonBytes32(json, ".previousExecutionVersion") != plan.previousExecutionVersion
                || vm.parseJsonAddress(json, ".nextEngine") != plan.nextEngine
                || vm.parseJsonBytes32(json, ".nextEngineCodehash") != plan.nextEngineCodehash
                || keccak256(vm.parseJsonBytes(json, ".nextConstructorArguments"))
                    != keccak256(plan.nextConstructorArguments)
                || vm.parseJsonBytes32(json, ".routerIdentity") != plan.routerIdentity
                || vm.parseJsonBytes32(json, ".predecessor") != bytes32(0)
                || vm.parseJsonBytes32(json, ".salt") != batch.salt
                || vm.parseJsonBytes32(json, ".operationId") != batch.operationId
                || keccak256(abi.encode(vm.parseJsonAddressArray(json, ".targets")))
                    != keccak256(abi.encode(batch.targets))
                || keccak256(abi.encode(vm.parseJsonUintArray(json, ".values"))) != keccak256(abi.encode(batch.values))
                || keccak256(abi.encode(vm.parseJsonBytesArray(json, ".calls"))) != keccak256(abi.encode(batch.calls))
                || keccak256(vm.parseJsonBytes(json, ".scheduleCalldata")) != keccak256(batch.scheduleCalldata)
                || keccak256(vm.parseJsonBytes(json, ".executeCalldata")) != keccak256(batch.executeCalldata)
        ) revert InvalidEnginePlan("savedBatch");
    }

    /// @dev Everything about the Router that the switch must not change, excluding the Engine binding
    ///      itself and the pause flag, which the operator procedure toggles around the switch.
    function _routerIdentity(AggregatorRouter router) internal view returns (bytes32) {
        address proxy = address(router);
        address implementation = address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT))));
        if (proxy.codehash != keccak256(type(ERC1967Proxy).runtimeCode) || implementation.code.length == 0) {
            revert InvalidEnginePlan("proxyIdentity");
        }
        return keccak256(
            abi.encode(
                proxy,
                proxy.codehash,
                implementation,
                implementation.codehash,
                router.governance(),
                router.operator(),
                router.guardian(),
                router.registry(),
                router.wrappedNative()
            )
        );
    }
}
