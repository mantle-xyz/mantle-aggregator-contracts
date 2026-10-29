// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    RouterTestBase,
    ExecutionReceipt,
    RouterEngine,
    IAdapterRegistry,
    AggregatorRouter,
    SwapRequest
} from "../helpers/RouterTestBase.sol";
import {BoundedCall} from "../../src/engine/libraries/BoundedCall.sol";
import {IProtocolQuoter} from "../../src/interfaces/IProtocolAdapter.sol";

contract GasBudgetQuoter is IProtocolQuoter {
    uint256 private immutable burn;

    constructor(uint256 burn_) {
        burn = burn_;
    }

    function quoteExactIn(address, address, uint256, bytes calldata) external view returns (uint256) {
        uint256 started = gasleft();
        while (started - gasleft() < burn) {}
        return 1100;
    }
}

contract GasErrorQuoter is IProtocolQuoter {
    error InsufficientQuoteGas();

    function quoteExactIn(address, address, uint256, bytes calldata) external pure returns (uint256) {
        revert InsufficientQuoteGas();
    }
}

contract SandboxGasHarness {
    error QuoteResult(uint256 value);
    error InvalidQuote();

    function quote(address quoter, uint256 childGas) external returns (bool ok, uint256 value) {
        return BoundedCall.sandbox(
            address(this), abi.encodeCall(this.child, (quoter)), childGas, QuoteResult.selector, 50_000
        );
    }

    function child(address quoter) external {
        require(msg.sender == address(this));
        (bool ok, uint256 value) = BoundedCall.word(
            quoter,
            abi.encodeCall(IProtocolQuoter.quoteExactIn, (address(1), address(2), 1000, bytes(""))),
            2_000_000,
            false,
            0
        );
        if (!ok) revert InvalidQuote();
        revert QuoteResult(value);
    }
}

