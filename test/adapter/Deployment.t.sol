// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {DeployAdapterRegistry} from "../../script/adapter/DeployAdapterRegistry.s.sol";
import {DeployAdapters} from "../../script/adapter/DeployAdapters.s.sol";
import {TimelockChecks} from "../../script/libraries/TimelockChecks.sol";
import {AdapterRegistry} from "../../src/adapter/AdapterRegistry.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";
import {MoeClassicExecutor, MoeClassicQuoter} from "../../src/adapter/MoeClassicAdapter.sol";
import {MoeLBExecutor, MoeLBQuoter} from "../../src/adapter/MoeLBAdapter.sol";
import {V3Executor, V3Quoter} from "../../src/adapter/V3Adapter.sol";

/// @dev Adapter constructors only require code at the factory address, so any contract stands in.
contract FactoryPlaceholder {}

/// @dev The governance multisig must be a contract. Keeping it apart from the test contract, which
///      calls the scripts, means a script that used msg.sender in its place would fail.
contract MultisigPlaceholder {}

/// @dev Answers every getter the timelock checks read exactly as a correctly configured
///      TimelockController would, and passes the registry's own initializer, but is not one.
contract LookalikeTimelock {
    bytes32 public constant DEFAULT_ADMIN_ROLE = 0x00;
    bytes32 public constant PROPOSER_ROLE = keccak256("PROPOSER_ROLE");
    bytes32 public constant EXECUTOR_ROLE = keccak256("EXECUTOR_ROLE");
    bytes32 public constant CANCELLER_ROLE = keccak256("CANCELLER_ROLE");
    address private immutable MULTISIG;

    constructor(address multisig) {
        MULTISIG = multisig;
    }

    function getMinDelay() external pure returns (uint256) {
        return 48 hours;
    }

    function hasRole(bytes32 role, address account) external view returns (bool) {
        if (account == MULTISIG) return role == PROPOSER_ROLE || role == EXECUTOR_ROLE || role == CANCELLER_ROLE;
        return account == address(this) && role == DEFAULT_ADMIN_ROLE;
    }
}

