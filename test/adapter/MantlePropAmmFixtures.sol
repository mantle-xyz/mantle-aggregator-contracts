// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IV3CallbackTarget {
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external;
}

/// @dev Test token that can block an account and trap approvals.
contract PropAmmToken is ERC20 {
    error Blocked(address account);
    error ApproveTrapped();

    mapping(address => bool) public blocked;
    bool public approveTrap;

    constructor(string memory symbol_) ERC20(symbol_, symbol_) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setBlocked(address account, bool value) external {
        blocked[account] = value;
    }

    function setApproveTrap(bool value) external {
        approveTrap = value;
    }

    function approve(address spender, uint256 value) public override returns (bool) {
        if (approveTrap) revert ApproveTrapped();
        return super.approve(spender, value);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (blocked[from]) revert Blocked(from);
        if (blocked[to]) revert Blocked(to);
        super._update(from, to, value);
    }
}

/// @dev Code-bearing Factory identity; the fixtures resolve their single pool directly.
contract MantlePropAmmFactoryFixture {}

/// @dev Stand-in for MantlePropAmmPool: the same quote/swap surface and error selectors.
///      Selling Base pays 3/2 Quote per Base; buying Base pays 3/5 Base per Quote. Each direction has a
///      finite output capacity, and consumption is net, so a reverse trade restores depth.
contract MantlePropAmmPoolFixture {
    using SafeERC20 for IERC20;

    error EnforcedPause();
    error InvalidToken(address token);
    error ZeroInputAmount();
    error StaleUpdate();
    error InsufficientQuotedDepth();
    error ZeroAmountOut(address tokenIn, uint256 amountIn);
    error ExpiredDeadline(uint256 deadline, uint256 currentTimestamp);
    error SlippageExceeded(uint256 amountOut, uint256 minAmountOut);
    error InvalidRecipient(address recipient);
    error TokenBalanceDeltaMismatch(address token, address sender, address recipient, uint256 expectedAmount);

    address public immutable baseToken;
    address public immutable quoteToken;
    address public immutable factory;
    bool public paused;
    bool public stale;
    bool public quoteReturnsZero;
    uint256 public baseCapacity = type(uint128).max;
    uint256 public quoteCapacity = type(uint128).max;
    uint256 public consumedBase;
    uint256 public consumedQuote;
    uint256 public swaps;

    constructor(address base, address quote, address factory_) {
        baseToken = base;
        quoteToken = quote;
        factory = factory_;
    }

    function setPaused(bool value) external {
        paused = value;
    }

    function setStale(bool value) external {
        stale = value;
    }

    /// @dev Models a Venue that returns zero instead of reverting, which the real pool never does.
    function setQuoteReturnsZero(bool value) external {
        quoteReturnsZero = value;
    }

    function setCapacities(uint256 base, uint256 quote) external {
        baseCapacity = base;
        quoteCapacity = quote;
    }

    function quoteExactInput(address tokenIn, uint256 amountIn)
        external
        view
        returns (uint256 amountOut, uint32 updateTimestamp, bytes32 stateHash)
    {
        if (paused) revert EnforcedPause();
        (amountOut,) = _evaluate(tokenIn, amountIn);
        if (quoteReturnsZero) amountOut = 0;
        return (amountOut, uint32(block.timestamp), keccak256("fixture publication"));
    }

    function swapExactInput(
        address tokenIn,
        uint256 amountIn,
        uint256 minAmountOut,
        uint256 deadline,
        address recipient
    ) external returns (uint256 amountOut) {
        if (paused) revert EnforcedPause();
        if (block.timestamp > deadline) revert ExpiredDeadline(deadline, block.timestamp);
        if (recipient == address(0) || recipient == address(this)) revert InvalidRecipient(recipient);
        bool sellBase;
        (amountOut, sellBase) = _evaluate(tokenIn, amountIn);
        if (amountOut < minAmountOut) revert SlippageExceeded(amountOut, minAmountOut);
        if (sellBase) {
            consumedQuote += amountOut;
            consumedBase = consumedBase > amountIn ? consumedBase - amountIn : 0;
        } else {
            consumedBase += amountOut;
            consumedQuote = consumedQuote > amountIn ? consumedQuote - amountIn : 0;
        }
        _pullExact(tokenIn, msg.sender, amountIn);
        _pushExact(sellBase ? quoteToken : baseToken, recipient, amountOut);
        ++swaps;
    }

    function _evaluate(address tokenIn, uint256 amountIn) private view returns (uint256 amountOut, bool sellBase) {
        if (tokenIn == baseToken) sellBase = true;
        else if (tokenIn != quoteToken) revert InvalidToken(tokenIn);
        if (amountIn == 0) revert ZeroInputAmount();
        if (stale) revert StaleUpdate();
        amountOut = sellBase ? amountIn * 3 / 2 : amountIn * 3 / 5;
        if (amountOut == 0) revert ZeroAmountOut(tokenIn, amountIn);
        if (sellBase ? consumedQuote + amountOut > quoteCapacity : consumedBase + amountOut > baseCapacity) {
            revert InsufficientQuotedDepth();
        }
    }

    function _pullExact(address token, address sender, uint256 amount) private {
        uint256 senderBefore = IERC20(token).balanceOf(sender);
        uint256 selfBefore = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(sender, address(this), amount);
        if (
            senderBefore - IERC20(token).balanceOf(sender) != amount
                || IERC20(token).balanceOf(address(this)) - selfBefore != amount
        ) revert TokenBalanceDeltaMismatch(token, sender, address(this), amount);
    }

    function _pushExact(address token, address recipient, uint256 amount) private {
        uint256 recipientBefore = IERC20(token).balanceOf(recipient);
        IERC20(token).safeTransfer(recipient, amount);
        if (IERC20(token).balanceOf(recipient) - recipientBefore != amount) {
            revert TokenBalanceDeltaMismatch(token, address(this), recipient, amount);
        }
    }
}

