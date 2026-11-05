// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {IAggregatorRouter} from "../interfaces/IAggregatorRouter.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IAdapterRegistry} from "../interfaces/IAdapterRegistry.sol";
import {IProtocolQuoter, IProtocolExecutor} from "../interfaces/IProtocolAdapter.sol";
import {IRouterEngine} from "../interfaces/IRouterEngine.sol";
import {RouteTypes as T} from "./libraries/RouteTypes.sol";
import {RouteDecoder} from "./libraries/RouteDecoder.sol";
import {ProgramValidator} from "./libraries/ProgramValidator.sol";
import {StepContext} from "./libraries/StepContext.sol";
import {BoundedCall} from "./libraries/BoundedCall.sol";

/// @notice Immutable execution kernel with constructor-bound configuration and call-local swap accounting.
contract RouterEngine is IRouterEngine, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    uint8 public constant FORMAT_VERSION = T.FORMAT_VERSION;

    function INTERFACE_VERSION() public pure virtual returns (uint32) {
        return 1;
    }

    address public immutable ROUTER;
    IAdapterRegistry public immutable REGISTRY;
    uint16 public immutable MAX_INSTRUCTIONS;
    uint8 public immutable MAX_JIT_CANDIDATES;
    uint8 public immutable MAX_MERGE_INPUTS;
    uint32 public immutable MAX_ROUTE_BYTES;
    uint32 public immutable MAX_QUOTE_GAS;
    uint32 public immutable QUOTE_GAS_RESERVE;

    /// @dev Retains the execution-version v1 encoding. A new Engine has a new address, not a mutable revision.
    function executionRevision() public pure returns (uint64) {
        return 1;
    }

    uint256 private constant SANDBOX_FRAME_OVERHEAD = 10_000;

    struct Limits {
        uint16 instructions;
        uint8 jitCandidates;
        uint8 mergeInputs;
        uint32 routeBytes;
        uint32 quoteGas;
        uint32 quoteGasReserve;
    }
    error OnlyRouter();
    error InvalidConfiguration();
    error InvalidAdapter(uint16 adapterId);
    error InvalidRuntimeSlot(uint256 slot);
    error BalanceMismatch(address token);
    error InexactInput();
    /// @notice The JIT baseline quote reverted or returned no word at a zero-based route instruction index.
    /// @dev A baseline that runs out of transaction gas reverts with `InsufficientQuoteGas()` instead.
    error QuoteFailed(uint16 instructionIndex, uint16 adapterId);
    error QuoteResult(uint256 amountOut);
    error InvalidSandbox();
    /// @notice The selected Executor call failed; both indices refer to the original route.
    error ExecutorFailed(uint16 instructionIndex, uint8 candidateIndex, uint16 adapterId);
    error CallbackFailed();

    constructor(address router, IAdapterRegistry registry, Limits memory limits) {
        if (
            router.code.length == 0 || address(registry).code.length == 0 || limits.instructions == 0
                || limits.mergeInputs < 2 || limits.routeBytes < 64 || limits.quoteGas == 0
                || limits.quoteGasReserve < 30_000
        ) revert InvalidConfiguration();
        if (IAggregatorRouter(router).registry() != address(registry)) revert InvalidConfiguration();
        ROUTER = router;
        REGISTRY = registry;
        MAX_INSTRUCTIONS = limits.instructions;
        MAX_JIT_CANDIDATES = limits.jitCandidates;
        MAX_MERGE_INPUTS = limits.mergeInputs;
        MAX_ROUTE_BYTES = limits.routeBytes;
        MAX_QUOTE_GAS = limits.quoteGas;
        QUOTE_GAS_RESERVE = limits.quoteGasReserve;
    }

    function execute(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata route)
        external
        nonReentrant
        returns (uint256 gross)
    {
        if (msg.sender != ROUTER) revert OnlyRouter();
        if (amountIn == 0 || route.length > MAX_ROUTE_BYTES) revert RouteDecoder.ResourceLimit();
        T.Program memory p = RouteDecoder.decode(route, MAX_INSTRUCTIONS, MAX_JIT_CANDIDATES, MAX_MERGE_INPUTS);
        bool[] memory terminals = ProgramValidator.validate(p, tokenIn, tokenOut);
        _validateAdapters(p);
        uint256[] memory baselines = new uint256[](p.tokens.length);
        for (uint256 i; i < p.tokens.length; ++i) {
            uint256 balance = IERC20(p.tokens[i]).balanceOf(address(this));
            // Router already funded Engine. Subtract THIS input to recover historical dust.
            if (p.tokens[i] == tokenIn) {
                if (balance < amountIn) revert InexactInput();
                balance -= amountIn;
            }
            baselines[i] = balance;
        }
        T.BalanceSlot[] memory slots = new T.BalanceSlot[](p.slotTokens.length);
        slots[0] = T.BalanceSlot(amountIn, 0, true, false);
        for (uint256 i; i < p.instructions.length; ++i) {
            T.Instruction memory ins = p.instructions[i];
            uint256 amount = _resolve(slots, ins.input);
            uint256 out;
            if (amount != 0) {
                address inputToken = p.tokens[p.slotTokens[ins.input.slot]];
                address outputToken = p.tokens[p.slotTokens[ins.outputSlot]];
                uint256 winner = ins.opcode == T.JIT_SWAP ? _select(uint16(i), ins, inputToken, outputToken, amount) : 0;
                out = _dispatch(uint16(i), uint8(winner), ins.candidates[winner], inputToken, outputToken, amount);
                emit HopExecuted(uint16(i), uint8(winner), ins.candidates[winner].adapterId, amount, out);
            }
            _credit(slots, ins.outputSlot, out);
            _checkBalances(p, slots, baselines);
        }
        for (uint256 i; i < slots.length; ++i) {
            if (terminals[i]) {
                if (!slots[i].ready || slots[i].closed) revert InvalidRuntimeSlot(i);
                gross += slots[i].baseAmount - slots[i].consumed;
                slots[i].consumed = slots[i].baseAmount;
                slots[i].closed = true;
            } else if (!slots[i].closed) {
                revert InvalidRuntimeSlot(i);
            }
        }
        if (gross != 0) IERC20(tokenOut).safeTransfer(ROUTER, gross);
        _checkBalances(p, slots, baselines);
        if (StepContext.phase() != StepContext.IDLE) revert StepContext.BadStepContext();
    }

    function _validateAdapters(T.Program memory p) private view {
        for (uint256 i; i < p.instructions.length; ++i) {
            T.Candidate[] memory cs = p.instructions[i].candidates;
            // Only JIT instructions call the quoter; a fixed hop never reaches it, so its code is not
            // checked there. The quote mode and gas limit are still required to be well formed.
            bool quotes = p.instructions[i].opcode == T.JIT_SWAP;
            for (uint256 j; j < cs.length; ++j) {
                uint16 id = cs[j].adapterId;
                if (id == 0) revert InvalidAdapter(id);
                IAdapterRegistry.AdapterEntry memory e = REGISTRY.getAdapter(id);
                if (
                    !e.enabled || e.executor.code.length == 0 || e.executor.codehash != e.executorCodehash
                        || e.quoteMode == IAdapterRegistry.QuoteMode.NONE || e.quoteGasLimit == 0
                        || e.quoteGasLimit > MAX_QUOTE_GAS || e.executor == address(this) || e.executor == ROUTER
                ) {
                    revert InvalidAdapter(id);
                }
                if (quotes && (e.quoter.code.length == 0 || e.quoter.codehash != e.quoterCodehash)) {
                    revert InvalidAdapter(id);
                }
                cs[j].entry = e;
            }
        }
    }

    function _resolve(T.BalanceSlot[] memory slots, T.Input memory input) private pure returns (uint256 amount) {
        if (input.mode == T.MERGE_INTO) {
            uint256 total;
            for (uint256 k; k < input.members.length; ++k) {
                uint256 id = input.members[k];
                T.BalanceSlot memory s = slots[id];
                if (!s.ready || s.closed || s.consumed != 0) revert InvalidRuntimeSlot(id);
                total += s.baseAmount;
            }
            for (uint256 k; k < input.members.length; ++k) {
                T.BalanceSlot memory s = slots[input.members[k]];
                s.consumed = s.baseAmount;
                s.closed = true;
            }
            _credit(slots, input.slot, total);
        }
        T.BalanceSlot memory source = slots[input.slot];
        if (!source.ready || source.closed) revert InvalidRuntimeSlot(input.slot);
        uint256 available = source.baseAmount - source.consumed;
        if (input.amountMode == T.BPS) {
            amount = Math.mulDiv(source.baseAmount, input.bps, 10_000);
        } else if (input.amountMode == T.ALL) {
            if (source.consumed != 0) revert InvalidRuntimeSlot(input.slot);
            amount = source.baseAmount;
            source.closed = true;
        } else {
            amount = available;
            source.closed = true;
        }
        if (amount > available) revert InvalidRuntimeSlot(input.slot);
        source.consumed += amount;
    }

    function _credit(T.BalanceSlot[] memory slots, uint256 id, uint256 value) private pure {
        if (slots[id].ready) revert InvalidRuntimeSlot(id);
        slots[id] = T.BalanceSlot(value, 0, true, false);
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

    function _select(
        uint16 instructionIndex,
        T.Instruction memory ins,
        address tokenIn,
        address tokenOut,
        uint256 amount
    ) private returns (uint256 winner) {
        StepContext.beginQuote();
        // A baseline failure always reverts, so its quote is not capped: a gas limit cannot turn it
        // into a different outcome. Running out of transaction gas is reported as such.
        uint256 gasBefore = gasleft();
        (bool ok, uint256 baseline) = _quote(ins.candidates[0], tokenIn, tokenOut, amount, false);
        if (!ok) {
            if (BoundedCall.exhausted(gasBefore, QUOTE_GAS_RESERVE)) revert BoundedCall.InsufficientQuoteGas();
            revert QuoteFailed(instructionIndex, ins.candidates[0].adapterId);
        }
        uint256 best = baseline;
        // Optional candidates keep their registered cap so a gas limit cannot silently skip one.
        for (uint256 i = 1; i < ins.candidates.length; ++i) {
            (bool candidateOk, uint256 candidateOut) = _quote(ins.candidates[i], tokenIn, tokenOut, amount, true);
            if (candidateOk && candidateOut > best && _eligible(baseline, candidateOut, ins.minImprovementBps)) {
                best = candidateOut;
                winner = i;
            }
        }
        StepContext.endQuote();
    }

    function _eligible(uint256 baseline, uint256 candidate, uint16 threshold) private pure returns (bool) {
        // Equivalent to C*10000 >= B*(10000+t), with no 256-bit multiplication overflow.
        return candidate > baseline && Math.mulDiv(candidate, 10_000, uint256(10_000) + threshold) >= baseline;
    }

    function _quote(T.Candidate memory c, address input, address output, uint256 amount, bool bounded)
        private
        returns (bool ok, uint256 value)
    {
        IAdapterRegistry.AdapterEntry memory e = c.entry;
        uint256 quoteGas = bounded ? e.quoteGasLimit : BoundedCall.UNBOUNDED;
        if (e.quoteMode == IAdapterRegistry.QuoteMode.STATIC) {
            return BoundedCall.word(
                e.quoter,
                abi.encodeCall(IProtocolQuoter.quoteExactIn, (input, output, amount, c.data)),
                quoteGas,
                true,
                QUOTE_GAS_RESERVE
            );
        }
        return BoundedCall.sandbox(
            address(this),
            abi.encodeCall(this.quoteSandbox, (e.quoter, input, output, amount, c.data, quoteGas)),
            bounded ? _sandboxGas(quoteGas, c.data.length) : BoundedCall.UNBOUNDED,
            QuoteResult.selector,
            QUOTE_GAS_RESERVE
        );
    }

    function _sandboxGas(uint256 quoteGas, uint256 dataLength) private pure returns (uint256) {
        // The self-call sandbox encodes the quoter payload in fresh memory.
        // Extra words cover ABI headers and scratch space; 6*w + w*w/512 covers copy + memory cost.
        uint256 words = (dataLength + 31) / 32 + 32;
        uint256 frame = SANDBOX_FRAME_OVERHEAD + 6 * words + words * words / 512;
        // Self-CALL -> sandbox CALL -> quoter. Budget the inner call's cap and encoding overhead;
        // BoundedCall.sandbox checks the outer self-CALL separately after encoding its calldata.
        return BoundedCall.gasRequired(quoteGas, frame);
    }

    function quoteSandbox(
        address quoter,
        address input,
        address output,
        uint256 amount,
        bytes calldata data,
        uint256 gasLimit
    ) external {
        if (msg.sender != address(this) || StepContext.phase() != StepContext.QUOTE || !_reentrancyGuardEntered()) revert InvalidSandbox();
        uint256 gasBefore = gasleft();
        (bool ok, uint256 out) = BoundedCall.word(
            quoter, abi.encodeCall(IProtocolQuoter.quoteExactIn, (input, output, amount, data)), gasLimit, false, 0
        );
        if (!ok) {
            // An uncapped baseline that used this frame's whole forward ran out of transaction gas.
            // BoundedCall.sandbox bubbles this exact error, so the outer frame does not re-classify it.
            if (gasLimit == BoundedCall.UNBOUNDED && BoundedCall.exhausted(gasBefore, 0)) {
                revert BoundedCall.InsufficientQuoteGas();
            }
            revert InvalidSandbox();
        }
        revert QuoteResult(out); // revert only this child frame, rolling back quoter/pool effects
    }

    function _dispatch(
        uint16 instructionIndex,
        uint8 candidateIndex,
        T.Candidate memory c,
        address input,
        address output,
        uint256 amount
    ) private returns (uint256 out) {
        uint256 inBefore = IERC20(input).balanceOf(address(this));
        uint256 outBefore = IERC20(output).balanceOf(address(this));
        StepContext.open(c.entry.executor, input, output, amount, ROUTER);
        bool ok = BoundedCall.delegate(
            c.entry.executor, abi.encodeCall(IProtocolExecutor.swap, (input, output, amount, c.data))
        );
        if (!ok) revert ExecutorFailed(instructionIndex, candidateIndex, c.adapterId);
        StepContext.close();
        uint256 inAfter = IERC20(input).balanceOf(address(this));
        uint256 outAfter = IERC20(output).balanceOf(address(this));
        if (inAfter > inBefore || inBefore - inAfter != amount) revert InexactInput();
        if (outAfter < outBefore) revert BalanceMismatch(output);
        out = outAfter - outBefore;
    }

    function uniswapV3SwapCallback(int256, int256, bytes calldata) external {
        _callback();
    }

    function agniSwapCallback(int256, int256, bytes calldata) external {
        _callback();
    }

    function fusionXV3SwapCallback(int256, int256, bytes calldata) external {
        _callback();
    }

    function _callback() private {
        if (!_reentrancyGuardEntered()) revert StepContext.BadStepContext();
        address active = StepContext.enterCallback(msg.sender);
        if (!BoundedCall.delegate(active, msg.data)) revert CallbackFailed();
        StepContext.leaveCallback();
    }
}
