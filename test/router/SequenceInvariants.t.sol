// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {
    MergeJITFixture,
    B,
    SwapRequest,
    ExecutionReceipt,
    RouterEngine,
    AggregatorRouter
} from "../helpers/MergeJITFixture.sol";
import {VenueMock} from "../helpers/Mocks.sol";

/// @dev Two bounded route templates reuse the same proxies, funds and venues throughout each sequence.
contract SwapSequenceHandler is MergeJITFixture {
    Snapshot private initialState;
    uint256 public actions;
    uint256 public successfulSwaps;
    uint256 public expectedReverts;
    uint256 public directSwaps;
    uint256 public mergedSwaps;
    uint256 public modeledSpent;
    uint256 public modeledReceived;

    function setUp() public override {
        super.setUp();
        vm.startPrank(user);
        a.approve(address(router), 0);
        b.approve(address(router), 0);
        vm.stopPrank();
        initialState = _snapshot();
    }

    function exercise(Scenario memory raw, bool merged, uint8 rawFault, uint8 rawPayment) external {
        Scenario memory s = _sequenceScenario(raw);
        _prepare(s);
        ++actions;
        uint256 output = merged ? _merged(s, rawFault % 4) : _direct(s, rawFault % 2, rawPayment % 3);
        // The oracle is the bounded arithmetic model, never the receipt's reported output.
        modeledSpent += s.amount;
        modeledReceived += output;
        ++successfulSwaps;
        assertAccounting();
    }

    function _sequenceScenario(Scenario memory s) private pure returns (Scenario memory) {
        s = _boundedScenario(s);
        // A covers zero/rounding boundaries. Here every hop must run to reach the intended failure.
        s.amount = bound(s.amount, 1e6, 1e24);
        s.splitBps = uint16(bound(s.splitBps, 1, 9999));
        s.jitBps = uint16(bound(s.jitBps, 1, 9999));
        s.firstRate = uint16(bound(s.firstRate, 1000, 30_000));
        s.secondRate = uint16(bound(s.secondRate, 1000, 30_000));
        s.baselineSwapRate = uint16(bound(s.baselineSwapRate, 1000, 30_000));
        s.candidateSwapRate = uint16(bound(s.candidateSwapRate, 1000, 30_000));
        s.tailRate = uint16(bound(s.tailRate, 1000, 30_000));
        return s;
    }

    function _merged(Scenario memory s, uint8 fault) private returns (uint256) {
        Expected memory e = _expected(s);
        assertGt(e.jitInput, 0);
        assertGt(e.tailInput, 0);
        assertGt(e.gross, 0);
        bytes memory route = _route(s);
        SwapRequest memory request = swapReq(address(a), address(c), s.amount, e.gross);
        VenueMock selected = e.candidateWins ? challenger : v3;
        bytes memory expectedError;
        if (fault == 0) {
            v3.setQuoteBehavior(1, false);
            expectedError =
                abi.encodeWithSelector(RouterEngine.QuoteFailed.selector, uint16(2), uint16(s.baselineSandbox ? 2 : 1));
        } else if (fault == 1) {
            selected.setSwapBehavior(true, 0);
            uint16 adapterId = (e.candidateWins ? s.candidateSandbox : s.baselineSandbox) ? 2 : 1;
            expectedError = abi.encodeWithSelector(
                RouterEngine.ExecutorFailed.selector, uint16(2), uint8(e.candidateWins ? 1 : 0), adapterId
            );
        } else if (fault == 2) {
            tail.setSwapBehavior(true, 0);
            expectedError = abi.encodeWithSelector(RouterEngine.ExecutorFailed.selector, uint16(3), uint8(0), uint16(1));
        } else {
            request.minAmountOut = e.gross + 1;
            expectedError = abi.encodeWithSelector(AggregatorRouter.MinOutNotMet.selector, e.gross, e.gross + 1);
        }
        Snapshot memory before_ = _snapshot();
        _reject(request, route, expectedError);
        _assertSnapshot(before_);

        // Clear only the injected external fault, without resetting proxy, token or allowance state.
        if (fault == 0) v3.setQuoteBehavior(0, s.baselineSandbox);
        else if (fault == 1) selected.setSwapBehavior(false, 0);
        else if (fault == 2) tail.setSwapBehavior(false, 0);
        ExecutionReceipt memory receipt = _execute(s, e.gross);
        _assertSuccess(s, e, before_, receipt);
        ++mergedSwaps;
        return e.gross;
    }

    function _direct(Scenario memory s, uint8 fault, uint8 payment) private returns (uint256 output) {
        output = s.amount * s.tailRate / 10_000;
        bytes memory route = routeFor(address(a), address(c), B.candidate(1, address(tail), payment), 0);
        SwapRequest memory request = swapReq(address(a), address(c), s.amount, output);
        bytes memory expectedError;
        if (fault == 0) {
            tail.setSwapBehavior(true, 0);
            expectedError = abi.encodeWithSelector(RouterEngine.ExecutorFailed.selector, uint16(0), uint8(0), uint16(1));
        } else {
            request.minAmountOut = output + 1;
            expectedError = abi.encodeWithSelector(AggregatorRouter.MinOutNotMet.selector, output, output + 1);
        }
        Snapshot memory before_ = _snapshot();
        _reject(request, route, expectedError);
        _assertSnapshot(before_);
        if (fault == 0) tail.setSwapBehavior(false, 0);
        request.minAmountOut = output;
        vm.prank(user);
        ExecutionReceipt memory receipt = router.swap(request, route);
        assertEq(receipt.routeHash, keccak256(route));
        assertEq(receipt.amountIn, s.amount);
        assertEq(receipt.grossAmountOut, output);
        assertEq(receipt.netAmountOut, output);
        assertEq(receipt.feeAmount, 0);
        before_.balances[0][0] -= s.amount;
        before_.balances[2][1] += output;
        // Holder 9 is the remainder venue reused by the direct route.
        before_.balances[0][9] += s.amount;
        before_.balances[2][9] -= output;
        ++before_.calls[4];
        before_.inputs[4] = s.amount;
        before_.allowance -= s.amount;
        _assertSnapshot(before_);
        ++directSwaps;
    }

    function _reject(SwapRequest memory request, bytes memory route, bytes memory expectedError) private {
        bytes memory callData = abi.encodeCall(router.swap, (request, route));
        vm.prank(user);
        (bool ok, bytes memory result) = address(router).call(callData);
        assertFalse(ok, "the injected failure must be reached");
        assertEq(result, expectedError, "unrelated funding or state failures must not count as expected failures");
        ++expectedReverts;
    }

    function assertAccounting() public view {
        Snapshot memory current = _snapshot();
        assertEq(successfulSwaps, actions);
        assertEq(expectedReverts, actions);
        assertEq(directSwaps + mergedSwaps, actions);
        assertEq(current.allowance, actions == 0 ? 0 : 17, "each action grants only its finite input plus 17");
        for (uint256 t; t < 3; ++t) {
            uint256 initialTotal;
            uint256 currentTotal;
            for (uint256 h; h < 10; ++h) {
                initialTotal += initialState.balances[t][h];
                currentTotal += current.balances[t][h];
                if (h < 5) {
                    uint256 expected = initialState.balances[t][h];
                    if (t == 0 && h == 0) expected -= modeledSpent;
                    if (t == 2 && h == 1) expected += modeledReceived;
                    assertEq(current.balances[t][h], expected, "cumulative funds and historical balance isolation");
                }
            }
            assertEq(currentTotal, initialTotal, "token conservation across users, proxies and venues");
        }
        _assertIdle();
    }
}

