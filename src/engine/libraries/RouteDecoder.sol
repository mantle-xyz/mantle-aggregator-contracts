// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RouteTypes as T} from "./RouteTypes.sol";

/// @notice Packed big-endian route decoder; every nested reader must consume its exact byte range.
library RouteDecoder {
    /// @param offset Zero-based position in the original route, never relative to a nested payload.
    /// For invalid values this is the field start; for truncation it is the failed read start.
    error MalformedRoute(uint256 offset);
    error UnsupportedFormat(uint8 version);
    error ResourceLimit();

    struct Reader {
        uint256 cursor;
        uint256 end; // Exclusive; nested payloads cannot read bytes from the next instruction.
    }

    function decode(bytes calldata route, uint256 maxInstructions, uint256 maxCandidates, uint256 maxMerge)
        internal
        pure
        returns (T.Program memory p)
    {
        Reader memory r = Reader(0, route.length);
        uint8 version = u8(route, r);
        if (version != T.FORMAT_VERSION) revert UnsupportedFormat(version);
        uint256 nt = u8(route, r);
        if (nt == 0) revert MalformedRoute(r.cursor - 1);
        uint256 ns = u8(route, r);
        if (ns == 0) revert MalformedRoute(r.cursor - 1);
        uint256 ni = u16(route, r);
        if (ni == 0) revert MalformedRoute(r.cursor - 2);
        if (ni > maxInstructions) revert ResourceLimit();
        p.tokens = new address[](nt);
        for (uint256 i; i < nt; ++i) {
            p.tokens[i] = address(uint160(number(route, r, 20)));
        }
        p.slotTokens = new uint8[](ns);
        for (uint256 i; i < ns; ++i) {
            p.slotTokens[i] = u8(route, r);
            if (p.slotTokens[i] >= nt) revert MalformedRoute(r.cursor - 1);
        }
        p.instructions = new T.Instruction[](ni);
        for (uint256 i; i < ni; ++i) {
            T.Instruction memory ins;
            ins.opcode = u8(route, r);
            if (ins.opcode > T.JIT_SWAP) revert MalformedRoute(r.cursor - 1);
            ins.input.mode = u8(route, r);
            if (ins.input.mode > T.MERGE_INTO) revert MalformedRoute(r.cursor - 1);
            ins.outputSlot = u8(route, r);
            if (ins.outputSlot >= ns) revert MalformedRoute(r.cursor - 1);
            uint256 payloadLength = u16(route, r);
            ins.input.slot = u8(route, r);
            if (ins.input.slot >= ns) revert MalformedRoute(r.cursor - 1);
            ins.input.amountMode = u8(route, r);
            if (
                ins.input.amountMode > T.REMAINDER
                    || (ins.input.mode == T.MERGE_INTO && ins.input.amountMode == T.REMAINDER)
            ) revert MalformedRoute(r.cursor - 1);
            ins.input.bps = u16(route, r);
            if (ins.input.amountMode == T.BPS) {
                if (ins.input.bps == 0 || ins.input.bps > 10_000) revert MalformedRoute(r.cursor - 2);
            } else if (ins.input.bps != 0) {
                revert MalformedRoute(r.cursor - 2);
            }
            if (ins.input.mode == T.MERGE_INTO) {
                uint256 count = u8(route, r);
                if (count < 2) revert MalformedRoute(r.cursor - 1);
                if (count > maxMerge) revert ResourceLimit();
                ins.input.members = new uint8[](count);
                for (uint256 k; k < count; ++k) {
                    ins.input.members[k] = u8(route, r);
                    if (ins.input.members[k] >= ns) revert MalformedRoute(r.cursor - 1);
                }
            }
            // payloadLength excludes both the instruction prefix and InputSpec. Advance the outer
            // reader once, then enforce the nested end independently without copying the payload.
            uint256 payloadStart = advance(r, payloadLength);
            Reader memory q = Reader(payloadStart, r.cursor);
            T.Candidate memory baseline = candidate(route, q);
            uint256 nc = ins.opcode == T.JIT_SWAP ? u8(route, q) : 0;
            if (nc > maxCandidates) revert ResourceLimit();
            ins.candidates = new T.Candidate[](nc + 1);
            ins.candidates[0] = baseline;
            for (uint256 j; j < nc; ++j) {
                ins.candidates[j + 1] = candidate(route, q);
            }
            if (ins.opcode == T.JIT_SWAP) ins.minImprovementBps = u16(route, q);
            if (q.cursor != q.end) revert MalformedRoute(q.cursor);
            p.instructions[i] = ins;
        }
        if (r.cursor != r.end) revert MalformedRoute(r.cursor);
    }

    function candidate(bytes calldata route, Reader memory r) private pure returns (T.Candidate memory c) {
        c.adapterId = u16(route, r);
        uint256 length = u16(route, r);
        uint256 start = advance(r, length);
        // Protocol data stays opaque; this is the only byte slice copied into the decoded program.
        c.data = route[start:r.cursor];
    }

    function u8(bytes calldata route, Reader memory r) private pure returns (uint8) {
        return uint8(number(route, r, 1));
    }

    function u16(bytes calldata route, Reader memory r) private pure returns (uint16) {
        return uint16(number(route, r, 2));
    }

    function number(bytes calldata route, Reader memory r, uint256 size) private pure returns (uint256 value) {
        uint256 pos = advance(r, size);
        // All callers use widths <= 20. Bounds are checked before calldataload, so padding beyond
        // the route or current payload can never supply any of the retained high-order bytes.
        assembly ("memory-safe") { value := shr(mul(sub(32, size), 8), calldataload(add(route.offset, pos))) }
    }

    function advance(Reader memory r, uint256 size) private pure returns (uint256 start) {
        start = r.cursor;
        if (start > r.end || size > r.end - start) revert MalformedRoute(start);
        r.cursor = start + size;
    }
}
