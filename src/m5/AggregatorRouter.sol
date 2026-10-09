// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {RouterFees} from "./RouterFees.sol";
import {SwapRequest, ResolvedExecution, ExecutionReceipt, FeePolicy} from "./interfaces/IM5Types.sol";
import {IRouterEngine} from "./interfaces/IProtocolAdapter.sol";

interface IWrappedMNT is IERC20 {
    function deposit() external payable;
    function withdraw(uint256) external;
}

/// @notice Stable authorization and settlement boundary; protocol code runs only in RouterEngine.
contract AggregatorRouter is RouterFees, UUPSUpgradeable {
    using SafeERC20 for IERC20;
    address public constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    /// @custom:storage-location erc7201:mantle.aggregator.m5.router
    struct RouterStorage {
        address wrappedNative;
        address registry;
        address engine;
        mapping(address => bool) orderManagers;
    }
    bytes32 private constant ROUTER_SLOT = 0xe164f8252af5e85b8021d56c9e65be6825458f5a5e0a5b1cc1901265f52bbc00;
    bytes32 private constant UNWRAP_SLOT = keccak256("mantle.aggregator.m5.router.unwrap.v1");

    struct Context {
        address tokenIn;
        address tokenOut;
        address recipient;
        uint256 amountIn;
        uint256 minAmountOut;
        uint256 deadline;
        bytes32 feePolicyHash;
        bytes32 orderHash;
        bytes32 executionKey;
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
    event OrderManagerSet(address indexed manager, bool allowed);
    event ExecutionSettled(
        bytes32 indexed orderHash, bytes32 indexed executionKey, bytes32 indexed routeHash, ExecutionReceipt receipt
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
        __UUPSUpgradeable_init();
        if (wrapped.code.length == 0 || registry_.code.length == 0) revert InvalidRequest();
        _routerStorage().wrappedNative = wrapped;
        _routerStorage().registry = registry_;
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

    function orderManagerAllowed(address manager) public view override returns (bool) {
        return _routerStorage().orderManagers[manager];
    }

    function setEngine(address next) external nonReentrant {
        _requireGovernance();
        if (
            next.code.length == 0 || next == address(this) || _isFeeRecipient(next) || orderManagerAllowed(next)
                || IRouterEngine(next).ROUTER() != address(this)
                || address(IRouterEngine(next).REGISTRY()) != registry() || IRouterEngine(next).FORMAT_VERSION() != 1
        ) revert InvalidEngine();
        emit EngineSet(engine(), next);
        _routerStorage().engine = next;
    }

    function setOrderManager(address manager, bool allowed) external nonReentrant {
        if (allowed) {
            _requireGovernance();
            if (manager.code.length == 0 || manager == address(this) || manager == engine() || _isFeeRecipient(manager))
            {
                revert InvalidRequest();
            }
        } else {
            _requireEmergency();
        }
        _routerStorage().orderManagers[manager] = allowed;
        emit OrderManagerSet(manager, allowed);
    }

    function swap(SwapRequest calldata request, bytes calldata route)
        external
        payable
        nonReentrant
        returns (ExecutionReceipt memory)
    {
        if (entryPaused(false)) revert EntryPaused();
        Context memory c = Context(
            request.tokenIn,
            request.tokenOut,
            request.recipient,
            request.amountIn,
            request.minAmountOut,
            request.deadline,
            request.expectedFeePolicyHash,
            bytes32(0),
            bytes32(0),
            _spotPolicy(request.expectedFeePolicyHash, request.recipient)
        );
        return _executeAndSettle(c, route);
    }

    function executeOrder(ResolvedExecution calldata request, bytes calldata route)
        external
        nonReentrant
        returns (ExecutionReceipt memory)
    {
        if (entryPaused(true)) revert EntryPaused();
        if (!orderManagerAllowed(msg.sender)) revert Unauthorized();
        if (request.tokenIn == NATIVE || request.orderHash == bytes32(0) || request.executionKey == bytes32(0)) {
            revert InvalidRequest();
        }
        Context memory c = Context(
            request.tokenIn,
            request.tokenOut,
            request.recipient,
            request.amountIn,
            request.minAmountOut,
            request.deadline,
            request.fee.policyHash,
            request.orderHash,
            request.executionKey,
            _orderPolicy(request.fee, request.recipient)
        );
        return _executeAndSettle(c, route);
    }

    function _executeAndSettle(Context memory c, bytes calldata route)
        private
        returns (ExecutionReceipt memory receipt)
    {
        address target = engine();
        if (target == address(0)) revert InvalidEngine();
        if (block.timestamp > c.deadline) revert DeadlineExpired();
        if (
            c.amountIn == 0 || c.minAmountOut == 0 || c.recipient == address(0) || c.recipient == address(this)
                || c.recipient == target || c.recipient == NATIVE || orderManagerAllowed(c.recipient)
                || c.tokenIn == address(0) || c.tokenOut == address(0)
        ) revert InvalidRequest();
        bool nativeIn = c.tokenIn == NATIVE;
        bool nativeOut = c.tokenOut == NATIVE;
        if (nativeOut && c.recipient == wrappedNative()) revert InvalidRequest();
        if (msg.value != (nativeIn ? c.amountIn : 0)) revert InvalidNativeValue();
        address input = nativeIn ? wrappedNative() : c.tokenIn;
        address output = nativeOut ? wrappedNative() : c.tokenOut;
        if (input == output || input.code.length == 0 || output.code.length == 0) revert InvalidRequest();
        uint256 nativeBase = address(this).balance - msg.value;
        uint256 inputBase = IERC20(input).balanceOf(address(this));
        uint256 outputBase = IERC20(output).balanceOf(address(this));
        uint256 engineBase = IERC20(input).balanceOf(target);
        if (nativeIn) {
            IWrappedMNT(input).deposit{value: c.amountIn}();
            if (IERC20(input).balanceOf(address(this)) - inputBase != c.amountIn) revert InexactTransfer(input);
            _payExact(input, target, c.amountIn);
        } else {
            uint256 payerBase = IERC20(input).balanceOf(msg.sender);
            IERC20(input).safeTransferFrom(msg.sender, target, c.amountIn);
            uint256 payerAfter = IERC20(input).balanceOf(msg.sender);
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
        if (nativeOut) {
            uint256 mntBefore = address(this).balance;
            bytes32 slot = UNWRAP_SLOT;
            assembly ("memory-safe") { tstore(slot, 1) }
            IWrappedMNT(output).withdraw(net);
            assembly ("memory-safe") { tstore(slot, 0) }
            if (address(this).balance != mntBefore + net) revert InexactTransfer(output);
            (bool paid,) = payable(c.recipient).call{value: net}("");
            if (!paid) revert NativePaymentFailed();
        } else {
            _payExact(output, c.recipient, net);
        }
        if (
            IERC20(input).balanceOf(address(this)) != inputBase || IERC20(output).balanceOf(address(this)) != outputBase
                || address(this).balance != nativeBase
        ) revert ResidualBalance();
        receipt = ExecutionReceipt(
            c.orderHash,
            c.executionKey,
            keccak256(route),
            msg.sender,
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
        emit ExecutionSettled(c.orderHash, c.executionKey, receipt.routeHash, receipt);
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

    function _authorizeUpgrade(address) internal view override {
        _requireGovernance();
        if (_reentrancyGuardEntered()) revert ReentrancyGuardReentrantCall();
    }

    receive() external payable {
        bytes32 slot = UNWRAP_SLOT;
        uint256 active;
        assembly ("memory-safe") { active := tload(slot) }
        if (msg.sender != wrappedNative() || active != 1) revert InvalidNativeValue();
    }
}
