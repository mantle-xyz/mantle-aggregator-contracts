// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StepContext} from "../../src/engine/libraries/StepContext.sol";
import {IProtocolExecutor} from "../../src/interfaces/IProtocolAdapter.sol";

/// @dev Test-only Engine context. Real RouterEngine integration is tested separately.
contract AdapterHarness {
    function executeMismatched(
        address executor,
        address input,
        address output,
        uint256 amount,
        bytes calldata data,
        uint8 mode
    ) external {
        if (mode == 0) {
            StepContext.beginQuote();
        } else {
            StepContext.open(
                mode == 1 ? address(1) : executor,
                mode == 2 ? output : input,
                mode == 3 ? input : output,
                mode == 4 ? amount + 1 : amount,
                msg.sender
            );
        }
        _delegate(executor, abi.encodeCall(IProtocolExecutor.swap, (input, output, amount, data)));
        revert("invalid context accepted");
    }

    function execute(address executor, address input, address output, uint256 amount, bytes calldata data)
        external
        returns (uint256 received)
    {
        (received,) = _execute(executor, input, output, amount, data);
    }

    /// @dev Also returns the unspent payment budget, read before close() clears it. An executor that pays
    /// any input outside StepContext.pay leaves it nonzero.
    function executeAndInspect(address executor, address input, address output, uint256 amount, bytes calldata data)
        external
        returns (uint256 received, uint256 remaining)
    {
        return _execute(executor, input, output, amount, data);
    }

    /// @dev Returns the exact revert data of a failing step.
    function executeExpectingRevert(
        address executor,
        address input,
        address output,
        uint256 amount,
        bytes calldata data
    ) external returns (bytes memory reason) {
        try this.execute(executor, input, output, amount, data) {
            revert("step succeeded");
        } catch (bytes memory caught) {
            reason = caught;
        }
    }

    function _execute(address executor, address input, address output, uint256 amount, bytes calldata data)
        private
        returns (uint256 received, uint256 remaining)
    {
        uint256 beforeIn = IERC20(input).balanceOf(address(this));
        uint256 beforeOut = IERC20(output).balanceOf(address(this));
        StepContext.open(executor, input, output, amount, msg.sender);
        _delegate(executor, abi.encodeCall(IProtocolExecutor.swap, (input, output, amount, data)));
        remaining = StepContext.remaining();
        StepContext.close();
        require(beforeIn - IERC20(input).balanceOf(address(this)) == amount, "inexact input");
        received = IERC20(output).balanceOf(address(this)) - beforeOut;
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
        address executor = StepContext.enterCallback(msg.sender);
        _delegate(executor, msg.data);
        StepContext.leaveCallback();
    }

    function _delegate(address executor, bytes memory data) private {
        (bool ok, bytes memory reason) = executor.delegatecall(data);
        if (!ok) {
            assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
        }
    }
}

contract ClassicFactoryFixture {
    address public pair;

    function setPair(address p) external {
        pair = p;
    }

    function getPair(address, address) external view returns (address) {
        return pair;
    }
}

/// @dev Enforces the V2 invariant and infers funded input from balances, as Moe classic does.
contract ClassicPairFixture {
    address public immutable token0;
    address public immutable token1;
    uint112 private r0;
    uint112 private r1;
    uint256 public swaps;

    constructor(address a, address b) {
        (token0, token1) = a < b ? (a, b) : (b, a);
    }

    function sync() public {
        r0 = uint112(IERC20(token0).balanceOf(address(this)));
        r1 = uint112(IERC20(token1).balanceOf(address(this)));
    }

    function getReserves() external view returns (uint112, uint112, uint32) {
        return (r0, r1, 0);
    }

    function swap(uint256 out0, uint256 out1, address to, bytes calldata data) external {
        require(data.length == 0 && out0 + out1 > 0 && out0 < r0 && out1 < r1);
        if (out0 != 0) IERC20(token0).transfer(to, out0);
        if (out1 != 0) IERC20(token1).transfer(to, out1);
        uint256 b0 = IERC20(token0).balanceOf(address(this));
        uint256 b1 = IERC20(token1).balanceOf(address(this));
        uint256 in0 = b0 > r0 - out0 ? b0 - (r0 - out0) : 0;
        uint256 in1 = b1 > r1 - out1 ? b1 - (r1 - out1) : 0;
        require((b0 * 1000 - in0 * 3) * (b1 * 1000 - in1 * 3) >= uint256(r0) * r1 * 1_000_000);
        ++swaps;
        sync();
    }
}

contract LBFactoryFixture {
    struct PairInfo {
        uint16 binStep;
        address LBPair;
        bool createdByOwner;
        bool ignoredForRouting;
    }
    PairInfo private info;

    function setPair(uint16 step, address pair, bool ignored) external {
        info = PairInfo(step, pair, true, ignored);
    }

    function getLBPairInformation(address, address, uint256) external view returns (PairInfo memory) {
        return info;
    }
}

/// @dev A single fixed-price bin fixture that honours swap direction; it does not model real multi-bin math.
contract LBPairFixture {
    address private immutable x;
    address private immutable y;
    uint16 private immutable step;
    uint128 public capacity = type(uint128).max;
    uint256 public reserveX;
    uint256 public reserveY;
    bool public hookReverts;
    uint256 public swaps;

    constructor(address tokenX, address tokenY, uint16 binStep) {
        x = tokenX;
        y = tokenY;
        step = binStep;
    }

    function getTokenX() external view returns (address) {
        return x;
    }

    function getTokenY() external view returns (address) {
        return y;
    }

    function getBinStep() external view returns (uint16) {
        return step;
    }

    function setCapacity(uint128 amount) external {
        capacity = amount;
    }

    function setHookReverts(bool value) external {
        hookReverts = value;
    }

    function sync() public {
        reserveX = IERC20(x).balanceOf(address(this));
        reserveY = IERC20(y).balanceOf(address(this));
    }

    function getSwapOut(uint128 amount, bool swapForY) external view returns (uint128 left, uint128 out, uint128 fee) {
        uint128 used = amount > capacity ? capacity : amount;
        return (amount - used, uint128(_out(used, swapForY)), used / 1000);
    }

    /// @dev After a 0.1% input fee, X sells 1:1 but Y sells 2:1, so each direction quotes differently.
    function _out(uint256 amount, bool swapForY) private pure returns (uint256) {
        uint256 net = amount - amount / 1000;
        return swapForY ? net : net / 2;
    }

    function swap(bool swapForY, address to) external returns (bytes32 amountsOut) {
        require(!hookReverts, "hook rejected");
        address input = swapForY ? x : y;
        address output = swapForY ? y : x;
        uint256 amount = IERC20(input).balanceOf(address(this)) - (swapForY ? reserveX : reserveY);
        require(amount <= capacity, "insufficient depth");
        uint256 out = _out(amount, swapForY);
        IERC20(output).transfer(to, out);
        ++swaps;
        sync();
        return swapForY ? bytes32(out << 128) : bytes32(out);
    }
}
