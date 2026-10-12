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
import {RegistryMock, RoleMock} from "../helpers/Mocks.sol";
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

contract EngineV2Mock is RouterEngine {
    bytes32 private constant EXTENSION_SLOT = keccak256("test.engine.extension");

    function initializeV2(uint256 value) external reinitializer(2) {
        require(msg.sender == governance(), "governance only");
        bytes32 slot = EXTENSION_SLOT;
        assembly ("memory-safe") { sstore(slot, value) }
    }

    function extensionValue() external view returns (uint256 value) {
        bytes32 slot = EXTENSION_SLOT;
        assembly ("memory-safe") { value := sload(slot) }
    }
}

contract IncompatibleEngineV2 is RouterEngine {
    function INTERFACE_VERSION() public pure override returns (uint32) {
        return 2;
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

contract PersistentWriteExecutor {
    bytes32 private immutable slot;
    bytes32 private immutable value;

    constructor(bytes32 s, bytes32 v) {
        slot = s;
        value = v;
    }

    function swap(address, address, uint256, bytes calldata) external {
        bytes32 s = slot;
        bytes32 v = value;
        assembly ("memory-safe") { sstore(s, v) }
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

    function testBothImplementationsAndProxiesCannotBeReinitialized() public {
        AggregatorRouter impl = new AggregatorRouter();
        RouterEngine engineImpl = new RouterEngine();
        vm.expectRevert();
        impl.initialize(address(timelock), operator_, guardian_, address(wrapped), address(registry));
        vm.expectRevert();
        router.initialize(address(timelock), operator_, guardian_, address(wrapped), address(registry));
        vm.expectRevert();
        engineImpl.initialize(address(router), registry, limits());
        vm.expectRevert();
        engine.initialize(address(router), registry, limits());
        // UUPS upgrade entrypoints cannot be used directly on implementation contracts.
        EngineV2Mock next = new EngineV2Mock();
        vm.expectRevert();
        engineImpl.upgradeToAndCall(address(next), "");
        assertEq(address(uint160(uint256(vm.load(address(engine), IMPLEMENTATION_SLOT)))).code.length > 0, true);
    }

    function testRouterInitializationRejectsShortTimelock() public {
        address[] memory roles = new address[](1);
        roles[0] = address(this);
        TimelockController shortDelay = new TimelockController(1, roles, roles, address(0));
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

    function testEngineInitializationRequiresPausedMatchingRouter() public {
        RouterEngine impl = new RouterEngine();
        vm.expectRevert(RouterEngine.InvalidConfiguration.selector);
        new ERC1967Proxy(address(impl), abi.encodeCall(RouterEngine.initialize, (address(router), registry, limits())));
        pause();
        RegistryMock other = new RegistryMock();
        vm.expectRevert(RouterEngine.InvalidConfiguration.selector);
        new ERC1967Proxy(
            address(impl),
            abi.encodeCall(RouterEngine.initialize, (address(router), IAdapterRegistry(address(other)), limits()))
        );
        RouterEngine.Limits memory bad = limits();
        bad.instructions = 0;
        vm.expectRevert(RouterEngine.InvalidConfiguration.selector);
        new ERC1967Proxy(address(impl), abi.encodeCall(RouterEngine.initialize, (address(router), registry, bad)));
    }

    function testNeitherGuardianNorOperatorCanUpgradeEitherProxy() public {
        RouterV2Mock nextRouter = new RouterV2Mock();
        EngineV2Mock nextEngine = new EngineV2Mock();
        address[3] memory callers = [guardian_, operator_, user];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(RouterGovernance.Unauthorized.selector);
            router.upgradeToAndCall(address(nextRouter), "");
            vm.prank(callers[i]);
            vm.expectRevert(RouterEngine.Unauthorized.selector);
            engine.upgradeToAndCall(address(nextEngine), "");
        }
    }

    function testUpgradeAndEngineRebindingRequirePause() public {
        RouterV2Mock nextRouter = new RouterV2Mock();
        EngineV2Mock nextEngine = new EngineV2Mock();
        vm.startPrank(address(timelock));
        vm.expectRevert(RouterGovernance.UpgradeRequiresPause.selector);
        router.upgradeToAndCall(address(nextRouter), "");
        vm.expectRevert(RouterEngine.UpgradeRequiresPause.selector);
        engine.upgradeToAndCall(address(nextEngine), "");
        vm.expectRevert(RouterGovernance.UpgradeRequiresPause.selector);
        router.setEngine(address(engine));
        vm.stopPrank();
    }

    function testEngineUpgradeInvalidatesOldPrepareBeforeFunding() public {
        SwapRequest memory prepared = swapReq(address(a), address(b), 100, 100);
        pause();
        EngineV2Mock next = new EngineV2Mock();
        vm.prank(address(timelock));
        engine.upgradeToAndCall(address(next), abi.encodeCall(EngineV2Mock.initializeV2, (77)));
        unpause();
        assertEq(EngineV2Mock(address(engine)).extensionValue(), 77);
        assertEq(engine.executionRevision(), 2);
        _assertStale(prepared);
        _assertConfiguration();
        run(fixedRoute(2), 100, 100);
        vm.expectRevert();
        EngineV2Mock(address(engine)).initializeV2(88);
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
    }

    function testCoordinatedUpgradeThroughActual48HourTimelock() public {
        a.mint(address(engine), 17);
        b.mint(address(engine), 19);
        a.mint(address(router), 23);
        b.mint(address(router), 29);
        SwapRequest memory prepared = swapReq(address(a), address(b), 100, 100);
        address[] memory targets = new address[](3);
        uint256[] memory values = new uint256[](3);
        bytes[] memory payloads = new bytes[](3);
        targets[0] = address(router);
        targets[1] = address(engine);
        targets[2] = address(router);
        payloads[0] = abi.encodeCall(router.setPaused, (true));
        payloads[1] = abi.encodeCall(
            engine.upgradeToAndCall, (address(new EngineV2Mock()), abi.encodeCall(EngineV2Mock.initializeV2, (12)))
        );
        payloads[2] = abi.encodeCall(
            router.upgradeToAndCall, (address(new RouterV2Mock()), abi.encodeCall(RouterV2Mock.initializeV2, (34)))
        );
        bytes32 salt = keccak256("coordinated-v2");
        timelock.scheduleBatch(targets, values, payloads, bytes32(0), salt, 48 hours);
        vm.expectRevert();
        timelock.executeBatch(targets, values, payloads, bytes32(0), salt);
        vm.warp(block.timestamp + 48 hours);
        timelock.executeBatch(targets, values, payloads, bytes32(0), salt);
        assertTrue(router.paused());
        assertEq(EngineV2Mock(address(engine)).extensionValue(), 12);
        assertEq(RouterV2Mock(payable(address(router))).extensionValue(), 34);
        unpause();
        // The version check precedes even the now-expired request's deadline check.
        _assertStale(prepared);
        _assertConfiguration();
        run(jit(1, 2, 0), 100, 100);
        assertEq(a.balanceOf(address(engine)), 17);
        assertEq(b.balanceOf(address(engine)), 19);
        assertEq(a.balanceOf(address(router)), 23);
        assertEq(b.balanceOf(address(router)), 29);
    }

    function testRejectedUpgradePreservesImplementationAndExecutionVersion() public {
        pause();
        bytes32 beforeVersion = router.executionVersion();
        bytes32 routerImpl = vm.load(address(router), IMPLEMENTATION_SLOT);
        bytes32 engineImpl = vm.load(address(engine), IMPLEMENTATION_SLOT);
        RoleMock invalid = new RoleMock();
        vm.startPrank(address(timelock));
        vm.expectRevert();
        router.upgradeToAndCall(address(invalid), "");
        vm.expectRevert();
        engine.upgradeToAndCall(address(invalid), "");
        vm.stopPrank();
        assertEq(router.executionVersion(), beforeVersion);
        assertEq(vm.load(address(router), IMPLEMENTATION_SLOT), routerImpl);
        assertEq(vm.load(address(engine), IMPLEMENTATION_SLOT), engineImpl);
        // A failed initializer must also undo the version bump and implementation change.
        EngineV2Mock next = new EngineV2Mock();
        vm.prank(address(timelock));
        vm.expectRevert();
        engine.upgradeToAndCall(address(next), hex"deadbeef");
        assertEq(router.executionVersion(), beforeVersion);
        assertEq(vm.load(address(engine), IMPLEMENTATION_SLOT), engineImpl);
    }

    function testEngineReplacementInvalidatesPrepare() public {
        SwapRequest memory prepared = swapReq(address(a), address(b), 100, 100);
        pause();
        RouterEngine next = deployEngine(address(router), registry);
        vm.prank(address(timelock));
        router.setEngine(address(next));
        engine = next;
        unpause();
        _assertStale(prepared);
        run(fixedRoute(0), 100, 100);
    }

    function testEngineBindingAndIndependentGrossCheck() public {
        pause();
        FalseGrossEngine wrong = new FalseGrossEngine(address(router), registry, 2);
        vm.prank(address(timelock));
        vm.expectRevert(AggregatorRouter.InvalidEngine.selector);
        router.setEngine(address(wrong));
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

    function testIncompatibleEngineUpgradeCannotExecuteEvenWithFreshVersion() public {
        pause();
        IncompatibleEngineV2 next = new IncompatibleEngineV2();
        vm.prank(address(timelock));
        engine.upgradeToAndCall(address(next), "");
        unpause();
        uint256 beforeInput = a.balanceOf(user);
        vm.expectRevert(AggregatorRouter.InvalidEngine.selector);
        run(fixedRoute(0), 100, 100);
        assertEq(a.balanceOf(user), beforeInput);
        assertEq(v.calls(), 0);
    }

    function testUpgradeRoundTripDoesNotRevivePreparedTransaction() public {
        SwapRequest memory prepared = swapReq(address(a), address(b), 100, 100);
        address original = address(uint160(uint256(vm.load(address(engine), IMPLEMENTATION_SLOT))));
        pause();
        EngineV2Mock next = new EngineV2Mock();
        vm.startPrank(address(timelock));
        engine.upgradeToAndCall(address(next), "");
        engine.upgradeToAndCall(original, "");
        vm.stopPrank();
        unpause();
        assertEq(engine.executionRevision(), 3);
        _assertStale(prepared);
        run(fixedRoute(0), 100, 100);
    }

    function testGovernedUpgradeCannotRunDuringFinalNativePayout() public {
        EngineV2Mock next = new EngineV2Mock();
        bytes memory payload = abi.encodeCall(engine.upgradeToAndCall, (address(next), bytes("")));
        bytes32 salt = keccak256("during-payout");
        UpgradeDuringPayoutReceiver receiver = new UpgradeDuringPayoutReceiver(timelock, address(engine), payload, salt);
        bytes32 role = timelock.EXECUTOR_ROLE();
        vm.prank(address(timelock));
        timelock.grantRole(role, address(receiver));
        timelock.schedule(address(engine), 0, payload, bytes32(0), salt, 48 hours);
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
        assertEq(engine.executionRevision(), 1);
    }

    function testExecutorCannotLeaveImplementationOrConfigurationChanges() public {
        bytes32 engineNamespace = bytes32(
            uint256(keccak256(abi.encode(uint256(keccak256("mantle.aggregator.engine")) - 1))) & ~uint256(0xff)
        );
        bytes32[2] memory slots = [IMPLEMENTATION_SLOT, bytes32(uint256(engineNamespace) + 2)];
        for (uint256 i; i < slots.length; ++i) {
            bytes32 beforeState = vm.load(address(engine), slots[i]);
            PersistentWriteExecutor bad = new PersistentWriteExecutor(slots[i], bytes32(uint256(123)));
            IAdapterRegistry.AdapterEntry memory entry = registry.getAdapter(1);
            entry.executor = address(bad);
            entry.executorCodehash = address(bad).codehash;
            registry.set(1, entry);
            uint256 inputBefore = a.balanceOf(user);
            vm.expectRevert(RouterEngine.PersistentStateChanged.selector);
            run(fixedRoute(0), 100, 1);
            assertEq(vm.load(address(engine), slots[i]), beforeState);
            assertEq(a.balanceOf(user), inputBefore);
        }
    }

    function testExecutorCannotLeaveInitializedVersionChanged() public {
        // Change only the version; no new initializer or upgrade is invoked.
        _assertInitializationWriteRejected(bytes32(uint256(2)));
    }

    function testExecutorCannotLeaveInitializingFlagChanged() public {
        // OpenZeppelin packs the flag immediately after its uint64 version.
        _assertInitializationWriteRejected(bytes32(uint256(1) | (uint256(1) << 64)));
    }

    function _assertInitializationWriteRejected(bytes32 changedState) private {
        a.mint(address(router), 17);
        b.mint(address(router), 19);
        a.mint(address(engine), 23);
        b.mint(address(engine), 29);
        bytes32 beforeState = vm.load(address(engine), INITIALIZABLE_SLOT);
        assertEq(beforeState, bytes32(uint256(1)));
        bytes32 versionBefore = router.executionVersion();
        address[6] memory holders = [user, recipient, treasury, address(router), address(engine), address(v)];
        uint256[6] memory inputBefore;
        uint256[6] memory outputBefore;
        for (uint256 i; i < holders.length; ++i) {
            inputBefore[i] = a.balanceOf(holders[i]);
            outputBefore[i] = b.balanceOf(holders[i]);
        }
        PersistentWriteExecutor bad = new PersistentWriteExecutor(INITIALIZABLE_SLOT, changedState);
        IAdapterRegistry.AdapterEntry memory entry = registry.getAdapter(1);
        entry.executor = address(bad);
        entry.executorCodehash = address(bad).codehash;
        registry.set(1, entry);

        vm.expectRevert(RouterEngine.PersistentStateChanged.selector);
        run(fixedRoute(0), 100, 1);

        assertEq(vm.load(address(engine), INITIALIZABLE_SLOT), beforeState);
        assertEq(router.executionVersion(), versionBefore);
        _assertConfiguration();
        for (uint256 i; i < holders.length; ++i) {
            assertEq(a.balanceOf(holders[i]), inputBefore[i]);
            assertEq(b.balanceOf(holders[i]), outputBefore[i]);
        }
        assertEq(v.calls(), 0);
    }

    function _assertStale(SwapRequest memory request) private {
        uint256 inputBefore = a.balanceOf(user);
        bytes32 actualVersion = router.executionVersion();
        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(
                AggregatorRouter.ExecutionVersionMismatch.selector, request.expectedExecutionVersion, actualVersion
            )
        );
        router.swap(request, fixedRoute(0));
        assertEq(a.balanceOf(user), inputBefore);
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
        assertEq(engine.governance(), address(timelock));
        RouterEngine.Limits memory expected = limits();
        assertEq(engine.MAX_INSTRUCTIONS(), expected.instructions);
        assertEq(engine.MAX_JIT_CANDIDATES(), expected.jitCandidates);
        assertEq(engine.MAX_MERGE_INPUTS(), expected.mergeInputs);
        assertEq(engine.MAX_ROUTE_BYTES(), expected.routeBytes);
        assertEq(engine.MAX_QUOTE_GAS(), expected.quoteGas);
        assertEq(engine.QUOTE_GAS_RESERVE(), expected.quoteGasReserve);
    }
}
