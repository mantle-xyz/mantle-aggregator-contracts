// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Token} from "../helpers/Mocks.sol";
import {AdapterHarness} from "./AdapterFixtures.sol";
import {V3FactoryFixture, V3PoolFixture, V3QuoterCallbackDelegator} from "./V3Fixtures.sol";
import {V3Binding, V3Quoter, V3Executor} from "../../src/adapter/V3Adapter.sol";
import {AdapterBase} from "../../src/adapter/AdapterBase.sol";
import {StepContext} from "../../src/engine/libraries/StepContext.sol";

contract V3AdaptersTest is Test {
    Token internal a;
    Token internal b;
    AdapterHarness internal engine;
    V3FactoryFixture internal factory;
    V3PoolFixture internal pool;
    V3Quoter internal quoter;
    V3Executor internal executor;
    bytes4 internal constant UNI = bytes4(keccak256("uniswapV3SwapCallback(int256,int256,bytes)"));
    bytes4 internal constant AGNI = bytes4(keccak256("agniSwapCallback(int256,int256,bytes)"));
    bytes4 internal constant FUSION = bytes4(keccak256("fusionXV3SwapCallback(int256,int256,bytes)"));

    function setUp() public {
        a = new Token("A");
        b = new Token("B");
        engine = new AdapterHarness();
        factory = new V3FactoryFixture();
        _deploy(UNI);
        a.mint(address(engine), 1e24);
        b.mint(address(engine), 1e24);
    }

    function _deploy(bytes4 selector) private {
        pool = new V3PoolFixture(address(a), address(b), 3000, selector);
        factory.setPool(address(pool));
        quoter = new V3Quoter(address(factory), selector);
        executor = new V3Executor(address(factory), selector);
        a.mint(address(pool), 1e25);
        b.mint(address(pool), 1e25);
    }

    function _quote() private returns (uint256) {
        return quoter.quoteExactIn(address(a), address(b), 1e18, hex"000bb8");
    }

    function _execute() private returns (uint256) {
        return engine.execute(address(executor), address(a), address(b), 1e18, hex"000bb8");
    }

    /// @dev Asserts the exact revert data of the failing step.
    function _expectExecuteRevert(bytes memory expected) private {
        assertEq(engine.executeExpectingRevert(address(executor), address(a), address(b), 1e18, hex"000bb8"), expected);
    }

    function _fundedPool(address tokenB, uint24 fee) private returns (V3PoolFixture target) {
        target = new V3PoolFixture(address(a), tokenB, fee, UNI);
        a.mint(address(target), 1e25);
        Token(tokenB).mint(address(target), 1e25);
        factory.setPool(address(target));
    }

    function testAllSelectorsAndBothDirections() public {
        bytes4[3] memory selectors = [UNI, AGNI, FUSION];
        for (uint256 s; s < 3; ++s) {
            _deploy(selectors[s]);
            pool.setRate(9700);
            for (uint256 i; i < 2; ++i) {
                (address input, address output) = i == 0 ? (address(a), address(b)) : (address(b), address(a));
                uint256 quoted = quoter.quoteExactIn(input, output, 1e18, hex"000bb8");
                assertEq(quoted, 97e16);
                (uint256 actual, uint256 remaining) =
                    engine.executeAndInspect(address(executor), input, output, 1e18, hex"000bb8");
                assertEq(actual, quoted);
                assertEq(remaining, 0);
            }
        }
    }

    function testQuoteRollsBackTransfersAndPoolState() public {
        uint256 balance = b.balanceOf(address(pool));
        assertEq(_quote(), 1e18);
        assertEq(_quote(), 1e18);
        assertEq(b.balanceOf(address(pool)), balance);
        assertEq(b.balanceOf(address(quoter)), 0);
        assertEq(pool.swaps(), 0);
    }

    function testMalformedPayload() public {
        vm.expectRevert(AdapterBase.InvalidPayload.selector);
        quoter.quoteExactIn(address(a), address(b), 1, hex"0bb8");
        vm.expectRevert(AdapterBase.InvalidPayload.selector);
        quoter.quoteExactIn(address(a), address(b), 1, hex"000bb800");
        vm.expectRevert(AdapterBase.InvalidPayload.selector);
        engine.execute(address(executor), address(a), address(b), 1, abi.encode(uint24(3000)));
    }

    function testMissingPool() public {
        factory.setPool(address(0));
        vm.expectRevert(AdapterBase.InvalidVenue.selector);
        _quote();
        vm.expectRevert(AdapterBase.InvalidVenue.selector);
        _execute();
    }

    /// @dev The wrong pool is funded, so only the fee venue check can reject it.
    function testRejectsFundedPoolWithWrongFee() public {
        _fundedPool(address(b), 500);
        vm.expectRevert(AdapterBase.InvalidVenue.selector);
        _quote();
        vm.expectRevert(AdapterBase.InvalidVenue.selector);
        _execute();
    }

    /// @dev The wrong pool is funded, so only the token venue check can reject it.
    function testRejectsFundedPoolWithWrongTokens() public {
        _fundedPool(address(new Token("C")), 3000);
        vm.expectRevert(AdapterBase.InvalidVenue.selector);
        _quote();
        vm.expectRevert(AdapterBase.InvalidVenue.selector);
        _execute();
    }

    function testZeroAndOverflowAmounts() public {
        vm.expectRevert(AdapterBase.InvalidAmount.selector);
        quoter.quoteExactIn(address(a), address(b), 0, hex"000bb8");
        vm.expectRevert(AdapterBase.InvalidAmount.selector);
        quoter.quoteExactIn(address(a), address(b), uint256(type(int256).max) + 1, hex"000bb8");
        vm.expectRevert(AdapterBase.InvalidAmount.selector);
        engine.execute(address(executor), address(a), address(b), uint256(type(int256).max) + 1, hex"000bb8");
    }

    function testRejectsBadDeltasPayloadAndPartialInput() public {
        bytes memory invalidCallback = abi.encodeWithSelector(V3Binding.InvalidCallback.selector);
        bytes memory inexactInput = abi.encodeWithSignature("Error(string)", "inexact input");
        // Modes: 1 partial, 2 both positive, 3 wrong direction, 4 zero debt, 5 no callback, 6 forged data.
        bytes[6] memory quoteErrors = [
            abi.encodeWithSelector(AdapterBase.IncompleteInput.selector),
            invalidCallback,
            invalidCallback,
            invalidCallback,
            abi.encodeWithSelector(V3Quoter.UnexpectedSwapSuccess.selector),
            invalidCallback
        ];
        bytes[6] memory executeErrors =
            [inexactInput, invalidCallback, invalidCallback, invalidCallback, inexactInput, invalidCallback];
        for (uint8 mode = 1; mode <= 6; ++mode) {
            pool.setMode(mode);
            vm.expectRevert(quoteErrors[mode - 1]);
            _quote();
            _expectExecuteRevert(executeErrors[mode - 1]);
        }
    }

    function testWrongSelectorAndDirectCallbacks() public {
        quoter = new V3Quoter(address(factory), AGNI);
        executor = new V3Executor(address(factory), AGNI);
        vm.expectRevert(V3Binding.InvalidCallback.selector);
        _quote();
        vm.expectRevert(V3Binding.InvalidCallback.selector);
        _execute();
        vm.expectRevert(V3Binding.InvalidCallback.selector);
        quoter.agniSwapCallback(1, -1, "");
        vm.expectRevert(AdapterBase.InvalidExecutionContext.selector);
        executor.agniSwapCallback(1, -1, "");
        vm.expectRevert(StepContext.BadStepContext.selector);
        engine.agniSwapCallback(1, -1, "");
    }

    function testReplayCannotSpendTwiceAndQuoteReentrancyIsRejected() public {
        pool.setMode(7);
        _expectExecuteRevert(abi.encodeWithSelector(StepContext.PaymentBudgetExceeded.selector));
        assertEq(pool.swaps(), 0);
        pool.setMode(8);
        assertEq(_quote(), 1e18);
        pool.setMode(0);
        (uint256 actual, uint256 remaining) =
            engine.executeAndInspect(address(executor), address(a), address(b), 1e18, hex"000bb8");
        assertEq(actual, 1e18);
        assertEq(remaining, 0);
    }

    function testSignedMinimumOutputDoesNotOverflow() public {
        pool.setMode(9);
        assertEq(_quote(), uint256(1) << 255);
    }

    function testStandaloneAndDeploymentGuards() public {
        vm.expectRevert(AdapterBase.InvalidExecutionContext.selector);
        executor.swap(address(a), address(b), 1e18, hex"000bb8");
        vm.expectRevert(AdapterBase.InvalidConfiguration.selector);
        new V3Quoter(address(0), UNI);
        vm.expectRevert(AdapterBase.InvalidConfiguration.selector);
        new V3Executor(address(factory), bytes4(0));
        // The quoter has no swap entry point and no fallback, so the delegatecall reverts without data.
        (bool ok, bytes memory reason) = address(engine)
            .call(abi.encodeCall(engine.execute, (address(quoter), address(a), address(b), 1, hex"000bb8")));
        assertFalse(ok);
        assertEq(reason.length, 0);
    }

    function testForgedSenderAndDebtCorners() public {
        bytes memory invalidCallback = abi.encodeWithSelector(V3Binding.InvalidCallback.selector);
        // Modes: 10 proxy sender, 12 excessive debt, 13 minimum signed debt.
        bytes[3] memory quoteErrors =
            [invalidCallback, abi.encodeWithSelector(AdapterBase.IncompleteInput.selector), invalidCallback];
        bytes[3] memory executeErrors = [
            abi.encodeWithSelector(StepContext.BadStepContext.selector),
            abi.encodeWithSelector(StepContext.PaymentBudgetExceeded.selector),
            invalidCallback
        ];
        for (uint8 i; i < 3; ++i) {
            pool.setMode(i == 0 ? 10 : i == 1 ? 12 : 13);
            vm.expectRevert(quoteErrors[i]);
            _quote();
            _expectExecuteRevert(executeErrors[i]);
        }
        pool.setMode(0);
        assertEq(_quote(), 1e18);
    }

    function testRejectsMalformedAndForeignQuoteRevertEnvelopes() public {
        pool.setMode(11);
        bytes[3] memory foreign = [
            abi.encode(uint256(1e18)),
            abi.encodeWithSelector(bytes4(0x12345678), uint256(1e18), uint256(1e18)),
            abi.encodeWithSelector(V3Quoter.QuoteResult.selector, uint256(1e18), uint256(1e18), uint256(0))
        ];
        for (uint256 i; i < 3; ++i) {
            // Envelopes that are not a well-formed QuoteResult are bubbled unchanged.
            pool.setRevertData(foreign[i]);
            vm.expectRevert(foreign[i]);
            _quote();
        }
        pool.setRevertData(abi.encodeWithSelector(V3Quoter.QuoteResult.selector, uint256(1), uint256(1e18)));
        vm.expectRevert(AdapterBase.IncompleteInput.selector);
        _quote();
        pool.setMode(0);
        assertEq(_quote(), 1e18);
    }

    /// @dev Without the SELF check, a delegator with V3Quoter's transient layout would get a QuoteResult envelope.
    function testQuoterCallbackRejectsDelegatecall() public {
        V3QuoterCallbackDelegator delegator = new V3QuoterCallbackDelegator();
        bytes memory reason =
            delegator.probe(address(quoter), abi.encodeCall(quoter.uniswapV3SwapCallback, (1, -2, "")));
        assertEq(reason, abi.encodeWithSelector(V3Binding.InvalidCallback.selector));
    }

    function testQuoterRejectsDelegatecallAndReturnsOneWord() public {
        bytes memory data = abi.encodeCall(quoter.quoteExactIn, (address(a), address(b), 1e18, hex"000bb8"));
        (bool delegated, bytes memory reason) = address(quoter).delegatecall(data);
        assertFalse(delegated);
        assertEq(reason, abi.encodeWithSelector(AdapterBase.InvalidExecutionContext.selector));
        (bool called, bytes memory result) = address(quoter).call(data);
        assertTrue(called);
        assertEq(result.length, 32);
        assertEq(abi.decode(result, (uint256)), 1e18);
        vm.prank(address(pool));
        vm.expectRevert(V3Binding.InvalidCallback.selector);
        quoter.uniswapV3SwapCallback(1, -1, "");
    }

    function testMaximumSignedInputIsAccepted() public {
        uint256 amount = uint256(type(int256).max);
        pool.setRate(0);
        assertEq(quoter.quoteExactIn(address(a), address(b), amount, hex"000bb8"), 0);
        a.mint(address(engine), amount);
        (uint256 actual, uint256 remaining) =
            engine.executeAndInspect(address(executor), address(a), address(b), amount, hex"000bb8");
        assertEq(actual, 0);
        assertEq(remaining, 0);
    }

    function testFuzzQuoteExecutionParity(uint96 raw, bool reverse, uint16 rawRate) public {
        uint256 amount = bound(raw, 1, 1e22);
        uint256 rate = bound(rawRate, 1, 20_000);
        pool.setRate(rate);
        (address input, address output) = reverse ? (address(b), address(a)) : (address(a), address(b));
        uint256 quote = quoter.quoteExactIn(input, output, amount, hex"000bb8");
        assertEq(quote, amount * rate / 10_000);
        assertEq(engine.execute(address(executor), input, output, amount, hex"000bb8"), quote);
    }
}
