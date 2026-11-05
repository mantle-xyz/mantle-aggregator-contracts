// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {RouterTestBase, B, SwapRequest, RouterEngine} from "../helpers/RouterTestBase.sol";

contract EngineHopEventsTest is RouterTestBase {
    bytes32 private constant HOP_TOPIC = keccak256("HopExecuted(uint16,uint8,uint16,uint256,uint256)");
    bytes32 private constant SETTLED_TOPIC = keccak256(
        "SwapSettled(bytes32,address,address,(bytes32,bytes32,address,address,address,address,uint256,bytes32,address,uint256,uint256,uint256))"
    );

    function testFixedEventsUseActualAmountsInAllPaymentModes() public {
        v.configure(20_000, 11_000);
        v.setQuoteBehavior(1, false);
        for (uint8 mode; mode < 3; ++mode) {
            vm.recordLogs();
            run(fixedRoute(mode), 1000, 1100);
            Vm.Log[] memory hops = _recordedHops();
            assertEq(hops.length, 1);
            _assertHop(hops[0], 0, 0, 1, 1000, 1100);
        }
    }

    function testFuzzSplitEventsPreserveInstructionIndices(uint96 rawAmount, uint16 rawBps) public {
        uint256 amount = bound(rawAmount, 1, 1e24);
        uint16 bps = uint16(bound(rawBps, 1, 10_000));
        uint256 first = amount * bps / 10_000;
        uint256 remainder = amount - first;
        vm.recordLogs();
        run(_splitRoute(bps), amount, amount);
        Vm.Log[] memory hops = _recordedHops();
        assertEq(hops.length, (first == 0 ? 0 : 1) + (remainder == 0 ? 0 : 1));
        uint256 cursor;
        if (first != 0) _assertHop(hops[cursor++], 0, 0, 1, first, first);
        if (remainder != 0) _assertHop(hops[cursor], 1, 0, 1, remainder, remainder);
    }

    function testMergeEventsUseActualUpstreamOutputs() public {
        v.configure(10_100, 10_100);
        v2.configure(19_900, 19_900);
        address[] memory tokens = new address[](3);
        tokens[0] = address(a);
        tokens[1] = address(b);
        tokens[2] = address(c);
        bytes[] memory ins = new bytes[](4);
        ins[0] = B.single(0, 0, 1, 5000, 1, B.candidate(1, address(v), 0));
        ins[1] = B.single(0, 0, 2, 0, 2, B.candidate(1, address(v2), 0));
        ins[2] = B.merge(0, 3, 1, 6000, hex"0102", 4, B.candidate(1, address(v3), 0));
        ins[3] = B.single(0, 3, 2, 0, 5, B.candidate(1, address(v3), 0));
        bytes memory route = B.route(tokens, hex"000101010202", ins);
        SwapRequest memory req = swapReq(address(a), address(c), 200, 300);
        vm.recordLogs();
        vm.prank(user);
        router.swap(req, route);
        Vm.Log[] memory hops = _recordedHops();
        assertEq(hops.length, 4);
        _assertHop(hops[0], 0, 0, 1, 100, 101);
        _assertHop(hops[1], 1, 0, 1, 100, 199);
        _assertHop(hops[2], 2, 0, 1, 180, 180);
        _assertHop(hops[3], 3, 0, 1, 120, 120);
    }

    function testZeroInputJITDoesNotQuoteOrEmit() public {
        v.setQuoteBehavior(1, false);
        bytes memory payload = abi.encodePacked(B.candidate(1, address(v), 0), uint8(0), uint16(0));
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(1, 0, 1, 1, 1, payload);
        ins[1] = B.single(0, 0, 2, 0, 2, B.candidate(1, address(v2), 0));
        vm.recordLogs();
        run(B.route(tokens2(address(a), address(b)), hex"000101", ins), 1, 1);
        Vm.Log[] memory hops = _recordedHops();
        assertEq(hops.length, 1);
        _assertHop(hops[0], 1, 0, 1, 1, 1);
        assertEq(v.calls(), 0);
    }

    function testNonzeroInputWithZeroOutputStillEmits() public {
        v.configure(10_000, 0);
        vm.recordLogs();
        run(_splitRoute(5000), 100, 50);
        Vm.Log[] memory hops = _recordedHops();
        assertEq(hops.length, 2);
        _assertHop(hops[0], 0, 0, 1, 50, 0);
        _assertHop(hops[1], 1, 0, 1, 50, 50);
    }

    function testJITEventsIdentifyWinnerAndActualOutputInBothQuoteModes() public {
        v2.configure(12_000, 9_000);
        v3.configure(12_500, 9_500);
        for (uint16 id = 1; id <= 2; ++id) {
            // Adapter 2 quotes through the reverting sandbox. Candidate indices must still
            // distinguish different venues that share the same Adapter ID.
            v.setQuoteBehavior(0, id == 2);
            v2.setQuoteBehavior(0, id == 2);
            v3.setQuoteBehavior(0, id == 2);
            bytes memory payload = abi.encodePacked(
                B.candidate(id, address(v), 0),
                uint8(2),
                B.candidate(id, address(v2), 0),
                B.candidate(id, address(v3), 0),
                uint16(0)
            );
            vm.recordLogs();
            run(routeFor(address(a), address(b), payload, 1), 1000, 950);
            Vm.Log[] memory hops = _recordedHops();
            assertEq(hops.length, 1, "quotes and unselected candidates must not emit hop events");
            _assertHop(hops[0], 0, 2, id, 1000, 950);
            assertEq(v.quoteCalls(), 0);
            assertEq(v2.quoteCalls(), 0);
            assertEq(v3.quoteCalls(), 0);
        }
    }

    function testFuzzJITBaselineEventOnTieOrCandidateFailure(bool candidateFails) public {
        v2.setQuoteBehavior(candidateFails ? 1 : 0, false);
        vm.recordLogs();
        run(jit(1, 1, 0), 1000, 1000);
        Vm.Log[] memory hops = _recordedHops();
        assertEq(hops.length, 1);
        _assertHop(hops[0], 0, 0, 1, 1000, 1000);
    }

    function testRepeatedRouteCallsKeepSeparateSettlementBoundaries() public {
        bytes memory route = fixedRoute(0);
        vm.recordLogs();
        run(route, 1000, 1000);
        run(route, 1000, 1000);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool awaitingSettlement;
        uint256 settlements;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0) continue;
            if (logs[i].emitter == address(engine) && logs[i].topics[0] == HOP_TOPIC) {
                assertFalse(awaitingSettlement, "previous swap must settle before the next execution");
                _assertHop(logs[i], 0, 0, 1, 1000, 1000);
                awaitingSettlement = true;
            } else if (logs[i].emitter == address(router) && logs[i].topics[0] == SETTLED_TOPIC) {
                assertTrue(awaitingSettlement, "settlement must follow its hop");
                assertEq(logs[i].topics[1], keccak256(route));
                awaitingSettlement = false;
                ++settlements;
            }
        }
        assertEq(settlements, 2);
        assertFalse(awaitingSettlement);
    }

    function testDispatchFailureDoesNotReachHopEmission() public {
        v.setSwapBehavior(true, 0);
        vm.recordLogs();
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.ExecutorFailed.selector, uint16(0), uint8(0), uint16(1)));
        run(fixedRoute(0), 1000, 1);
        assertEq(_recordedHops().length, 0);
    }

    function _splitRoute(uint16 bps) private view returns (bytes memory) {
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(0, 0, 1, bps, 1, B.candidate(1, address(v), 0));
        ins[1] = B.single(0, 0, 2, 0, 2, B.candidate(1, address(v2), 0));
        return B.route(tokens2(address(a), address(b)), hex"000101", ins);
    }

    function _recordedHops() private returns (Vm.Log[] memory hops) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 count;
        for (uint256 i; i < logs.length; ++i) {
            if (_isHop(logs[i])) ++count;
        }
        hops = new Vm.Log[](count);
        uint256 cursor;
        for (uint256 i; i < logs.length; ++i) {
            if (_isHop(logs[i])) hops[cursor++] = logs[i];
        }
    }

    function _isHop(Vm.Log memory entry) private view returns (bool) {
        return entry.emitter == address(engine) && entry.topics.length != 0 && entry.topics[0] == HOP_TOPIC;
    }

    function _assertHop(
        Vm.Log memory entry,
        uint16 instructionIndex,
        uint8 candidateIndex,
        uint16 adapterId,
        uint256 amountIn,
        uint256 amountOut
    ) private view {
        assertEq(entry.emitter, address(engine));
        assertEq(entry.topics.length, 1, "hop event has only the signature topic");
        assertEq(entry.topics[0], HOP_TOPIC);
        assertEq(entry.data, abi.encode(instructionIndex, candidateIndex, adapterId, amountIn, amountOut));
    }
}
