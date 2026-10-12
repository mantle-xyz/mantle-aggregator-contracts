// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {
    RouterTestBase,
    B,
    SwapRequest,
    ExecutionReceipt,
    FeeProduct,
    RouterEngine,
    IAdapterRegistry,
    AggregatorRouter
} from "../helpers/RouterTestBase.sol";
import {RejectNative, ForwardNative} from "../helpers/Mocks.sol";
import {StepContext} from "../../src/engine/libraries/StepContext.sol";
import {RouteDecoder} from "../../src/engine/libraries/RouteDecoder.sol";
import {ProgramValidator} from "../../src/engine/libraries/ProgramValidator.sol";

contract EngineExecutionTest is RouterTestBase {
    function testNativeOutputWithZeroFeeSupportsWeth9StipendThroughProxy() public {
        SwapRequest memory req = swapReq(address(a), router.NATIVE(), 1 ether, 1 ether);
        bytes memory route = routeFor(address(a), address(wrapped), B.candidate(1, address(v), 0), 0);
        uint256 beforeNative = recipient.balance;
        vm.prank(user);
        ExecutionReceipt memory result = router.swap(req, route);
        assertEq(result.netAmountOut, 1 ether);
        assertEq(recipient.balance - beforeNative, 1 ether);
        assertEq(wrapped.balanceOf(address(router)), 0);
        assertEq(wrapped.balanceOf(address(engine)), 0);
    }

    function testFixedSwapAllPaymentModesPreserveDust() public {
        a.mint(address(engine), 19);
        b.mint(address(engine), 23);
        a.mint(address(router), 7);
        b.mint(address(router), 11);
        vm.deal(address(router), 13);
        for (uint8 mode; mode < 3; ++mode) {
            ExecutionReceipt memory r = run(fixedRoute(mode), 1000, 1000);
            assertEq(r.netAmountOut, 1000);
            assertEq(r.routeHash, keccak256(fixedRoute(mode)));
            assertEq(a.balanceOf(address(engine)), 19);
            assertEq(b.balanceOf(address(engine)), 23);
            assertEq(a.balanceOf(address(router)), 7);
            assertEq(b.balanceOf(address(router)), 11);
            assertEq(address(router).balance, 13);
            assertEq(a.allowance(address(engine), address(v)), 0);
            assertEq(r.feeAmount, 0);
        }
        assertEq(b.balanceOf(recipient), 3000);
    }

    function testFuzzSplitFrozenBaseAndRemainder(uint96 raw, uint16 rawBps) public {
        uint256 amount = bound(raw, 1, 1e24);
        uint16 bps = uint16(bound(rawBps, 1, 10_000));
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(0, 0, 1, bps, 1, B.candidate(1, address(v), 0));
        ins[1] = B.single(0, 0, 2, 0, 2, B.candidate(1, address(v2), 0));
        bytes memory route = B.route(tokens2(address(a), address(b)), hex"000101", ins);
        ExecutionReceipt memory result = run(route, amount, amount);
        uint256 first = amount * bps / 10_000;
        assertEq(v.lastInput(), first);
        assertEq(v2.lastInput(), amount - first);
        assertEq(v.calls(), first == 0 ? 0 : 1);
        assertEq(v2.calls(), amount == first ? 0 : 1);
        assertEq(result.netAmountOut, amount);
        assertEq(a.balanceOf(address(engine)), 0);
    }

    function testProportionsUseOriginalParent() public {
        bytes[] memory ins = new bytes[](3);
        ins[0] = B.single(0, 0, 1, 5000, 1, B.candidate(1, address(v), 0));
        ins[1] = B.single(0, 0, 1, 3500, 2, B.candidate(1, address(v2), 0));
        ins[2] = B.single(0, 0, 2, 0, 3, B.candidate(1, address(v3), 0));
        run(B.route(tokens2(address(a), address(b)), hex"00010101", ins), 1_000_000_001, 1_000_000_001);
        assertEq(v.lastInput(), 500_000_000);
        assertEq(v2.lastInput(), 350_000_000);
        assertEq(v3.lastInput(), 150_000_001);
    }

    function testMergeThenSplitAndZeroOutput() public {
        address[] memory ts = new address[](3);
        ts[0] = address(a);
        ts[1] = address(b);
        ts[2] = address(c);
        bytes[] memory ins = new bytes[](4);
        ins[0] = B.single(0, 0, 1, 4000, 1, B.candidate(1, address(v), 0));
        ins[1] = B.single(0, 0, 2, 0, 2, B.candidate(1, address(v2), 0));
        ins[2] = B.merge(0, 3, 1, 6000, hex"0102", 4, B.candidate(1, address(v3), 0));
        ins[3] = B.single(0, 3, 2, 0, 5, B.candidate(1, address(v3), 0));
        bytes memory route = B.route(ts, hex"000101010202", ins);
        SwapRequest memory req = swapReq(address(a), address(c), 1, 1);
        vm.prank(user);
        ExecutionReceipt memory result = router.swap(req, route);
        assertEq(result.netAmountOut, 1);
        assertEq(v.calls(), 0);
        assertEq(v3.calls(), 1);
        assertEq(v3.lastInput(), 1);
    }

    function testMergeThenSplitUsesActualOutputsAndChargesFeeOnce() public {
        // Compiler example: actual branch outputs 101 + 199 form a new frozen parent of 300.
        // The next two swaps consume 180 and 120, not proportions of the original input.
        v.configure(10_100, 10_100);
        v2.configure(19_900, 19_900);
        enableTestFee(100);
        a.mint(address(engine), 55);
        b.mint(address(engine), 77);
        c.mint(address(engine), 99);
        address[] memory ts = new address[](3);
        ts[0] = address(a);
        ts[1] = address(b);
        ts[2] = address(c);
        bytes[] memory ins = new bytes[](4);
        ins[0] = B.single(0, 0, 1, 5000, 1, B.candidate(1, address(v), 0));
        ins[1] = B.single(0, 0, 2, 0, 2, B.candidate(1, address(v2), 0));
        ins[2] = B.merge(0, 3, 1, 6000, hex"0102", 4, B.candidate(1, address(v3), 0));
        ins[3] = B.single(0, 3, 2, 0, 5, B.candidate(1, address(v3), 0));
        bytes memory route = B.route(ts, hex"000101010202", ins);
        SwapRequest memory req = swapReq(address(a), address(c), 200, 297);
        vm.expectCall(address(v3), abi.encodeCall(v3.swap, (address(b), address(c), 180, uint8(0))), uint64(1));
        vm.expectCall(address(v3), abi.encodeCall(v3.swap, (address(b), address(c), 120, uint8(0))), uint64(1));
        vm.prank(user);
        ExecutionReceipt memory result = router.swap(req, route);
        assertEq(result.grossAmountOut, 300);
        assertEq(result.feeAmount, 3, "charge once on aggregate output, not on individual terminals");
        assertEq(result.netAmountOut, 297);
        assertEq(c.balanceOf(treasury), 3);
        assertEq(c.balanceOf(recipient), 297);
        assertEq(v.lastInput(), 100);
        assertEq(v2.lastInput(), 100);
        assertEq(v3.calls(), 2);
        assertEq(a.balanceOf(address(engine)), 55);
        assertEq(b.balanceOf(address(engine)), 77);
        assertEq(c.balanceOf(address(engine)), 99);
    }

    function testCompilerFiveInstructionExample() public {
        // The Route compiler 50% + 35% + remainder -> multi-hop -> shared JIT merge shape.
        address[] memory ts = new address[](4);
        ts[0] = address(a);
        ts[1] = address(b);
        ts[2] = address(c);
        ts[3] = address(d);
        bytes memory fixedPayload = B.candidate(1, address(v), 0);
        bytes memory jitPayload = abi.encodePacked(fixedPayload, uint8(1), B.candidate(1, address(v2), 0), uint16(1));
        bytes[] memory ins = new bytes[](5);
        ins[0] = B.single(1, 0, 1, 5000, 1, jitPayload);
        ins[1] = B.single(0, 0, 1, 3500, 2, fixedPayload);
        ins[2] = B.single(0, 0, 2, 0, 3, fixedPayload);
        ins[3] = B.single(0, 3, 0, 0, 4, fixedPayload);
        ins[4] = B.merge(1, 5, 0, 0, hex"010204", 6, jitPayload);
        SwapRequest memory req = swapReq(address(a), address(d), 1_000_000_001, 1_000_000_001);
        vm.prank(user);
        ExecutionReceipt memory result = router.swap(req, B.route(ts, hex"00010102010103", ins));
        assertEq(result.netAmountOut, 1_000_000_001);
        assertEq(v.calls(), 5);
        assertEq(v2.calls(), 0);
    }

    function testPartialFillRollsBackFundingAndPoolState() public {
        v.setSwapBehavior(false, 1);
        uint256 before = a.balanceOf(user);
        vm.expectRevert(RouterEngine.InexactInput.selector);
        run(fixedRoute(1), 1000, 1);
        assertEq(a.balanceOf(user), before);
        assertEq(v.calls(), 0);
        assertEq(a.balanceOf(address(engine)), 0);
    }

    function testInsufficientNetRollsBackAll() public {
        uint256 before = a.balanceOf(user);
        vm.expectRevert(abi.encodeWithSelector(AggregatorRouter.MinOutNotMet.selector, 1000, 1001));
        run(fixedRoute(0), 1000, 1001);
        assertEq(a.balanceOf(user), before);
        assertEq(b.balanceOf(recipient), 0);
        assertEq(v.calls(), 0);
    }

    function testFeeOnTransferInputRejected() public {
        a.setTax(100);
        vm.expectRevert(abi.encodeWithSelector(AggregatorRouter.InexactTransfer.selector, address(a)));
        run(fixedRoute(0), 1000, 1);
    }

    function testFeeOnTransferOutputRejectedAtHandback() public {
        b.setTax(100);
        vm.expectRevert(AggregatorRouter.GrossMismatch.selector);
        run(fixedRoute(0), 1000, 1);
        assertEq(v.calls(), 0);
    }

    function testAllExplicitCallbackSelectors() public {
        for (uint8 i; i < 3; ++i) {
            v.setCallbackMode(i);
            run(fixedRoute(2), 1000, 1000);
        }
        v.setCallbackMode(5);
        run(fixedRoute(2), 1001, 1001);
        assertEq(b.balanceOf(recipient), 4001);
    }

    function testCallbackWrongSenderAndOverBudgetRevert() public {
        v.setCallbackMode(3);
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.ExecutorFailed.selector, uint16(0), uint8(0), uint16(1)));
        run(fixedRoute(2), 100, 1);
        v.setCallbackMode(4);
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.ExecutorFailed.selector, uint16(0), uint8(0), uint16(1)));
        run(fixedRoute(2), 100, 1);
    }

    function testCallbackOutsideSwapRejected() public {
        vm.expectRevert(StepContext.BadStepContext.selector);
        engine.uniswapV3SwapCallback(1, -1, "");
        (bool ok,) = address(engine).call(abi.encodeWithSignature("unknownCallback()"));
        assertFalse(ok);
        vm.deal(address(this), 1);
        (ok,) = address(engine).call{value: 1}("");
        assertFalse(ok);
    }

    function testProtocolCannotReenterSwapOrEngine() public {
        SwapRequest memory req = swapReq(address(a), address(b), 1, 1);
        v.setReentry(address(router), abi.encodeCall(router.swap, (req, fixedRoute(0))));
        run(fixedRoute(0), 100, 100);
        assertFalse(v.reenterSucceeded());
        v.setReentry(address(engine), abi.encodeCall(engine.execute, (address(a), address(b), 1, fixedRoute(0))));
        run(fixedRoute(0), 100, 100);
        assertFalse(v.reenterSucceeded());
    }

    function testNativeInputAndDust() public {
        vm.deal(address(router), 13);
        SwapRequest memory req = swapReq(router.NATIVE(), address(b), 1 ether, 1 ether);
        bytes memory route = routeFor(address(wrapped), address(b), B.candidate(1, address(v), 0), 0);
        vm.prank(user);
        ExecutionReceipt memory r = router.swap{value: 1 ether}(req, route);
        assertEq(r.netAmountOut, 1 ether);
        assertEq(wrapped.balanceOf(address(router)), 0);
        assertEq(address(router).balance, 13);
    }

    function testNativeOutputCanBeForwardedAndFeeStaysWrapped() public {
        ForwardNative forward = new ForwardNative(payable(recipient));
        enableTestFee(100);
        SwapRequest memory req = swapReq(address(a), address(b), 10_000, 9900);
        req.tokenOut = router.NATIVE();
        req.recipient = address(forward);
        bytes memory route = routeFor(address(a), address(wrapped), B.candidate(1, address(v), 0), 0);
        vm.prank(user);
        ExecutionReceipt memory r = router.swap(req, route);
        assertEq(r.feeAmount, 100);
        assertEq(r.feeToken, address(wrapped));
        assertEq(wrapped.balanceOf(treasury), 100);
        assertEq(recipient.balance, 9900);
        assertEq(address(forward).balance, 0);
        assertEq(address(router).balance, 0);
    }

    function testNativeRejectingRecipientRollsBack() public {
        SwapRequest memory req = swapReq(address(a), router.NATIVE(), 1000, 1000);
        req.recipient = address(new RejectNative());
        bytes memory route = routeFor(address(a), address(wrapped), B.candidate(1, address(v), 0), 0);
        vm.prank(user);
        vm.expectRevert(AggregatorRouter.NativePaymentFailed.selector);
        router.swap(req, route);
        assertEq(v.calls(), 0);
    }

    function testERC20InputRejectsNativeValue() public {
        SwapRequest memory req = swapReq(address(a), address(b), 10, 1);
        vm.prank(user);
        vm.expectRevert(AggregatorRouter.InvalidNativeValue.selector);
        router.swap{value: 1}(req, fixedRoute(0));
    }

    function testNativeSentinelAndWrappedRecipientRejected() public {
        SwapRequest memory req = swapReq(address(a), address(b), 100, 1);
        req.recipient = router.NATIVE();
        vm.prank(user);
        vm.expectRevert(AggregatorRouter.InvalidRequest.selector);
        router.swap(req, fixedRoute(0));
        req.tokenOut = router.NATIVE();
        req.recipient = address(wrapped);
        vm.prank(user);
        vm.expectRevert(AggregatorRouter.InvalidRequest.selector);
        router.swap(req, routeFor(address(a), address(wrapped), B.candidate(1, address(v), 0), 0));
    }

    function testDeadlineAndOnlyRouter() public {
        SwapRequest memory req = swapReq(address(a), address(b), 10, 1);
        req.deadline = block.timestamp - 1;
        vm.prank(user);
        vm.expectRevert(AggregatorRouter.DeadlineExpired.selector);
        router.swap(req, fixedRoute(0));
        vm.expectRevert(RouterEngine.OnlyRouter.selector);
        engine.execute(address(a), address(b), 10, fixedRoute(0));
    }
}
