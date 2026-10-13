// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {RouterFees} from "./RouterFees.sol";
import {SwapRequest, ExecutionReceipt, FeePolicy} from "../interfaces/RouterTypes.sol";
import {IRouterEngine} from "../interfaces/IRouterEngine.sol";

interface IWrappedMNT is IERC20 {
    function deposit() external payable;
    function withdraw(uint256) external;
}

/// @notice Stable authorization and settlement boundary; protocol code runs only in RouterEngine.
contract AggregatorRouter is RouterFees, UUPSUpgradeable {
    using SafeERC20 for IERC20;
    address public constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    /// @custom:storage-location erc7201:mantle.aggregator.router
    struct RouterStorage {
        address wrappedNative;
        address registry;
        address engine;
        uint64 executionRevision;
    }
    bytes32 private constant ROUTER_SLOT = 0x8840769f620a79ea06f4d2b6977e1b1efeb00fd6d965b9a188c36b42f0275300;
    bytes32 private constant UNWRAP_SLOT = keccak256("mantle.aggregator.router.unwrap.v1");

    struct Context {
        address payer;
        address tokenIn;
        address tokenOut;
        address recipient;
        uint256 amountIn;
        uint256 minAmountOut;
        uint256 deadline;
        bytes32 feePolicyHash;
        bytes32 executionVersion;
        FeePolicy fee;
    }
    error InvalidEngine();
    error InvalidRequest();
    error DeadlineExpired();
    error InvalidNativeValue();
    error InexactTransfer(address token);
    error GrossMismatch();
    error MinOutNotMet(uint256 net, uint256 minimum);
    error ResidualBalance();
    error NativePaymentFailed();
    event EngineSet(address indexed previousEngine, address indexed newEngine);
    error ExecutionVersionMismatch(bytes32 expected, bytes32 actual);
    event SwapSettled(
        bytes32 indexed routeHash, address indexed payer, address indexed recipient, ExecutionReceipt receipt
    );

    constructor() {
        _disableInitializers();
    }

    function _routerStorage() private pure returns (RouterStorage storage s) {
        bytes32 slot = ROUTER_SLOT;
        assembly ("memory-safe") { s.slot := slot }
    }

    function initialize(address timelock, address operator_, address guardian_, address wrapped, address registry_)
        external
        initializer
    {
        _initializeGovernance(timelock, operator_, guardian_);
        if (wrapped.code.length == 0 || registry_.code.length == 0) revert InvalidRequest();
        _routerStorage().wrappedNative = wrapped;
        _routerStorage().registry = registry_;
        _routerStorage().executionRevision = 1;
    }

    function wrappedNative() public view returns (address) {
        return _routerStorage().wrappedNative;
    }

    function registry() public view returns (address) {
        return _routerStorage().registry;
    }

    function engine() public view override returns (address) {
        return _routerStorage().engine;
    }

    /// @notice Invalidates prepared calls after the Router proxy upgrades or the immutable Engine binding changes.
    /// Fee-policy changes are independently bound by expectedFeePolicyHash.
    function executionVersion() public view returns (bytes32) {
        RouterStorage storage s = _routerStorage();
        if (s.engine == address(0)) return bytes32(0);
        return keccak256(
            abi.encode(
                "mantle.aggregator.execution.v1",
                block.chainid,
                address(this),
                s.executionRevision,
                s.engine,
                IRouterEngine(s.engine).executionRevision()
            )
        );
    }

    function setEngine(address next) external nonReentrant {
        _requireGovernance();
        if (!paused()) revert UpgradeRequiresPause();
        if (
            next.code.length == 0 || next == address(this) || isFeeRecipient(next)
                || IRouterEngine(next).ROUTER() != address(this)
                || address(IRouterEngine(next).REGISTRY()) != registry() || IRouterEngine(next).INTERFACE_VERSION() != 1
                || IRouterEngine(next).executionRevision() == 0
        ) revert InvalidEngine();
        emit EngineSet(engine(), next);
        _routerStorage().engine = next;
        ++_routerStorage().executionRevision;
    }

    function swap(SwapRequest calldata request, bytes calldata route)
        external
        payable
        nonReentrant
        returns (ExecutionReceipt memory)
    {
        if (paused()) revert EntryPaused();
        if (engine() == address(0) || IRouterEngine(engine()).INTERFACE_VERSION() != 1) revert InvalidEngine();
        bytes32 version = executionVersion();
        if (version == bytes32(0)) revert InvalidEngine();
        if (request.expectedExecutionVersion != version) {
            revert ExecutionVersionMismatch(request.expectedExecutionVersion, version);
        }
        address payer = msg.sender;
        Context memory c = Context({
            payer: payer,
            tokenIn: request.tokenIn,
            tokenOut: request.tokenOut,
            recipient: request.recipient,
            amountIn: request.amountIn,
            minAmountOut: request.minAmountOut,
            deadline: request.deadline,
            feePolicyHash: request.expectedFeePolicyHash,
            executionVersion: version,
            fee: _spotPolicy(request.expectedFeePolicyHash, payer, request.recipient)
        });
        ExecutionReceipt memory receipt = _executeAndSettle(c, route);
        emit SwapSettled(receipt.routeHash, receipt.payer, receipt.recipient, receipt);
        return receipt;
    }

    /// @dev The entrypoint binds the payer and validates the fee policy before funding.
    function _executeAndSettle(Context memory c, bytes calldata route)
        internal
        returns (ExecutionReceipt memory receipt)
    {
        address target = engine();
        if (target == address(0)) revert InvalidEngine();
        if (block.timestamp > c.deadline) revert DeadlineExpired();
        if (
            c.amountIn == 0 || c.recipient == address(0) || c.recipient == address(this) || c.recipient == target
                || c.recipient == NATIVE || c.tokenIn == address(0) || c.tokenOut == address(0)
        ) revert InvalidRequest();
        bool nativeIn = c.tokenIn == NATIVE;
        bool nativeOut = c.tokenOut == NATIVE;
        if (nativeOut && c.recipient == wrappedNative()) revert InvalidRequest();
        if (msg.value != (nativeIn ? c.amountIn : 0)) revert InvalidNativeValue();
        address input = nativeIn ? wrappedNative() : c.tokenIn;
        address output = nativeOut ? wrappedNative() : c.tokenOut;
        if (input.code.length == 0 || output.code.length == 0) revert InvalidRequest();
        uint256 nativeBase = address(this).balance - msg.value;
        uint256 inputBase = IERC20(input).balanceOf(address(this));
        uint256 outputBase = IERC20(output).balanceOf(address(this));
        uint256 engineBase = IERC20(input).balanceOf(target);
        if (nativeIn) {
            IWrappedMNT(input).deposit{value: c.amountIn}();
            if (IERC20(input).balanceOf(address(this)) - inputBase != c.amountIn) revert InexactTransfer(input);
            _payExact(input, target, c.amountIn);
        } else {
            uint256 payerBase = IERC20(input).balanceOf(c.payer);
            IERC20(input).safeTransferFrom(c.payer, target, c.amountIn);
            uint256 payerAfter = IERC20(input).balanceOf(c.payer);
            if (payerAfter > payerBase || payerBase - payerAfter != c.amountIn) revert InexactTransfer(input);
        }
        uint256 engineAfter = IERC20(input).balanceOf(target);
        if (engineAfter < engineBase || engineAfter - engineBase != c.amountIn) revert InexactTransfer(input);
        uint256 gross = IRouterEngine(target).execute(input, output, c.amountIn, route);
        uint256 outputAfter = IERC20(output).balanceOf(address(this));
        if (outputAfter < outputBase || outputAfter - outputBase != gross) revert GrossMismatch();
        uint256 fee = Math.mulDiv(gross, c.fee.feeBps, 10_000);
        uint256 net = gross - fee;
        if (net < c.minAmountOut) revert MinOutNotMet(net, c.minAmountOut);
        if (fee != 0) _payExact(output, c.fee.feeRecipient, fee);
        // A zero minimum may accept zero output, in which case no payout or unwrap is owed.
        if (net != 0 && nativeOut) {
            uint256 mntBefore = address(this).balance;
            bytes32 slot = UNWRAP_SLOT;
            assembly ("memory-safe") { tstore(slot, 1) }
            IWrappedMNT(output).withdraw(net);
            assembly ("memory-safe") { tstore(slot, 0) }
            if (address(this).balance != mntBefore + net) revert InexactTransfer(output);
            (bool paid,) = payable(c.recipient).call{value: net}("");
            if (!paid) revert NativePaymentFailed();
        } else if (net != 0) {
            _payExact(output, c.recipient, net);
        }
        if (
            IERC20(input).balanceOf(address(this)) != inputBase || IERC20(output).balanceOf(address(this)) != outputBase
                || address(this).balance != nativeBase
        ) revert ResidualBalance();
        receipt = ExecutionReceipt(
            c.executionVersion,
            keccak256(route),
            c.payer,
            c.recipient,
            c.tokenIn,
            c.tokenOut,
            c.amountIn,
            c.feePolicyHash,
            output,
            gross,
            fee,
            net
        );
    }

    function _payExact(address token, address recipient, uint256 amount) private {
        uint256 beforeSender = IERC20(token).balanceOf(address(this));
        uint256 beforeRecipient = IERC20(token).balanceOf(recipient);
        IERC20(token).safeTransfer(recipient, amount);
        uint256 afterSender = IERC20(token).balanceOf(address(this));
        uint256 afterRecipient = IERC20(token).balanceOf(recipient);
        if (
            afterSender > beforeSender || beforeSender - afterSender != amount || afterRecipient < beforeRecipient
                || afterRecipient - beforeRecipient != amount
        ) revert InexactTransfer(token);
    }

    function _authorizeUpgrade(address) internal override {
        _requireGovernance();
        if (_reentrancyGuardEntered()) revert ReentrancyGuardReentrantCall();
        if (!paused()) revert UpgradeRequiresPause();
        ++_routerStorage().executionRevision;
    }

    receive() external payable {
        bytes32 slot = UNWRAP_SLOT;
        uint256 active;
        assembly ("memory-safe") { active := tload(slot) }
        if (msg.sender != wrappedNative() || active != 1) revert InvalidNativeValue();
    }
}
