// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {AdapterRegistry} from "../../src/adapter/AdapterRegistry.sol";
import {IAdapterRegistry} from "../../src/router/interfaces/IAdapterRegistry.sol";
import {IAdapterRegistryManagement} from "../../src/adapter/interfaces/IAdapterRegistryManagement.sol";
import {
    RegistryV2Fixture,
    WrongRegistryUUIDFixture,
    RegistryImplementationWithoutUUPSFixture
} from "./RegistryUpgradeFixtures.sol";

contract RegistryUpgradeTest is Test {
    AdapterRegistry private implementation;
    AdapterRegistry private registry;
    TimelockController private timelock;
    RegistryV2Fixture private next;
    address private constant GUARDIAN = address(0x1234);
    address private constant OUTSIDER = address(0x5678);
    bytes32 private constant IMPL_SLOT = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);
    bytes32 private constant REVISION = keccak256("upgrade-test");

    function setUp() public {
        address[] memory roles = new address[](1);
        roles[0] = address(this);
        timelock = new TimelockController(48 hours, roles, roles, address(0));
        implementation = new AdapterRegistry();
        registry = AdapterRegistry(
            address(
                new ERC1967Proxy(
                    address(implementation), abi.encodeCall(AdapterRegistry.initialize, (address(timelock), GUARDIAN))
                )
            )
        );
        next = new RegistryV2Fixture();
    }

    function testImplementationExposesUUPSCompatibility() public view {
        assertEq(implementation.proxiableUUID(), IMPL_SLOT);
        assertEq(registry.UPGRADE_INTERFACE_VERSION(), "5.0.0");
    }

    function testImplementationAndProxyInitializationAreLocked() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(address(timelock), OUTSIDER);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        registry.initialize(address(timelock), OUTSIDER);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        next.initializeV2(42);
        assertEq(registry.guardian(), GUARDIAN);
        assertEq(implementation.governance(), address(0));
    }

    function testProxyContextGuards() public {
        vm.expectRevert(UUPSUpgradeable.UUPSUnauthorizedCallContext.selector);
        registry.proxiableUUID();
        vm.prank(address(timelock));
        vm.expectRevert(UUPSUpgradeable.UUPSUnauthorizedCallContext.selector);
        implementation.upgradeToAndCall(address(next), "");
    }

    function testGuardianOutsiderAndTimelockProposerCannotUpgradeDirectly() public {
        address[3] memory callers = [GUARDIAN, OUTSIDER, address(this)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(IAdapterRegistryManagement.Unauthorized.selector);
            registry.upgradeToAndCall(address(next), "");
        }
        assertEq(_implementation(), address(implementation));
    }

    function testRealTimelockUpgradePreservesRolesEntriesAndNextID() public {
        _register(REVISION, 100_000, IAdapterRegistry.QuoteMode.STATIC);
        _register(bytes32(uint256(2)), 200_000, IAdapterRegistry.QuoteMode.SANDBOX_CALL);
        vm.prank(GUARDIAN);
        registry.disableAdapter(1);
        vm.prank(address(timelock));
        registry.setGuardian(OUTSIDER);
        bytes memory first = abi.encode(registry.getAdapter(1));
        bytes memory second = abi.encode(registry.getAdapter(2));
        address proxy = address(registry);
        bytes memory data = _upgradeData(abi.encodeCall(next.initializeV2, (42)));
        bytes32 salt = keccak256("upgrade");
        timelock.schedule(proxy, 0, data, bytes32(0), salt, 48 hours);
        vm.expectRevert();
        timelock.execute(proxy, 0, data, bytes32(0), salt);
        vm.warp(block.timestamp + 48 hours - 1);
        vm.expectRevert();
        timelock.execute(proxy, 0, data, bytes32(0), salt);
        assertEq(_implementation(), address(implementation));
        vm.warp(block.timestamp + 1);
        timelock.execute(proxy, 0, data, bytes32(0), salt);
        assertEq(_implementation(), address(next));
        assertEq(address(registry), proxy);
        assertEq(RegistryV2Fixture(proxy).version(), 2);
        assertEq(RegistryV2Fixture(proxy).migrationMarker(), 42);
        assertEq(registry.governance(), address(timelock));
        assertEq(registry.guardian(), OUTSIDER);
        assertEq(registry.adapterCount(), 2);
        assertEq(abi.encode(registry.getAdapter(1)), first);
        assertEq(abi.encode(registry.getAdapter(2)), second);
        assertEq(_register(REVISION, 300_000, IAdapterRegistry.QuoteMode.STATIC), 3);
        vm.prank(OUTSIDER);
        registry.disableAdapter(3);
        vm.prank(address(timelock));
        registry.enableAdapter(1);
        assertTrue(registry.getAdapter(1).enabled);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        registry.initialize(address(timelock), GUARDIAN);
        vm.prank(address(timelock));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        RegistryV2Fixture(proxy).initializeV2(43);
    }

    function testReducedDelayPreventsUpgradeButGuardianCanDisable() public {
        _register(REVISION, 100_000, IAdapterRegistry.QuoteMode.STATIC);
        bytes memory reduce = abi.encodeCall(timelock.updateDelay, (47 hours));
        timelock.schedule(address(timelock), 0, reduce, bytes32(0), bytes32(0), 48 hours);
        vm.warp(block.timestamp + 48 hours);
        timelock.execute(address(timelock), 0, reduce, bytes32(0), bytes32(0));
        bytes memory data = _upgradeData("");
        timelock.schedule(address(registry), 0, data, bytes32(0), bytes32(0), 47 hours);
        vm.warp(block.timestamp + 47 hours);
        vm.expectRevert(IAdapterRegistryManagement.InvalidGovernance.selector);
        timelock.execute(address(registry), 0, data, bytes32(0), bytes32(0));
        assertEq(_implementation(), address(implementation));
        vm.prank(GUARDIAN);
        registry.disableAdapter(1);
        assertFalse(registry.getAdapter(1).enabled);
    }

    function testIncompatibleImplementationsCannotReplaceRegistry() public {
        address noUUPS = address(new RegistryImplementationWithoutUUPSFixture());
        address wrongUUID = address(new WrongRegistryUUIDFixture());
        address[4] memory invalid = [OUTSIDER, noUUPS, wrongUUID, address(registry)];
        for (uint256 i; i < invalid.length; ++i) {
            vm.startPrank(address(timelock));
            if (i == 0) {
                // Solidity's call-to-non-contract check may revert before OZ's catch block.
                vm.expectRevert();
            } else if (i == 2) {
                vm.expectRevert(
                    abi.encodeWithSelector(UUPSUpgradeable.UUPSUnsupportedProxiableUUID.selector, bytes32(uint256(1)))
                );
            } else {
                vm.expectRevert(abi.encodeWithSelector(ERC1967Utils.ERC1967InvalidImplementation.selector, invalid[i]));
            }
            registry.upgradeToAndCall(invalid[i], "");
            vm.stopPrank();
            assertEq(_implementation(), address(implementation));
        }
    }

    function testRevertingMigrationRollsBackImplementationAndEntries() public {
        _register(REVISION, 100_000, IAdapterRegistry.QuoteMode.STATIC);
        bytes memory original = abi.encode(registry.getAdapter(1));
        bytes memory data = _upgradeData(abi.encodeCall(next.initializeV2, (0)));
        bytes32 salt = keccak256("failing-migration");
        timelock.schedule(address(registry), 0, data, bytes32(0), salt, 48 hours);
        vm.warp(block.timestamp + 48 hours);
        vm.expectRevert(RegistryV2Fixture.MigrationFailed.selector);
        timelock.execute(address(registry), 0, data, bytes32(0), salt);
        assertEq(_implementation(), address(implementation));
        assertEq(abi.encode(registry.getAdapter(1)), original);
        assertFalse(timelock.isOperationDone(timelock.hashOperation(address(registry), 0, data, bytes32(0), salt)));
        vm.prank(address(timelock));
        registry.upgradeToAndCall(address(next), abi.encodeCall(next.initializeV2, (99)));
        assertEq(RegistryV2Fixture(address(registry)).migrationMarker(), 99);
    }

    function testPinnedNamespaceAndEntryStorageLayout() public {
        _register(REVISION, 123_456, IAdapterRegistry.QuoteMode.SANDBOX_CALL);
        uint256 root =
            uint256(keccak256(abi.encode(uint256(keccak256("mantle.aggregator.adapter.registry")) - 1))) & ~uint256(255);
        assertEq(vm.load(address(registry), bytes32(root)), bytes32(uint256(uint160(address(timelock)))));
        assertEq(vm.load(address(registry), bytes32(root + 1)), bytes32(uint256(uint160(GUARDIAN))));
        assertEq(uint256(vm.load(address(registry), bytes32(root + 2))), 1);
        uint256 entrySlot = uint256(keccak256(abi.encode(uint256(1), root + 3)));
        IAdapterRegistry.AdapterEntry memory entry = registry.getAdapter(1);
        assertEq(vm.load(address(registry), bytes32(entrySlot)), bytes32(uint256(uint160(entry.executor))));
        uint256 packed =
            uint256(uint160(entry.quoter)) | (uint256(2) << 160) | (uint256(123_456) << 168) | (uint256(1) << 200);
        assertEq(vm.load(address(registry), bytes32(entrySlot + 1)), bytes32(packed));
        assertEq(vm.load(address(registry), bytes32(entrySlot + 2)), entry.executorCodehash);
        assertEq(vm.load(address(registry), bytes32(entrySlot + 3)), entry.quoterCodehash);
        assertEq(vm.load(address(registry), bytes32(entrySlot + 4)), REVISION);
    }

    function testFuzzEntryIdentitySurvivesUpgrade(uint32 gasLimit, bytes32 revision, bool enabled) public {
        vm.assume(gasLimit > 0 && revision != 0);
        _register(revision, gasLimit, IAdapterRegistry.QuoteMode.SANDBOX_CALL);
        if (!enabled) {
            vm.prank(GUARDIAN);
            registry.disableAdapter(1);
        }
        bytes memory beforeEntry = abi.encode(registry.getAdapter(1));
        vm.prank(address(timelock));
        registry.upgradeToAndCall(address(next), "");
        assertEq(abi.encode(registry.getAdapter(1)), beforeEntry);
        assertEq(_register(REVISION, 1, IAdapterRegistry.QuoteMode.STATIC), 2);
    }

    function _register(bytes32 revision, uint32 gasLimit, IAdapterRegistry.QuoteMode mode) private returns (uint16) {
        vm.prank(address(timelock));
        return registry.registerAdapter(address(implementation), address(next), mode, gasLimit, revision);
    }

    function _implementation() private view returns (address) {
        return address(uint160(uint256(vm.load(address(registry), IMPL_SLOT))));
    }

    function _upgradeData(bytes memory migration) private view returns (bytes memory) {
        return abi.encodeCall(registry.upgradeToAndCall, (address(next), migration));
    }
}
