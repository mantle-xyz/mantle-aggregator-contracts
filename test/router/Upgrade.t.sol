// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {
    RouterTestBase,
    B,
    SwapRequest,
    RouterEngine,
    AggregatorRouter,
    RouterGovernance,
    IAdapterRegistry,
    FeeProduct
} from "../helpers/RouterTestBase.sol";
import {IRouterEngine} from "../../src/interfaces/IRouterEngine.sol";
import {StepContext} from "../../src/engine/libraries/StepContext.sol";
import {RegistryMock, RoleMock, VenueMock} from "../helpers/Mocks.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract RouterV2Mock is AggregatorRouter {
    // A future module uses a separate namespace and leaves existing swap ABI/storage untouched.
    bytes32 private constant EXTENSION_SLOT = keccak256("test.router.extension");

    function initializeV2(uint256 value) external reinitializer(2) {
        _requireGovernance();
        bytes32 slot = EXTENSION_SLOT;
        assembly ("memory-safe") { sstore(slot, value) }
    }

    function extensionValue() external view returns (uint256 value) {
        bytes32 slot = EXTENSION_SLOT;
        assembly ("memory-safe") { value := sload(slot) }
    }
}

contract IncompatibleEngine is RouterEngine {
    constructor(address router, IAdapterRegistry registry, Limits memory configuredLimits)
        RouterEngine(router, registry, configuredLimits)
    {}

    function INTERFACE_VERSION() public pure override returns (uint32) {
        return 2;
    }
}

/// @dev Deployment needs only the Router's registry binding, not governance or pause APIs.
contract EngineRouterBindingMock {
    address public immutable registry;

    constructor(address value) {
        registry = value;
    }
}

contract UpgradeDuringPayoutReceiver {
    TimelockController private immutable timelock;
    address private immutable target;
    bytes private payload;
    bytes32 private immutable salt;
    bool public succeeded;
    bytes public failureReason;

    constructor(TimelockController t, address to, bytes memory data, bytes32 id) {
        timelock = t;
        target = to;
        payload = data;
        salt = id;
    }

    receive() external payable {
        (succeeded, failureReason) =
            address(timelock).call(abi.encodeCall(timelock.execute, (target, 0, payload, bytes32(0), salt)));
    }
}

/// @dev An admitted malicious Executor can write arbitrary storage and still complete a valid swap.
contract PersistentWriteExecutor {
    bytes32 private immutable slot;
    bytes32 private immutable value;

    constructor(bytes32 s, bytes32 v) {
        slot = s;
        value = v;
    }

    function swap(address input, address output, uint256 amount, bytes calldata data) external {
        bytes32 s = slot;
        bytes32 changed = value;
        assembly ("memory-safe") { sstore(s, changed) }
        (address venue, uint8 mode) = abi.decode(data, (address, uint8));
        require(mode == 0, "push payment only");
        StepContext.bindVenue(venue);
        StepContext.pay(input, venue, amount);
        VenueMock(venue).swap(input, output, amount, mode);
    }
}

contract FalseGrossEngine is IRouterEngine {
    address public immutable ROUTER;
    IAdapterRegistry public immutable REGISTRY;
    uint8 public constant FORMAT_VERSION = 1;
    uint32 public immutable INTERFACE_VERSION;
    uint64 public constant executionRevision = 1;

    constructor(address r, IAdapterRegistry reg, uint32 version) {
        ROUTER = r;
        REGISTRY = reg;
        INTERFACE_VERSION = version;
    }

    function execute(address, address out, uint256, bytes calldata) external returns (uint256) {
        IERC20(out).transfer(ROUTER, 90);
        return 100;
    }
}

