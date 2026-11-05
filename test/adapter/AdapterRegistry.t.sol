// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {AdapterRegistry} from "../../src/adapter/AdapterRegistry.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";
import {IAdapterRegistryManagement} from "../../src/adapter/interfaces/IAdapterRegistryManagement.sol";

contract RegistryCodeFixture {
    function version() external pure returns (uint256) {
        return 1;
    }
}

contract AdapterRegistryTest is Test {
    using stdStorage for StdStorage;

    AdapterRegistry internal registry;
    TimelockController internal timelock;
    address internal guardian = address(0x1234);
    address internal outsider = address(0x5678);
    AdapterRegistry internal implementation;
    address internal executor;
    address internal quoter;
    bytes32 internal constant REVISION = keccak256("registry-test-v1");

    function setUp() public {
        timelock = _timelock(48 hours);
        implementation = new AdapterRegistry();
        registry = _proxy(address(timelock), guardian);
        executor = address(new RegistryCodeFixture());
        quoter = address(new RegistryCodeFixture());
    }

    function testInitializerBindsGovernanceAndGuardian() public view {
        assertEq(registry.governance(), address(timelock));
        assertEq(registry.guardian(), guardian);
        assertEq(registry.MIN_GOVERNANCE_DELAY(), 48 hours);
        assertEq(registry.adapterCount(), 0);
    }

    function testInitializerRejectsMissingGovernanceCode() public {
        vm.expectRevert(IAdapterRegistryManagement.InvalidGovernance.selector);
        _proxy(address(0), guardian);
        vm.expectRevert(IAdapterRegistryManagement.InvalidGovernance.selector);
        _proxy(outsider, guardian);
    }

    function testInitializerRejectsZeroDelayAndZeroGuardian() public {
        TimelockController shortDelay = _timelock(0);
        vm.expectRevert(IAdapterRegistryManagement.InvalidGovernance.selector);
        _proxy(address(shortDelay), guardian);
        vm.expectRevert(IAdapterRegistryManagement.InvalidGuardian.selector);
        _proxy(address(timelock), address(0));
    }

    function testRegistrationRequiresActualTimelockDelay() public {
        bytes memory data = _registrationData();
        bytes32 salt = keccak256("first-registration");
        timelock.schedule(address(registry), 0, data, bytes32(0), salt, 48 hours);
        vm.expectRevert();
        timelock.execute(address(registry), 0, data, bytes32(0), salt);
        vm.warp(block.timestamp + 48 hours - 1);
        vm.expectRevert();
        timelock.execute(address(registry), 0, data, bytes32(0), salt);
        vm.warp(block.timestamp + 1);
        vm.expectEmit(true, true, true, true, address(registry));
        emit IAdapterRegistryManagement.AdapterRegistered(
            1,
            executor,
            quoter,
            IAdapterRegistry.QuoteMode.STATIC,
            100_000,
            executor.codehash,
            quoter.codehash,
            REVISION
        );
        timelock.execute(address(registry), 0, data, bytes32(0), salt);
        assertEq(registry.adapterCount(), 1);
        assertEq(registry.getAdapter(1).executor, executor);
    }

    function testRecordsAreAppendOnlyAcrossDisableAndRegister() public {
        uint16 first = _register();
        IAdapterRegistry.AdapterEntry memory original = registry.getAdapter(first);
        vm.prank(guardian);
        registry.disableAdapter(first);
        uint16 second = _register();
        assertEq(first, 1);
        assertEq(second, 2);
        assertEq(registry.adapterCount(), 2);
        assertFalse(registry.getAdapter(first).enabled);
        assertTrue(registry.getAdapter(second).enabled);
        original.enabled = false;
        assertEq(abi.encode(registry.getAdapter(first)), abi.encode(original));
        vm.prank(address(timelock));
        registry.enableAdapter(first);
        original.enabled = true;
        assertEq(abi.encode(registry.getAdapter(first)), abi.encode(original));
    }

    function testRuntimeCodehashesAreCapturedAtRegistration() public {
        vm.etch(executor, hex"600160005260206000f3");
        vm.etch(quoter, hex"600260005260206000f3");
        uint16 id = _register();
        IAdapterRegistry.AdapterEntry memory entry = registry.getAdapter(id);
        assertEq(entry.executorCodehash, executor.codehash);
        assertEq(entry.quoterCodehash, quoter.codehash);
        assertNotEq(entry.executorCodehash, entry.quoterCodehash);
        vm.etch(executor, hex"600360005260206000f3");
        vm.etch(quoter, hex"600460005260206000f3");
        assertEq(abi.encode(registry.getAdapter(id)), abi.encode(entry));
    }

    function testGuardianDisablesAndGovernanceRestoresAfterDelay() public {
        uint16 id = _register();
        vm.expectEmit(true, false, false, true, address(registry));
        emit IAdapterRegistryManagement.AdapterEnabled(id, false);
        vm.prank(guardian);
        registry.disableAdapter(id);
        assertFalse(registry.getAdapter(id).enabled);
        _execute(address(registry), abi.encodeCall(registry.enableAdapter, (id)), keccak256("restore"));
        assertTrue(registry.getAdapter(id).enabled);
        _execute(address(registry), abi.encodeCall(registry.disableAdapter, (id)), keccak256("disable"));
        assertFalse(registry.getAdapter(id).enabled);
    }

    function testGuardianCannotRegisterRestoreOrRotateGuardian() public {
        uint16 id = _register();
        vm.startPrank(guardian);
        registry.disableAdapter(id);
        vm.expectRevert(IAdapterRegistryManagement.Unauthorized.selector);
        registry.enableAdapter(id);
        vm.expectRevert(IAdapterRegistryManagement.Unauthorized.selector);
        registry.registerAdapter(executor, quoter, IAdapterRegistry.QuoteMode.STATIC, 1, REVISION);
        vm.expectRevert(IAdapterRegistryManagement.Unauthorized.selector);
        registry.setGuardian(outsider);
        vm.stopPrank();
    }

    function testOutsiderCannotManageRegistry() public {
        uint16 id = _register();
        vm.startPrank(outsider);
        vm.expectRevert(IAdapterRegistryManagement.Unauthorized.selector);
        registry.disableAdapter(id);
        vm.expectRevert(IAdapterRegistryManagement.Unauthorized.selector);
        registry.enableAdapter(id);
        vm.expectRevert(IAdapterRegistryManagement.Unauthorized.selector);
        registry.registerAdapter(executor, quoter, IAdapterRegistry.QuoteMode.STATIC, 1, REVISION);
        vm.expectRevert(IAdapterRegistryManagement.Unauthorized.selector);
        registry.setGuardian(outsider);
        vm.stopPrank();
    }

    function testGuardianRotationRevokesOldGuardian() public {
        uint16 id = _register();
        bytes memory data = abi.encodeCall(registry.setGuardian, (outsider));
        bytes32 salt = keccak256("guardian");
        timelock.schedule(address(registry), 0, data, bytes32(0), salt, 48 hours);
        vm.warp(block.timestamp + 48 hours);
        vm.expectEmit(true, true, false, true, address(registry));
        emit IAdapterRegistryManagement.GuardianChanged(guardian, outsider);
        timelock.execute(address(registry), 0, data, bytes32(0), salt);
        assertEq(registry.guardian(), outsider);
        vm.prank(guardian);
        vm.expectRevert(IAdapterRegistryManagement.Unauthorized.selector);
        registry.disableAdapter(id);
        vm.prank(outsider);
        registry.disableAdapter(id);
        assertFalse(registry.getAdapter(id).enabled);
    }

    function testSetGuardianRejectsZero() public {
        vm.prank(address(timelock));
        vm.expectRevert(IAdapterRegistryManagement.InvalidGuardian.selector);
        registry.setGuardian(address(0));
        assertEq(registry.guardian(), guardian);
    }

    function testReducedTimelockDelayBlocksEveryGovernanceAction() public {
        uint16 id = _register();
        _execute(address(timelock), abi.encodeCall(timelock.updateDelay, (47 hours)), keccak256("reduce-delay"));
        vm.startPrank(address(timelock));
        vm.expectRevert(IAdapterRegistryManagement.InvalidGovernance.selector);
        registry.registerAdapter(executor, quoter, IAdapterRegistry.QuoteMode.STATIC, 1, REVISION);
        vm.expectRevert(IAdapterRegistryManagement.InvalidGovernance.selector);
        registry.enableAdapter(id);
        vm.expectRevert(IAdapterRegistryManagement.InvalidGovernance.selector);
        registry.disableAdapter(id);
        vm.expectRevert(IAdapterRegistryManagement.InvalidGovernance.selector);
        registry.setGuardian(outsider);
        vm.stopPrank();
        vm.prank(guardian);
        registry.disableAdapter(id);
        assertFalse(registry.getAdapter(id).enabled);
    }

    function testValidGovernanceDisableUsesGovernanceBranchAndKeepsEntry() public {
        uint16 id = _register();
        vm.prank(address(timelock));
        registry.disableAdapter(id);
        IAdapterRegistry.AdapterEntry memory entry = registry.getAdapter(id);
        assertFalse(entry.enabled);
        assertEq(entry.executor, executor);
        assertEq(entry.quoter, quoter);
        assertEq(registry.adapterCount(), 1);
        vm.prank(address(timelock));
        registry.enableAdapter(id);
        assertTrue(registry.getAdapter(id).enabled);
    }

    function testMissingEntriesRevertOnReadAndAvailabilityChanges() public {
        vm.expectRevert(abi.encodeWithSelector(IAdapterRegistryManagement.AdapterNotFound.selector, uint16(0)));
        registry.getAdapter(0);
        vm.expectRevert(abi.encodeWithSelector(IAdapterRegistryManagement.AdapterNotFound.selector, uint16(1)));
        registry.getAdapter(1);
        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSelector(IAdapterRegistryManagement.AdapterNotFound.selector, uint16(1)));
        registry.disableAdapter(1);
        vm.prank(address(timelock));
        vm.expectRevert(abi.encodeWithSelector(IAdapterRegistryManagement.AdapterNotFound.selector, uint16(1)));
        registry.enableAdapter(1);
    }

    function testRegistrationRejectsCodeLessAddresses() public {
        vm.startPrank(address(timelock));
        vm.expectRevert(IAdapterRegistryManagement.InvalidExecutor.selector);
        registry.registerAdapter(address(0), quoter, IAdapterRegistry.QuoteMode.STATIC, 1, REVISION);
        vm.expectRevert(IAdapterRegistryManagement.InvalidExecutor.selector);
        registry.registerAdapter(outsider, quoter, IAdapterRegistry.QuoteMode.STATIC, 1, REVISION);
        vm.expectRevert(IAdapterRegistryManagement.InvalidQuoter.selector);
        registry.registerAdapter(executor, address(0), IAdapterRegistry.QuoteMode.STATIC, 1, REVISION);
        vm.expectRevert(IAdapterRegistryManagement.InvalidQuoter.selector);
        registry.registerAdapter(executor, outsider, IAdapterRegistry.QuoteMode.STATIC, 1, REVISION);
        vm.stopPrank();
        assertEq(registry.adapterCount(), 0);
    }

    /// An EIP-7702 delegated account has code, but its code hash covers only the 23-byte designator, not the code that a
    /// delegatecall runs, which can be deployed later at the delegation target. Such an account cannot be admitted.
    function testRegistrationRejectsEip7702DelegatedAccounts() public {
        address delegated = address(0x7702);
        vm.etch(delegated, abi.encodePacked(hex"ef0100", executor));
        assertEq(delegated.code.length, 23);
        vm.startPrank(address(timelock));
        vm.expectRevert(IAdapterRegistryManagement.InvalidExecutor.selector);
        registry.registerAdapter(delegated, quoter, IAdapterRegistry.QuoteMode.STATIC, 1, REVISION);
        vm.expectRevert(IAdapterRegistryManagement.InvalidQuoter.selector);
        registry.registerAdapter(executor, delegated, IAdapterRegistry.QuoteMode.STATIC, 1, REVISION);
        vm.stopPrank();
        assertEq(registry.adapterCount(), 0);
        // Ordinary 23-byte contracts that do not start with the designator prefix remain admissible.
        address plain = address(0x2323);
        vm.etch(plain, abi.encodePacked(hex"60006000f3", bytes18(0)));
        vm.prank(address(timelock));
        assertEq(registry.registerAdapter(plain, quoter, IAdapterRegistry.QuoteMode.STATIC, 1, REVISION), 1);
    }

    function testRegistrationRejectsNoneZeroGasAndZeroRevision() public {
        vm.startPrank(address(timelock));
        vm.expectRevert(IAdapterRegistryManagement.InvalidQuoteMode.selector);
        registry.registerAdapter(executor, quoter, IAdapterRegistry.QuoteMode.NONE, 1, REVISION);
        vm.expectRevert(IAdapterRegistryManagement.InvalidQuoteGasLimit.selector);
        registry.registerAdapter(executor, quoter, IAdapterRegistry.QuoteMode.STATIC, 0, REVISION);
        vm.expectRevert(IAdapterRegistryManagement.InvalidRevision.selector);
        registry.registerAdapter(executor, quoter, IAdapterRegistry.QuoteMode.STATIC, 1, bytes32(0));
        vm.stopPrank();
        assertEq(registry.adapterCount(), 0);
        assertEq(_register(), 1);
    }

    function testLastIdRegistersThenExhaustionCannotWrapOrOverwrite() public {
        uint16 first = _register();
        bytes memory original = abi.encode(registry.getAdapter(first));
        uint256 countSlot = stdstore.target(address(registry)).sig("adapterCount()").find();
        vm.store(address(registry), bytes32(countSlot), bytes32(uint256(type(uint16).max - 1)));
        assertEq(_register(), type(uint16).max);
        assertTrue(registry.getAdapter(type(uint16).max).enabled);
        vm.prank(address(timelock));
        vm.expectRevert(IAdapterRegistryManagement.AdapterIdExhausted.selector);
        registry.registerAdapter(executor, quoter, IAdapterRegistry.QuoteMode.STATIC, 1, REVISION);
        assertEq(registry.adapterCount(), type(uint16).max);
        assertEq(abi.encode(registry.getAdapter(first)), original);
        vm.expectRevert(abi.encodeWithSelector(IAdapterRegistryManagement.AdapterNotFound.selector, uint16(0)));
        registry.getAdapter(0);
    }

    function testFuzzRegistrationPreservesFields(uint32 gasLimit, bytes32 revision, bool sandbox) public {
        vm.assume(gasLimit != 0 && revision != bytes32(0));
        IAdapterRegistry.QuoteMode mode =
            sandbox ? IAdapterRegistry.QuoteMode.SANDBOX_CALL : IAdapterRegistry.QuoteMode.STATIC;
        vm.prank(address(timelock));
        uint16 id = registry.registerAdapter(executor, quoter, mode, gasLimit, revision);
        IAdapterRegistry.AdapterEntry memory entry = registry.getAdapter(id);
        assertEq(id, 1);
        assertEq(entry.executor, executor);
        assertEq(entry.quoter, quoter);
        assertEq(uint8(entry.quoteMode), uint8(mode));
        assertEq(entry.quoteGasLimit, gasLimit);
        assertEq(entry.revision, revision);
        assertTrue(entry.enabled);
        assertEq(entry.executorCodehash, executor.codehash);
        assertEq(entry.quoterCodehash, quoter.codehash);
    }

    function _proxy(address governor, address guardian_) internal returns (AdapterRegistry) {
        return AdapterRegistry(
            address(
                new ERC1967Proxy(
                    address(implementation), abi.encodeCall(AdapterRegistry.initialize, (governor, guardian_))
                )
            )
        );
    }

    function _register() internal returns (uint16) {
        vm.prank(address(timelock));
        return registry.registerAdapter(executor, quoter, IAdapterRegistry.QuoteMode.STATIC, 100_000, REVISION);
    }

    function _registrationData() internal view returns (bytes memory) {
        return abi.encodeCall(
            registry.registerAdapter, (executor, quoter, IAdapterRegistry.QuoteMode.STATIC, 100_000, REVISION)
        );
    }

    function _timelock(uint256 delay) internal returns (TimelockController) {
        address[] memory roles = new address[](1);
        roles[0] = address(this);
        return new TimelockController(delay, roles, roles, address(0));
    }

    function _execute(address target, bytes memory data, bytes32 salt) internal {
        uint256 delay = timelock.getMinDelay();
        timelock.schedule(target, 0, data, bytes32(0), salt, delay);
        vm.warp(block.timestamp + delay);
        timelock.execute(target, 0, data, bytes32(0), salt);
    }
}
