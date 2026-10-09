// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {RouteTypes as T} from "./RouteTypes.sol";

/// @notice Route compiler formatVersion=1, big endian; consumes every byte at every nesting level.
library RouteDecoder {
    error MalformedRoute(uint256 offset);
    error UnsupportedFormat(uint8 version);
    error ResourceLimit();

    struct Reader {
        bytes data;
        uint256 cursor;
    }

    function decode(bytes memory route, uint256 maxInstructions, uint256 maxCandidates, uint256 maxMerge)
        internal
        pure
        returns (T.Program memory p)
    {
        Reader memory r = Reader(route, 0);
        uint8 version = u8(r);
        if (version != 1) revert UnsupportedFormat(version);
        uint256 nt = u8(r);
        uint256 ns = u8(r);
        uint256 ni = u16(r);
        if (nt == 0 || ns == 0 || ni == 0 || ni > maxInstructions) revert ResourceLimit();
        p.tokens = new address[](nt);
        for (uint256 i; i < nt; ++i) {
            p.tokens[i] = address(uint160(number(r, 20)));
        }
        p.slotTokens = new uint8[](ns);
        for (uint256 i; i < ns; ++i) {
            p.slotTokens[i] = u8(r);
            if (p.slotTokens[i] >= nt) revert MalformedRoute(r.cursor);
        }
        p.instructions = new T.Instruction[](ni);
        for (uint256 i; i < ni; ++i) {
            T.Instruction memory ins;
            ins.opcode = u8(r);
            ins.input.mode = u8(r);
            ins.outputSlot = u8(r);
            uint256 payloadLength = u16(r);
            ins.input.slot = u8(r);
            ins.input.amountMode = u8(r);
            ins.input.bps = u16(r);
            if (
                ins.opcode > T.JIT_SWAP || ins.input.mode > T.MERGE_INTO || ins.outputSlot >= ns || ins.input.slot >= ns
                    || ins.input.amountMode > T.REMAINDER
            ) {
                revert MalformedRoute(r.cursor);
            }
            if (ins.input.amountMode == T.BPS) {
                if (ins.input.bps == 0 || ins.input.bps > 10_000) revert MalformedRoute(r.cursor);
            } else if (ins.input.bps != 0) {
                revert MalformedRoute(r.cursor);
            }
            if (ins.input.mode == T.MERGE_INTO) {
                if (ins.input.amountMode == T.REMAINDER) revert MalformedRoute(r.cursor);
                uint256 count = u8(r);
                if (count < 2 || count > maxMerge) revert ResourceLimit();
                ins.input.members = new uint8[](count);
                for (uint256 k; k < count; ++k) {
                    ins.input.members[k] = u8(r);
                    if (ins.input.members[k] >= ns) revert MalformedRoute(r.cursor);
                }
            }
            Reader memory q = Reader(take(r, payloadLength), 0);
            T.Candidate memory baseline = candidate(q);
            uint256 nc = ins.opcode == T.JIT_SWAP ? u8(q) : 0;
            if (nc > maxCandidates) revert ResourceLimit();
            ins.candidates = new T.Candidate[](nc + 1);
            ins.candidates[0] = baseline;
            for (uint256 j; j < nc; ++j) {
                ins.candidates[j + 1] = candidate(q);
            }
            if (ins.opcode == T.JIT_SWAP) ins.minImprovementBps = u16(q);
            if (q.cursor != q.data.length) revert MalformedRoute(r.cursor);
            p.instructions[i] = ins;
        }
        if (r.cursor != route.length) revert MalformedRoute(r.cursor);
    }

    function candidate(Reader memory r) private pure returns (T.Candidate memory c) {
        c.adapterId = u16(r);
        uint256 length = u16(r);
        c.data = take(r, length);
    }

    function u8(Reader memory r) private pure returns (uint8) {
        return uint8(number(r, 1));
    }

    function u16(Reader memory r) private pure returns (uint16) {
        return uint16(number(r, 2));
    }

    function number(Reader memory r, uint256 size) private pure returns (uint256 value) {
        if (r.cursor > r.data.length || size > r.data.length - r.cursor) revert MalformedRoute(r.cursor);
        bytes memory data = r.data;
        uint256 pos = r.cursor;
        assembly ("memory-safe") { value := shr(mul(sub(32, size), 8), mload(add(add(data, 32), pos))) }
        r.cursor += size;
    }

    function take(Reader memory r, uint256 size) private pure returns (bytes memory value) {
        if (r.cursor > r.data.length || size > r.data.length - r.cursor) revert MalformedRoute(r.cursor);
        value = new bytes(size);
        bytes memory data = r.data;
        uint256 pos = r.cursor;
        assembly ("memory-safe") { mcopy(add(value, 32), add(add(data, 32), pos), size) }
        r.cursor += size;
    }
}
