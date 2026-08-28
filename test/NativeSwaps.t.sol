// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {MantleAggregatorRouter} from "../src/MantleAggregatorRouter.sol";
import {RouterAccessManager} from "../src/RouterAccessManager.sol";
import {Candidate, SwapParams, IMantleAggregatorRouter} from "../src/interfaces/IMantleAggregatorRouter.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockAdapter, MockVenue} from "./mocks/MockAdapter.sol";
import {MockWrappedNative} from "./mocks/MockWrappedNative.sol";
import {NativeRejectingRecipient, NativeReentrantRecipient} from "./mocks/MockNativeRecipients.sol";

contract NativeRouterV2 is MantleAggregatorRouter {
    function version() external pure returns (uint256) {
        return 2;
    }
}

contract NativeSwapsTest is Test {
    uint256 private constant AMOUNT_IN = 100 ether;
    uint256 private constant MIN_OUT = 90 ether;
    uint256 private constant AMOUNT_OUT = 120 ether;

    address private user = makeAddr("user");
    address private recipient = makeAddr("recipient");

    /// @dev Cached in setUp. Reading it through the Router inside a parameter helper would be
    /// an external call, and vm.prank applies to the next call of any kind, so the helper
    /// would silently consume the prank and the swap would run as the test contract.
    address private sentinel;

    RouterAccessManager private manager;
    MantleAggregatorRouter private implementation;
    MantleAggregatorRouter private router;
    MockERC20 private tokenIn;
    MockERC20 private tokenOut;
    MockWrappedNative private wrappedNative;
    MockAdapter private adapter0;
    MockAdapter private adapter1;
    MockVenue private venue0;
    MockVenue private venue1;

    function setUp() external {
        manager = new RouterAccessManager(address(this), 10 minutes);
        implementation = new MantleAggregatorRouter();
        wrappedNative = new MockWrappedNative();
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(implementation),
            abi.encodeCall(MantleAggregatorRouter.initialize, (address(manager), address(wrappedNative)))
        );
        router = MantleAggregatorRouter(payable(address(proxy)));
        sentinel = router.NATIVE_SENTINEL();

        tokenIn = new MockERC20("Input", "IN");
        tokenOut = new MockERC20("Output", "OUT");
        adapter0 = new MockAdapter(address(router));
        adapter1 = new MockAdapter(address(router));
        venue0 = new MockVenue();
        venue1 = new MockVenue();

        router.setAdapterEnabled(address(adapter0), true);
        router.setAdapterEnabled(address(adapter1), true);

        adapter0.configure(AMOUNT_OUT, AMOUNT_OUT, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);
        adapter1.configure(110 ether, 110 ether, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Success);

        tokenIn.mint(user, 10_000 ether);
        vm.prank(user);
        tokenIn.approve(address(router), type(uint256).max);

        vm.deal(user, 10_000 ether);
        // Mirrors the real deployment, which holds a large native reserve backing its supply.
        vm.deal(address(wrappedNative), 10_000 ether);
    }

    // ------------------------------------------------------------------
    // Funnel and msg.value
    // ------------------------------------------------------------------

    function test_native_msgValueMustEqualAmountIn() external {
        vm.prank(user);
        uint256 amountOut = router.swapViaCandidate{value: AMOUNT_IN}(_nativeIn(bytes32("in")), _candidate(0));
        assertEq(amountOut, AMOUNT_OUT);
        assertEq(tokenOut.balanceOf(recipient), AMOUNT_OUT);
    }

    function test_native_excessMsgValueReverts() external {
        vm.expectRevert(
            abi.encodeWithSelector(IMantleAggregatorRouter.InvalidNativeValue.selector, AMOUNT_IN, AMOUNT_IN + 1)
        );
        vm.prank(user);
        router.swapViaCandidate{value: AMOUNT_IN + 1}(_nativeIn(bytes32("excess")), _candidate(0));
    }

    function test_native_insufficientMsgValueReverts() external {
        vm.expectRevert(
            abi.encodeWithSelector(IMantleAggregatorRouter.InvalidNativeValue.selector, AMOUNT_IN, AMOUNT_IN - 1)
        );
        vm.prank(user);
        router.swapViaCandidate{value: AMOUNT_IN - 1}(_nativeIn(bytes32("short")), _candidate(0));
    }

    // The next four are the regression sentinels for the single-funnel rule: every
    // non-native path must reject attached value. Missing one on a single entrypoint
    // would silently strand a caller's native currency in the Router.

    function test_erc20Path_rejectsAttachedValue_swapViaCandidate() external {
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.InvalidNativeValue.selector, 0, 1));
        vm.prank(user);
        router.swapViaCandidate{value: 1}(_erc20(bytes32("v1")), _candidate(0));
    }

    function test_erc20Path_rejectsAttachedValue_swapViaCandidateWithFallback() external {
        Candidate[] memory fallbacks = new Candidate[](1);
        fallbacks[0] = _candidate(1);
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.InvalidNativeValue.selector, 0, 1));
        vm.prank(user);
        router.swapViaCandidateWithFallback{value: 1}(_erc20(bytes32("v2")), _candidate(0), fallbacks, 2);
    }

    function test_erc20Path_rejectsAttachedValue_swapBestOf() external {
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.InvalidNativeValue.selector, 0, 1));
        vm.prank(user);
        router.swapBestOf{value: 1}(_erc20(bytes32("v3")), _twoCandidates());
    }

    function test_erc20Path_rejectsAttachedValue_swapBestOfWithFallback() external {
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.InvalidNativeValue.selector, 0, 1));
        vm.prank(user);
        router.swapBestOfWithFallback{value: 1}(_erc20(bytes32("v4")), _twoCandidates(), 2);
    }

    function test_native_revertRefundsValueToCaller() external {
        uint256 balanceBefore = user.balance;
        adapter0.configure(0, 0, MockAdapter.QuoteMode.Revert, MockAdapter.ExecMode.Success);
        adapter1.configure(0, 0, MockAdapter.QuoteMode.Revert, MockAdapter.ExecMode.Success);

        vm.expectRevert(IMantleAggregatorRouter.NoEligibleCandidate.selector);
        vm.prank(user);
        router.swapBestOf{value: AMOUNT_IN}(_nativeIn(bytes32("refund")), _twoCandidates());

        assertEq(user.balance, balanceBefore);
        assertEq(address(router).balance, 0);
    }

    // ------------------------------------------------------------------
    // Wrap-in
    // ------------------------------------------------------------------

    function test_nativeIn_swapViaCandidate_settlesToRecipient() external {
        vm.expectEmit(true, true, true, true, address(router));
        emit IMantleAggregatorRouter.RouteExecuted(
            bytes32("in"), user, recipient, sentinel, address(tokenOut), AMOUNT_IN, AMOUNT_OUT, 0
        );
        vm.prank(user);
        router.swapViaCandidate{value: AMOUNT_IN}(_nativeIn(bytes32("in")), _candidate(0));

        assertEq(tokenOut.balanceOf(recipient), AMOUNT_OUT);
        assertEq(wrappedNative.balanceOf(address(router)), 0);
        assertEq(address(router).balance, 0);
    }

    function test_nativeIn_swapBestOf_selectsHighestQuote() external {
        vm.prank(user);
        uint256 amountOut = router.swapBestOf{value: AMOUNT_IN}(_nativeIn(bytes32("best")), _twoCandidates());

        assertEq(amountOut, AMOUNT_OUT);
        assertEq(adapter0.execCount(), 1);
        assertEq(adapter1.execCount(), 0);
    }

    function test_nativeIn_preservesRouterAndAdapterDust() external {
        wrappedNative.mint(address(router), 7);
        wrappedNative.mint(address(adapter0), 3);

        vm.prank(user);
        router.swapViaCandidate{value: AMOUNT_IN}(_nativeIn(bytes32("dust")), _candidate(0));

        assertEq(wrappedNative.balanceOf(address(router)), 7);
        assertEq(wrappedNative.balanceOf(address(adapter0)), 3);
    }

    /// @dev Ordering proof: with deposits disabled, a route that fails during quoting must
    /// report the quoting failure. Reporting DepositDisabled would mean the Router wrapped
    /// before it knew whether any Candidate was eligible.
    function test_nativeIn_depositHappensAfterQuoting() external {
        wrappedNative.setDepositReverts(true);
        adapter0.configure(0, 0, MockAdapter.QuoteMode.Revert, MockAdapter.ExecMode.Success);
        adapter1.configure(0, 0, MockAdapter.QuoteMode.Revert, MockAdapter.ExecMode.Success);

        vm.expectRevert(IMantleAggregatorRouter.NoEligibleCandidate.selector);
        vm.prank(user);
        router.swapBestOf{value: AMOUNT_IN}(_nativeIn(bytes32("order")), _twoCandidates());
    }

    /// @dev The counterpart to the ordering proof: once quoting succeeds the deposit does run,
    /// and its failure bubbles rather than being classified as a Candidate-level failure.
    function test_nativeIn_depositFailureBubbles() external {
        wrappedNative.setDepositReverts(true);

        vm.expectRevert(MockWrappedNative.DepositDisabled.selector);
        vm.prank(user);
        router.swapBestOf{value: AMOUNT_IN}(_nativeIn(bytes32("deposit-fail")), _twoCandidates());
    }

    // ------------------------------------------------------------------
    // Unwrap-out
    // ------------------------------------------------------------------

    function test_nativeOut_deliversNativeToRecipient() external {
        uint256 balanceBefore = recipient.balance;

        vm.expectEmit(true, true, true, true, address(router));
        emit IMantleAggregatorRouter.RouteExecuted(
            bytes32("out"), user, recipient, address(tokenIn), sentinel, AMOUNT_IN, AMOUNT_OUT, 0
        );
        vm.prank(user);
        uint256 amountOut = router.swapViaCandidate(_nativeOut(bytes32("out"), recipient), _candidate(0));

        assertEq(amountOut, AMOUNT_OUT);
        assertEq(recipient.balance - balanceBefore, AMOUNT_OUT);
        assertEq(wrappedNative.balanceOf(address(router)), 0);
        assertEq(address(router).balance, 0);
    }

    function test_nativeOut_recipientIsOverriddenToRouter() external {
        // The Adapter delivers to whichever recipient the Router passed it. Wrapped native
        // landing on the Router, then native landing on the end recipient, is the proof.
        vm.prank(user);
        router.swapViaCandidate(_nativeOut(bytes32("override"), recipient), _candidate(0));

        assertEq(wrappedNative.balanceOf(recipient), 0);
        assertEq(recipient.balance, AMOUNT_OUT);
    }

    function test_nativeOut_exactUnwrapDeltaEnforced() external {
        wrappedNative.setWithdrawShortfall(1);

        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.UnexpectedNativeDelta.selector, AMOUNT_OUT));
        vm.prank(user);
        router.swapViaCandidate(_nativeOut(bytes32("shortfall"), recipient), _candidate(0));
    }

    function test_nativeOut_preExistingRouterNativeBalanceIsNotConsumed() external {
        // A forced transfer can strand native currency here, so the unwrap delta check must
        // measure a difference rather than assume the pre-balance is zero.
        vm.deal(address(router), 5 ether);

        vm.prank(user);
        router.swapViaCandidate(_nativeOut(bytes32("stranded"), recipient), _candidate(0));

        assertEq(recipient.balance, AMOUNT_OUT);
        assertEq(address(router).balance, 5 ether);
    }

    function test_nativeOut_recipientRejectingNativeRevertsWholeSwap() external {
        NativeRejectingRecipient rejecting = new NativeRejectingRecipient();

        vm.expectRevert();
        vm.prank(user);
        router.swapViaCandidate(_nativeOut(bytes32("reject"), address(rejecting)), _candidate(0));
    }

    function test_nativeOut_withdrawFailureBubbles() external {
        wrappedNative.setWithdrawReverts(true);

        vm.expectRevert(MockWrappedNative.WithdrawDisabled.selector);
        vm.prank(user);
        router.swapViaCandidate(_nativeOut(bytes32("withdraw-fail"), recipient), _candidate(0));
    }

    // ------------------------------------------------------------------
    // Rollback and fallback
    // ------------------------------------------------------------------

    function test_nativeIn_attemptFailureRollsBackWrapAndRefunds() external {
        uint256 balanceBefore = user.balance;
        adapter0.configure(AMOUNT_OUT, AMOUNT_OUT, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Revert);

        vm.expectRevert();
        vm.prank(user);
        router.swapViaCandidate{value: AMOUNT_IN}(_nativeIn(bytes32("rollback")), _candidate(0));

        assertEq(user.balance, balanceBefore);
        assertEq(wrappedNative.balanceOf(address(router)), 0);
        assertEq(wrappedNative.totalSupply(), 0);
    }

    function test_nativeIn_rankedFallbackUsesNextCandidate() external {
        adapter0.configure(AMOUNT_OUT, AMOUNT_OUT, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Revert);

        // The failed attempt rolls back with its self-call, taking the Adapter's own execCount
        // with it, so the route result is the only durable evidence that Candidate 0 was tried.
        uint256 expectedRouteResult = uint256(1) | (uint256(1) << 8);
        vm.expectEmit(true, true, true, true, address(router));
        emit IMantleAggregatorRouter.RouteExecuted(
            bytes32("native-fallback"),
            user,
            recipient,
            sentinel,
            address(tokenOut),
            AMOUNT_IN,
            110 ether,
            expectedRouteResult
        );
        vm.prank(user);
        uint256 amountOut =
            router.swapBestOfWithFallback{value: AMOUNT_IN}(_nativeIn(bytes32("native-fallback")), _twoCandidates(), 2);

        assertEq(amountOut, 110 ether);
        assertEq(adapter1.execCount(), 1);
        assertEq(tokenOut.balanceOf(recipient), 110 ether);
        // The rolled-back wrap left nothing behind.
        assertEq(wrappedNative.balanceOf(address(router)), 0);
    }

    function test_nativeOut_attemptFailureLeavesNoResidualWrappedNative() external {
        adapter0.configure(AMOUNT_OUT, AMOUNT_OUT, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Revert);

        vm.expectRevert();
        vm.prank(user);
        router.swapViaCandidate(_nativeOut(bytes32("out-rollback"), recipient), _candidate(0));

        assertEq(wrappedNative.balanceOf(address(router)), 0);
        assertEq(recipient.balance, 0);
    }

    function test_nativeOut_rankedFallbackUnwrapsFromSecondCandidate() external {
        adapter0.configure(AMOUNT_OUT, AMOUNT_OUT, MockAdapter.QuoteMode.Success, MockAdapter.ExecMode.Revert);

        vm.prank(user);
        uint256 amountOut =
            router.swapBestOfWithFallback(_nativeOut(bytes32("out-fallback"), recipient), _twoCandidates(), 2);

        assertEq(amountOut, 110 ether);
        assertEq(recipient.balance, 110 ether);
        assertEq(wrappedNative.balanceOf(address(router)), 0);
    }

    // ------------------------------------------------------------------
    // Parameter validation and the recipient deny list
    // ------------------------------------------------------------------

    // All three degenerate combinations resolve to wrapped native on both sides. A pure wrap
    // or unwrap is not a swap, and SameToken is the single answer for all of them.

    function test_native_sentinelToSentinelRevertsSameToken() external {
        SwapParams memory params = _nativeIn(bytes32("s2s"));
        params.tokenOut = sentinel;

        vm.expectRevert(IMantleAggregatorRouter.SameToken.selector);
        vm.prank(user);
        router.swapViaCandidate{value: AMOUNT_IN}(params, _candidate(0));
    }

    function test_native_sentinelToWrappedNativeRevertsSameToken() external {
        SwapParams memory params = _nativeIn(bytes32("s2w"));
        params.tokenOut = address(wrappedNative);

        vm.expectRevert(IMantleAggregatorRouter.SameToken.selector);
        vm.prank(user);
        router.swapViaCandidate{value: AMOUNT_IN}(params, _candidate(0));
    }

    function test_native_wrappedNativeToSentinelRevertsSameToken() external {
        SwapParams memory params = _nativeOut(bytes32("w2s"), recipient);
        params.tokenIn = address(wrappedNative);

        vm.expectRevert(IMantleAggregatorRouter.SameToken.selector);
        vm.prank(user);
        router.swapViaCandidate(params, _candidate(0));
    }

    function test_nativeOut_zeroFinalRecipientReverts() external {
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.BadRecipient.selector, address(0)));
        vm.prank(user);
        router.swapViaCandidate(_nativeOut(bytes32("zero"), address(0)), _candidate(0));
    }

    function test_nativeOut_routerAsFinalRecipientReverts() external {
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.BadRecipient.selector, address(router)));
        vm.prank(user);
        router.swapViaCandidate(_nativeOut(bytes32("self"), address(router)), _candidate(0));
    }

    /// @dev The silent-loss path. A WETH9-style wrapped native accepts plain value and
    /// re-wraps it, so the payout would succeed while delivering nothing, and every balance
    /// assertion would already have passed. This must revert, not merely under-deliver.
    function test_nativeOut_wrappedNativeAsFinalRecipientReverts() external {
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.BadRecipient.selector, address(wrappedNative)));
        vm.prank(user);
        router.swapViaCandidate(_nativeOut(bytes32("wnative"), address(wrappedNative)), _candidate(0));
    }

    /// @dev Reverse sentinel for the check above: without it, the mock wrapped native accepts
    /// the payout and credits itself, so the route would report success while the recipient
    /// receives nothing. Asserting that shape here keeps the guard honest if it is ever removed.
    function test_wrappedNativeSilentlyAbsorbsDirectPayment() external {
        uint256 supplyBefore = wrappedNative.totalSupply();
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(wrappedNative).call{value: 1 ether}("");

        assertTrue(ok);
        assertEq(wrappedNative.totalSupply(), supplyBefore + 1 ether);
        assertEq(wrappedNative.balanceOf(address(this)), 1 ether);
    }

    function test_recipientIsNeverNativeSentinel_erc20Path() external {
        SwapParams memory params = _erc20(bytes32("sent-erc20"));
        params.recipient = sentinel;

        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.BadRecipient.selector, sentinel));
        vm.prank(user);
        router.swapViaCandidate(params, _candidate(0));
    }

    function test_recipientIsNeverNativeSentinel_nativeOutPath() external {
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.BadRecipient.selector, sentinel));
        vm.prank(user);
        router.swapViaCandidate(_nativeOut(bytes32("sent-native"), sentinel), _candidate(0));
    }

    /// @dev Parity check. The ERC-20 path already refused adapter and venue recipients; before
    /// effectiveRecipient existed the native-out path compared the overwritten Router address
    /// instead, so it never applied this rule at all.
    function test_nativeOut_finalRecipientAsAdapterReverts() external {
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.BadRecipient.selector, address(adapter0)));
        vm.prank(user);
        router.swapViaCandidate(_nativeOut(bytes32("adapter"), address(adapter0)), _candidate(0));
    }

    function test_nativeOut_finalRecipientAsVenueReverts() external {
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.BadRecipient.selector, address(venue0)));
        vm.prank(user);
        router.swapViaCandidate(_nativeOut(bytes32("venue"), address(venue0)), _candidate(0));
    }

    /// @dev Backstop against a future entrypoint that skips native resolution. Reached here by
    /// calling the self-only attempt executor with unresolved parameters.
    /// @dev `UnresolvedNativeSentinel` is unreachable through the public entrypoints today,
    /// because every one of them resolves first. That is the point: it guards a future fifth
    /// entrypoint that forgets to. What is testable now is the premise the guard rests on --
    /// that all four entrypoints do route through resolution. If one ever stops, it surfaces
    /// here rather than as an unresolved sentinel reaching an Adapter.
    function test_everyEntrypointResolvesTheSentinel() external {
        Candidate[] memory fallbacks = new Candidate[](1);
        fallbacks[0] = _candidate(1);

        vm.prank(user);
        assertEq(router.swapViaCandidate{value: AMOUNT_IN}(_nativeIn(bytes32("e1")), _candidate(0)), AMOUNT_OUT);

        vm.prank(user);
        assertEq(
            router.swapViaCandidateWithFallback{
                value: AMOUNT_IN
            }(_nativeIn(bytes32("e2")), _candidate(0), fallbacks, 2),
            AMOUNT_OUT
        );

        vm.prank(user);
        assertEq(router.swapBestOf{value: AMOUNT_IN}(_nativeIn(bytes32("e3")), _twoCandidates()), AMOUNT_OUT);

        vm.prank(user);
        assertEq(
            router.swapBestOfWithFallback{value: AMOUNT_IN}(_nativeIn(bytes32("e4")), _twoCandidates(), 2), AMOUNT_OUT
        );
    }

    // ------------------------------------------------------------------
    // receive, rescue and initialization
    // ------------------------------------------------------------------

    function test_receiveAcceptsOnlyWrappedNative() external {
        vm.deal(address(this), 1 ether);
        // A plain `transfer` forwards 2300 gas and drops the revert payload, so use a
        // low-level call to assert the specific error.
        (bool ok, bytes memory returnData) = address(router).call{value: 1 ether}("");
        assertFalse(ok);
        assertEq(
            returnData, abi.encodeWithSelector(IMantleAggregatorRouter.UnexpectedNativeSender.selector, address(this))
        );
    }

    /// @dev Proves receive is not behind the reentrancy guard. The unwrap calls back into the
    /// Router while the entrypoint still holds the transient lock, so a guarded receive would
    /// deadlock every native-out route. A passing native-out swap is that proof.
    function test_receiveIsNotReentrancyGuarded() external {
        vm.prank(user);
        uint256 amountOut = router.swapViaCandidate(_nativeOut(bytes32("callback"), recipient), _candidate(0));

        assertEq(amountOut, AMOUNT_OUT);
        assertEq(recipient.balance, AMOUNT_OUT);
    }

    function test_forcedNativeTransferStillRescuable() external {
        // receive rejects everything but the wrapped native token, yet selfdestruct and block
        // rewards bypass it entirely, so rescue must still cover native currency.
        vm.deal(address(router), 3 ether);

        router.rescueRouterAsset(address(0), recipient, 3 ether);

        assertEq(recipient.balance, 3 ether);
        assertEq(address(router).balance, 0);
    }

    function test_initializeRejectsZeroWrappedNative() external {
        MantleAggregatorRouter fresh = new MantleAggregatorRouter();
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.InvalidWrappedNative.selector, address(0)));
        new ERC1967Proxy(
            address(fresh), abi.encodeCall(MantleAggregatorRouter.initialize, (address(manager), address(0)))
        );
    }

    function test_initializeRejectsCodelessWrappedNative() external {
        MantleAggregatorRouter fresh = new MantleAggregatorRouter();
        vm.expectRevert(abi.encodeWithSelector(IMantleAggregatorRouter.InvalidWrappedNative.selector, address(0xBEEF)));
        new ERC1967Proxy(
            address(fresh), abi.encodeCall(MantleAggregatorRouter.initialize, (address(manager), address(0xBEEF)))
        );
    }

    /// @dev The reason the wrapped native token lives in Proxy storage rather than in an
    /// implementation immutable: an upgrade must not be able to change it by accident.
    function test_wrappedNativeHasNoSetterAndSurvivesUpgrade() external {
        assertEq(router.WMNT(), address(wrappedNative));

        NativeRouterV2 newImplementation = new NativeRouterV2();
        router.upgradeToAndCall(address(newImplementation), "");

        assertEq(NativeRouterV2(payable(address(router))).version(), 2);
        assertEq(router.WMNT(), address(wrappedNative));

        vm.prank(user);
        router.swapViaCandidate{value: AMOUNT_IN}(_nativeIn(bytes32("post-upgrade")), _candidate(0));
        assertEq(tokenOut.balanceOf(recipient), AMOUNT_OUT);
    }

    function test_nativeReentrantRecipientIsBlocked() external {
        NativeReentrantRecipient reentrant = new NativeReentrantRecipient(address(router));
        reentrant.setReentryData(
            abi.encodeCall(MantleAggregatorRouter.swapViaCandidate, (_erc20(bytes32("reenter")), _candidate(0)))
        );

        vm.expectRevert();
        vm.prank(user);
        router.swapViaCandidate(_nativeOut(bytes32("reentrant"), address(reentrant)), _candidate(0));
    }

    function test_nativeSentinelIsCodelessOnThisChain() external view {
        // The sentinel doubles as a leak backstop only while it stays codeless: the
        // code.length guards in the Router and Adapters depend on it.
        assertEq(router.NATIVE_SENTINEL().code.length, 0);
        assertEq(sentinel, router.NATIVE_SENTINEL());
    }

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------

    function _erc20(bytes32 routingId) private view returns (SwapParams memory) {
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

    function _nativeIn(bytes32 routingId) private view returns (SwapParams memory params) {
        params = _erc20(routingId);
        params.tokenIn = sentinel;
    }

    function _nativeOut(bytes32 routingId, address finalRecipient) private view returns (SwapParams memory params) {
        params = _erc20(routingId);
        params.tokenOut = sentinel;
        params.recipient = finalRecipient;
    }

    function _candidate(uint8 index) private view returns (Candidate memory) {
        if (index == 0) return Candidate(address(adapter0), address(venue0));
        return Candidate(address(adapter1), address(venue1));
    }

    function _twoCandidates() private view returns (Candidate[] memory candidates) {
        candidates = new Candidate[](2);
        candidates[0] = _candidate(0);
        candidates[1] = _candidate(1);
    }
}
