// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RouterTestBase, RouterEngine, IAdapterRegistry} from "../helpers/RouterTestBase.sol";
import {Token} from "../helpers/Mocks.sol";
import {RouteBuilder as B} from "../helpers/RouteBuilder.sol";
import {RouteTypes as T} from "../../src/engine/libraries/RouteTypes.sol";
import {ProgramValidator} from "../../src/engine/libraries/ProgramValidator.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IProtocolQuoter} from "../../src/interfaces/IProtocolAdapter.sol";

/// @dev A test-only estimate of the private production function, not its exact compiled gas cost.
/// The _checkBalances body intentionally matches RouterEngine.sol byte-for-byte. This harness
/// excludes ABI decoding from the measurement; different inlining/memory state can change gas.
contract CheckBalancesGasHarness {
    error BalanceMismatch(address token);

    function measure(T.Program memory p, T.BalanceSlot[] memory slots, uint256[] memory baselines)
        external
        view
        returns (uint256 used)
    {
        uint256 before_ = gasleft();
        _checkBalances(p, slots, baselines);
        used = before_ - gasleft();
    }

    function _checkBalances(T.Program memory p, T.BalanceSlot[] memory slots, uint256[] memory baselines) private view {
        uint256[] memory expected = new uint256[](p.tokens.length);
        for (uint256 i; i < baselines.length; ++i) {
            expected[i] = baselines[i];
        }
        for (uint256 i; i < slots.length; ++i) {
            if (slots[i].ready && !slots[i].closed) {
                expected[p.slotTokens[i]] += slots[i].baseAmount - slots[i].consumed;
            }
        }
        for (uint256 i; i < expected.length; ++i) {
            if (IERC20(p.tokens[i]).balanceOf(address(this)) != expected[i]) revert BalanceMismatch(p.tokens[i]);
        }
    }
}

contract ResourceBudgetQuoter is IProtocolQuoter {
    function quoteExactIn(address, address, uint256 amount, bytes calldata) external view returns (uint256) {
        uint256 before_ = gasleft();
        while (before_ - gasleft() < 1_980_000) {}
        return amount;
    }
}

