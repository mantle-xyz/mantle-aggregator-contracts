// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {RouteDecoder} from "../../src/engine/libraries/RouteDecoder.sol";
import {RouteTypes as T} from "../../src/engine/libraries/RouteTypes.sol";
import {ProgramValidator} from "../../src/engine/libraries/ProgramValidator.sol";

contract RouteDecoderHarness {
    function decode(bytes calldata route, uint256 instructions, uint256 candidates, uint256 members)
        external
        pure
        returns (T.Program memory)
    {
        return RouteDecoder.decode(route, instructions, candidates, members);
    }

    function validate(bytes calldata route, address input, address output) external pure returns (bool[] memory) {
        return ProgramValidator.validate(RouteDecoder.decode(route, 32, 8, 4), input, output);
    }
}

contract RouteDecoderTest is Test {
    RouteDecoderHarness private harness;

    function setUp() public {
        harness = new RouteDecoderHarness();
    }

    // Independent byte vectors from the compiler design; no production encoder builds these.
    // One-byte protocol data is illustrative and is not a production adapter payload.
    function _splitMerge() private pure returns (bytes memory) {
        return bytes.concat(
            hex"0104070005",
            hex"1111111111111111111111111111111111111111",
            hex"2222222222222222222222222222222222222222",
            hex"3333333333333333333333333333333333333333",
            hex"4444444444444444444444444444444444444444",
            hex"00010102010103",
            hex"010001000d0001138800070001a101000b0001f10001",
            hex"000002000500010dac00070001a2",
            hex"00000300050002000000080001c1",
            hex"00000400050300000000070001a3",
            hex"010106000d050000000301020400080001c201000c0001f20001"
        );
    }

    function _mergeSplit() private pure returns (bytes memory) {
        return bytes.concat(
            hex"0103060004",
            hex"5555555555555555555555555555555555555555",
            hex"6666666666666666666666666666666666666666",
            hex"7777777777777777777777777777777777777777",
            hex"000101010202",
            hex"00000100050001138800090001e1",
            hex"00000200050002000000090001e2",
            hex"00010400050301177002010200090001b1",
            hex"00000500050302000000090001b2"
        );
    }

    function _decode(bytes memory route) private view returns (T.Program memory) {
        return harness.decode(route, 32, 8, 4);
    }

    function _input(T.Instruction memory ins, uint8 opcode, uint8 slot, uint8 mode, uint16 bps, uint8 output)
        private
        pure
    {
        assertEq(ins.opcode, opcode);
        assertEq(ins.input.slot, slot);
        assertEq(ins.input.amountMode, mode);
        assertEq(ins.input.bps, bps);
        assertEq(ins.outputSlot, output);
    }

    function _candidate(T.Candidate memory c, uint16 adapter, bytes memory data) private pure {
        assertEq(c.adapterId, adapter);
        assertEq(c.data, data);
        assertEq(c.entry.executor, address(0), "registry binding is not part of the wire format");
    }

    function testCompiler182ByteVectorEveryFieldAndTerminal() public view {
        bytes memory route = _splitMerge();
        assertEq(route.length, 182);
        T.Program memory p = _decode(route);
        assertEq(p.tokens.length, 4);
        for (uint256 i; i < 4; ++i) {
            assertEq(
                p.tokens[i], address(uint160(uint256(uint160(0x1111111111111111111111111111111111111111)) * (i + 1)))
            );
        }
        assertEq(abi.encode(p.slotTokens), abi.encode(_slotTokens(hex"00010102010103")));
        assertEq(p.instructions.length, 5);
        _input(p.instructions[0], 1, 0, 1, 5000, 1);
        _input(p.instructions[1], 0, 0, 1, 3500, 2);
        _input(p.instructions[2], 0, 0, 2, 0, 3);
        _input(p.instructions[3], 0, 3, 0, 0, 4);
        _input(p.instructions[4], 1, 5, 0, 0, 6);
        for (uint256 i; i < 5; ++i) {
            bool jit = i == 0 || i == 4;
            assertEq(p.instructions[i].input.mode, i == 4 ? 1 : 0);
            assertEq(p.instructions[i].input.members.length, i == 4 ? 3 : 0);
            assertEq(p.instructions[i].candidates.length, jit ? 2 : 1);
            assertEq(p.instructions[i].minImprovementBps, jit ? 1 : 0);
        }
        assertEq(abi.encode(p.instructions[4].input.members), abi.encode(_slotTokens(hex"010204")));
        _candidate(p.instructions[0].candidates[0], 7, hex"a1");
        _candidate(p.instructions[0].candidates[1], 11, hex"f1");
        _candidate(p.instructions[1].candidates[0], 7, hex"a2");
        _candidate(p.instructions[2].candidates[0], 8, hex"c1");
        _candidate(p.instructions[3].candidates[0], 7, hex"a3");
        _candidate(p.instructions[4].candidates[0], 8, hex"c2");
        _candidate(p.instructions[4].candidates[1], 12, hex"f2");
        bool[] memory terminals = harness.validate(route, p.tokens[0], p.tokens[3]);
        for (uint256 i; i < 7; ++i) {
            assertEq(terminals[i], i == 6);
        }
    }

    function testCompiler130ByteVectorEveryFieldAndTerminals() public view {
        bytes memory route = _mergeSplit();
        assertEq(route.length, 130);
        T.Program memory p = _decode(route);
        assertEq(p.tokens.length, 3);
        assertEq(p.tokens[0], 0x5555555555555555555555555555555555555555);
        assertEq(p.tokens[1], 0x6666666666666666666666666666666666666666);
        assertEq(p.tokens[2], 0x7777777777777777777777777777777777777777);
        assertEq(abi.encode(p.slotTokens), abi.encode(_slotTokens(hex"000101010202")));
        assertEq(p.instructions.length, 4);
        _input(p.instructions[0], 0, 0, 1, 5000, 1);
        _input(p.instructions[1], 0, 0, 2, 0, 2);
        _input(p.instructions[2], 0, 3, 1, 6000, 4);
        _input(p.instructions[3], 0, 3, 2, 0, 5);
        bytes memory keys = hex"e1e2b1b2";
        for (uint256 i; i < 4; ++i) {
            assertEq(p.instructions[i].input.mode, i == 2 ? 1 : 0);
            assertEq(p.instructions[i].input.members.length, i == 2 ? 2 : 0);
            assertEq(p.instructions[i].candidates.length, 1);
            assertEq(p.instructions[i].minImprovementBps, 0);
            _candidate(p.instructions[i].candidates[0], 9, abi.encodePacked(keys[i]));
        }
        assertEq(abi.encode(p.instructions[2].input.members), abi.encode(_slotTokens(hex"0102")));
        bool[] memory terminals = harness.validate(route, p.tokens[0], p.tokens[2]);
        for (uint256 i; i < 6; ++i) {
            assertEq(terminals[i], i == 4 || i == 5);
        }
    }

    function testNestedCandidateLengthCannotReadNextInstruction() public {
        bytes memory route = _splitMerge();
        route[110] = 0x04; // Candidate data begins at 111; payload ends at 114.
        _malformed(route, 111);
    }

    function testShortPayloadCannotBorrowJitThresholdFromNextInstruction() public {
        bytes memory route = _splitMerge();
        route[96] = 0x0c; // Threshold needs [112,114), but declared end is 113.
        _malformed(route, 112);
    }

    function testLongPayloadCannotAbsorbNextOpcode() public {
        bytes memory route = _splitMerge();
        route[96] = 0x0e;
        _malformed(route, 114);
    }

    function testExtraJitCandidateCannotBorrowFollowingHeader() public {
        bytes memory route = _splitMerge();
        route[106] = 0x02;
        _malformed(route, 114);
    }

    function testOversizedPayloadAndCandidateLengthAreBounded() public {
        bytes memory route = _splitMerge();
        route[95] = 0xff;
        _malformed(route, 101);
        route = _splitMerge();
        route[103] = 0xff;
        _malformed(route, 105);
    }

    function testInvalidFieldOffsetsReferToOriginalRoute() public {
        uint256[8] memory positions = [uint256(85), 92, 93, 94, 97, 98, 99, 166];
        for (uint256 i; i < positions.length; ++i) {
            bytes memory route = _splitMerge();
            route[positions[i]] = 0xff;
            _malformed(route, positions[i]);
        }
        bytes memory data = _splitMerge();
        data[135] = 0x01; // Nonzero bps on REMAINDER.
        _malformed(data, 135);
        data = _splitMerge();
        data[162] = 0x02; // MERGE_INTO cannot use REMAINDER.
        _malformed(data, 162);
    }

    function testEveryTruncationOfBothVectorsAndTrailingDataRejected() public {
        for (uint256 fixture; fixture < 2; ++fixture) {
            bytes memory route = fixture == 0 ? _splitMerge() : _mergeSplit();
            for (uint256 n; n < route.length; ++n) {
                bytes memory truncated = new bytes(n);
                for (uint256 j; j < n; ++j) {
                    truncated[j] = route[j];
                }
                vm.expectPartialRevert(RouteDecoder.MalformedRoute.selector);
                harness.decode(truncated, 32, 8, 4);
            }
            _malformed(bytes.concat(route, hex"00"), route.length);
        }
    }

    function testResourceCapsOnlyRejectActualExcess() public {
        bytes memory route = _splitMerge();
        vm.expectRevert(RouteDecoder.ResourceLimit.selector);
        harness.decode(route, 4, 8, 4);
        vm.expectRevert(RouteDecoder.ResourceLimit.selector);
        harness.decode(route, 32, 0, 4);
        vm.expectRevert(RouteDecoder.ResourceLimit.selector);
        harness.decode(route, 32, 8, 2);
        // Exact inclusive boundaries must still decode.
        harness.decode(_splitMerge(), 5, 1, 3);
    }

    function testZeroTableAndInstructionCountsAreMalformedAtFieldStart() public {
        for (uint256 offset = 1; offset <= 3; ++offset) {
            bytes memory route = _splitMerge();
            route[offset] = 0;
            if (offset == 3) route[4] = 0; // Instruction count spans bytes 3 and 4.
            _malformed(route, offset);
        }
    }

    function testMergeNeedsAtLeastTwoMembersAtCountFieldOffset() public {
        for (uint8 count; count < 2; ++count) {
            bytes memory route = _splitMerge();
            route[165] = bytes1(count);
            _malformed(route, 165);
        }
    }

    function testJitWithoutAlternativesHasBaselineAndThreshold() public view {
        bytes memory route = _oneInstruction(abi.encodePacked(uint16(17), uint16(0), uint8(0), uint16(65535)), true);
        // Zero alternatives is valid even when the configured alternative limit is zero.
        T.Program memory p = harness.decode(route, 1, 0, 0);
        assertEq(p.instructions[0].candidates.length, 1);
        assertEq(p.instructions[0].minImprovementBps, 65535);
        _candidate(p.instructions[0].candidates[0], 17, "");
    }

    function testFuzzCandidateDataIsOpaqueAndNotInstructionBytes(uint16 id, bytes memory data) public view {
        // Bound only test gas; production enforces the total route-byte limit in Engine.
        if (data.length > 2048) return;
        bytes memory route = _oneInstruction(abi.encodePacked(id, uint16(data.length), data), false);
        T.Program memory p = _decode(route);
        _candidate(p.instructions[0].candidates[0], id, data);
        assertEq(p.instructions[0].candidates.length, 1);
    }

    function testFuzzMutatedCompilerVectorNeverPanics(uint16 position, bytes1 value, bool mergeSplit) public view {
        bytes memory route = mergeSplit ? _mergeSplit() : _splitMerge();
        route[uint256(position) % route.length] = value;
        _assertOnlyDecoderError(route);
    }

    function testFuzzMalformedInputNeverPanics(bytes memory route) public view {
        _assertOnlyDecoderError(route);
    }

    function _assertOnlyDecoderError(bytes memory route) private view {
        (bool ok, bytes memory result) = address(harness).staticcall(abi.encodeCall(harness.decode, (route, 32, 8, 4)));
        if (ok) return;
        assertGe(result.length, 4);
        bytes4 selector = bytes4(result);
        assertTrue(
            selector == RouteDecoder.MalformedRoute.selector || selector == RouteDecoder.UnsupportedFormat.selector
                || selector == RouteDecoder.ResourceLimit.selector,
            "unexpected failure or panic"
        );
    }

    function _oneInstruction(bytes memory payload, bool jit) private pure returns (bytes memory) {
        return abi.encodePacked(
            hex"0102020001",
            address(1),
            address(2),
            hex"0001",
            uint8(jit ? 1 : 0),
            uint8(0),
            uint8(1),
            uint16(payload.length),
            hex"00000000",
            payload
        );
    }

    function _slotTokens(bytes memory packed) private pure returns (uint8[] memory slots) {
        slots = new uint8[](packed.length);
        for (uint256 i; i < packed.length; ++i) {
            slots[i] = uint8(packed[i]);
        }
    }

    function _malformed(bytes memory route, uint256 offset) private {
        vm.expectRevert(abi.encodeWithSelector(RouteDecoder.MalformedRoute.selector, offset));
        harness.decode(route, 32, 8, 4);
    }
}
