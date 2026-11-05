// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {DeployEngine} from "../../script/router/DeployEngine.s.sol";
import {AdapterRegistry} from "../../src/adapter/AdapterRegistry.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {RouterGovernance} from "../../src/router/RouterGovernance.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {Wrapped, RoleMock} from "../helpers/Mocks.sol";

/// @dev These tests modify process-wide environment variables; run with --threads 1.
contract DeployEngineTest is Test {
    address private constant DEPLOYER = address(0xD3);
    address private constant GUARDIAN = address(0x1001);

    DeployEngine private script;
    TimelockController private timelock;
    AdapterRegistry private registry;
    AggregatorRouter private router;

    function setUp() public {
        script = new DeployEngine();
        address multisig = address(new RoleMock());
        address[] memory roles = new address[](1);
        roles[0] = multisig;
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
    }

    function testDeploysUnactivatedEngineBoundToRouterAndItsRegistry() public {
        _env();
        vm.setEnv("ROUTER_MAX_QUOTE_GAS", "20000000");
        uint64 nonce = vm.getNonce(DEPLOYER);
        RouterEngine engine = _run();
        string memory manifest = _takeManifest(address(engine));

        // One CREATE, and the Router is left exactly as it was.
        assertEq(vm.getNonce(DEPLOYER), nonce + 1);
        assertEq(address(engine), vm.computeCreateAddress(DEPLOYER, nonce));
        assertEq(engine.ROUTER(), address(router));
        assertEq(address(engine.REGISTRY()), address(registry));
        assertEq(engine.MAX_INSTRUCTIONS(), 32);
        assertEq(engine.MAX_JIT_CANDIDATES(), 8);
        assertEq(engine.MAX_MERGE_INPUTS(), 4);
        assertEq(engine.MAX_ROUTE_BYTES(), 65_536);
        assertEq(engine.MAX_QUOTE_GAS(), 20_000_000);
        assertEq(engine.QUOTE_GAS_RESERVE(), 50_000);
        assertEq(router.engine(), address(0));
        assertTrue(router.paused());

        assertEq(vm.parseJsonAddress(manifest, ".engine"), address(engine));
        assertEq(vm.parseJsonAddress(manifest, ".router"), address(router));
        assertEq(vm.parseJsonAddress(manifest, ".registry"), address(registry));
        assertEq(vm.parseJsonAddress(manifest, ".previousEngine"), address(0));
        assertEq(vm.parseJsonAddress(manifest, ".deployer"), DEPLOYER);
        assertEq(vm.parseJsonBytes32(manifest, ".engineCodehash"), address(engine).codehash);
        assertEq(
            vm.parseJsonBytes(manifest, ".engineConstructorArguments"),
            abi.encode(
                address(router),
                IAdapterRegistry(address(registry)),
                RouterEngine.Limits(32, 8, 4, 65_536, 20_000_000, 50_000)
            )
        );
        assertEq(vm.parseJsonUint(manifest, ".maxQuoteGas"), 20_000_000);
        assertEq(vm.parseJsonUint(manifest, ".routeFormatVersion"), engine.FORMAT_VERSION());
    }

    /// The replacement path end to end: deploy, then the timelock switches while paused and
    /// every prepared call bound to the previous execution version becomes invalid.
    function testReplacementActivatesOnlyWhilePausedAndChangesExecutionVersion() public {
        _env();
        RouterEngine first = _run();
        _takeManifest(address(first));
        vm.prank(address(timelock));
        router.setEngine(address(first));
        bytes32 versionBefore = router.executionVersion();
        assertNotEq(versionBefore, bytes32(0));

        RouterEngine second = _run();
        string memory manifest = _takeManifest(address(second));
        assertEq(vm.parseJsonAddress(manifest, ".previousEngine"), address(first));
        assertEq(vm.parseJsonBytes32(manifest, ".routerExecutionVersionBefore"), versionBefore);
        assertTrue(vm.parseJsonBool(manifest, ".routerPausedAtDeployment"));
        assertNotEq(address(second), address(first));

        vm.prank(router.operator());
        router.setPaused(false);
        vm.expectRevert(RouterGovernance.UpgradeRequiresPause.selector);
        vm.prank(address(timelock));
        router.setEngine(address(second));

        vm.prank(GUARDIAN);
        router.setPaused(true);
        vm.prank(address(timelock));
        router.setEngine(address(second));
        assertEq(router.engine(), address(second));
        assertNotEq(router.executionVersion(), versionBefore);
    }

    function testRejectsRouterWithoutCodeBeforeBroadcast() public {
        _env();
        vm.setEnv("ROUTER_ADDRESS", vm.toString(makeAddr("not a router")));
        _expectFailure(abi.encodeWithSelector(DeployEngine.InvalidInput.selector, bytes32("ROUTER_ADDRESS")));
    }

    function testRejectsOutOfRangeLimitsBeforeBroadcast() public {
        string[6] memory fields = [
            "ROUTER_MAX_INSTRUCTIONS",
            "ROUTER_MAX_JIT_CANDIDATES",
            "ROUTER_MAX_MERGE_INPUTS",
            "ROUTER_MAX_ROUTE_BYTES",
            "ROUTER_MAX_QUOTE_GAS",
            "ROUTER_QUOTE_GAS_RESERVE"
        ];
        string[6] memory invalid = ["0", "256", "1", "63", "0", "29999"];
        for (uint256 i; i < fields.length; ++i) {
            _env();
            vm.setEnv(fields[i], invalid[i]);
            _expectFailure(abi.encodeWithSelector(DeployEngine.InvalidInput.selector, bytes32(bytes(fields[i]))));
        }
    }

    function _env() private {
        vm.setEnv("ROUTER_ADDRESS", vm.toString(address(router)));
        vm.setEnv("ROUTER_MAX_INSTRUCTIONS", "32");
        vm.setEnv("ROUTER_MAX_JIT_CANDIDATES", "8");
        vm.setEnv("ROUTER_MAX_MERGE_INPUTS", "4");
        vm.setEnv("ROUTER_MAX_ROUTE_BYTES", "65536");
        vm.setEnv("ROUTER_MAX_QUOTE_GAS", "2000000");
        vm.setEnv("ROUTER_QUOTE_GAS_RESERVE", "50000");
    }

    function _run() private returns (RouterEngine engine) {
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.setEnv("BROADCAST_SENDER", vm.toString(DEPLOYER));
        engine = script.run();
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", vm.toString(address(0)));
    }

    function _expectFailure(bytes memory reason) private {
        uint64 nonce = vm.getNonce(DEPLOYER);
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.setEnv("BROADCAST_SENDER", vm.toString(DEPLOYER));
        vm.expectRevert(reason);
        script.run();
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", vm.toString(address(0)));
        assertEq(vm.getNonce(DEPLOYER), nonce, "validation must precede broadcast");
    }

    function _takeManifest(address engine) private returns (string memory manifest) {
        string memory path =
            string.concat("deployments/engine-", vm.toString(block.chainid), "-", vm.toString(engine), ".json");
        manifest = vm.readFile(path);
        vm.removeFile(path);
    }
}
