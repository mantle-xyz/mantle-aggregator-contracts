// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RouterTestBase, B} from "../helpers/RouterTestBase.sol";

contract EngineErrorPositionsTest is RouterTestBase {
    bytes4 private constant QUOTE_FAILED = bytes4(keccak256("QuoteFailed(uint16,uint16)"));
    bytes4 private constant EXECUTOR_FAILED = bytes4(keccak256("ExecutorFailed(uint16,uint8,uint16)"));

    function testFuzzBaselineFailureReportsOriginalInstruction(bool sandbox, bool skipFirst, uint8 rawFailure) public {
        uint16 id = sandbox ? 2 : 1;
        v.setQuoteBehavior(uint8(bound(rawFailure, 1, 4)), false);
        bytes memory payload =
            abi.encodePacked(B.candidate(id, address(v), 0), uint8(1), B.candidate(id, address(v3), 0), uint16(0));
        _expectPrefix(skipFirst);
        vm.expectCall(address(v3), abi.encodeWithSelector(v3.quote.selector), uint64(0));
        vm.expectCall(address(v), abi.encodeWithSelector(v.swap.selector), uint64(0));
        // Failure 4 halts in the venue, one frame below the quoter, which bubbles the revert while
        // keeping its own 1/64 share; the uncapped baseline therefore still reports QuoteFailed.
        vm.expectRevert(abi.encodeWithSelector(QUOTE_FAILED, uint16(2), id));
        run(_routeWithPrefix(1, payload, skipFirst), 100, 1);
        _assertRollback();
    }

    function testFuzzFixedFailureReportsOriginalInstruction(bool skipFirst, uint8 rawPayment) public {
        uint8 payment = uint8(bound(rawPayment, 0, 2));
        v.setSwapBehavior(true, 0);
        _expectPrefix(skipFirst);
        vm.expectCall(address(v), abi.encodeWithSelector(v.swap.selector), uint64(1));
        vm.expectRevert(abi.encodeWithSelector(EXECUTOR_FAILED, uint16(2), uint8(0), uint16(1)));
        run(_routeWithPrefix(0, B.candidate(1, address(v), payment), skipFirst), 100, 1);
        _assertRollback();
    }

    function testFuzzJITWinnerFailureIdentifiesCandidateWithoutFallback(
        bool sandbox,
        bool skipFirst,
        bool skipCandidate
    ) public {
        uint16 id = sandbox ? 2 : 1;
        v2.configure(11_000, 10_000);
        v3.configure(12_000, 10_000);
        v.setQuoteBehavior(0, sandbox);
        v2.setQuoteBehavior(skipCandidate ? 1 : 0, sandbox);
        v3.setQuoteBehavior(0, sandbox);
        v3.setSwapBehavior(true, 0);
        bytes memory payload = abi.encodePacked(
            B.candidate(id, address(v), 0),
            uint8(2),
            B.candidate(id, address(v2), 0),
            B.candidate(id, address(v3), 0),
            uint16(0)
        );
        // Call expectations survive revert: rolled-back venue counters cannot prove no fallback.
        _expectPrefix(skipFirst);
        vm.expectCall(address(v), abi.encodeWithSelector(v.swap.selector), uint64(0));
        vm.expectCall(address(v3), abi.encodeWithSelector(v3.swap.selector), uint64(1));
        vm.expectRevert(abi.encodeWithSelector(EXECUTOR_FAILED, uint16(2), uint8(2), id));
        run(_routeWithPrefix(1, payload, skipFirst), 100, 1);
        _assertRollback();
    }

    function testFuzzJITBaselineExecutionFailureUsesCandidateZero(bool sandbox) public {
        uint16 id = sandbox ? 2 : 1;
        v.setSwapBehavior(true, 0);
        v3.setQuoteBehavior(1, false);
        bytes memory payload =
            abi.encodePacked(B.candidate(id, address(v), 0), uint8(1), B.candidate(id, address(v3), 0), uint16(0));
        _expectPrefix(false);
        vm.expectCall(address(v), abi.encodeWithSelector(v.swap.selector), uint64(1));
        vm.expectCall(address(v3), abi.encodeWithSelector(v3.swap.selector), uint64(0));
        vm.expectRevert(abi.encodeWithSelector(EXECUTOR_FAILED, uint16(2), uint8(0), id));
        run(_routeWithPrefix(1, payload, false), 100, 1);
        _assertRollback();
    }

    function testFuzzCallbackRejectionReportsInstruction(bool wrongSender, bool skipFirst) public {
        v.setCallbackMode(wrongSender ? 3 : 4);
        _expectPrefix(skipFirst);
        vm.expectCall(address(v), abi.encodeWithSelector(v.swap.selector), uint64(1));
        vm.expectRevert(abi.encodeWithSelector(EXECUTOR_FAILED, uint16(2), uint8(0), uint16(1)));
        run(_routeWithPrefix(0, B.candidate(1, address(v), 2), skipFirst), 100, 1);
        _assertRollback();
    }

    function _routeWithPrefix(uint8 opcode, bytes memory payload, bool skipFirst) private view returns (bytes memory) {
        bytes[] memory ins = new bytes[](3);
        ins[0] = B.single(0, 0, 1, skipFirst ? 1 : 5000, 1, B.candidate(1, address(v2), 0));
        // At input 100 this instruction rounds to zero; it still occupies route index 1.
        ins[1] = B.single(0, 0, 1, 1, 2, B.candidate(1, address(v2), 0));
        ins[2] = B.single(opcode, 0, 2, 0, 3, payload);
        return B.route(tokens2(address(a), address(b)), hex"00010101", ins);
    }

    function _expectPrefix(bool skipFirst) private {
        // Only the first instruction may use this venue. A fallback would add another call.
        vm.expectCall(address(v2), abi.encodeWithSelector(v2.swap.selector), uint64(skipFirst ? 0 : 1));
    }

    function _assertRollback() private view {
        assertEq(a.balanceOf(user), 1e30);
        assertEq(a.balanceOf(address(v2)), 1e30);
        assertEq(b.balanceOf(address(v2)), 1e30);
        assertEq(a.balanceOf(address(engine)), 0);
        assertEq(b.balanceOf(address(engine)), 0);
        assertEq(b.balanceOf(recipient), 0);
        assertEq(v2.calls(), 0);
    }
}
