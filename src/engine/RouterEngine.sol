// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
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

/// @notice Upgradeable Router execution kernel. Persistent configuration, call-local swap accounting.
contract RouterEngine is IRouterEngine, Initializable, UUPSUpgradeable, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    uint8 public constant FORMAT_VERSION = T.FORMAT_VERSION;

    function INTERFACE_VERSION() public pure virtual returns (uint32) {
        return 1;
    }

    /// @custom:storage-location erc7201:mantle.aggregator.engine
    struct EngineStorage {
        address router;
        IAdapterRegistry registry;
        address governance;
        Limits limits;
        uint64 executionRevision;
    }
    bytes32 private constant ENGINE_SLOT = 0xddd5765889a396f0a356c86910dc36eac914c8d00cebbbd48d8ea66e83ebb800;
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
    /// @notice The JIT baseline quote failed at a zero-based route instruction index.
    error QuoteFailed(uint16 instructionIndex, uint16 adapterId);
    error QuoteResult(uint256 amountOut);
    error InvalidSandbox();
    /// @notice The selected Executor call failed; both indices refer to the original route.
    error ExecutorFailed(uint16 instructionIndex, uint8 candidateIndex, uint16 adapterId);
    error CallbackFailed();
    error PersistentStateChanged();

    error Unauthorized();
    error UpgradeRequiresPause();

    constructor() {
        _disableInitializers();
    }

    function _engineStorage() private pure returns (EngineStorage storage s) {
        bytes32 slot = ENGINE_SLOT;
        assembly ("memory-safe") { s.slot := slot }
    }

    function ROUTER() public view returns (address) {
        return _engineStorage().router;
    }

    function REGISTRY() public view returns (IAdapterRegistry) {
        return _engineStorage().registry;
    }

    function governance() public view returns (address) {
        return _engineStorage().governance;
    }

    function executionRevision() public view returns (uint64) {
        return _engineStorage().executionRevision;
    }

    function MAX_INSTRUCTIONS() public view returns (uint16) {
        return _engineStorage().limits.instructions;
    }

    function MAX_JIT_CANDIDATES() public view returns (uint8) {
        return _engineStorage().limits.jitCandidates;
    }

    function MAX_MERGE_INPUTS() public view returns (uint8) {
        return _engineStorage().limits.mergeInputs;
    }

    function MAX_ROUTE_BYTES() public view returns (uint32) {
        return _engineStorage().limits.routeBytes;
    }

    function MAX_QUOTE_GAS() public view returns (uint32) {
        return _engineStorage().limits.quoteGas;
    }

    function QUOTE_GAS_RESERVE() public view returns (uint32) {
        return _engineStorage().limits.quoteGasReserve;
    }

    function initialize(address router, IAdapterRegistry registry, Limits calldata limits) external initializer {
        if (
            router.code.length == 0 || address(registry).code.length == 0 || limits.instructions == 0
                || limits.mergeInputs < 2 || limits.mergeInputs > 4 || limits.routeBytes < 64 || limits.quoteGas == 0
                || limits.quoteGasReserve < 30_000
        ) revert InvalidConfiguration();
        IAggregatorRouter owner = IAggregatorRouter(router);
        address timelock = owner.governance();
        if (
            owner.registry() != address(registry) || !owner.paused() || timelock.code.length == 0
                || TimelockController(payable(timelock)).getMinDelay() < 48 hours
        ) revert InvalidConfiguration();
        EngineStorage storage s = _engineStorage();
        s.router = router;
        s.registry = registry;
        s.governance = timelock;
        s.limits = limits;
        s.executionRevision = 1;
    }

    function execute(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata route)
        external
        nonReentrant
        returns (uint256 gross)
    {
        if (msg.sender != ROUTER()) revert OnlyRouter();
        if (amountIn == 0 || route.length > MAX_ROUTE_BYTES()) revert RouteDecoder.ResourceLimit();
        T.Program memory p = RouteDecoder.decode(route, MAX_INSTRUCTIONS(), MAX_JIT_CANDIDATES(), MAX_MERGE_INPUTS());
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
        if (gross != 0) IERC20(tokenOut).safeTransfer(ROUTER(), gross);
        _checkBalances(p, slots, baselines);
        if (StepContext.phase() != StepContext.IDLE) revert StepContext.BadStepContext();
    }

    function _validateAdapters(T.Program memory p) private view {
        for (uint256 i; i < p.instructions.length; ++i) {
            T.Candidate[] memory cs = p.instructions[i].candidates;
            for (uint256 j; j < cs.length; ++j) {
                uint16 id = cs[j].adapterId;
                if (id == 0) revert InvalidAdapter(id);
                IAdapterRegistry.AdapterEntry memory e = REGISTRY().getAdapter(id);
                if (
                    !e.enabled || e.executor.code.length == 0 || e.quoter.code.length == 0
                        || e.executor.codehash != e.executorCodehash || e.quoter.codehash != e.quoterCodehash
                        || e.quoteMode == IAdapterRegistry.QuoteMode.NONE || e.quoteGasLimit == 0
                        || e.quoteGasLimit > MAX_QUOTE_GAS() || e.executor == address(this) || e.executor == ROUTER()
                ) {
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
        (bool ok, uint256 baseline) = _quote(ins.candidates[0], tokenIn, tokenOut, amount);
        if (!ok) revert QuoteFailed(instructionIndex, ins.candidates[0].adapterId);
        uint256 best = baseline;
        for (uint256 i = 1; i < ins.candidates.length; ++i) {
            (bool candidateOk, uint256 candidateOut) = _quote(ins.candidates[i], tokenIn, tokenOut, amount);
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

    function _quote(T.Candidate memory c, address input, address output, uint256 amount)
        private
        returns (bool ok, uint256 value)
    {
        IAdapterRegistry.AdapterEntry memory e = c.entry;
        if (e.quoteMode == IAdapterRegistry.QuoteMode.STATIC) {
            return BoundedCall.word(
                e.quoter,
                abi.encodeCall(IProtocolQuoter.quoteExactIn, (input, output, amount, c.data)),
                e.quoteGasLimit,
                true,
                QUOTE_GAS_RESERVE()
            );
        }
        return BoundedCall.sandbox(
            address(this),
            abi.encodeCall(this.quoteSandbox, (e.quoter, input, output, amount, c.data, e.quoteGasLimit)),
            _sandboxGas(e.quoteGasLimit, c.data.length),
            QuoteResult.selector,
            QUOTE_GAS_RESERVE()
        );
    }

    function _sandboxGas(uint256 quoteGas, uint256 dataLength) private pure returns (uint256) {
        // Both fresh frames copy the payload: proxy calldata, then the sandbox's quoter calldata.
        // Extra words cover ABI headers and scratch space; 6*w + w*w/512 covers copy + memory cost.
        uint256 words = (dataLength + 31) / 32 + 32;
        uint256 frame = SANDBOX_FRAME_OVERHEAD + 6 * words + words * words / 512;
        // Self-CALL -> proxy DELEGATECALL -> sandbox CALL -> quoter. Budget the inner two caps;
        // BoundedCall.sandbox checks the outer self-CALL separately after encoding its calldata.
        return BoundedCall.gasRequired(BoundedCall.gasRequired(quoteGas, frame), frame);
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
        (bool ok, uint256 out) = BoundedCall.word(
            quoter, abi.encodeCall(IProtocolQuoter.quoteExactIn, (input, output, amount, data)), gasLimit, false, 0
        );
        if (!ok) revert InvalidSandbox();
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
        bytes32 beforeConfiguration = _configurationHash();
        StepContext.open(c.entry.executor, input, output, amount, ROUTER());
        bool ok = BoundedCall.delegate(
            c.entry.executor, abi.encodeCall(IProtocolExecutor.swap, (input, output, amount, c.data))
        );
        if (!ok) revert ExecutorFailed(instructionIndex, candidateIndex, c.adapterId);
        if (_configurationHash() != beforeConfiguration) revert PersistentStateChanged();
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

    /// @dev Detect accidental lasting configuration writes by admitted delegatecall code.
    /// This does not sandbox malicious Executors, which retain full delegatecall privileges.
    function _configurationHash() private view returns (bytes32) {
        EngineStorage storage s = _engineStorage();
        return keccak256(
            abi.encode(
                ERC1967Utils.getImplementation(),
                _getInitializedVersion(),
                _isInitializing(),
                s.router,
                s.registry,
                s.governance,
                s.limits,
                s.executionRevision
            )
        );
    }

    function _authorizeUpgrade(address) internal override {
        if (msg.sender != governance()) revert Unauthorized();
        if (TimelockController(payable(msg.sender)).getMinDelay() < 48 hours) revert InvalidConfiguration();
        IAggregatorRouter owner = IAggregatorRouter(ROUTER());
        if (_reentrancyGuardEntered() || owner.executionActive()) revert ReentrancyGuardReentrantCall();
        if (!owner.paused()) revert UpgradeRequiresPause();
        ++_engineStorage().executionRevision;
    }
}
