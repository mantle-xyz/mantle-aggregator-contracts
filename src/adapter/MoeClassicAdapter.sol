// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AdapterBase, ExecutorBase} from "./AdapterBase.sol";
import {IMoeClassicFactory, IMoeClassicPair} from "./interfaces/IMoe.sol";
import {IProtocolQuoter, IProtocolExecutor} from "../router/interfaces/IProtocolAdapter.sol";
import {StepContext} from "../router/libraries/StepContext.sol";

abstract contract MoeClassicBinding is AdapterBase {
    address public immutable FACTORY;

    constructor(address factory) {
        if (factory.code.length == 0) revert InvalidConfiguration();
        FACTORY = factory;
    }

    function _resolve(address input, address output, uint256 amount, bytes calldata data)
        internal
        view
        returns (IMoeClassicPair pair, bool zeroForOne, uint256 reserveIn, uint256 reserveOut)
    {
        _validateInput(input, output, amount);
        if (data.length != 0) revert InvalidPayload();
        pair = IMoeClassicPair(IMoeClassicFactory(FACTORY).getPair(input, output));
        if (address(pair).code.length == 0) revert InvalidVenue();
        zeroForOne = input < output;
        if (pair.token0() != (zeroForOne ? input : output) || pair.token1() != (zeroForOne ? output : input)) {
            revert InvalidVenue();
        }
        (uint112 r0, uint112 r1,) = pair.getReserves();
        (reserveIn, reserveOut) = zeroForOne ? (r0, r1) : (r1, r0);
        if (reserveIn == 0 || reserveOut == 0) revert InvalidVenue();
        // The pair stores uint112 reserves after swap. This bound also prevents formula overflow.
        if (amount > type(uint112).max - reserveIn) revert InvalidAmount();
    }

    function _amountOut(uint256 input, uint256 reserveIn, uint256 reserveOut) internal pure returns (uint256 out) {
        if (input == 0 || input > type(uint112).max - reserveIn) revert InvalidAmount();
        uint256 afterFee = input * 997;
        out = afterFee * reserveOut / (reserveIn * 1000 + afterFee);
        if (out == 0) revert InvalidAmount();
    }
}

/// @notice STATIC quote from Moe classic reserves, including its fixed 0.3% pool fee.
contract MoeClassicQuoter is MoeClassicBinding, IProtocolQuoter {
    constructor(address factory) MoeClassicBinding(factory) {}

    function quoteExactIn(address input, address output, uint256 amount, bytes calldata data)
        external
        view
        returns (uint256)
    {
        (,, uint256 reserveIn, uint256 reserveOut) = _resolve(input, output, amount, data);
        return _amountOut(amount, reserveIn, reserveOut);
    }
}

contract MoeClassicExecutor is MoeClassicBinding, ExecutorBase, IProtocolExecutor {
    constructor(address factory) MoeClassicBinding(factory) {}

    function swap(address input, address output, uint256 amount, bytes calldata data) external {
        _requireExecution(input, output, amount);
        (IMoeClassicPair pair, bool zeroForOne, uint256 reserveIn, uint256 reserveOut) =
            _resolve(input, output, amount, data);
        StepContext.bindVenue(address(pair));
        StepContext.pay(input, address(pair), amount);
        // Pair donations count as input under the protocol's balance-minus-reserve semantics.
        uint256 actualInput = IERC20(input).balanceOf(address(pair)) - reserveIn;
        uint256 out = _amountOut(actualInput, reserveIn, reserveOut);
        pair.swap(zeroForOne ? 0 : out, zeroForOne ? out : 0, address(this), "");
    }
}