contract RouterUpgradeTest is RouterTestBase {
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 private constant INITIALIZABLE_SLOT = 0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00;

    function testRouterImplementationAndProxyCannotBeReinitialized() public {
        AggregatorRouter impl = new AggregatorRouter();
        vm.expectRevert();
        impl.initialize(address(timelock), operator_, guardian_, address(wrapped), address(registry));
        vm.expectRevert();
        router.initialize(address(timelock), operator_, guardian_, address(wrapped), address(registry));
        RouterV2Mock next = new RouterV2Mock();
        vm.expectRevert();
        impl.upgradeToAndCall(address(next), "");
        assertTrue(address(uint160(uint256(vm.load(address(router), IMPLEMENTATION_SLOT)))).code.length > 0);
    }

    function testEngineHasNoInitializationUpgradeOrGovernanceEntrypoints() public {
        bytes[] memory calls = new bytes[](5);
        calls[0] = abi.encodeWithSignature(
            "initialize(address,address,(uint16,uint8,uint8,uint32,uint32,uint32))",
            address(router),
            address(registry),
            limits()
        );
        calls[1] = abi.encodeWithSignature("upgradeToAndCall(address,bytes)", address(engine), bytes(""));
        calls[2] = abi.encodeWithSignature("upgradeTo(address)", address(engine));
        calls[3] = abi.encodeWithSignature("proxiableUUID()");
        calls[4] = abi.encodeWithSignature("governance()");
        for (uint256 i; i < calls.length; ++i) {
            vm.prank(address(timelock));
            (bool success,) = address(engine).call(calls[i]);
            assertFalse(success);
        }
        assertEq(vm.load(address(engine), IMPLEMENTATION_SLOT), bytes32(0));
        assertEq(vm.load(address(engine), INITIALIZABLE_SLOT), bytes32(0));
        assertEq(engine.executionRevision(), 1);
        _assertConfiguration();
    }

    function testEngineConstructionWritesNoPersistentStorage() public {
        vm.record();
        RouterEngine next = deployEngine(address(router), registry);
        (, bytes32[] memory writes) = vm.accesses(address(next));
        assertEq(writes.length, 0);
        assertEq(vm.load(address(next), IMPLEMENTATION_SLOT), bytes32(0));
    }

    function testRouterInitializationRejectsZeroDelayTimelock() public {
        address[] memory roles = new address[](1);
        roles[0] = address(this);
        TimelockController shortDelay = new TimelockController(0, roles, roles, address(0));
        AggregatorRouter impl = new AggregatorRouter();
        vm.expectRevert(RouterGovernance.InvalidGovernance.selector);
        new ERC1967Proxy(
            address(impl),
            abi.encodeCall(
                AggregatorRouter.initialize,
                (address(shortDelay), operator_, guardian_, address(wrapped), address(registry))
            )
        );
    }

    function testEngineCanBeDeployedWhileRouterIsActive() public {
        assertFalse(router.paused());
        RouterEngine next = new RouterEngine(address(router), registry, limits());
        assertEq(next.ROUTER(), address(router));
        assertEq(address(next.REGISTRY()), address(registry));
        assertEq(next.executionRevision(), 1);
        assertEq(router.engine(), address(engine));
    }

    function testEngineDeploymentDoesNotDependOnRouterGovernanceOrPause() public {
        EngineRouterBindingMock owner = new EngineRouterBindingMock(address(registry));
        RouterEngine next = new RouterEngine(address(owner), registry, limits());
        assertEq(next.ROUTER(), address(owner));
        assertEq(address(next.REGISTRY()), address(registry));
    }

    function testEngineConstructorRejectsInvalidBindings() public {
        vm.expectRevert(RouterEngine.InvalidConfiguration.selector);
        new RouterEngine(address(0), registry, limits());
        vm.expectRevert(RouterEngine.InvalidConfiguration.selector);
        new RouterEngine(user, registry, limits());
        vm.expectRevert(RouterEngine.InvalidConfiguration.selector);
        new RouterEngine(address(router), IAdapterRegistry(address(0)), limits());
        vm.expectRevert(RouterEngine.InvalidConfiguration.selector);
        new RouterEngine(address(router), IAdapterRegistry(user), limits());
        RegistryMock other = new RegistryMock();
        vm.expectRevert(RouterEngine.InvalidConfiguration.selector);
        new RouterEngine(address(router), other, limits());
    }

    function testEngineConstructorRejectsInvalidLimits() public {
        for (uint256 i; i < 6; ++i) {
            RouterEngine.Limits memory bad = limits();
            if (i == 0) bad.instructions = 0;
            if (i == 1) bad.mergeInputs = 0;
            if (i == 2) bad.mergeInputs = 1;
            if (i == 3) bad.routeBytes = 63;
            if (i == 4) bad.quoteGas = 0;
            if (i == 5) bad.quoteGasReserve = 29_999;
            vm.expectRevert(RouterEngine.InvalidConfiguration.selector);
            new RouterEngine(address(router), registry, bad);
        }
    }

    function testEngineConstructorAcceptsMergeLimitsAboveFour() public {
        uint8[2] memory mergeLimits = [uint8(5), type(uint8).max];
        for (uint256 i; i < mergeLimits.length; ++i) {
            RouterEngine.Limits memory configured = limits();
            configured.mergeInputs = mergeLimits[i];
            RouterEngine next = new RouterEngine(address(router), registry, configured);
            assertEq(next.MAX_MERGE_INPUTS(), mergeLimits[i]);
        }
    }

    function testEngineConstructorPreservesConfiguredLimitBoundaries() public {
        RouterEngine.Limits memory configured = RouterEngine.Limits(1, 0, 2, 64, 1, 30_000);
        RouterEngine next = new RouterEngine(address(router), registry, configured);
        assertEq(next.MAX_INSTRUCTIONS(), configured.instructions);
        assertEq(next.MAX_JIT_CANDIDATES(), configured.jitCandidates);
        assertEq(next.MAX_MERGE_INPUTS(), configured.mergeInputs);
        assertEq(next.MAX_ROUTE_BYTES(), configured.routeBytes);
        assertEq(next.MAX_QUOTE_GAS(), configured.quoteGas);
        assertEq(next.QUOTE_GAS_RESERVE(), configured.quoteGasReserve);
    }

    function testNeitherGuardianNorOperatorNorUserCanUpgradeRouterOrRebindEngine() public {
        pause();
        RouterV2Mock nextRouter = new RouterV2Mock();
        RouterEngine nextEngine = deployEngine(address(router), registry);
        address[3] memory callers = [guardian_, operator_, user];
        bytes32 beforeVersion = router.executionVersion();
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(RouterGovernance.Unauthorized.selector);
            router.upgradeToAndCall(address(nextRouter), "");
            vm.prank(callers[i]);
            vm.expectRevert(RouterGovernance.Unauthorized.selector);
            router.setEngine(address(nextEngine));
        }
        assertEq(router.engine(), address(engine));
        assertEq(router.executionVersion(), beforeVersion);
    }

    function testRouterUpgradeAndEngineRebindingRequirePause() public {
        RouterV2Mock nextRouter = new RouterV2Mock();
        RouterEngine nextEngine = deployEngine(address(router), registry);
        vm.startPrank(address(timelock));
        vm.expectRevert(RouterGovernance.UpgradeRequiresPause.selector);
        router.upgradeToAndCall(address(nextRouter), "");
        vm.expectRevert(RouterGovernance.UpgradeRequiresPause.selector);
        router.setEngine(address(nextEngine));
        vm.stopPrank();
    }

    function testEngineReplacementInvalidatesOldPrepareBeforeFunding() public {
        SwapRequest memory prepared = swapReq(address(a), address(b), 100, 100);
        RouterEngine next = deployEngine(address(router), registry);
        pause();
        vm.prank(address(timelock));
        router.setEngine(address(next));
        engine = next;
        unpause();
        assertEq(engine.executionRevision(), 1);
        _assertStale(prepared);
        _assertConfiguration();
        run(fixedRoute(2), 100, 100);
    }

    function testRouterUpgradeInvalidatesOldPrepareAndPreservesFeesAndAllowance() public {
        SwapRequest memory prepared = swapReq(address(a), address(b), 100, 100);
        uint256 allowanceBefore = a.allowance(user, address(router));
        pause();
        RouterV2Mock next = new RouterV2Mock();
        vm.prank(address(timelock));
        router.upgradeToAndCall(address(next), abi.encodeCall(RouterV2Mock.initializeV2, (42)));
        unpause();
        assertEq(RouterV2Mock(payable(address(router))).extensionValue(), 42);
        assertEq(a.allowance(user, address(router)), allowanceBefore);
        _assertStale(prepared);
        _assertConfiguration();
        run(fixedRoute(1), 100, 100);
        vm.expectRevert();
        RouterV2Mock(payable(address(router))).initializeV2(88);
    }

    function testEngineReplacementAndRouterUpgradeThroughActual48HourTimelock() public {
        RouterEngine previous = engine;
        RouterEngine next = deployEngine(address(router), registry);
        a.mint(address(previous), 17);
        b.mint(address(previous), 19);
        a.mint(address(router), 23);
        b.mint(address(router), 29);
        a.mint(address(next), 31);
        b.mint(address(next), 37);
        uint256 allowanceBefore = a.allowance(user, address(router));
        SwapRequest memory prepared = swapReq(address(a), address(b), 100, 100);
        address[] memory targets = new address[](3);
        uint256[] memory values = new uint256[](3);
        bytes[] memory payloads = new bytes[](3);
        targets[0] = address(router);
        targets[1] = address(router);
        targets[2] = address(router);
        payloads[0] = abi.encodeCall(router.setPaused, (true));
        payloads[1] = abi.encodeCall(router.setEngine, (address(next)));
        payloads[2] = abi.encodeCall(
            router.upgradeToAndCall, (address(new RouterV2Mock()), abi.encodeCall(RouterV2Mock.initializeV2, (34)))
        );
        bytes32 salt = keccak256("replacement-and-router-v2");
        timelock.scheduleBatch(targets, values, payloads, bytes32(0), salt, 48 hours);
        vm.expectRevert();
        timelock.executeBatch(targets, values, payloads, bytes32(0), salt);
        vm.warp(block.timestamp + 48 hours - 1);
        vm.expectRevert();
        timelock.executeBatch(targets, values, payloads, bytes32(0), salt);
        vm.warp(block.timestamp + 1);
        timelock.executeBatch(targets, values, payloads, bytes32(0), salt);
        engine = next;
        assertTrue(router.paused());
        assertEq(RouterV2Mock(payable(address(router))).extensionValue(), 34);
        assertEq(a.allowance(user, address(router)), allowanceBefore);
        unpause();
        // The version check precedes even the now-expired request's deadline check.
        _assertStale(prepared);
        _assertConfiguration();
        run(jit(1, 2, 0), 100, 100);
        run(fixedRoute(1), 100, 100);
        assertEq(a.allowance(user, address(router)), allowanceBefore);
        assertEq(a.allowance(address(previous), address(v)), 0);
        assertEq(a.allowance(address(next), address(v)), 0);
        assertEq(a.balanceOf(address(previous)), 17);
        assertEq(b.balanceOf(address(previous)), 19);
        assertEq(a.balanceOf(address(next)), 31);
        assertEq(b.balanceOf(address(next)), 37);
        assertEq(a.balanceOf(address(router)), 23);
        assertEq(b.balanceOf(address(router)), 29);
        assertEq(vm.load(address(previous), IMPLEMENTATION_SLOT), bytes32(0));
        assertEq(vm.load(address(next), IMPLEMENTATION_SLOT), bytes32(0));
    }

    function testRejectedRouterUpgradeAndEngineBindingPreserveExecutionVersion() public {
        pause();
        bytes32 beforeVersion = router.executionVersion();
        bytes32 routerImpl = vm.load(address(router), IMPLEMENTATION_SLOT);
        RoleMock invalid = new RoleMock();
        vm.startPrank(address(timelock));
        vm.expectRevert();
        router.upgradeToAndCall(address(invalid), "");
        vm.expectRevert(AggregatorRouter.InvalidEngine.selector);
        router.setEngine(user);
        vm.stopPrank();
        assertEq(router.executionVersion(), beforeVersion);
        assertEq(vm.load(address(router), IMPLEMENTATION_SLOT), routerImpl);
        assertEq(router.engine(), address(engine));
        // A failed Router initializer must undo the version bump and implementation change.
        RouterV2Mock next = new RouterV2Mock();
        vm.prank(address(timelock));
        vm.expectRevert();
        router.upgradeToAndCall(address(next), hex"deadbeef");
        assertEq(router.executionVersion(), beforeVersion);
        assertEq(vm.load(address(router), IMPLEMENTATION_SLOT), routerImpl);
    }

    function testEngineBindingRejectsIncompatibleEngineAndMismatchedBindings() public {
        pause();
        RegistryMock other = new RegistryMock();
        address[3] memory invalid = [
            address(new IncompatibleEngine(address(router), registry, limits())),
            address(new FalseGrossEngine(user, registry, 1)),
            address(new FalseGrossEngine(address(router), other, 1))
        ];
        bytes32 beforeVersion = router.executionVersion();
        for (uint256 i; i < invalid.length; ++i) {
            vm.prank(address(timelock));
            vm.expectRevert(AggregatorRouter.InvalidEngine.selector);
            router.setEngine(invalid[i]);
        }
        assertEq(router.engine(), address(engine));
        assertEq(router.executionVersion(), beforeVersion);
    }

    function testEngineBindingAndIndependentGrossCheck() public {
        pause();
        FalseGrossEngine liar = new FalseGrossEngine(address(router), registry, 1);
        b.mint(address(liar), 90);
        vm.prank(address(timelock));
        router.setEngine(address(liar));
        unpause();
        vm.expectRevert(AggregatorRouter.GrossMismatch.selector);
        run(fixedRoute(0), 100, 1);
        assertEq(b.balanceOf(address(liar)), 90);
        assertEq(a.balanceOf(address(liar)), 0);
    }

    function testDirectUserCannotCallEngineOrQuoteSandbox() public {
        vm.prank(user);
        vm.expectRevert(RouterEngine.OnlyRouter.selector);
        engine.execute(address(a), address(b), 100, fixedRoute(0));
        vm.prank(user);
        vm.expectRevert(RouterEngine.InvalidSandbox.selector);
        engine.quoteSandbox(address(quoter), address(a), address(b), 100, "", 100_000);
    }

    function testIncompatibleBoundEngineCannotExecuteEvenWithFreshVersion() public {
        // Model an admitted nonstandard Engine changing its advertised interface after binding.
        vm.mockCall(address(engine), abi.encodeCall(engine.INTERFACE_VERSION, ()), abi.encode(uint32(2)));
        preparedVersion = router.executionVersion();
        uint256 beforeInput = a.balanceOf(user);
        vm.expectRevert(AggregatorRouter.InvalidEngine.selector);
        run(fixedRoute(0), 100, 100);
        assertEq(a.balanceOf(user), beforeInput);
        assertEq(v.calls(), 0);
    }

    function testEngineRebindingRoundTripDoesNotRevivePreparedTransaction() public {
        SwapRequest memory prepared = swapReq(address(a), address(b), 100, 100);
        RouterEngine next = deployEngine(address(router), registry);
        pause();
        vm.startPrank(address(timelock));
        router.setEngine(address(next));
        router.setEngine(address(engine));
        vm.stopPrank();
        unpause();
        assertEq(engine.executionRevision(), 1);
        _assertStale(prepared);
        run(fixedRoute(0), 100, 100);
    }

    function testGovernedEngineReplacementCannotRunDuringFinalNativePayout() public {
        RouterEngine next = deployEngine(address(router), registry);
        bytes memory payload = abi.encodeCall(router.setEngine, (address(next)));
        bytes32 salt = keccak256("replacement-during-payout");
        UpgradeDuringPayoutReceiver receiver = new UpgradeDuringPayoutReceiver(timelock, address(router), payload, salt);
        bytes32 role = timelock.EXECUTOR_ROLE();
        vm.prank(address(timelock));
        timelock.grantRole(role, address(receiver));
        timelock.schedule(address(router), 0, payload, bytes32(0), salt, 48 hours);
        vm.warp(block.timestamp + 48 hours);
        SwapRequest memory request = swapReq(address(a), router.NATIVE(), 100, 100);
        request.recipient = address(receiver);
        bytes32 version = router.executionVersion();
        vm.prank(user);
        router.swap(request, routeFor(address(a), address(wrapped), B.candidate(1, address(v), 0), 0));
        assertFalse(receiver.succeeded());
        assertEq(
            receiver.failureReason(),
            abi.encodeWithSelector(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector)
        );
        assertEq(address(receiver).balance, 100);
        assertEq(router.executionVersion(), version);
        assertEq(router.engine(), address(engine));
        assertEq(engine.executionRevision(), 1);
    }

    function testGovernedRouterUpgradeCannotRunDuringFinalNativePayout() public {
        RouterV2Mock next = new RouterV2Mock();
        bytes memory payload = abi.encodeCall(router.upgradeToAndCall, (address(next), bytes("")));
        bytes32 salt = keccak256("router-upgrade-during-payout");
        UpgradeDuringPayoutReceiver receiver = new UpgradeDuringPayoutReceiver(timelock, address(router), payload, salt);
        bytes32 role = timelock.EXECUTOR_ROLE();
        vm.prank(address(timelock));
        timelock.grantRole(role, address(receiver));
        timelock.schedule(address(router), 0, payload, bytes32(0), salt, 48 hours);
        vm.warp(block.timestamp + 48 hours);
        SwapRequest memory request = swapReq(address(a), router.NATIVE(), 100, 100);
        request.recipient = address(receiver);
        bytes32 version = router.executionVersion();
        bytes32 implementation = vm.load(address(router), IMPLEMENTATION_SLOT);
        vm.prank(user);
        router.swap(request, routeFor(address(a), address(wrapped), B.candidate(1, address(v), 0), 0));
        assertFalse(receiver.succeeded());
        assertEq(
            receiver.failureReason(),
            abi.encodeWithSelector(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector)
        );
        assertEq(address(receiver).balance, 100);
        assertEq(router.executionVersion(), version);
        assertEq(vm.load(address(router), IMPLEMENTATION_SLOT), implementation);
    }

    function testExecutorStorageWritesCannotAlterImmutableConfiguration() public {
        bytes32 legacyNamespace = bytes32(
            uint256(keccak256(abi.encode(uint256(keccak256("mantle.aggregator.engine")) - 1))) & ~uint256(0xff)
        );
        bytes32[8] memory slots = [
            IMPLEMENTATION_SLOT,
            INITIALIZABLE_SLOT,
            bytes32(0),
            legacyNamespace,
            bytes32(uint256(legacyNamespace) + 1),
            bytes32(uint256(legacyNamespace) + 2),
            bytes32(uint256(legacyNamespace) + 3),
            bytes32(uint256(legacyNamespace) + 4)
        ];
        a.mint(address(engine), 17);
        b.mint(address(engine), 19);
        bytes32 beforeVersion = router.executionVersion();
        for (uint256 i; i < slots.length; ++i) {
            bytes32 changed = bytes32(type(uint256).max - i);
            PersistentWriteExecutor bad = new PersistentWriteExecutor(slots[i], changed);
            IAdapterRegistry.AdapterEntry memory entry = registry.getAdapter(1);
            entry.executor = address(bad);
            entry.executorCodehash = address(bad).codehash;
            registry.set(1, entry);
            run(fixedRoute(0), 100, 100);
            // There is no blanket storage-write guard; immutable configuration has no storage slot to corrupt.
            assertEq(vm.load(address(engine), slots[i]), changed);
            assertEq(router.executionVersion(), beforeVersion);
            _assertConfiguration();
            assertEq(a.balanceOf(address(engine)), 17);
            assertEq(b.balanceOf(address(engine)), 19);
        }
        registerAdapter(1, IAdapterRegistry.QuoteMode.STATIC);
        run(fixedRoute(2), 100, 100);
        assertEq(a.balanceOf(address(engine)), 17);
        assertEq(b.balanceOf(address(engine)), 19);
        assertEq(b.balanceOf(recipient), 900);
        assertEq(engine.executionRevision(), 1);
    }

    function _assertStale(SwapRequest memory request) private {
        uint256 inputBefore = a.balanceOf(user);
        uint256 engineInputBefore = a.balanceOf(address(engine));
        uint256 routerInputBefore = a.balanceOf(address(router));
        uint256 allowanceBefore = a.allowance(user, address(router));
        bytes32 actualVersion = router.executionVersion();
        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(
                AggregatorRouter.ExecutionVersionMismatch.selector, request.expectedExecutionVersion, actualVersion
            )
        );
        router.swap(request, fixedRoute(0));
        assertEq(a.balanceOf(user), inputBefore);
        assertEq(a.balanceOf(address(engine)), engineInputBefore);
        assertEq(a.balanceOf(address(router)), routerInputBefore);
        assertEq(a.allowance(user, address(router)), allowanceBefore);
        assertEq(v.calls(), 0);
    }

    function _assertConfiguration() private view {
        assertEq(router.engine(), address(engine));
        assertEq(router.registry(), address(registry));
        assertEq(router.wrappedNative(), address(wrapped));
        assertEq(router.currentFeePolicy(FeeProduct.SPOT), spotHash);
        assertEq(router.governance(), address(timelock));
        assertEq(router.guardian(), guardian_);
        assertEq(router.operator(), operator_);
        assertEq(engine.ROUTER(), address(router));
        assertEq(address(engine.REGISTRY()), address(registry));
        assertEq(engine.executionRevision(), 1);
        RouterEngine.Limits memory expected = limits();
        assertEq(engine.MAX_INSTRUCTIONS(), expected.instructions);
        assertEq(engine.MAX_JIT_CANDIDATES(), expected.jitCandidates);
        assertEq(engine.MAX_MERGE_INPUTS(), expected.mergeInputs);
        assertEq(engine.MAX_ROUTE_BYTES(), expected.routeBytes);
        assertEq(engine.MAX_QUOTE_GAS(), expected.quoteGas);
        assertEq(engine.QUOTE_GAS_RESERVE(), expected.quoteGasReserve);
    }
}
