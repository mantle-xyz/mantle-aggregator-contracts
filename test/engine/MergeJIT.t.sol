// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {MergeJITFixture, ExecutionReceipt, RouterEngine, AggregatorRouter} from "../helpers/MergeJITFixture.sol";

contract EngineMergeJITTest is MergeJITFixture {
    function testFuzzSplitMergeJITSettlement(Scenario memory raw) public {
        _checkScenario(_boundedScenario(raw));
    }

    function testStaticQuotesReceiveMergedActualAmount() public {
        Scenario memory s = _defaultScenario();
        s.candidateSandbox = false;
        _checkScenario(s);
    }

    function testSandboxQuotesReceiveMergedActualAmountAndRollBackMutations() public {
        Scenario memory s = _defaultScenario();
        s.baselineSandbox = true;
        _checkScenario(s);
    }

    function testStaticBaselineAndSandboxCandidateReceiveMergedActualAmount() public {
        _checkScenario(_defaultScenario());
    }

    function testSandboxBaselineAndStaticCandidateReceiveMergedActualAmount() public {
        Scenario memory s = _defaultScenario();
        s.baselineSandbox = true;
        s.candidateSandbox = false;
        _checkScenario(s);
    }

    function testQuoteImprovementBelowThresholdKeepsBaseline() public {
        Scenario memory s = _defaultScenario();
        s.threshold = 2001;
        assertFalse(_expected(s).candidateWins);
        _checkScenario(s);
    }

    function testEqualQuotesKeepBaseline() public {
        Scenario memory s = _defaultScenario();
        s.candidateQuoteRate = s.baselineQuoteRate;
        s.threshold = 0;
        assertFalse(_expected(s).candidateWins);
        _checkScenario(s);
    }

    function testWinningQuoteCanExecuteBelowBaselineQuote() public {
        Scenario memory s = _defaultScenario();
        s.candidateSwapRate = 5_000;
        Expected memory e = _expected(s);
        assertTrue(e.candidateWins);
        assertLt(e.jitOutput, e.jitInput * s.baselineQuoteRate / 10_000);
        _checkScenario(s);
    }

    function testZeroUpstreamInputStillMergesOtherBranch() public {
        Scenario memory s = _defaultScenario();
        s.amount = 1;
        s.secondRate = 20_000;
        assertEq(_expected(s).firstInput, 0);
        _checkScenario(s);
    }

    function testZeroUpstreamOutputStillMergesOtherBranch() public {
        Scenario memory s = _defaultScenario();
        s.firstRate = 0;
        assertGt(_expected(s).firstInput, 0);
        assertEq(_expected(s).firstOutput, 0);
        _checkScenario(s);
    }

    function testZeroMergedAmountSkipsJITAndRemainderThenRollsBackAtSettlement() public {
        Scenario memory s = _defaultScenario();
        s.firstRate = 0;
        s.secondRate = 0;
        Expected memory e = _expected(s);
        assertEq(e.jitInput, 0);
        assertEq(e.tailInput, 0);
        // The rejected settlement rolls counters back, so observe skipped calls directly.
        vm.expectCall(address(v3), abi.encodeCall(v3.swap, (address(b), address(c), 0, uint8(1))), uint64(0));
        vm.expectCall(
            address(challenger), abi.encodeCall(challenger.swap, (address(b), address(c), 0, uint8(2))), uint64(0)
        );
        vm.expectCall(address(tail), abi.encodeCall(tail.swap, (address(b), address(c), 0, uint8(1))), uint64(0));
        vm.expectCall(address(v), abi.encodeCall(v.swap, (address(a), address(b), e.firstInput, uint8(0))), uint64(2));
        vm.expectCall(
            address(v2), abi.encodeCall(v2.swap, (address(a), address(b), e.secondInput, uint8(1))), uint64(2)
        );
        _checkScenario(s);
        _checkScenario(_defaultScenario());
    }

    function testRoundedZeroJITLeavesFullMergedAmountForRemainder() public {
        Scenario memory s = _defaultScenario();
        s.amount = 1;
        s.secondRate = 10_000;
        assertEq(_expected(s).jitInput, 0);
        assertEq(_expected(s).tailInput, 1);
        _checkScenario(s);
    }

    function testZeroRemaindersSkipUpstreamAndLastHop() public {
        Scenario memory s = _defaultScenario();
        s.splitBps = 10_000;
        s.jitBps = 10_000;
        assertEq(_expected(s).secondInput, 0);
        assertEq(_expected(s).tailInput, 0);
        _checkScenario(s);
    }

    function testStaticBaselineQuoteFailureAfterUpstreamSwapsRollsBackAndRecovers() public {
        _checkBaselineFailure(false);
    }

    function testSandboxBaselineQuoteFailureAfterUpstreamSwapsRollsBackAndRecovers() public {
        _checkBaselineFailure(true);
    }

    function _checkBaselineFailure(bool sandbox) private {
        Scenario memory s = _defaultScenario();
        s.baselineSandbox = sandbox;
        _prepare(s);
        v3.setQuoteBehavior(1, sandbox);
        _expectFailureAndRecoverySwaps(_expected(s), 0);
        Snapshot memory before_ = _snapshot();
        vm.expectRevert(
            abi.encodeWithSelector(RouterEngine.QuoteFailed.selector, uint16(2), sandbox ? uint16(2) : uint16(1))
        );
        _execute(s, 1);
        _assertSnapshot(before_);
        _checkScenario(s);
    }

    function testWinnerExecutionFailureRollsBackWithoutFallbackAndRecovers() public {
        Scenario memory s = _defaultScenario();
        _prepare(s);
        assertTrue(_expected(s).candidateWins);
        challenger.setSwapBehavior(true, 0);
        _expectFailureAndRecoverySwaps(_expected(s), 1);
        Snapshot memory before_ = _snapshot();
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.ExecutorFailed.selector, uint16(2), uint8(1), uint16(2)));
        _execute(s, 1);
        _assertSnapshot(before_);
        challenger.setSwapBehavior(false, 0);
        _checkScenario(s);
    }

    function testFourthHopFailureRollsBackWinningJITAndRecovers() public {
        Scenario memory s = _defaultScenario();
        _prepare(s);
        tail.setSwapBehavior(true, 0);
        _expectFailureAndRecoverySwaps(_expected(s), 2);
        Snapshot memory before_ = _snapshot();
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.ExecutorFailed.selector, uint16(3), uint8(0), uint16(1)));
        _execute(s, 1);
        _assertSnapshot(before_);
        tail.setSwapBehavior(false, 0);
        _checkScenario(s);
    }

    function testFinalMinimumRollsBackAllHopsAndRecovers() public {
        Scenario memory s = _defaultScenario();
        _prepare(s);
        Expected memory e = _expected(s);
        _expectFailureAndRecoverySwaps(e, 2);
        Snapshot memory before_ = _snapshot();
        vm.expectRevert(abi.encodeWithSelector(AggregatorRouter.MinOutNotMet.selector, e.gross, e.gross + 1));
        _execute(s, e.gross + 1);
        _assertSnapshot(before_);
        _checkScenario(s);
    }

    function _expectFailureAndRecoverySwaps(Expected memory e, uint8 reached) private {
        // Counts span the failed attempt and immediate recovery. Call expectations survive EVM rollback.
        vm.expectCall(address(v), abi.encodeCall(v.swap, (address(a), address(b), e.firstInput, uint8(0))), uint64(2));
        vm.expectCall(
            address(v2), abi.encodeCall(v2.swap, (address(a), address(b), e.secondInput, uint8(1))), uint64(2)
        );
        vm.expectCall(address(v3), abi.encodeCall(v3.swap, (address(b), address(c), e.jitInput, uint8(1))), uint64(0));
        vm.expectCall(
            address(challenger),
            abi.encodeCall(challenger.swap, (address(b), address(c), e.jitInput, uint8(2))),
            reached >= 1 ? uint64(2) : uint64(1)
        );
        vm.expectCall(
            address(tail),
            abi.encodeCall(tail.swap, (address(b), address(c), e.tailInput, uint8(1))),
            reached >= 2 ? uint64(2) : uint64(1)
        );
    }

    function _checkScenario(Scenario memory s) internal {
        _prepare(s);
        Expected memory e = _expected(s);
        Snapshot memory before_ = _snapshot();
        _expectQuotes(e);
        if (e.gross == 0) {
            // Router requires a positive minimum, so an all-zero route must never settle.
            vm.expectRevert(abi.encodeWithSelector(AggregatorRouter.MinOutNotMet.selector, 0, 1));
            _execute(s, 1);
            _assertSnapshot(before_);
        } else {
            ExecutionReceipt memory receipt = _execute(s, e.gross);
            _assertSuccess(s, e, before_, receipt);
        }
    }
}
