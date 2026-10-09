// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {
    RouterTestBase,
    B,
    SwapRequest,
    ExecutionReceipt,
    FeePolicy,
    FeeProduct,
    AggregatorRouter,
    RouterFees,
    RouterGovernance
} from "../helpers/RouterTestBase.sol";
import {IAggregatorRouter} from "../../src/interfaces/IAggregatorRouter.sol";

contract RouterGovernanceAndFeesTest is RouterTestBase {
    function testZeroFeePolicyAndReceipt() public {
        uint256 beforeInput = a.balanceOf(user);
        SwapRequest memory request = swapReq(address(a), address(b), 10_000, 10_000);
        vm.prank(user);
        ExecutionReceipt memory r = IAggregatorRouter(address(router)).swap(request, fixedRoute(0));
        assertEq(r.payer, user);
        assertEq(r.executionVersion, router.executionVersion());
        assertEq(r.grossAmountOut, 10_000);
        assertEq(r.feeAmount, 0);
        assertEq(r.netAmountOut, 10_000);
        assertEq(r.feePolicyHash, spotHash);
        assertEq(b.balanceOf(treasury), 0);
        assertEq(b.balanceOf(recipient), 10_000);
        assertEq(beforeInput - a.balanceOf(user), 10_000);
    }

    function testFeePolicyHashBoundToChainAndProxy() public view {
        bytes32 expected = keccak256(
            abi.encode(
                keccak256("FeePolicy(uint256 chainId,address router,uint8 product,uint16 feeBps,address feeRecipient)"),
                block.chainid,
                address(router),
                uint8(1),
                uint16(0),
                treasury
            )
        );
        assertEq(spotHash, expected);
        assertEq(router.hashFeePolicy(FeePolicy(FeeProduct.SPOT, 0, treasury)), expected);
    }

    function testProductionRejectsNonzeroFeePolicy() public {
        vm.prank(address(timelock));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, 1, treasury));
    }

    function testFuzzFeeRoundingInTestImplementation(uint96 raw, uint16 rawRate) public {
        uint256 amount = bound(raw, 1, 1e24);
        uint16 rate = uint16(bound(rawRate, 1, 9999));
        enableTestFee(rate);
        uint256 fee = amount * rate / 10_000;
        ExecutionReceipt memory r = run(fixedRoute(0), amount, amount - fee);
        assertEq(r.feeAmount, fee);
        assertEq(r.netAmountOut, amount - fee);
        assertEq(b.balanceOf(treasury), fee);
        assertEq(b.balanceOf(recipient), amount - fee);
    }

    function testFeeChargedOnceAfterSplitAggregation() public {
        enableTestFee(100);
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(0, 0, 1, 5000, 1, B.candidate(1, address(v), 0));
        ins[1] = B.single(0, 0, 2, 0, 2, B.candidate(1, address(v2), 0));
        // Two gross outputs of 50. Rounding each leg would incorrectly charge zero.
        bytes memory route = B.route(tokens2(address(a), address(b)), hex"000101", ins);
        ExecutionReceipt memory r = run(route, 100, 99);
        assertEq(r.feeAmount, 1);
        assertEq(b.balanceOf(treasury), 1);
        assertEq(b.balanceOf(recipient), 99);
    }

    function testMinOutProtectsNetNotGross() public {
        enableTestFee(100);
        vm.expectRevert(abi.encodeWithSelector(AggregatorRouter.MinOutNotMet.selector, 9900, 10_000));
        run(fixedRoute(0), 10_000, 10_000);
        assertEq(b.balanceOf(treasury), 0);
        assertEq(v.calls(), 0);
    }

    function testSpotPointerChangeInvalidatesOldPrepare() public {
        bytes32 next = registerPolicy(FeeProduct.SPOT, 0, address(0x999));
        vm.prank(address(timelock));
        router.setCurrentFeePolicy(FeeProduct.SPOT, next);
        vm.expectRevert(RouterFees.FeePolicyMismatch.selector);
        run(fixedRoute(0), 100, 1);
    }

    function testUnknownAndDisabledPoliciesRejected() public {
        vm.expectRevert(abi.encodeWithSelector(RouterFees.FeePolicyUnavailable.selector, bytes32(uint256(55))));
        router.getFeePolicy(bytes32(uint256(55)));
        vm.prank(guardian_);
        router.setFeePolicyEnabled(spotHash, false);
        vm.expectRevert(abi.encodeWithSelector(RouterFees.FeePolicyUnavailable.selector, spotHash));
        run(fixedRoute(0), 100, 1);
        assertEq(router.currentFeePolicy(FeeProduct.SPOT), spotHash);
    }

    function testRegistrationCannotOverwriteOrResetDisabledPolicy() public {
        vm.prank(guardian_);
        router.setFeePolicyEnabled(spotHash, false);
        vm.prank(address(timelock));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, 0, treasury));
        (, bool enabled) = router.getFeePolicy(spotHash);
        assertFalse(enabled);
        vm.prank(address(timelock));
        router.setFeePolicyEnabled(spotHash, true);
        run(fixedRoute(0), 100, 100);
    }

    function testGuardianCanOnlyReduceAvailability() public {
        vm.startPrank(guardian_);
        router.setPaused(true);
        router.setFeePolicyEnabled(spotHash, false);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setPaused(false);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setFeePolicyEnabled(spotHash, true);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setEngine(address(engine));
        vm.stopPrank();
        vm.expectRevert(RouterGovernance.EntryPaused.selector);
        run(fixedRoute(0), 100, 1);
        vm.prank(address(timelock));
        router.setFeePolicyEnabled(spotHash, true);
        unpause();
        run(fixedRoute(0), 100, 100);
    }

    function testOperatorOnlyUnpauses() public {
        vm.startPrank(operator_);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setPaused(true);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.setFeePolicyEnabled(spotHash, true);
        vm.expectRevert(RouterGovernance.Unauthorized.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, 0, address(0x777)));
        vm.stopPrank();
    }

    function testFeeRecipientCannotOverlapEngineRouterPayerOrRecipient() public {
        vm.startPrank(address(timelock));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, 0, address(engine)));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, 0, address(router)));
        vm.stopPrank();
        SwapRequest memory req = swapReq(address(a), address(b), 100, 1);
        req.recipient = treasury;
        vm.prank(user);
        vm.expectRevert(RouterFees.FeePolicyMismatch.selector);
        router.swap(req, fixedRoute(0));
        req.recipient = recipient;
        vm.prank(treasury);
        vm.expectRevert(RouterFees.FeePolicyMismatch.selector);
        router.swap(req, fixedRoute(0));
    }

    function testInvalidProductAndFeeBoundRejected() public {
        vm.startPrank(address(timelock));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.NONE, 0, treasury));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.registerFeePolicy(FeePolicy(FeeProduct.SPOT, 10_000, treasury));
        vm.expectRevert(RouterFees.InvalidFeePolicy.selector);
        router.setCurrentFeePolicy(FeeProduct.NONE, spotHash);
        vm.stopPrank();
    }
}
