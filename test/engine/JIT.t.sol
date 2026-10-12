// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {RouterTestBase, B, ExecutionReceipt, RouterEngine, IAdapterRegistry} from "../helpers/RouterTestBase.sol";

contract EngineJITTest is RouterTestBase {
    function testThresholdCannotOverflowOnHugeQuotes() public {
        v.setQuoteBehavior(5, false);
        v2.setQuoteBehavior(5, false);
        v.configure(type(uint256).max - 1, 10_000);
        v2.configure(type(uint256).max, 10_000);
        run(jit(1, 1, 0), 10, 10);
        assertEq(v2.calls(), 1);
        run(jit(1, 1, type(uint16).max), 10, 10);
        assertEq(v.calls(), 1);
    }

    function testEqualQuoteKeepsBaseline() public {
        run(jit(1, 1, 0), 1000, 1000);
        assertEq(v.calls(), 1);
        assertEq(v2.calls(), 0);
    }

    function testThresholdUsesBaselineAndStableTie() public {
        v.configure(10_000, 10_000);
        v2.configure(10_100, 10_050);
        v3.configure(10_105, 10_040);
        bytes memory payload = abi.encodePacked(
            B.candidate(1, address(v), 0),
            uint8(2),
            B.candidate(1, address(v2), 0),
            B.candidate(1, address(v3), 0),
            uint16(100)
        );
        ExecutionReceipt memory r = run(routeFor(address(a), address(b), payload, 1), 100_000, 1);
        assertEq(v3.calls(), 1);
        assertEq(v2.calls(), 0);
        assertEq(r.netAmountOut, 100_400);
        v3.configure(10_100, 10_040);
        run(routeFor(address(a), address(b), payload, 1), 100_000, 1);
        assertEq(v2.calls(), 1);
        assertEq(v3.calls(), 1);
    }

    function testThresholdExactIntegerBoundary() public {
        v2.configure(10_001, 10_001);
        run(jit(1, 1, 1), 10_000, 1);
        assertEq(v2.calls(), 1);
        run(jit(1, 1, 2), 10_000, 1);
        assertEq(v.calls(), 1);
    }

    function testCandidatesAllReceiveSameActualAmount() public {
        v2.configure(11_000, 11_000);
        v3.configure(12_000, 12_000);
        bytes memory payload = abi.encodePacked(
            B.candidate(1, address(v), 0),
            uint8(2),
            B.candidate(1, address(v2), 0),
            B.candidate(1, address(v3), 0),
            uint16(0)
        );
        ExecutionReceipt memory r = run(routeFor(address(a), address(b), payload, 1), 100, 120);
        assertEq(r.netAmountOut, 120);
        assertEq(v3.lastInput(), 100);
    }

    function testCandidateFailuresSkippedIncludingGasAndReturndataBomb() public {
        for (uint8 i = 1; i <= 4; ++i) {
            v2.setQuoteBehavior(i, false);
            run(jit(1, 1, 0), 1000, 1000);
        }
        assertEq(v.calls(), 4);
        assertEq(v2.calls(), 0);
    }

    function testBaselineFailureReverts() public {
        v.setQuoteBehavior(1, false);
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.QuoteFailed.selector, uint16(0), uint16(1)));
        run(jit(1, 1, 0), 100, 1);
        assertEq(v.calls(), 0);
        assertEq(v2.calls(), 0);
    }

    function testWinnerFailureNeverFallsBack() public {
        v2.configure(11_000, 11_000);
        v2.setSwapBehavior(true, 0);
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.ExecutorFailed.selector, uint16(0), uint8(1), uint16(1)));
        run(jit(1, 1, 0), 100, 1);
        assertEq(v.calls(), 0);
        assertEq(v2.calls(), 0);
    }

    function testActualOutputMayBeLessThanQuote() public {
        v2.configure(12_000, 9_000);
        ExecutionReceipt memory r = run(jit(1, 1, 0), 1000, 900);
        assertEq(r.netAmountOut, 900);
    }

    function testSandboxRollsBackMutatingQuotes() public {
        v.setQuoteBehavior(0, true);
        v2.setQuoteBehavior(0, true);
        v2.configure(11_000, 11_000);
        run(jit(2, 2, 0), 1000, 1100);
        assertEq(v.quoteCalls(), 0);
        assertEq(v2.quoteCalls(), 0);
        assertEq(v2.calls(), 1);
    }

    function testSandboxSpoofedRevertNotAccepted() public {
        v2.setQuoteBehavior(3, false);
        run(jit(2, 2, 0), 1000, 1000);
        assertEq(v.calls(), 1);
        assertEq(v2.calls(), 0);
    }

    function testStaticQuoterCannotMutate() public {
        v2.setQuoteBehavior(0, true);
        v2.configure(11_000, 11_000);
        run(jit(1, 1, 0), 1000, 1000);
        assertEq(v.calls(), 1);
        assertEq(v2.quoteCalls(), 0);
    }

    function testSandboxCannotBeEnteredExternally() public {
        vm.expectRevert(RouterEngine.InvalidSandbox.selector);
        engine.quoteSandbox(address(quoter), address(a), address(b), 100, "", 100_000);
    }

    function testDisabledCandidateRejectsWholeProgram() public {
        registry.disable(2);
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.InvalidAdapter.selector, uint16(2)));
        run(jit(1, 2, 0), 100, 1);
        assertEq(v.calls(), 0);
    }

    function testChangedCodehashRejectedEvenForFixedSwap() public {
        IAdapterRegistry.AdapterEntry memory e = registry.getAdapter(1);
        e.executorCodehash = bytes32(uint256(42));
        registry.set(1, e);
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.InvalidAdapter.selector, uint16(1)));
        run(fixedRoute(0), 100, 1);
    }

    function testFixedSwapDoesNotQuote() public {
        v.setQuoteBehavior(1, true);
        run(fixedRoute(0), 100, 100);
        assertEq(v.quoteCalls(), 0);
    }

    function testZeroCandidatesUsesBaseline() public {
        bytes memory payload = abi.encodePacked(B.candidate(1, address(v), 0), uint8(0), uint16(0));
        run(routeFor(address(a), address(b), payload, 1), 100, 100);
        assertEq(v.calls(), 1);
    }
}
