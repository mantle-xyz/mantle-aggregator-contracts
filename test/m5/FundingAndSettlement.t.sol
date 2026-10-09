// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {M5Base, B, SwapRequest, ResolvedExecution, ExecutionReceipt, AggregatorRouter} from "./M5Base.sol";
import {RejectNative} from "./Mocks.sol";
import {SettlementToken, SettlementReentryReceiver} from "./SettlementMocks.sol";
import {RouteDecoder} from "../../src/m5/libraries/RouteDecoder.sol";

/// @notice M5 sections 3.2, 6.1 and 10: one funded swap, one net settlement, atomic failure.
contract M5FundingAndSettlementTest is M5Base {
    uint256 private constant AMOUNT = 10_001;
    uint256 private constant FEE = 100;
    SettlementToken private input;
    SettlementToken private output;
    bytes private route;

    function setUp() public override {
        super.setUp();
        input = new SettlementToken(18);
        output = new SettlementToken(6);
        input.mint(user, 1e25);
        input.mint(address(manager), 1e25);
        input.mint(address(v), 1e25);
        output.mint(address(v), 1e25);
        // Nonzero historical balances make accidental consumption observable.
        input.mint(address(router), 17);
        input.mint(address(engine), 19);
        output.mint(address(router), 23);
        output.mint(address(engine), 29);
        output.mint(recipient, 31);
        output.mint(treasury, 37);
        vm.deal(address(router), 41);
        vm.deal(address(engine), 43);
        _approveInput(user, AMOUNT);
        _approveInput(address(manager), AMOUNT);
        route = routeFor(address(input), address(output), B.candidate(1, address(v), 1), 0);
    }

    function testFuzzFundingRejectsAsymmetricTransfers(uint8 rawFault, bool strategy) public {
        SettlementToken.Fault fault = SettlementToken.Fault(bound(rawFault, 1, 3));
        address payer = strategy ? address(manager) : user;
        input.setFault(payer, address(engine), fault);
        bytes32 beforeState = _snapshot();
        SwapRequest memory spot = _spot(AMOUNT, 1);
        ResolvedExecution memory order = _order(AMOUNT, 1);
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(AggregatorRouter.InexactTransfer.selector, address(input)));
        if (strategy) router.executeOrder(order, route);
        else router.swap(spot, route);
        assertEq(_snapshot(), beforeState, "failed funding changed balances, allowance or venue state");
    }

    function testInvalidProgramRestoresAlreadyTransferredInputAndAllowance() public {
        bytes32 beforeState = _snapshot();
        SwapRequest memory req = _spot(AMOUNT, 1);
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(RouteDecoder.MalformedRoute.selector, uint256(1)));
        router.swap(req, hex"01");
        assertEq(_snapshot(), beforeState, "decoder failure did not restore funding");
        // A subsequent successful call proves failed funding did not leave a sticky guard.
        vm.prank(user);
        ExecutionReceipt memory result = router.swap(req, route);
        assertEq(result.netAmountOut, AMOUNT);
        assertEq(input.allowance(user, address(router)), 0);
    }

    function testFuzzFinalPayoutMustBeExact(uint8 rawFault, bool toTreasury) public {
        SettlementToken.Fault fault = SettlementToken.Fault(bound(rawFault, 1, 3));
        output.setFault(address(router), toTreasury ? treasury : recipient, fault);
        ResolvedExecution memory req = _order(AMOUNT, AMOUNT - FEE);
        bytes32 beforeState = _snapshot();
        vm.prank(address(manager));
        vm.expectRevert(abi.encodeWithSelector(AggregatorRouter.InexactTransfer.selector, address(output)));
        router.executeOrder(req, route);
        // Recipient failures occur AFTER the fee transfer. That transfer must roll back too.
        assertEq(_snapshot(), beforeState, "inexact payout left partial execution or a fee behind");
    }

    function testFuzzRejectedPayoutRestoresFeeAndAllFunds(bool toTreasury) public {
        output.setFault(address(router), toTreasury ? treasury : recipient, SettlementToken.Fault.REJECT);
        ResolvedExecution memory req = _order(AMOUNT, AMOUNT - FEE);
        bytes32 beforeState = _snapshot();
        vm.prank(address(manager));
        vm.expectRevert(SettlementToken.TransferRejected.selector);
        router.executeOrder(req, route);
        assertEq(_snapshot(), beforeState, "rejected payout was not atomic");
    }

    function testZeroFeeDoesNotCallTreasuryTokenTransfer() public {
        output.setFault(address(router), treasury, SettlementToken.Fault.REJECT);
        SwapRequest memory req = _spot(AMOUNT, AMOUNT);
        vm.prank(user);
        ExecutionReceipt memory receipt = router.swap(req, route);
        assertEq(receipt.feeAmount, 0);
        assertEq(output.balanceOf(treasury), 37);
        assertEq(output.balanceOf(recipient), 31 + AMOUNT);
    }

    function testNetMinimumFailureRestoresFiniteAllowanceAndDust() public {
        ResolvedExecution memory req = _order(AMOUNT, AMOUNT - FEE + 1);
        bytes32 beforeState = _snapshot();
        vm.prank(address(manager));
        vm.expectRevert(abi.encodeWithSelector(AggregatorRouter.MinOutNotMet.selector, AMOUNT - FEE, req.minAmountOut));
        router.executeOrder(req, route);
        assertEq(_snapshot(), beforeState);
    }

    function testFeeCalculationHandlesOverflowingIntermediateProduct() public {
        // gross * 100 overflows uint256, but the final 1% fee and net both fit.
        uint256 amount = uint256(1) << 250;
        input.mint(address(manager), amount);
        output.mint(address(v), amount);
        _approveInput(address(manager), amount);
        uint256 fee = amount / 100;
        ResolvedExecution memory req = _order(amount, amount - fee);
        vm.prank(address(manager));
        ExecutionReceipt memory r = router.executeOrder(req, route);
        assertEq(r.grossAmountOut, amount);
        assertEq(r.feeAmount, fee);
        assertEq(r.netAmountOut, amount - fee);
        assertEq(output.balanceOf(recipient), 31 + amount - fee);
        assertEq(output.balanceOf(treasury), 37 + fee);
    }

    function testFuzzSingleHopConservationAndReceipt(uint96 rawAmount, uint32 rawRate, bool strategy) public {
        uint256 amount = bound(rawAmount, 1, 1e22);
        uint256 rate = bound(rawRate, 10_000, 40_000);
        // Rate models venue conversion in raw token units; Router must not rescale by decimals.
        uint256 gross = amount * rate / 10_000;
        uint256 fee = strategy ? gross / 100 : 0;
        uint256 net = gross - fee;
        address payer = strategy ? address(manager) : user;
        _approveInput(payer, amount);
        v.configure(rate, rate);
        uint256 payerBefore = input.balanceOf(payer);
        uint256 venueInputBefore = input.balanceOf(address(v));
        uint256 venueOutputBefore = output.balanceOf(address(v));
        SwapRequest memory spot = _spot(amount, net);
        ResolvedExecution memory order = _order(amount, net);
        vm.recordLogs();
        vm.prank(payer);
        ExecutionReceipt memory r = strategy ? router.executeOrder(order, route) : router.swap(spot, route);
        assertEq(payerBefore - input.balanceOf(payer), amount);
        assertEq(input.balanceOf(address(v)) - venueInputBefore, amount);
        assertEq(venueOutputBefore - output.balanceOf(address(v)), gross);
        assertEq(output.balanceOf(recipient) - 31, net);
        assertEq(output.balanceOf(treasury) - 37, fee);
        assertEq(input.balanceOf(strategy ? user : address(manager)), 1e25, "unrelated wallet debited");
        assertEq(input.balanceOf(address(router)), 17);
        assertEq(input.balanceOf(address(engine)), 19);
        assertEq(output.balanceOf(address(router)), 23);
        assertEq(output.balanceOf(address(engine)), 29);
        assertEq(address(router).balance, 41);
        assertEq(address(engine).balance, 43);
        assertEq(input.allowance(payer, address(router)), 0);
        assertEq(input.allowance(address(engine), address(v)), 0);
        assertEq(input.allowance(address(router), address(engine)), 0);
        ExecutionReceipt memory expected = ExecutionReceipt(
            strategy ? order.orderHash : bytes32(0),
            strategy ? order.executionKey : bytes32(0),
            keccak256(route),
            payer,
            recipient,
            address(input),
            address(output),
            amount,
            strategy ? strategyHash : spotHash,
            address(output),
            gross,
            fee,
            net
        );
        assertEq(abi.encode(r), abi.encode(expected), "receipt differs from actual cash movements");
        _assertSettlementEvent(vm.getRecordedLogs(), expected);
    }

    function testNativeRecipientFailureAlsoRevertsWrappedFeeAndUnwrap() public {
        RejectNative receiver = new RejectNative();
        ResolvedExecution memory req = _order(AMOUNT, AMOUNT - FEE);
        req.tokenOut = router.NATIVE();
        req.recipient = address(receiver);
        bytes memory nativeRoute = routeFor(address(input), address(wrapped), B.candidate(1, address(v), 1), 0);
        _seedWrappedDust();
        bytes32 beforeState = _snapshot();
        bytes32 beforeWrapped = _wrappedSnapshot();
        vm.prank(address(manager));
        vm.expectRevert(AggregatorRouter.NativePaymentFailed.selector);
        router.executeOrder(req, nativeRoute);
        assertEq(_snapshot(), beforeState);
        assertEq(_wrappedSnapshot(), beforeWrapped, "wrapped fee or withdrawal survived failure");
        assertEq(address(receiver).balance, 0);
    }

    function testFuzzNativeFundingPreservesHistoricalBalances(uint96 rawAmount, uint8 rawMode) public {
        uint256 amount = bound(rawAmount, 1, 1e21);
        uint8 mode = uint8(bound(rawMode, 0, 2));
        _seedWrappedDust();
        SwapRequest memory req = _spot(amount, amount);
        req.tokenIn = router.NATIVE();
        bytes memory nativeRoute = routeFor(address(wrapped), address(output), B.candidate(1, address(v), mode), 0);
        uint256 userBefore = user.balance;
        uint256 venueBefore = wrapped.balanceOf(address(v));
        vm.prank(user);
        ExecutionReceipt memory r = router.swap{value: amount}(req, nativeRoute);
        assertEq(userBefore - user.balance, amount);
        assertEq(wrapped.balanceOf(address(v)) - venueBefore, amount);
        assertEq(wrapped.balanceOf(address(router)), 47);
        assertEq(wrapped.balanceOf(address(engine)), 53);
        assertEq(address(router).balance, 41);
        assertEq(address(engine).balance, 43);
        assertEq(output.balanceOf(address(router)), 23);
        assertEq(output.balanceOf(address(engine)), 29);
        assertEq(output.balanceOf(recipient), 31 + amount);
        assertEq(wrapped.allowance(address(engine), address(v)), 0);
        assertEq(r.tokenIn, router.NATIVE());
        assertEq(r.payer, user);
        assertEq(r.amountIn, amount);
        assertEq(r.netAmountOut, amount);
    }

    function testNativeInputValueMustMatchExactly() public {
        _seedWrappedDust();
        SwapRequest memory req = _spot(AMOUNT, AMOUNT);
        req.tokenIn = router.NATIVE();
        bytes memory nativeRoute = routeFor(address(wrapped), address(output), B.candidate(1, address(v), 1), 0);
        bytes32 beforeState = _snapshot();
        bytes32 beforeWrapped = _wrappedSnapshot();
        uint256[2] memory values = [AMOUNT - 1, AMOUNT + 1];
        for (uint256 i; i < values.length; ++i) {
            vm.prank(user);
            vm.expectRevert(AggregatorRouter.InvalidNativeValue.selector);
            router.swap{value: values[i]}(req, nativeRoute);
            assertEq(_snapshot(), beforeState);
            assertEq(_wrappedSnapshot(), beforeWrapped);
        }
    }

    function testNativePayoutCannotReenterEitherRouterEntry() public {
        SwapRequest memory nestedSpot = _spot(1, 1);
        ResolvedExecution memory nestedOrder = _order(1, 1);
        bytes[2] memory calls = [
            abi.encodeCall(router.swap, (nestedSpot, route)), abi.encodeCall(router.executeOrder, (nestedOrder, route))
        ];
        bytes memory nativeRoute = routeFor(address(input), address(wrapped), B.candidate(1, address(v), 1), 0);
        for (uint256 i; i < calls.length; ++i) {
            SettlementReentryReceiver receiver = new SettlementReentryReceiver(address(router), calls[i]);
            SwapRequest memory req = _spot(AMOUNT, AMOUNT);
            req.tokenOut = router.NATIVE();
            req.recipient = address(receiver);
            _approveInput(user, AMOUNT);
            vm.prank(user);
            ExecutionReceipt memory receipt = router.swap(req, nativeRoute);
            assertFalse(receiver.reentrySucceeded());
            assertEq(
                receiver.reentryResult(),
                abi.encodeWithSelector(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector)
            );
            assertEq(receiver.payments(), 1);
            assertEq(address(receiver).balance, AMOUNT);
            assertEq(receipt.netAmountOut, AMOUNT);
            assertEq(receipt.tokenOut, router.NATIVE());
            assertEq(receipt.feeToken, address(wrapped));
            assertEq(address(router).balance, 41);
        }
    }

    function _approveInput(address payer, uint256 amount) private {
        vm.prank(payer);
        input.approve(address(router), amount);
    }

    function _seedWrappedDust() private {
        wrapped.deposit{value: 100}();
        wrapped.transfer(address(router), 47);
        wrapped.transfer(address(engine), 53);
    }

    function _spot(uint256 amount, uint256 minimum) private view returns (SwapRequest memory) {
        return swapReq(address(input), address(output), amount, minimum);
    }

    function _order(uint256 amount, uint256 minimum) private view returns (ResolvedExecution memory req) {
        req = orderReq(amount, minimum);
        req.tokenIn = address(input);
        req.tokenOut = address(output);
    }

    /// @dev Includes finite allowances, supply, venue mutations and every affected actor.
    function _snapshot() private view returns (bytes32) {
        address[7] memory actors =
            [user, address(manager), address(router), address(engine), address(v), treasury, recipient];
        uint256[21] memory balances;
        for (uint256 i; i < actors.length; ++i) {
            balances[i * 3] = input.balanceOf(actors[i]);
            balances[i * 3 + 1] = output.balanceOf(actors[i]);
            balances[i * 3 + 2] = actors[i].balance;
        }
        return keccak256(
            abi.encode(
                balances,
                input.totalSupply(),
                output.totalSupply(),
                input.allowance(user, address(router)),
                input.allowance(address(manager), address(router)),
                input.allowance(address(engine), address(v)),
                input.allowance(address(router), address(engine)),
                v.calls(),
                v.lastInput()
            )
        );
    }

    function _wrappedSnapshot() private view returns (bytes32) {
        return keccak256(
            abi.encode(
                wrapped.balanceOf(address(router)),
                wrapped.balanceOf(address(engine)),
                wrapped.balanceOf(address(v)),
                wrapped.balanceOf(treasury),
                wrapped.totalSupply(),
                address(wrapped).balance
            )
        );
    }

    function _assertSettlementEvent(Vm.Log[] memory logs, ExecutionReceipt memory expected) private view {
        bytes32 topic = keccak256(
            "ExecutionSettled(bytes32,bytes32,bytes32,(bytes32,bytes32,bytes32,address,address,address,address,uint256,bytes32,address,uint256,uint256,uint256))"
        );
        uint256 matches;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(router) || logs[i].topics[0] != topic) continue;
            ++matches;
            assertEq(logs[i].topics.length, 4);
            assertEq(logs[i].topics[1], expected.orderHash);
            assertEq(logs[i].topics[2], expected.executionKey);
            assertEq(logs[i].topics[3], expected.routeHash);
            assertEq(logs[i].data, abi.encode(expected), "event differs from receipt and cash movements");
        }
        assertEq(matches, 1, "exactly one settlement event required");
    }
}
