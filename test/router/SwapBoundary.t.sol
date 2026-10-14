// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    RouterTestBase,
    B,
    SwapRequest,
    ExecutionReceipt,
    AggregatorRouter,
    RouterEngine
} from "../helpers/RouterTestBase.sol";
import {RejectNative} from "../helpers/Mocks.sol";
import {SettlementToken} from "./SettlementMocks.sol";
import {ProgramValidator} from "../../src/engine/libraries/ProgramValidator.sol";
import {RouteDecoder} from "../../src/engine/libraries/RouteDecoder.sol";

/// @notice Same-asset routes use fresh balance slots and exchange distinct tokens at each hop.
contract RouterSwapBoundaryTest is RouterTestBase {
    function setUp() public override {
        super.setUp();
        a.mint(address(router), 11);
        a.mint(address(engine), 13);
        b.mint(address(router), 17);
        b.mint(address(engine), 19);
        wrapped.deposit{value: 52}();
        wrapped.transfer(address(router), 23);
        wrapped.transfer(address(engine), 29);
        vm.deal(address(router), 31);
        vm.deal(address(engine), 37);
    }

    function testZeroMinimumAcceptsPositiveOutput() public {
        uint256 beforeBalance = b.balanceOf(recipient);
        ExecutionReceipt memory receipt = run(fixedRoute(0), 101, 0);
        assertEq(receipt.grossAmountOut, 101);
        assertEq(receipt.netAmountOut, 101);
        assertEq(b.balanceOf(recipient), beforeBalance + 101);
        _assertDust();
    }

    function testZeroMinimumAcceptsZeroOutputWithoutUsingDust() public {
        v.configure(0, 0);
        uint256 payerBefore = a.balanceOf(user);
        uint256 recipientBefore = b.balanceOf(recipient);
        _approveA(101);
        ExecutionReceipt memory receipt = run(fixedRoute(1), 101, 0);
        assertEq(receipt.grossAmountOut, 0);
        assertEq(receipt.feeAmount, 0);
        assertEq(receipt.netAmountOut, 0);
        assertEq(a.balanceOf(user), payerBefore - 101);
        assertEq(a.allowance(user, address(router)), 0);
        assertEq(b.balanceOf(recipient), recipientBefore);
        assertEq(v.calls(), 1);
        _assertDust();
    }

    function testZeroNativeOutputDoesNotCallRejectingRecipientOrUnwrap() public {
        v.configure(0, 0);
        SwapRequest memory request = swapReq(address(a), router.NATIVE(), 101, 0);
        request.recipient = address(new RejectNative());
        bytes memory route = routeFor(address(a), address(wrapped), B.candidate(1, address(v), 0), 0);
        vm.expectCall(request.recipient, bytes(""), uint64(0));
        vm.expectCall(address(wrapped), abi.encodeWithSignature("withdraw(uint256)", uint256(0)), uint64(0));
        vm.prank(user);
        ExecutionReceipt memory receipt = router.swap(request, route);
        assertEq(receipt.netAmountOut, 0);
        _assertDust();
    }

    function testZeroTokenOutputDoesNotCallRejectingTransfer() public {
        SettlementToken output = new SettlementToken(18);
        output.setFault(address(router), recipient, SettlementToken.Fault.REJECT);
        v.configure(0, 0);
        SwapRequest memory request = swapReq(address(a), address(output), 101, 0);
        bytes memory route = routeFor(address(a), address(output), B.candidate(1, address(v), 0), 0);
        vm.expectCall(
            address(output), abi.encodeWithSignature("transfer(address,uint256)", recipient, uint256(0)), uint64(0)
        );
        vm.prank(user);
        ExecutionReceipt memory receipt = router.swap(request, route);
        assertEq(receipt.netAmountOut, 0);
        assertEq(output.balanceOf(recipient), 0);
        _assertDust();
    }

    function testZeroInputRemainsInvalidWithZeroMinimum() public {
        SwapRequest memory request = swapReq(address(a), address(a), 0, 0);
        bytes memory route = _roundTrip(address(a), 0);
        bytes32 beforeState = _snapshot();
        vm.expectRevert(AggregatorRouter.InvalidRequest.selector);
        vm.prank(user);
        router.swap(request, route);
        assertEq(_snapshot(), beforeState);
    }

    function testFuzzRoundTripSettlesOnlyActualOutput(
        uint128 rawAmount,
        uint16 rawRate,
        uint8 rawPayment,
        bool selfRecipient,
        bool withFee
    ) public {
        uint256 amount = bound(rawAmount, 1, 1e24);
        uint256 rate = bound(rawRate, 0, 20_000);
        uint8 payment = rawPayment % 3;
        if (withFee) setSpotFee(100);
        v2.configure(rate, rate);
        uint256 gross = amount * rate / 10_000;
        uint256 fee = withFee ? gross / 100 : 0;
        uint256 net = gross - fee;
        address payee = selfRecipient ? user : recipient;
        SwapRequest memory request = swapReq(address(a), address(a), amount, net);
        request.recipient = payee;
        bytes memory route = _roundTrip(address(a), payment);
        uint256 payerBefore = a.balanceOf(user);
        uint256 recipientBefore = a.balanceOf(recipient);
        uint256 treasuryBefore = a.balanceOf(treasury);
        uint256 firstABefore = a.balanceOf(address(v));
        uint256 firstBBefore = b.balanceOf(address(v));
        uint256 secondABefore = a.balanceOf(address(v2));
        uint256 secondBBefore = b.balanceOf(address(v2));
        _approveA(amount);

        vm.prank(user);
        ExecutionReceipt memory receipt = router.swap(request, route);

        _assertReceipt(receipt, request, route, gross, fee);
        assertEq(a.balanceOf(user), payerBefore - amount + (selfRecipient ? net : 0));
        assertEq(a.balanceOf(recipient), recipientBefore + (selfRecipient ? 0 : net));
        assertEq(a.balanceOf(treasury), treasuryBefore + fee);
        assertEq(a.allowance(user, address(router)), 0, "finite input allowance consumed exactly once");
        assertEq(a.balanceOf(address(v)), firstABefore + amount);
        assertEq(b.balanceOf(address(v)), firstBBefore - amount);
        assertEq(a.balanceOf(address(v2)), secondABefore - gross);
        assertEq(b.balanceOf(address(v2)), secondBBefore + amount);
        assertEq(v.calls(), 1);
        assertEq(v2.calls(), 1);
        assertEq(a.allowance(address(engine), address(v)), 0);
        assertEq(b.allowance(address(engine), address(v2)), 0);
        _assertDust();
    }

    function testRoundTripWithZeroFirstOutputSkipsLaterHop() public {
        v.configure(0, 0);
        v2.setSwapBehavior(true, 0);
        SwapRequest memory request = swapReq(address(a), address(a), 101, 0);
        bytes memory route = _roundTrip(address(a), 0);
        _approveA(101);
        uint256 payerBefore = a.balanceOf(user);
        vm.prank(user);
        ExecutionReceipt memory receipt = router.swap(request, route);
        assertEq(receipt.grossAmountOut, 0);
        assertEq(receipt.netAmountOut, 0);
        assertEq(a.balanceOf(user), payerBefore - 101);
        assertEq(a.allowance(user, address(router)), 0);
        assertEq(v.calls(), 1);
        assertEq(v2.calls(), 0, "zero-value continuation must not call its venue");
        _assertDust();
    }

    function testSplitRoundTripSeparatesReturnedOutputFromUnspentInput() public {
        setSpotFee(100);
        v2.configure(12_000, 12_000);
        bytes[] memory instructions = new bytes[](4);
        instructions[0] = B.single(0, 0, 1, 5000, 1, B.candidate(1, address(v), 1));
        instructions[1] = B.single(0, 1, 0, 0, 2, B.candidate(1, address(v2), 1));
        instructions[2] = B.single(0, 0, 2, 0, 3, B.candidate(1, address(v3), 1));
        instructions[3] = B.single(0, 3, 0, 0, 4, B.candidate(1, address(v2), 1));
        bytes memory route = B.route(tokens2(address(a), address(b)), hex"0001000100", instructions);
        SwapRequest memory request = swapReq(address(a), address(a), 101, 120);
        request.recipient = user;
        _approveA(101);
        uint256 payerBefore = a.balanceOf(user);
        uint256 treasuryBefore = a.balanceOf(treasury);

        vm.prank(user);
        ExecutionReceipt memory receipt = router.swap(request, route);

        // The first 60 A of terminal output must not join the 51 A source remainder.
        assertEq(v.lastInput(), 50);
        assertEq(v3.lastInput(), 51);
        assertEq(v2.calls(), 2);
        _assertReceipt(receipt, request, route, 121, 1);
        assertEq(a.balanceOf(user), payerBefore - 101 + 120);
        assertEq(a.balanceOf(treasury), treasuryBefore + 1);
        assertEq(a.allowance(user, address(router)), 0);
        assertEq(a.allowance(address(engine), address(v)), 0);
        assertEq(a.allowance(address(engine), address(v3)), 0);
        assertEq(b.allowance(address(engine), address(v2)), 0);
        _assertDust();
    }

    function testFuzzNativeAndWrappedRoundTripAccounting(
        bool nativeInput,
        bool nativeOutput,
        bool selfRecipient,
        uint8 rawPayment
    ) public {
        setSpotFee(100);
        uint256 amount = 10_001;
        v2.configure(12_000, 12_000);
        uint256 gross = amount * 12_000 / 10_000;
        uint256 fee = gross / 100;
        uint256 net = gross - fee;
        if (!nativeInput) {
            vm.startPrank(user);
            wrapped.deposit{value: amount}();
            wrapped.approve(address(router), amount);
            vm.stopPrank();
        }
        SwapRequest memory request = swapReq(
            nativeInput ? router.NATIVE() : address(wrapped),
            nativeOutput ? router.NATIVE() : address(wrapped),
            amount,
            net
        );
        request.recipient = selfRecipient ? user : recipient;
        bytes memory route = _roundTrip(address(wrapped), rawPayment % 3);
        uint256 payerNativeBefore = user.balance;
        uint256 payerWrappedBefore = wrapped.balanceOf(user);
        uint256 recipientNativeBefore = recipient.balance;
        uint256 recipientWrappedBefore = wrapped.balanceOf(recipient);
        uint256 treasuryBefore = wrapped.balanceOf(treasury);

        vm.prank(user);
        ExecutionReceipt memory receipt = router.swap{value: nativeInput ? amount : 0}(request, route);

        _assertReceipt(receipt, request, route, gross, fee);
        assertEq(
            user.balance, payerNativeBefore - (nativeInput ? amount : 0) + (selfRecipient && nativeOutput ? net : 0)
        );
        assertEq(
            wrapped.balanceOf(user),
            payerWrappedBefore - (nativeInput ? 0 : amount) + (selfRecipient && !nativeOutput ? net : 0)
        );
        assertEq(recipient.balance, recipientNativeBefore + (!selfRecipient && nativeOutput ? net : 0));
        assertEq(wrapped.balanceOf(recipient), recipientWrappedBefore + (!selfRecipient && !nativeOutput ? net : 0));
        assertEq(wrapped.balanceOf(treasury), treasuryBefore + fee, "native output fee stays wrapped");
        assertEq(wrapped.allowance(user, address(router)), 0);
        assertEq(wrapped.allowance(address(engine), address(v)), 0);
        assertEq(b.allowance(address(engine), address(v2)), 0);
        _assertDust();
    }

    function testRoundTripNetMinimumRevertsAtomicallyThenRecovers() public {
        setSpotFee(100);
        uint256 amount = 10_001;
        uint256 fee = amount / 100;
        uint256 net = amount - fee;
        _approveA(amount);
        SwapRequest memory request = swapReq(address(a), address(a), amount, net + 1);
        request.recipient = user;
        bytes memory route = _roundTrip(address(a), 2);
        bytes32 beforeState = _snapshot();
        vm.expectRevert(abi.encodeWithSelector(AggregatorRouter.MinOutNotMet.selector, net, net + 1));
        vm.prank(user);
        router.swap(request, route);
        assertEq(_snapshot(), beforeState, "net minimum failure must restore input, venues, fees and allowance");

        request.minAmountOut = net;
        uint256 payerBefore = a.balanceOf(user);
        vm.prank(user);
        ExecutionReceipt memory receipt = router.swap(request, route);
        _assertReceipt(receipt, request, route, amount, fee);
        assertEq(a.balanceOf(user), payerBefore - fee);
        assertEq(a.allowance(user, address(router)), 0);
        _assertDust();
    }

    function testFuzzLaterHopFailureRestoresRoundTripFunding(bool nativeInput) public {
        uint256 amount = 10_001;
        if (!nativeInput) _approveA(amount);
        address normalized = nativeInput ? address(wrapped) : address(a);
        address endpoint = nativeInput ? router.NATIVE() : address(a);
        SwapRequest memory request = swapReq(endpoint, endpoint, amount, 0);
        bytes memory route = _roundTrip(normalized, 1);
        v2.setSwapBehavior(true, 0);
        bytes32 beforeState = _snapshot();
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.ExecutorFailed.selector, uint16(1), uint8(0), uint16(1)));
        vm.prank(user);
        router.swap{value: nativeInput ? amount : 0}(request, route);
        assertEq(_snapshot(), beforeState, "second-hop failure must restore wrapping and the first venue too");

        v2.setSwapBehavior(false, 0);
        vm.prank(user);
        ExecutionReceipt memory receipt = router.swap{value: nativeInput ? amount : 0}(request, route);
        assertEq(receipt.netAmountOut, amount);
        assertEq(v.calls(), 1);
        assertEq(v2.calls(), 1);
        _assertDust();
    }

    function testRepeatedRoundTripsSpendOnlyEachNewInput() public {
        bytes memory route = _roundTrip(address(a), 1);
        uint256 payerBefore = a.balanceOf(user);
        uint256 received;
        uint256 spent;
        for (uint256 i; i < 3; ++i) {
            uint256 amount = 100 + i;
            uint256 rate = i == 0 ? 0 : i == 1 ? 5000 : 15_000;
            uint256 gross = amount * rate / 10_000;
            v2.configure(rate, rate);
            _approveA(amount);
            SwapRequest memory request = swapReq(address(a), address(a), amount, 0);
            request.recipient = user;
            vm.prank(user);
            ExecutionReceipt memory receipt = router.swap(request, route);
            assertEq(receipt.grossAmountOut, gross);
            spent += amount;
            received += gross;
            assertEq(a.balanceOf(user), payerBefore - spent + received);
            assertEq(a.allowance(user, address(router)), 0);
            _assertDust();
        }
        assertEq(v.calls(), 3);
        assertEq(v2.calls(), 3);
    }

    function testSameTokenHopStillRejectedBeforeVenueExecution() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(a);
        bytes[] memory instructions = new bytes[](1);
        instructions[0] = B.single(0, 0, 0, 0, 1, B.candidate(1, address(v), 0));
        bytes memory route = B.route(tokens, hex"0000", instructions);
        SwapRequest memory request = swapReq(address(a), address(a), 101, 0);
        _approveA(101);
        bytes32 beforeState = _snapshot();
        vm.expectCall(address(executor), bytes(""), uint64(0));
        vm.expectCall(address(quoter), bytes(""), uint64(0));
        vm.expectRevert(ProgramValidator.SameTokenSwap.selector);
        vm.prank(user);
        router.swap(request, route);
        assertEq(_snapshot(), beforeState);
    }

    function testZeroHopNativeWrapStillRejected() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(wrapped);
        bytes[] memory instructions = new bytes[](0);
        bytes memory route = B.route(tokens, hex"00", instructions);
        SwapRequest memory request = swapReq(router.NATIVE(), address(wrapped), 101, 0);
        bytes32 beforeState = _snapshot();
        vm.expectRevert(abi.encodeWithSelector(RouteDecoder.MalformedRoute.selector, uint256(3)));
        vm.prank(user);
        router.swap{value: 101}(request, route);
        assertEq(_snapshot(), beforeState, "invalid zero-hop route must undo native wrapping");
    }

    function _roundTrip(address endpoint, uint8 payment) private view returns (bytes memory) {
        bytes[] memory instructions = new bytes[](2);
        instructions[0] = B.single(0, 0, 0, 0, 1, B.candidate(1, address(v), payment));
        instructions[1] = B.single(0, 1, 0, 0, 2, B.candidate(1, address(v2), payment));
        return B.route(tokens2(endpoint, address(b)), hex"000100", instructions);
    }

    function _approveA(uint256 amount) private {
        vm.prank(user);
        a.approve(address(router), amount);
    }

    function _assertReceipt(
        ExecutionReceipt memory receipt,
        SwapRequest memory request,
        bytes memory route,
        uint256 gross,
        uint256 fee
    ) private view {
        assertEq(receipt.executionVersion, request.expectedExecutionVersion);
        assertEq(receipt.routeHash, keccak256(route));
        assertEq(receipt.payer, user);
        assertEq(receipt.recipient, request.recipient);
        assertEq(receipt.tokenIn, request.tokenIn);
        assertEq(receipt.tokenOut, request.tokenOut);
        assertEq(receipt.amountIn, request.amountIn);
        assertEq(receipt.feePolicyHash, request.expectedFeePolicyHash);
        assertEq(receipt.feeToken, request.tokenOut == router.NATIVE() ? address(wrapped) : request.tokenOut);
        assertEq(receipt.grossAmountOut, gross);
        assertEq(receipt.feeAmount, fee);
        assertEq(receipt.netAmountOut, gross - fee);
    }

    function _assertDust() private view {
        assertEq(a.balanceOf(address(router)), 11);
        assertEq(a.balanceOf(address(engine)), 13);
        assertEq(b.balanceOf(address(router)), 17);
        assertEq(b.balanceOf(address(engine)), 19);
        assertEq(wrapped.balanceOf(address(router)), 23);
        assertEq(wrapped.balanceOf(address(engine)), 29);
        assertEq(address(router).balance, 31);
        assertEq(address(engine).balance, 37);
    }

    function _snapshot() private view returns (bytes32 result) {
        address[7] memory accounts =
            [user, recipient, treasury, address(router), address(engine), address(v), address(v2)];
        for (uint256 i; i < accounts.length; ++i) {
            address account = accounts[i];
            result = keccak256(
                abi.encode(
                    result, a.balanceOf(account), b.balanceOf(account), wrapped.balanceOf(account), account.balance
                )
            );
        }
        return keccak256(
            abi.encode(
                result,
                a.allowance(user, address(router)),
                wrapped.allowance(user, address(router)),
                a.allowance(address(engine), address(v)),
                wrapped.allowance(address(engine), address(v)),
                b.allowance(address(engine), address(v2)),
                wrapped.totalSupply(),
                v.calls(),
                v.lastInput(),
                v2.calls(),
                v2.lastInput()
            )
        );
    }
}