contract RouterSequenceInvariantTest is Test {
    SwapSequenceHandler private handler;

    function setUp() public {
        handler = new SwapSequenceHandler();
        handler.setUp();
        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = SwapSequenceHandler.exercise.selector;
        targetSelector(FuzzSelector(address(handler), selectors));
    }

    function invariantFundsAndContextRemainIsolatedAcrossSwaps() public view {
        handler.assertAccounting();
    }

    function testDirectMergeDirectSequenceAcrossPaymentAndQuoteModes() public {
        MergeJITFixture.Scenario memory s = MergeJITFixture.Scenario(
            20_003, 3333, 6001, 10_100, 19_900, 10_000, 12_000, 9_000, 11_000, 13_000, 100, false, true
        );
        for (uint8 fault; fault < 4; ++fault) {
            s.amount += 137;
            s.baselineSandbox = fault & 1 != 0;
            s.candidateSandbox = fault & 2 != 0;
            s.candidateQuoteRate = fault & 1 == 0 ? 12_000 : 9_000;
            handler.exercise(s, false, fault, fault % 3);
            handler.exercise(s, true, fault, 0);
            handler.exercise(s, false, fault + 1, (fault + 1) % 3);
        }
        assertEq(handler.actions(), 12);
        assertEq(handler.expectedReverts(), 12);
        assertEq(handler.successfulSwaps(), 12);
        assertEq(handler.directSwaps(), 8);
        assertEq(handler.mergedSwaps(), 4);
        handler.assertAccounting();
    }
}