/// @notice Offline resource measurements using the production immutable Engine and synthetic venues.
/// Values are EVM gas consumed by execute, including its external-call overhead, but exclude input
/// funding, Router settlement, intrinsic/calldata gas and real DEX tick/bin traversal. Accounts
/// and storage are explicitly cooled, but cheatcode-modified token accounts remain warm in this
/// Foundry run. These are reproducible fixture measurements, not a fully cold transaction bound.
contract EngineResourceGasTest is RouterTestBase {
    uint256 private constant AMOUNT = 1e18;

    function testGasExecuteSingleFixed() public {
        _measureChain("execute_fixed_1_tokens_2", 1, 2, false, 0, false);
    }

    function testGasExecuteEightHopsFixed() public {
        _measureChain("execute_fixed_8_tokens_9", 8, 9, false, 0, false);
    }

    function testGasExecuteThirtyTwoHopsFixed() public {
        _measureChain("execute_fixed_32_tokens_33", 32, 33, false, 0, false);
    }

    function testUnusedTokensAtEncodingLimitRejected() public {
        // The encoding permits 255 tokens, but a 32-hop chain uses only 33 of them.
        // Unused entries are rejected rather than presented as a successful gas measurement.
        address[] memory tokens = _tokens(255);
        bytes memory route = _chainRoute(tokens, 32, false, 0, false);
        Token(tokens[0]).mint(address(engine), AMOUNT);
        vm.prank(address(router));
        vm.expectRevert(ProgramValidator.InvalidTokenTable.selector);
        engine.execute(tokens[0], tokens[32], AMOUNT, route);
        assertEq(Token(tokens[0]).balanceOf(address(engine)), AMOUNT);
        assertEq(v.calls(), 0);
    }

    function testGasExecuteSingleMaximumRouteBytes() public {
        _measureChain("execute_fixed_1_bytes_65536", 1, 2, false, 65_536, false);
    }

    function testGasExecuteJitNineStaticQuotes() public {
        _measureChain("execute_jit_1_quotes_9_static", 1, 2, true, 0, false);
    }

    function testGasExecuteJitNineSandboxQuotes() public {
        _measureChain("execute_jit_1_quotes_9_sandbox", 1, 2, true, 0, true);
    }

    function testGasExecuteThirtyTwoJitInstructions() public {
        _measureChain("execute_jit_32_quotes_288_sandbox", 32, 33, true, 0, true);
    }

    function testGasExecuteCombinedResourceBoundaries() public {
        _measureChain("execute_jit_32_tokens_33_bytes_65536", 32, 33, true, 65_536, true);
    }

    function testGasExecuteNineQuotesNearTwoMillionEach() public {
        ResourceBudgetQuoter expensive = new ResourceBudgetQuoter();
        IAdapterRegistry.AdapterEntry memory entry = registry.getAdapter(2);
        entry.quoter = address(expensive);
        entry.quoterCodehash = address(expensive).codehash;
        entry.quoteGasLimit = 2_000_000;
        registry.set(2, entry);
        _measureChain("execute_jit_1_quotes_9_burn_1980000", 1, 2, true, 0, true);
    }

    function testGasExecuteFourWayMerge() public {
        address[] memory tokens = new address[](3);
        tokens[0] = address(a);
        tokens[1] = address(b);
        tokens[2] = address(c);
        bytes[] memory ins = new bytes[](5);
        bytes memory payload = B.candidate(1, address(v), 0);
        for (uint8 i; i < 4; ++i) {
            ins[i] = B.single(0, 0, i < 3 ? uint8(1) : uint8(2), i < 3 ? uint16(2500) : uint16(0), i + 1, payload);
        }
        ins[4] = B.merge(0, 5, 0, 0, hex"01020304", 6, payload);
        _measureExecute("execute_split_4_merge_4", tokens, 2, B.route(tokens, hex"00010101010102", ins), 5);
    }

    function testGasExecuteFortyEightSlotsAtInstructionLimit() public {
        address[] memory tokens = _tokens(2);
        (bytes memory slotTokens, bytes[] memory ins) = _splitMergeInstructions();
        _measureExecute("execute_split_merge_32_slots_48", tokens, 1, B.route(tokens, slotTokens, ins), 32);
    }

    function _splitMergeInstructions() private view returns (bytes memory slotTokens, bytes[] memory ins) {
        // Seventeen split outputs and fifteen binary merges create 1 + 32 + 15 = 48 slots.
        // Sixteen leaves form a balanced tree; the seventeenth is another terminal output.
        slotTokens = new bytes(48);
        ins = new bytes[](32);
        bytes memory payload = B.candidate(1, address(v), 0);
        uint8[] memory layer = new uint8[](16);
        for (uint8 i; i < 17; ++i) {
            slotTokens[i + 1] = bytes1(uint8(1));
            ins[i] = B.single(0, 0, i < 16 ? uint8(1) : uint8(2), i < 16 ? uint16(500) : uint16(0), i + 1, payload);
            if (i < 16) layer[i] = i + 1;
        }
        uint8 nextSlot = 18;
        uint8 nextInstruction = 17;
        uint8 tokenIndex = 1;
        while (layer.length > 1) {
            uint8[] memory next = new uint8[](layer.length / 2);
            for (uint8 i; i < next.length; ++i) {
                uint8 merged = nextSlot++;
                uint8 output = nextSlot++;
                slotTokens[merged] = bytes1(tokenIndex);
                slotTokens[output] = bytes1(uint8(1 - tokenIndex));
                ins[nextInstruction++] =
                    B.merge(0, merged, 0, 0, abi.encodePacked(layer[2 * i], layer[2 * i + 1]), output, payload);
                next[i] = output;
            }
            layer = next;
            tokenIndex = 1 - tokenIndex;
        }
        assertEq(nextSlot, 48);
        assertEq(nextInstruction, 32);
        assertEq(tokenIndex, 1);
    }

    function testGasCheckBalancesTwoTokens() public {
        _measureCheckBalances(2, 2, "check_balances_tokens_2_slots_2");
    }

    function testGasCheckBalancesThirtyThreeTokens() public {
        _measureCheckBalances(33, 33, "check_balances_tokens_33_slots_33");
    }

    function testGasCheckBalancesFortyEightSlots() public {
        T.Program memory p;
        p.tokens = _tokens(2);
        (bytes memory slotTokens,) = _splitMergeInstructions();
        p.slotTokens = new uint8[](slotTokens.length);
        for (uint256 i; i < slotTokens.length; ++i) {
            p.slotTokens[i] = uint8(slotTokens[i]);
        }
        T.BalanceSlot[] memory slots = new T.BalanceSlot[](48);
        // A real intermediate state of the measured split/merge tree: seventeen swaps have
        // consumed the input; all seventeen outputs are live and merge slots are not ready yet.
        slots[0] = T.BalanceSlot(AMOUNT, AMOUNT, true, true);
        for (uint256 i = 1; i <= 17; ++i) {
            slots[i] = T.BalanceSlot(AMOUNT * (i < 17 ? 500 : 2000) / 10_000, 0, true, false);
        }
        _measureBalanceSnapshot(p, slots, 1, "check_balances_tokens_2_slots_48");
    }

    function testEncodingMaximumSlotsCannotContainUnusedSlots() public {
        // The byte encoding permits 255 slots, but all must have producers. A single instruction
        // cannot create them, so this is deliberately rejected rather than reported as executable.
        address[] memory tokens = tokens2(address(a), address(b));
        bytes memory slotTokens = new bytes(255);
        slotTokens[1] = bytes1(uint8(1));
        bytes[] memory ins = new bytes[](1);
        ins[0] = B.single(0, 0, 0, 0, 1, B.candidate(1, address(v), 0));
        a.mint(address(engine), AMOUNT);
        vm.prank(address(router));
        vm.expectRevert(abi.encodeWithSelector(ProgramValidator.InvalidSlot.selector, uint256(2)));
        engine.execute(address(a), address(b), AMOUNT, B.route(tokens, slotTokens, ins));
    }

    function _measureChain(
        string memory name,
        uint8 hops,
        uint16 tokenCount,
        bool jit_,
        uint256 routeBytes,
        bool sandbox
    ) private {
        address[] memory tokens = _tokens(tokenCount);
        _measureExecute(name, tokens, hops, _chainRoute(tokens, hops, jit_, routeBytes, sandbox), hops);
    }

    function _chainRoute(address[] memory tokens, uint8 hops, bool jit_, uint256 routeBytes, bool sandbox)
        private
        view
        returns (bytes memory route)
    {
        bytes memory slotTokens = new bytes(uint256(hops) + 1);
        bytes[] memory ins = new bytes[](hops);
        uint16 id = sandbox ? 2 : 1;
        for (uint8 i; i <= hops; ++i) {
            slotTokens[i] = bytes1(i);
        }
        for (uint8 i; i < hops; ++i) {
            ins[i] = _instruction(i, id, jit_, 0);
        }
        route = B.route(tokens, slotTokens, ins);
        if (routeBytes != 0) {
            assertLe(route.length, routeBytes);
            ins[0] = _instruction(0, id, jit_, routeBytes - route.length);
            route = B.route(tokens, slotTokens, ins);
            assertEq(route.length, routeBytes);
        }
    }

    function _instruction(uint8 index, uint16 id, bool jit_, uint256 padding) private view returns (bytes memory) {
        bytes memory data = bytes.concat(abi.encode(address(v), uint8(0)), new bytes(padding));
        bytes memory payload = abi.encodePacked(id, uint16(data.length), data);
        if (jit_) {
            payload = bytes.concat(payload, bytes1(uint8(8)));
            for (uint256 j; j < 8; ++j) {
                payload = bytes.concat(payload, B.candidate(id, address(v), 0));
            }
            payload = bytes.concat(payload, bytes2(uint16(0)));
        }
        return B.single(jit_ ? 1 : 0, index, 0, 0, index + 1, payload);
    }

    function _measureExecute(
        string memory name,
        address[] memory tokens,
        uint256 output,
        bytes memory route,
        uint256 calls
    ) private {
        Token(tokens[0]).mint(address(engine), AMOUNT);
        uint256 beforeOutput = IERC20(tokens[output]).balanceOf(address(router));
        for (uint256 i; i < tokens.length; ++i) {
            vm.cool(tokens[i]);
        }
        vm.cool(address(engine));
        vm.cool(address(registry));
        vm.cool(address(executor));
        vm.cool(address(quoter));
        vm.cool(address(v));
        uint256 beforeCalls = v.calls();
        vm.cool(address(v));
        vm.prank(address(router));
        uint256 before_ = gasleft();
        uint256 gross = engine.execute(tokens[0], tokens[output], AMOUNT, route);
        uint256 used = before_ - gasleft();
        assertEq(gross, AMOUNT);
        assertEq(IERC20(tokens[output]).balanceOf(address(router)) - beforeOutput, AMOUNT);
        assertEq(v.calls() - beforeCalls, calls);
        for (uint256 i; i < tokens.length; ++i) {
            assertEq(IERC20(tokens[i]).balanceOf(address(engine)), 0);
        }
        emit log_named_uint(name, used);
    }

    function _measureCheckBalances(uint16 tokenCount, uint16 slotCount, string memory name) private {
        address[] memory tokens = _tokens(tokenCount);
        T.Program memory p;
        p.tokens = tokens;
        p.slotTokens = new uint8[](slotCount);
        T.BalanceSlot[] memory slots = new T.BalanceSlot[](slotCount);
        for (uint16 i; i < slotCount; ++i) {
            p.slotTokens[i] = uint8(i);
            slots[i] = T.BalanceSlot(AMOUNT, AMOUNT, true, true);
        }
        slots[slotCount - 1] = T.BalanceSlot(AMOUNT, 0, true, false);
        _measureBalanceSnapshot(p, slots, slotCount - 1, name);
    }

    function _measureBalanceSnapshot(
        T.Program memory p,
        T.BalanceSlot[] memory slots,
        uint256 liveToken,
        string memory name
    ) private {
        CheckBalancesGasHarness harness = new CheckBalancesGasHarness();
        uint256[] memory baselines = new uint256[](p.tokens.length);
        Token(p.tokens[liveToken]).mint(address(harness), AMOUNT);
        for (uint256 i; i < p.tokens.length; ++i) {
            vm.cool(p.tokens[i]);
        }
        uint256 cold = harness.measure(p, slots, baselines);
        uint256 warm = harness.measure(p, slots, baselines);
        // With this fixture each initially cold balance mapping slot adds 2,000 gas. Token
        // accounts remain warm, so do not present this number as a fully cold account bound.
        assertEq(cold - warm, p.tokens.length * 2000);
        emit log_named_uint(string.concat(name, "_cold_storage_estimate"), cold);
        emit log_named_uint(string.concat(name, "_warm_estimate"), warm);
    }

    function _tokens(uint16 count) private returns (address[] memory result) {
        result = new address[](count);
        bytes memory runtime = address(a).code;
        for (uint16 i; i < count; ++i) {
            // Reuse the exact ERC20 mock runtime at deterministic addresses. Account access stays
            // warm for these cheatcode-modified fixtures; the harness below isolates cold storage.
            address token = address(uint160(0x100000) + i);
            vm.etch(token, runtime);
            Token(token).mint(address(v), 1e30);
            result[i] = token;
        }
    }
}
