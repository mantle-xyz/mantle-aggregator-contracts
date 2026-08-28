// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IAccessManaged} from "@openzeppelin/contracts/access/manager/IAccessManaged.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";

import {MantleAggregatorRouter} from "../src/MantleAggregatorRouter.sol";
import {RouterAccessManager} from "../src/RouterAccessManager.sol";
import {Candidate, SwapParams, IMantleAggregatorRouter} from "../src/interfaces/IMantleAggregatorRouter.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockAdapter, MockVenue, PoisonBalanceToken, OverlongBalanceToken, NoReturnERC20} from "./mocks/MockAdapter.sol";
import {MockWrappedNative} from "./mocks/MockWrappedNative.sol";

contract MantleAggregatorRouterV2 is MantleAggregatorRouter {
    function version() external pure returns (uint256) {
        return 2;
    }
}

contract MantleAggregatorRouterTest is Test {
    uint256 private constant AMOUNT_IN = 100 ether;
    uint256 private constant MIN_OUT = 90 ether;
    /// @dev Sentinel bound proving the 300,000-byte Adapter revert is never copied.
    /// Not copying costs roughly 610,000 gas; a full copy adds about 200,000 more for
    /// memory expansion alone, so any bound between the two detects the regression.
    /// 800,000 is chosen over a tighter bound so ordinary codegen drift does not
    /// produce false failures while the copy regression still overshoots it.
    uint256 private constant REVERT_BOMB_GAS_LIMIT = 800_000;

    address private user = makeAddr("user");
    address private recipient = makeAddr("recipient");

    RouterAccessManager private manager;
    MantleAggregatorRouter private implementation;
    MantleAggregatorRouter private router;
    MockERC20 private tokenIn;
    MockERC20 private tokenOut;
    MockWrappedNative private wrappedNative;
    MockAdapter private adapter0;
    MockAdapter private adapter1;
    MockAdapter private adapter2;
    MockVenue private venue0;
    MockVenue private venue1;
    MockVenue private venue2;

    function setUp() external {
        manager = new RouterAccessManager(address(this), 10 minutes);
        implementation = new MantleAggregatorRouter();
        wrappedNative = new MockWrappedNative();
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(implementation),
            abi.encodeCall(MantleAggregatorRouter.initialize, (address(manager), address(wrappedNative)))
        );
        router = MantleAggregatorRouter(payable(address(proxy)));

        tokenIn = new MockERC20("Input", "IN");
        tokenOut = new MockERC20("Output", "OUT");
        adapter0 = new MockAdapter(address(router));
        adapter1 = new MockAdapter(address(router));
        adapter2 = new MockAdapter(address(router));
        venue0 = new MockVenue();
        venue1 = new MockVenue();
        venue2 = new MockVenue();

        router.setAdapterEnabled(address(adapter0), true);
        router.setAdapterEnabled(address(adapter1), true);
        router.setAdapterEnabled(address(adapter2), true);

        tokenIn.mint(user, 10_000 ether);
        vm.prank(user);
        tokenIn.approve(address(router), type(uint256).max);
    }

    function test_swapViaCandidate_preservesRouterAndAdapterDust() external {
        tokenIn.mint(address(router), 7);
        tokenIn.mint(address(adapter0), 3);
        adapter0.configure(0, 120 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);

        vm.expectEmit(true, true, true, true, address(router));
        emit IMantleAggregatorRouter.RouteExecuted(
            bytes32("direct"), user, recipient, address(tokenIn), address(tokenOut), AMOUNT_IN, 120 ether, 0
        );
        vm.prank(user);
        uint256 amountOut = router.swapViaCandidate(_params(bytes32("direct")), _candidate(0));

        assertEq(amountOut, 120 ether);
        assertEq(tokenIn.balanceOf(address(router)), 7);
        assertEq(tokenIn.balanceOf(address(adapter0)), 3);
        assertEq(tokenOut.balanceOf(recipient), 120 ether);
    }

    function test_swapBestOf_selectsHighestExecutionTimeQuote() external {
        adapter0.configure(100 ether, 100 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        adapter1.configure(130 ether, 130 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        adapter2.configure(120 ether, 120 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);

        Candidate[] memory candidates = _threeCandidates();
        vm.expectEmit(true, true, true, true, address(router));
        emit IMantleAggregatorRouter.CandidatesEvaluated(
            bytes32("best"), _array3(100 ether, 130 ether, 120 ether), 0x3f01
        );
        vm.expectEmit(true, true, true, true, address(router));
        emit IMantleAggregatorRouter.RouteExecuted(
            bytes32("best"), user, recipient, address(tokenIn), address(tokenOut), AMOUNT_IN, 130 ether, 1
        );
        vm.prank(user);
        uint256 amountOut = router.swapBestOf(_params(bytes32("best")), candidates);

        assertEq(amountOut, 130 ether);
        assertEq(adapter0.execCount(), 0);
        assertEq(adapter1.execCount(), 1);
        assertEq(adapter2.execCount(), 0);
    }

    function test_swapBestOf_tieBreaksByLowerCalldataIndex() external {
        adapter0.configure(120 ether, 111 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        adapter1.configure(120 ether, 119 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        Candidate[] memory candidates = new Candidate[](2);
        candidates[0] = _candidate(0);
        candidates[1] = _candidate(1);

        vm.prank(user);
        uint256 amountOut = router.swapBestOf(_params(bytes32("tie")), candidates);
        assertEq(amountOut, 111 ether);
        assertEq(adapter0.execCount(), 1);
        assertEq(adapter1.execCount(), 0);
    }

    function test_quoteRevertIsCandidateLevelFailure() external {
        adapter0.configure(200 ether, 0, MockAdapter.QuoteMode.Revert, MockAdapter.ExecMode.Success);
        Candidate[] memory candidates = new Candidate[](1);
        candidates[0] = _candidate(0);

        vm.expectRevert(IMantleAggregatorRouter.NoEligibleCandidate.selector);
        vm.prank(user);
        router.swapBestOf(_params(bytes32("bad-quotes")), candidates);
    }

    function test_malformedTypedQuoteRevertsAtRegisteredAdapterBoundary() external {
        adapter0.configure(200 ether, 0, MockAdapter.QuoteMode.Empty, MockAdapter.ExecMode.Success);
        Candidate[] memory candidates = new Candidate[](1);
        candidates[0] = _candidate(0);

        vm.expectRevert();
        vm.prank(user);
        router.swapBestOf(_params(bytes32("malformed-quote")), candidates);
    }

    function test_typedQuoteAcceptsTrailingAbiDataFromRegisteredAdapter() external {
        adapter0.configure(120 ether, 120 ether, MockAdapter.QuoteMode.Overlong, MockAdapter.ExecMode.Success);
        Candidate[] memory candidates = new Candidate[](1);
        candidates[0] = _candidate(0);

        vm.prank(user);
        uint256 amountOut = router.swapBestOf(_params(bytes32("trailing-quote")), candidates);
        assertEq(amountOut, 120 ether);
    }

    function test_quotesBelowMinimumProduceNoEligibleCandidate() external {
        adapter0.configure(80 ether, 0, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        adapter1.configure(89 ether, 0, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        Candidate[] memory candidates = new Candidate[](2);
        candidates[0] = _candidate(0);
        candidates[1] = _candidate(1);

        vm.expectRevert(IMantleAggregatorRouter.NoEligibleCandidate.selector);
        vm.prank(user);
        router.swapBestOf(_params(bytes32("below")), candidates);
    }

    function test_disabledCandidateIsSkippedWithoutQuote() external {
        router.setAdapterEnabled(address(adapter0), false);
        adapter0.configure(200 ether, 200 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        adapter1.configure(110 ether, 110 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        Candidate[] memory candidates = new Candidate[](2);
        candidates[0] = _candidate(0);
        candidates[1] = _candidate(1);

        vm.expectEmit(true, true, true, true, address(router));
        emit IMantleAggregatorRouter.CandidatesEvaluated(bytes32("disabled"), _array2(0, 110 ether), 0x0d01);
        vm.prank(user);
        uint256 amountOut = router.swapBestOf(_params(bytes32("disabled")), candidates);
        assertEq(amountOut, 110 ether);
        assertEq(adapter0.quoteCount(), 0);
    }

    function test_candidatesEvaluatedDistinguishesDisabledFailedAndReturnedQuotes() external {
        router.setAdapterEnabled(address(adapter0), false);
        adapter0.configure(200 ether, 0, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        adapter1.configure(200 ether, 0, MockAdapter.QuoteMode.Revert, MockAdapter.ExecMode.Success);
        adapter2.configure(120 ether, 120 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);

        vm.expectEmit(true, true, true, true, address(router));
        emit IMantleAggregatorRouter.CandidatesEvaluated(
            bytes32("evaluation-outcomes"), _array3(0, 0, 120 ether), 0x3902
        );
        vm.prank(user);
        uint256 amountOut = router.swapBestOf(_params(bytes32("evaluation-outcomes")), _threeCandidates());

        assertEq(amountOut, 120 ether);
    }

    function test_candidatesEvaluatedPreservesZeroAndBelowMinimumQuotes() external {
        adapter0.configure(0, 0, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        adapter1.configure(80 ether, 0, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        adapter2.configure(120 ether, 120 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);

        vm.expectEmit(true, true, true, true, address(router));
        emit IMantleAggregatorRouter.CandidatesEvaluated(
            bytes32("returned-quotes"), _array3(0, 80 ether, 120 ether), 0x3f02
        );
        vm.prank(user);
        uint256 amountOut = router.swapBestOf(_params(bytes32("returned-quotes")), _threeCandidates());

        assertEq(amountOut, 120 ether);
    }

    function test_rankedFallback_rollsBackExecRevertAndUsesNextCandidate() external {
        adapter0.configure(130 ether, 130 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Revert);
        adapter1.configure(120 ether, 120 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        Candidate[] memory candidates = new Candidate[](2);
        candidates[0] = _candidate(0);
        candidates[1] = _candidate(1);

        uint256 expectedRouteResult = uint256(1) | (uint256(1) << 8);
        vm.expectEmit(true, true, true, true, address(router));
        emit IMantleAggregatorRouter.CandidatesEvaluated(bytes32("fallback"), _array2(130 ether, 120 ether), 0x0f00);
        vm.expectEmit(true, true, true, true, address(router));
        emit IMantleAggregatorRouter.RouteExecuted(
            bytes32("fallback"),
            user,
            recipient,
            address(tokenIn),
            address(tokenOut),
            AMOUNT_IN,
            120 ether,
            expectedRouteResult
        );
        vm.prank(user);
        uint256 amountOut = router.swapBestOfWithFallback(_params(bytes32("fallback")), candidates, 2);
        assertEq(amountOut, 120 ether);
    }

    function test_rankedFallback_boundsLargeRevertDataAndUsesNextCandidate() external {
        adapter0.configure(130 ether, 0, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.RevertBomb);
        adapter1.configure(120 ether, 120 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        Candidate[] memory candidates = new Candidate[](2);
        candidates[0] = _candidate(0);
        candidates[1] = _candidate(1);

        vm.prank(user);
        uint256 gasBefore = gasleft();
        uint256 amountOut = router.swapBestOfWithFallback(_params(bytes32("revert-bomb")), candidates, 2);
        uint256 gasUsed = gasBefore - gasleft();

        assertEq(amountOut, 120 ether);
        assertEq(tokenOut.balanceOf(recipient), 120 ether);
        assertEq(adapter0.execCount(), 0);
        assertEq(adapter1.execCount(), 1);
        // Capturing or bubbling the 300,000-byte Adapter revert exceeds this bound.
        // See REVERT_BOMB_GAS_LIMIT for why the bound is loose rather than tight.
        assertLt(gasUsed, REVERT_BOMB_GAS_LIMIT);
    }

    function test_rankedFallback_rollsBackUnderDeliveryAsAttemptFailure() external {
        adapter0.configure(130 ether, 130 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.UnderDeliver);
        adapter1.configure(120 ether, 120 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        Candidate[] memory candidates = new Candidate[](2);
        candidates[0] = _candidate(0);
        candidates[1] = _candidate(1);

        vm.prank(user);
        router.swapBestOfWithFallback(_params(bytes32("under")), candidates, 2);

        assertEq(tokenOut.balanceOf(recipient), 120 ether);
        (uint8 executed, uint8 firstFailure) = router.decodeRouteResult(uint256(1) | (uint256(1) << 8), 0);
        assertEq(executed, 1);
        assertEq(firstFailure, 1);
    }

    function test_rankedFallback_stopsAtMaxAttempts() external {
        adapter0.configure(130 ether, 0, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Revert);
        adapter1.configure(120 ether, 0, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Revert);
        adapter2.configure(110 ether, 110 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);

        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.AttemptsExhausted.selector, 5));
        vm.prank(user);
        router.swapBestOfWithFallback(_params(bytes32("budget")), _threeCandidates(), 2);
        assertEq(tokenIn.balanceOf(user), 10_000 ether);
        assertEq(tokenOut.balanceOf(recipient), 0);
    }

    function test_lazyPrimarySuccessNeverQuotesFallback() external {
        adapter0.configure(0, 105 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        adapter1.configure(200 ether, 200 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        Candidate[] memory fallbacks = new Candidate[](1);
        fallbacks[0] = _candidate(1);

        vm.prank(user);
        uint256 amountOut =
            router.swapViaCandidateWithFallback(_params(bytes32("lazy-success")), _candidate(0), fallbacks, 2);
        assertEq(amountOut, 105 ether);
        assertEq(adapter0.quoteCount(), 0);
        assertEq(adapter1.quoteCount(), 0);
    }

    function test_lazyPrimaryFailureQuotesAndExecutesBestFallback() external {
        adapter0.configure(0, 0, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Revert);
        adapter1.configure(100 ether, 100 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        adapter2.configure(120 ether, 120 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        Candidate[] memory fallbacks = new Candidate[](2);
        fallbacks[0] = _candidate(1);
        fallbacks[1] = _candidate(2);

        vm.expectEmit(true, true, true, true, address(router));
        emit IMantleAggregatorRouter.CandidatesEvaluated(bytes32("lazy-fail"), _array3(0, 100 ether, 120 ether), 0x3c02);
        vm.prank(user);
        uint256 amountOut =
            router.swapViaCandidateWithFallback(_params(bytes32("lazy-fail")), _candidate(0), fallbacks, 2);
        assertEq(amountOut, 120 ether);
        assertEq(adapter1.quoteCount(), 1);
        assertEq(adapter2.quoteCount(), 1);
    }

    function test_lazyDisabledPrimaryKeepsIndexZeroNotAttempted() external {
        router.setAdapterEnabled(address(adapter0), false);
        adapter1.configure(110 ether, 110 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        Candidate[] memory fallbacks = new Candidate[](1);
        fallbacks[0] = _candidate(1);

        uint256 expectedRouteResult = 1;
        vm.expectEmit(true, true, true, true, address(router));
        emit IMantleAggregatorRouter.CandidatesEvaluated(bytes32("lazy-disabled"), _array2(0, 110 ether), 0x0d01);
        vm.expectEmit(true, true, true, true, address(router));
        emit IMantleAggregatorRouter.RouteExecuted(
            bytes32("lazy-disabled"),
            user,
            recipient,
            address(tokenIn),
            address(tokenOut),
            AMOUNT_IN,
            110 ether,
            expectedRouteResult
        );
        vm.prank(user);
        router.swapViaCandidateWithFallback(_params(bytes32("lazy-disabled")), _candidate(0), fallbacks, 2);
    }

    function test_primaryIntegrityFailureRollsBackAndFallsBack() external {
        adapter0.configure(0, 0, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.IntegrityFailure);
        adapter1.configure(120 ether, 120 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        Candidate[] memory fallbacks = new Candidate[](1);
        fallbacks[0] = _candidate(1);

        vm.prank(user);
        uint256 amountOut =
            router.swapViaCandidateWithFallback(_params(bytes32("integrity-fallback")), _candidate(0), fallbacks, 2);
        assertEq(amountOut, 120 ether);
        assertEq(adapter1.quoteCount(), 1);
    }

    function test_primarySafeERC20FailureRollsBackAndFallsBack() external {
        adapter0.configure(0, 0, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.SafeERC20Failure);
        adapter1.configure(120 ether, 120 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        Candidate[] memory fallbacks = new Candidate[](1);
        fallbacks[0] = _candidate(1);

        vm.prank(user);
        uint256 amountOut =
            router.swapViaCandidateWithFallback(_params(bytes32("safe-erc20-fallback")), _candidate(0), fallbacks, 2);
        assertEq(amountOut, 120 ether);
        assertEq(adapter1.quoteCount(), 1);
    }

    function test_feeOnTransferInputIsRejectedByExactDelta() external {
        tokenIn.setFeeBps(100);
        vm.expectRevert(
            abi.encodeWithSelector(
                IMantleAggregatorRouter.UnexpectedInputDelta.selector, address(router), AMOUNT_IN, 99 ether
            )
        );
        vm.prank(user);
        router.swapViaCandidate(_params(bytes32("fot")), _candidate(0));
    }

    function test_falseReturnTransferFromIsFatal() external {
        tokenIn.setReturnFalse(true);
        vm.expectRevert(
            abi.encodeWithSelector(
                IMantleAggregatorRouter.TokenCallFailed.selector, address(tokenIn), bytes4(0x23b872dd)
            )
        );
        vm.prank(user);
        router.swapViaCandidate(_params(bytes32("false-return")), _candidate(0));
    }

    function test_noReturnTokenIsSupported() external {
        NoReturnERC20 noReturn = new NoReturnERC20();
        noReturn.mint(user, AMOUNT_IN);
        vm.prank(user);
        noReturn.approve(address(router), AMOUNT_IN);
        adapter0.configure(0, 100 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        SwapParams memory p = _params(bytes32("no-return"));
        p.tokenIn = address(noReturn);

        vm.prank(user);
        uint256 amountOut = router.swapViaCandidate(p, _candidate(0));
        assertEq(amountOut, 100 ether);
        assertEq(noReturn.balanceOf(address(router)), 0);
        assertEq(noReturn.balanceOf(address(adapter0)), 0);
    }

    function test_adapterCannotConsumeOldDust() external {
        tokenIn.mint(address(adapter0), 3);
        adapter0.configure(0, 100 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.ConsumeDust);

        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.AttemptsExhausted.selector, 1));
        vm.prank(user);
        router.swapViaCandidate(_params(bytes32("consume-dust")), _candidate(0));
        assertEq(tokenIn.balanceOf(address(adapter0)), 3);
    }

    function test_adapterResidualInputRollsBackAttempt() external {
        adapter0.configure(0, 100 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.ResidualInput);
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.AttemptsExhausted.selector, 1));
        vm.prank(user);
        router.swapViaCandidate(_params(bytes32("residual")), _candidate(0));
    }

    function test_outputDiversionRollsBackAttempt() external {
        adapter0.configure(0, 120 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.DivertOutput);
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.AttemptsExhausted.selector, 1));
        vm.prank(user);
        router.swapViaCandidate(_params(bytes32("divert")), _candidate(0));
    }

    function test_outputFeeUsesRecipientBalanceDeltaAsFinalTruth() external {
        tokenOut.setFeeBps(100);
        adapter0.configure(0, 100 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.TransferOutput);

        vm.prank(user);
        uint256 actualAmountOut = router.swapViaCandidate(_params(bytes32("output-fee")), _candidate(0));
        assertEq(actualAmountOut, 99 ether);
        assertEq(tokenOut.balanceOf(recipient), 99 ether);
    }

    function test_typedAdapterExecIgnoresSurplusReturnData() external {
        adapter0.configure(0, 120 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.ReturnData);
        vm.prank(user);
        uint256 amountOut = router.swapViaCandidate(_params(bytes32("returndata")), _candidate(0));
        assertEq(amountOut, 120 ether);
    }

    function test_callbackReentrancyIsRejected() external {
        adapter0.configure(0, 120 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Reenter);
        adapter0.setReentryData(
            abi.encodeCall(MantleAggregatorRouter.swapViaCandidate, (_params(bytes32("nested")), _candidate(0)))
        );

        vm.prank(user);
        router.swapViaCandidate(_params(bytes32("outer")), _candidate(0));
        assertFalse(adapter0.reentrySucceeded());
    }

    function test_pauseCheckPrecedesPoisonTokenBalanceRead() external {
        router.pause();
        PoisonBalanceToken poison = new PoisonBalanceToken();
        SwapParams memory p = _params(bytes32("paused"));
        p.tokenIn = address(poison);

        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        vm.prank(user);
        router.swapViaCandidate(p, _candidate(0));
    }

    function test_poisonBalanceReturnIsRejectedWithFixedError() external {
        PoisonBalanceToken poison = new PoisonBalanceToken();
        SwapParams memory poisonParams = _params(bytes32("poison"));
        poisonParams.tokenIn = address(poison);
        vm.expectRevert(
            abi.encodeWithSelector(IMantleAggregatorRouter.BalanceReadFailed.selector, address(poison), address(router))
        );
        vm.prank(user);
        router.swapViaCandidate(poisonParams, _candidate(0));
    }

    function test_typedBalanceReadAcceptsTrailingDataThenExactDeltaRejectsNoTransfer() external {
        OverlongBalanceToken overlong = new OverlongBalanceToken();
        SwapParams memory overlongParams = _params(bytes32("overlong-balance"));
        overlongParams.tokenIn = address(overlong);
        vm.expectRevert(
            abi.encodeWithSelector(
                IMantleAggregatorRouter.UnexpectedInputDelta.selector, address(router), AMOUNT_IN, uint256(0)
            )
        );
        vm.prank(user);
        router.swapViaCandidate(overlongParams, _candidate(0));
    }

    function test_deadlineEqualityExecutesAndOneSecondLaterReverts() external {
        adapter0.configure(0, 100 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        vm.warp(1_000);
        SwapParams memory p = _params(bytes32("deadline"));
        p.deadline = 1_000;

        vm.prank(user);
        router.swapViaCandidate(p, _candidate(0));

        vm.warp(1_001);
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.DeadlineExpired.selector, 1_000, 1_001));
        vm.prank(user);
        router.swapViaCandidate(p, _candidate(0));
    }

    function test_duplicateCandidateIsRejectedBeforeExternalCalls() external {
        Candidate[] memory candidates = new Candidate[](2);
        candidates[0] = _candidate(0);
        candidates[1] = _candidate(0);
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.DuplicateCandidate.selector, uint8(0), uint8(1)));
        vm.prank(user);
        router.swapBestOf(_params(bytes32("duplicate")), candidates);
        assertEq(adapter0.quoteCount(), 0);
    }

    function test_candidateAndAttemptHardBoundsAreEnforced() external {
        Candidate[] memory tooMany = new Candidate[](9);
        for (uint256 i = 0; i < tooMany.length; ++i) {
            tooMany[i] = Candidate(address(adapter0), address(uint160(0x1000 + i)));
        }
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.TooManyCandidates.selector, 9, 8));
        vm.prank(user);
        router.swapBestOf(_params(bytes32("too-many")), tooMany);

        Candidate[] memory candidates = _threeCandidates();
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.InvalidMaxAttempts.selector, 4, 3, 4));
        vm.prank(user);
        router.swapBestOfWithFallback(_params(bytes32("bad-attempts")), candidates, 4);
    }

    function test_executeAttemptCannotBeCalledDirectly() external {
        vm.expectRevert(IMantleAggregatorRouter.OnlySelf.selector);
        router.executeAttempt(_params(bytes32("only-self")), _candidate(0), 0, 0);
    }

    function test_implementationAndProxyCannotBeInitializedTwice() external {
        vm.expectRevert();
        implementation.initialize(address(manager), address(wrappedNative));
        vm.expectRevert();
        router.initialize(address(manager), address(wrappedNative));
    }

    function test_unauthorizedAccountCannotPauseOrConfigure() external {
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, user));
        vm.prank(user);
        router.pause();

        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, user));
        vm.prank(user);
        router.setAdapterEnabled(address(adapter0), false);
    }

    function test_uupsUpgradeKeepsNamespacedStorageAndUserAllowance() external {
        address proxyBefore = address(router);
        uint256 allowanceBefore = tokenIn.allowance(user, address(router));
        router.setAdapterEnabled(address(adapter1), false);
        MantleAggregatorRouterV2 newImplementation = new MantleAggregatorRouterV2();
        router.upgradeToAndCall(address(newImplementation), "");

        assertEq(MantleAggregatorRouterV2(payable(address(router))).version(), 2);
        assertTrue(router.adapterEnabled(address(adapter0)));
        assertFalse(router.adapterEnabled(address(adapter1)));
        assertEq(tokenIn.allowance(user, address(router)), allowanceBefore);
        assertEq(address(router), proxyBefore);
    }

    function test_routerStorageUsesAggregatorRouterNamespace() external view {
        bytes32 namespace =
            keccak256(abi.encode(uint256(keccak256("mantle.storage.AggregatorRouter")) - 1)) & ~bytes32(uint256(0xff));
        bytes32 adapterSlot = keccak256(abi.encode(address(adapter0), namespace));

        assertEq(uint256(vm.load(address(router), adapterSlot)), 1);
    }

    function test_pausedRouterStillAllowsConfigAndExplicitRescue() external {
        tokenIn.mint(address(router), 17);
        tokenIn.mint(address(adapter0), 19);
        router.pause();
        router.setAdapterEnabled(address(adapter2), false);
        router.rescueRouterAsset(address(tokenIn), recipient, 17);
        router.rescueAdapterAsset(address(adapter0), address(tokenIn), recipient, 19);

        assertTrue(router.paused());
        assertFalse(router.adapterEnabled(address(adapter2)));
        assertEq(tokenIn.balanceOf(recipient), 36);
    }

    function test_publicSelectorsArePinned() external pure {
        assertEq(MantleAggregatorRouter.swapViaCandidate.selector, bytes4(0x2848559b));
        assertEq(MantleAggregatorRouter.swapViaCandidateWithFallback.selector, bytes4(0x19e65cf6));
        assertEq(MantleAggregatorRouter.swapBestOf.selector, bytes4(0x3de0ff81));
        assertEq(MantleAggregatorRouter.swapBestOfWithFallback.selector, bytes4(0x068a5afe));
        assertEq(MantleAggregatorRouter.executeAttempt.selector, bytes4(0x059d04f8));
    }

    function test_guardianPauseIsImmediateAndResumerUnpauseConsumesDelay() external {
        bytes4[] memory pauseSelector = new bytes4[](1);
        pauseSelector[0] = MantleAggregatorRouter.pause.selector;
        manager.setTargetFunctionRole(address(router), pauseSelector, manager.GUARDIAN_ROLE());
        manager.grantRole(manager.GUARDIAN_ROLE(), user, 0);

        bytes4[] memory unpauseSelector = new bytes4[](1);
        unpauseSelector[0] = MantleAggregatorRouter.unpause.selector;
        manager.setTargetFunctionRole(address(router), unpauseSelector, manager.RESUMER_ROLE());
        manager.grantRole(manager.RESUMER_ROLE(), user, 10 minutes);

        vm.prank(user);
        router.pause();
        assertTrue(router.paused());

        bytes memory unpauseData = abi.encodeCall(MantleAggregatorRouter.unpause, ());
        vm.prank(user);
        manager.schedule(address(router), unpauseData, 0);

        vm.expectRevert();
        vm.prank(user);
        router.unpause();

        vm.warp(block.timestamp + 10 minutes);
        vm.prank(user);
        router.unpause();
        assertFalse(router.paused());
    }

    function _params(bytes32 routingId) private view returns (SwapParams memory) {
        return SwapParams({
            routingId: routingId,
            tokenIn: address(tokenIn),
            tokenOut: address(tokenOut),
            amountIn: AMOUNT_IN,
            minAmountOut: MIN_OUT,
            deadline: block.timestamp,
            recipient: recipient
        });
    }

    function _candidate(uint8 index) private view returns (Candidate memory) {
        if (index == 0) return Candidate(address(adapter0), address(venue0));
        if (index == 1) return Candidate(address(adapter1), address(venue1));
        return Candidate(address(adapter2), address(venue2));
    }

    function _threeCandidates() private view returns (Candidate[] memory candidates) {
        candidates = new Candidate[](3);
        candidates[0] = _candidate(0);
        candidates[1] = _candidate(1);
        candidates[2] = _candidate(2);
    }

    function _array3(uint256 a, uint256 b, uint256 c) private pure returns (uint256[] memory values) {
        values = new uint256[](3);
        values[0] = a;
        values[1] = b;
        values[2] = c;
    }

    function _array2(uint256 a, uint256 b) private pure returns (uint256[] memory values) {
        values = new uint256[](2);
        values[0] = a;
        values[1] = b;
    }
}
