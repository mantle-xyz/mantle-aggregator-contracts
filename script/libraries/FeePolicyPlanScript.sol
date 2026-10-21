// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {RouterFees} from "../../src/router/RouterFees.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {FeePolicy, FeeProduct} from "../../src/interfaces/RouterTypes.sol";
import {TimelockChecks} from "./TimelockChecks.sol";
import {EngineChecks} from "./EngineChecks.sol";

/// @notice Frozen, read-only plans for changing the current SPOT fee policy.
/// @dev Preflight checks do not add an on-chain state lock. Governance must recheck immediately
///      before execution. Captured code identities are reviewed inputs, not deployment provenance.
abstract contract FeePolicyPlanScript is Script {
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    struct Plan {
        uint256 chainId;
        address router;
        address timelock;
        address governanceMultisig;
        FeePolicy terms;
        bytes32 previousPolicy;
        bytes32 previousState;
        bool targetExists;
        bool targetEnabled;
        bytes32 configurationHash;
        bytes32 nonce;
    }

    struct Batch {
        address[] targets;
        uint256[] values;
        bytes[] calls;
        bytes32 policyHash;
        bytes32 salt;
        bytes32 operationId;
        bytes scheduleCalldata;
        bytes executeCalldata;
    }

    error InvalidFeePlan(bytes32 field);

    function _validatedBatch(Plan memory plan, bool completed) internal view returns (Batch memory batch) {
        if (plan.chainId != block.chainid) revert InvalidFeePlan("chainId");
        AggregatorRouter router = AggregatorRouter(payable(plan.router));
        if (plan.nonce == bytes32(0)) revert InvalidFeePlan("salt");
        if (router.governance() != plan.timelock) revert InvalidFeePlan("governance");
        if (!TimelockChecks.isContractAccount(plan.governanceMultisig)) revert InvalidFeePlan("multisig");
        address[] memory outsiders = new address[](2);
        outsiders[0] = router.operator();
        outsiders[1] = router.guardian();
        TimelockChecks.requireGovernanceTimelock(plan.timelock, plan.governanceMultisig, outsiders);
        if (router.MIN_GOVERNANCE_DELAY() != TimelockChecks.configuredDelay()) {
            revert InvalidFeePlan("governanceDelay");
        }
        if (_configuration(router) != plan.configurationHash) revert InvalidFeePlan("configuration");
        address recipient = plan.terms.feeRecipient;
        if (
            plan.terms.product != FeeProduct.SPOT || plan.terms.feeBps >= 10_000 || recipient == address(0)
                || recipient == plan.router || recipient == router.engine()
        ) revert InvalidFeePlan("terms");
        batch.policyHash = router.hashFeePolicy(plan.terms);
        if (plan.targetEnabled && !plan.targetExists) revert InvalidFeePlan("targetState");
        (bool exists, bool enabled, bytes32 state) = _policyState(router, batch.policyHash);
        if (completed) {
            if (!exists || !enabled || router.currentFeePolicy(FeeProduct.SPOT) != batch.policyHash) {
                revert InvalidFeePlan("activePolicy");
            }
        } else {
            if (
                router.currentFeePolicy(FeeProduct.SPOT) != plan.previousPolicy
                    || _existingPolicyState(router, plan.previousPolicy) != plan.previousState
            ) revert InvalidFeePlan("previousPolicy");
            if (exists != plan.targetExists || enabled != plan.targetEnabled) {
                revert InvalidFeePlan("targetState");
            }
        }
        if (exists && state != keccak256(abi.encode(plan.terms, enabled))) revert InvalidFeePlan("terms");
        if (plan.previousPolicy == batch.policyHash && plan.targetEnabled) revert InvalidFeePlan("noChange");
        uint256 length = plan.targetExists && plan.targetEnabled ? 1 : 2;
        batch.targets = new address[](length);
        batch.values = new uint256[](length);
        batch.calls = new bytes[](length);
        for (uint256 i; i < length; ++i) {
            batch.targets[i] = plan.router;
        }
        if (!plan.targetExists) {
            batch.calls[0] = abi.encodeCall(RouterFees.registerFeePolicy, (plan.terms));
        } else if (!plan.targetEnabled) {
            batch.calls[0] = abi.encodeCall(RouterFees.setFeePolicyEnabled, (batch.policyHash, true));
        }
        batch.calls[length - 1] = abi.encodeCall(RouterFees.setCurrentFeePolicy, (FeeProduct.SPOT, batch.policyHash));
        batch.salt = keccak256(abi.encode("aggregator-fee-policy-v1", plan));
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

    function _readSavedBatch(string memory json, bool completed)
        internal
        view
        returns (Plan memory plan, Batch memory batch)
    {
        plan = abi.decode(vm.parseJsonBytes(json, ".encodedPlan"), (Plan));
        batch = _validatedBatch(plan, completed);
        if (
            vm.parseJsonUint(json, ".chainId") != plan.chainId || vm.parseJsonAddress(json, ".router") != plan.router
                || vm.parseJsonAddress(json, ".timelock") != plan.timelock
                || vm.parseJsonAddress(json, ".governanceMultisig") != plan.governanceMultisig
                || vm.parseJsonUint(json, ".feeBps") != plan.terms.feeBps
                || vm.parseJsonAddress(json, ".feeRecipient") != plan.terms.feeRecipient
                || vm.parseJsonBytes32(json, ".previousPolicy") != plan.previousPolicy
                || vm.parseJsonBool(json, ".targetExists") != plan.targetExists
                || vm.parseJsonBool(json, ".targetEnabled") != plan.targetEnabled
                || vm.parseJsonBytes32(json, ".configurationHash") != plan.configurationHash
                || vm.parseJsonBytes32(json, ".policyHash") != batch.policyHash
                || vm.parseJsonBytes32(json, ".predecessor") != bytes32(0)
                || vm.parseJsonBytes32(json, ".salt") != batch.salt
                || vm.parseJsonBytes32(json, ".operationId") != batch.operationId
                || keccak256(abi.encode(vm.parseJsonAddressArray(json, ".targets")))
                    != keccak256(abi.encode(batch.targets))
                || keccak256(abi.encode(vm.parseJsonUintArray(json, ".values"))) != keccak256(abi.encode(batch.values))
                || keccak256(abi.encode(vm.parseJsonBytesArray(json, ".calls"))) != keccak256(abi.encode(batch.calls))
                || keccak256(vm.parseJsonBytes(json, ".scheduleCalldata")) != keccak256(batch.scheduleCalldata)
                || keccak256(vm.parseJsonBytes(json, ".executeCalldata")) != keccak256(batch.executeCalldata)
        ) revert InvalidFeePlan("savedBatch");
    }

    function _policyState(AggregatorRouter router, bytes32 hash)
        internal
        view
        returns (bool exists, bool enabled, bytes32 state)
    {
        (bool success, bytes memory data) = address(router).staticcall(abi.encodeCall(RouterFees.getFeePolicy, (hash)));
        if (!success) {
            if (keccak256(data) != keccak256(abi.encodeWithSelector(RouterFees.FeePolicyUnavailable.selector, hash))) {
                revert InvalidFeePlan("policyRead");
            }
            return (false, false, bytes32(0));
        }
        FeePolicy memory terms;
        (terms, enabled) = abi.decode(data, (FeePolicy, bool));
        return (true, enabled, keccak256(abi.encode(terms, enabled)));
    }

    function _existingPolicyState(AggregatorRouter router, bytes32 hash) internal view returns (bytes32 state) {
        bool exists;
        (exists,, state) = _policyState(router, hash);
        if (!exists) revert InvalidFeePlan("previousPolicy");
    }

    function _configuration(AggregatorRouter router) internal view returns (bytes32) {
        RouterEngine engine = RouterEngine(router.engine());
        if (!EngineChecks.matchesRuntime(vm, address(engine))) revert InvalidFeePlan("engineIdentity");
        if (
            address(engine).code.length == 0 || router.executionVersion() == bytes32(0)
                || engine.ROUTER() != address(router) || address(engine.REGISTRY()) != router.registry()
                || router.isFeeRecipient(address(engine))
        ) revert InvalidFeePlan("bindings");
        return keccak256(
            abi.encode(
                _proxyIdentity(address(router)),
                address(engine),
                address(engine).codehash,
                router.executionVersion(),
                router.governance(),
                router.operator(),
                router.guardian(),
                router.paused(),
                router.registry(),
                router.wrappedNative(),
                engine.MAX_INSTRUCTIONS(),
                engine.MAX_JIT_CANDIDATES(),
                engine.MAX_MERGE_INPUTS(),
                engine.MAX_ROUTE_BYTES(),
                engine.MAX_QUOTE_GAS(),
                engine.QUOTE_GAS_RESERVE()
            )
        );
    }

    function _proxyIdentity(address proxy) private view returns (bytes32) {
        address implementation = address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT))));
        if (proxy.codehash != keccak256(type(ERC1967Proxy).runtimeCode) || implementation.code.length == 0) {
            revert InvalidFeePlan("proxyIdentity");
        }
        return keccak256(abi.encode(proxy, proxy.codehash, implementation, implementation.codehash));
    }
}
