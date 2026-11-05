// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {RouterTestBase, AggregatorRouter, RouterEngine, RoleMock, ERC1967Proxy} from "../helpers/RouterTestBase.sol";
import {DeployEngine} from "../../script/router/DeployEngine.s.sol";
import {EngineSwitchPlanScript} from "../../script/libraries/EngineSwitchPlanScript.sol";
import {PrepareEngineSwitchBatch} from "../../script/router/PrepareEngineSwitchBatch.s.sol";
import {VerifyEngineSwitch} from "../../script/router/VerifyEngineSwitch.s.sol";

/// @dev Environment variables and artifact files are process-wide; run with --threads 1.
contract EngineSwitchTest is RouterTestBase {
    bytes32 private constant TX = keccak256("engine switch transaction");
    bytes32 private constant BLOCK_HASH = keccak256("engine switch block");
    address private constant DEPLOYER = address(0xE1);
    DeployEngine private deployer;
    PrepareEngineSwitchBatch private preparer;
    VerifyEngineSwitch private verifier;
    string[] private files;
    string private planPath;
    string private evidencePath;
    RouterEngine private next;

    function setUp() public override {
        vm.setEnv("GOVERNANCE_DELAY_SECONDS", "172800");
        super.setUp();
        deployer = DeployEngine(deployCode("DeployEngine.s.sol:DeployEngine"));
        preparer = PrepareEngineSwitchBatch(deployCode("PrepareEngineSwitchBatch.s.sol:PrepareEngineSwitchBatch"));
        verifier = VerifyEngineSwitch(deployCode("VerifyEngineSwitch.s.sol:VerifyEngineSwitch"));
    }

    modifier cleanFiles() {
        vm.setEnv("ENGINE_SWITCH_CHECK_FILE", "");
        vm.setEnv("GOVERNANCE_MULTISIG", vm.toString(address(this)));
        vm.setEnv("ENGINE_SWITCH_SALT", vm.toString(keccak256("reviewed engine switch")));
        vm.setEnv("ENGINE_SWITCH_EXECUTION_TX", vm.toString(TX));
        next = _deployReplacement();
        _;
        for (uint256 i; i < files.length; ++i) {
            if (vm.exists(files[i])) vm.removeFile(files[i]);
        }
    }

    function testSwitchActivatesAfterDelayWhilePausedAndVerifies() public cleanFiles {
        bytes32 oldVersion = router.executionVersion();
        uint64 nonce = vm.getNonce(address(this));
        EngineSwitchPlanScript.Batch memory batch = _prepare();
        assertEq(vm.getNonce(address(this)), nonce, "preparation must not broadcast");
        assertEq(batch.calls.length, 1);
        assertEq(batch.calls[0], abi.encodeCall(AggregatorRouter.setEngine, (address(next))));
        assertEq(router.engine(), address(engine));

        _schedule(batch);
        vm.setEnv("ENGINE_SWITCH_CHECK_FILE", planPath);
        _expectPlan("routerNotPaused");
        pause();
        _expectPlan("operationNotReady");
        vm.warp(block.timestamp + 48 hours);
        assertEq(preparer.run().operationId, batch.operationId);
        vm.setEnv("ENGINE_SWITCH_CHECK_FILE", "");

        _execute(batch);
        VerifyEngineSwitch.Report memory report = verifier.run();
        assertEq(report.operationId, batch.operationId);
        assertEq(report.previousEngine, address(engine));
        assertEq(report.activeEngine, address(next));
        assertEq(report.previousExecutionVersion, oldVersion);
        assertNotEq(report.executionVersion, oldVersion);
        assertTrue(report.paused);
        assertEq(report.transactionHash, TX);

        // A call prepared for the old execution version can never execute on the new Engine.
        unpause();
        bytes32 newVersion = preparedVersion;
        preparedVersion = oldVersion;
        vm.expectRevert(
            abi.encodeWithSelector(AggregatorRouter.ExecutionVersionMismatch.selector, oldVersion, newVersion)
        );
        run(fixedRoute(0), 10_000, 1);
        preparedVersion = newVersion;
        run(fixedRoute(0), 10_000, 1);
    }

    function testPreparationRejectsStaleManifestZeroSaltAndScheduledPlan() public cleanFiles {
        vm.setEnv("ENGINE_SWITCH_SALT", vm.toString(bytes32(0)));
        _expectPlan("salt");
        vm.setEnv("ENGINE_SWITCH_SALT", vm.toString(keccak256("reviewed engine switch")));
        EngineSwitchPlanScript.Batch memory batch = _prepare();
        _schedule(batch);
        _expectPlan("operationAlreadyScheduled");

        // Another switch happened after the manifest was written.
        RouterEngine other = deployEngine(address(router), registry);
        pause();
        vm.prank(address(timelock));
        router.setEngine(address(other));
        _expectPlan("staleManifest");
    }

    function testPreparationRejectsEngineForAnotherRouterAndTamperedManifest() public cleanFiles {
        // A genuine Engine, but bound to a second Router that shares the registry.
        AggregatorRouter otherRouter = AggregatorRouter(
            payable(address(
                    new ERC1967Proxy(
                        address(new AggregatorRouter()),
                        abi.encodeCall(
                            AggregatorRouter.initialize,
                            (address(timelock), operator_, guardian_, address(wrapped), address(registry))
                        )
                    )
                ))
        );
        RouterEngine foreign = deployEngine(address(otherRouter), registry);
        _writeManifest(
            address(foreign), address(foreign).codehash, abi.encode(address(otherRouter), registry, limits())
        );
        _expectPlan("bindings");
        _writeManifest(address(next), keccak256("other code"), abi.encode(address(router), registry, limits()));
        _expectPlan("engineCodehash");
        RouterEngine.Limits memory changed = limits();
        changed.quoteGas = 20_000_000;
        _writeManifest(address(next), address(next).codehash, abi.encode(address(router), registry, changed));
        _expectPlan("constructorArguments");
        _writeManifest(address(engine), address(engine).codehash, abi.encode(address(router), registry, limits()));
        _expectPlan("nextEngine");
    }

    function testRecheckRejectsBindingAndRoleDriftAfterGeneration() public cleanFiles {
        EngineSwitchPlanScript.Batch memory batch = _prepare();
        _schedule(batch);
        vm.warp(block.timestamp + 48 hours);
        pause();
        vm.setEnv("ENGINE_SWITCH_CHECK_FILE", planPath);
        assertEq(preparer.run().operationId, batch.operationId);

        address newOperator = address(new RoleMock());
        vm.prank(address(timelock));
        router.setRoles(newOperator, guardian_);
        _expectPlan("routerIdentity");
        vm.prank(address(timelock));
        router.setRoles(operator_, guardian_);
        assertEq(preparer.run().operationId, batch.operationId);

        RouterEngine other = deployEngine(address(router), registry);
        vm.prank(address(timelock));
        router.setEngine(address(other));
        _expectPlan("previousEngine");
    }

    function testRecheckRejectsCancelledOperationAndFieldTampering() public cleanFiles {
        EngineSwitchPlanScript.Batch memory batch = _prepare();
        _schedule(batch);
        pause();
        vm.warp(block.timestamp + 48 hours);
        string memory original = vm.readFile(planPath);
        vm.writeFile(planPath, vm.replace(original, vm.toString(address(next)), vm.toString(address(engine))));
        vm.setEnv("ENGINE_SWITCH_CHECK_FILE", planPath);
        _expectPlan("savedBatch");
        vm.writeFile(planPath, original);
        timelock.cancel(batch.operationId);
        _expectPlan("operationNotReady");
    }

    function testVerifierRejectsPendingSwitchAndWrongReceipt() public cleanFiles {
        EngineSwitchPlanScript.Batch memory batch = _prepare();
        _schedule(batch);
        _expectVerifyPlan("activeEngine");
        pause();
        vm.warp(block.timestamp + 48 hours);
        _execute(batch);
        vm.setEnv("ENGINE_SWITCH_EXECUTION_TX", vm.toString(bytes32(uint256(1))));
        vm.expectRevert(
            abi.encodeWithSelector(VerifyEngineSwitch.InvalidEngineReceipt.selector, bytes32("transactionHash"))
        );
        verifier.run();
    }

    function _deployReplacement() private returns (RouterEngine replacement) {
        vm.setEnv("ROUTER_ADDRESS", vm.toString(address(router)));
        vm.setEnv("ROUTER_MAX_INSTRUCTIONS", "32");
        vm.setEnv("ROUTER_MAX_JIT_CANDIDATES", "8");
        vm.setEnv("ROUTER_MAX_MERGE_INPUTS", "4");
        vm.setEnv("ROUTER_MAX_ROUTE_BYTES", "65536");
        vm.setEnv("ROUTER_MAX_QUOTE_GAS", "2000000");
        vm.setEnv("ROUTER_QUOTE_GAS_RESERVE", "50000");
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.setEnv("BROADCAST_SENDER", vm.toString(DEPLOYER));
        replacement = deployer.run();
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", vm.toString(address(0)));
        string memory manifest = string.concat(
            "deployments/engine-", vm.toString(block.chainid), "-", vm.toString(address(replacement)), ".json"
        );
        files.push(manifest);
        vm.setEnv("ENGINE_MANIFEST", manifest);
    }

    function _writeManifest(address engineAddress, bytes32 codehash, bytes memory arguments) private {
        string memory path = "deployments/engine-switch-test-manifest.json";
        string memory object = "testManifest";
        vm.serializeUint(object, "chainId", block.chainid);
        vm.serializeAddress(object, "router", address(router));
        vm.serializeAddress(object, "previousEngine", router.engine());
        vm.serializeAddress(object, "engine", engineAddress);
        vm.serializeBytes32(object, "engineCodehash", codehash);
        string memory json = vm.serializeBytes(object, "engineConstructorArguments", arguments);
        vm.writeJson(json, path);
        files.push(path);
        vm.setEnv("ENGINE_MANIFEST", path);
    }

    function _prepare() private returns (EngineSwitchPlanScript.Batch memory batch) {
        batch = preparer.run();
        planPath = string.concat(
            "deployments/engine-switch-", vm.toString(block.chainid), "-", vm.toString(batch.operationId), ".json"
        );
        evidencePath = string.concat(planPath, ".rpc-test.json");
        files.push(planPath);
        files.push(evidencePath);
        vm.setEnv("ENGINE_SWITCH_VERIFY_FILE", planPath);
        vm.setEnv("ENGINE_SWITCH_RPC_EVIDENCE_FILE", evidencePath);
    }

    function _schedule(EngineSwitchPlanScript.Batch memory batch) private {
        timelock.scheduleBatch(batch.targets, batch.values, batch.calls, bytes32(0), batch.salt, 48 hours);
    }

    function _execute(EngineSwitchPlanScript.Batch memory batch) private {
        vm.roll(100);
        vm.recordLogs();
        timelock.executeBatch(batch.targets, batch.values, batch.calls, bytes32(0), batch.salt);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        string memory entries;
        for (uint256 i; i < logs.length; ++i) {
            string memory topics;
            for (uint256 j; j < logs[i].topics.length; ++j) {
                topics = string.concat(topics, j == 0 ? "" : ",", _quote(vm.toString(logs[i].topics[j])));
            }
            entries = string.concat(
                entries,
                i == 0 ? "" : ",",
                '{"address":',
                _quote(vm.toString(logs[i].emitter)),
                ',"topics":[',
                topics,
                '],"data":',
                _quote(vm.toString(logs[i].data)),
                ',"removed":false,',
                _metadata(),
                "}"
            );
        }
        string memory receipt = string.concat('{"status":1,', _metadata(), ',"logs":[', entries, "]}");
        string memory canonical = string.concat(
            '{"number":100,"hash":', _quote(vm.toString(BLOCK_HASH)), ',"transactions":[', _quote(vm.toString(TX)), "]}"
        );
        vm.writeFile(
            evidencePath,
            string.concat(
                '{"verificationBlock":100,"receipt":', _quote(receipt), ',"canonical":', _quote(canonical), "}"
            )
        );
    }

    function _metadata() private pure returns (string memory) {
        return string.concat(
            '"transactionHash":',
            _quote(vm.toString(TX)),
            ',"blockHash":',
            _quote(vm.toString(BLOCK_HASH)),
            ',"blockNumber":100,"transactionIndex":0'
        );
    }

    function _quote(string memory value) private pure returns (string memory) {
        bytes memory data = bytes(value);
        bytes memory escaped = new bytes(data.length * 6 + 2);
        uint256 at;
        escaped[at++] = '"';
        bytes memory digits = "0123456789abcdef";
        for (uint256 i; i < data.length; ++i) {
            if (uint8(data[i]) < 32) {
                escaped[at++] = "\\";
                escaped[at++] = "u";
                escaped[at++] = "0";
                escaped[at++] = "0";
                escaped[at++] = digits[uint8(data[i]) >> 4];
                escaped[at++] = digits[uint8(data[i]) & 15];
            } else {
                if (data[i] == '"' || data[i] == "\\") escaped[at++] = "\\";
                escaped[at++] = data[i];
            }
        }
        escaped[at++] = '"';
        assembly ("memory-safe") { mstore(escaped, at) }
        return string(escaped);
    }

    function _expectPlan(bytes32 field) private {
        vm.expectRevert(abi.encodeWithSelector(EngineSwitchPlanScript.InvalidEnginePlan.selector, field));
        preparer.run();
    }

    function _expectVerifyPlan(bytes32 field) private {
        vm.expectRevert(abi.encodeWithSelector(EngineSwitchPlanScript.InvalidEnginePlan.selector, field));
        verifier.run();
    }
}