/// @dev Reproduces MantlePropAmmVenue's quote and swap sequence over one pool fixture: resolve, recipient
///      rules, exact pull from the caller, exact approval to the pool, the pool call, approval reset,
///      allowance check and settlement check.
contract MantlePropAmmVenueFixture {
    using SafeERC20 for IERC20;

    error InvalidTokenPair(address tokenIn, address tokenOut);
    error UnregisteredMarket(address tokenIn, address tokenOut);
    error ResolvedPoolPaused(address pool);
    error InvalidRecipient(address recipient);
    error ExpiredDeadline(uint256 deadline, uint256 currentTimestamp);
    error SlippageExceeded(uint256 amountOut, uint256 minAmountOut);
    error TokenBalanceDeltaMismatch(address token, address sender, address recipient, uint256 expectedAmount);
    error AllowanceNotCleared(address token, address spender, uint256 allowance);
    error ReentrancyGuardReentrantCall();

    address public immutable factory;
    MantlePropAmmPoolFixture public immutable pool;
    uint256 public swaps;
    bool private entered;

    constructor(address factory_, MantlePropAmmPoolFixture pool_) {
        factory = factory_;
        pool = pool_;
    }

    function quote(address tokenIn, address tokenOut, uint256 amountIn) external view returns (uint256 amountOut) {
        _resolve(tokenIn, tokenOut);
        (amountOut,,) = pool.quoteExactInput(tokenIn, amountIn);
    }

    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        uint256 deadline
    ) external returns (uint256 amountOut) {
        if (entered) revert ReentrancyGuardReentrantCall();
        entered = true;
        if (block.timestamp > deadline) revert ExpiredDeadline(deadline, block.timestamp);
        _resolve(tokenIn, tokenOut);
        address target = address(pool);
        if (recipient == address(0) || recipient == address(this) || recipient == target) {
            revert InvalidRecipient(recipient);
        }
        IERC20 input = IERC20(tokenIn);
        IERC20 output = IERC20(tokenOut);
        uint256 venueBefore = input.balanceOf(address(this));
        uint256 poolBefore = input.balanceOf(target);
        uint256 recipientBefore = output.balanceOf(recipient);
        uint256 callerBefore = input.balanceOf(msg.sender);
        input.safeTransferFrom(msg.sender, address(this), amountIn);
        if (
            callerBefore - input.balanceOf(msg.sender) != amountIn
                || input.balanceOf(address(this)) - venueBefore != amountIn
        ) revert TokenBalanceDeltaMismatch(tokenIn, msg.sender, address(this), amountIn);
        input.forceApprove(target, amountIn);
        amountOut = pool.swapExactInput(tokenIn, amountIn, minAmountOut, deadline, recipient);
        input.forceApprove(target, 0);
        if (amountOut < minAmountOut) revert SlippageExceeded(amountOut, minAmountOut);
        uint256 remaining = input.allowance(address(this), target);
        if (remaining != 0) revert AllowanceNotCleared(tokenIn, target, remaining);
        if (
            input.balanceOf(address(this)) != venueBefore || input.balanceOf(target) - poolBefore != amountIn
                || output.balanceOf(recipient) - recipientBefore != amountOut
        ) revert TokenBalanceDeltaMismatch(tokenOut, target, recipient, amountOut);
        ++swaps;
        entered = false;
    }

    function _resolve(address tokenIn, address tokenOut) private view {
        if (tokenIn == address(0) || tokenOut == address(0) || tokenIn == tokenOut) {
            revert InvalidTokenPair(tokenIn, tokenOut);
        }
        address base = pool.baseToken();
        address quoteToken = pool.quoteToken();
        if (!((tokenIn == base && tokenOut == quoteToken) || (tokenIn == quoteToken && tokenOut == base))) {
            revert UnregisteredMarket(tokenIn, tokenOut);
        }
        if (pool.paused()) revert ResolvedPoolPaused(address(pool));
    }
}

/// @dev Pulls one unit more than the Engine approved.
contract OverPullVenue {
    function swap(address tokenIn, address, uint256 amountIn, uint256, address, uint256) external returns (uint256) {
        IERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn + 1);
        return 0;
    }
}

/// @dev Calls a V3 callback entry point on its caller during the swap.
contract CallbackVenue {
    function swap(address, address, uint256, uint256, address, uint256) external returns (uint256) {
        IV3CallbackTarget(msg.sender).uniswapV3SwapCallback(1, 0, "");
        return 0;
    }
}
