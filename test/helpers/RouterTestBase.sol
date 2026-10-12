// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {RouterFees} from "../../src/router/RouterFees.sol";
import {RouterGovernance} from "../../src/router/RouterGovernance.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";
import {SwapRequest, ExecutionReceipt, FeePolicy, FeeProduct} from "../../src/interfaces/RouterTypes.sol";
import {Token, Wrapped, RegistryMock, ExecutorMock, QuoterMock, VenueMock, RoleMock} from "./Mocks.sol";
import {RouteBuilder as B} from "./RouteBuilder.sol";

abstract contract RouterTestBase is Test {
    AggregatorRouter internal router;
    RouterEngine internal engine;
    RegistryMock internal registry;
    ExecutorMock internal executor;
    QuoterMock internal quoter;
    TimelockController internal timelock;
    Token internal a;
    Token internal b;
    Token internal c;
    Token internal d;
    Wrapped internal wrapped;
    VenueMock internal v;
    VenueMock internal v2;
    VenueMock internal v3;
    address internal user = address(0x101);
    address internal recipient = address(0x102);
    address internal treasury = address(0x103);
    address internal operator_;
    address internal guardian_ = address(0x105);
    bytes32 internal spotHash;
    bytes32 internal preparedVersion;

    function setUp() public virtual {
        a = new Token("A");
        b = new Token("B");
        c = new Token("C");
        d = new Token("D");
        wrapped = new Wrapped();
        registry = new RegistryMock();
        executor = new ExecutorMock();
        quoter = new QuoterMock();
        operator_ = address(new RoleMock());
        address[] memory roles = new address[](1);
        roles[0] = address(this);
        timelock = new TimelockController(48 hours, roles, roles, address(0));
        AggregatorRouter impl = new AggregatorRouter();
        router = AggregatorRouter(
            payable(address(
                    new ERC1967Proxy(
                        address(impl),
                        abi.encodeCall(
                            AggregatorRouter.initialize,
                            (address(timelock), operator_, guardian_, address(wrapped), address(registry))
                        )
                    )
                ))
        );
        engine = deployEngine(address(router), registry);
        vm.prank(address(timelock));
        router.setEngine(address(engine));
        registerAdapter(1, IAdapterRegistry.QuoteMode.STATIC);
        registerAdapter(2, IAdapterRegistry.QuoteMode.SANDBOX_CALL);
        spotHash = registerPolicy(FeeProduct.SPOT, 0, treasury);
        vm.prank(address(timelock));
        router.setCurrentFeePolicy(FeeProduct.SPOT, spotHash);
        vm.prank(operator_);
        router.setPaused(false);
        preparedVersion = router.executionVersion();
        v = new VenueMock();
        v2 = new VenueMock();
        v3 = new VenueMock();
        seed(v);
        seed(v2);
        seed(v3);
        a.mint(user, 1e30);
        b.mint(user, 1e30);
        vm.startPrank(user);
        a.approve(address(router), type(uint256).max);
        b.approve(address(router), type(uint256).max);
        vm.stopPrank();
        vm.deal(user, 1e24);
    }

    function limits() internal pure returns (RouterEngine.Limits memory) {
        return RouterEngine.Limits(32, 8, 4, 65_536, 2_000_000, 50_000);
    }

    function seed(VenueMock pool) internal {
        a.mint(address(pool), 1e30);
        b.mint(address(pool), 1e30);
        c.mint(address(pool), 1e30);
        d.mint(address(pool), 1e30);
        vm.deal(address(this), 1e26);
        wrapped.deposit{value: 1e24}();
        wrapped.transfer(address(pool), 1e24);
    }

    function registerAdapter(uint16 id, IAdapterRegistry.QuoteMode mode) internal {
        registry.set(
            id,
            IAdapterRegistry.AdapterEntry(
                address(executor),
                address(quoter),
                mode,
                300_000,
                true,
                address(executor).codehash,
                address(quoter).codehash,
                bytes32(uint256(1))
            )
        );
    }

    function registerPolicy(FeeProduct product, uint16 rate, address dest) internal returns (bytes32 id) {
        vm.prank(address(timelock));
        id = router.registerFeePolicy(FeePolicy(product, rate, dest));
    }

    function tokens2(address x, address y) internal pure returns (address[] memory ts) {
        ts = new address[](2);
        ts[0] = x;
        ts[1] = y;
    }

    function fixedRoute(uint8 payment) internal view returns (bytes memory) {
        return routeFor(address(a), address(b), B.candidate(1, address(v), payment), 0);
    }

    function routeFor(address input, address output, bytes memory payload, uint8 op)
        internal
        pure
        returns (bytes memory)
    {
        bytes[] memory ins = new bytes[](1);
        ins[0] = B.single(op, 0, 0, 0, 1, payload);
        return B.route(tokens2(input, output), hex"0001", ins);
    }

    function swapReq(address input, address output, uint256 amount, uint256 minimum)
        internal
        view
        returns (SwapRequest memory)
    {
        return SwapRequest(
            input, output, amount, minimum, recipient, block.timestamp + 1 hours, spotHash, preparedVersion
        );
    }

    function run(bytes memory route, uint256 amount, uint256 minimum)
        internal
        returns (ExecutionReceipt memory result)
    {
        SwapRequest memory r = swapReq(address(a), address(b), amount, minimum);
        vm.prank(user);
        result = router.swap(r, route);
    }

    function jit(uint16 baselineId, uint16 candidateId, uint16 threshold) internal view returns (bytes memory) {
        bytes memory payload = abi.encodePacked(
            B.candidate(baselineId, address(v), 0), uint8(1), B.candidate(candidateId, address(v2), 0), threshold
        );
        return routeFor(address(a), address(b), payload, 1);
    }

    function deployEngine(address owner, IAdapterRegistry reg) internal returns (RouterEngine) {
        return RouterEngine(
            address(
                new ERC1967Proxy(
                    address(new RouterEngine()), abi.encodeCall(RouterEngine.initialize, (owner, reg, limits()))
                )
            )
        );
    }

    function pause() internal {
        vm.prank(guardian_);
        router.setPaused(true);
    }

    function unpause() internal {
        vm.prank(operator_);
        router.setPaused(false);
        preparedVersion = router.executionVersion();
    }

    /// @dev Nonzero fee mechanics are exercised only through a governed TEST implementation.
    /// Production RouterFees rejects every nonzero SPOT policy.
    function enableTestFee(uint16 rate) internal {
        pause();
        FeeEnabledRouterHarness next = new FeeEnabledRouterHarness();
        vm.prank(address(timelock));
        router.upgradeToAndCall(address(next), "");
        spotHash = registerPolicy(FeeProduct.SPOT, rate, treasury);
        vm.prank(address(timelock));
        router.setCurrentFeePolicy(FeeProduct.SPOT, spotHash);
        unpause();
    }
}

contract FeeEnabledRouterHarness is AggregatorRouter {
    function _feeRateAllowed(uint16 rate) internal pure override returns (bool) {
        return rate < 10_000;
    }
}
