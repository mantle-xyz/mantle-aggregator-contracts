// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {VerifyRouterDeployment} from "../../script/router/VerifyRouterDeployment.s.sol";
import {BootstrapPlanScript} from "../../script/libraries/BootstrapPlanScript.sol";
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

contract VerifyRouterDeploymentHarness is VerifyRouterDeployment {
    string private receipt;
    string private canonicalBlock;

    function setResponses(string memory receipt_, string memory canonicalBlock_) external {
        receipt = receipt_;
        canonicalBlock = canonicalBlock_;
    }

    function _evidence() internal view override returns (string memory, string memory) {
        return (receipt, canonicalBlock);
    }
}

/// @dev Environment variables and artifact files are process-wide; run with --threads 1.
contract VerifyDeploymentTest is Test {
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 private constant TRANSACTION = keccak256("bootstrap transaction");
    bytes32 private constant BLOCK_HASH = keccak256("bootstrap block");
    bytes32 private constant REGISTERED =
        keccak256("AdapterRegistered(uint16,address,address,uint8,uint32,bytes32,bytes32,bytes32)");
    bytes32 private constant EXECUTED = keccak256("CallExecuted(bytes32,uint256,address,uint256,bytes)");
    address private constant DEPLOYER = address(0xD3);
    address private constant TREASURY = address(0xFEE);
    address private multisig;
    address private operator;
    TimelockController private timelock;
    AdapterRegistry private registry;
    AggregatorRouter private router;
    RouterEngine private engine;
    VerifyRouterDeploymentHarness private verifier;
    DeployAdapters.DeployedPair[] private pairs;
    BootstrapPlanScript.Batch private batch;
    Vm.Log[] private eventLogs;
    string private routerPath;
    string private registryPath;
    string private adaptersPath;
    string private batchPath;
    string private frozenJson;

    function setUp() public {
        vm.setEnv("GOVERNANCE_DELAY_SECONDS", "172800");
        multisig = address(new RoleMock());
        operator = address(new RoleMock());
        address[] memory roles = new address[](1);
        roles[0] = multisig;
        timelock = new TimelockController(48 hours, roles, roles, address(0));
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
        // Load script artifacts rather than embedding every deployment script into this test bytecode.
        PrepareBootstrapBatch preparer =
            PrepareBootstrapBatch(deployCode("PrepareBootstrapBatch.s.sol:PrepareBootstrapBatch"));
        batch = preparer.run();
        batchPath = string.concat(
            "deployments/bootstrap-", vm.toString(block.chainid), "-", vm.toString(batch.operationId), ".json"
        );
        frozenJson = vm.readFile(batchPath);
        vm.prank(multisig);
        timelock.scheduleBatch(batch.targets, batch.values, batch.calls, bytes32(0), batch.salt, 48 hours);
        vm.warp(block.timestamp + 48 hours);
        vm.roll(100);
        vm.recordLogs();
        vm.prank(multisig);
        timelock.executeBatch(batch.targets, batch.values, batch.calls, bytes32(0), batch.salt);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            eventLogs.push();
            eventLogs[i].emitter = logs[i].emitter;
            eventLogs[i].data = logs[i].data;
            for (uint256 j; j < logs[i].topics.length; ++j) {
                eventLogs[i].topics.push(logs[i].topics[j]);
            }
        }
        verifier = VerifyRouterDeploymentHarness(deployCode("VerifyDeployment.t.sol:VerifyRouterDeploymentHarness"));
        vm.removeFile(routerPath);
        vm.removeFile(registryPath);
        vm.removeFile(adaptersPath);
    }

    function testAcceptsCompletedBootstrapThroughSafeAndDoesNotMutateDeployment() public freshInputs {
        uint64 deployerNonce = vm.getNonce(DEPLOYER);
        uint64 operatorNonce = vm.getNonce(operator);
        uint64 verifierNonce = vm.getNonce(address(verifier));
        bytes32 version = router.executionVersion();
        bytes32 policy = router.currentFeePolicy(FeeProduct.SPOT);
        string memory beforeJson = vm.readFile(batchPath);
        VerifyRouterDeployment.Report memory report = verifier.run();
        assertEq(report.chainId, block.chainid);
        assertEq(report.verificationBlock, 100);
        assertEq(report.executionBlock, 100);
        assertEq(report.transactionHash, TRANSACTION);
        assertEq(report.operationId, batch.operationId);
        for (uint256 i; i < 6; ++i) {
            assertEq(report.adapterIds[i], i + 1);
        }
        assertEq(vm.readFile(batchPath), beforeJson);
        assertEq(vm.getNonce(DEPLOYER), deployerNonce);
        assertEq(vm.getNonce(operator), operatorNonce);
        assertEq(vm.getNonce(address(verifier)), verifierNonce);
        assertEq(router.executionVersion(), version);
        assertEq(router.currentFeePolicy(FeeProduct.SPOT), policy);
        assertEq(router.engine(), address(engine));
        assertEq(registry.adapterCount(), 6);
        assertTrue(router.paused());
        assertTrue(timelock.isOperationDone(batch.operationId));
        // The embedded manifests suffice; the original mutable input files were removed in setUp.
        assertFalse(vm.exists(routerPath));
        assertFalse(vm.exists(registryPath));
        assertFalse(vm.exists(adaptersPath));
    }

    function testProductionEvidenceFileAcceptsMatchingBlockAndRejectsStaleCapture() public freshInputs {
        string memory path = string.concat(batchPath, ".rpc-test.json");
        // serializeString treats a JSON-looking value as an embedded object; evidence stores raw strings.
        string memory json = string.concat(
            '{"receipt":',
            _quotedJson(_receipt(eventLogs)),
            ',"canonical":',
            _quotedJson(_block()),
            ',"verificationBlock":',
            vm.toString(block.number),
            "}"
        );
        vm.writeFile(path, json);
        vm.setEnv("BOOTSTRAP_RPC_EVIDENCE_FILE", path);
        VerifyRouterDeployment production =
            VerifyRouterDeployment(deployCode("VerifyRouterDeployment.s.sol:VerifyRouterDeployment"));
        uint64 nonce = vm.getNonce(address(production));
        VerifyRouterDeployment.Report memory report = production.run();
        assertEq(report.operationId, batch.operationId);
        assertEq(report.transactionHash, TRANSACTION);
        assertEq(report.verificationBlock, block.number);
        assertEq(vm.readFile(path), json);
        assertEq(vm.getNonce(address(production)), nonce);
        vm.writeJson("99", path, ".verificationBlock");
        vm.expectRevert(
            abi.encodeWithSelector(VerifyRouterDeployment.InvalidReceipt.selector, bytes32("verificationBlock"))
        );
        production.run();
        vm.writeJson("101", path, ".verificationBlock");
        vm.expectRevert(
            abi.encodeWithSelector(VerifyRouterDeployment.InvalidReceipt.selector, bytes32("verificationBlock"))
        );
        production.run();
        vm.removeFile(path);
        vm.setEnv("BOOTSTRAP_RPC_EVIDENCE_FILE", "");
    }

    function testRejectsOperationNotMarkedDone() public freshInputs {
        vm.mockCall(
            address(timelock),
            abi.encodeCall(TimelockController.isOperationDone, (batch.operationId)),
            abi.encode(false)
        );
        _expectPlan("operationNotDone");
    }

    function testRejectsFailedMissingPendingOrUnrelatedReceipt() public freshInputs {
        string memory original = _receipt(eventLogs);
        _expectReceiptJson(_patch(original, ".status", '"0x0"'), "status");
        _expectReceiptJson(_patch(original, ".transactionHash", _quoted(bytes32(uint256(1)))), "transactionHash");
        _responses("null");
        vm.expectRevert();
        verifier.run();
        _responses(_patch(original, ".blockNumber", "null"));
        vm.expectRevert();
        verifier.run();
    }

    function testRejectsFutureZeroHashAndOrphanedExecutionBlock() public freshInputs {
        string memory original = _receipt(eventLogs);
        _expectReceiptJson(_patch(original, ".blockNumber", '"0x65"'), "executionBlock");
        _expectReceiptJson(_patch(original, ".blockHash", _quoted(bytes32(0))), "blockHash");
        verifier.setResponses(original, _patch(_block(), ".hash", _quoted(bytes32(uint256(1)))));
        _expectReceipt("canonicalBlock");
        verifier.setResponses(original, _patch(_block(), ".number", '"0x63"'));
        _expectReceipt("canonicalBlock");
    }

    function testRejectsTransactionNotAtCanonicalBlockPosition() public freshInputs {
        string memory original = _receipt(eventLogs);
        _expectReceiptJson(_patch(original, ".transactionIndex", '"0x1"'), "transactionIndex");
        verifier.setResponses(
            original, _patch(_block(), ".transactions", string.concat("[", _quoted(bytes32(uint256(1))), "]"))
        );
        _expectReceipt("transactionIndex");
    }

    function testRejectsZeroExecutionHashAndBroadcastConfiguration() public freshInputs {
        vm.setEnv("BOOTSTRAP_EXECUTION_TX", vm.toString(bytes32(0)));
        _expectReceipt("transactionHash");
        vm.setEnv("BOOTSTRAP_EXECUTION_TX", vm.toString(TRANSACTION));
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.expectRevert();
        verifier.run();
        vm.setEnv("BROADCAST_MODE", "");
    }

    function testRejectsRemovedOrInconsistentLogMetadata() public freshInputs {
        string memory original = _receipt(eventLogs);
        _expectReceiptJson(_patchLogMetadata(original, "removed", "false", "true"), "logMetadata");
        _expectReceiptJson(
            _patchLogMetadata(original, "transactionHash", _quoted(TRANSACTION), _quoted(bytes32(uint256(1)))),
            "logMetadata"
        );
        _expectReceiptJson(
            _patchLogMetadata(original, "blockHash", _quoted(BLOCK_HASH), _quoted(bytes32(uint256(1)))), "logMetadata"
        );
        _expectReceiptJson(_patchLogMetadata(original, "blockNumber", '"0x64"', '"0x63"'), "logMetadata");
        _expectReceiptJson(_patchLogMetadata(original, "transactionIndex", '"0x0"', '"0x1"'), "logMetadata");
    }

    function testRejectsMissingDuplicatedOrReorderedBatchCalls() public freshInputs {
        uint256 first = _eventIndex(EXECUTED, 0);
        uint256 last = _eventIndex(EXECUTED, 8);
        _responses(_receipt(_without(last)));
        _expectReceipt("eventCount");
        Vm.Log[] memory logs = eventLogs;
        logs[last] = logs[first];
        _responses(_receipt(logs));
        _expectReceipt("callIndex");
        logs = eventLogs;
        Vm.Log memory temporary = logs[first];
        logs[first] = logs[last];
        logs[last] = temporary;
        _responses(_receipt(logs));
        _expectReceipt("callIndex");
    }

    function testRejectsModifiedCallTargetValuePayloadAndOperation() public freshInputs {
        uint256 index = _eventIndex(EXECUTED, 8);
        Vm.Log[] memory logs = eventLogs;
        logs[index].data = abi.encode(address(0xBAD), uint256(0), batch.calls[8]);
        _responses(_receipt(logs));
        _expectReceipt("callData");
        logs[index].data = abi.encode(batch.targets[8], uint256(1), batch.calls[8]);
        _responses(_receipt(logs));
        _expectReceipt("callData");
        logs[index].data = abi.encode(batch.targets[8], uint256(0), hex"00");
        _responses(_receipt(logs));
        _expectReceipt("callData");
        logs = eventLogs;
        logs[index].topics[1] = bytes32(uint256(1));
        _responses(_receipt(logs));
        _expectReceipt("eventCount");
        logs = eventLogs;
        logs[index].emitter = operator;
        _responses(_receipt(logs));
        _expectReceipt("eventCount");
    }

    function testRejectsMissingWrongEmitterAndMisplacedAdapterEvent() public freshInputs {
        uint256 index = _eventIndex(REGISTERED, 5);
        _responses(_receipt(_without(index)));
        _expectReceipt("eventCount");
        Vm.Log[] memory logs = eventLogs;
        logs[index].emitter = operator;
        _responses(_receipt(logs));
        _expectReceipt("eventCount");
        logs = eventLogs;
        uint256 callIndex = _eventIndex(EXECUTED, 5);
        Vm.Log memory temporary = logs[index];
        logs[index] = logs[callIndex];
        logs[callIndex] = temporary;
        _responses(_receipt(logs));
        _expectReceipt("registrationOrder");
    }

    function testRejectsWrongAdapterIdAddressesAndPayload() public freshInputs {
        uint256 index = _eventIndex(REGISTERED, 0);
        Vm.Log[] memory logs = eventLogs;
        uint256[3] memory invalid = [uint256(0), uint256(2), uint256(type(uint16).max) + 1];
        for (uint256 i; i < invalid.length; ++i) {
            logs[index].topics[1] = bytes32(invalid[i]);
            _responses(_receipt(logs));
            _expectReceipt("adapterId");
        }
        logs = eventLogs;
        logs[index].topics[2] = bytes32(uint256(uint160(operator)));
        _responses(_receipt(logs));
        _expectReceipt("adapterAddresses");
        logs = eventLogs;
        logs[index].data = hex"00";
        _responses(_receipt(logs));
        _expectReceipt("adapterData");
    }

    function testRejectsExtraAndMalformedRegistrationEvents() public freshInputs {
        Vm.Log[] memory logs = new Vm.Log[](eventLogs.length + 1);
        for (uint256 i; i < eventLogs.length; ++i) {
            logs[i] = eventLogs[i];
        }
        logs[eventLogs.length] = eventLogs[_eventIndex(REGISTERED, 0)];
        _responses(_receipt(logs));
        _expectReceipt("registrationTopics");
        logs = eventLogs;
        uint256 index = _eventIndex(REGISTERED, 0);
        logs[index].topics = new bytes32[](1);
        logs[index].topics[0] = REGISTERED;
        _responses(_receipt(logs));
        _expectReceipt("registrationTopics");
    }

    function testRejectsDisabledAndChangedRegistryEntries() public freshInputs {
        vm.prank(address(0x1002));
        registry.disableAdapter(1);
        _expectPlan("adapterEntry");
        vm.prank(address(timelock));
        registry.enableAdapter(1);
        IAdapterRegistry.AdapterEntry memory original = registry.getAdapter(1);
        for (uint256 i; i < 7; ++i) {
            IAdapterRegistry.AdapterEntry memory entry =
                abi.decode(abi.encode(original), (IAdapterRegistry.AdapterEntry));
            if (i == 0) entry.executor = operator;
            if (i == 1) entry.quoter = operator;
            if (i == 2) entry.quoteMode = IAdapterRegistry.QuoteMode.SANDBOX_CALL;
            if (i == 3) entry.quoteGasLimit++;
            if (i == 4) entry.executorCodehash = bytes32(uint256(1));
            if (i == 5) entry.quoterCodehash = bytes32(uint256(1));
            if (i == 6) entry.revision = bytes32(uint256(999));
            vm.mockCall(address(registry), abi.encodeCall(IAdapterRegistry.getAdapter, (uint16(1))), abi.encode(entry));
            _expectPlan("adapterEntry");
            vm.clearMockedCalls();
        }
    }

    function testRejectsUnpausedRouterUnexpectedEngineAndAdditionalRegistration() public freshInputs {
        vm.prank(operator);
        router.setPaused(false);
        _expectPlan("bootstrapState");
        vm.prank(address(0x1001));
        router.setPaused(true);
        vm.mockCall(address(router), abi.encodeWithSignature("engine()"), abi.encode(address(0xBAD)));
        _expectPlan("bootstrapState");
        vm.clearMockedCalls();
        vm.prank(address(timelock));
        registry.registerAdapter(
            pairs[0].executor, pairs[0].quoter, IAdapterRegistry.QuoteMode.STATIC, 200_000, bytes32(uint256(7))
        );
        _expectPlan("bootstrapState");
    }

    function testRejectsRoleBindingAndWrappedNativeDrift() public freshInputs {
        vm.prank(address(timelock));
        router.setRoles(operator, address(0xBAD));
        _expectPlan("roles");
        vm.prank(address(timelock));
        router.setRoles(operator, address(0x1001));
        vm.mockCall(address(engine), abi.encodeWithSignature("ROUTER()"), abi.encode(operator));
        _expectPlan("engineIdentity");
        vm.clearMockedCalls();
        vm.mockCall(address(router), abi.encodeWithSignature("wrappedNative()"), abi.encode(operator));
        _expectPlan("wrappedNative");
    }

    function testRejectsLimitsAndVersionDrift() public freshInputs {
        string[7] memory selectors = [
            "MAX_INSTRUCTIONS()",
            "MAX_JIT_CANDIDATES()",
            "MAX_MERGE_INPUTS()",
            "MAX_ROUTE_BYTES()",
            "MAX_QUOTE_GAS()",
            "QUOTE_GAS_RESERVE()",
            "INTERFACE_VERSION()"
        ];
        uint256[7] memory changed = [uint256(33), 9, 3, 65537, 2000001, 50001, 2];
        for (uint256 i; i < selectors.length; ++i) {
            vm.mockCall(address(engine), abi.encodeWithSignature(selectors[i]), abi.encode(changed[i]));
            _expectPlan(i < 6 ? bytes32("engineIdentity") : bytes32("engineState"));
            vm.clearMockedCalls();
        }
    }

    function testRejectsFeePolicyDisableRecipientAndCurrentPointerDrift() public freshInputs {
        bytes32 policy = router.currentFeePolicy(FeeProduct.SPOT);
        vm.prank(address(timelock));
        router.setFeePolicyEnabled(policy, false);
        _expectPlan("feePolicy");
        vm.prank(address(timelock));
        router.setFeePolicyEnabled(policy, true);
        vm.prank(address(timelock));
        bytes32 other = router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, 0, address(0x1234)));
        vm.prank(address(timelock));
        router.setCurrentFeePolicy(FeeProduct.SPOT, other);
        _expectPlan("feePolicy");
    }

    function testRejectsImplementationSlotAndRuntimeIdentityDrift() public freshInputs {
        address[2] memory proxies = [address(router), address(registry)];
        for (uint256 i; i < proxies.length; ++i) {
            bytes32 original = vm.load(proxies[i], IMPLEMENTATION_SLOT);
            vm.store(proxies[i], IMPLEMENTATION_SLOT, bytes32(uint256(uint160(operator))));
            _expectPlan("proxyIdentity");
            vm.store(proxies[i], IMPLEMENTATION_SLOT, original);
        }
        address implementation = address(uint160(uint256(vm.load(address(router), IMPLEMENTATION_SLOT))));
        vm.etch(implementation, hex"00");
        _expectPlan("proxyIdentity");
    }

    function testRejectsEngineRuntimeDrift() public freshInputs {
        vm.etch(address(engine), bytes.concat(address(engine).code, hex"00"));
        _expectPlan("engineIdentity");
    }

    function testRejectsFrozenPlanAndReadableFieldTampering() public freshInputs {
        vm.writeJson('"0x00"', batchPath, ".executeCalldata");
        _expectPlan("savedBatch");
        vm.writeFile(batchPath, frozenJson);
        vm.writeJson("200001", batchPath, ".agni.quoteGasLimit");
        _expectPlan("savedRegistration");
        vm.writeFile(batchPath, frozenJson);
        vm.writeJson("99", batchPath, ".agni.expectedAdapterId");
        _expectPlan("savedRegistration");
        vm.writeFile(batchPath, frozenJson);
        vm.writeJson(vm.toString(block.chainid + 1), batchPath, ".chainId");
        _expectPlan("savedBatch");
    }

    modifier freshInputs() {
        vm.writeFile(batchPath, frozenJson);
        vm.setEnv("BOOTSTRAP_VERIFY_FILE", batchPath);
        vm.setEnv("BOOTSTRAP_EXECUTION_TX", vm.toString(TRANSACTION));
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", vm.toString(address(0)));
        _responses(_receipt(eventLogs));
        _;
        vm.removeFile(batchPath);
        vm.setEnv("BOOTSTRAP_VERIFY_FILE", "");
        vm.setEnv("BOOTSTRAP_EXECUTION_TX", vm.toString(bytes32(0)));
    }

    function _expectPlan(bytes32 field) private {
        vm.expectRevert(abi.encodeWithSelector(BootstrapPlanScript.InvalidPlan.selector, field));
        verifier.run();
    }

    function _expectReceipt(bytes32 field) private {
        vm.expectRevert(abi.encodeWithSelector(VerifyRouterDeployment.InvalidReceipt.selector, field));
        verifier.run();
    }

    function _expectReceiptJson(string memory json, bytes32 field) private {
        _responses(json);
        _expectReceipt(field);
    }

    function _responses(string memory receipt) private {
        verifier.setResponses(receipt, _block());
    }

    function _block() private pure returns (string memory) {
        return
            string.concat(
                '{"hash":', _quoted(BLOCK_HASH), ',"number":"0x64","transactions":[', _quoted(TRANSACTION), "]}"
            );
    }

    function _receipt(Vm.Log[] memory logs) private view returns (string memory json) {
        json = string.concat(
            '{"transactionHash":',
            _quoted(TRANSACTION),
            ',"status":"0x1","blockNumber":"0x64","blockHash":',
            _quoted(BLOCK_HASH),
            ',"transactionIndex":"0x0","to":"',
            vm.toString(multisig),
            '","logs":['
        );
        for (uint256 i; i < logs.length; ++i) {
            if (i != 0) json = string.concat(json, ",");
            json = string.concat(
                json,
                '{"address":"',
                vm.toString(logs[i].emitter),
                '","data":"',
                vm.toString(logs[i].data),
                '","topics":['
            );
            for (uint256 j; j < logs[i].topics.length; ++j) {
                if (j != 0) json = string.concat(json, ",");
                json = string.concat(json, _quoted(logs[i].topics[j]));
            }
            json = string.concat(
                json,
                '],"removed":false,"transactionHash":',
                _quoted(TRANSACTION),
                ',"blockHash":',
                _quoted(BLOCK_HASH),
                ',"blockNumber":"0x64","transactionIndex":"0x0"}'
            );
        }
        return string.concat(json, "]}");
    }

    function _quotedJson(string memory json) private pure returns (string memory) {
        // Fixtures contain compact JSON, without literal control characters.
        return string.concat('"', vm.replace(vm.replace(json, "\\", "\\\\"), '"', '\\"'), '"');
    }

    function _patchLogMetadata(
        string memory json,
        string memory field,
        string memory previous,
        string memory replacement
    ) private pure returns (string memory) {
        // writeJson does not edit array indexes; keep the receipt header intact and change only its logs.
        string[] memory parts = vm.split(json, ',"logs":[');
        require(parts.length == 2, "Missing logs array");
        string memory needle = string.concat('"', field, '":', previous);
        string memory replaced = string.concat('"', field, '":', replacement);
        return string.concat(parts[0], ',"logs":[', vm.replace(parts[1], needle, replaced));
    }

    function _patch(string memory json, string memory key, string memory value) private returns (string memory) {
        string memory path = string.concat(batchPath, ".receipt-test.json");
        vm.writeFile(path, json);
        vm.writeJson(value, path, key);
        string memory modified = vm.readFile(path);
        vm.removeFile(path);
        return modified;
    }

    function _eventIndex(bytes32 signature, uint256 ordinal) private view returns (uint256) {
        for (uint256 i; i < eventLogs.length; ++i) {
            if (eventLogs[i].topics[0] == signature) {
                if (ordinal == 0) return i;
                --ordinal;
            }
        }
        revert("Event not found");
    }

    function _without(uint256 index) private view returns (Vm.Log[] memory logs) {
        logs = new Vm.Log[](eventLogs.length - 1);
        uint256 destination;
        for (uint256 i; i < eventLogs.length; ++i) {
            if (i != index) logs[destination++] = eventLogs[i];
        }
    }

    function _quoted(bytes32 value) private pure returns (string memory) {
        return string.concat('"', vm.toString(value), '"');
    }

    function _deploymentPath(string memory kind, address deployed) private view returns (string memory) {
        return string.concat("deployments/", kind, "-", vm.toString(block.chainid), "-", vm.toString(deployed), ".json");
    }

    function _prefix(uint256 i) private pure returns (string memory) {
        string[6] memory names = [
            "ADAPTER_MOE_CLASSIC", "ADAPTER_MOE_LB", "ADAPTER_AGNI", "ADAPTER_FLUXION", "ADAPTER_OKU", "ADAPTER_FUSIONX"
        ];
        return names[i];
    }
}
