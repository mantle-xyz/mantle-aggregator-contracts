// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IAdapter} from "../../src/interfaces/IAdapter.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {MockERC20} from "./MockERC20.sol";

contract MockVenue {}

contract MockAdapter is IAdapter {
    using SafeERC20 for IERC20;

    enum QuoteMode {
        Success,
        Revert,
        Empty,
        Overlong
    }

    enum ExecMode {
        Success,
        Revert,
        UnderDeliver,
        ResidualInput,
        ConsumeDust,
        DivertOutput,
        IntegrityFailure,
        SafeERC20Failure,
        ReturnData,
        Reenter,
        TransferOutput,
        RevertBomb
    }

    address public immutable ROUTER;
    address public constant SINK = address(0x000000000000000000000000000000000000dEaD);
    uint256 private constant REVERT_BOMB_SIZE = 300_000;

    uint256 public quoteAmount;
    uint256 public execAmountOut;
    uint256 public quoteCount;
    uint256 public execCount;
    QuoteMode public quoteMode;
    ExecMode public execMode;
    bytes public reentryData;
    bool public reentrySucceeded;

    constructor(address router_) {
        ROUTER = router_;
    }

    function configure(uint256 quoteAmount_, uint256 execAmountOut_, QuoteMode quoteMode_, ExecMode execMode_)
        external
    {
        quoteAmount = quoteAmount_;
        execAmountOut = execAmountOut_;
        quoteMode = quoteMode_;
        execMode = execMode_;
    }

    function setReentryData(bytes calldata data) external {
        reentryData = data;
    }

    function quote(address, address, address, uint256) external returns (uint256 amountOut) {
        ++quoteCount;
        if (quoteMode == QuoteMode.Revert) revert("QUOTE");
        if (quoteMode == QuoteMode.Empty) {
            assembly ("memory-safe") {
                return(0, 0)
            }
        }
        if (quoteMode == QuoteMode.Overlong) {
            uint256 value = quoteAmount;
            assembly ("memory-safe") {
                mstore(0, value)
                mstore(0x20, value)
                return(0, 0x40)
            }
        }
        return quoteAmount;
    }

    function exec(
        address,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        uint256,
        address recipient
    ) external {
        require(msg.sender == ROUTER, "ONLY_ROUTER");
        ++execCount;
        if (execMode == ExecMode.Revert) revert("EXEC");
        if (execMode == ExecMode.IntegrityFailure) revert AdapterIntegrity(6);
        if (execMode == ExecMode.SafeERC20Failure) {
            revert SafeERC20.SafeERC20FailedOperation(tokenIn);
        }
        if (execMode == ExecMode.RevertBomb) {
            assembly ("memory-safe") {
                revert(mload(0x40), REVERT_BOMB_SIZE)
            }
        }

        uint256 consumed = amountIn;
        if (execMode == ExecMode.ResidualInput) consumed = amountIn - 1;
        if (execMode == ExecMode.ConsumeDust) consumed = amountIn + 1;
        require(IERC20(tokenIn).trySafeTransfer(SINK, consumed), "INPUT_TRANSFER");

        if (execMode == ExecMode.Reenter) {
            (reentrySucceeded,) = ROUTER.call(reentryData);
        }

        uint256 output = execAmountOut;
        address outputRecipient = recipient;
        if (execMode == ExecMode.UnderDeliver) output = minAmountOut - 1;
        if (execMode == ExecMode.DivertOutput) outputRecipient = SINK;
        if (execMode == ExecMode.TransferOutput) {
            MockERC20(tokenOut).mint(address(this), output);
            require(IERC20(tokenOut).trySafeTransfer(outputRecipient, output), "OUTPUT_TRANSFER");
        } else {
            MockERC20(tokenOut).mint(outputRecipient, output);
        }

        if (execMode == ExecMode.ReturnData) {
            assembly ("memory-safe") {
                mstore(0, 1)
                return(0, 0x20)
            }
        }
    }

    function rescueAsset(address token, address recipient, uint256 amount) external {
        require(msg.sender == ROUTER, "ONLY_ROUTER");
        require(IERC20(token).trySafeTransfer(recipient, amount), "RESCUE_TRANSFER");
    }
}

contract PoisonBalanceToken {
    fallback() external {
        assembly ("memory-safe") {
            revert(0, 0)
        }
    }
}

contract OverlongBalanceToken {
    fallback() external {
        assembly ("memory-safe") {
            mstore(0, 1)
            mstore(0x20, 2)
            return(0, 0x40)
        }
    }
}

contract NoReturnERC20 {
    mapping(address account => uint256) public balanceOf;
    mapping(address owner => mapping(address spender => uint256)) public allowance;

    function mint(address recipient, uint256 amount) external {
        balanceOf[recipient] += amount;
    }

    function approve(address spender, uint256 amount) external {
        allowance[msg.sender][spender] = amount;
    }

    function transfer(address recipient, uint256 amount) external {
        require(balanceOf[msg.sender] >= amount, "BALANCE");
        balanceOf[msg.sender] -= amount;
        balanceOf[recipient] += amount;
    }

    function transferFrom(address owner, address recipient, uint256 amount) external {
        require(allowance[owner][msg.sender] >= amount, "ALLOWANCE");
        require(balanceOf[owner] >= amount, "BALANCE");
        allowance[owner][msg.sender] -= amount;
        balanceOf[owner] -= amount;
        balanceOf[recipient] += amount;
    }
}
