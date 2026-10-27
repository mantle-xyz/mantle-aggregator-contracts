// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {AdapterRegistry} from "../../src/adapter/AdapterRegistry.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";
import {IAdapterRegistryManagement} from "../../src/adapter/interfaces/IAdapterRegistryManagement.sol";
import {DeployPropAmmAdapter} from "../../script/adapter/DeployPropAmmAdapter.s.sol";
import {AdapterRegistrationPlanScript} from "../../script/libraries/AdapterRegistrationPlanScript.sol";
import {PrepareAdapterRegistrationBatch} from "../../script/adapter/PrepareAdapterRegistrationBatch.s.sol";
import {VerifyAdapterRegistration} from "../../script/adapter/VerifyAdapterRegistration.s.sol";
import {Wrapped, RoleMock} from "../helpers/Mocks.sol";
import {
    MantlePropAmmFactoryFixture,
    MantlePropAmmPoolFixture,
    MantlePropAmmVenueFixture,
    PropAmmToken
} from "./MantlePropAmmFixtures.sol";

/// @dev Environment variables and artifact files are process-wide; run with --threads 1.
contract AdapterRegistrationTest is Test {
    bytes32 private constant TX = keccak256("adapter registration transaction");
    bytes32 private constant BLOCK_HASH = keccak256("adapter registration block");
    bytes32 private constant REVISION = keccak256("reviewed propamm revision");
    address private constant DEPLOYER = address(0xE2);
    address private constant GUARDIAN = address(0x10003);

    TimelockController private timelock;
    AdapterRegistry private registry;
    AggregatorRouter private router;
    RouterEngine private engine;
    PrepareAdapterRegistrationBatch private preparer;
    VerifyAdapterRegistration private verifier;
    DeployPropAmmAdapter.DeployedPair private pair;
    string[] private files;
    string private manifestPath;
    string private planPath;
    string private evidencePath;

    function setUp() public {
        vm.setEnv("GOVERNANCE_DELAY_SECONDS", "172800");
        address[] memory roles = new address[](1);
        roles[0] = address(this);
        timelock = new TimelockController(48 hours, roles, roles, address(0));
        registry = AdapterRegistry(
            address(
                new ERC1967Proxy(
                    address(new AdapterRegistry()),
                    abi.encodeCall(AdapterRegistry.initialize, (address(timelock), GUARDIAN))
                )
            )
        );
        router = AggregatorRouter(
            payable(address(
                    new ERC1967Proxy(
                        address(new AggregatorRouter()),
                        abi.encodeCall(
                            AggregatorRouter.initialize,
                            (
                                address(timelock),
                                address(new RoleMock()),
                                GUARDIAN,
                                address(new Wrapped()),
                                address(registry)
                            )
                        )
                    )
                ))
        );
        engine = new RouterEngine(address(router), registry, RouterEngine.Limits(32, 8, 4, 65_536, 2_000_000, 50_000));
        vm.prank(address(timelock));
        router.setEngine(address(engine));
        // A live Registry already holds the bootstrap adapters; one stands in for them.
        _registerDirectly(address(new RoleMock()), address(new RoleMock()), keccak256("bootstrap adapter"));
        preparer = PrepareAdapterRegistrationBatch(
            deployCode("PrepareAdapterRegistrationBatch.s.sol:PrepareAdapterRegistrationBatch")
        );
        verifier = VerifyAdapterRegistration(deployCode("VerifyAdapterRegistration.s.sol:VerifyAdapterRegistration"));
    }

    modifier cleanFiles() {
        vm.setEnv("ADAPTER_REGISTRATION_CHECK_FILE", "");
        vm.setEnv("ROUTER_ADDRESS", vm.toString(address(router)));
        vm.setEnv("GOVERNANCE_MULTISIG", vm.toString(address(this)));
        vm.setEnv("ADAPTER_REGISTRATION_SOURCE", "mantlePropAmm");
        vm.setEnv("ADAPTER_REGISTRATION_QUOTE_GAS", "300000");
        vm.setEnv("ADAPTER_REGISTRATION_REVISION", vm.toString(REVISION));
        vm.setEnv("ADAPTER_REGISTRATION_SALT", vm.toString(keccak256("reviewed adapter registration")));
        vm.setEnv("ADAPTER_REGISTRATION_EXECUTION_TX", vm.toString(TX));
        _deployPair();
        _;
        for (uint256 i; i < files.length; ++i) {
            if (vm.exists(files[i])) vm.removeFile(files[i]);
        }
    }

    function testRegistersDeployedPairAfterDelayAndVerifies() public cleanFiles {
        uint64 nonce = vm.getNonce(address(this));
        AdapterRegistrationPlanScript.Batch memory batch = _prepare();
        assertEq(vm.getNonce(address(this)), nonce, "preparation must not broadcast");
        assertEq(batch.targets.length, 1);
        assertEq(batch.targets[0], address(registry));
        assertEq(
            batch.calls[0],
            abi.encodeCall(
                IAdapterRegistryManagement.registerAdapter,
                (pair.executor, pair.quoter, IAdapterRegistry.QuoteMode.STATIC, 300_000, REVISION)
            )
        );
        assertEq(vm.parseJsonString(vm.readFile(planPath), ".source"), "mantlePropAmm");

        _schedule(batch);
        vm.setEnv("ADAPTER_REGISTRATION_CHECK_FILE", planPath);
        _expectPlan("operationNotReady");
        vm.warp(block.timestamp + 48 hours);
        assertEq(preparer.run().operationId, batch.operationId);
        vm.setEnv("ADAPTER_REGISTRATION_CHECK_FILE", "");

        _execute(batch);
        VerifyAdapterRegistration.Report memory report = verifier.run();
        assertEq(report.operationId, batch.operationId);
        assertEq(report.adapterId, 2);
        assertEq(report.executor, pair.executor);
        assertEq(report.quoter, pair.quoter);
        assertEq(report.quoteGasLimit, 300_000);
        assertEq(report.revision, REVISION);
        assertTrue(report.enabled);
        assertEq(report.transactionHash, TX);
        IAdapterRegistry.AdapterEntry memory entry = registry.getAdapter(2);
        assertEq(uint8(entry.quoteMode), uint8(IAdapterRegistry.QuoteMode.STATIC));
        assertEq(entry.executorCodehash, pair.executor.codehash);
        assertEq(entry.quoterCodehash, pair.quoter.codehash);

        // The pair is now registered, so the same plan cannot be generated again.
        vm.setEnv("ADAPTER_REGISTRATION_SALT", vm.toString(keccak256("second attempt")));
        _expectPlan("alreadyRegistered");
    }

    /// The id is not frozen: another registration landing first shifts it, and the verifier reports the
    /// id from the execution receipt.
    function testVerifierReportsTheIdAssignedAtExecution() public cleanFiles {
        AdapterRegistrationPlanScript.Batch memory batch = _prepare();
        _schedule(batch);
        _registerDirectly(address(new RoleMock()), address(new RoleMock()), keccak256("landed first"));
        vm.warp(block.timestamp + 48 hours);
        vm.setEnv("ADAPTER_REGISTRATION_CHECK_FILE", planPath);
        assertEq(preparer.run().operationId, batch.operationId);
        _execute(batch);
        assertEq(verifier.run().adapterId, 3);
    }

    function testPreparationRejectsInvalidInputsAndScheduledPlan() public cleanFiles {
        vm.setEnv("ADAPTER_REGISTRATION_SALT", vm.toString(bytes32(0)));
        _expectPlan("salt");
        vm.setEnv("ADAPTER_REGISTRATION_SALT", vm.toString(keccak256("reviewed adapter registration")));

        vm.setEnv("ADAPTER_REGISTRATION_SOURCE", "agni");
        _expectPlan("source");
        vm.setEnv("ADAPTER_REGISTRATION_SOURCE", "mantlePropAmm");

        // The Engine refuses any reference above its cap.
        vm.setEnv("ADAPTER_REGISTRATION_QUOTE_GAS", "2000001");
        _expectPlan("quoteGas");
        vm.setEnv("ADAPTER_REGISTRATION_QUOTE_GAS", "0");
        _expectPlan("quoteGas");
        vm.setEnv("ADAPTER_REGISTRATION_QUOTE_GAS", "300000");

        vm.setEnv("ADAPTER_REGISTRATION_REVISION", vm.toString(bytes32(0)));
        _expectPlan("revision");
        vm.setEnv("ADAPTER_REGISTRATION_REVISION", vm.toString(REVISION));

        string memory original = vm.readFile(manifestPath);
        vm.writeFile(
            manifestPath, vm.replace(original, vm.toString(pair.executor.codehash), vm.toString(keccak256("other")))
        );
        _expectPlan("executor");
        vm.writeFile(manifestPath, original);
        _writeManifestWithQuoteMode(0);
        _expectPlan("quoteMode");
        vm.setEnv("ADAPTER_REGISTRATION_MANIFEST", manifestPath);

        AdapterRegistrationPlanScript.Batch memory batch = _prepare();
        _schedule(batch);
        _expectPlan("operationAlreadyScheduled");
    }

    function testPreparationRejectsPairAlreadyRegisteredOutsideThePlan() public cleanFiles {
        _registerDirectly(pair.executor, pair.quoter, REVISION);
        _expectPlan("alreadyRegistered");
    }

    function testRecheckRejectsRegistryDriftTamperingAndCancellation() public cleanFiles {
        AdapterRegistrationPlanScript.Batch memory batch = _prepare();
        _schedule(batch);
        vm.warp(block.timestamp + 48 hours);
        vm.setEnv("ADAPTER_REGISTRATION_CHECK_FILE", planPath);
        assertEq(preparer.run().operationId, batch.operationId);

        vm.prank(address(timelock));
        registry.setGuardian(address(0xBEEF));
        _expectPlan("registryIdentity");
        vm.prank(address(timelock));
        registry.setGuardian(GUARDIAN);
        assertEq(preparer.run().operationId, batch.operationId);

        string memory original = vm.readFile(planPath);
        vm.writeFile(planPath, vm.replace(original, vm.toString(REVISION), vm.toString(keccak256("other revision"))));
        _expectPlan("savedBatch");
        vm.writeFile(planPath, original);

        timelock.cancel(batch.operationId);
        _expectPlan("operationNotReady");
    }

    function testVerifierRejectsPendingRegistrationAndWrongReceipt() public cleanFiles {
        AdapterRegistrationPlanScript.Batch memory batch = _prepare();
        _schedule(batch);
        vm.expectRevert(
            abi.encodeWithSelector(AdapterRegistrationPlanScript.InvalidAdapterPlan.selector, bytes32("notRegistered"))
        );
        verifier.run();
        vm.warp(block.timestamp + 48 hours);
        _execute(batch);
        vm.setEnv("ADAPTER_REGISTRATION_EXECUTION_TX", vm.toString(bytes32(uint256(1))));
        vm.expectRevert(
            abi.encodeWithSelector(
                VerifyAdapterRegistration.InvalidRegistrationReceipt.selector, bytes32("transactionHash")
            )
        );
        verifier.run();
    }

    function _deployPair() private {
        address factory = address(new MantlePropAmmFactoryFixture());
        MantlePropAmmPoolFixture pool = new MantlePropAmmPoolFixture(
            address(new PropAmmToken("BASE")), address(new PropAmmToken("QUOTE")), factory
        );
        MantlePropAmmVenueFixture venue = new MantlePropAmmVenueFixture(factory, pool);
        vm.setEnv("ADAPTER_MANTLE_PROPAMM_VENUE", vm.toString(address(venue)));
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.setEnv("BROADCAST_SENDER", vm.toString(DEPLOYER));
        pair = new DeployPropAmmAdapter().run();
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", vm.toString(address(0)));
        manifestPath = string.concat(
            "deployments/propamm-adapter-", vm.toString(block.chainid), "-", vm.toString(pair.executor), ".json"
        );
        files.push(manifestPath);
        vm.setEnv("ADAPTER_REGISTRATION_MANIFEST", manifestPath);
    }

    function _writeManifestWithQuoteMode(uint256 quoteMode) private {
        string memory path = "deployments/adapter-registration-test-manifest.json";
        string memory entry = "testManifest.mantlePropAmm";
        vm.serializeAddress(entry, "executor", pair.executor);
        vm.serializeAddress(entry, "quoter", pair.quoter);
        vm.serializeBytes32(entry, "executorCodehash", pair.executor.codehash);
        vm.serializeBytes32(entry, "quoterCodehash", pair.quoter.codehash);
        string memory source = vm.serializeUint(entry, "quoteMode", quoteMode);
        vm.serializeUint("testManifest", "chainId", block.chainid);
        string memory json = vm.serializeString("testManifest", "mantlePropAmm", source);
        vm.writeJson(json, path);
        files.push(path);
        vm.setEnv("ADAPTER_REGISTRATION_MANIFEST", path);
    }

    function _registerDirectly(address executor, address quoter, bytes32 revision) private {
        vm.prank(address(timelock));
        registry.registerAdapter(executor, quoter, IAdapterRegistry.QuoteMode.STATIC, 300_000, revision);
    }

    function _prepare() private returns (AdapterRegistrationPlanScript.Batch memory batch) {
        batch = preparer.run();
        planPath = string.concat(
            "deployments/adapter-registration-",
            vm.toString(block.chainid),
            "-",
            vm.toString(batch.operationId),
            ".json"
        );
        evidencePath = string.concat(planPath, ".rpc-test.json");
        files.push(planPath);
        files.push(evidencePath);
        vm.setEnv("ADAPTER_REGISTRATION_VERIFY_FILE", planPath);
        vm.setEnv("ADAPTER_REGISTRATION_RPC_EVIDENCE_FILE", evidencePath);
    }

    function _schedule(AdapterRegistrationPlanScript.Batch memory batch) private {
        timelock.scheduleBatch(batch.targets, batch.values, batch.calls, bytes32(0), batch.salt, 48 hours);
    }

    function _execute(AdapterRegistrationPlanScript.Batch memory batch) private {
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
        vm.expectRevert(abi.encodeWithSelector(AdapterRegistrationPlanScript.InvalidAdapterPlan.selector, field));
        preparer.run();
    }
}