/// @dev These tests write process-wide environment variables, so the suite must run with --threads 1.
contract AdapterDeploymentTest is Test {
    uint256 private constant DEPLOYER_KEY = 0xAD9;
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    /// @dev Foundry reports a failed strict env read (vm.envAddress and friends) with this error.
    bytes4 private constant CHEATCODE_ERROR = bytes4(keccak256("CheatcodeError(string)"));
    // Selectors of the (int256,int256,bytes) callbacks, computed independently with `cast sig`.
    bytes4 private constant UNISWAP_V3_CALLBACK = 0xfa461e33;
    bytes4 private constant AGNI_CALLBACK = 0x5bee97a3;
    bytes4 private constant FUSIONX_CALLBACK = 0xae067e0f;
    uint8 private constant STATIC = 1;
    uint8 private constant SANDBOX_CALL = 2;

    DeployAdapterRegistry private registryScript;
    DeployAdapters private adaptersScript;
    address private deployer;
    address private multisig;
    address private guardian;

    function setUp() public {
        vm.setEnv("GOVERNANCE_DELAY_SECONDS", "172800");
        registryScript = new DeployAdapterRegistry();
        adaptersScript = new DeployAdapters();
        deployer = vm.addr(DEPLOYER_KEY);
        multisig = address(new MultisigPlaceholder());
        guardian = makeAddr("registry guardian");
    }

    /// Catches wrong initializer arguments, a proxy wired to another implementation, a deployment from
    /// another signer, and a manifest that does not describe what was deployed.
    function test_registryDeploysAnInitializedProxyBoundToTheTimelock() public {
        TimelockController timelock = _timelock();
        _registryEnv(address(timelock));
        uint64 nonce = vm.getNonce(deployer);

        (AdapterRegistry registry, AdapterRegistry implementation) = registryScript.run();
        string memory manifest = _takeFile(_registryManifestPath(address(registry)));

        assertEq(address(implementation), vm.computeCreateAddress(deployer, nonce));
        assertEq(address(registry), vm.computeCreateAddress(deployer, nonce + 1));
        assertEq(vm.getNonce(deployer), nonce + 2);
        assertEq(vm.load(address(registry), IMPLEMENTATION_SLOT), bytes32(uint256(uint160(address(implementation)))));
        assertEq(registry.governance(), address(timelock));
        assertEq(registry.guardian(), guardian);
        assertEq(registry.adapterCount(), 0);

        assertEq(vm.parseJsonUint(manifest, ".chainId"), block.chainid);
        assertEq(vm.parseJsonAddress(manifest, ".deployer"), deployer);
        assertEq(vm.parseJsonAddress(manifest, ".registry"), address(registry));
        assertEq(vm.parseJsonAddress(manifest, ".registryImplementation"), address(implementation));
        assertEq(vm.parseJsonBytes32(manifest, ".registryImplementationCodehash"), address(implementation).codehash);
        assertEq(vm.parseJsonAddress(manifest, ".governance"), address(timelock));
        assertEq(vm.parseJsonAddress(manifest, ".governanceMultisig"), multisig);
        assertEq(vm.parseJsonAddress(manifest, ".guardian"), guardian);
    }

    /// Catches a dropped runtime code comparison. The lookalike passes every getter check and the
    /// registry's own initializer, so without it the registry would bind to unreviewed code.
    function test_registryRejectsATimelockThatIsNotTheReviewedContract() public {
        bytes32 reviewed = address(_timelock()).codehash;
        LookalikeTimelock lookalike = new LookalikeTimelock(multisig);
        _expectRegistryRevert(
            address(lookalike),
            abi.encodeWithSelector(
                TimelockChecks.TimelockCodeMismatch.selector, address(lookalike), reviewed, address(lookalike).codehash
            )
        );

        address eoa = makeAddr("timelock without code");
        _expectRegistryRevert(eoa, abi.encodeWithSelector(TimelockChecks.TimelockWithoutCode.selector, eoa));
    }

    /// Catches accepting any delay the registry tolerates. A longer delay passes the registry's own
    /// at-least-48-hours check, so only the exact check rejects it.
    function test_registryRequiresExactlyTheGovernanceDelay() public {
        uint256[2] memory delays = [uint256(72 hours), 24 hours];
        for (uint256 i; i < delays.length; ++i) {
            TimelockController timelock = _timelock();
            vm.prank(address(timelock));
            timelock.updateDelay(delays[i]);
            _expectRegistryRevert(
                address(timelock),
                abi.encodeWithSelector(TimelockChecks.TimelockDelayMismatch.selector, address(timelock), delays[i])
            );
        }
    }

    /// Catches a role check that is missing or reads the wrong account. Without a role the multisig
    /// cannot govern; EXECUTOR_ROLE on address(0) would let anyone execute ready operations.
    function test_registryRejectsMissingOrOpenTimelockRoles() public {
        bytes32[3] memory roles = _governanceRoles();
        for (uint256 i; i < roles.length; ++i) {
            TimelockController missing = _timelock();
            vm.prank(address(missing));
            missing.revokeRole(roles[i], multisig);
            _expectRegistryRevert(
                address(missing),
                abi.encodeWithSelector(TimelockChecks.MissingTimelockRole.selector, roles[i], multisig)
            );

            TimelockController open = _timelock();
            vm.prank(address(open));
            open.grantRole(roles[i], address(0));
            _expectRegistryRevert(
                address(open), abi.encodeWithSelector(TimelockChecks.OpenTimelockRole.selector, roles[i])
            );
        }
    }

    /// Catches governance power shared with an account the deployment knows. The deployer and the
    /// guardian may hold no timelock role, the multisig may not administer roles, and the timelock
    /// must administer itself.
    function test_registryRejectsTimelockRolesHeldByOtherKnownAccounts() public {
        bytes32[3] memory governanceRoles = _governanceRoles();
        bytes32[4] memory roles = [bytes32(0), governanceRoles[0], governanceRoles[1], governanceRoles[2]];
        address[2] memory outsiders = [deployer, guardian];
        for (uint256 a; a < outsiders.length; ++a) {
            for (uint256 r; r < roles.length; ++r) {
                TimelockController timelock = _timelock();
                vm.prank(address(timelock));
                timelock.grantRole(roles[r], outsiders[a]);
                _expectRegistryRevert(
                    address(timelock),
                    abi.encodeWithSelector(TimelockChecks.UnexpectedTimelockRole.selector, roles[r], outsiders[a])
                );
            }
        }

        TimelockController multisigAdmin = _timelock();
        vm.prank(address(multisigAdmin));
        multisigAdmin.grantRole(bytes32(0), multisig);
        _expectRegistryRevert(
            address(multisigAdmin),
            abi.encodeWithSelector(TimelockChecks.UnexpectedTimelockRole.selector, bytes32(0), multisig)
        );

        TimelockController renounced = _timelock();
        vm.prank(address(renounced));
        renounced.renounceRole(bytes32(0), address(renounced));
        _expectRegistryRevert(
            address(renounced),
            abi.encodeWithSelector(TimelockChecks.MissingTimelockSelfAdmin.selector, address(renounced))
        );
    }

    /// Catches role inputs the deployment cannot work with. The multisig must be a contract other than
    /// the timelock, not a single key behind an EIP-7702 delegation; the guardian, which acts without
    /// the delay, must be set and separate from both; and a placeholder never parses as an address.
    function test_registryRejectsInvalidRoleInputs() public {
        TimelockController timelock = _timelock();
        address delegated = makeAddr("EIP-7702 delegated account");
        vm.etch(delegated, abi.encodePacked(hex"ef0100", multisig));

        address[3] memory badMultisigs = [makeAddr("multisig without code"), delegated, address(timelock)];
        for (uint256 i; i < badMultisigs.length; ++i) {
            _registryEnv(address(timelock));
            vm.setEnv("GOVERNANCE_MULTISIG", vm.toString(badMultisigs[i]));
            vm.expectRevert(
                abi.encodeWithSelector(DeployAdapterRegistry.InvalidInput.selector, bytes32("GOVERNANCE_MULTISIG"))
            );
            registryScript.run();
        }

        address[3] memory badGuardians = [address(0), multisig, address(timelock)];
        for (uint256 i; i < badGuardians.length; ++i) {
            _registryEnv(address(timelock));
            vm.setEnv("ADAPTER_REGISTRY_GUARDIAN", vm.toString(badGuardians[i]));
            vm.expectRevert(
                abi.encodeWithSelector(
                    DeployAdapterRegistry.InvalidInput.selector, bytes32("ADAPTER_REGISTRY_GUARDIAN")
                )
            );
            registryScript.run();
        }

        _registryEnv(address(timelock));
        vm.setEnv("TIMELOCK", "REPLACE_ME");
        vm.expectPartialRevert(CHEATCODE_ERROR);
        registryScript.run();
    }

    /// Catches a pair bound to the wrong factory or callback, an executor and quoter swapped or of the
    /// wrong protocol, a wrong quote mode, a deployment from another signer, and a manifest that
    /// disagrees with the chain or does not list its sources.
    function test_adaptersDeployOnePairPerSourceWithItsBinding() public {
        address[6] memory factories = _factories();
        _adapterEnv(factories);
        uint64 nonce = vm.getNonce(deployer);

        DeployAdapters.DeployedPair[] memory pairs = adaptersScript.run();
        assertEq(pairs.length, 6);
        string memory manifest = _takeFile(_adaptersManifestPath(pairs[0].executor));

        string[6] memory keys = _sourceKeys();
        uint8[6] memory modes = [STATIC, STATIC, SANDBOX_CALL, SANDBOX_CALL, SANDBOX_CALL, SANDBOX_CALL];
        bytes4[6] memory callbacks =
            [bytes4(0), bytes4(0), AGNI_CALLBACK, UNISWAP_V3_CALLBACK, UNISWAP_V3_CALLBACK, FUSIONX_CALLBACK];
        string[6] memory executorNames =
            ["MoeClassicExecutor", "MoeLBExecutor", "V3Executor", "V3Executor", "V3Executor", "V3Executor"];
        string[6] memory quoterNames =
            ["MoeClassicQuoter", "MoeLBQuoter", "V3Quoter", "V3Quoter", "V3Quoter", "V3Quoter"];
        (uint256[6] memory executorSizes, uint256[6] memory quoterSizes) = _referenceCodeSizes(factories, callbacks);

        // Exactly twelve contracts, all created by the deployer during this run.
        assertEq(vm.getNonce(deployer), nonce + 12);
        address[] memory created = new address[](12);
        for (uint256 i; i < 6; ++i) {
            assertEq(pairs[i].source, keys[i]);
            assertEq(pairs[i].factory, factories[i]);
            assertEq(uint8(pairs[i].quoteMode), modes[i]);
            assertEq(pairs[i].callbackSelector, callbacks[i]);
            assertEq(pairs[i].executor.code.length, executorSizes[i]);
            assertEq(pairs[i].quoter.code.length, quoterSizes[i]);
            assertEq(MoeClassicExecutor(pairs[i].executor).FACTORY(), factories[i]);
            assertEq(MoeClassicQuoter(pairs[i].quoter).FACTORY(), factories[i]);
            if (callbacks[i] != bytes4(0)) {
                assertEq(V3Executor(pairs[i].executor).CALLBACK_SELECTOR(), callbacks[i]);
                assertEq(V3Quoter(pairs[i].quoter).CALLBACK_SELECTOR(), callbacks[i]);
            }
            created[2 * i] = pairs[i].executor;
            created[2 * i + 1] = pairs[i].quoter;
        }
        _assertCreatedBy(created, deployer, nonce);

        assertEq(vm.parseJsonUint(manifest, ".chainId"), block.chainid);
        assertEq(vm.parseJsonAddress(manifest, ".deployer"), deployer);
        string[] memory sources = vm.parseJsonStringArray(manifest, ".sources");
        assertEq(sources.length, 6);
        for (uint256 i; i < 6; ++i) {
            assertEq(sources[i], keys[i]);
            string memory key = string.concat(".", keys[i]);
            assertEq(vm.parseJsonAddress(manifest, string.concat(key, ".factory")), factories[i]);
            assertEq(vm.parseJsonAddress(manifest, string.concat(key, ".executor")), pairs[i].executor);
            assertEq(vm.parseJsonAddress(manifest, string.concat(key, ".quoter")), pairs[i].quoter);
            assertEq(vm.parseJsonString(manifest, string.concat(key, ".executorContract")), executorNames[i]);
            assertEq(vm.parseJsonString(manifest, string.concat(key, ".quoterContract")), quoterNames[i]);
            assertEq(vm.parseJsonBytes32(manifest, string.concat(key, ".executorCodehash")), pairs[i].executor.codehash);
            assertEq(vm.parseJsonBytes32(manifest, string.concat(key, ".quoterCodehash")), pairs[i].quoter.codehash);
            assertEq(vm.parseJsonUint(manifest, string.concat(key, ".quoteMode")), modes[i]);
            if (callbacks[i] == bytes4(0)) {
                assertFalse(vm.keyExistsJson(manifest, string.concat(key, ".callbackSelector")));
            } else {
                assertEq(
                    vm.parseJsonBytes(manifest, string.concat(key, ".callbackSelector")), abi.encodePacked(callbacks[i])
                );
            }
        }
    }

    /// Catches deploying against a factory without code or against one factory twice, adjacent or not
    /// (Fluxion's address pasted for Oku, or the first factory reused for the last), either of which
    /// binds a pair to the wrong protocol.
    function test_adaptersRejectBadFactoryInputs() public {
        string[6] memory names = _factoryEnvNames();
        address[6] memory factories = _factories();
        for (uint256 i; i < names.length; ++i) {
            _adapterEnv(factories);
            vm.setEnv(names[i], vm.toString(makeAddr(names[i])));
            vm.expectRevert(abi.encodeWithSelector(DeployAdapters.InvalidInput.selector, bytes32(bytes(names[i]))));
            adaptersScript.run();
        }

        _adapterEnv(factories);
        vm.setEnv("ADAPTER_OKU_FACTORY", vm.toString(factories[3]));
        vm.expectRevert(abi.encodeWithSelector(DeployAdapters.DuplicateFactory.selector, factories[3]));
        adaptersScript.run();

        _adapterEnv(factories);
        vm.setEnv("ADAPTER_FUSIONX_FACTORY", vm.toString(factories[0]));
        vm.expectRevert(abi.encodeWithSelector(DeployAdapters.DuplicateFactory.selector, factories[0]));
        adaptersScript.run();

        _adapterEnv(factories);
        vm.setEnv("ADAPTER_AGNI_FACTORY", "REPLACE_ME");
        vm.expectPartialRevert(CHEATCODE_ERROR);
        adaptersScript.run();
    }

    /// Shows that the two manifests are enough to register every pair through a real timelock, and
    /// catches a quote mode the registry would reject or a registry the timelock cannot govern.
    function test_scriptOutputsSufficeToRegisterEveryPairThroughTheTimelock() public {
        TimelockController timelock = _timelock();
        _registryEnv(address(timelock));
        (AdapterRegistry deployed,) = registryScript.run();
        string memory registryManifest = _takeFile(_registryManifestPath(address(deployed)));
        address registry = vm.parseJsonAddress(registryManifest, ".registry");

        _adapterEnv(_factories());
        DeployAdapters.DeployedPair[] memory pairs = adaptersScript.run();
        string memory manifest = _takeFile(_adaptersManifestPath(pairs[0].executor));

        string[] memory sources = vm.parseJsonStringArray(manifest, ".sources");
        address[] memory targets = new address[](sources.length);
        uint256[] memory values = new uint256[](sources.length);
        bytes[] memory payloads = new bytes[](sources.length);
        for (uint256 i; i < sources.length; ++i) {
            string memory key = string.concat(".", sources[i]);
            targets[i] = registry;
            payloads[i] = abi.encodeCall(
                AdapterRegistry.registerAdapter,
                (
                    vm.parseJsonAddress(manifest, string.concat(key, ".executor")),
                    vm.parseJsonAddress(manifest, string.concat(key, ".quoter")),
                    IAdapterRegistry.QuoteMode(vm.parseJsonUint(manifest, string.concat(key, ".quoteMode"))),
                    uint32(500_000),
                    bytes32(i + 1)
                )
            );
        }
        vm.startPrank(multisig);
        timelock.scheduleBatch(targets, values, payloads, bytes32(0), bytes32("adapter bootstrap"), 48 hours);
        vm.warp(block.timestamp + 48 hours);
        timelock.executeBatch(targets, values, payloads, bytes32(0), bytes32("adapter bootstrap"));
        vm.stopPrank();

        uint8[6] memory modes = [STATIC, STATIC, SANDBOX_CALL, SANDBOX_CALL, SANDBOX_CALL, SANDBOX_CALL];
        assertEq(AdapterRegistry(registry).adapterCount(), 6);
        for (uint256 i; i < 6; ++i) {
            IAdapterRegistry.AdapterEntry memory entry = AdapterRegistry(registry).getAdapter(uint16(i + 1));
            assertEq(entry.executor, pairs[i].executor);
            assertEq(entry.quoter, pairs[i].quoter);
            assertEq(uint8(entry.quoteMode), modes[i]);
            assertTrue(entry.enabled);
        }
    }

    function _timelock() private returns (TimelockController) {
        address[] memory roles = new address[](1);
        roles[0] = multisig;
        return new TimelockController(48 hours, roles, roles, address(0));
    }

    /// @dev Read from the OpenZeppelin contract, the dependency, not from the checks under test.
    function _governanceRoles() private returns (bytes32[3] memory) {
        TimelockController probe = _timelock();
        return [probe.PROPOSER_ROLE(), probe.EXECUTOR_ROLE(), probe.CANCELLER_ROLE()];
    }

    /// @dev Called right before every script run, never from setUp: Foundry runs setUp once per contract
    ///      and reuses its EVM state, but environment variables are process-wide and other suites
    ///      rewrite them in between, for example DEPLOYER_PRIVATE_KEY=0.
    function _pinSigner() private {
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", "");
        vm.setEnv("DEPLOYER_PRIVATE_KEY", vm.toString(DEPLOYER_KEY));
    }

    function _registryEnv(address timelock) private {
        _pinSigner();
        vm.setEnv("TIMELOCK", vm.toString(timelock));
        vm.setEnv("GOVERNANCE_MULTISIG", vm.toString(multisig));
        vm.setEnv("ADAPTER_REGISTRY_GUARDIAN", vm.toString(guardian));
    }

    function _expectRegistryRevert(address timelock, bytes memory reason) private {
        _registryEnv(timelock);
        vm.expectRevert(reason);
        registryScript.run();
    }

    function _sourceKeys() private pure returns (string[6] memory) {
        return ["moeClassic", "moeLB", "agni", "fluxion", "oku", "fusionX"];
    }

    function _factoryEnvNames() private pure returns (string[6] memory) {
        return [
            "ADAPTER_MOE_CLASSIC_FACTORY",
            "ADAPTER_MOE_LB_FACTORY",
            "ADAPTER_AGNI_FACTORY",
            "ADAPTER_FLUXION_FACTORY",
            "ADAPTER_OKU_FACTORY",
            "ADAPTER_FUSIONX_FACTORY"
        ];
    }

    function _factories() private returns (address[6] memory factories) {
        for (uint256 i; i < 6; ++i) {
            factories[i] = address(new FactoryPlaceholder());
        }
    }

    function _adapterEnv(address[6] memory factories) private {
        _pinSigner();
        string[6] memory names = _factoryEnvNames();
        for (uint256 i; i < 6; ++i) {
            vm.setEnv(names[i], vm.toString(factories[i]));
        }
    }

    /// @dev Immutables never change a contract's code size, so a reference deployment of the expected
    ///      type tells the six contract types apart, provided their sizes all differ.
    function _referenceCodeSizes(address[6] memory factories, bytes4[6] memory callbacks)
        private
        returns (uint256[6] memory executorSizes, uint256[6] memory quoterSizes)
    {
        executorSizes[0] = address(new MoeClassicExecutor(factories[0])).code.length;
        quoterSizes[0] = address(new MoeClassicQuoter(factories[0])).code.length;
        executorSizes[1] = address(new MoeLBExecutor(factories[1])).code.length;
        quoterSizes[1] = address(new MoeLBQuoter(factories[1])).code.length;
        for (uint256 i = 2; i < 6; ++i) {
            executorSizes[i] = address(new V3Executor(factories[i], callbacks[i])).code.length;
            quoterSizes[i] = address(new V3Quoter(factories[i], callbacks[i])).code.length;
        }
        uint256[6] memory typeSizes =
            [executorSizes[0], quoterSizes[0], executorSizes[1], quoterSizes[1], executorSizes[2], quoterSizes[2]];
        for (uint256 i; i < typeSizes.length; ++i) {
            for (uint256 j; j < i; ++j) {
                assertTrue(typeSizes[i] != typeSizes[j]);
            }
        }
    }

    function _assertCreatedBy(address[] memory created, address account, uint64 firstNonce) private pure {
        for (uint256 i; i < created.length; ++i) {
            bool found;
            for (uint64 n; n < created.length; ++n) {
                if (created[i] == vm.computeCreateAddress(account, firstNonce + n)) found = true;
            }
            assertTrue(found);
            for (uint256 j; j < i; ++j) {
                assertTrue(created[i] != created[j]);
            }
        }
    }

    /// @dev Reads and deletes a manifest before any assertion, so a failing test leaves no file behind.
    function _takeFile(string memory path) private returns (string memory contents) {
        contents = vm.readFile(path);
        vm.removeFile(path);
    }

    function _registryManifestPath(address registry) private view returns (string memory) {
        return
            string.concat(
                "deployments/adapter-registry-", vm.toString(block.chainid), "-", vm.toString(registry), ".json"
            );
    }

    function _adaptersManifestPath(address firstExecutor) private view returns (string memory) {
        return
            string.concat("deployments/adapters-", vm.toString(block.chainid), "-", vm.toString(firstExecutor), ".json");
    }
}
