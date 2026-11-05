// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RouterTestBase, B, SwapRequest, ExecutionReceipt, Token} from "../helpers/RouterTestBase.sol";
import {VenueMock} from "../helpers/Mocks.sol";

/// @notice Property test over randomly generated route graphs: single swaps, 2-3 way BPS/REMAINDER splits and
///         two-member merges, chained up to the output token, with fixed or JIT hops, STATIC or SANDBOX quotes and
///         every payment mode. Every venue fills 1:1, so any valid graph must deliver exactly the input, whatever
///         its shape or BPS rounding. Dropping the last instruction always leaves an invalid graph, which must
///         revert without changing any balance.
contract EngineRandomRouteGraphTest is RouterTestBase {
    uint8 private constant MAX_SLOTS = 64;
    uint256 private constant MAX_INSTRUCTIONS = 32;

    struct Graph {
        bytes32 seed;
        uint256 nonce;
        uint8[] slotToken; // index into the four test tokens
        bool[] open;
        uint8 slots;
        bytes[] ins;
        uint256 count;
    }

    function setUp() public override {
        super.setUp();
        Token[4] memory ts = [a, b, c, d];
        for (uint256 i; i < 4; ++i) {
            ts[i].mint(address(engine), 11 + i);
            ts[i].mint(address(router), 17 + i);
        }
    }

    function testFuzzRandomValidGraphConservesValue(bytes32 seed, uint96 rawAmount) public {
        uint256 amount = bound(rawAmount, 1, 1e24);
        (bytes memory route,) = _generate(seed, false);
        uint256 userBefore = a.balanceOf(user);
        uint256 recipientBefore = b.balanceOf(recipient);
        vm.prank(user);
        ExecutionReceipt memory r = router.swap(swapReq(address(a), address(b), amount, amount), route);
        assertEq(r.grossAmountOut, amount, "a 1:1 graph must deliver exactly its input");
        assertEq(userBefore - a.balanceOf(user), amount);
        assertEq(b.balanceOf(recipient) - recipientBefore, amount);
        _assertUntouched();
    }

    function testFuzzRandomGraphMissingItsLastInstructionReverts(bytes32 seed, uint96 rawAmount) public {
        uint256 amount = bound(rawAmount, 1, 1e24);
        // Even an empty remainder is invalid: the decoder rejects a route with no instructions.
        (bytes memory route,) = _generate(seed, true);
        uint256 userBefore = a.balanceOf(user);
        uint256 recipientBefore = b.balanceOf(recipient);
        SwapRequest memory req = swapReq(address(a), address(b), amount, 1);
        vm.prank(user);
        (bool ok,) = address(router).call(abi.encodeCall(router.swap, (req, route)));
        assertFalse(ok, "a graph without its last instruction must be rejected");
        assertEq(a.balanceOf(user), userBefore);
        assertEq(b.balanceOf(recipient), recipientBefore);
        _assertUntouched();
    }

    // ---------------------------------------------------------------- generator

    function _generate(bytes32 seed, bool dropLast) private view returns (bytes memory route, uint256 kept) {
        Graph memory g;
        g.seed = seed;
        g.slotToken = new uint8[](MAX_SLOTS);
        g.open = new bool[](MAX_SLOTS);
        g.ins = new bytes[](MAX_INSTRUCTIONS);
        _newSlot(g, 0); // slot 0: the input token a
        uint256 actions = 1 + _rand(g, 6);
        for (uint256 i; i < actions; ++i) {
            // A split adds three instructions and two open slots; leave room for it and for one more swap
            // per open slot to bring every branch home to b.
            if (g.count + _openCount(g) + 6 > MAX_INSTRUCTIONS || g.slots + 4 > MAX_SLOTS) break;
            uint8 s = _pickOpen(g);
            uint256 kind = _rand(g, 3);
            if (kind == 2 && _mergeWithPartner(g, s)) continue;
            if (kind == 1) _split(g, s);
            else _swapAll(g, s, _otherToken(g, g.slotToken[s]));
        }
        for (uint8 s; s < g.slots; ++s) {
            if (g.open[s] && g.slotToken[s] != 1) _swapAll(g, s, 1);
        }
        kept = dropLast ? g.count - 1 : g.count;
        route = _encode(g, kept);
    }

    function _swapAll(Graph memory g, uint8 s, uint8 token) private view {
        g.open[s] = false;
        uint8 out = _newSlot(g, token);
        _push(g, _single(g, s, 0, 0, out));
    }

    function _split(Graph memory g, uint8 s) private view {
        g.open[s] = false;
        uint256 legs = 1 + _rand(g, 2); // BPS legs before the remainder
        uint256 left = 10_000;
        for (uint256 i; i < legs; ++i) {
            uint16 bps = uint16(1 + _rand(g, left - legs + i)); // keeps at least 1 bps for each later BPS leg
            left -= bps;
            _push(g, _single(g, s, 1, bps, _newSlot(g, _otherToken(g, g.slotToken[s]))));
        }
        _push(g, _single(g, s, 2, 0, _newSlot(g, _otherToken(g, g.slotToken[s]))));
    }

    function _mergeWithPartner(Graph memory g, uint8 s) private view returns (bool) {
        for (uint8 p; p < g.slots; ++p) {
            if (p == s || !g.open[p] || g.slotToken[p] != g.slotToken[s]) continue;
            g.open[s] = false;
            g.open[p] = false;
            (uint8 lo, uint8 hi) = s < p ? (s, p) : (p, s);
            uint8 merged = _newSlot(g, g.slotToken[s]);
            g.open[merged] = false;
            uint8 out = _newSlot(g, _otherToken(g, g.slotToken[s]));
            (uint8 op, bytes memory payload) = _payload(g);
            _push(g, B.merge(op, merged, 0, 0, abi.encodePacked(lo, hi), out, payload));
            return true;
        }
        return false;
    }

    function _single(Graph memory g, uint8 source, uint8 mode, uint16 bps, uint8 out)
        private
        view
        returns (bytes memory)
    {
        (uint8 op, bytes memory payload) = _payload(g);
        return B.single(op, source, mode, bps, out, payload);
    }

    /// Fixed or JIT, STATIC (id 1) or SANDBOX (id 2), any of three 1:1 venues and any payment mode.
    function _payload(Graph memory g) private view returns (uint8 op, bytes memory payload) {
        bytes memory first = _candidate(g);
        if (_rand(g, 2) == 0) return (0, first);
        return (1, abi.encodePacked(first, uint8(1), _candidate(g), uint16(0)));
    }

    function _candidate(Graph memory g) private view returns (bytes memory) {
        VenueMock[3] memory venues = [v, v2, v3];
        return B.candidate(uint16(1 + _rand(g, 2)), address(venues[_rand(g, 3)]), uint8(_rand(g, 3)));
    }

    // ---------------------------------------------------------------- bookkeeping

    function _newSlot(Graph memory g, uint8 token) private pure returns (uint8 s) {
        s = g.slots++;
        g.slotToken[s] = token;
        g.open[s] = true;
    }

    function _push(Graph memory g, bytes memory instruction) private pure {
        g.ins[g.count++] = instruction;
    }

    function _openCount(Graph memory g) private pure returns (uint256 n) {
        for (uint8 s; s < g.slots; ++s) {
            if (g.open[s]) ++n;
        }
    }

    function _pickOpen(Graph memory g) private pure returns (uint8) {
        uint256 k = _rand(g, _openCount(g));
        for (uint8 s; s < g.slots; ++s) {
            if (!g.open[s]) continue;
            if (k == 0) return s;
            --k;
        }
        revert("no open slot");
    }

    function _otherToken(Graph memory g, uint8 token) private pure returns (uint8 t) {
        t = uint8((token + 1 + _rand(g, 3)) % 4);
    }

    function _rand(Graph memory g, uint256 n) private pure returns (uint256) {
        return uint256(keccak256(abi.encode(g.seed, g.nonce++))) % n;
    }

    /// The token table lists exactly the tokens the slots use, in order of first use, so slot 0 maps to a.
    function _encode(Graph memory g, uint256 instructions) private view returns (bytes memory) {
        Token[4] memory all = [a, b, c, d];
        uint8[4] memory index;
        address[] memory table = new address[](4);
        uint8 used;
        bytes memory slotTokens;
        for (uint8 s; s < g.slots; ++s) {
            uint8 t = g.slotToken[s];
            if (index[t] == 0) {
                table[used] = address(all[t]);
                index[t] = ++used;
            }
            slotTokens = abi.encodePacked(slotTokens, uint8(index[t] - 1));
        }
        address[] memory tokens = new address[](used);
        for (uint256 i; i < used; ++i) {
            tokens[i] = table[i];
        }
        bytes[] memory ins = new bytes[](instructions);
        for (uint256 i; i < instructions; ++i) {
            ins[i] = g.ins[i];
        }
        return B.route(tokens, slotTokens, ins);
    }

    function _assertUntouched() private view {
        Token[4] memory ts = [a, b, c, d];
        VenueMock[3] memory venues = [v, v2, v3];
        for (uint256 i; i < 4; ++i) {
            assertEq(ts[i].balanceOf(address(engine)), 11 + i, "Engine dust");
            assertEq(ts[i].balanceOf(address(router)), 17 + i, "Router dust");
            for (uint256 j; j < 3; ++j) {
                assertEq(ts[i].allowance(address(engine), address(venues[j])), 0, "residual allowance");
            }
        }
        assertFalse(router.executionActive());
    }
}
