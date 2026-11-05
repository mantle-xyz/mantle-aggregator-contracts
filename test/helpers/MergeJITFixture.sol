// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RouterTestBase, B, SwapRequest, ExecutionReceipt, RouterEngine, AggregatorRouter} from "./RouterTestBase.sol";
import {Token, VenueMock} from "./Mocks.sol";
import {IProtocolQuoter} from "../../src/interfaces/IProtocolAdapter.sol";

/// @dev A bounded A -> B split, B merge/JIT, B remainder -> C fixture, not a route interpreter.
abstract contract MergeJITFixture is RouterTestBase {
    VenueMock internal challenger;
    VenueMock internal tail;

    struct Scenario {
        uint256 amount;
        uint16 splitBps;
        uint16 jitBps;
        uint16 firstRate;
        uint16 secondRate;
        uint16 baselineQuoteRate;
        uint16 candidateQuoteRate;
        uint16 baselineSwapRate;
        uint16 candidateSwapRate;
        uint16 tailRate;
        uint16 threshold;
        bool baselineSandbox;
        bool candidateSandbox;
    }

    struct Expected {
        uint256 firstInput;
        uint256 secondInput;
        uint256 firstOutput;
        uint256 secondOutput;
        uint256 jitInput;
        uint256 tailInput;
        uint256 jitOutput;
        uint256 tailOutput;
        uint256 gross;
        bool candidateWins;
    }

    struct Snapshot {
        uint256[10][3] balances;
        uint256[5] calls;
        uint256[5] inputs;
        uint256[5] quoteCalls;
        uint256 allowance;
    }

    function setUp() public virtual override {
        super.setUp();
        challenger = new VenueMock();
        tail = new VenueMock();
        seed(challenger);
        seed(tail);
        Token[3] memory tokens = _tokens();
        address[10] memory holders = _holders();
        for (uint256 t; t < 3; ++t) {
            // Distinct pre-existing balances make accidental use of another holder's funds observable.
            for (uint256 h; h < 5; ++h) {
                tokens[t].mint(holders[h], 13 + 7 * t + h);
            }
        }
    }

    function _defaultScenario() internal pure returns (Scenario memory s) {
        s = Scenario(20_003, 3333, 6001, 10_100, 19_900, 10_000, 12_000, 9_000, 11_000, 13_000, 100, false, true);
    }

    function _boundedScenario(Scenario memory s) internal pure returns (Scenario memory) {
        s.amount = bound(s.amount, 1, 1e24);
        s.splitBps = uint16(bound(s.splitBps, 1, 10_000));
        s.jitBps = uint16(bound(s.jitBps, 1, 10_000));
        s.firstRate = uint16(bound(s.firstRate, 0, 30_000));
        s.secondRate = uint16(bound(s.secondRate, 0, 30_000));
        s.baselineQuoteRate = uint16(bound(s.baselineQuoteRate, 0, 30_000));
        s.candidateQuoteRate = uint16(bound(s.candidateQuoteRate, 0, 30_000));
        s.baselineSwapRate = uint16(bound(s.baselineSwapRate, 0, 30_000));
        s.candidateSwapRate = uint16(bound(s.candidateSwapRate, 0, 30_000));
        s.tailRate = uint16(bound(s.tailRate, 0, 30_000));
        s.threshold = uint16(bound(s.threshold, 0, 10_000));
        return s;
    }

    function _prepare(Scenario memory s) internal {
        // Fixed hops must use execution results; intentionally unrelated quotes must not matter.
        v.configure(29_999, s.firstRate);
        v2.configure(1, s.secondRate);
        v3.configure(s.baselineQuoteRate, s.baselineSwapRate);
        challenger.configure(s.candidateQuoteRate, s.candidateSwapRate);
        tail.configure(29_997, s.tailRate);
        v3.setQuoteBehavior(0, s.baselineSandbox);
        challenger.setQuoteBehavior(0, s.candidateSandbox);
        vm.prank(user);
        a.approve(address(router), s.amount + 17);
    }

    function _expected(Scenario memory s) internal pure returns (Expected memory e) {
        e.firstInput = s.amount * s.splitBps / 10_000;
        e.secondInput = s.amount - e.firstInput;
        e.firstOutput = e.firstInput * s.firstRate / 10_000;
        e.secondOutput = e.secondInput * s.secondRate / 10_000;
        uint256 merged = e.firstOutput + e.secondOutput;
        e.jitInput = merged * s.jitBps / 10_000;
        e.tailInput = merged - e.jitInput;
        uint256 baselineQuote = e.jitInput * s.baselineQuoteRate / 10_000;
        uint256 candidateQuote = e.jitInput * s.candidateQuoteRate / 10_000;
        // Cross multiplication is safe in this deliberately bounded model.
        e.candidateWins = candidateQuote > baselineQuote
            && candidateQuote * 10_000 >= baselineQuote * (10_000 + uint256(s.threshold));
        e.jitOutput = e.jitInput * (e.candidateWins ? s.candidateSwapRate : s.baselineSwapRate) / 10_000;
        e.tailOutput = e.tailInput * s.tailRate / 10_000;
        e.gross = e.jitOutput + e.tailOutput;
    }

    function _route(Scenario memory s) internal view returns (bytes memory) {
        address[] memory tokens = new address[](3);
        tokens[0] = address(a);
        tokens[1] = address(b);
        tokens[2] = address(c);
        bytes memory choices = abi.encodePacked(
            B.candidate(s.baselineSandbox ? 2 : 1, address(v3), 1),
            uint8(1),
            B.candidate(s.candidateSandbox ? 2 : 1, address(challenger), 2),
            s.threshold
        );
        bytes[] memory instructions = new bytes[](4);
        instructions[0] = B.single(0, 0, 1, s.splitBps, 1, B.candidate(1, address(v), 0));
        instructions[1] = B.single(0, 0, 2, 0, 2, B.candidate(1, address(v2), 1));
        instructions[2] = B.merge(1, 3, 1, s.jitBps, hex"0102", 4, choices);
        instructions[3] = B.single(0, 3, 2, 0, 5, B.candidate(1, address(tail), 1));
        return B.route(tokens, hex"000101010202", instructions);
    }

    function _execute(Scenario memory s, uint256 minimum) internal returns (ExecutionReceipt memory) {
        SwapRequest memory request = swapReq(address(a), address(c), s.amount, minimum);
        bytes memory route = _route(s);
        vm.prank(user);
        return router.swap(request, route);
    }

    function _expectQuotes(Expected memory e) internal {
        uint64 count = e.jitInput == 0 ? 0 : 1;
        // Match tokens, resolved input, venue, and payment payload at the actual adapter boundary.
        vm.expectCall(
            address(quoter),
            abi.encodeCall(
                IProtocolQuoter.quoteExactIn, (address(b), address(c), e.jitInput, abi.encode(address(v3), uint8(1)))
            ),
            count
        );
        vm.expectCall(
            address(quoter),
            abi.encodeCall(
                IProtocolQuoter.quoteExactIn,
                (address(b), address(c), e.jitInput, abi.encode(address(challenger), uint8(2)))
            ),
            count
        );
    }

    function _snapshot() internal view returns (Snapshot memory s) {
        Token[3] memory tokens = _tokens();
        address[10] memory holders = _holders();
        VenueMock[5] memory venues = _venues();
        for (uint256 t; t < 3; ++t) {
            for (uint256 h; h < 10; ++h) {
                s.balances[t][h] = tokens[t].balanceOf(holders[h]);
            }
        }
        for (uint256 i; i < 5; ++i) {
            s.calls[i] = venues[i].calls();
            s.inputs[i] = venues[i].lastInput();
            s.quoteCalls[i] = venues[i].quoteCalls();
        }
        s.allowance = a.allowance(user, address(router));
    }

    function _assertSuccess(Scenario memory s, Expected memory e, Snapshot memory before_, ExecutionReceipt memory r)
        internal
        view
    {
        assertEq(r.executionVersion, preparedVersion);
        assertEq(r.routeHash, keccak256(_route(s)));
        assertEq(r.payer, user);
        assertEq(r.recipient, recipient);
        assertEq(r.tokenIn, address(a));
        assertEq(r.tokenOut, address(c));
        assertEq(r.amountIn, s.amount);
        assertEq(r.feePolicyHash, spotHash);
        assertEq(r.feeToken, address(c));
        assertEq(r.grossAmountOut, e.gross);
        assertEq(r.netAmountOut, e.gross);
        assertEq(r.feeAmount, 0);

        before_.balances[0][0] -= s.amount;
        before_.balances[2][1] += e.gross;
        _applyVenue(before_, 0, 0, 1, e.firstInput, e.firstOutput);
        _applyVenue(before_, 1, 0, 1, e.secondInput, e.secondOutput);
        _applyVenue(before_, e.candidateWins ? 3 : 2, 1, 2, e.jitInput, e.jitOutput);
        _applyVenue(before_, 4, 1, 2, e.tailInput, e.tailOutput);
        before_.allowance -= s.amount;
        _assertSnapshot(before_);
    }

    function _applyVenue(Snapshot memory s, uint256 venue, uint256 input, uint256 output, uint256 amount, uint256 out)
        private
        pure
    {
        s.balances[input][venue + 5] += amount;
        s.balances[output][venue + 5] -= out;
        if (amount != 0) {
            ++s.calls[venue];
            s.inputs[venue] = amount;
        }
    }

    function _assertSnapshot(Snapshot memory expected) internal view {
        Snapshot memory actual = _snapshot();
        for (uint256 t; t < 3; ++t) {
            for (uint256 h; h < 10; ++h) {
                assertEq(actual.balances[t][h], expected.balances[t][h], "holder balance");
            }
        }
        for (uint256 i; i < 5; ++i) {
            assertEq(actual.calls[i], expected.calls[i], "only selected venues execute");
            assertEq(actual.inputs[i], expected.inputs[i], "actual swap input");
            assertEq(actual.quoteCalls[i], expected.quoteCalls[i], "sandbox quote state rolls back");
        }
        assertEq(actual.allowance, expected.allowance, "finite payer allowance");
        _assertIdle();
    }

    function _assertIdle() internal view {
        assertFalse(router.executionActive());
        Token[3] memory tokens = _tokens();
        VenueMock[5] memory venues = _venues();
        for (uint256 t; t < 3; ++t) {
            assertEq(tokens[t].allowance(address(router), address(engine)), 0);
            assertEq(tokens[t].allowance(address(engine), address(router)), 0);
            for (uint256 i; i < 5; ++i) {
                assertEq(tokens[t].allowance(address(router), address(venues[i])), 0);
                assertEq(tokens[t].allowance(address(engine), address(venues[i])), 0);
            }
        }
    }

    function _tokens() private view returns (Token[3] memory) {
        return [a, b, c];
    }

    function _venues() private view returns (VenueMock[5] memory) {
        return [v, v2, v3, challenger, tail];
    }

    function _holders() private view returns (address[10] memory) {
        return [
            user,
            recipient,
            treasury,
            address(router),
            address(engine),
            address(v),
            address(v2),
            address(v3),
            address(challenger),
            address(tail)
        ];
    }
}
