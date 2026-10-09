// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {
    M5Base,
    B,
    SwapRequest,
    ExecutionReceipt,
    ResolvedExecution,
    FeeBinding,
    FeePolicy,
    FeeProduct,
    RouterEngine,
    IAdapterRegistry,
    AggregatorRouter,
    RouterFees,
    RouterGovernance
} from "./M5Base.sol";
import {Token, OrderManagerMock} from "./Mocks.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IRouterEngine} from "../../src/m5/interfaces/IProtocolAdapter.sol";
import {IAggregatorRouter} from "../../src/m5/interfaces/IAggregatorRouter.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract RouterV2Mock is AggregatorRouter {
    function revision() external pure returns (uint256) {
        return 2;
    }
}

contract FalseGrossEngine is IRouterEngine {
    address public immutable ROUTER;
    IAdapterRegistry public immutable REGISTRY;
    uint8 public constant FORMAT_VERSION = 1;

    constructor(address r, IAdapterRegistry reg) {
        ROUTER = r;
        REGISTRY = reg;
    }

    function execute(address, address out, uint256, bytes calldata) external returns (uint256) {
        IERC20(out).transfer(ROUTER, 90);
        return 100;
    }
}

contract M5GovernanceAndFeesTest is M5Base {
    function testOrderFeeNetAndReceiptUseManagerFunds() public {
        uint256 ownerBefore = a.balanceOf(user);
        ResolvedExecution memory req = orderReq(10_000, 9900);
        vm.prank(address(manager));
        ExecutionReceipt memory r = IAggregatorRouter(address(router)).executeOrder(req, fixedRoute(0));
        assertEq(r.payer, address(manager));
        assertEq(r.orderHash, req.orderHash);
        assertEq(r.executionKey, req.executionKey);
        assertEq(r.grossAmountOut, 10_000);
        assertEq(r.feeAmount, 100);
        assertEq(r.netAmountOut, 9900);
        assertEq(r.feePolicyHash, strategyHash);
        assertEq(b.balanceOf(treasury), 100);
        assertEq(b.balanceOf(recipient), 9900);
        assertEq(a.balanceOf(user), ownerBefore);
    }

    function testFeePolicyHashBoundToChainAndProxy() public view {
        FeePolicy memory terms = FeePolicy(FeeProduct.STRATEGY, 100, treasury);
        bytes32 expected = keccak256(
            abi.encode(
                keccak256("FeePolicy(uint256 chainId,address router,uint8 product,uint16 feeBps,address feeRecipient)"),
                block.chainid,
                address(router),
                uint8(2),
                uint16(100),
                treasury
            )
        );
        assertEq(strategyHash, expected);
        assertEq(router.hashFeePolicy(terms), expected);
    }

    function testFuzzFeeRounding(uint96 raw, uint16 rawRate) public {
        uint256 amount = bound(raw, 1, 1e24);
        uint16 rate = uint16(bound(rawRate, 0, 9999));
        bytes32 id;
        if (rate == 100) id = strategyHash;
        else id = registerPolicy(FeeProduct.STRATEGY, rate, treasury);
        ResolvedExecution memory req = orderReq(amount, 1);
        req.fee = FeeBinding(id, rate, treasury);
        uint256 fee = amount * rate / 10_000;
        vm.prank(address(manager));
        ExecutionReceipt memory r = router.executeOrder(req, fixedRoute(0));
        assertEq(r.feeAmount, fee);
        assertEq(r.netAmountOut, amount - fee);
    }

    function testMinOutProtectsNetNotGross() public {
        ResolvedExecution memory req = orderReq(10_000, 10_000);
        vm.prank(address(manager));
        vm.expectRevert(abi.encodeWithSelector(AggregatorRouter.MinOutNotMet.selector, 9900, 10_000));
        router.executeOrder(req, fixedRoute(0));
        assertEq(b.balanceOf(treasury), 0);
        assertEq(v.calls(), 0);
    }

    function testChangingStrategyPointerDoesNotChangeOldOrder() public {
        bytes32 next = registerPolicy(FeeProduct.STRATEGY, 200, treasury);
        vm.prank(address(timelock));
        router.setCurrentFeePolicy(FeeProduct.STRATEGY, next);
        ResolvedExecution memory req = orderReq(10_000, 9900);
        vm.prank(address(manager));
        ExecutionReceipt memory r = router.executeOrder(req, fixedRoute(0));
        assertEq(r.feePolicyHash, strategyHash);
        assertEq(r.feeAmount, 100);
    }

    function testSpotPointerChangeInvalidatesOldPrepare() public {
        bytes32 next = registerPolicy(FeeProduct.SPOT, 0, address(0x999));
        vm.prank(address(timelock));
        router.setCurrentFeePolicy(FeeProduct.SPOT, next);
        vm.expectRevert(RouterFees.FeePolicyMismatch.selector);
        run(fixedRoute(0), 100, 1);
    }

    function testUnknownDisabledWrongProductAndWrongTermsRejected() public {
        ResolvedExecution memory req = orderReq(1000, 1);
        req.fee.policyHash = bytes32(uint256(55));
        vm.prank(address(manager));
        vm.expectRevert(abi.encodeWithSelector(RouterFees.FeePolicyUnavailable.selector, req.fee.policyHash));
        router.executeOrder(req, fixedRoute(0));
        req.fee = FeeBinding(spotHash, 0, treasury);
        vm.prank(address(manager));
        vm.expectRevert(RouterFees.FeePolicyMismatch.selector);
        router.executeOrder(req, fixedRoute(0));
        req.fee = FeeBinding(strategyHash, 99, treasury);
        vm.prank(address(manager));
        vm.expectRevert(RouterFees.FeePolicyMismatch.selector);
        router.executeOrder(req, fixedRoute(0));
        vm.prank(guardian_);
        router.setFeePolicyEnabled(strategyHash, false);
        req = orderReq(1000, 1);
        vm.prank(address(manager));
        vm.expectRevert(abi.encodeWithSelector(RouterFees.FeePolicyUnavailable.selector, strategyHash));
        router.executeOrder(req, fixedRoute(0));
    }

    function testNoFreeFallbackWhenCurrentPolicyDisabled() public {
        vm.prank(guardian_);
        router.setFeePolicyEnabled(spotHash, false);
        vm.expectRevert(abi.encodeWithSelector(RouterFees.FeePolicyUnavailable.selector, spotHash));
        run(fixedRoute(0), 100, 1);
        assertEq(router.currentFeePolicy(FeeProduct.SPOT), spotHash);
    }

    function testRegistrationCannotOverwriteOrResetDisabledPolicy() public {
        vm.prank(guardian_);
        router.setFeePolicyEnabled(strategyHash, false);
        vm.prank(address(timelock));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.STRATEGY, 100, treasury));
        (, bool enabled) = router.getFeePolicy(strategyHash);
        assertFalse(enabled);
        vm.prank(address(timelock));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, 1, treasury));
    }

    function testGuardianCanOnlyReduceAvailability() public {
        vm.startPrank(guardian_);
        router.setEntryPaused(false, true);
        router.setOrderManager(address(manager), false);
        router.setFeePolicyEnabled(strategyHash, false);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setEntryPaused(false, false);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setOrderManager(address(manager), true);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setFeePolicyEnabled(strategyHash, true);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setEngine(address(engine));
        vm.stopPrank();
        vm.expectRevert(RouterGovernance.EntryPaused.selector);
        run(fixedRoute(0), 100, 1);
        vm.prank(operator_);
        router.setEntryPaused(false, false);
        run(fixedRoute(0), 100, 100);
    }

    function testOperatorOnlyUnpauses() public {
        vm.startPrank(operator_);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setEntryPaused(false, true);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setFeePolicyEnabled(strategyHash, true);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setOrderManager(address(manager), true);
        vm.stopPrank();
    }

    function testUnadmittedManagerCannotPullWalletFunds() public {
        ResolvedExecution memory req = orderReq(100, 1);
        vm.prank(user);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.executeOrder(req, fixedRoute(0));
    }

    function testFeeRecipientCannotOverlapManagerEngineOrRecipient() public {
        vm.startPrank(address(timelock));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.STRATEGY, 0, address(manager)));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.STRATEGY, 0, address(engine)));
        vm.stopPrank();
        OrderManagerMock other = new OrderManagerMock();
        registerPolicy(FeeProduct.STRATEGY, 0, address(other));
        vm.prank(address(timelock));
        vm.expectRevert(AggregatorRouter.InvalidRequest.selector);
        router.setOrderManager(address(other), true);
        SwapRequest memory req = swapReq(address(a), address(b), 100, 1);
        req.recipient = treasury;
        vm.prank(user);
        vm.expectRevert(RouterFees.FeePolicyMismatch.selector);
        router.swap(req, fixedRoute(0));
    }

    function testEngineBindingAndIndependentGrossCheck() public {
        RouterEngine bad = new RouterEngine(address(router), newRegistry(), limits());
        vm.prank(address(timelock));
        vm.expectRevert(AggregatorRouter.InvalidEngine.selector);
        router.setEngine(address(bad));
        FalseGrossEngine liar = new FalseGrossEngine(address(router), registry);
        b.mint(address(liar), 90);
        vm.prank(address(timelock));
        router.setEngine(address(liar));
        vm.expectRevert(AggregatorRouter.GrossMismatch.selector);
        run(fixedRoute(0), 100, 1);
        assertEq(b.balanceOf(address(liar)), 90);
    }

    function newRegistry() private returns (IAdapterRegistry) {
        return IAdapterRegistry(address(new OrderManagerMock()));
    }

    function testActual48HourTimelockAndUpgradePreserveState() public {
        RouterV2Mock next = new RouterV2Mock();
        bytes memory data = abi.encodeCall(router.upgradeToAndCall, (address(next), bytes("")));
        vm.prank(guardian_);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.upgradeToAndCall(address(next), "");
        bytes32 salt = keccak256("upgrade-v2");
        timelock.schedule(address(router), 0, data, bytes32(0), salt, 48 hours);
        vm.expectRevert();
        timelock.execute(address(router), 0, data, bytes32(0), salt);
        vm.warp(block.timestamp + 48 hours);
        timelock.execute(address(router), 0, data, bytes32(0), salt);
        assertEq(RouterV2Mock(payable(address(router))).revision(), 2);
        assertEq(router.currentFeePolicy(FeeProduct.SPOT), spotHash);
        assertEq(router.engine(), address(engine));
        assertTrue(router.orderManagerAllowed(address(manager)));
        run(fixedRoute(0), 100, 100);
    }

    function testInitializationAndTimelockMinimum() public {
        AggregatorRouter impl = new AggregatorRouter();
        vm.expectRevert();
        impl.initialize(address(timelock), operator_, guardian_, address(wrapped), address(registry));
        vm.expectRevert();
        router.initialize(address(timelock), operator_, guardian_, address(wrapped), address(registry));
        address[] memory roles = new address[](1);
        roles[0] = address(this);
        TimelockController tooShort = new TimelockController(1, roles, roles, address(0));
        vm.expectRevert(RouterGovernance.InvalidGovernance.selector);
        new ERC1967Proxy(
            address(impl),
            abi.encodeCall(
                AggregatorRouter.initialize,
                (address(tooShort), operator_, guardian_, address(wrapped), address(registry))
            )
        );
    }

    function testPausedOrderDoesNotPauseSpot() public {
        vm.prank(guardian_);
        router.setEntryPaused(true, true);
        ResolvedExecution memory req = orderReq(100, 1);
        vm.prank(address(manager));
        vm.expectRevert(RouterGovernance.EntryPaused.selector);
        router.executeOrder(req, fixedRoute(0));
        run(fixedRoute(0), 100, 100);
    }
}
