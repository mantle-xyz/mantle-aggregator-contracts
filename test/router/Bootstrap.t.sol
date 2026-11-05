// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {BootstrapPlanScript} from "../../script/libraries/BootstrapPlanScript.sol";
import {EngineChecks} from "../../script/libraries/EngineChecks.sol";
import {PrepareBootstrapBatch} from "../../script/router/PrepareBootstrapBatch.s.sol";
import {DeployRouter} from "../../script/router/DeployRouter.s.sol";
import {DeployAdapterRegistry} from "../../script/adapter/DeployAdapterRegistry.s.sol";
import {DeployAdapters} from "../../script/adapter/DeployAdapters.s.sol";
import {AdapterRegistry} from "../../src/adapter/AdapterRegistry.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";
import {FeePolicy, FeeProduct} from "../../src/interfaces/RouterTypes.sol";
import {RoleMock, Wrapped} from "../helpers/Mocks.sol";

/// @dev Environment variables are process-wide; run with --threads 1.
contract BootstrapTest is Test {
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    address private constant DEPLOYER = address(0xD3);
    address private constant TREASURY = address(0xFEE);
    address private multisig;
    address private operator;
    TimelockController private timelock;
    AdapterRegistry private registry;
    AggregatorRouter private router;
    RouterEngine private engine;
    PrepareBootstrapBatch private script;
    DeployAdapters.DeployedPair[] private pairs;
    string private routerPath;
    string private registryPath;
    string private adaptersPath;
    string private routerJson;
    string private registryJson;
    string private adaptersJson;

    function setUp() public {
        _setupWithDelay(172800);
    }

    function _setupWithDelay(uint256 delay) private {
        vm.setEnv("GOVERNANCE_DELAY_SECONDS", vm.toString(delay));
        multisig = address(new RoleMock());
        operator = address(new RoleMock());
        address[] memory roles = new address[](1);
        roles[0] = multisig;
        timelock = new TimelockController(delay, roles, roles, address(0));
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.setEnv("BROADCAST_SENDER", vm.toString(DEPLOYER));
        vm.setEnv("TIMELOCK", vm.toString(address(timelock)));
        vm.setEnv("GOVERNANCE_MULTISIG", vm.toString(multisig));
        vm.setEnv("OPERATOR_MULTISIG", vm.toString(operator));
        vm.setEnv("GUARDIAN", vm.toString(address(0x1001)));
        vm.setEnv("ADAPTER_REGISTRY_GUARDIAN", vm.toString(address(0x1002)));
        (registry,) = (DeployAdapterRegistry(deployCode("DeployAdapterRegistry.s.sol:DeployAdapterRegistry"))).run();
        vm.setEnv("ADAPTER_REGISTRY", vm.toString(address(registry)));
        vm.setEnv("WRAPPED_NATIVE", vm.toString(address(new Wrapped())));
        vm.setEnv("ROUTER_MAX_INSTRUCTIONS", "32");
        vm.setEnv("ROUTER_MAX_JIT_CANDIDATES", "8");
        vm.setEnv("ROUTER_MAX_MERGE_INPUTS", "4");
        vm.setEnv("ROUTER_MAX_ROUTE_BYTES", "65536");
        vm.setEnv("ROUTER_MAX_QUOTE_GAS", "2000000");
        vm.setEnv("ROUTER_QUOTE_GAS_RESERVE", "50000");
        (router, engine,) = (DeployRouter(deployCode("DeployRouter.s.sol:DeployRouter"))).run();
        for (uint256 i; i < 6; ++i) {
            vm.setEnv(string.concat(_prefix(i), "_FACTORY"), vm.toString(address(new RoleMock())));
            vm.setEnv(string.concat(_prefix(i), "_QUOTE_GAS"), "200000");
            vm.setEnv(string.concat(_prefix(i), "_REVISION"), vm.toString(bytes32(i + 1)));
        }
        DeployAdapters.DeployedPair[] memory deployed =
            (DeployAdapters(deployCode("DeployAdapters.s.sol:DeployAdapters"))).run();
        for (uint256 i; i < deployed.length; ++i) {
            pairs.push(deployed[i]);
        }
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", vm.toString(address(0)));
        vm.setEnv("BOOTSTRAP_CHECK_FILE", "");
        routerPath = _deploymentPath("router", address(router));
        registryPath = _deploymentPath("adapter-registry", address(registry));
        adaptersPath = _deploymentPath("adapters", pairs[0].executor);
        vm.setEnv("ROUTER_MANIFEST", routerPath);
        vm.setEnv("REGISTRY_MANIFEST", registryPath);
        vm.setEnv("ADAPTERS_MANIFEST", adaptersPath);
        vm.setEnv("FEE_RECIPIENT", vm.toString(TREASURY));
        routerJson = vm.readFile(routerPath);
        registryJson = vm.readFile(registryPath);
        adaptersJson = vm.readFile(adaptersPath);
        // Load script artifacts rather than embedding every deployment script into this test bytecode.
        script = PrepareBootstrapBatch(deployCode("PrepareBootstrapBatch.s.sol:PrepareBootstrapBatch"));
    }

    function testConfiguredSixtySecondDeploymentAndAtomicBootstrap() public {
        _cleanupInputs();
        delete pairs;
        _setupWithDelay(60);
        assertEq(router.MIN_GOVERNANCE_DELAY(), 60);
        assertEq(registry.MIN_GOVERNANCE_DELAY(), 60);
        assertEq(vm.parseJsonUint(routerJson, ".governanceDelaySeconds"), 60);
        assertEq(vm.parseJsonUint(registryJson, ".governanceDelaySeconds"), 60);
        PrepareBootstrapBatch.Batch memory batch = script.run();
        uint256 start = block.timestamp;
        _schedule(batch);
        vm.warp(start + 59);
        vm.expectRevert();
        vm.prank(multisig);
        timelock.executeBatch(batch.targets, batch.values, batch.calls, bytes32(0), batch.salt);
        assertEq(registry.adapterCount(), 0);
        vm.warp(start + 60);
        _execute(batch);
        assertEq(registry.adapterCount(), 6);
        assertEq(router.engine(), address(engine));
        assertTrue(router.paused());
        _cleanup(batch);
    }

    function testProfileDelayMismatchRejectsBootstrapBeforeScheduling() public freshInputs {
        vm.setEnv("GOVERNANCE_DELAY_SECONDS", "60");
        vm.expectRevert();
        script.run();
        assertEq(registry.adapterCount(), 0);
        assertEq(router.engine(), address(0));
        _cleanupInputs();
    }

    function testManifestDelayMismatchRejectsBootstrapBeforeScheduling() public freshInputs {
        vm.writeJson("60", routerPath, ".governanceDelaySeconds");
        _expectPlan("governanceDelay");
        vm.writeFile(routerPath, routerJson);
        vm.writeJson("60", registryPath, ".governanceDelaySeconds");
        _expectPlan("governanceDelay");
        assertEq(registry.adapterCount(), 0);
        _cleanupInputs();
    }

    function testNineCallBatchExecutesAtomicallyAfterDelayAndStaysPaused() public freshInputs {
        uint64 nonce = vm.getNonce(DEPLOYER);
        PrepareBootstrapBatch.Batch memory batch = script.run();
        assertEq(vm.getNonce(DEPLOYER), nonce);
        assertEq(batch.targets.length, 9);
        assertEq(batch.values.length, 9);
        assertEq(batch.calls.length, 9);
        assertEq(registry.adapterCount(), 0);
        assertEq(router.engine(), address(0));
        for (uint256 i; i < 9; ++i) {
            assertEq(batch.values[i], 0);
            assertEq(batch.targets[i], i < 6 ? address(registry) : address(router));
        }
        _schedule(batch);
        vm.expectRevert();
        vm.prank(multisig);
        timelock.executeBatch(batch.targets, batch.values, batch.calls, bytes32(0), batch.salt);
        assertEq(registry.adapterCount(), 0);
        vm.warp(block.timestamp + 48 hours);
        _execute(batch);
        assertTrue(timelock.isOperationDone(batch.operationId));
        assertEq(registry.adapterCount(), 6);
        assertEq(router.engine(), address(engine));
        assertTrue(router.paused());
        for (uint16 i = 1; i <= 6; ++i) {
            IAdapterRegistry.AdapterEntry memory entry = registry.getAdapter(i);
            assertEq(entry.executor, pairs[i - 1].executor);
            assertEq(entry.quoter, pairs[i - 1].quoter);
            assertEq(uint256(entry.quoteMode), i <= 2 ? 1 : 2);
            assertEq(entry.quoteGasLimit, 200_000);
            assertEq(entry.revision, bytes32(uint256(i)));
            assertTrue(entry.enabled);
        }
        bytes32 hash = router.currentFeePolicy(FeeProduct.SPOT);
        (FeePolicy memory terms, bool enabled) = router.getFeePolicy(hash);
        assertEq(uint256(terms.product), uint256(FeeProduct.SPOT));
        assertEq(terms.feeBps, 0);
        assertEq(terms.feeRecipient, TREASURY);
        assertTrue(enabled);
        _cleanup(batch);
    }

    function testLaterRouterFailureRollsBackAllSixRegistrations() public freshInputs {
        PrepareBootstrapBatch.Batch memory batch = script.run();
        _schedule(batch);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(operator);
        router.setPaused(false);
        vm.expectRevert();
        vm.prank(multisig);
        timelock.executeBatch(batch.targets, batch.values, batch.calls, bytes32(0), batch.salt);
        assertEq(registry.adapterCount(), 0);
        assertEq(router.engine(), address(0));
        assertEq(router.currentFeePolicy(FeeProduct.SPOT), bytes32(0));
        assertTrue(timelock.isOperationReady(batch.operationId));
        vm.prank(address(0x1001));
        router.setPaused(true);
        _execute(batch);
        assertEq(registry.adapterCount(), 6);
        _cleanup(batch);
    }

    function testCheckUsesSavedPlanWithoutNewInputsOrWrites() public freshInputs {
        PrepareBootstrapBatch.Batch memory batch = script.run();
        _schedule(batch);
        vm.warp(block.timestamp + 48 hours);
        string memory path = _batchPath(batch);
        string memory beforeJson = vm.readFile(path);
        vm.setEnv("BOOTSTRAP_CHECK_FILE", path);
        vm.setEnv("FEE_RECIPIENT", vm.toString(address(0xBAD)));
        vm.setEnv("ADAPTER_AGNI_QUOTE_GAS", "0");
        vm.setEnv("ADAPTER_AGNI_REVISION", vm.toString(bytes32(0)));
        vm.removeFile(routerPath);
        vm.removeFile(registryPath);
        vm.removeFile(adaptersPath);
        uint64 nonce = vm.getNonce(DEPLOYER);
        PrepareBootstrapBatch.Batch memory checked = script.run();
        assertEq(checked.operationId, batch.operationId);
        assertEq(checked.executeCalldata, batch.executeCalldata);
        assertEq(vm.readFile(path), beforeJson);
        assertEq(vm.getNonce(DEPLOYER), nonce);
        assertEq(registry.adapterCount(), 0);
        assertEq(router.engine(), address(0));
        vm.removeFile(path);
        vm.setEnv("BOOTSTRAP_CHECK_FILE", "");
    }

    function testCheckRejectsUnscheduledPendingAndCancelledOperations() public freshInputs {
        PrepareBootstrapBatch.Batch memory batch = script.run();
        vm.setEnv("BOOTSTRAP_CHECK_FILE", _batchPath(batch));
        _expectCheckNotReady(batch);
        _schedule(batch);
        _expectCheckNotReady(batch);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(multisig);
        timelock.cancel(batch.operationId);
        _expectCheckNotReady(batch);
        _cleanup(batch);
    }

    function testCheckRejectsChangedCalldataAndTarget() public freshInputs {
        PrepareBootstrapBatch.Batch memory batch = script.run();
        _schedule(batch);
        vm.warp(block.timestamp + 48 hours);
        string memory path = _batchPath(batch);
        string memory original = vm.readFile(path);
        vm.setEnv("BOOTSTRAP_CHECK_FILE", path);
        vm.writeJson("\"0x00\"", path, ".executeCalldata");
        _expectPlan("savedBatch");
        vm.writeFile(path, original);
        vm.writeJson(string.concat("\"", vm.toString(address(0xBAD)), "\""), path, ".timelock");
        _expectPlan("savedBatch");
        _cleanup(batch);
    }

    function testCheckRejectsModifiedHumanReadableRegistration() public freshInputs {
        PrepareBootstrapBatch.Batch memory batch = script.run();
        _schedule(batch);
        vm.warp(block.timestamp + 48 hours);
        string memory path = _batchPath(batch);
        string memory original = vm.readFile(path);
        vm.setEnv("BOOTSTRAP_CHECK_FILE", path);
        vm.writeJson("200001", path, ".agni.quoteGasLimit");
        _expectPlan("savedRegistration");
        vm.writeFile(path, original);
        vm.writeJson(string.concat("\"", vm.toString(bytes32(uint256(123))), "\""), path, ".agni.revision");
        _expectPlan("savedRegistration");
        vm.writeFile(path, original);
        vm.writeJson(string.concat("\"", vm.toString(operator), "\""), path, ".agni.executor");
        _expectPlan("savedRegistration");
        _cleanup(batch);
    }

    function testGenerationRejectsSameScheduledOperationWithoutReplacingFile() public freshInputs {
        PrepareBootstrapBatch.Batch memory batch = script.run();
        string memory beforeJson = vm.readFile(_batchPath(batch));
        _schedule(batch);
        _expectPlan("operationAlreadyScheduled");
        assertEq(vm.readFile(_batchPath(batch)), beforeJson);
        _cleanup(batch);
    }

    function testCheckRejectsChangedEngineLimitsOrRuntime() public freshInputs {
        PrepareBootstrapBatch.Batch memory batch = script.run();
        _schedule(batch);
        vm.warp(block.timestamp + 48 hours);
        vm.setEnv("BOOTSTRAP_CHECK_FILE", _batchPath(batch));
        vm.mockCall(address(engine), abi.encodeWithSignature("MAX_QUOTE_GAS()"), abi.encode(uint32(300_000)));
        _expectPlan("engineIdentity");
        vm.clearMockedCalls();
        vm.etch(address(engine), bytes.concat(address(engine).code, hex"00"));
        _expectPlan("engineIdentity");
        _cleanup(batch);
    }

    function testRejectsWrongChainProvisionalCodeAndModifiedManifestHash() public freshInputs {
        string memory original = vm.readFile(routerPath);
        vm.writeJson(vm.toString(block.chainid + 1), routerPath, ".chainId");
        _expectPlan("chainId");
        vm.writeFile(routerPath, original);
        vm.writeJson(string.concat("\"", vm.toString(bytes32(uint256(1))), "\""), routerPath, ".engineCodehash");
        _expectPlan("engineIdentity");
        vm.writeFile(routerPath, original);
        vm.etch(pairs[0].executor, hex"");
        vm.expectRevert(
            abi.encodeWithSelector(BootstrapPlanScript.InvalidAdapter.selector, uint256(0), bytes32("code"))
        );
        script.run();
        _cleanupInputs();
    }

    function testRejectsChangedEngineCodeEvenWithMatchingManifestHash() public freshInputs {
        vm.etch(address(engine), bytes.concat(address(engine).code, hex"00"));
        vm.writeJson(string.concat('"', vm.toString(address(engine).codehash), '"'), routerPath, ".engineCodehash");
        _expectPlan("engineIdentity");
        _cleanupInputs();
    }

    function testRejectsSameLengthEngineCodeEvenWithMatchingManifestHash() public freshInputs {
        bytes memory code = address(engine).code;
        uint256 offset = code.length - 1;
        string memory artifact = vm.readFile(vm.getArtifactPathByCode(vm.getCode("RouterEngine.sol:RouterEngine")));
        string memory prefix = ".deployedBytecode.immutableReferences";
        string[] memory keys = vm.parseJsonKeys(artifact, prefix);
        for (uint256 i; i < keys.length; ++i) {
            EngineChecks.ImmutableReference[] memory references = abi.decode(
                vm.parseJson(artifact, string.concat(prefix, ".", keys[i])), (EngineChecks.ImmutableReference[])
            );
            for (uint256 j; j < references.length; ++j) {
                assertTrue(offset < references[j].start || offset >= references[j].start + references[j].length);
            }
        }
        code[offset] ^= bytes1(uint8(1));
        vm.etch(address(engine), code);
        assertEq(address(engine).code.length, code.length);
        vm.writeJson(string.concat('"', vm.toString(address(engine).codehash), '"'), routerPath, ".engineCodehash");
        _expectPlan("engineIdentity");
        _cleanupInputs();
    }

    function testRuntimeIdentityRejectsInconsistentImmutableReferences() public freshInputs {
        assertTrue(EngineChecks.matchesRuntime(vm, address(engine)));
        string memory artifact = vm.readFile(vm.getArtifactPathByCode(vm.getCode("RouterEngine.sol:RouterEngine")));
        string memory prefix = ".deployedBytecode.immutableReferences";
        string[] memory keys = vm.parseJsonKeys(artifact, prefix);
        bool changed;
        for (uint256 i; i < keys.length; ++i) {
            EngineChecks.ImmutableReference[] memory references = abi.decode(
                vm.parseJson(artifact, string.concat(prefix, ".", keys[i])), (EngineChecks.ImmutableReference[])
            );
            if (references.length < 2) continue;
            bytes memory code = address(engine).code;
            code[references[0].start + 31] ^= bytes1(uint8(1));
            vm.etch(address(engine), code);
            changed = true;
            break;
        }
        assertTrue(changed, "Engine must have a repeated immutable reference for this regression");
        assertFalse(EngineChecks.matchesRuntime(vm, address(engine)));
        _cleanupInputs();
    }

    function testRuntimeIdentityRejectsMaskedUpperBitsInImmutableWords() public freshInputs {
        string memory artifact = vm.readFile(vm.getArtifactPathByCode(vm.getCode("RouterEngine.sol:RouterEngine")));
        string memory prefix = ".deployedBytecode.immutableReferences";
        string[] memory keys = vm.parseJsonKeys(artifact, prefix);
        bytes memory code = address(engine).code;
        bool changed;
        for (uint256 i; i < keys.length; ++i) {
            EngineChecks.ImmutableReference[] memory references = abi.decode(
                vm.parseJson(artifact, string.concat(prefix, ".", keys[i])), (EngineChecks.ImmutableReference[])
            );
            uint256 offset = references[0].start;
            bytes32 value;
            assembly ("memory-safe") { value := mload(add(add(code, 32), offset)) }
            if (value != bytes32(uint256(32))) continue;
            for (uint256 j; j < references.length; ++j) {
                code[references[j].start] = bytes1(uint8(1));
            }
            changed = true;
            break;
        }
        assertTrue(changed, "Engine must expose the max-instructions immutable");
        vm.etch(address(engine), code);
        assertEq(engine.MAX_INSTRUCTIONS(), 32, "Getter masks the forged upper bits");
        assertFalse(EngineChecks.matchesRuntime(vm, address(engine)));
        vm.writeJson(string.concat('"', vm.toString(address(engine).codehash), '"'), routerPath, ".engineCodehash");
        _expectPlan("engineIdentity");
        _cleanupInputs();
    }

    function testRejectsChangedEngineConstructorArguments() public freshInputs {
        bytes memory changed = abi.encode(
            address(router), IAdapterRegistry(address(registry)), RouterEngine.Limits(32, 8, 4, 65_536, 300_000, 50_000)
        );
        vm.writeJson(string.concat('"', vm.toString(changed), '"'), routerPath, ".engineConstructorArguments");
        _expectPlan("engineState");
        _cleanupInputs();
    }

    function testRejectsRouterAndRegistryImplementationSlotChanges() public freshInputs {
        address[2] memory proxies = [address(router), address(registry)];
        for (uint256 i; i < proxies.length; ++i) {
            bytes32 original = vm.load(proxies[i], IMPLEMENTATION_SLOT);
            vm.store(proxies[i], IMPLEMENTATION_SLOT, bytes32(uint256(uint160(operator))));
            _expectPlan("proxyIdentity");
            vm.store(proxies[i], IMPLEMENTATION_SLOT, original);
        }
        _cleanupInputs();
    }

    function testRejectsGasOverflowZeroExcessAndZeroRevision() public freshInputs {
        uint256[3] memory invalidGas = [uint256(0), uint256(type(uint32).max) + 1, uint256(2_000_001)];
        for (uint256 i; i < invalidGas.length; ++i) {
            vm.setEnv("ADAPTER_AGNI_QUOTE_GAS", vm.toString(invalidGas[i]));
            vm.expectRevert(
                abi.encodeWithSelector(BootstrapPlanScript.InvalidAdapter.selector, uint256(2), bytes32("quoteGas"))
            );
            script.run();
        }
        vm.setEnv("ADAPTER_AGNI_QUOTE_GAS", "200000");
        vm.setEnv("ADAPTER_AGNI_REVISION", vm.toString(bytes32(0)));
        vm.expectRevert(
            abi.encodeWithSelector(BootstrapPlanScript.InvalidAdapter.selector, uint256(2), bytes32("revision"))
        );
        script.run();
        _cleanupInputs();
    }

    function testRejectsAdapterModeFactoryCallbackAndDuplicateBindings() public freshInputs {
        string memory original = vm.readFile(adaptersPath);
        vm.writeJson("1", adaptersPath, ".agni.quoteMode");
        _expectAdapter(2, "quoteMode");
        vm.writeFile(adaptersPath, original);
        vm.writeJson("\"0x00000000\"", adaptersPath, ".agni.callbackSelector");
        _expectAdapter(2, "callback");
        vm.writeFile(adaptersPath, original);
        vm.writeJson(string.concat("\"", vm.toString(operator), "\""), adaptersPath, ".agni.factory");
        _expectAdapter(2, "factory");
        vm.writeFile(adaptersPath, original);
        vm.mockCall(pairs[4].executor, abi.encodeWithSignature("FACTORY()"), abi.encode(pairs[3].factory));
        vm.mockCall(pairs[4].quoter, abi.encodeWithSignature("FACTORY()"), abi.encode(pairs[3].factory));
        vm.writeJson(string.concat("\"", vm.toString(pairs[3].factory), "\""), adaptersPath, ".oku.factory");
        _expectAdapter(4, "duplicateBinding");
        _cleanupInputs();
    }

    function testRejectsUnsafeTreasuryAndPreexistingFeePolicy() public freshInputs {
        address[5] memory invalid = [address(0), address(router), address(engine), multisig, operator];
        for (uint256 i; i < invalid.length; ++i) {
            vm.setEnv("FEE_RECIPIENT", vm.toString(invalid[i]));
            _expectPlan("feeRecipient");
        }
        vm.setEnv("FEE_RECIPIENT", vm.toString(TREASURY));
        vm.prank(address(timelock));
        router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, 0, TREASURY));
        _expectPlan("feePolicyExists");
        _cleanupInputs();
    }

    function testGenerationAndCheckRejectEngineAlreadyMarkedAsFeeRecipient() public freshInputs {
        _rejectEngineFeeRecipient(0);
    }

    function testGenerationAndCheckRejectDisabledNonzeroEngineFeeRecipient() public freshInputs {
        _rejectEngineFeeRecipient(25);
    }

    function _rejectEngineFeeRecipient(uint16 rate) private {
        assertFalse(router.isFeeRecipient(address(engine)));
        PrepareBootstrapBatch.Batch memory batch = script.run();
        _schedule(batch);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(address(timelock));
        bytes32 policy = router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, rate, address(engine)));
        vm.prank(address(timelock));
        router.setFeePolicyEnabled(policy, false);
        assertTrue(router.isFeeRecipient(address(engine)));
        vm.expectRevert(AggregatorRouter.InvalidEngine.selector);
        vm.prank(address(timelock));
        router.setEngine(address(engine));
        _expectPlan("engineFeeRecipient");
        vm.setEnv("BOOTSTRAP_CHECK_FILE", _batchPath(batch));
        _expectPlan("engineFeeRecipient");
        _cleanup(batch);
    }

    function testRejectsEngineInterfaceUnsupportedByRouterEvenIfManifestMatches() public freshInputs {
        vm.mockCall(address(engine), abi.encodeCall(RouterEngine.INTERFACE_VERSION, ()), abi.encode(uint256(2)));
        vm.writeJson("2", routerPath, ".engineInterfaceVersion");
        _expectPlan("engineState");
        _cleanupInputs();
    }

    function testRejectsAlreadyInitializedRegistryAndChangedGovernance() public freshInputs {
        vm.prank(address(timelock));
        registry.registerAdapter(
            pairs[0].executor, pairs[0].quoter, IAdapterRegistry.QuoteMode.STATIC, 200_000, bytes32(uint256(1))
        );
        _expectPlan("bootstrapState");
        vm.mockCall(address(registry), abi.encodeCall(AdapterRegistry.governance, ()), abi.encode(address(0xBAD)));
        _expectPlan("governance");
        _cleanupInputs();
    }

    function testRejectsBroadcastConfiguration() public freshInputs {
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.expectRevert();
        script.run();
        vm.setEnv("BROADCAST_MODE", "");
        _cleanupInputs();
    }

    modifier freshInputs() {
        vm.setEnv("GOVERNANCE_DELAY_SECONDS", "172800");
        vm.writeFile(routerPath, routerJson);
        vm.writeFile(registryPath, registryJson);
        vm.writeFile(adaptersPath, adaptersJson);
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", vm.toString(address(0)));
        vm.setEnv("BOOTSTRAP_CHECK_FILE", "");
        vm.setEnv("ROUTER_MANIFEST", routerPath);
        vm.setEnv("REGISTRY_MANIFEST", registryPath);
        vm.setEnv("ADAPTERS_MANIFEST", adaptersPath);
        vm.setEnv("FEE_RECIPIENT", vm.toString(TREASURY));
        for (uint256 i; i < 6; ++i) {
            vm.setEnv(string.concat(_prefix(i), "_QUOTE_GAS"), "200000");
            vm.setEnv(string.concat(_prefix(i), "_REVISION"), vm.toString(bytes32(i + 1)));
        }
        _;
    }

    function _schedule(PrepareBootstrapBatch.Batch memory batch) private {
        vm.prank(multisig);
        (bool ok, bytes memory reason) = address(timelock).call(batch.scheduleCalldata);
        if (!ok) {
            assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
        }
    }

    function _execute(PrepareBootstrapBatch.Batch memory batch) private {
        vm.prank(multisig);
        (bool ok, bytes memory reason) = address(timelock).call(batch.executeCalldata);
        if (!ok) {
            assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
        }
    }

    function _expectPlan(bytes32 field) private {
        vm.expectRevert(abi.encodeWithSelector(BootstrapPlanScript.InvalidPlan.selector, field));
        script.run();
    }

    function _expectAdapter(uint256 index, bytes32 field) private {
        vm.expectRevert(abi.encodeWithSelector(BootstrapPlanScript.InvalidAdapter.selector, index, field));
        script.run();
    }

    function _expectCheckNotReady(PrepareBootstrapBatch.Batch memory batch) private {
        vm.expectRevert(abi.encodeWithSelector(PrepareBootstrapBatch.OperationNotReady.selector, batch.operationId));
        script.run();
    }

    function _cleanup(PrepareBootstrapBatch.Batch memory batch) private {
        vm.removeFile(_batchPath(batch));
        vm.setEnv("BOOTSTRAP_CHECK_FILE", "");
        _cleanupInputs();
    }

    function _cleanupInputs() private {
        vm.removeFile(routerPath);
        vm.removeFile(registryPath);
        vm.removeFile(adaptersPath);
    }

    function _deploymentPath(string memory kind, address deployed) private view returns (string memory) {
        return string.concat("deployments/", kind, "-", vm.toString(block.chainid), "-", vm.toString(deployed), ".json");
    }

    function _batchPath(PrepareBootstrapBatch.Batch memory batch) private view returns (string memory) {
        return string.concat(
            "deployments/bootstrap-", vm.toString(block.chainid), "-", vm.toString(batch.operationId), ".json"
        );
    }

    function _prefix(uint256 i) private pure returns (string memory) {
        string[6] memory names = [
            "ADAPTER_MOE_CLASSIC", "ADAPTER_MOE_LB", "ADAPTER_AGNI", "ADAPTER_FLUXION", "ADAPTER_OKU", "ADAPTER_FUSIONX"
        ];
        return names[i];
    }
}
