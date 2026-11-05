// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";
import {IAdapterRegistryManagement} from "../../src/adapter/interfaces/IAdapterRegistryManagement.sol";
import {TimelockChecks} from "./TimelockChecks.sol";

/// @notice Frozen, read-only plans for registering one deployed Executor/Quoter pair on a live
///         AdapterRegistry, after the bootstrap batch.
/// @dev The batch is one timelock call, `Registry.registerAdapter(...)`. Registration appends a new id
///      and changes no existing entry or the Router's execution version, so it needs no pause. The id is
///      not part of the plan: another registration landing first shifts it, and the verifier reads the
///      assigned id from the execution receipt. Code identities and the revision are reviewed inputs;
///      the revision is computed off chain by tools/adapter-revision.py.
abstract contract AdapterRegistrationPlanScript is Script {
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    enum Stage {
        PREPARE,
        READY,
        COMPLETED
    }

    struct Plan {
        uint256 chainId;
        address router;
        address registry;
        address timelock;
        address governanceMultisig;
        address executor;
        address quoter;
        bytes32 executorCodehash;
        bytes32 quoterCodehash;
        uint8 quoteMode;
        uint32 quoteGasLimit;
        bytes32 revision;
        bytes32 registryIdentity;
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

    error InvalidAdapterPlan(bytes32 field);

    /// @return batch The exact timelock batch for the plan.
    /// @return adapterId The id holding the pair once COMPLETED; zero before.
    function _validatedBatch(Plan memory plan, Stage stage)
        internal
        view
        returns (Batch memory batch, uint16 adapterId)
    {
        if (plan.chainId != block.chainid) {
            revert InvalidAdapterPlan("chainId");
        }
        if (plan.nonce == bytes32(0)) revert InvalidAdapterPlan("salt");
        if (plan.router.code.length == 0) revert InvalidAdapterPlan("router");
        AggregatorRouter router = AggregatorRouter(payable(plan.router));
        if (router.registry() != plan.registry || plan.registry.code.length == 0) {
            revert InvalidAdapterPlan("registry");
        }
        IAdapterRegistryManagement registry = IAdapterRegistryManagement(plan.registry);
        if (registry.governance() != plan.timelock || router.governance() != plan.timelock) {
            revert InvalidAdapterPlan("governance");
        }
        if (!TimelockChecks.isContractAccount(plan.governanceMultisig)) revert InvalidAdapterPlan("multisig");
        address[] memory outsiders = new address[](3);
        outsiders[0] = registry.guardian();
        outsiders[1] = router.operator();
        outsiders[2] = router.guardian();
        TimelockChecks.requireGovernanceTimelock(plan.timelock, plan.governanceMultisig, outsiders);
        if (registry.MIN_GOVERNANCE_DELAY() != TimelockChecks.configuredDelay()) {
            revert InvalidAdapterPlan("governanceDelay");
        }
        if (_registryIdentity(plan.registry) != plan.registryIdentity) revert InvalidAdapterPlan("registryIdentity");
        _checkPair(router, plan);

        adapterId = _registeredId(registry, plan);
        if (stage == Stage.COMPLETED) {
            if (adapterId == 0) revert InvalidAdapterPlan("notRegistered");
        } else if (adapterId != 0) {
            revert InvalidAdapterPlan("alreadyRegistered");
        }

        batch.targets = new address[](1);
        batch.values = new uint256[](1);
        batch.calls = new bytes[](1);
        batch.targets[0] = plan.registry;
        batch.calls[0] = abi.encodeCall(
            IAdapterRegistryManagement.registerAdapter,
            (plan.executor, plan.quoter, IAdapterRegistry.QuoteMode(plan.quoteMode), plan.quoteGasLimit, plan.revision)
        );
        batch.salt = keccak256(abi.encode("aggregator-adapter-registration-v1", plan));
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

    /// @dev The registry accepts any code; these checks bind the call to the reviewed deployment and to
    ///      what the active Engine can run.
    function _checkPair(AggregatorRouter router, Plan memory plan) private view {
        if (plan.executor.code.length == 0 || plan.executor.codehash != plan.executorCodehash) {
            revert InvalidAdapterPlan("executor");
        }
        if (plan.quoter.code.length == 0 || plan.quoter.codehash != plan.quoterCodehash) {
            revert InvalidAdapterPlan("quoter");
        }
        if (plan.executor == plan.quoter) revert InvalidAdapterPlan("quoter");
        if (
            plan.quoteMode != uint8(IAdapterRegistry.QuoteMode.STATIC)
                && plan.quoteMode != uint8(IAdapterRegistry.QuoteMode.SANDBOX_CALL)
        ) revert InvalidAdapterPlan("quoteMode");
        if (plan.revision == bytes32(0)) revert InvalidAdapterPlan("revision");
        // The Engine rejects any reference whose registered quote gas exceeds its cap, so a larger limit
        // would admit an adapter that no route can use.
        address engine = router.engine();
        if (engine.code.length == 0 || address(RouterEngine(engine).REGISTRY()) != plan.registry) {
            revert InvalidAdapterPlan("engine");
        }
        if (plan.quoteGasLimit == 0 || plan.quoteGasLimit > RouterEngine(engine).MAX_QUOTE_GAS()) {
            revert InvalidAdapterPlan("quoteGas");
        }
    }

    /// @dev Zero when no entry uses the executor or the quoter. Once registered, the entry must match the
    ///      plan exactly; a second entry reusing either contract is rejected as ambiguous.
    function _registeredId(IAdapterRegistryManagement registry, Plan memory plan)
        private
        view
        returns (uint16 adapterId)
    {
        uint256 count = registry.adapterCount();
        for (uint256 id = 1; id <= count; ++id) {
            IAdapterRegistry.AdapterEntry memory entry = registry.getAdapter(uint16(id));
            if (entry.executor != plan.executor && entry.quoter != plan.quoter) continue;
            if (
                adapterId != 0 || entry.executor != plan.executor || entry.quoter != plan.quoter
                    || uint8(entry.quoteMode) != plan.quoteMode || entry.quoteGasLimit != plan.quoteGasLimit
                    || entry.executorCodehash != plan.executorCodehash || entry.quoterCodehash != plan.quoterCodehash
                    || entry.revision != plan.revision
            ) revert InvalidAdapterPlan("registeredEntry");
            adapterId = uint16(id);
        }
    }

    function _readSavedBatch(string memory json, Stage stage)
        internal
        view
        returns (Plan memory plan, Batch memory batch, uint16 adapterId)
    {
        plan = abi.decode(vm.parseJsonBytes(json, ".encodedPlan"), (Plan));
        (batch, adapterId) = _validatedBatch(plan, stage);
        if (
            vm.parseJsonUint(json, ".chainId") != plan.chainId || vm.parseJsonAddress(json, ".router") != plan.router
                || vm.parseJsonAddress(json, ".registry") != plan.registry
                || vm.parseJsonAddress(json, ".timelock") != plan.timelock
                || vm.parseJsonAddress(json, ".governanceMultisig") != plan.governanceMultisig
                || vm.parseJsonAddress(json, ".executor") != plan.executor
                || vm.parseJsonAddress(json, ".quoter") != plan.quoter
                || vm.parseJsonBytes32(json, ".executorCodehash") != plan.executorCodehash
                || vm.parseJsonBytes32(json, ".quoterCodehash") != plan.quoterCodehash
                || vm.parseJsonUint(json, ".quoteMode") != plan.quoteMode
                || vm.parseJsonUint(json, ".quoteGasLimit") != plan.quoteGasLimit
                || vm.parseJsonBytes32(json, ".revision") != plan.revision
                || vm.parseJsonBytes32(json, ".registryIdentity") != plan.registryIdentity
                || vm.parseJsonBytes32(json, ".predecessor") != bytes32(0)
                || vm.parseJsonBytes32(json, ".salt") != batch.salt
                || vm.parseJsonBytes32(json, ".operationId") != batch.operationId
                || keccak256(abi.encode(vm.parseJsonAddressArray(json, ".targets")))
                    != keccak256(abi.encode(batch.targets))
                || keccak256(abi.encode(vm.parseJsonUintArray(json, ".values"))) != keccak256(abi.encode(batch.values))
                || keccak256(abi.encode(vm.parseJsonBytesArray(json, ".calls"))) != keccak256(abi.encode(batch.calls))
                || keccak256(vm.parseJsonBytes(json, ".scheduleCalldata")) != keccak256(batch.scheduleCalldata)
                || keccak256(vm.parseJsonBytes(json, ".executeCalldata")) != keccak256(batch.executeCalldata)
        ) revert InvalidAdapterPlan("savedBatch");
    }

    /// @dev Everything about the Registry that registration must not change: proxy, implementation and
    ///      roles. The adapter count and entries are excluded, since registration appends to them.
    function _registryIdentity(address proxy) internal view returns (bytes32) {
        address implementation = address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT))));
        if (proxy.codehash != keccak256(type(ERC1967Proxy).runtimeCode) || implementation.code.length == 0) {
            revert InvalidAdapterPlan("proxyIdentity");
        }
        IAdapterRegistryManagement registry = IAdapterRegistryManagement(proxy);
        return keccak256(
            abi.encode(
                proxy,
                proxy.codehash,
                implementation,
                implementation.codehash,
                registry.governance(),
                registry.guardian()
            )
        );
    }
}