contract EngineQuoteGasTest is RouterTestBase {
    uint256 private constant QUOTE_GAS = 2_000_000;
    GasBudgetQuoter internal gasQuoter;

    function setUp() public override {
        super.setUp();
        gasQuoter = new GasBudgetQuoter(1_980_000);
        setGasQuoter(address(gasQuoter));
        v.configure(11_000, 11_000);
        v2.configure(11_000, 11_000);
    }

    function testSandboxAndStaticBaselineReceiveAtLeastConfiguredGas() public {
        bytes memory data = abi.encode(address(v), uint8(0));
        assertDirectQuoteFits(data);
        ExecutionReceipt memory sandbox = run(baselineRoute(2, data), 1000, 1100);
        ExecutionReceipt memory direct = run(baselineRoute(3, data), 1000, 1100);
        assertEq(sandbox.netAmountOut, direct.netAmountOut);
        assertEq(v.calls(), 2);
    }

    function testSandboxAndStaticChooseSameBetterCandidate() public {
        v.configure(10_000, 10_000);
        run(jit(1, 2, 0), 1000, 1100);
        assertEq(v2.calls(), 1);
        assertEq(v.calls(), 0);
        run(jit(1, 3, 0), 1000, 1100);
        assertEq(v2.calls(), 2);
        assertEq(v.calls(), 0);
    }

    function testMaximumRoutePayloadPreservesQuoteBudget() public {
        // Route header (47), instruction (9), candidate header (4), and JIT suffix (3).
        bytes memory data = bytes.concat(abi.encode(address(v), uint8(0)), new bytes(65_473 - 64));
        bytes memory route = baselineRoute(2, data);
        assertEq(route.length, engine.MAX_ROUTE_BYTES());
        assertDirectQuoteFits(data);
        ExecutionReceipt memory result = run(route, 1000, 1100);
        assertEq(result.netAmountOut, 1100);
        ExecutionReceipt memory direct = run(baselineRoute(3, data), 1000, 1100);
        assertEq(direct.netAmountOut, result.netAmountOut);
        assertEq(v.calls(), 2);
    }

    function testBaselineQuoteIsNotCappedByRegisteredBudget() public {
        setGasQuoter(address(new GasBudgetQuoter(QUOTE_GAS + 10_000)));
        bytes memory data = abi.encode(address(v), uint8(0));
        for (uint16 id = 2; id <= 3; ++id) {
            ExecutionReceipt memory result = run(baselineRoute(id, data), 1000, 1100);
            assertEq(result.netAmountOut, 1100);
        }
        assertEq(v.calls(), 2);
    }

    function testBaselineNeedsOnlyTheGasItUses() public {
        // The registered cap is the Engine maximum; the old precheck needed more than this transaction.
        setGasQuoter(address(new GasBudgetQuoter(50_000)));
        bytes memory data = abi.encode(address(v), uint8(0));
        for (uint16 id = 2; id <= 3; ++id) {
            (bool ok, bytes memory reason) = swapWithGas(baselineRoute(id, data), 1_000_000);
            assertTrue(ok, string(reason));
        }
        assertLt(1_000_000, BoundedCall.gasRequired(QUOTE_GAS, engine.QUOTE_GAS_RESERVE()));
        assertEq(v.calls(), 2);
    }

    function testBaselineExhaustingTransactionGasRevertsAsInsufficientGas() public {
        bytes memory data = abi.encode(address(v), uint8(0));
        for (uint16 id = 2; id <= 3; ++id) {
            assertTransactionGasRejected(baselineRoute(id, data), 1_500_000);
        }
        assertEq(v.calls(), 0);
    }

    function testQuoterCannotSpoofInsufficientGasAsBaseline() public {
        setGasQuoter(address(new GasErrorQuoter()));
        bytes memory data = abi.encode(address(v), uint8(0));
        for (uint16 id = 2; id <= 3; ++id) {
            vm.expectRevert(abi.encodeWithSelector(RouterEngine.QuoteFailed.selector, uint16(0), id));
            run(baselineRoute(id, data), 1000, 1);
        }
        assertEq(v.calls(), 0);
    }

    function testMaximumPayloadOptionalSandboxCandidateKeepsItsBudget() public {
        // Baseline (Classic mock, 68 bytes) plus a sandbox candidate padded to the maximum route size.
        v.configure(10_000, 10_000);
        bytes memory base = abi.encode(address(v), uint8(0));
        bytes memory data = bytes.concat(abi.encode(address(v2), uint8(0)), new bytes(65_473 - 68 - 64));
        bytes memory payload = abi.encodePacked(
            uint16(1), uint16(base.length), base, uint8(1), uint16(2), uint16(data.length), data, uint16(0)
        );
        bytes memory route = routeFor(address(a), address(b), payload, 1);
        assertEq(route.length, engine.MAX_ROUTE_BYTES());
        ExecutionReceipt memory result = run(route, 1000, 1100);
        assertEq(result.netAmountOut, 1100);
        assertEq(v2.calls(), 1);
        assertEq(v.calls(), 0);
    }

    function testHeavyBaselineCannotStarveOptionalCandidate() public {
        // The uncapped baseline uses 1.98M; what remains cannot fund the candidate's 2M cap.
        for (uint16 baselineId = 2; baselineId <= 3; ++baselineId) {
            bytes memory data = abi.encode(address(v), uint8(0));
            bytes memory payload = abi.encodePacked(
                baselineId,
                uint16(data.length),
                data,
                uint8(1),
                uint16(5 - baselineId),
                uint16(data.length),
                data,
                uint16(0)
            );
            assertTransactionGasRejected(routeFor(address(a), address(b), payload, 1), 3_500_000);
        }
        assertEq(v.calls(), 0);
    }

    function testBaselineExhaustionAtLargeGasLimitReportsInsufficientGas() public {
        // Above ~3.5M, EIP-150 retains more than the reserve; the sandbox must report exhaustion
        // itself, or the outer frame would keep two 1/64 shares and classify it as QuoteFailed.
        setGasQuoter(address(new GasBudgetQuoter(100_000_000)));
        bytes memory data = abi.encode(address(v), uint8(0));
        for (uint16 id = 2; id <= 3; ++id) {
            assertTransactionGasRejected(baselineRoute(id, data), 10_000_000);
        }
        assertEq(v.calls(), 0);
    }

    function testOverBudgetCandidatesAreSkippedInBothModes() public {
        setGasQuoter(address(new GasBudgetQuoter(QUOTE_GAS + 10_000)));
        v.configure(10_000, 10_000);
        run(jit(1, 2, 0), 1000, 1000);
        run(jit(1, 3, 0), 1000, 1000);
        assertEq(v.calls(), 2);
        assertEq(v2.calls(), 0);
    }

    function testInsufficientTransactionGasCannotSilentlySkipCandidate() public {
        v.configure(10_000, 10_000);
        for (uint16 id = 2; id <= 3; ++id) {
            bytes memory route = jit(1, id, 0);
            assertTransactionGasRejected(route, 2_000_000);
        }
        assertEq(v.calls(), 0);
        assertEq(v2.calls(), 0);
    }

    function testInsufficientTransactionGasRejectsLargeSandboxPayload() public {
        bytes memory data = bytes.concat(abi.encode(address(v), uint8(0)), new bytes(65_473 - 64));
        assertTransactionGasRejected(baselineRoute(2, data), 2_000_000);
        assertEq(v.calls(), 0);
    }

    function testInnerSandboxGasGuardBubblesInsteadOfBecomingQuoteFailure() public {
        SandboxGasHarness harness = new SandboxGasHarness();
        vm.expectRevert(BoundedCall.InsufficientQuoteGas.selector);
        harness.quote(address(gasQuoter), 100_000);

        (bool ok, uint256 value) = harness.quote(address(gasQuoter), 2_100_000);
        assertTrue(ok);
        assertEq(value, 1100);
    }

    function testQuoterCannotSpoofEngineInsufficientGasError() public {
        setGasQuoter(address(new GasErrorQuoter()));
        v.configure(10_000, 10_000);
        run(jit(1, 2, 0), 1000, 1000);
        run(jit(1, 3, 0), 1000, 1000);
        assertEq(v.calls(), 2);
        assertEq(v2.calls(), 0);
    }

    function setGasQuoter(address target) private {
        IAdapterRegistry.AdapterEntry memory entry = registry.getAdapter(2);
        entry.quoter = target;
        entry.quoterCodehash = target.codehash;
        entry.quoteGasLimit = uint32(QUOTE_GAS);
        registry.set(2, entry);
        entry.quoteMode = IAdapterRegistry.QuoteMode.STATIC;
        registry.set(3, entry);
    }

    function baselineRoute(uint16 id, bytes memory data) private view returns (bytes memory) {
        bytes memory payload = abi.encodePacked(id, uint16(data.length), data, uint8(0), uint16(0));
        return routeFor(address(a), address(b), payload, 1);
    }

    function assertDirectQuoteFits(bytes memory data) private view {
        (bool ok, bytes memory result) = address(gasQuoter).staticcall{gas: QUOTE_GAS}(
            abi.encodeCall(IProtocolQuoter.quoteExactIn, (address(a), address(b), 1000, data))
        );
        assertTrue(ok);
        assertEq(abi.decode(result, (uint256)), 1100);
    }

    function swapWithGas(bytes memory route, uint256 gasLimit) private returns (bool ok, bytes memory reason) {
        SwapRequest memory request = swapReq(address(a), address(b), 1000, 1);
        vm.prank(user);
        (ok, reason) = address(router).call{gas: gasLimit}(abi.encodeCall(AggregatorRouter.swap, (request, route)));
    }

    function assertTransactionGasRejected(bytes memory route, uint256 gasLimit) private {
        (bool ok, bytes memory reason) = swapWithGas(route, gasLimit);
        assertFalse(ok);
        assertEq(reason, abi.encodeWithSelector(BoundedCall.InsufficientQuoteGas.selector));
    }
}
