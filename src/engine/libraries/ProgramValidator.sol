// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {RouteTypes as T} from "./RouteTypes.sol";

library ProgramValidator {
    error InvalidTokenTable();
    error InvalidSlot(uint256 slot);
    error InvalidConsumption(uint256 slot);
    error InvalidMerge();
    error SameTokenSwap();

    struct Graph {
        uint8[] producer; // 0 absent, 1 swap, 2 bookkeeping, 3 source
        uint16[] consumers;
        uint16[] bps;
        bool[] closed;
    }

    function validate(T.Program memory p, address tokenIn, address tokenOut)
        internal
        pure
        returns (bool[] memory terminals)
    {
        uint256 n = p.slotTokens.length;
        uint256 referencedTokens;
        // The decoder bounds all indices to the uint8-sized token table.
        for (uint256 s; s < n; ++s) {
            referencedTokens |= uint256(1) << p.slotTokens[s];
        }
        for (uint256 i; i < p.tokens.length; ++i) {
            address t = p.tokens[i];
            if (
                (referencedTokens & (uint256(1) << i)) == 0 || t == address(0)
                    || t == 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE
            ) revert InvalidTokenTable();
            for (uint256 j; j < i; ++j) {
                if (p.tokens[j] == t) revert InvalidTokenTable();
            }
        }
        if (p.tokens[p.slotTokens[0]] != tokenIn) revert InvalidSlot(0);
        Graph memory g = Graph(new uint8[](n), new uint16[](n), new uint16[](n), new bool[](n));
        g.producer[0] = 3;
        for (uint256 i; i < p.instructions.length; ++i) {
            T.Instruction memory ins = p.instructions[i];
            T.Input memory input = ins.input;
            if (input.mode == T.MERGE_INTO) {
                fresh(g, input.slot, 2);
                uint8 ti = p.slotTokens[input.slot];
                for (uint256 k; k < input.members.length; ++k) {
                    uint256 s = input.members[k];
                    if (
                        (k > 0 && s <= input.members[k - 1]) || s == input.slot || p.slotTokens[s] != ti
                            || g.producer[s] == 0 || g.consumers[s] != 0 || g.closed[s]
                    ) {
                        revert InvalidMerge();
                    }
                    // Even a zero-value BPS consumption is counted structurally.
                    g.consumers[s] = 1;
                    g.closed[s] = true;
                }
            }
            consume(g, input.slot, input.amountMode, input.bps);
            fresh(g, ins.outputSlot, 1);
            if (p.slotTokens[input.slot] == p.slotTokens[ins.outputSlot]) revert SameTokenSwap();
        }
        terminals = new bool[](n);
        uint256 terminalCount;
        for (uint256 s; s < n; ++s) {
            if (g.producer[s] == 0) revert InvalidSlot(s);
            if (g.consumers[s] == 0) {
                if (g.producer[s] != 1 || p.tokens[p.slotTokens[s]] != tokenOut) revert InvalidSlot(s);
                terminals[s] = true;
                ++terminalCount;
            } else if (!g.closed[s]) {
                revert InvalidConsumption(s);
            }
        }
        if (terminalCount == 0) revert InvalidSlot(0);
    }

    function fresh(Graph memory g, uint256 s, uint8 kind) private pure {
        if (g.producer[s] != 0) revert InvalidSlot(s);
        g.producer[s] = kind;
    }

    function consume(Graph memory g, uint256 s, uint8 mode, uint16 bps) private pure {
        if (g.producer[s] == 0 || g.closed[s]) revert InvalidConsumption(s);
        if (mode == T.ALL) {
            if (g.consumers[s] != 0) revert InvalidConsumption(s);
            g.closed[s] = true;
        } else if (mode == T.BPS) {
            uint256 sum = uint256(g.bps[s]) + bps;
            if (sum > 10_000) revert InvalidConsumption(s);
            g.bps[s] = uint16(sum);
        } else {
            if (g.consumers[s] == 0 || g.bps[s] == 0) revert InvalidConsumption(s);
            g.closed[s] = true;
        }
        ++g.consumers[s];
    }
}
