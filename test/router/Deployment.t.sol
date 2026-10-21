// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {DeployRouter} from "../../script/router/DeployRouter.s.sol";
import {TimelockChecks} from "../../script/libraries/TimelockChecks.sol";
import {AdapterRegistry} from "../../src/adapter/AdapterRegistry.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {FeeProduct} from "../../src/interfaces/RouterTypes.sol";
import {Wrapped, RoleMock} from "../helpers/Mocks.sol";

/// @dev These tests modify process-wide environment variables; run with --threads 1.
contract RouterDeploymentTest is Test {
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    address private constant DEPLOYER = address(0xD3);
    address private constant GUARDIAN = address(0x1001);

    DeployRouter private script;
    TimelockController private timelock;
    AdapterRegistry private registry;
    Wrapped private wrapped;
    address private multisig;
    address private operator;

    function setUp() public {
        vm.setEnv("GOVERNANCE_DELAY_SECONDS", "172800");
        script = new DeployRouter();
        multisig = address(new RoleMock());
        operator = address(new RoleMock());
        address[] memory roles = new address[](1);
        roles[0] = multisig;
        timelock = new TimelockController(48 hours, roles, roles, address(0));
        registry = _registry(address(timelock));
        wrapped = new Wrapped();
    }

    function testDeploysPausedRouterProxyAndDirectImmutableEngine() public {
        _deploymentEnv();
        uint64 nonce = vm.getNonce(DEPLOYER);
        _pinSigner();
        (AggregatorRouter router, RouterEngine engine, TimelockController supplied) = script.run();
        _clearSigner();
        string memory manifest = _takeManifest(address(router));

        // Three CREATEs only: Router implementation, Router proxy, and immutable Engine.
        assertEq(vm.getNonce(DEPLOYER), nonce + 3);
        address routerImpl = vm.computeCreateAddress(DEPLOYER, nonce);
        assertEq(address(router), vm.computeCreateAddress(DEPLOYER, nonce + 1));
        assertEq(address(engine), vm.computeCreateAddress(DEPLOYER, nonce + 2));
        assertEq(vm.load(address(router), IMPLEMENTATION_SLOT), bytes32(uint256(uint160(routerImpl))));
        assertEq(vm.load(address(engine), IMPLEMENTATION_SLOT), bytes32(0));
        assertEq(address(router).codehash, keccak256(type(ERC1967Proxy).runtimeCode));
        assertTrue(address(engine).code.length > 0);
        assertNotEq(address(engine).codehash, keccak256(type(ERC1967Proxy).runtimeCode));
        assertEq(address(supplied), address(timelock));
        assertEq(router.governance(), registry.governance());
        assertEq(router.operator(), operator);
        assertEq(router.guardian(), GUARDIAN);
        assertEq(router.wrappedNative(), address(wrapped));
        assertEq(router.registry(), address(registry));
        assertEq(router.engine(), address(0));
        assertTrue(router.paused());
        assertEq(router.currentFeePolicy(FeeProduct.SPOT), bytes32(0));
        assertEq(engine.executionRevision(), 1);
        assertEq(engine.ROUTER(), address(router));
        assertEq(address(engine.REGISTRY()), address(registry));
        assertEq(engine.MAX_INSTRUCTIONS(), 32);
        assertEq(engine.MAX_JIT_CANDIDATES(), 8);
        assertEq(engine.MAX_MERGE_INPUTS(), 4);
        assertEq(engine.MAX_ROUTE_BYTES(), 65_536);
        assertEq(engine.MAX_QUOTE_GAS(), 2_000_000);
        assertEq(engine.QUOTE_GAS_RESERVE(), 50_000);
        assertEq(timelock.getMinDelay(), 48 hours);

        assertEq(vm.parseJsonUint(manifest, ".chainId"), block.chainid);
        assertEq(vm.parseJsonAddress(manifest, ".deployer"), DEPLOYER);
        assertEq(vm.parseJsonAddress(manifest, ".governanceMultisig"), multisig);
        assertEq(vm.parseJsonAddress(manifest, ".operator"), operator);
        assertEq(vm.parseJsonAddress(manifest, ".guardian"), GUARDIAN);
        assertEq(vm.parseJsonAddress(manifest, ".router"), address(router));
        assertEq(vm.parseJsonAddress(manifest, ".engine"), address(engine));
        assertEq(vm.parseJsonAddress(manifest, ".timelock"), address(timelock));
        assertEq(vm.parseJsonAddress(manifest, ".registry"), address(registry));
        assertEq(vm.parseJsonAddress(manifest, ".wrappedNative"), address(wrapped));
        assertEq(vm.parseJsonAddress(manifest, ".routerImplementation"), routerImpl);
        assertFalse(vm.keyExistsJson(manifest, ".engineImplementation"));
        assertFalse(vm.keyExistsJson(manifest, ".engineImplementationCodehash"));
        assertEq(vm.parseJsonBytes32(manifest, ".routerImplementationCodehash"), routerImpl.codehash);
        assertEq(vm.parseJsonBytes32(manifest, ".engineCodehash"), address(engine).codehash);
        assertEq(
            vm.parseJsonBytes(manifest, ".engineConstructorArguments"),
            abi.encode(
                address(router),
                IAdapterRegistry(address(registry)),
                RouterEngine.Limits(32, 8, 4, 65_536, 2_000_000, 50_000)
            )
        );
        assertEq(vm.parseJsonUint(manifest, ".routeFormatVersion"), engine.FORMAT_VERSION());
        assertEq(vm.parseJsonUint(manifest, ".engineInterfaceVersion"), engine.INTERFACE_VERSION());
        assertFalse(vm.keyExistsJson(manifest, ".scheduleCalldata"));
        assertFalse(vm.keyExistsJson(manifest, ".executeCalldata"));
        assertFalse(vm.keyExistsJson(manifest, ".spotFeePolicy"));
    }

    function testExplicitNonDefaultLimitsMatchEngineAndManifest() public {
        _deploymentEnv();
        vm.setEnv("ROUTER_MAX_INSTRUCTIONS", "48");
        vm.setEnv("ROUTER_MAX_JIT_CANDIDATES", "0");
        vm.setEnv("ROUTER_MAX_MERGE_INPUTS", "5");
        vm.setEnv("ROUTER_MAX_ROUTE_BYTES", "8192");
        vm.setEnv("ROUTER_MAX_QUOTE_GAS", "10000000");
        vm.setEnv("ROUTER_QUOTE_GAS_RESERVE", "90000");
        _pinSigner();
        (AggregatorRouter router, RouterEngine engine,) = script.run();
        _clearSigner();
        string memory manifest = _takeManifest(address(router));
        assertEq(engine.MAX_INSTRUCTIONS(), 48);
        assertEq(engine.MAX_JIT_CANDIDATES(), 0);
        assertEq(engine.MAX_MERGE_INPUTS(), 5);
        assertEq(engine.MAX_ROUTE_BYTES(), 8192);
        assertEq(engine.MAX_QUOTE_GAS(), 10_000_000);
        assertEq(engine.QUOTE_GAS_RESERVE(), 90_000);
        assertEq(
            vm.parseJsonBytes(manifest, ".engineConstructorArguments"),
            abi.encode(
                address(router),
                IAdapterRegistry(address(registry)),
                RouterEngine.Limits(48, 0, 5, 8192, 10_000_000, 90_000)
            )
        );
    }

    function testMaximumMergeLimitMatchesEngineAndManifest() public {
        _deploymentEnv();
        vm.setEnv("ROUTER_MAX_MERGE_INPUTS", "255");
        _pinSigner();
        (AggregatorRouter router, RouterEngine engine,) = script.run();
        _clearSigner();
        string memory manifest = _takeManifest(address(router));
        assertEq(engine.MAX_MERGE_INPUTS(), type(uint8).max);
        assertEq(
            vm.parseJsonBytes(manifest, ".engineConstructorArguments"),
            abi.encode(
                address(router),
                IAdapterRegistry(address(registry)),
                RouterEngine.Limits(32, 8, type(uint8).max, 65_536, 2_000_000, 50_000)
            )
        );
    }

    function testRejectsEmptyAndMalformedResourceLimitsBeforeBroadcast() public {
        string[6] memory fields = [
            "ROUTER_MAX_INSTRUCTIONS",
            "ROUTER_MAX_JIT_CANDIDATES",
            "ROUTER_MAX_MERGE_INPUTS",
            "ROUTER_MAX_ROUTE_BYTES",
            "ROUTER_MAX_QUOTE_GAS",
            "ROUTER_QUOTE_GAS_RESERVE"
        ];
        string[2] memory values = ["", "REPLACE_ME"];
        for (uint256 i; i < fields.length; ++i) {
            for (uint256 j; j < values.length; ++j) {
                _deploymentEnv();
                vm.setEnv(fields[i], values[j]);
                uint64 nonce = vm.getNonce(DEPLOYER);
                _pinSigner();
                vm.expectRevert();
                script.run();
                _clearSigner();
                assertEq(vm.getNonce(DEPLOYER), nonce, "invalid limits must not deploy any contract");
            }
        }
    }

    function testRejectsOutOfRangeResourceLimitsBeforeBroadcast() public {
        string[6] memory fields = [
            "ROUTER_MAX_INSTRUCTIONS",
            "ROUTER_MAX_JIT_CANDIDATES",
            "ROUTER_MAX_MERGE_INPUTS",
            "ROUTER_MAX_ROUTE_BYTES",
            "ROUTER_MAX_QUOTE_GAS",
            "ROUTER_QUOTE_GAS_RESERVE"
        ];
        uint256[6] memory maximums = [
            uint256(type(uint16).max),
            uint256(type(uint8).max),
            uint256(type(uint8).max),
            uint256(type(uint32).max),
            uint256(type(uint32).max),
            uint256(type(uint32).max)
        ];
        uint256[6] memory minimums = [uint256(1), 0, 2, 64, 1, 30_000];
        for (uint256 i; i < fields.length; ++i) {
            _deploymentEnv();
            vm.setEnv(fields[i], vm.toString(maximums[i] + 1));
            _expectFailure(abi.encodeWithSelector(DeployRouter.InvalidInput.selector, bytes32(bytes(fields[i]))));
            if (minimums[i] == 0) continue;
            vm.setEnv(fields[i], vm.toString(minimums[i] - 1));
            _expectFailure(abi.encodeWithSelector(DeployRouter.InvalidInput.selector, bytes32(bytes(fields[i]))));
        }
    }

    function testExistingTimelockCanBindEngineOnlyAfterDelay() public {
        _deploymentEnv();
        _pinSigner();
        (AggregatorRouter router, RouterEngine engine,) = script.run();
        _clearSigner();
        _takeManifest(address(router));
        bytes memory payload = abi.encodeCall(router.setEngine, (address(engine)));
        bytes32 salt = keccak256("test binding");
        vm.prank(multisig);
        timelock.schedule(address(router), 0, payload, bytes32(0), salt, 48 hours);
        bytes32 id = timelock.hashOperation(address(router), 0, payload, bytes32(0), salt);
        vm.expectPartialRevert(TimelockController.TimelockUnexpectedOperationState.selector);
        vm.prank(multisig);
        timelock.execute(address(router), 0, payload, bytes32(0), salt);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(multisig);
        timelock.execute(address(router), 0, payload, bytes32(0), salt);
        assertTrue(timelock.isOperationDone(id));
        assertEq(router.engine(), address(engine));
        assertTrue(router.paused());
    }

    function testRejectsDifferentRegistryGovernanceBeforeBroadcast() public {
        _deploymentEnv();
        address[] memory roles = new address[](1);
        roles[0] = multisig;
        TimelockController other = new TimelockController(48 hours, roles, roles, address(0));
        AdapterRegistry otherRegistry = _registry(address(other));
        vm.setEnv("ADAPTER_REGISTRY", vm.toString(address(otherRegistry)));
        _expectFailure(
            abi.encodeWithSelector(
                DeployRouter.RegistryGovernanceMismatch.selector,
                address(otherRegistry),
                address(timelock),
                address(other)
            )
        );
    }

    function testRejectsDependenciesWithoutCodeBeforeBroadcast() public {
        _deploymentEnv();
        vm.setEnv("ADAPTER_REGISTRY", vm.toString(address(0xBAD)));
        _expectFailure(abi.encodeWithSelector(DeployRouter.InvalidInput.selector, bytes32("ADAPTER_REGISTRY")));
        vm.setEnv("ADAPTER_REGISTRY", vm.toString(address(registry)));
        vm.setEnv("WRAPPED_NATIVE", vm.toString(address(0xBAD)));
        _expectFailure(abi.encodeWithSelector(DeployRouter.InvalidInput.selector, bytes32("WRAPPED_NATIVE")));
    }

    function testRejectsRegistryWithoutGovernanceGetterBeforeBroadcast() public {
        _deploymentEnv();
        vm.setEnv("ADAPTER_REGISTRY", vm.toString(operator));
        uint64 nonce = vm.getNonce(DEPLOYER);
        _pinSigner();
        vm.expectRevert();
        script.run();
        _clearSigner();
        assertEq(vm.getNonce(DEPLOYER), nonce);
    }

    function testRejectsMissingOrUnreviewedTimelockBeforeBroadcast() public {
        _deploymentEnv();
        vm.setEnv("TIMELOCK", vm.toString(address(0xBAD)));
        _expectFailure(abi.encodeWithSelector(TimelockChecks.TimelockWithoutCode.selector, address(0xBAD)));
        vm.setEnv("TIMELOCK", vm.toString(operator));
        // Operator is a contract but not the reviewed governance contract.
        vm.setEnv("OPERATOR_MULTISIG", vm.toString(address(new RoleMock())));
        _expectFailure(
            abi.encodeWithSelector(
                TimelockChecks.TimelockCodeMismatch.selector, operator, address(timelock).codehash, operator.codehash
            )
        );
    }

    function testRejectsWrongDelayAndOpenExecutionBeforeBroadcast() public {
        _deploymentEnv();
        vm.prank(address(timelock));
        timelock.updateDelay(72 hours);
        _expectFailure(
            abi.encodeWithSelector(TimelockChecks.TimelockDelayMismatch.selector, address(timelock), uint256(72 hours))
        );
        vm.prank(address(timelock));
        timelock.updateDelay(48 hours);
        bytes32 executorRole = timelock.EXECUTOR_ROLE();
        vm.prank(address(timelock));
        timelock.grantRole(executorRole, address(0));
        _expectFailure(abi.encodeWithSelector(TimelockChecks.OpenTimelockRole.selector, executorRole));
    }

    function testRejectsGovernanceRolesHeldByDeployerOperatorOrGuardian() public {
        _deploymentEnv();
        address[3] memory outsiders = [DEPLOYER, operator, GUARDIAN];
        bytes32[4] memory roles = [
            timelock.DEFAULT_ADMIN_ROLE(), timelock.PROPOSER_ROLE(), timelock.EXECUTOR_ROLE(), timelock.CANCELLER_ROLE()
        ];
        for (uint256 a; a < outsiders.length; ++a) {
            for (uint256 r; r < roles.length; ++r) {
                vm.prank(address(timelock));
                timelock.grantRole(roles[r], outsiders[a]);
                _expectFailure(
                    abi.encodeWithSelector(TimelockChecks.UnexpectedTimelockRole.selector, roles[r], outsiders[a])
                );
                vm.prank(address(timelock));
                timelock.revokeRole(roles[r], outsiders[a]);
            }
        }
    }

    function testRejectsInvalidRoleInputsBeforeBroadcast() public {
        _deploymentEnv();
        address delegated = makeAddr("delegated account");
        vm.etch(delegated, abi.encodePacked(hex"ef0100", multisig));
        address[3] memory invalid = [address(0xBAD), delegated, address(timelock)];
        for (uint256 i; i < invalid.length; ++i) {
            vm.setEnv("GOVERNANCE_MULTISIG", vm.toString(invalid[i]));
            _expectFailure(abi.encodeWithSelector(DeployRouter.InvalidInput.selector, bytes32("GOVERNANCE_MULTISIG")));
            vm.setEnv("GOVERNANCE_MULTISIG", vm.toString(multisig));
            vm.setEnv("OPERATOR_MULTISIG", vm.toString(invalid[i]));
            _expectFailure(abi.encodeWithSelector(DeployRouter.InvalidInput.selector, bytes32("OPERATOR_MULTISIG")));
            vm.setEnv("OPERATOR_MULTISIG", vm.toString(operator));
        }
        address[2] memory invalidGuardians = [address(0), address(timelock)];
        for (uint256 i; i < invalidGuardians.length; ++i) {
            vm.setEnv("GUARDIAN", vm.toString(invalidGuardians[i]));
            _expectFailure(abi.encodeWithSelector(DeployRouter.InvalidInput.selector, bytes32("GUARDIAN")));
        }
    }

    function _registry(address governance) private returns (AdapterRegistry) {
        return AdapterRegistry(
            address(
                new ERC1967Proxy(
                    address(new AdapterRegistry()), abi.encodeCall(AdapterRegistry.initialize, (governance, GUARDIAN))
                )
            )
        );
    }

    function _expectFailure(bytes memory reason) private {
        uint64 nonce = vm.getNonce(DEPLOYER);
        _pinSigner();
        vm.expectRevert(reason);
        script.run();
        _clearSigner();
        assertEq(vm.getNonce(DEPLOYER), nonce, "validation must precede broadcast");
    }

    function _deploymentEnv() private {
        vm.setEnv("TIMELOCK", vm.toString(address(timelock)));
        vm.setEnv("GOVERNANCE_MULTISIG", vm.toString(multisig));
        vm.setEnv("OPERATOR_MULTISIG", vm.toString(operator));
        vm.setEnv("GUARDIAN", vm.toString(GUARDIAN));
        vm.setEnv("ADAPTER_REGISTRY", vm.toString(address(registry)));
        vm.setEnv("WRAPPED_NATIVE", vm.toString(address(wrapped)));
        // Fees belong to the later bootstrap step, so deployment must not parse this input.
        vm.setEnv("FEE_RECIPIENT", "REPLACE_ME");
        vm.setEnv("ROUTER_MAX_INSTRUCTIONS", "32");
        vm.setEnv("ROUTER_MAX_JIT_CANDIDATES", "8");
        vm.setEnv("ROUTER_MAX_MERGE_INPUTS", "4");
        vm.setEnv("ROUTER_MAX_ROUTE_BYTES", "65536");
        vm.setEnv("ROUTER_MAX_QUOTE_GAS", "2000000");
        vm.setEnv("ROUTER_QUOTE_GAS_RESERVE", "50000");
    }

    function _pinSigner() private {
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.setEnv("BROADCAST_SENDER", vm.toString(DEPLOYER));
    }

    function _clearSigner() private {
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", vm.toString(address(0)));
    }

    function _takeManifest(address router) private returns (string memory manifest) {
        string memory path =
            string.concat("deployments/router-", vm.toString(block.chainid), "-", vm.toString(router), ".json");
        manifest = vm.readFile(path);
        vm.removeFile(path);
    }
}
